from __future__ import annotations

import json
import secrets
import socket
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

# In PyInstaller frozen builds, persistent files (config.json, certs/, logs/) live beside RemoteC.exe,
# while read-only bundled assets (server/static/) live inside sys._MEIPASS.
IS_FROZEN = bool(getattr(sys, "frozen", False))
PROJECT_ROOT = Path(sys.executable).resolve().parent if IS_FROZEN else Path(__file__).resolve().parent.parent
BUNDLE_ROOT = Path(getattr(sys, "_MEIPASS", PROJECT_ROOT))
CONFIG_PATH = PROJECT_ROOT / "config.json"
CERTS_DIR = PROJECT_ROOT / "certs"


def _generate_pin() -> str:
    return f"{secrets.randbelow(900000) + 100000}"


@dataclass
class AppConfig:
    host: str = "0.0.0.0"
    port: int = 8765
    udp_port: int = 8766
    native_tcp_port: int = 8767
    pin: str = ""
    secret_key: str = ""
    token_ttl_hours: int = 72
    https_enabled: bool = False
    tls_cert_path: str = "certs/server.crt"
    tls_key_path: str = "certs/server.key"
    default_fps: int = 120
    default_quality: int = 88
    default_max_width: int = 0  # 0 = true 1:1 native 2880x1800 @ 115+ FPS via AMD GPU h264_amf!
    audio_enabled: bool = True
    allow_power_actions: bool = True
    allow_file_transfer: bool = True
    file_root: str = ""
    public_url: str = ""
    device_name: str = ""

    def ensure_defaults(self) -> bool:
        changed = False
        if not self.pin:
            self.pin = _generate_pin()
            changed = True
        if not self.secret_key:
            self.secret_key = secrets.token_hex(32)
            changed = True
        if not self.device_name:
            self.device_name = socket.gethostname()
            changed = True
        return changed


def load_config(path: Path = CONFIG_PATH) -> AppConfig:
    data: dict[str, Any] = {}
    if path.exists():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            data = {}

    valid_fields = {f.name for f in AppConfig.__dataclass_fields__.values()}
    filtered = {k: v for k, v in data.items() if k in valid_fields}
    cfg = AppConfig(**filtered)
    if cfg.ensure_defaults() or not path.exists():
        save_config(cfg, path)
    return cfg


def save_config(cfg: AppConfig, path: Path = CONFIG_PATH) -> None:
    path.write_text(
        json.dumps(asdict(cfg), indent=2, ensure_ascii=False),
        encoding="utf-8",
    )


def get_lan_ips() -> list[str]:
    """Return active LAN IPv4 addresses sorted with physical Wi-Fi/Ethernet adapters first."""
    import psutil

    virtual_keywords = (
        "virtual", "vethernet", "wsl", "docker", "vmware", "vbox",
        "hyper-v", "loopback", "tun", "tap", "clash", "mihomo",
        "heysocks", "tailscale", "zerotier", "wireguard", "bluetooth", "蓝牙",
    )
    preferred_keywords = ("wlan", "wi-fi", "wifi", "ethernet", "以太网", "本地连接")

    scored: list[tuple[int, str]] = []
    seen: set[str] = set()
    try:
        stats = psutil.net_if_stats()
        for iface, addrs in psutil.net_if_addrs().items():
            st = stats.get(iface)
            if st is not None and not st.isup:
                continue
            low = iface.lower()
            is_virtual = any(k in low for k in virtual_keywords)
            is_preferred = any(k in low for k in preferred_keywords)
            for addr in addrs:
                if addr.family != socket.AF_INET:
                    continue
                ip = addr.address
                if not ip or ip.startswith("127.") or ip.startswith("169.254.") or ip in seen:
                    continue
                seen.add(ip)
                score = 0
                if is_preferred and not is_virtual:
                    score += 100
                if is_virtual:
                    score -= 100
                if ip.startswith("192.168.") or ip.startswith("10."):
                    score += 20
                scored.append((score, ip))
    except Exception:
        pass

    scored.sort(key=lambda item: item[0], reverse=True)
    ips = [ip for _, ip in scored]

    # Fallback via outbound socket probe if psutil yielded nothing
    if not ips:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect(("8.8.8.8", 80))
                primary = s.getsockname()[0]
                if primary and not primary.startswith("127."):
                    ips.append(primary)
        except Exception:
            pass

    if not ips:
        ips.append("127.0.0.1")
    return ips


def get_tailscale_ip() -> str:
    """Return this PC's active Tailscale IPv4 (100.64.0.0/10 CGNAT mesh), or '' if not running."""
    import psutil

    try:
        stats = psutil.net_if_stats()
        for iface, addrs in psutil.net_if_addrs().items():
            st = stats.get(iface)
            if st is not None and not st.isup:
                continue
            is_ts_iface = "tailscale" in iface.lower()
            for addr in addrs:
                if addr.family != socket.AF_INET:
                    continue
                ip = addr.address
                if not ip:
                    continue
                parts = ip.split(".")
                if len(parts) == 4 and parts[0] == "100":
                    try:
                        second = int(parts[1])
                        if 64 <= second <= 127:
                            if is_ts_iface:
                                return ip
                    except ValueError:
                        pass
        # Second pass: accept any 100.64-127.x.x even if adapter renamed
        for iface, addrs in psutil.net_if_addrs().items():
            st = stats.get(iface)
            if st is not None and not st.isup:
                continue
            for addr in addrs:
                if addr.family == socket.AF_INET and addr.address.startswith("100."):
                    parts = addr.address.split(".")
                    if len(parts) == 4 and 64 <= int(parts[1]) <= 127:
                        return addr.address
    except Exception:
        pass
    return ""
