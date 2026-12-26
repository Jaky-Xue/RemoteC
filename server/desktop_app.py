r"""
RemoteC Windows Desktop Client (RemoteC.exe) unified entrypoint.

Modes:
  - Double-click (no flags): Opens modern fullscreen-capable Edge WebView2 Desktop Control Center
    with custom RC app icon, dark Windows 11 titlebar, live telemetry, QR pairing, PIN management,
    and one-click NT AUTHORITY\SYSTEM boot service installer.
  - `RemoteC.exe --server [--https]`: Runs headless FastAPI + Native TCP 8767 / UDP 8766 120FPS server.
  - `RemoteC.exe --launcher [--https]`: Runs NT AUTHORITY\SYSTEM Session-1 watchdog launcher.
"""
from __future__ import annotations

import base64
import ctypes
import io
import os
import secrets
import socket
import sys
import threading
import time
import webbrowser
from pathlib import Path
from typing import Any, Optional

# PyInstaller console=False sets sys.stdout/stderr to None, which breaks uvicorn's isatty() check.
if sys.stdout is None or sys.stderr is None:
    _base = Path(sys.executable).resolve().parent if getattr(sys, "frozen", False) else Path(__file__).resolve().parent.parent
    _log_dir = _base / "logs"
    _log_dir.mkdir(parents=True, exist_ok=True)
    _log_fh = open(_log_dir / "remotec.log", "a", encoding="utf-8", buffering=1)
    if sys.stdout is None:
        sys.stdout = _log_fh
    if sys.stderr is None:
        sys.stderr = _log_fh

import qrcode
import uvicorn

from server.config import BUNDLE_ROOT, IS_FROZEN, PROJECT_ROOT, AppConfig, get_lan_ips, get_tailscale_ip, load_config, save_config
from server.main import create_app
from server.tls_util import ensure_self_signed_cert

WINDOW_TITLE = "RemoteC · 120Hz 远程控制中心"


def _is_port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.3):
            return True
    except OSError:
        return False


def _get_primary_display_res() -> str:
    try:
        user32 = ctypes.windll.user32
        try:
            user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
        except Exception:
            pass
        w = user32.GetSystemMetrics(0)
        h = user32.GetSystemMetrics(1)
        if w > 0 and h > 0:
            return f"{w}×{h}"
    except Exception:
        pass
    return "2880×1800"


def _copy_windows_clipboard(text: str) -> None:
    """Copy UTF-16 text directly to the Windows clipboard via Win32 API."""
    try:
        import subprocess

        subprocess.run(
            ["powershell.exe", "-NoProfile", "-Command", "Set-Clipboard -Value $input"],
            input=text.encode("utf-8"),
            creationflags=0x08000000,  # CREATE_NO_WINDOW
            timeout=3,
            check=False,
        )
    except Exception:
        pass


def _apply_windows_dark_chrome(title: str, ico_path: Path) -> None:
    """Apply Windows 11 dark titlebar, seamless obsidian caption color, and custom RC icon."""
    try:
        user32 = ctypes.windll.user32
        dwmapi = ctypes.windll.dwmapi
        hwnd = None
        for _ in range(30):
            hwnd = user32.FindWindowW(None, title)
            if hwnd:
                break
            time.sleep(0.1)
        if not hwnd:
            return

        # DWMWA_USE_IMMERSIVE_DARK_MODE (20) = 1
        dark = ctypes.c_int(1)
        dwmapi.DwmSetWindowAttribute(hwnd, 20, ctypes.byref(dark), ctypes.sizeof(dark))

        # DWMWA_CAPTION_COLOR (35) = 0x00130A06 (BGR for #060A13)
        caption_bgr = ctypes.c_int(0x00130A06)
        dwmapi.DwmSetWindowAttribute(hwnd, 35, ctypes.byref(caption_bgr), ctypes.sizeof(caption_bgr))

        if ico_path.exists():
            IMAGE_ICON = 1
            LR_LOADFROMFILE = 0x0010
            LR_DEFAULTSIZE = 0x0040
            WM_SETICON = 0x0080
            hicon = user32.LoadImageW(None, str(ico_path), IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE)
            if hicon:
                user32.SendMessageW(hwnd, WM_SETICON, 1, hicon)  # ICON_BIG
                user32.SendMessageW(hwnd, WM_SETICON, 0, hicon)  # ICON_SMALL
    except Exception:
        pass


