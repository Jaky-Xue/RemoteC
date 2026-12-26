"""
RemoteC v3.0 Sunshine/Moonlight-Grade Persistent-GPU Dual-Channel Streaming Engine.

Key architectural upgrades in v3.0:
  1. Persistent Singleton SharedDXGIVideoPump:
     - Starts dxcam_cpp BGRA C++ capture thread ONCE and shares it cleanly across ALL client
       connects/reconnects (eliminating the 11.6s black screen and 2nd-connect DXGI hang!).
     - Instant first frame (< 100ms): delivers cached/GDI frame on millisecond 1 while keeping
       Windows display awake automatically when an external Tailscale client connects.
  2. ZERO Mid-Stream Encoder Restarts:
     - Never destroys/rebuilds hevc_amf on RTT spikes (which caused 500ms stalls every 4-6s!).
     - Adapts FEC redundancy smoothly in the TX thread without touching the GPU encoder!
  3. Dual-Channel Transport + Tailscale Ready:
     - Reliable TCP 8767 (control, input, VIDEO_CONFIG, telemetry, fallback)
     - Gaming UDP 8766 + GF(256) Cauchy Reed-Solomon FEC (zero HoL blocking!)
     - LAN Discovery Beacon UDP 8768 (includes both LAN IP and Tailscale IP!)
"""
from __future__ import annotations

import ctypes
import json
import logging
import queue as std_queue
import secrets
import socket
import struct
import threading
import time
from dataclasses import dataclass, field
from typing import Optional

import numpy as np

from .config import get_lan_ips, get_tailscale_ip
from .fec_rs import rs_encode_shards
from .h264_encoder import H264StreamEncoder
from .screen_capture import ScreenCapturer
from .win32_desktop import get_input_desktop_name
from .win32_input import Win32InputController

logger = logging.getLogger("remotec.native_tcp")

PKT_VIDEO_CONFIG = 0x01
PKT_VIDEO_FRAME = 0x03
PKT_FEC_SHARD = 0x04

PKT_HELLO = 0x10
PKT_PONG = 0x11
PKT_REQUEST_IDR = 0x12
PKT_SWITCH_MONITOR = 0x13
PKT_UDP_BIND = 0x14
PKT_UDP_BOUND = 0x15
PKT_STREAM_OPTIONS = 0x16
PKT_CLIENT_STATS = 0x17

PKT_MOUSE_ABS = 0x20
PKT_MOUSE_BUTTON = 0x21
PKT_MOUSE_WHEEL = 0x22
PKT_KEY = 0x23
PKT_HOTKEY = 0x24
PKT_UNICODE_TEXT = 0x25
PKT_MOUSE_REL = 0x26

DISCOVERY_UDP_PORT = 8768
FEC_SHARD_PAYLOAD_SIZE = 1200


