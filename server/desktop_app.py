r"""
RemoteC Windows Desktop Client (RemoteC.exe) unified entrypoint.

Modes:
  - Double-click (no flags): Opens modern dark Windows Desktop Manager GUI with QR code,
    IP/UDP info, PIN management, live status, and one-click SYSTEM boot service installer.
  - `RemoteC.exe --server [--https]`: Runs headless FastAPI + Native UDP 120FPS server.
  - `RemoteC.exe --launcher [--https]`: Runs NT AUTHORITY\SYSTEM Session-1 watchdog launcher.
"""
from __future__ import annotations

import ctypes
import os
import secrets
import socket
import subprocess
import sys
import threading
import time
import tkinter as tk
from pathlib import Path
from tkinter import messagebox
from typing import Optional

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
from PIL import ImageTk

from server.config import IS_FROZEN, PROJECT_ROOT, AppConfig, get_lan_ips, load_config, save_config
from server.main import create_app
from server.tls_util import ensure_self_signed_cert


def _is_port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.35):
            return True
    except OSError:
        return False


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

Write-Host "[2/3] Configuring Windows Firewall (TCP 8765 + UDP 8766)..." -ForegroundColor Cyan
if (-not (Get-NetFirewallRule -DisplayName "RemoteC Server (TCP 8765)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC Server (TCP 8765)" -Direction Inbound -Protocol TCP -LocalPort 8765 -Action Allow | Out-Null
}}
if (-not (Get-NetFirewallRule -DisplayName "RemoteC Native UDP (UDP 8766)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC Native UDP (UDP 8766)" -Direction Inbound -Protocol UDP -LocalPort 8766 -Action Allow | Out-Null
}}
if (-not (Get-NetFirewallRule -DisplayName "RemoteC Native Stream (TCP 8767)" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RemoteC Native Stream (TCP 8767)" -Direction Inbound -Protocol TCP -LocalPort 8767 -Action Allow | Out-Null
}}