def _run_elevated_powershell(ps_code: str) -> None:
    """Execute a PowerShell snippet with Windows UAC Administrator elevation."""
    script_file = PROJECT_ROOT / "logs" / "_svc_action.ps1"
    script_file.parent.mkdir(parents=True, exist_ok=True)
    script_file.write_text(ps_code, encoding="utf-8-sig")
    ctypes.windll.shell32.ShellExecuteW(
        None,
        "runas",
        "powershell.exe",
        f'-NoProfile -ExecutionPolicy Bypass -File "{script_file}"',
        str(PROJECT_ROOT),
        1,
    )


def _build_service_install_ps(uninstall: bool = False) -> str:
    exe = str(Path(sys.executable).resolve())
    root = str(PROJECT_ROOT)
    launch_args = "--launcher --https" if IS_FROZEN else "-m server.session_launcher --https"

    if uninstall:
        return rf'''
$TaskName = "RemoteC_SystemService"
Write-Host "Stopping and removing $TaskName ..." -ForegroundColor Cyan
try {{ Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }} catch {{}}
try {{ Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }} catch {{}}
try {{
    Get-NetTCPConnection -LocalPort 8765 -ErrorAction SilentlyContinue | ForEach-Object {{
        if ($_.OwningProcess -gt 0) {{ & taskkill.exe /F /T /PID $_.OwningProcess 2>$null | Out-Null }}
    }}
}} catch {{}}
Write-Host "[OK] RemoteC System Service uninstalled." -ForegroundColor Green
Start-Sleep -Seconds 2
'''

    return rf'''
$TaskName = "RemoteC_SystemService"
$ExePath = "{exe}"
$RootDir = "{root}"
$LaunchArgs = "{launch_args}"

Write-Host "[1/3] Stopping old processes..." -ForegroundColor Cyan
try {{ Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }} catch {{}}
try {{
    Get-NetTCPConnection -LocalPort 8765 -ErrorAction SilentlyContinue | ForEach-Object {{
        if ($_.OwningProcess -gt 0 -and $_.OwningProcess -ne $PID) {{
            & taskkill.exe /F /T /PID $_.OwningProcess 2>$null | Out-Null
        }}
    }}
}} catch {{}}
Start-Sleep -Milliseconds 600

Write-Host "[2/3] Configuring Windows Firewall (TCP 8765 + UDP 8766 + TCP 8767)..." -ForegroundColor Cyan
if (-not (Get-NetFirewallRule -DisplayName "RemoteC Server (TCP 8765)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC Server (TCP 8765)" -Direction Inbound -Protocol TCP -LocalPort 8765 -Action Allow | Out-Null
}}
if (-not (Get-NetFirewallRule -DisplayName "RemoteC Native UDP (UDP 8766)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC Native UDP (UDP 8766)" -Direction Inbound -Protocol UDP -LocalPort 8766 -Action Allow | Out-Null
}}
if (-not (Get-NetFirewallRule -DisplayName "RemoteC Native Stream (TCP 8767)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC Native Stream (TCP 8767)" -Direction Inbound -Protocol TCP -LocalPort 8767 -Action Allow | Out-Null
}}
if (-not (Get-NetFirewallRule -DisplayName "RemoteC LAN Discovery (UDP 8768)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC LAN Discovery (UDP 8768)" -Direction Inbound -Protocol UDP -LocalPort 8768 -Action Allow | Out-Null
}}

Write-Host "[3/3] Registering & starting NT AUTHORITY\SYSTEM Service..." -ForegroundColor Cyan
$action = New-ScheduledTaskAction -Execute $ExePath -Argument $LaunchArgs -WorkingDirectory $RootDir
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "RemoteC Windows SYSTEM Service (120FPS Native TCP/UDP + Lock/Unlock)" -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 2
Write-Host "[SUCCESS] RemoteC System Service installed & started!" -ForegroundColor Green
Start-Sleep -Seconds 2
'''


def _find_asset(rel_path: str) -> Path:
    candidates = [
        BUNDLE_ROOT / rel_path,
        PROJECT_ROOT / rel_path,
        Path(__file__).resolve().parent.parent / rel_path,
    ]
    for p in candidates:
        if p.exists():
            return p
    return candidates[0]


def _make_qr_data_uri(url: str) -> str:
    qr = qrcode.QRCode(border=2, box_size=6)
    qr.add_data(url)
    qr.make(fit=True)
    img = qr.make_image(fill_color="#070b14", back_color="#ffffff").resize((240, 240))
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return "data:image/png;base64," + base64.b64encode(buf.getvalue()).decode("ascii")


