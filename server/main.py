from __future__ import annotations

import argparse
import asyncio
import base64
import ctypes
import io
import json
import logging
import queue as std_queue
import struct
import threading
import time
from dataclasses import asdict
from pathlib import Path
from typing import Any, Optional

import qrcode
import uvicorn
from fastapi import Depends, FastAPI, HTTPException, Query, Request, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from .audio_capture import AudioLoopbackHub
from .audio_codec import encode_stereo_ima_adpcm
from .auth import AuthManager
from .camera_capture import CameraSession, list_camera_devices
from .config import BUNDLE_ROOT, CONFIG_PATH, PROJECT_ROOT, AppConfig, get_lan_ips, get_tailscale_ip, load_config, save_config
from .files_api import build_files_router
from .h264_encoder import H264StreamEncoder
from .screen_capture import ScreenCapturer, enable_dpi_awareness
from .tls_util import ensure_self_signed_cert
from .native_stream import NativeTCPStreamServer
from .udp_streamer import NativeUDPServer
from .win32_desktop import (
    get_privilege_status,
    get_wol_info,
    is_system_account,
    send_wol_packet,
    set_keep_awake,
)
from .win32_input import Win32InputController
from .win32_system import (
    get_clipboard_text,
    get_system_metrics,
    perform_media_action,
    perform_power_action,
    set_clipboard_text,
    set_volume_state,
)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger("remotec")

STATIC_DIR = BUNDLE_ROOT / "server" / "static"
if not STATIC_DIR.exists():
    STATIC_DIR = Path(__file__).resolve().parent / "static"


class LoginReq(BaseModel):
    pin: str


class VolumeReq(BaseModel):
    level: Optional[int] = None
    muted: Optional[bool] = None


class MediaReq(BaseModel):
    action: str


class PowerReq(BaseModel):
    action: str


class ClipboardReq(BaseModel):
    text: str
    auto_paste: bool = False


class PinChangeReq(BaseModel):
    new_pin: str


class KeepAwakeReq(BaseModel):
    enabled: bool


class UnlockReq(BaseModel):
    windows_pin: str


class WolReq(BaseModel):
    mac: str
    broadcast_ip: str = "255.255.255.255"


class NativeSessionReq(BaseModel):
    codec: str = "hevc"
    max_width: int = 0
    fps: int = 120
    quality: int = 88
    monitor: int = 1


def _make_qr_data_url(text: str) -> str:
    qr = qrcode.QRCode(border=2, box_size=6)
    qr.add_data(text)
    qr.make(fit=True)
    img = qr.make_image(fill_color="#0f172a", back_color="#ffffff")
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    b64 = base64.b64encode(buf.getvalue()).decode("ascii")
    return f"data:image/png;base64,{b64}"


def _print_startup_banner(cfg: AppConfig, use_https: bool) -> None:
    try:
        import sys
        if hasattr(sys.stdout, "reconfigure"):
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        scheme = "https" if use_https else "http"
        ips = get_lan_ips()
        primary_url = f"{scheme}://{ips[0]}:{cfg.port}"

        print("\n" + "=" * 62)
        print("  RemoteC · iPad / iOS 远程控制服务已启动")
        print("=" * 62)
        print(f"  设备名称   : {cfg.device_name}")
        print(f"  局域网地址 : {primary_url}")
        for extra in ips[1:]:
            print(f"  备用地址   : {scheme}://{extra}:{cfg.port}")
        if cfg.public_url:
            print(f"  公网地址   : {cfg.public_url}")
        print(f"  访问 PIN   : {cfg.pin}")
        print(f"  配置文件   : {CONFIG_PATH}")
        print("-" * 62)
        print("  用 iPad / iPhone 相机扫描下方二维码，Safari 打开即可控制：")
        print("  （点击 Safari 分享 -> 添加到主屏幕，可全屏像原生 App 一样使用）")
        print("-" * 62)

        try:
            qr = qrcode.QRCode(border=1)
            qr.add_data(primary_url)
            qr.make(fit=True)
            qr.print_ascii(invert=True)
        except Exception:
            pass
        print("=" * 62 + "\n", flush=True)
    except Exception:
        pass


