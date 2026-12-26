"""
RemoteC Native Ultra-Low-Latency UDP Streaming & Input Server (Port 8766).

Designed specifically for the Native iPadOS SwiftUI App (Network.framework + VideoToolbox
AVSampleBufferDisplayLayer @ 120Hz ProMotion):
  - Zero TCP head-of-line blocking (raw UDP datagrams <= 1360B payload, MTU-safe for Wi-Fi & Tailscale)
  - Supports AMD Radeon 860M hardware HEVC (hevc_amf) & H.264 (h264_amf) at native 2880x1800 @ 120FPS
  - Automatic 10ms AMF tail-flush so the final UI state after any click/scroll is ALWAYS immediately synced
  - Sub-millisecond binary UDP input processing (mouse, touch, scroll, keys, hotkeys, Unicode Chinese text)
"""
from __future__ import annotations

import ctypes
import logging
import queue as std_queue
import secrets
import socket
import struct
import threading
import time
from dataclasses import dataclass, field
from typing import Optional

from .h264_encoder import H264StreamEncoder
from .screen_capture import ScreenCapturer
from .win32_input import Win32InputController

logger = logging.getLogger("remotec.udp")

# Protocol packet types
PKT_VIDEO_CONFIG = 0x01
PKT_VIDEO_SLICE = 0x02

PKT_HELLO = 0x10
PKT_PONG = 0x11
PKT_REQUEST_IDR = 0x12

PKT_MOUSE_ABS = 0x20
PKT_MOUSE_BUTTON = 0x21
PKT_MOUSE_WHEEL = 0x22
PKT_KEY = 0x23
PKT_HOTKEY = 0x24
PKT_UNICODE_TEXT = 0x25

# MTU-safe payload per UDP datagram (fits cleanly inside 1500B Wi-Fi & 1420B Tailscale WireGuard MTU)
MAX_SLICE_PAYLOAD = 1320
SESSION_TIMEOUT_SEC = 12.0


@dataclass
class NativeSession:
    session_id: int
    created_at: float = field(default_factory=time.monotonic)
    last_seen: float = field(default_factory=time.monotonic)
    peer_addr: Optional[tuple[str, int]] = None
    codec: str = "hevc"
    monitor: int = 1
    max_width: int = 0
    fps: int = 120
    quality: int = 88
    force_idr: bool = True