def _load_icon_data_uri() -> str:
    icon_png = _find_asset("assets/remotec-icon.png")
    if icon_png.exists():
        return "data:image/png;base64," + base64.b64encode(icon_png.read_bytes()).decode("ascii")
    return ""


class RemoteCDesktopController:
    """Backend controller exposed to the Edge WebView2 UI via pywebview js_api."""

    def __init__(self) -> None:
        self.cfg: AppConfig = load_config()
        self.ips: list[str] = get_lan_ips()
        self.lan_ip: str = self.ips[0] if self.ips else "127.0.0.1"
        self.tailscale_ip: str = get_tailscale_ip()
        self.alt_ips: list[str] = [ip for ip in self.ips[1:] if ip != "127.0.0.1" and ip != self.tailscale_ip][:3]
        self.display_res: str = _get_primary_display_res()

        self._icon_uri: str = _load_icon_data_uri()
        self._qr_uri: str = self._build_pair_qr()

        self._uvicorn_server: Optional[uvicorn.Server] = None
        self._server_thread: Optional[threading.Thread] = None
        self._window: Any = None
        self._is_fullscreen: bool = False

    def _build_pair_qr(self) -> str:
        from urllib.parse import quote

        ts_part = f"&ts={self.tailscale_ip}" if self.tailscale_ip else ""
        name_part = f"&name={quote(self.cfg.device_name)}"
        pair_url = f"remotec://pair?host={self.lan_ip}{ts_part}&port={self.cfg.port}&pin={self.cfg.pin}{name_part}&https=1"
        return _make_qr_data_uri(pair_url)

    def attach_window(self, window: Any) -> None:
        self._window = window

    def auto_start_or_attach(self) -> None:
        if not _is_port_open(self.cfg.port):
            self._start_embedded_server()

    def _start_embedded_server(self) -> None:
        if self._uvicorn_server is not None:
            return
        self.cfg = load_config()
        cert_file = PROJECT_ROOT / self.cfg.tls_cert_path
        key_file = PROJECT_ROOT / self.cfg.tls_key_path
        ensure_self_signed_cert(cert_file, key_file)

        app = create_app(self.cfg, use_https=True)
        u_cfg = uvicorn.Config(
            app,
            host=self.cfg.host,
            port=self.cfg.port,
            log_level="warning",
            log_config=None,
            ws_ping_interval=20,
            ws_ping_timeout=20,
            ssl_certfile=str(cert_file),
            ssl_keyfile=str(key_file),
        )
        server = uvicorn.Server(u_cfg)
        self._uvicorn_server = server

        def _run() -> None:
            try:
                server.run()
            except Exception:
                pass
            finally:
                self._uvicorn_server = None

        self._server_thread = threading.Thread(target=_run, daemon=True, name="EmbeddedUvicorn")
        self._server_thread.start()

    def stop_embedded_server(self) -> None:
        if self._uvicorn_server is not None:
            self._uvicorn_server.should_exit = True
            self._uvicorn_server = None

    # ---- JS API Methods ----

    def get_state(self) -> dict[str, Any]:
        p8765 = _is_port_open(self.cfg.port)
        p8767 = _is_port_open(self.cfg.native_tcp_port)
        if p8765 and self._uvicorn_server is None:
            mode = "system"
        elif p8765 and self._uvicorn_server is not None:
            mode = "embedded"
        else:
            mode = "stopped"

        self.tailscale_ip = get_tailscale_ip()
        return {
            "lan_ip": self.lan_ip,
            "tailscale_ip": self.tailscale_ip,
            "alt_ips": self.alt_ips,
            "https_url": f"https://{self.lan_ip}:{self.cfg.port}",
            "port": self.cfg.port,
            "udp_port": self.cfg.udp_port,
            "native_tcp_port": self.cfg.native_tcp_port,
            "pin": self.cfg.pin,
            "device_name": self.cfg.device_name,
            "fps": self.cfg.default_fps,
            "max_width": self.cfg.default_max_width,
            "quality": self.cfg.default_quality,
            "display_res": self.display_res,
            "root_dir": str(PROJECT_ROOT),
            "port_8765_up": p8765,
            "port_8767_up": p8767,
            "mode": mode,
            "is_fullscreen": self._is_fullscreen,
            "icon_data_uri": self._icon_uri,
            "qr_data_uri": self._qr_uri,
        }

    def copy_clipboard(self, text: str) -> dict[str, Any]:
        _copy_windows_clipboard(text)
        return {"ok": True}

    def reset_pin(self) -> dict[str, Any]:
        self.cfg.pin = f"{secrets.randbelow(900000) + 100000}"
        save_config(self.cfg)
        self._qr_uri = self._build_pair_qr()
        return self.get_state()

    def save_stream_prefs(self, fps: int, max_width: int, quality: int) -> dict[str, Any]:
        self.cfg.default_fps = max(30, min(120, int(fps)))
        self.cfg.default_max_width = max(0, int(max_width))
        self.cfg.default_quality = max(55, min(95, int(quality)))
        save_config(self.cfg)
        return self.get_state()

    def toggle_embedded_server(self) -> dict[str, Any]:
        p8765 = _is_port_open(self.cfg.port)
        if p8765 and self._uvicorn_server is None:
            return {"ok": True, "message": "当前由 Windows 系统级服务托管；如需更新请点击「安装系统级开机服务」"}
        if self._uvicorn_server is not None:
            self.stop_embedded_server()
            return {"ok": True, "message": "已停止内嵌服务"}
        self._start_embedded_server()
        return {"ok": True, "message": "正在启动 120FPS 本机服务..."}

    def install_system_service(self) -> dict[str, Any]:
        self.stop_embedded_server()
        time.sleep(0.25)
        _run_elevated_powershell(_build_service_install_ps(uninstall=False))
        return {"ok": True, "message": "已弹出 UAC 授权窗口，正在安装 SYSTEM 开机服务..."}

    def uninstall_system_service(self) -> dict[str, Any]:
        self.stop_embedded_server()
        _run_elevated_powershell(_build_service_install_ps(uninstall=True))
        return {"ok": True, "message": "已弹出 UAC 授权窗口，正在卸载系统服务..."}

    def toggle_fullscreen(self) -> dict[str, Any]:
        if self._window is not None:
            try:
                self._window.toggle_fullscreen()
                self._is_fullscreen = not self._is_fullscreen
            except Exception:
                pass
        return {"is_fullscreen": self._is_fullscreen}

    def open_web_ui(self) -> dict[str, Any]:
        webbrowser.open(f"https://{self.lan_ip}:{self.cfg.port}")
        return {"ok": True}

    def open_root_dir(self) -> dict[str, Any]:
        os.startfile(str(PROJECT_ROOT))
        return {"ok": True}

    def open_logs_dir(self) -> dict[str, Any]:
        logs_dir = PROJECT_ROOT / "logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        os.startfile(str(logs_dir))
        return {"ok": True}

    def get_logs(self) -> dict[str, Any]:
        lines: list[str] = []
        for fname in ("service.log", "remotec.log"):
            p = PROJECT_ROOT / "logs" / fname
            if p.exists():
                try:
                    content = p.read_text(encoding="utf-8", errors="replace").splitlines()
                    if content:
                        lines.append(f"===== {fname} =====")
                        lines.extend(content[-50:])
                except Exception:
                    pass
        return {"text": "\n".join(lines) if lines else "暂无日志记录，连接 iPad 后将在此实时显示。"}