class SharedDXGIVideoPump:
    """
    Process-wide singleton C++ DXGI BGRA capture pump.
    Fixes both the 12-second initial black screen and the dxcam_cpp reconnect hang by:
      - Managing a single persistent dxcam_cpp video_mode instance per monitor
      - Keeping the freshest BGRA frame cached in RAM for instant (<5ms) first-frame delivery
      - Automatically falling back to mss GDI when Windows switches to Winlogon Lock Screen
    """

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cam = None
        self._monitor: int = 1
        self._fps: int = 120
        self._running = False
        self._thread: Optional[threading.Thread] = None
        self._cond = threading.Condition()
        self._latest_frame: Optional[np.ndarray] = None
        self._latest_fmt: str = "bgra"
        self._latest_lut: bool = False
        self._latest_seq: int = 0
        self._hdr_lut_cache: dict[int, bool] = {}
        self._active_clients: int = 0

    def prewarm(self, monitor: int = 1, fps: int = 120) -> None:
        """Start the shared GPU pump early at server startup so 1st connect gets a cached frame in <5ms!"""
        with self._lock:
            if not self._running:
                self._monitor = max(1, monitor)
                self._fps = max(30, min(120, fps))
                self._running = True
                self._thread = threading.Thread(target=self._pump_loop, daemon=True, name="SharedDXGI-Pump")
                self._thread.start()

    def acquire_client(self, monitor: int = 1, fps: int = 120) -> None:
        with self._lock:
            self._active_clients += 1
            want_mon = max(1, monitor)
            want_fps = max(30, min(120, fps))
            if not self._running:
                self._monitor = want_mon
                self._fps = want_fps
                self._running = True
                self._thread = threading.Thread(target=self._pump_loop, daemon=True, name="SharedDXGI-Pump")
                self._thread.start()
            else:
                self._monitor = want_mon
                self._fps = max(self._fps, want_fps)

    def release_client(self) -> None:
        with self._lock:
            self._active_clients = max(0, self._active_clients - 1)

    def set_monitor(self, monitor: int) -> None:
        with self._lock:
            if monitor >= 1 and monitor != self._monitor:
                self._monitor = monitor
                self._hdr_lut_cache.pop(monitor, None)

    def get_frame(self, last_seq: int, timeout: float = 0.05) -> tuple[Optional[np.ndarray], str, bool, int]:
        """Non-coalescing high-precision frame waiter (avoids Windows 15.6ms Condition.wait!)."""
        deadline = time.perf_counter() + timeout
        while True:
            seq = self._latest_seq
            fr = self._latest_frame
            if fr is not None and seq != last_seq:
                return fr, self._latest_fmt, self._latest_lut, seq
            if time.perf_counter() >= deadline:
                return fr, self._latest_fmt, self._latest_lut, seq
            time.sleep(0.001)

    def get_instant_cached(self) -> tuple[Optional[np.ndarray], str, bool, int]:
        with self._cond:
            return self._latest_frame, self._latest_fmt, self._latest_lut, self._latest_seq

    def _publish(self, frame: np.ndarray, fmt: str, need_lut: bool) -> None:
        with self._cond:
            self._latest_frame = frame
            self._latest_fmt = fmt
            self._latest_lut = need_lut
            self._latest_seq += 1
            self._cond.notify_all()

    def _pump_loop(self) -> None:
        capturer = ScreenCapturer()
        try:
            import dxcam_cpp as _dxcam_mod  # type: ignore
        except Exception:
            _dxcam_mod = None

        dx_cam = None
        dx_sig = (-1, -1)
        last_desk_t = 0.0
        cached_desk = "Default"

        def _stop_cam() -> None:
            nonlocal dx_cam, dx_sig
            if dx_cam is not None:
                try:
                    dx_cam.stop()
                except Exception:
                    pass
                dx_cam = None
                dx_sig = (-1, -1)

        # Immediately seed cache with 1 instant GDI frame so ANY connecting client sees video in <50ms!
        try:
            seed = capturer._grab_mss_rgb(self._monitor)
            if seed is not None:
                self._publish(seed, "rgb24", False)
        except Exception:
            pass

        next_tick = time.perf_counter()
        while self._running:
            try:
                # Idle power-save when 0 clients are connected
                if self._active_clients <= 0:
                    time.sleep(0.12)
                    next_tick = time.perf_counter()
                    continue

                mon = self._monitor
                fps = max(30, min(120, self._fps))
                interval = 1.0 / fps
                now = time.perf_counter()

                if (now - last_desk_t) >= 0.35:
                    cached_desk = get_input_desktop_name()
                    last_desk_t = now

                if cached_desk == "Default" and _dxcam_mod is not None:
                    want = (mon, fps)
                    if dx_cam is None or dx_sig != want:
                        _stop_cam()
                        try:
                            c = _dxcam_mod.create(output_idx=mon - 1, output_color="BGRA")
                            c.start(target_fps=fps, video_mode=True)
                            dx_cam = c
                            dx_sig = want
                            try:
                                inp = Win32InputController()
                                inp.move_rel(1, 0)
                                inp.move_rel(-1, 0)
                            except Exception:
                                pass
                        except Exception as exc:
                            logger.debug("SharedDXGI init error (using GDI fallback): %s", exc)
                            dx_cam = None
                            dx_sig = (-1, -1)

                    if dx_cam is not None:
                        try:
                            fr = dx_cam.get_latest_frame()
                            if fr is not None:
                                need_lut = self._hdr_lut_cache.get(mon)
                                if need_lut is None:
                                    need_lut = capturer._detect_hdr_linear(mon, fr[:, :, 2::-1])
                                    self._hdr_lut_cache[mon] = need_lut
                                self._publish(fr, "bgra", bool(need_lut))
                                # CRITICAL: pace to exact target FPS so we NEVER spin 100% CPU copying 20MB!
                                next_tick += interval
                                rem = next_tick - time.perf_counter()
                                if rem > 0.0005:
                                    time.sleep(rem)
                                elif rem < -interval:
                                    next_tick = time.perf_counter()
                                continue
                        except Exception as exc:
                            logger.debug("SharedDXGI frame error (restarting cam): %s", exc)
                            _stop_cam()

                # Fallback for Winlogon Lock Screen or DXGI unavailability
                if cached_desk != "Default":
                    _stop_cam()
                if cached_desk != "Locked":
                    rgb = capturer._grab_mss_rgb(mon)
                    if rgb is not None:
                        self._publish(rgb, "rgb24", False)
                time.sleep(1.0 / min(60, fps))
            except Exception as exc:
                logger.warning("SharedDXGI pump iteration error: %s", exc)
                _stop_cam()
                time.sleep(0.1)

        _stop_cam()