def create_app(cfg: Optional[AppConfig] = None, use_https: bool = False) -> FastAPI:
    enable_dpi_awareness()
    config = cfg or load_config()
    auth = AuthManager(config)
    capturer = ScreenCapturer()
    input_ctrl = Win32InputController()
    audio_hub = AudioLoopbackHub()
    tcp_stream_server = NativeTCPStreamServer(
        bind_host=config.host,
        port=config.native_tcp_port,
        udp_port=config.udp_port,
        http_port=config.port,
        device_name=config.device_name,
        https_enabled=use_https,
    )
    require_auth = auth.dependency()

    app = FastAPI(title="RemoteC Server", version="2.2.0")

    @app.on_event("startup")
    def _start_native_servers() -> None:
        # Unattended Tailscale readiness: keep laptop network & OS awake when running as SYSTEM service
        if is_system_account():
            try:
                set_keep_awake(True)
                logger.info("Unattended SYSTEM mode: keep-awake enabled automatically for Tailscale.")
            except Exception:
                pass
        try:
            tcp_stream_server.start()
        except Exception as exc:
            logger.warning("Native dual-channel stream server could not start: %s", exc)

    @app.on_event("shutdown")
    def _stop_native_servers() -> None:
        tcp_stream_server.stop()

    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_credentials=False,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    app.include_router(build_files_router(config, require_auth))

    # --- Public Auth & Health ---

    @app.get("/api/health")
    def health() -> dict[str, Any]:
        return {
            "ok": True,
            "name": "RemoteC",
            "version": "3.0.0",
            "device_name": config.device_name,
            "tailscale_ip": get_tailscale_ip(),
        }

    @app.post("/api/auth/login")
    def login(req: LoginReq, request: Request) -> dict[str, Any]:
        token = auth.verify_pin(req.pin, request)
        return {
            "ok": True,
            "token": token,
            "device_name": config.device_name,
        }

    @app.post("/api/native/session")
    def create_native_session(
        req: NativeSessionReq,
        _: str = Depends(require_auth),
    ) -> dict[str, Any]:
        monitors = [asdict(m) for m in capturer.list_monitors()]
        mon_idx = req.monitor if any(m["index"] == req.monitor for m in monitors) else (monitors[0]["index"] if monitors else 1)
        sess_tcp = tcp_stream_server.create_session(
            codec=req.codec,
            max_width=req.max_width,
            fps=req.fps,
            quality=req.quality,
            monitor=mon_idx,
        )
        return {
            "ok": True,
            "session_id": sess_tcp.session_id,
            "udp_port": config.udp_port,
            "tcp_port": config.native_tcp_port,
            "device_name": config.device_name,
            "monitors": monitors,
            "codec": sess_tcp.codec,
            "fps": sess_tcp.fps,
            "max_width": sess_tcp.max_width,
            "quality": sess_tcp.quality,
        }

    @app.get("/api/auth/verify")
    def verify_session(_: str = Depends(require_auth)) -> dict[str, Any]:
        return {"ok": True, "device_name": config.device_name}

    # --- Authenticated Info & System Controls ---

    @app.get("/api/info")
    def server_info(_: str = Depends(require_auth)) -> dict[str, Any]:
        scheme = "https" if use_https else "http"
        ips = get_lan_ips()
        urls = [f"{scheme}://{ip}:{config.port}" for ip in ips]
        primary_url = urls[0]
        monitors = [asdict(m) for m in capturer.list_monitors()]
        audio_fmt = audio_hub.probe_default_loopback() if config.audio_enabled else None

        return {
            "device_name": config.device_name,
            "lan_urls": urls,
            "public_url": config.public_url,
            "qr_data_url": _make_qr_data_url(primary_url),
            "public_qr_data_url": _make_qr_data_url(config.public_url) if config.public_url else None,
            "monitors": monitors,
            "audio": {
                "enabled": config.audio_enabled,
                "available": audio_fmt is not None,
                "device_name": audio_fmt.device_name if audio_fmt else None,
                "sample_rate": audio_fmt.sample_rate if audio_fmt else None,
                "channels": audio_fmt.channels if audio_fmt else None,
                "error": audio_hub.last_error,
            },
            "defaults": {
                "fps": config.default_fps,
                "quality": config.default_quality,
                "max_width": config.default_max_width,
            },
            "capabilities": {
                "power_actions": config.allow_power_actions,
                "file_transfer": config.allow_file_transfer,
            },
        }

    @app.get("/api/system/status")
    def system_status(_: str = Depends(require_auth)) -> dict[str, Any]:
        return get_system_metrics()

    @app.post("/api/system/volume")
    def system_volume(req: VolumeReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        return set_volume_state(level=req.level, muted=req.muted)

    @app.post("/api/system/media")
    def system_media(req: MediaReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        ok = perform_media_action(input_ctrl, req.action)
        if not ok:
            raise HTTPException(status_code=400, detail=f"未知媒体指令: {req.action}")
        return {"ok": True}

    @app.post("/api/system/power")
    def system_power(req: PowerReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        if not config.allow_power_actions:
            raise HTTPException(status_code=403, detail="服务端已禁用电源控制")
        ok, msg = perform_power_action(req.action)
        if not ok:
            raise HTTPException(status_code=400, detail=msg)
        return {"ok": True, "message": msg}

    @app.get("/api/clipboard")
    def read_clipboard(_: str = Depends(require_auth)) -> dict[str, Any]:
        return {"text": get_clipboard_text()}

    @app.post("/api/clipboard")
    def write_clipboard(req: ClipboardReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        ok = set_clipboard_text(req.text)
        if not ok:
            raise HTTPException(status_code=500, detail="写入电脑剪贴板失败")
        if req.auto_paste:
            time.sleep(0.05)
            input_ctrl.send_hotkey(["ctrl", "v"])
        return {"ok": True}

    @app.post("/api/settings/pin")
    def change_pin(req: PinChangeReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        new_pin = req.new_pin.strip()
        if len(new_pin) < 4 or len(new_pin) > 32:
            raise HTTPException(status_code=400, detail="访问密码/PIN 长度需在 4~32 个字符之间")
        config.pin = new_pin
        save_config(config)
        return {"ok": True}

    @app.get("/api/system/power-info")
    def system_power_info(_: str = Depends(require_auth)) -> dict[str, Any]:
        return {
            "privilege": get_privilege_status(),
            "wol_adapters": get_wol_info(),
        }

    @app.post("/api/system/keep-awake")
    def system_keep_awake(req: KeepAwakeReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        active = set_keep_awake(req.enabled)
        return {
            "ok": True,
            "keep_awake": active,
            "message": "已开启防休眠常驻（息屏后电脑仍保持在线）" if active else "已恢复系统默认休眠策略",
        }

    @app.post("/api/system/wake-screen")
    def system_wake_screen(_: str = Depends(require_auth)) -> dict[str, Any]:
        # Gently nudge mouse + tap Shift to wake turned-off display immediately
        input_ctrl.move_rel(2, 0)
        time.sleep(0.02)
        input_ctrl.move_rel(-2, 0)
        input_ctrl.send_key("ShiftLeft", "tap")
        return {"ok": True, "message": "已发送屏幕唤醒信号"}

    @app.post("/api/system/unlock")
    def system_unlock(req: UnlockReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        priv = get_privilege_status()
        if not priv["can_control_lockscreen"] and priv["is_locked"]:
            raise HTTPException(
                status_code=403,
                detail="当前为普通用户模式，无法穿透 Windows 锁屏界面。请右键以管理员身份运行 install_service.bat 安装系统级服务后再使用远程解锁。",
            )
        win_pin = req.windows_pin
        if not win_pin:
            raise HTTPException(status_code=400, detail="请输入 Windows 开机 PIN 或密码")
        # 1. Dismiss lock screen cover wallpaper
        input_ctrl.move_rel(2, 0)
        input_ctrl.send_key("Space", "tap")
        time.sleep(0.55)
        # 2. Type Windows PIN / password + Enter
        input_ctrl.send_unicode_text(win_pin)
        time.sleep(0.08)
        input_ctrl.send_key("Enter", "tap")
        return {"ok": True, "message": "已向锁屏界面发送解锁指令"}

    @app.post("/api/system/wol")
    def system_wol(req: WolReq, _: str = Depends(require_auth)) -> dict[str, Any]:
        try:
            send_wol_packet(req.mac, req.broadcast_ip)
            return {"ok": True, "message": f"已向 {req.mac} 发送 Wake-on-LAN 唤醒魔术包"}
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"发送唤醒包失败: {exc}")

    @app.get("/api/camera/list")
    def camera_list(_: str = Depends(require_auth)) -> dict[str, Any]:
        return {"devices": list_camera_devices()}

    @app.post("/api/camera/open-app")
    def camera_open_app(_: str = Depends(require_auth)) -> dict[str, Any]:
        import subprocess
        try:
            subprocess.Popen(["explorer.exe", "microsoft.windows.camera:"])
            return {"ok": True, "message": "已在电脑上打开 Windows 相机应用"}
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"打开相机应用失败: {exc}")

    # Shared wakeup event so dedicated /ws/input events immediately wake active video producer threads
    global_input_wakeup = threading.Event()
    active_monitor_holder = {"monitor": 1}

    # --- WebSocket: Dedicated Ultra-Low-Latency Input Channel (Zero Video Contention!) ---

    @app.websocket("/ws/input")
    async def ws_input(ws: WebSocket, token: Optional[str] = Query(default=None)):
        if not auth.verify_token(token):
            await ws.close(code=4401, reason="Unauthorized")
            return

        await ws.accept()
        input_capturer = ScreenCapturer()
        try:
            while True:
                raw_msg = await ws.receive_text()
                msg = json.loads(raw_msg)
                mtype = msg.get("type")

                if mtype == "mouse_move_abs":
                    mon = int(msg.get("monitor", active_monitor_holder["monitor"]))
                    rect = input_capturer.get_monitor_rect(mon)
                    input_ctrl.move_abs_monitor(float(msg["nx"]), float(msg["ny"]), rect)
                    global_input_wakeup.set()

                elif mtype == "mouse_move_rel":
                    input_ctrl.move_rel(float(msg.get("dx", 0)), float(msg.get("dy", 0)))
                    global_input_wakeup.set()

                elif mtype == "mouse_button":
                    if "nx" in msg and "ny" in msg:
                        mon = int(msg.get("monitor", active_monitor_holder["monitor"]))
                        rect = input_capturer.get_monitor_rect(mon)
                        input_ctrl.move_abs_monitor(float(msg["nx"]), float(msg["ny"]), rect)
                    input_ctrl.mouse_button(
                        str(msg.get("button", "left")),
                        str(msg.get("action", "click")),
                    )
                    global_input_wakeup.set()

                elif mtype == "mouse_wheel":
                    input_ctrl.mouse_wheel(
                        dx=float(msg.get("dx", 0)),
                        dy=float(msg.get("dy", 0)),
                    )
                    global_input_wakeup.set()

                elif mtype == "key":
                    input_ctrl.send_key(
                        str(msg.get("code", "")),
                        str(msg.get("action", "tap")),
                    )
                    global_input_wakeup.set()

                elif mtype == "hotkey":
                    keys = msg.get("keys", [])
                    if isinstance(keys, list):
                        input_ctrl.send_hotkey([str(k) for k in keys])
                    global_input_wakeup.set()

                elif mtype == "text":
                    txt = str(msg.get("text", ""))
                    if msg.get("use_clipboard") and len(txt) > 0:
                        set_clipboard_text(txt)
                        time.sleep(0.03)
                        input_ctrl.send_hotkey(["ctrl", "v"])
                    else:
                        input_ctrl.send_unicode_text(txt)
                    global_input_wakeup.set()

                elif mtype == "release_keys":
                    input_ctrl.release_all_modifiers()

        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.debug("Input WS closed: %s", exc)
        finally:
            input_ctrl.release_all_modifiers()

    # --- WebSocket: Dedicated 60FPS H.264 / JPEG Video Stream & Control Channel ---

    @app.websocket("/ws/control")
    async def ws_control(ws: WebSocket, token: Optional[str] = Query(default=None)):
        if not auth.verify_token(token):
            await ws.close(code=4401, reason="Unauthorized")
            return

        await ws.accept()

        session_capturer = ScreenCapturer()
        h264_enc = H264StreamEncoder()
        monitors = session_capturer.list_monitors()
        init_mon = monitors[0].index if monitors else 0
        active_monitor_holder["monitor"] = init_mon

        state: dict[str, Any] = {
            "monitor": init_mon,
            "fps": max(30, min(120, config.default_fps)),
            "quality": max(50, min(95, config.default_quality)),
            "max_width": 0 if config.default_max_width <= 0 else max(720, min(3840, config.default_max_width)),
            "paused": False,
            "force_keyframe": True,
            "use_h264": False,
            "h264_configured_sig": "",
            "in_flight": 0,
            "last_ack_time": time.monotonic(),
        }
        send_lock = asyncio.Lock()
        loop = asyncio.get_running_loop()
        stop_thread = threading.Event()
        thread_wakeup = threading.Event()
        # Two-stage parallel pipeline: Stage 1 (DXGI + SIMD YUV) -> yuv_queue -> Stage 2 (AMD GPU h264_amf)
        # Drop stale frames ONLY pre-encode in yuv_queue; NEVER silently drop encoded H.264 P-frames in out_queue!
        yuv_queue: std_queue.Queue[Optional[tuple[Any, int, int, bool]]] = std_queue.Queue(maxsize=1)
        out_queue: asyncio.Queue[tuple[str, Any]] = asyncio.Queue(maxsize=16)

        def push_item(kind: str, payload: Any, is_h264_pframe: bool = False, drop_oldest: bool = False) -> None:
            if loop.is_closed() or stop_thread.is_set():
                return
            def _enq() -> None:
                if out_queue.full():
                    if is_h264_pframe:
                        # Never break H.264 reference chain: flush stale packets & force a clean IDR keyframe!
                        while not out_queue.empty():
                            try:
                                out_queue.get_nowait()
                            except asyncio.QueueEmpty:
                                break
                        h264_enc.force_keyframe()
                        state["force_keyframe"] = True
                        return
                    if drop_oldest:
                        try:
                            out_queue.get_nowait()
                        except asyncio.QueueEmpty:
                            pass
                try:
                    out_queue.put_nowait((kind, payload))
                except asyncio.QueueFull:
                    pass
            try:
                loop.call_soon_threadsafe(_enq)
            except Exception:
                pass

        async def safe_send_json(payload: dict[str, Any]) -> None:
            async with send_lock:
                await ws.send_text(json.dumps(payload, ensure_ascii=False))

        async def safe_send_bytes(data: bytes) -> None:
            async with send_lock:
                await ws.send_bytes(data)

        await safe_send_json(
            {
                "type": "hello",
                "device_name": config.device_name,
                "monitors": [asdict(m) for m in monitors],
                "h264_available": h264_enc.available,
                "desktop_state": get_privilege_status(),
                "stream": {
                    "monitor": state["monitor"],
                    "fps": state["fps"],
                    "quality": state["quality"],
                    "max_width": state["max_width"],
                },
            }
        )

        # Stage 2 Thread: AMD Radeon 860M Hardware GPU H.264 Encoder (runs in parallel with capture/LUT!)
        # Includes automatic 1-frame tail flush for h264_amf so the final UI state after a click/scroll
        # NEVER stays stuck inside the AMD GPU 1-frame pipeline buffer!
        def h264_encode_thread() -> None:
            last_item: Optional[tuple[Any, int, int]] = None
            needs_amf_flush = False

            def _emit_packet(pkt) -> None:
                if pkt is None or not pkt.data:
                    return
                sig = f"{pkt.codec_string}:{pkt.width}x{pkt.height}:{pkt.avcc_b64 or ''}"
                if pkt.is_keyframe and pkt.avcc_b64 and sig != state["h264_configured_sig"]:
                    state["h264_configured_sig"] = sig
                    push_item(
                        "json",
                        {
                            "type": "h264_config",
                            "codec": pkt.codec_string,
                            "width": pkt.width,
                            "height": pkt.height,
                            "avcc_b64": pkt.avcc_b64,
                            "encoder": pkt.encoder_name,
                        },
                    )
                flags = 1 if pkt.is_keyframe else 0
                header = struct.pack(
                    "<BBHHQ",
                    4,
                    flags,
                    pkt.width & 0xFFFF,
                    pkt.height & 0xFFFF,
                    pkt.pts_us,
                )
                push_item("bytes", header + pkt.data, is_h264_pframe=not pkt.is_keyframe)

            while not stop_thread.is_set():
                # Use short 12ms timeout when AMF holds an unflushed latest frame; 50ms when idle
                timeout = 0.012 if needs_amf_flush else 0.05
                try:
                    item = yuv_queue.get(timeout=timeout)
                except std_queue.Empty:
                    if needs_amf_flush and last_item is not None and state["use_h264"] and not stop_thread.is_set():
                        # Screen settled -> push the latest YUV frame once more to immediately flush
                        # the real final frame out of AMD AMF's 1-frame internal GPU pipeline!
                        needs_amf_flush = False
                        vf_yuv, tw, th = last_item
                        try:
                            pkt = h264_enc.encode_yuv(vf_yuv, tw, th, state["fps"], state["quality"])
                            _emit_packet(pkt)
                        except Exception as exc:
                            logger.debug("AMF tail flush error: %s", exc)
                    continue

                if item is None:
                    break
                vf_yuv, tw, th, force_key = item
                if not state["use_h264"] or stop_thread.is_set():
                    continue
                if force_key:
                    h264_enc.force_keyframe()
                try:
                    pkt = h264_enc.encode_yuv(vf_yuv, tw, th, state["fps"], state["quality"])
                except Exception as exc:
                    logger.warning("H.264 encode error: %s", exc)
                    h264_enc.reset()
                    needs_amf_flush = False
                    continue

                _emit_packet(pkt)
                if h264_enc.encoder_name == "h264_amf":
                    last_item = (vf_yuv, tw, th)
                    needs_amf_flush = True
                else:
                    needs_amf_flush = False

        # Stage 1 Thread: 120Hz High-Precision (1ms Windows timer) DXGI Capture + C SIMD YUV Prep
        def producer_thread() -> None:
            winmm = ctypes.windll.winmm
            winmm.timeBeginPeriod(1)
            last_priv_check = 0.0
            last_locked_state: Optional[bool] = None
            try:
                while not stop_thread.is_set():
                    if state["paused"]:
                        time.sleep(0.05)
                        continue

                    now = time.monotonic()
                    if now - last_priv_check >= 1.5:
                        last_priv_check = now
                        priv = get_privilege_status()
                        if priv["is_locked"] != last_locked_state:
                            last_locked_state = priv["is_locked"]
                            push_item("json", {"type": "desktop_state", **priv}, drop_oldest=False)
                            state["force_keyframe"] = True

                    t0 = time.monotonic()
                    force = bool(state["force_keyframe"])
                    state["force_keyframe"] = False

                    if state["use_h264"] and h264_enc.available:
                        rgb, apply_srgb_lut = session_capturer.grab_rgb_if_changed(state["monitor"], force)
                        if rgb is not None:
                            vf_yuv, tw, th = h264_enc.prepare_yuv(
                                rgb,
                                max_width=state["max_width"],
                                apply_srgb_lut=apply_srgb_lut,
                            )
                            # Always feed the newest YUV frame to GPU encoder (never queue stale frames!)
                            if yuv_queue.full():
                                try:
                                    yuv_queue.get_nowait()
                                except std_queue.Empty:
                                    pass
                            try:
                                yuv_queue.put_nowait((vf_yuv, tw, th, force))
                            except std_queue.Full:
                                pass
                    else:
                        if state["in_flight"] >= 2 and (now - state["last_ack_time"]) < 0.5:
                            thread_wakeup.wait(0.002)
                            thread_wakeup.clear()
                            continue
                        frame = session_capturer.capture(
                            state["monitor"],
                            state["max_width"],
                            state["quality"],
                            force,
                        )
                        if frame.changed and frame.jpeg_bytes:
                            if frame.is_partial:
                                header = struct.pack(
                                    "<BBHHHHHHQ",
                                    3,
                                    frame.monitor_index & 0xFF,
                                    frame.full_width & 0xFFFF,
                                    frame.full_height & 0xFFFF,
                                    frame.x & 0xFFFF,
                                    frame.y & 0xFFFF,
                                    frame.width & 0xFFFF,
                                    frame.height & 0xFFFF,
                                    frame.timestamp_ms,
                                )
                            else:
                                header = struct.pack(
                                    "<BBHHQ",
                                    1,
                                    frame.monitor_index & 0xFF,
                                    frame.full_width & 0xFFFF,
                                    frame.full_height & 0xFFFF,
                                    frame.timestamp_ms,
                                )
                            state["in_flight"] += 1
                            push_item("bytes", header + frame.jpeg_bytes, drop_oldest=True)

                    interval = 1.0 / max(30, min(120, int(state["fps"])))
                    elapsed = time.monotonic() - t0
                    remaining = interval - elapsed
                    if global_input_wakeup.is_set():
                        global_input_wakeup.clear()
                        if remaining > 0.001:
                            time.sleep(0.001)
                    elif remaining > 0.0005:
                        thread_wakeup.wait(remaining)
                        thread_wakeup.clear()
            finally:
                winmm.timeEndPeriod(1)

        async def sender_loop() -> None:
            try:
                while not stop_thread.is_set():
                    kind, payload = await out_queue.get()
                    if kind == "bytes":
                        await safe_send_bytes(payload)
                    else:
                        await safe_send_json(payload)
            except (WebSocketDisconnect, RuntimeError):
                pass
            finally:
                stop_thread.set()
                thread_wakeup.set()

        async def clipboard_watcher() -> None:
            last_clip = await asyncio.to_thread(get_clipboard_text)
            try:
                while not stop_thread.is_set():
                    await asyncio.sleep(1.5)
                    current = await asyncio.to_thread(get_clipboard_text)
                    if current and current != last_clip:
                        last_clip = current
                        await safe_send_json({"type": "clipboard_changed", "text": current[:8000]})
            except Exception:
                pass

        enc_th = threading.Thread(target=h264_encode_thread, daemon=True, name="H264GpuEncoder120FPS")
        prod_th = threading.Thread(target=producer_thread, daemon=True, name="VideoProducer120FPS")
        enc_th.start()
        prod_th.start()
        sender_task = asyncio.create_task(sender_loop())
        clip_task = asyncio.create_task(clipboard_watcher())

        try:
            while not stop_thread.is_set():
                raw_msg = await ws.receive_text()
                msg = json.loads(raw_msg)
                mtype = msg.get("type")

                if mtype == "ack":
                    state["in_flight"] = max(0, state["in_flight"] - 1)
                    state["last_ack_time"] = time.monotonic()
                    thread_wakeup.set()

                elif mtype == "client_caps":
                    want_h264 = bool(msg.get("webcodecs_h264", False)) and h264_enc.available
                    if want_h264 != state["use_h264"]:
                        state["use_h264"] = want_h264
                        state["h264_configured_sig"] = ""
                        state["in_flight"] = 0
                        h264_enc.reset()
                        session_capturer.reset_diff()
                        state["force_keyframe"] = True
                        thread_wakeup.set()

                elif mtype == "request_keyframe":
                    state["force_keyframe"] = True
                    h264_enc.force_keyframe()
                    thread_wakeup.set()

                elif mtype == "ping":
                    await safe_send_json({"type": "pong", "t": msg.get("t", 0)})

                elif mtype == "stream_config":
                    if "monitor" in msg:
                        state["monitor"] = int(msg["monitor"])
                        active_monitor_holder["monitor"] = state["monitor"]
                        session_capturer.reset_diff(state["monitor"])
                        state["force_keyframe"] = True
                    if "fps" in msg:
                        state["fps"] = max(30, min(120, int(msg["fps"])))
                    if "quality" in msg:
                        state["quality"] = max(50, min(95, int(msg["quality"])))
                        state["force_keyframe"] = True
                    if "max_width" in msg:
                        mw = int(msg["max_width"])
                        state["max_width"] = 0 if mw <= 0 else max(720, min(3840, mw))
                        state["force_keyframe"] = True
                    if "paused" in msg:
                        state["paused"] = bool(msg["paused"])
                        if not state["paused"]:
                            state["force_keyframe"] = True
                    if msg.get("refresh_monitors"):
                        mons = [asdict(m) for m in session_capturer.list_monitors()]
                        await safe_send_json({"type": "monitors", "monitors": mons})
                    thread_wakeup.set()

                # Fallback input handling if client sends input over control WS
                elif mtype == "mouse_move_abs":
                    mon = int(msg.get("monitor", state["monitor"]))
                    rect = session_capturer.get_monitor_rect(mon)
                    input_ctrl.move_abs_monitor(float(msg["nx"]), float(msg["ny"]), rect)
                    thread_wakeup.set()
                elif mtype == "mouse_button":
                    if "nx" in msg and "ny" in msg:
                        mon = int(msg.get("monitor", state["monitor"]))
                        rect = session_capturer.get_monitor_rect(mon)
                        input_ctrl.move_abs_monitor(float(msg["nx"]), float(msg["ny"]), rect)
                    input_ctrl.mouse_button(str(msg.get("button", "left")), str(msg.get("action", "click")))
                    thread_wakeup.set()
                elif mtype == "mouse_wheel":
                    input_ctrl.mouse_wheel(dx=float(msg.get("dx", 0)), dy=float(msg.get("dy", 0)))
                    thread_wakeup.set()
                elif mtype == "key":
                    input_ctrl.send_key(str(msg.get("code", "")), str(msg.get("action", "tap")))
                    thread_wakeup.set()
                elif mtype == "hotkey":
                    keys = msg.get("keys", [])
                    if isinstance(keys, list):
                        input_ctrl.send_hotkey([str(k) for k in keys])
                    thread_wakeup.set()
                elif mtype == "text":
                    txt = str(msg.get("text", ""))
                    if msg.get("use_clipboard") and len(txt) > 0:
                        set_clipboard_text(txt)
                        time.sleep(0.03)
                        input_ctrl.send_hotkey(["ctrl", "v"])
                    else:
                        input_ctrl.send_unicode_text(txt)
                    thread_wakeup.set()
                elif mtype == "release_keys":
                    input_ctrl.release_all_modifiers()

        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.debug("Control WS closed: %s", exc)
        finally:
            stop_thread.set()
            thread_wakeup.set()
            try:
                yuv_queue.put_nowait(None)
            except Exception:
                pass
            sender_task.cancel()
            clip_task.cancel()
            prod_th.join(timeout=2.0)
            enc_th.join(timeout=2.0)
            input_ctrl.release_all_modifiers()

    # --- WebSocket: WASAPI System Audio Loopback Stream ---

    @app.websocket("/ws/audio")
    async def ws_audio(
        ws: WebSocket,
        token: Optional[str] = Query(default=None),
        codec: str = Query(default="pcm"),
    ):
        if not auth.verify_token(token):
            await ws.close(code=4401, reason="Unauthorized")
            return

        await ws.accept()
        if not config.audio_enabled:
            await ws.send_text(json.dumps({"type": "audio_error", "message": "服务端已禁用音频回传"}))
            await ws.close()
            return

        loop = asyncio.get_running_loop()
        queue, fmt = audio_hub.subscribe(loop)
        if fmt is None:
            await ws.send_text(
                json.dumps(
                    {
                        "type": "audio_error",
                        "message": audio_hub.last_error or "无法打开 Windows 系统音频回环设备",
                    },
                    ensure_ascii=False,
                )
            )
            await ws.close()
            return

        use_adpcm = codec.lower() == "adpcm"
        out_sr = (fmt.sample_rate // 2) if (use_adpcm and fmt.sample_rate >= 44100) else fmt.sample_rate
        downsample_2x = use_adpcm and fmt.sample_rate >= 44100

        await ws.send_text(
            json.dumps(
                {
                    "type": "audio_format",
                    "codec": "adpcm" if use_adpcm else "pcm",
                    "sample_rate": out_sr,
                    "channels": 2 if use_adpcm else fmt.channels,
                    "device_name": fmt.device_name,
                },
                ensure_ascii=False,
            )
        )

        try:
            while True:
                chunk = await queue.get()
                if use_adpcm:
                    enc_chunk = encode_stereo_ima_adpcm(chunk, channels=fmt.channels, downsample_2x=downsample_2x)
                    if enc_chunk:
                        await ws.send_bytes(enc_chunk)
                else:
                    await ws.send_bytes(chunk)
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.debug("Audio WS closed: %s", exc)
        finally:
            audio_hub.unsubscribe(loop, queue)

    # --- WebSocket: Live PC Webcam Stream ---

    @app.websocket("/ws/camera")
    async def ws_camera(
        ws: WebSocket,
        token: Optional[str] = Query(default=None),
        device: Optional[str] = Query(default=None),
    ):
        if not auth.verify_token(token):
            await ws.close(code=4401, reason="Unauthorized")
            return

        await ws.accept()
        devices = await asyncio.to_thread(list_camera_devices)
        chosen = device or (str(devices[0]["name"]) if devices else "Integrated Camera")
        session = CameraSession(chosen)
        loop = asyncio.get_running_loop()
        queue = session.start(loop)

        try:
            while True:
                item = await queue.get()
                if isinstance(item, bytes):
                    await ws.send_bytes(item)
                elif isinstance(item, dict):
                    await ws.send_text(json.dumps(item, ensure_ascii=False))
                    if item.get("type") in {"camera_error", "camera_closed"}:
                        break
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.debug("Camera WS closed: %s", exc)
        finally:
            await asyncio.to_thread(session.stop)

    # --- Static Frontend & PWA Assets ---

    if STATIC_DIR.exists():
        assets_dir = STATIC_DIR / "assets"
        if assets_dir.exists():
            app.mount("/assets", StaticFiles(directory=str(assets_dir)), name="assets")

        @app.get("/{full_path:path}")
        def serve_spa(full_path: str):
            if full_path.startswith("api/") or full_path.startswith("ws/"):
                return JSONResponse({"detail": "Not Found"}, status_code=404)
            candidate = (STATIC_DIR / full_path).resolve()
            if full_path and candidate.exists() and candidate.is_file():
                try:
                    candidate.relative_to(STATIC_DIR.resolve())
                    return FileResponse(str(candidate))
                except ValueError:
                    pass
            index_file = STATIC_DIR / "index.html"
            if index_file.exists():
                return FileResponse(str(index_file))
            return JSONResponse(
                {"detail": "前端尚未构建，请先在 web 目录运行 npm run build"},
                status_code=503,
            )

    return app


def main() -> None:
    parser = argparse.ArgumentParser(description="RemoteC Windows Remote Control Server")
    parser.add_argument("--host", default=None, help="Bind host (default from config.json)")
    parser.add_argument("--port", type=int, default=None, help="Bind port (default 8765)")
    parser.add_argument("--https", action="store_true", help="Enable HTTPS with self-signed cert")
    parser.add_argument("--reset-pin", action="store_true", help="Regenerate a fresh 6-digit PIN")
    args = parser.parse_args()

    cfg = load_config()
    if args.reset_pin:
        cfg.pin = ""
        cfg.ensure_defaults()
        save_config(cfg)

    host = args.host or cfg.host
    port = args.port or cfg.port
    use_https = bool(args.https or cfg.https_enabled)

    ssl_kwargs: dict[str, str] = {}
    if use_https:
        cert_file = PROJECT_ROOT / cfg.tls_cert_path
        key_file = PROJECT_ROOT / cfg.tls_key_path
        ensure_self_signed_cert(cert_file, key_file)
        ssl_kwargs["ssl_certfile"] = str(cert_file)
        ssl_kwargs["ssl_keyfile"] = str(key_file)

    app = create_app(cfg, use_https=use_https)
    _print_startup_banner(cfg, use_https=use_https)

    uvicorn.run(
        app,
        host=host,
        port=port,
        log_level="warning",
        log_config=None if getattr(__import__("sys"), "frozen", False) else uvicorn.config.LOGGING_CONFIG,
        ws_ping_interval=20,
        ws_ping_timeout=20,
        proxy_headers=True,
        forwarded_allow_ips="*",
        **ssl_kwargs,
    )


if __name__ == "__main__":
    main()