def _launch_desktop_gui() -> None:
    import webview

    controller = RemoteCDesktopController()
    ui_html = _find_asset("server/desktop_ui.html").read_text(encoding="utf-8")
    ico_path = _find_asset("assets/remotec.ico")

    window = webview.create_window(
        WINDOW_TITLE,
        html=ui_html,
        js_api=controller,
        width=1260,
        height=820,
        min_size=(960, 640),
        resizable=True,
        maximized=True,
        background_color="#060a13",
    )
    controller.attach_window(window)

    def _on_started() -> None:
        threading.Thread(target=_apply_windows_dark_chrome, args=(WINDOW_TITLE, ico_path), daemon=True).start()
        threading.Thread(target=controller.auto_start_or_attach, daemon=True).start()

    try:
        webview.start(_on_started, gui="edgechromium", private_mode=True, debug=False)
    finally:
        controller.stop_embedded_server()


def main() -> None:
    args = sys.argv[1:]
    if "--server" in args:
        sys.argv = [sys.argv[0]] + [a for a in args if a != "--server"]
        from server.main import main as server_main
        server_main()
        return

    if "--launcher" in args:
        sys.argv = [sys.argv[0]] + [a for a in args if a != "--launcher"]
        from server.session_launcher import main as launcher_main
        launcher_main()
        return

    _launch_desktop_gui()


if __name__ == "__main__":
    main()