_GLOBAL_GPU_PUMP = SharedDXGIVideoPump()


@dataclass
class NativeTCPSession:
    session_id: int
    created_at: float = field(default_factory=time.monotonic)
    codec: str = "hevc"
    monitor: int = 1
    max_width: int = 2240
    fps: int = 120
    quality: int = 88
    transport_pref: int = 0  # 0=Auto(UDP+FEC), 1=Force UDP+FEC, 2=Force TCP
    fec_percent: int = 22
    user_bitrate_mbps: int = 0
    udp_addr: Optional[tuple[str, int]] = None
    udp_last_seen: float = 0.0


def _recv_exact(sock: socket.socket, n: int) -> Optional[bytes]:
    buf = bytearray()
    while len(buf) < n:
        try:
            chunk = sock.recv(n - len(buf))
        except socket.timeout:
            continue
        except OSError:
            return None
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def _wake_display_silently(input_ctrl: Win32InputController) -> None:
    """Wake a turned-off Windows display when an external Tailscale iPad connects."""
    try:
        # ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED
        ctypes.windll.kernel32.SetThreadExecutionState(0x00000003)
        input_ctrl.move_rel(1, 0)
        input_ctrl.move_rel(-1, 0)
    except Exception:
        pass


class NativeTCPStreamServer:
    """Dual-channel (TCP 8767 + UDP 8766 RS-FEC + Discovery 8768) 120FPS streaming server."""

    def __init__(
        self,
        bind_host: str = "0.0.0.0",
        port: int = 8767,
        udp_port: int = 8766,
        http_port: int = 8765,
        device_name: str = "RemoteC Host",
        https_enabled: bool = True,
    ) -> None:
        self.bind_host = bind_host
        self.port = port
        self.udp_port = udp_port
        self.http_port = http_port
        self.device_name = device_name
        self.https_enabled = https_enabled

        self._srv_sock: Optional[socket.socket] = None
        self._udp_sock: Optional[socket.socket] = None
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._sessions: dict[int, NativeTCPSession] = {}
        self._accept_thread: Optional[threading.Thread] = None
        self._udp_rx_thread: Optional[threading.Thread] = None
        self._discovery_thread: Optional[threading.Thread] = None
        self._input = Win32InputController()

    def create_session(
        self,
        codec: str = "hevc",
        max_width: int = 2240,
        fps: int = 120,
        quality: int = 88,
        monitor: int = 1,
    ) -> NativeTCPSession:
        sid = secrets.randbits(31) or 1
        sess = NativeTCPSession(
            session_id=sid,
            codec="hevc" if codec.lower() == "hevc" else "h264",
            monitor=monitor,
            max_width=max_width,
            fps=max(30, min(120, int(fps))),
            quality=max(50, min(95, int(quality))),
        )
        with self._lock:
            self._sessions[sid] = sess
        return sess

    def start(self) -> None:
        if self._srv_sock is not None:
            return
        self._stop.clear()

        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((self.bind_host, self.port))
        s.listen(4)
        s.settimeout(0.5)
        self._srv_sock = s
        self._accept_thread = threading.Thread(target=self._accept_loop, daemon=True, name="NativeTCP-Accept")
        self._accept_thread.start()

        try:
            us = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            us.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            us.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
            us.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 * 1024 * 1024)
            us.bind((self.bind_host, self.udp_port))
            us.settimeout(0.5)
            self._udp_sock = us
            self._udp_rx_thread = threading.Thread(target=self._udp_rx_loop, daemon=True, name="NativeUDP-FEC-RX")
            self._udp_rx_thread.start()
        except Exception as exc:
            logger.warning("UDP FEC socket could not bind port %d: %s", self.udp_port, exc)
            self._udp_sock = None

        self._discovery_thread = threading.Thread(target=self._discovery_loop, daemon=True, name="LAN-Discovery")
        self._discovery_thread.start()

        # Pre-warm GPU encoder & DXGI pump in background so 1st iPad connect shows video in <150ms!
        threading.Thread(target=self._prewarm_gpu_driver, daemon=True, name="GPU-Prewarm").start()
        _GLOBAL_GPU_PUMP.prewarm(monitor=1, fps=120)

        logger.info(
            "RemoteC v3.0 GPU engine listening on TCP %d + UDP-FEC %d + Discovery %d (Tailscale=%s)",
            self.port,
            self.udp_port,
            DISCOVERY_UDP_PORT,
            get_tailscale_ip() or "none",
        )

    def _prewarm_gpu_driver(self) -> None:
        try:
            enc = H264StreamEncoder(codec="hevc")
            dummy = np.zeros((720, 1280, 3), dtype=np.uint8)
            enc.encode_rgb(dummy, max_width=1280, fps=60, quality=80, apply_srgb_lut=False)
            enc.reset()
            logger.info("AMD/GPU hardware encoder pre-warmed cleanly.")
        except Exception as exc:
            logger.debug("GPU prewarm skipped: %s", exc)

    def stop(self) -> None:
        self._stop.set()
        for sock in (self._srv_sock, self._udp_sock):
            if sock:
                try:
                    sock.close()
                except Exception:
                    pass
        self._srv_sock = None
        self._udp_sock = None

    def _discovery_loop(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        except Exception:
            pass
        try:
            while not self._stop.is_set():
                try:
                    ips = get_lan_ips()
                    primary_ip = ips[0] if ips else ""
                    ts_ip = get_tailscale_ip()
                    if primary_ip and primary_ip != "127.0.0.1":
                        payload = json.dumps(
                            {
                                "app": "RemoteC",
                                "device": self.device_name,
                                "ip": primary_ip,
                                "tailscale_ip": ts_ip,
                                "port": self.http_port,
                                "tcp_port": self.port,
                                "udp_port": self.udp_port,
                                "https": self.https_enabled,
                            },
                            ensure_ascii=False,
                        ).encode("utf-8")
                        sock.sendto(payload, ("255.255.255.255", DISCOVERY_UDP_PORT))
                except Exception:
                    pass
                self._stop.wait(2.0)
        finally:
            try:
                sock.close()
            except Exception:
                pass

    def _udp_rx_loop(self) -> None:
        assert self._udp_sock is not None
        while not self._stop.is_set():
            try:
                data, addr = self._udp_sock.recvfrom(4096)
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
            if ptype == PKT_UDP_BIND:
                first_bind = sess.udp_addr is None
                sess.udp_addr = addr
                sess.udp_last_seen = time.monotonic()
                try:
                    self._udp_sock.sendto(struct.pack("<BI", PKT_UDP_BOUND, sid), addr)
                except OSError:
                    pass
                if first_bind:
                    logger.info("UDP+FEC channel bound for session %d -> %s:%d", sid, addr[0], addr[1])

    def _accept_loop(self) -> None:
        assert self._srv_sock is not None
        while not self._stop.is_set():
            try:
                conn, addr = self._srv_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(
                target=self._handle_client,
                args=(conn, addr),
                daemon=True,
                name=f"NativeClient-{addr[0]}",
            ).start()

    def _send_raw_vk(self, vk: int, action: str) -> None:
        if action == "down":
            self._input._send([self._input._vk_input(vk, up=False)])
        elif action == "up":
            self._input._send([self._input._vk_input(vk, up=True)])
        else:
            self._input._send([self._input._vk_input(vk, up=False)])
            time.sleep(0.015)
            self._input._send([self._input._vk_input(vk, up=True)])

    def _send_raw_vk_hotkey(self, vks: list[int]) -> None:
        if not vks:
            return
        for vk in vks:
            self._input._send([self._input._vk_input(vk, up=False)])
            time.sleep(0.008)
        time.sleep(0.024)
        for vk in reversed(vks):
            self._input._send([self._input._vk_input(vk, up=True)])
            time.sleep(0.008)

    def _handle_client(self, conn: socket.socket, addr: tuple[str, int]) -> None:
        try:
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 512 * 1024)
            conn.settimeout(1.0)
        except Exception:
            pass

        client_stop = threading.Event()
        yuv_queue: std_queue.Queue[Optional[tuple[object, int, int, bool]]] = std_queue.Queue(maxsize=2)
        tcp_tx_queue: std_queue.Queue[Optional[bytes]] = std_queue.Queue(maxsize=16)
        udp_tx_queue: std_queue.Queue[Optional[object]] = std_queue.Queue(maxsize=3)

        def enqueue_tcp(payload: bytes) -> bool:
            if client_stop.is_set():
                return False
            framed = struct.pack("<I", len(payload)) + payload
            try:
                tcp_tx_queue.put(framed, timeout=0.2)
                return True
            except std_queue.Full:
                return False

        len_hdr = _recv_exact(conn, 4)
        if not len_hdr:
            conn.close()
            return
        msg_len = struct.unpack("<I", len_hdr)[0]
        if msg_len < 18 or msg_len > 65536:
            conn.close()
            return
        first_msg = _recv_exact(conn, msg_len)
        if not first_msg or first_msg[0] != PKT_HELLO:
            conn.close()
            return

        sid = struct.unpack_from("<I", first_msg, 1)[0]
        with self._lock:
            sess = self._sessions.get(sid)
        if sess is None:
            conn.close()
            return

        codec_id, max_w, fps, quality, client_ts = struct.unpack_from("<BHBBQ", first_msg, 5)
        sess.codec = "hevc" if codec_id == 2 else "h264"
        sess.max_width = max_w
        sess.fps = max(30, min(120, fps))
        sess.quality = max(50, min(95, quality))

        # Auto-wake turned-off laptop display when connecting (essential for unattended Tailscale!)
        _wake_display_silently(self._input)
        _GLOBAL_GPU_PUMP.acquire_client(monitor=sess.monitor, fps=sess.fps)

        logger.info(
            "Native iPad connected from %s (codec=%s, max_w=%d, fps=%d, q=%d)",
            addr[0],
            sess.codec,
            sess.max_width,
            sess.fps,
            sess.quality,
        )

        # Keep TWO separate H264StreamEncoder instances? No: prepare_yuv uses filter graph only,
        # encode_yuv uses codec ctx only — completely independent C structures!
        encoder = H264StreamEncoder(codec=sess.codec)
        state = {
            "force_idr": True,
            "last_cfg_sig": b"",
            "encoded_fps_x10": sess.fps * 10,
            "frame_id": 0,
            "using_udp_fec": False,
            "dynamic_fec_pct": sess.fec_percent,
        }

        def tcp_tx_thread() -> None:
            try:
                while not client_stop.is_set() and not self._stop.is_set():
                    try:
                        framed = tcp_tx_queue.get(timeout=0.1)
                    except std_queue.Empty:
                        continue
                    if framed is None:
                        break
                    try:
                        conn.sendall(framed)
                    except OSError:
                        client_stop.set()
                        break
            finally:
                client_stop.set()

        def udp_fec_tx_thread() -> None:
            try:
                while not client_stop.is_set() and not self._stop.is_set():
                    try:
                        pkt = udp_tx_queue.get(timeout=0.05)
                    except std_queue.Empty:
                        continue
                    if pkt is None:
                        break
                    target = sess.udp_addr
                    usock = self._udp_sock
                    if target is None or usock is None:
                        continue

                    state["frame_id"] = (state["frame_id"] + 1) & 0xFFFFFFFF
                    fid = state["frame_id"]
                    cid = 2 if pkt.codec == "hevc" else 1
                    flags = (1 if pkt.is_keyframe else 0) | (2 if cid == 2 else 0)
                    orig_len = len(pkt.data)

                    shards, k, m = rs_encode_shards(
                        pkt.data,
                        shard_size=FEC_SHARD_PAYLOAD_SIZE,
                        fec_percent=state["dynamic_fec_pct"],
                        is_keyframe=pkt.is_keyframe,
                    )
                    if not shards:
                        continue
                    shard_sz = len(shards[0])
                    total_shards = k + m
                    pace_every = 10 if total_shards > 20 else 0

                    for idx, shard in enumerate(shards):
                        hdr = struct.pack(
                            "<BBIBBBHHIHQ",
                            PKT_FEC_SHARD,
                            flags,
                            fid,
                            idx,
                            k,
                            m,
                            pkt.width & 0xFFFF,
                            pkt.height & 0xFFFF,
                            orig_len,
                            shard_sz & 0xFFFF,
                            pkt.pts_us,
                        )
                        try:
                            usock.sendto(hdr + shard, target)
                        except OSError:
                            break
                        if pace_every and ((idx + 1) % pace_every == 0) and (idx + 1 < total_shards):
                            until = time.perf_counter() + 0.00012
                            while time.perf_counter() < until:
                                pass
            except Exception:
                logger.exception("UDP FEC TX thread error")

        enqueue_tcp(struct.pack("<BQHB", PKT_PONG, client_ts, state["encoded_fps_x10"], 0))

        # Stage 1: Consume from persistent SharedDXGIVideoPump (instant <5ms first frame, 120FPS!)
        def capture_thread() -> None:
            try:
                last_seq = -1
                last_push_t = 0.0

                # Instant first frame from shared pump cache (0ms wait!)
                fr0, fmt0, lut0, seq0 = _GLOBAL_GPU_PUMP.get_instant_cached()
                if fr0 is not None and not client_stop.is_set():
                    last_seq = seq0
                    vf0, tw0, th0 = encoder.prepare_yuv(fr0, max_width=sess.max_width, apply_srgb_lut=lut0, src_fmt=fmt0)
                    state["force_idr"] = False
                    last_push_t = time.perf_counter()
                    try:
                        yuv_queue.put_nowait((vf0, tw0, th0, True))
                    except std_queue.Full:
                        pass

                while not client_stop.is_set() and not self._stop.is_set():
                    target_fps = max(30, min(120, sess.fps))
                    min_interval = 1.0 / target_fps

                    fr, fmt, lut, seq = _GLOBAL_GPU_PUMP.get_frame(last_seq, timeout=0.02)
                    if fr is None:
                        continue
                    last_seq = seq

                    # Only throttle if client requested lower FPS than the shared 120Hz pump
                    now = time.perf_counter()
                    if target_fps < 110 and not state["force_idr"]:
                        rem = min_interval - (now - last_push_t)
                        if rem > 0.0015:
                            time.sleep(rem)

                    force = state["force_idr"]
                    if force:
                        state["force_idr"] = False

                    vf_yuv, tw, th = encoder.prepare_yuv(
                        fr,
                        max_width=sess.max_width,
                        apply_srgb_lut=lut,
                        src_fmt=fmt,
                    )
                    last_push_t = time.perf_counter()

                    if yuv_queue.full():
                        try:
                            yuv_queue.get_nowait()
                        except std_queue.Empty:
                            pass
                    try:
                        yuv_queue.put_nowait((vf_yuv, tw, th, force))
                    except std_queue.Full:
                        pass
            except Exception:
                logger.exception("Capture thread error")

        # Stage 2: Dedicated GPU Hardware Encoder Thread (ZERO mid-stream encoder restarts!)
        def encode_thread() -> None:
            fps_win_start = time.monotonic()
            fps_win_count = 0

            def _should_use_udp_fec() -> bool:
                if sess.transport_pref == 2:
                    return False
                if self._udp_sock is None or sess.udp_addr is None:
                    return False
                return (time.monotonic() - sess.udp_last_seen) < 12.0

            def _emit(pkt) -> None:
                nonlocal fps_win_start, fps_win_count
                if pkt is None or not pkt.data:
                    return
                cid = 2 if pkt.codec == "hevc" else 1

                if pkt.is_keyframe and pkt.param_sets:
                    cfg_buf = bytearray(struct.pack("<BBHHB", PKT_VIDEO_CONFIG, cid, pkt.width, pkt.height, len(pkt.param_sets)))
                    for ps in pkt.param_sets:
                        cfg_buf.extend(struct.pack("<H", len(ps)))
                        cfg_buf.extend(ps)
                    cfg_bytes = bytes(cfg_buf)
                    if cfg_bytes != state["last_cfg_sig"]:
                        state["last_cfg_sig"] = cfg_bytes
                    enqueue_tcp(cfg_bytes)

                use_udp = _should_use_udp_fec()
                state["using_udp_fec"] = use_udp

                if use_udp:
                    if udp_tx_queue.full() and not pkt.is_keyframe:
                        try:
                            udp_tx_queue.get_nowait()
                        except std_queue.Empty:
                            pass
                    try:
                        udp_tx_queue.put_nowait(pkt)
                    except std_queue.Full:
                        pass
                else:
                    flags = (1 if pkt.is_keyframe else 0) | (2 if cid == 2 else 0)
                    hdr = struct.pack("<BBHHQ", PKT_VIDEO_FRAME, flags, pkt.width & 0xFFFF, pkt.height & 0xFFFF, pkt.pts_us)
                    enqueue_tcp(hdr + pkt.data)

                fps_win_count += 1
                dt = time.monotonic() - fps_win_start
                if dt >= 1.0:
                    state["encoded_fps_x10"] = int(round((fps_win_count / dt) * 10))
                    fps_win_count = 0
                    fps_win_start = time.monotonic()

            try:
                while not client_stop.is_set() and not self._stop.is_set():
                    try:
                        item = yuv_queue.get(timeout=0.05)
                    except std_queue.Empty:
                        continue
                    if item is None:
                        break
                    vf_yuv, tw, th, force_key = item
                    encoder.set_codec(sess.codec)
                    if force_key:
                        encoder.force_keyframe()
                    try:
                        pkt = encoder.encode_yuv(
                            vf_yuv,
                            tw,
                            th,
                            sess.fps,
                            sess.quality,
                            bitrate_mbps=sess.user_bitrate_mbps,
                        )
                    except Exception as exc:
                        logger.warning("Native encode error: %s", exc)
                        encoder.reset()
                        continue
                    _emit(pkt)
            except Exception:
                logger.exception("Encode thread error")

        tcp_tx_th = threading.Thread(target=tcp_tx_thread, daemon=True, name="Native-TCP-TX")
        udp_tx_th = threading.Thread(target=udp_fec_tx_thread, daemon=True, name="Native-UDP-FEC-TX")
        cap_th = threading.Thread(target=capture_thread, daemon=True, name="Native-Capture")
        enc_th = threading.Thread(target=encode_thread, daemon=True, name="Native-Encode")
        tcp_tx_th.start()
        udp_tx_th.start()
        cap_th.start()
        enc_th.start()

        rx_cap = ScreenCapturer()
        btn_names = ("left", "right", "middle")
        act_names = ("down", "up", "click", "dblclick")
        key_acts = ("down", "up", "tap")

        try:
            while not client_stop.is_set() and not self._stop.is_set():
                lh = _recv_exact(conn, 4)
                if not lh:
                    break
                mlen = struct.unpack("<I", lh)[0]
                if mlen == 0 or mlen > 65536:
                    break
                data = _recv_exact(conn, mlen)
                if not data or len(data) < 5:
                    break

                ptype = data[0]
                if ptype == PKT_HELLO and len(data) >= 18:
                    c_id, mw, f_val, q_val, c_ts = struct.unpack_from("<BHBBQ", data, 5)
                    want_c = "hevc" if c_id == 2 else "h264"
                    changed = (want_c != sess.codec or mw != sess.max_width or f_val != sess.fps or q_val != sess.quality)
                    sess.codec = want_c
                    sess.max_width = mw
                    sess.fps = max(30, min(120, f_val))
                    sess.quality = max(50, min(95, q_val))
                    if changed:
                        state["force_idr"] = True
                    mode_flag = 1 if state["using_udp_fec"] else 0
                    enqueue_tcp(struct.pack("<BQHB", PKT_PONG, c_ts, state["encoded_fps_x10"], mode_flag))

                elif ptype == PKT_REQUEST_IDR:
                    state["force_idr"] = True

                elif ptype == PKT_SWITCH_MONITOR and len(data) >= 6:
                    sess.monitor = int(data[5])
                    _GLOBAL_GPU_PUMP.set_monitor(sess.monitor)
                    state["force_idr"] = True

                elif ptype == PKT_STREAM_OPTIONS and len(data) >= 8:
                    t_pref, fec_pct, br_mbps = struct.unpack_from("<BBB", data, 5)
                    sess.transport_pref = int(t_pref)
                    sess.fec_percent = max(10, min(40, int(fec_pct)))
                    state["dynamic_fec_pct"] = sess.fec_percent
                    sess.user_bitrate_mbps = max(0, min(60, int(br_mbps)))
                    state["force_idr"] = True

                elif ptype == PKT_CLIENT_STATS and len(data) >= 13:
                    # Zero-restart smooth FEC adaptation ONLY (NEVER destroys/rebuilds hevc_amf!)
                    _recv_fps_x10, fec_rec, dropped, _rtt_ms = struct.unpack_from("<HHHH", data, 5)
                    if dropped >= 2:
                        state["dynamic_fec_pct"] = min(35, max(sess.fec_percent, state["dynamic_fec_pct"] + 4))
                    elif dropped == 0 and fec_rec == 0 and state["dynamic_fec_pct"] > sess.fec_percent:
                        state["dynamic_fec_pct"] = max(sess.fec_percent, state["dynamic_fec_pct"] - 2)

                elif ptype == PKT_MOUSE_ABS and len(data) >= 14:
                    mon, nx, ny = struct.unpack_from("<Bff", data, 5)
                    rect = rx_cap.get_monitor_rect(mon or sess.monitor)
                    self._input.move_abs_monitor(nx, ny, rect)

                elif ptype == PKT_MOUSE_REL and len(data) >= 13:
                    dx, dy = struct.unpack_from("<ff", data, 5)
                    self._input.move_rel(dx, dy)

                elif ptype == PKT_MOUSE_BUTTON and len(data) >= 16:
                    mon, btn_i, act_i, nx, ny = struct.unpack_from("<BBBff", data, 5)
                    if 0.0 <= nx <= 1.0 and 0.0 <= ny <= 1.0:
                        rect = rx_cap.get_monitor_rect(mon or sess.monitor)
                        self._input.move_abs_monitor(nx, ny, rect)
                    btn = btn_names[btn_i] if btn_i < len(btn_names) else "left"
                    act = act_names[act_i] if act_i < len(act_names) else "click"
                    self._input.mouse_button(btn, act)

                elif ptype == PKT_MOUSE_WHEEL and len(data) >= 13:
                    dx, dy = struct.unpack_from("<ff", data, 5)
                    self._input.mouse_wheel(dx=dx, dy=dy)

                elif ptype == PKT_KEY and len(data) >= 8:
                    act_i, vk = struct.unpack_from("<BH", data, 5)
                    act = key_acts[act_i] if act_i < len(key_acts) else "tap"
                    self._send_raw_vk(vk, act)

                elif ptype == PKT_HOTKEY and len(data) >= 6:
                    cnt = data[5]
                    if len(data) >= 6 + cnt * 2:
                        vks = list(struct.unpack_from(f"<{cnt}H", data, 6))
                        self._send_raw_vk_hotkey(vks)

                elif ptype == PKT_UNICODE_TEXT and len(data) >= 7:
                    tlen = struct.unpack_from("<H", data, 5)[0]
                    if len(data) >= 7 + tlen:
                        txt = data[7 : 7 + tlen].decode("utf-8", errors="ignore")
                        if txt:
                            self._input.send_unicode_text(txt)
        finally:
            client_stop.set()
            _GLOBAL_GPU_PUMP.release_client()
            try:
                yuv_queue.put_nowait(None)
            except Exception:
                pass
            try:
                tcp_tx_queue.put_nowait(None)
            except Exception:
                pass
            try:
                udp_tx_queue.put_nowait(None)
            except Exception:
                pass
            try:
                conn.close()
            except Exception:
                pass
            cap_th.join(timeout=2.0)
            enc_th.join(timeout=2.0)
            tcp_tx_th.join(timeout=2.0)
            udp_tx_th.join(timeout=2.0)
            self._input.release_all_modifiers()
            logger.info("Native iPad client disconnected from %s", addr[0])
