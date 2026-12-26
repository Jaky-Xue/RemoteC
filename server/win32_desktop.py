from __future__ import annotations

import ctypes
import getpass
import socket
import struct
from ctypes import wintypes
from typing import Any, Optional

import psutil

_user32 = ctypes.windll.user32
_kernel32 = ctypes.windll.kernel32
_shell32 = ctypes.windll.shell32

DESKTOP_READOBJECTS = 0x0001
DESKTOP_CREATEWINDOW = 0x0002
DESKTOP_WRITEOBJECTS = 0x0080
DESKTOP_SWITCHDESKTOP = 0x0100
DESKTOP_ACCESS = (
    DESKTOP_READOBJECTS
    | DESKTOP_CREATEWINDOW
    | DESKTOP_WRITEOBJECTS
    | DESKTOP_SWITCHDESKTOP
    | 0x000F0000
)
UOI_NAME = 2

ES_CONTINUOUS = 0x80000000
ES_SYSTEM_REQUIRED = 0x00000001
ES_DISPLAY_REQUIRED = 0x00000002

_user32.OpenInputDesktop.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
_user32.OpenInputDesktop.restype = wintypes.HANDLE
_user32.SetThreadDesktop.argtypes = [wintypes.HANDLE]
_user32.SetThreadDesktop.restype = wintypes.BOOL
_user32.CloseDesktop.argtypes = [wintypes.HANDLE]
_user32.CloseDesktop.restype = wintypes.BOOL
_user32.GetUserObjectInformationW.argtypes = [
    wintypes.HANDLE,
    ctypes.c_int,
    wintypes.LPVOID,
    wintypes.DWORD,
    ctypes.POINTER(wintypes.DWORD),
]
_user32.GetUserObjectInformationW.restype = wintypes.BOOL


def is_admin() -> bool:
    try:
        return bool(_shell32.IsUserAnAdmin())
    except Exception:
        return False


def is_system_account() -> bool:
    try:
        user = getpass.getuser().upper()
        return user in {"SYSTEM", "LOCAL SERVICE", "NETWORK SERVICE"} or user.endswith("$")
    except Exception:
        return False


def get_input_desktop_name() -> str:
    """
    Returns 'Default', 'Winlogon' (Lock Screen / UAC), or 'Locked' (inaccessible without SYSTEM privilege).
    """
    hdesk = _user32.OpenInputDesktop(0, False, DESKTOP_READOBJECTS)
    if not hdesk:
        return "Locked"
    try:
        buf = ctypes.create_unicode_buffer(128)
        needed = wintypes.DWORD(0)
        if _user32.GetUserObjectInformationW(hdesk, UOI_NAME, buf, ctypes.sizeof(buf), ctypes.byref(needed)):
            return buf.value or "Default"
        return "Default"
    finally:
        _user32.CloseDesktop(hdesk)


_user32.GetThreadDesktop.argtypes = [wintypes.DWORD]
_user32.GetThreadDesktop.restype = wintypes.HANDLE
_kernel32.GetCurrentThreadId.argtypes = []
_kernel32.GetCurrentThreadId.restype = wintypes.DWORD


def _desktop_handle_name(hdesk: int) -> str:
    if not hdesk:
        return ""
    buf = ctypes.create_unicode_buffer(128)
    needed = wintypes.DWORD(0)
    if _user32.GetUserObjectInformationW(hdesk, UOI_NAME, buf, ctypes.sizeof(buf), ctypes.byref(needed)):
        return buf.value or ""
    return ""


