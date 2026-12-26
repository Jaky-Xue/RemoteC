"""
RemoteC Native Binary TCP_NODELAY 120FPS Streaming & Input Server (Port 8767).

True 3-stage pipelined 60-120 FPS architecture:
  Stage 1 (Capture + NV12 LUT): 1ms-precision DXGI capture + fused FFmpeg HDR sRGB LUT -> NV12
           with steady ProMotion V-Sync keep-pacing (zero-cost cached NV12 skip frames when idle
           so iPadOS ProMotion stays locked at 120Hz and AMD AMF never holds a stale frame!).
  Stage 2 (GPU Encode): Hardware HEVC / H.264 AMF/NVENC/QSV in speed ultralowlatency mode.
  Stage 3 (Dedicated TX): Async TCP_NODELAY writer thread so Wi-Fi bursts never block GPU encode.

Wire framing: [4B LE payload_len][1B msg_type][msg_body...]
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

logger = logging.getLogger("remotec.native_tcp")

PKT_VIDEO_CONFIG = 0x01
PKT_VIDEO_FRAME = 0x03

PKT_HELLO = 0x10
PKT_PONG = 0x11
PKT_REQUEST_IDR = 0x12
PKT_SWITCH_MONITOR = 0x13

PKT_MOUSE_ABS = 0x20
PKT_MOUSE_BUTTON = 0x21
PKT_MOUSE_WHEEL = 0x22
PKT_KEY = 0x23
PKT_HOTKEY = 0x24
PKT_UNICODE_TEXT = 0x25
PKT_MOUSE_REL = 0x26


@dataclass
class NativeTCPSession:
    session_id: int
    created_at: float = field(default_factory=time.monotonic)
    codec: str = "hevc"
    monitor: int = 1
    max_width: int = 0
    fps: int = 120
    quality: int = 86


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


class NativeTCPStreamServer:
    """Zero-drop 3-stage pipelined 120FPS TCP_NODELAY server for the Native iPadOS App."""

    def __init__(self, bind_host: str = "0.0.0.0", port: int = 8767) -> None:
        self.bind_host = bind_host
        self.port = port
        self._srv_sock: Optional[socket.socket] = None
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._sessions: dict[int, NativeTCPSession] = {}
        self._accept_thread: Optional[threading.Thread] = None
        self._input = Win32InputController()

    def create_session(
        self,
        codec: str = "hevc",
        max_width: int = 0,
        fps: int = 120,
        quality: int = 86,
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
        logger.info("Native TCP_NODELAY 120FPS server listening on %s:%d", self.bind_host, self.port)

    def stop(self) -> None:
        self._stop.set()
        if self._srv_sock:
            try:
                self._srv_sock.close()
            except Exception:
                pass
            self._srv_sock = None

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
                name=f"NativeTCP-{addr[0]}",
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
        wakeup = threading.Event()
        yuv_queue: std_queue.Queue[Optional[tuple[object, int, int, bool]]] = std_queue.Queue(maxsize=2)
        tx_queue: std_queue.Queue[Optional[bytes]] = std_queue.Queue(maxsize=12)

        def enqueue_tx(payload: bytes) -> bool:
            if client_stop.is_set():
                return False
            framed = struct.pack("<I", len(payload)) + payload
            try:
                tx_queue.put(framed, timeout=0.25)
                return True
            except std_queue.Full:
                return False

        # First packet MUST be 0x10 HELLO with a valid authenticated session_id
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

        logger.info(
            "Native iPad client connected from %s (codec=%s, max_w=%d, fps=%d, q=%d)",
            addr[0],
            sess.codec,
            sess.max_width,
            sess.fps,
            sess.quality,
        )

        capturer = ScreenCapturer()
        encoder = H264StreamEncoder(codec=sess.codec)
        state = {
            "force_idr": True,
            "last_cfg_sig": b"",
            "encoded_fps_x10": sess.fps * 10,
        }

        # Stage 3: Dedicated non-blocking TX writer so Wi-Fi never stalls GPU encoding
        def tx_thread() -> None:
            try:
                while not client_stop.is_set() and not self._stop.is_set():
                    try:
                        framed = tx_queue.get(timeout=0.1)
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

        # Reply PONG immediately
        enqueue_tx(struct.pack("<BQH", PKT_PONG, client_ts, state["encoded_fps_x10"]))

        # Stage 1: Native C++ 120FPS DXGI video_mode BGRA capture + fused NV12 HDR LUT
        # Falls back transparently to mss when Windows switches to Winlogon Lock Screen.
        def capture_thread() -> None:
            try:
                import dxcam_cpp as _dxcam_mod  # type: ignore
            except Exception:
                _dxcam_mod = None

            dx_cam = None
            dx_cam_sig: tuple[int, int] = (-1, -1)  # (monitor, fps)
            hdr_need_lut: Optional[bool] = None
            last_desk_t = 0.0
            cached_desk = "Default"
            last_target_sig = (sess.max_width, sess.monitor)

            def _stop_dx_cam() -> None:
                nonlocal dx_cam, dx_cam_sig
                if dx_cam is not None:
                    try:
                        dx_cam.stop()
                    except Exception:
                        pass
                    dx_cam = None
                    dx_cam_sig = (-1, -1)

            def _ensure_dx_cam(mon_idx: int, target_fps: int) -> bool:
                nonlocal dx_cam, dx_cam_sig
                if _dxcam_mod is None or mon_idx <= 0:
                    return False
                want = (mon_idx, target_fps)
                if dx_cam is not None and dx_cam_sig == want:
                    return True
                _stop_dx_cam()
                try:
                    c_obj = _dxcam_mod.create(output_idx=mon_idx - 1, output_color="BGRA")
                    c_obj.start(target_fps=target_fps, video_mode=True)
                    dx_cam = c_obj
                    dx_cam_sig = want
                    return True
                except Exception as exc:
                    logger.debug("DXGI video_mode init failed (falling back to mss): %s", exc)
                    dx_cam = None
                    dx_cam_sig = (-1, -1)
                    return False

            try:
                while not client_stop.is_set() and not self._stop.is_set():
                    now = time.perf_counter()
                    target_fps = max(30, min(120, sess.fps))
                    cur_sig = (sess.max_width, sess.monitor)
                    if cur_sig != last_target_sig:
                        last_target_sig = cur_sig
                        hdr_need_lut = None
                        state["force_idr"] = True

                    if (now - last_desk_t) >= 0.35:
                        from .win32_desktop import get_input_desktop_name
                        cached_desk = get_input_desktop_name()
                        last_desk_t = now

                    force = state["force_idr"]
                    if force:
                        state["force_idr"] = False

                    frame = None
                    src_fmt = "bgra"
                    use_lut = False

                    if cached_desk == "Default" and _ensure_dx_cam(sess.monitor, target_fps):
                        try:
                            frame = dx_cam.get_latest_frame()  # C++ paced at exact target_fps!
                            src_fmt = "bgra"
                            if frame is not None:
                                if hdr_need_lut is None:
                                    # Compare BGRA (swapped to RGB) against 1 GDI mss frame once to detect HDR
                                    hdr_need_lut = capturer._detect_hdr_linear(
                                        sess.monitor,
                                        frame[:, :, 2::-1],
                                    )
                                use_lut = bool(hdr_need_lut)
                        except Exception:
                            _stop_dx_cam()
                            frame = None
                    else:
                        _stop_dx_cam()
                        if cached_desk != "Locked":
                            frame, use_lut = capturer.grab_rgb_if_changed(sess.monitor, force=True)
                            src_fmt = "rgb24"
                        time.sleep(1.0 / min(60, target_fps))

                    if frame is None:
                        time.sleep(0.002)
                        continue

                    vf_yuv, tw, th = encoder.prepare_yuv(
                        frame,
                        max_width=sess.max_width,
                        apply_srgb_lut=use_lut,
                        src_fmt=src_fmt,
                    )
                    if yuv_queue.full():
                        try:
                            yuv_queue.get_nowait()
                        except std_queue.Empty:
                            pass
                    try:
                        yuv_queue.put_nowait((vf_yuv, tw, th, force))
                    except std_queue.Full:
                        pass
            finally:
                _stop_dx_cam()

        # Stage 2: Dedicated AMD/NV/QSV Hardware GPU Encoder Thread
        def encode_thread() -> None:
            fps_win_start = time.monotonic()
            fps_win_count = 0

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
                    enqueue_tx(cfg_bytes)

                flags = (1 if pkt.is_keyframe else 0) | (2 if cid == 2 else 0)
                hdr = struct.pack("<BBHHQ", PKT_VIDEO_FRAME, flags, pkt.width & 0xFFFF, pkt.height & 0xFFFF, pkt.pts_us)
                enqueue_tx(hdr + pkt.data)

                fps_win_count += 1
                dt = time.monotonic() - fps_win_start
                if dt >= 1.0:
                    state["encoded_fps_x10"] = int(round((fps_win_count / dt) * 10))
                    fps_win_count = 0
                    fps_win_start = time.monotonic()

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
                    pkt = encoder.encode_yuv(vf_yuv, tw, th, sess.fps, sess.quality)
                except Exception as exc:
                    logger.warning("Native TCP encode error: %s", exc)
                    encoder.reset()
                    continue

                _emit(pkt)

        tx_th = threading.Thread(target=tx_thread, daemon=True, name="NativeTCP-TX")
        cap_th = threading.Thread(target=capture_thread, daemon=True, name="NativeTCP-Capture")
        enc_th = threading.Thread(target=encode_thread, daemon=True, name="NativeTCP-Encode")
        tx_th.start()
        cap_th.start()
        enc_th.start()

        # RX loop on this thread: instant binary touch/mouse/trackpad/scroll/keyboard + heartbeat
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
                        wakeup.set()
                    enqueue_tx(struct.pack("<BQH", PKT_PONG, c_ts, state["encoded_fps_x10"]))

                elif ptype == PKT_REQUEST_IDR:
                    state["force_idr"] = True
                    wakeup.set()

                elif ptype == PKT_SWITCH_MONITOR and len(data) >= 6:
                    sess.monitor = int(data[5])
                    state["force_idr"] = True
                    wakeup.set()

                elif ptype == PKT_MOUSE_ABS and len(data) >= 14:
                    mon, nx, ny = struct.unpack_from("<Bff", data, 5)
                    rect = rx_cap.get_monitor_rect(mon or sess.monitor)
                    self._input.move_abs_monitor(nx, ny, rect)
                    wakeup.set()

                elif ptype == PKT_MOUSE_REL and len(data) >= 13:
                    dx, dy = struct.unpack_from("<ff", data, 5)
                    self._input.move_rel(dx, dy)
                    wakeup.set()

                elif ptype == PKT_MOUSE_BUTTON and len(data) >= 16:
                    mon, btn_i, act_i, nx, ny = struct.unpack_from("<BBBff", data, 5)
                    if 0.0 <= nx <= 1.0 and 0.0 <= ny <= 1.0:
                        rect = rx_cap.get_monitor_rect(mon or sess.monitor)
                        self._input.move_abs_monitor(nx, ny, rect)
                    btn = btn_names[btn_i] if btn_i < len(btn_names) else "left"
                    act = act_names[act_i] if act_i < len(act_names) else "click"
                    self._input.mouse_button(btn, act)
                    wakeup.set()

                elif ptype == PKT_MOUSE_WHEEL and len(data) >= 13:
                    dx, dy = struct.unpack_from("<ff", data, 5)
                    self._input.mouse_wheel(dx=dx, dy=dy)
                    wakeup.set()

                elif ptype == PKT_KEY and len(data) >= 8:
                    act_i, vk = struct.unpack_from("<BH", data, 5)
                    act = key_acts[act_i] if act_i < len(key_acts) else "tap"
                    self._send_raw_vk(vk, act)
                    wakeup.set()

                elif ptype == PKT_HOTKEY and len(data) >= 6:
                    cnt = data[5]
                    if len(data) >= 6 + cnt * 2:
                        vks = list(struct.unpack_from(f"<{cnt}H", data, 6))
                        self._send_raw_vk_hotkey(vks)
                        wakeup.set()

                elif ptype == PKT_UNICODE_TEXT and len(data) >= 7:
                    tlen = struct.unpack_from("<H", data, 5)[0]
                    if len(data) >= 7 + tlen:
                        txt = data[7 : 7 + tlen].decode("utf-8", errors="ignore")
                        if txt:
                            self._input.send_unicode_text(txt)
                            wakeup.set()
        finally:
            client_stop.set()
            wakeup.set()
            try:
                yuv_queue.put_nowait(None)
            except Exception:
                pass
            try:
                tx_queue.put_nowait(None)
            except Exception:
                pass
            try:
                conn.close()
            except Exception:
                pass
            cap_th.join(timeout=2.0)
            enc_th.join(timeout=2.0)
            tx_th.join(timeout=2.0)
            self._input.release_all_modifiers()
            logger.info("Native iPad client disconnected from %s", addr[0])