class NativeUDPServer:
    """
    Single-port raw UDP server powering the native iPadOS client.
    Runs 3 tight native threads:
      1. UDP RX thread: <0.1ms binary input injection + heartbeat/IDR control
      2. Capture/YUV thread: 1ms-precision 120Hz DXGI grab + C SIMD HDR-sRGB -> BT.709 YUV420p
      3. GPU Encode/TX thread: AMD AMF HEVC/H.264 encode + 10ms tail-flush + MTU-safe UDP send
    """

    def __init__(self, bind_host: str = "0.0.0.0", udp_port: int = 8766) -> None:
        self.bind_host = bind_host
        self.udp_port = udp_port

        self._sock: Optional[socket.socket] = None
        self._stop = threading.Event()
        self._wakeup = threading.Event()
        self._lock = threading.Lock()
        self._sessions: dict[int, NativeSession] = {}
        self._active_sid: Optional[int] = None

        self._capturer = ScreenCapturer()
        self._input = Win32InputController()
        self._encoder = H264StreamEncoder(codec="hevc")
        self._yuv_queue: std_queue.Queue[Optional[tuple[object, int, int, bool, tuple[str, int], NativeSession]]] = std_queue.Queue(maxsize=1)

        self._rx_thread: Optional[threading.Thread] = None
        self._cap_thread: Optional[threading.Thread] = None
        self._enc_thread: Optional[threading.Thread] = None

    def create_session(
        self,
        codec: str = "hevc",
        max_width: int = 0,
        fps: int = 120,
        quality: int = 88,
        monitor: int = 1,
    ) -> NativeSession:
        sid = secrets.randbits(31) or 1
        sess = NativeSession(
            session_id=sid,
            codec="hevc" if codec.lower() == "hevc" else "h264",
            monitor=monitor,
            max_width=max_width,
            fps=max(30, min(120, int(fps))),
            quality=max(50, min(95, int(quality))),
            force_idr=True,
        )
        with self._lock:
            self._sessions[sid] = sess
            self._active_sid = sid
        return sess

    def start(self) -> None:
        if self._sock is not None:
            return
        self._stop.clear()
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        # Generous 4MB socket send/recv buffers for smooth 120FPS 2.8K bursts
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 * 1024 * 1024)
        except Exception:
            pass
        sock.bind((self.bind_host, self.udp_port))
        sock.settimeout(0.2)
        self._sock = sock

        self._rx_thread = threading.Thread(target=self._rx_loop, daemon=True, name="NativeUDP-RX")
        self._cap_thread = threading.Thread(target=self._capture_loop, daemon=True, name="NativeUDP-Capture")
        self._enc_thread = threading.Thread(target=self._encode_tx_loop, daemon=True, name="NativeUDP-EncodeTX")
        self._rx_thread.start()
        self._cap_thread.start()
        self._enc_thread.start()
        logger.info("Native UDP 120FPS server listening on %s:%d", self.bind_host, self.udp_port)

    def stop(self) -> None:
        self._stop.set()
        self._wakeup.set()
        try:
            self._yuv_queue.put_nowait(None)
        except Exception:
            pass
        if self._sock:
            try:
                self._sock.close()
            except Exception:
                pass
            self._sock = None

    def _get_active_session(self) -> Optional[NativeSession]:
        now = time.monotonic()
        with self._lock:
            if self._active_sid is None:
                return None
            sess = self._sessions.get(self._active_sid)
            if sess is None or sess.peer_addr is None:
                return None
            if now - sess.last_seen > SESSION_TIMEOUT_SEC:
                sess.peer_addr = None
                return None
            return sess

    def _rx_loop(self) -> None:
        assert self._sock is not None
        rx_cap = ScreenCapturer()
        btn_names = ("left", "right", "middle")
        act_names = ("down", "up", "click", "dblclick")
        key_acts = ("down", "up", "tap")

        while not self._stop.is_set():
            try:
                data, addr = self._sock.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                break

            if len(data) < 5:
                continue

            ptype = data[0]
            sid = struct.unpack_from("<I", data, 1)[0]

            with self._lock:
                sess = self._sessions.get(sid)
                if sess is None:
                    continue
                sess.last_seen = time.monotonic()
                if sess.peer_addr != addr:
                    sess.peer_addr = addr
                    sess.force_idr = True
                    self._active_sid = sid
                    self._wakeup.set()

            if ptype == PKT_HELLO and len(data) >= 18:
                codec_id, max_w, fps, quality, client_ts = struct.unpack_from("<BHBB Q", data, 5)
                want_codec = "hevc" if codec_id == 2 else "h264"
                changed = (
                    want_codec != sess.codec
                    or max_w != sess.max_width
                    or fps != sess.fps
                    or quality != sess.quality
                )
                sess.codec = want_codec
                sess.max_width = max_w
                sess.fps = max(30, min(120, fps))
                sess.quality = max(50, min(95, quality))
                if changed:
                    sess.force_idr = True
                self._wakeup.set()
                # Immediate PONG echo for sub-ms RTT measurement
                pong = struct.pack("<BQH", PKT_PONG, client_ts, sess.fps * 10)
                try:
                    self._sock.sendto(pong, addr)
                except OSError:
                    pass

            elif ptype == PKT_REQUEST_IDR:
                sess.force_idr = True
                self._wakeup.set()

            elif ptype == PKT_MOUSE_ABS and len(data) >= 14:
                mon, nx, ny = struct.unpack_from("<Bff", data, 5)
                rect = rx_cap.get_monitor_rect(mon or sess.monitor)
                self._input.move_abs_monitor(nx, ny, rect)
                self._wakeup.set()

            elif ptype == PKT_MOUSE_BUTTON and len(data) >= 16:
                mon, btn_i, act_i, nx, ny = struct.unpack_from("<BBBff", data, 5)
                if 0.0 <= nx <= 1.0 and 0.0 <= ny <= 1.0:
                    rect = rx_cap.get_monitor_rect(mon or sess.monitor)
                    self._input.move_abs_monitor(nx, ny, rect)
                btn = btn_names[btn_i] if btn_i < len(btn_names) else "left"
                act = act_names[act_i] if act_i < len(act_names) else "click"
                self._input.mouse_button(btn, act)
                self._wakeup.set()

            elif ptype == PKT_MOUSE_WHEEL and len(data) >= 13:
                dx, dy = struct.unpack_from("<ff", data, 5)
                self._input.mouse_wheel(dx=dx, dy=dy)
                self._wakeup.set()

            elif ptype == PKT_KEY and len(data) >= 8:
                act_i, vk = struct.unpack_from("<BH", data, 5)
                act = key_acts[act_i] if act_i < len(key_acts) else "tap"
                self._send_raw_vk(vk, act)
                self._wakeup.set()

            elif ptype == PKT_HOTKEY and len(data) >= 6:
                cnt = data[5]
                if len(data) >= 6 + cnt * 2:
                    vks = list(struct.unpack_from(f"<{cnt}H", data, 6))
                    self._send_raw_vk_hotkey(vks)
                    self._wakeup.set()

            elif ptype == PKT_UNICODE_TEXT and len(data) >= 7:
                tlen = struct.unpack_from("<H", data, 5)[0]
                if len(data) >= 7 + tlen:
                    txt = data[7 : 7 + tlen].decode("utf-8", errors="ignore")
                    if txt:
                        self._input.send_unicode_text(txt)
                        self._wakeup.set()

    def _send_raw_vk(self, vk: int, action: str) -> None:
        if action == "down":
            self._input._send([self._input._vk_input(vk, up=False)])
        elif action == "up":
            self._input._send([self._input._vk_input(vk, up=True)])
        else:
            self._input._send([self._input._vk_input(vk, up=False)])
            time.sleep(0.018)
            self._input._send([self._input._vk_input(vk, up=True)])

    def _send_raw_vk_hotkey(self, vks: list[int]) -> None:
        if not vks:
            return
        for vk in vks:
            self._input._send([self._input._vk_input(vk, up=False)])
            time.sleep(0.01)
        time.sleep(0.03)
        for vk in reversed(vks):
            self._input._send([self._input._vk_input(vk, up=True)])
            time.sleep(0.01)

    def _capture_loop(self) -> None:
        winmm = ctypes.windll.winmm
        winmm.timeBeginPeriod(1)
        try:
            while not self._stop.is_set():
                sess = self._get_active_session()
                if sess is None or sess.peer_addr is None:
                    self._wakeup.wait(0.15)
                    self._wakeup.clear()
                    continue

                t0 = time.monotonic()
                force = sess.force_idr
                if force:
                    sess.force_idr = False

                rgb, need_lut = self._capturer.grab_rgb_if_changed(sess.monitor, force=force)
                if rgb is not None:
                    vf_yuv, tw, th = self._encoder.prepare_yuv(
                        rgb,
                        max_width=sess.max_width,
                        apply_srgb_lut=need_lut,
                    )
                    if self._yuv_queue.full():
                        try:
                            self._yuv_queue.get_nowait()
                        except std_queue.Empty:
                            pass
                    try:
                        self._yuv_queue.put_nowait((vf_yuv, tw, th, force, sess.peer_addr, sess))
                    except std_queue.Full:
                        pass

                interval = 1.0 / max(30, min(120, sess.fps))
                remaining = interval - (time.monotonic() - t0)
                if remaining > 0.0005:
                    self._wakeup.wait(remaining)
                    self._wakeup.clear()
        finally:
            winmm.timeEndPeriod(1)

    def _encode_tx_loop(self) -> None:
        frame_id = 0
        last_item: Optional[tuple[object, int, int, tuple[str, int], NativeSession]] = None
        needs_amf_flush = False

        def _send_packet(pkt, peer: tuple[str, int]) -> None:
            nonlocal frame_id
            if self._sock is None or pkt is None or not pkt.data:
                return

            codec_id = 2 if pkt.codec == "hevc" else 1
            # Always send parameter sets (VPS/SPS/PPS) right before every keyframe!
            if pkt.is_keyframe and pkt.param_sets:
                # Format: [1B 0x01][1B codec_id][2B width][2B height][1B count]([2B len][bytes])...
                cfg_buf = bytearray(struct.pack("<BBHHB", PKT_VIDEO_CONFIG, codec_id, pkt.width, pkt.height, len(pkt.param_sets)))
                for ps in pkt.param_sets:
                    cfg_buf.extend(struct.pack("<H", len(ps)))
                    cfg_buf.extend(ps)
                try:
                    self._sock.sendto(bytes(cfg_buf), peer)
                except OSError:
                    return

            frame_id = (frame_id + 1) & 0xFFFFFFFF
            payload = pkt.data
            total_chunks = max(1, (len(payload) + MAX_SLICE_PAYLOAD - 1) // MAX_SLICE_PAYLOAD)
            flags = (1 if pkt.is_keyframe else 0) | (2 if codec_id == 2 else 0)

            for idx in range(total_chunks):
                chunk = payload[idx * MAX_SLICE_PAYLOAD : (idx + 1) * MAX_SLICE_PAYLOAD]
                hdr = struct.pack(
                    "<BBIHHHHQ",
                    PKT_VIDEO_SLICE,
                    flags,
                    frame_id,
                    idx,
                    total_chunks,
                    pkt.width & 0xFFFF,
                    pkt.height & 0xFFFF,
                    pkt.pts_us,
                )
                try:
                    self._sock.sendto(hdr + chunk, peer)
                except OSError:
                    break

        while not self._stop.is_set():
            timeout = 0.010 if needs_amf_flush else 0.05
            try:
                item = self._yuv_queue.get(timeout=timeout)
            except std_queue.Empty:
                if needs_amf_flush and last_item is not None and not self._stop.is_set():
                    needs_amf_flush = False
                    vf_yuv, tw, th, peer, sess = last_item
                    try:
                        pkt = self._encoder.encode_yuv(vf_yuv, tw, th, sess.fps, sess.quality)
                        _send_packet(pkt, peer)
                    except Exception as exc:
                        logger.debug("Native AMF tail flush error: %s", exc)
                continue

            if item is None:
                break

            vf_yuv, tw, th, force_key, peer, sess = item
            self._encoder.set_codec(sess.codec)
            if force_key:
                self._encoder.force_keyframe()

            try:
                pkt = self._encoder.encode_yuv(vf_yuv, tw, th, sess.fps, sess.quality)
            except Exception as exc:
                logger.warning("Native UDP encode error: %s", exc)
                self._encoder.reset()
                needs_amf_flush = False
                continue

            _send_packet(pkt, peer)
            if self._encoder.encoder_name.endswith("_amf"):
                last_item = (vf_yuv, tw, th, peer, sess)
                needs_amf_flush = True
            else:
                needs_amf_flush = False