def attach_thread_to_input_desktop() -> tuple[bool, str]:
    """
    Safely ensures the current thread is attached to the active input desktop.
    - Never calls SetThreadDesktop if already on the same desktop (calling SetThreadDesktop with
      a reduced-privilege handle breaks SendInput with ERROR_ACCESS_DENIED!).
    - Only switches desktop when running as SYSTEM/Admin and desktop actually changed (e.g. Winlogon).
    """
    cur_hdesk = _user32.GetThreadDesktop(_kernel32.GetCurrentThreadId())
    cur_name = _desktop_handle_name(cur_hdesk) or "Default"

    inp_name = get_input_desktop_name()
    if inp_name == "Locked":
        return False, "Locked"

    # Already on the active input desktop -> DO NOT touch SetThreadDesktop!
    if cur_name.lower() == inp_name.lower():
        return True, cur_name

    # Desktop changed (e.g. Default <-> Winlogon): open with full GENERIC_ALL (0x10000000)
    GENERIC_ALL = 0x10000000
    hdesk = _user32.OpenInputDesktop(0, False, GENERIC_ALL)
    if not hdesk:
        return False, inp_name

    try:
        ok = bool(_user32.SetThreadDesktop(hdesk))
        return ok, inp_name
    finally:
        _user32.CloseDesktop(hdesk)


_keep_awake_active = False


def set_keep_awake(enabled: bool) -> bool:
    """Prevent Windows from entering sleep so RemoteC stays reachable even with display turned off."""
    global _keep_awake_active
    flags = (ES_CONTINUOUS | ES_SYSTEM_REQUIRED) if enabled else ES_CONTINUOUS
    res = _kernel32.SetThreadExecutionState(flags)
    if res != 0:
        _keep_awake_active = enabled
    return _keep_awake_active


def get_keep_awake() -> bool:
    return _keep_awake_active


def get_privilege_status() -> dict[str, Any]:
    desk = get_input_desktop_name()
    sys_acc = is_system_account()
    adm = is_admin()
    return {
        "is_admin": adm,
        "is_system": sys_acc,
        "can_control_lockscreen": sys_acc,
        "desktop_name": desk,
        "is_locked": desk in {"Winlogon", "Locked"},
        "keep_awake": _keep_awake_active,
    }


def get_wol_info() -> list[dict[str, str]]:
    """Return physical NIC MAC addresses & broadcast IPs for Wake-on-LAN."""
    virtual_kw = (
        "virtual", "vethernet", "wsl", "docker", "vmware", "vbox",
        "hyper-v", "loopback", "tun", "tap", "clash", "mihomo",
        "heysocks", "tailscale", "zerotier", "wireguard", "bluetooth", "蓝牙",
    )
    results: list[dict[str, str]] = []
    try:
        stats = psutil.net_if_stats()
        for iface, addrs in psutil.net_if_addrs().items():
            low = iface.lower()
            if any(k in low for k in virtual_kw):
                continue
            st = stats.get(iface)
            mac = ""
            ipv4 = ""
            netmask = ""
            for a in addrs:
                if a.family == psutil.AF_LINK and a.address and a.address != "00-00-00-00-00-00":
                    mac = a.address.replace("-", ":").upper()
                elif a.family == socket.AF_INET and not a.address.startswith("127.") and not a.address.startswith("169.254."):
                    ipv4 = a.address
                    netmask = a.netmask or "255.255.255.0"
            if mac:
                broadcast = "255.255.255.255"
                if ipv4 and netmask:
                    try:
                        ip_i = struct.unpack("!I", socket.inet_aton(ipv4))[0]
                        mask_i = struct.unpack("!I", socket.inet_aton(netmask))[0]
                        bcast_i = (ip_i & mask_i) | (~mask_i & 0xFFFFFFFF)
                        broadcast = socket.inet_ntoa(struct.pack("!I", bcast_i))
                    except Exception:
                        pass
                results.append(
                    {
                        "interface": iface,
                        "mac": mac,
                        "ip": ipv4,
                        "broadcast": broadcast,
                        "up": "true" if (st and st.isup) else "false",
                    }
                )
    except Exception:
        pass
    return results


def send_wol_packet(mac: str, broadcast_ip: str = "255.255.255.255", port: int = 9) -> None:
    clean = mac.replace(":", "").replace("-", "").replace(".", "").strip()
    if len(clean) != 12:
        raise ValueError("MAC 地址格式无效（示例：AA:BB:CC:DD:EE:FF）")
    mac_bytes = bytes.fromhex(clean)
    packet = b"\xff" * 6 + mac_bytes * 16
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.sendto(packet, (broadcast_ip or "255.255.255.255", port))
        if port != 7:
            sock.sendto(packet, (broadcast_ip or "255.255.255.255", 7))