Write-Host "[3/3] Registering & starting NT AUTHORITY\SYSTEM Service..." -ForegroundColor Cyan
$action = New-ScheduledTaskAction -Execute $ExePath -Argument $LaunchArgs -WorkingDirectory $RootDir
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "RemoteC Windows SYSTEM Service (120FPS Native UDP + Lock/Unlock)" -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 2
Write-Host "[SUCCESS] RemoteC System Service installed & started!" -ForegroundColor Green
Start-Sleep -Seconds 2
'''


class RemoteCDesktopGUI:
    def __init__(self) -> None:
        self.cfg: AppConfig = load_config()
        self.lan_ip: str = get_lan_ips()[0]
        self.use_https: bool = True

        self._uvicorn_server: Optional[uvicorn.Server] = None
        self._server_thread: Optional[threading.Thread] = None
        self._external_service = False
        self._qr_photo: Optional[ImageTk.PhotoImage] = None

        self.root = tk.Tk()
        self.root.title("RemoteC · Windows 120FPS 远程控制客户端")
        self.root.geometry("500x680")
        self.root.resizable(False, False)
        self.root.configure(bg="#0b1120")

        self._build_ui()
        self.root.protocol("WM_DELETE_WINDOW", self._on_close)

        # Auto-connect to existing SYSTEM service or start embedded server
        self.root.after(200, self._auto_start_or_attach)
        self._poll_status()

    def _build_ui(self) -> None:
        bg = "#0b1120"
        card_bg = "#131c31"
        fg = "#f8fafc"
        muted = "#94a3b8"
        accent = "#2563eb"

        # Header
        hdr = tk.Frame(self.root, bg=bg)
        hdr.pack(fill="x", padx=22, pady=(20, 10))

        tk.Label(
            hdr,
            text="RemoteC",
            font=("Segoe UI", 22, "bold"),
            fg=fg,
            bg=bg,
        ).pack(side="left")

        self.status_badge = tk.Label(
            hdr,
            text="● 正在启动...",
            font=("Segoe UI", 10, "bold"),
            fg="#fbbf24",
            bg="#1e293b",
            padx=12,
            pady=4,
        )
        self.status_badge.pack(side="right", pady=6)

        tk.Label(
            self.root,
            text="Windows 120FPS 硬件推流服务端（支持原生 iPad App UDP 8766 & 浏览器访问）",
            font=("Segoe UI", 9),
            fg=muted,
            bg=bg,
            anchor="w",
        ).pack(fill="x", padx=22, pady=(0, 14))

        # Connection Info Card
        card = tk.Frame(self.root, bg=card_bg, highlightbackground="#23314d", highlightthickness=1)
        card.pack(fill="x", padx=22, pady=4)

        self.url_var = tk.StringVar(value=f"https://{self.lan_ip}:{self.cfg.port}")
        self.pin_var = tk.StringVar(value=self.cfg.pin)

        self._info_row(card, "电脑局域网 IP", self.lan_ip, lambda: self._copy(self.lan_ip, "已复制电脑 IP"))
        self._info_row(card, "原生 UDP / HTTPS 端口", f"UDP {self.cfg.udp_port}  /  HTTPS {self.cfg.port}", lambda: self._copy(f"{self.lan_ip}:{self.cfg.port}", "已复制地址"))
        self._info_row(card, "访问 PIN 密码", self.pin_var, lambda: self._copy(self.cfg.pin, "已复制 PIN"), is_var=True)

        # QR Code area
        qr_wrap = tk.Frame(self.root, bg=card_bg, highlightbackground="#23314d", highlightthickness=1)
        qr_wrap.pack(fill="x", padx=22, pady=12)

        self.qr_label = tk.Label(qr_wrap, bg="#ffffff")
        self.qr_label.pack(pady=(14, 8))
        self._render_qr()

        tk.Label(
            qr_wrap,
            text="iPad 原生 App 填入上方 IP 与 PIN 即可 120FPS 极速直连",
            font=("Segoe UI", 9),
            fg=muted,
            bg=card_bg,
        ).pack(pady=(0, 12))

        # Action Buttons
        btn_row1 = tk.Frame(self.root, bg=bg)
        btn_row1.pack(fill="x", padx=22, pady=(4, 6))

        self.toggle_btn = tk.Button(
            btn_row1,
            text="启动 / 重启本机服务",
            font=("Segoe UI", 10, "bold"),
            fg="#ffffff",
            bg=accent,
            activebackground="#1d4ed8",
            activeforeground="#ffffff",
            relief="flat",
            cursor="hand2",
            pady=9,
            command=self._toggle_embedded_server,
        )
        self.toggle_btn.pack(side="left", fill="x", expand=True, padx=(0, 6))

        tk.Button(
            btn_row1,
            text="重置 PIN",
            font=("Segoe UI", 10, "bold"),
            fg=fg,
            bg="#1e293b",
            activebackground="#334155",
            activeforeground="#ffffff",
            relief="flat",
            cursor="hand2",
            pady=9,
            padx=14,
            command=self._reset_pin,
        ).pack(side="right")

        btn_row2 = tk.Frame(self.root, bg=bg)
        btn_row2.pack(fill="x", padx=22, pady=4)

        tk.Button(
            btn_row2,
            text="安装系统级开机服务（锁屏解锁）",
            font=("Segoe UI", 10, "bold"),
            fg="#86efac",
            bg="#14532d",
            activebackground="#166534",
            activeforeground="#ffffff",
            relief="flat",
            cursor="hand2",
            pady=9,
            command=self._install_system_service,
        ).pack(side="left", fill="x", expand=True, padx=(0, 6))

        tk.Button(
            btn_row2,
            text="卸载服务",
            font=("Segoe UI", 10),
            fg="#fca5a5",
            bg="#450a0a",
            activebackground="#7f1d1d",
            activeforeground="#ffffff",
            relief="flat",
            cursor="hand2",
            pady=9,
            padx=12,
            command=self._uninstall_system_service,
        ).pack(side="right")

        btn_row3 = tk.Frame(self.root, bg=bg)
        btn_row3.pack(fill="x", padx=22, pady=(6, 0))

        tk.Button(
            btn_row3,
            text="打开程序目录 / 配置文件",
            font=("Segoe UI", 9),
            fg=muted,
            bg="#131c31",
            activebackground="#1e293b",
            activeforeground=fg,
            relief="flat",
            cursor="hand2",
            pady=7,
            command=lambda: os.startfile(str(PROJECT_ROOT)),
        ).pack(fill="x")

        self.footer_var = tk.StringVar(value=f"设备名: {self.cfg.device_name} · 默认 2.8K 原生 @ 120FPS")
        tk.Label(
            self.root,
            textvariable=self.footer_var,
            font=("Segoe UI", 9),
            fg="#64748b",
            bg=bg,
        ).pack(pady=(12, 8))

    def _info_row(self, parent, title: str, value, on_copy, is_var: bool = False) -> None:
        row = tk.Frame(parent, bg="#131c31")
        row.pack(fill="x", padx=14, pady=7)
        tk.Label(row, text=title, font=("Segoe UI", 9), fg="#94a3b8", bg="#131c31").pack(side="left")
        tk.Button(
            row,
            text="复制",
            font=("Segoe UI", 8, "bold"),
            fg="#93c5fd",
            bg="#1e293b",
            relief="flat",
            cursor="hand2",
            padx=8,
            pady=2,
            command=on_copy,
        ).pack(side="right")
        val_lbl = tk.Label(
            row,
            textvariable=value if is_var else None,
            text=None if is_var else str(value),
            font=("Consolas", 11, "bold"),
            fg="#f8fafc",
            bg="#131c31",
        )
        val_lbl.pack(side="right", padx=(0, 10))

    def _render_qr(self) -> None:
        url = f"https://{self.lan_ip}:{self.cfg.port}"
        qr = qrcode.QRCode(border=2, box_size=5)
        qr.add_data(url)
        qr.make(fit=True)
        img = qr.make_image(fill_color="#0f172a", back_color="#ffffff").resize((176, 176))
        self._qr_photo = ImageTk.PhotoImage(img)
        self.qr_label.configure(image=self._qr_photo)

    def _copy(self, text: str, tip: str) -> None:
        self.root.clipboard_clear()
        self.root.clipboard_append(text)
        self.footer_var.set(f"✓ {tip}: {text}")

    def _auto_start_or_attach(self) -> None:
        if _is_port_open(self.cfg.port):
            self._external_service = True
            self._update_status_ui()
        else:
            self._start_embedded_server()

    def _start_embedded_server(self) -> None:
        if self._uvicorn_server is not None:
            return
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
        self._external_service = False

        def _run() -> None:
            try:
                server.run()
            except Exception:
                pass
            finally:
                self._uvicorn_server = None

        self._server_thread = threading.Thread(target=_run, daemon=True, name="EmbeddedUvicorn")
        self._server_thread.start()
        self.footer_var.set("正在启动 120FPS 硬件推流服务...")

    def _stop_embedded_server(self) -> None:
        if self._uvicorn_server is not None:
            self._uvicorn_server.should_exit = True
            self._uvicorn_server = None

    def _toggle_embedded_server(self) -> None:
        if self._external_service:
            messagebox.showinfo(
                "系统级服务运行中",
                "RemoteC 当前正由 Windows 系统级后台服务运行（支持开机自启与锁屏解锁）。\n如需重启请点击「安装系统级开机服务」，或先点击「卸载服务」。",
            )
            return
        if self._uvicorn_server is not None:
            self._stop_embedded_server()
            self.footer_var.set("已停止内置服务")
        else:
            self._start_embedded_server()

    def _reset_pin(self) -> None:
        self.cfg.pin = f"{secrets.randbelow(900000) + 100000}"
        save_config(self.cfg)
        self.pin_var.set(self.cfg.pin)
        self.footer_var.set(f"已生成新 PIN：{self.cfg.pin}（重连后生效）")

    def _install_system_service(self) -> None:
        self._stop_embedded_server()
        time.sleep(0.3)
        _run_elevated_powershell(_build_service_install_ps(uninstall=False))
        self.footer_var.set("正在请求管理员权限安装 SYSTEM 系统级后台服务...")

    def _uninstall_system_service(self) -> None:
        self._stop_embedded_server()
        self._external_service = False
        _run_elevated_powershell(_build_service_install_ps(uninstall=True))
        self.footer_var.set("正在卸载系统级后台服务...")

    def _update_status_ui(self) -> None:
        port_up = _is_port_open(self.cfg.port)
        if port_up and self._uvicorn_server is None:
            self._external_service = True
            self.status_badge.configure(text="● 系统级服务运行中", fg="#86efac")
            self.toggle_btn.configure(text="后台系统服务运行中")
        elif port_up and self._uvicorn_server is not None:
            self._external_service = False
            self.status_badge.configure(text="● 运行中 (120FPS)", fg="#86efac")
            self.toggle_btn.configure(text="停止本机服务")
        else:
            self._external_service = False
            self.status_badge.configure(text="○ 服务未运行", fg="#fca5a5")
            self.toggle_btn.configure(text="启动本机服务")

    def _poll_status(self) -> None:
        self._update_status_ui()
        self.root.after(1500, self._poll_status)

    def _on_close(self) -> None:
        self._stop_embedded_server()
        self.root.destroy()

    def run(self) -> None:
        self.root.mainloop()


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

    gui = RemoteCDesktopGUI()
    gui.run()


if __name__ == "__main__":
    main()
