from __future__ import annotations

import ctypes
import platform
import socket
import subprocess
import time
from ctypes import wintypes
from typing import Any, Optional

import psutil

from .win32_input import Win32InputController

# Clipboard constants
CF_UNICODETEXT = 13
GMEM_MOVEABLE = 0x0002

_user32 = ctypes.windll.user32
_kernel32 = ctypes.windll.kernel32

_user32.OpenClipboard.argtypes = [wintypes.HWND]
_user32.OpenClipboard.restype = wintypes.BOOL
_user32.CloseClipboard.argtypes = []
_user32.CloseClipboard.restype = wintypes.BOOL
_user32.EmptyClipboard.argtypes = []
_user32.EmptyClipboard.restype = wintypes.BOOL
_user32.GetClipboardData.argtypes = [wintypes.UINT]
_user32.GetClipboardData.restype = wintypes.HANDLE
_user32.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
_user32.SetClipboardData.restype = wintypes.HANDLE
_user32.IsClipboardFormatAvailable.argtypes = [wintypes.UINT]
_user32.IsClipboardFormatAvailable.restype = wintypes.BOOL

_kernel32.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
_kernel32.GlobalAlloc.restype = wintypes.HGLOBAL
_kernel32.GlobalLock.argtypes = [wintypes.HGLOBAL]
_kernel32.GlobalLock.restype = ctypes.c_void_p
_kernel32.GlobalUnlock.argtypes = [wintypes.HGLOBAL]
_kernel32.GlobalUnlock.restype = wintypes.BOOL
_kernel32.GlobalFree.argtypes = [wintypes.HGLOBAL]
_kernel32.GlobalFree.restype = wintypes.HGLOBAL


def get_clipboard_text() -> str:
    for _ in range(5):
        if _user32.OpenClipboard(None):
            try:
                if not _user32.IsClipboardFormatAvailable(CF_UNICODETEXT):
                    return ""
                handle = _user32.GetClipboardData(CF_UNICODETEXT)
                if not handle:
                    return ""
                ptr = _kernel32.GlobalLock(handle)
                if not ptr:
                    return ""
                try:
                    return ctypes.wstring_at(ptr)
                finally:
                    _kernel32.GlobalUnlock(handle)
            finally:
                _user32.CloseClipboard()
        time.sleep(0.02)
    return ""


def set_clipboard_text(text: str) -> bool:
    encoded = (text + "\x00").encode("utf-16-le")
    for _ in range(5):
        if _user32.OpenClipboard(None):
            try:
                _user32.EmptyClipboard()
                hmem = _kernel32.GlobalAlloc(GMEM_MOVEABLE, len(encoded))
                if not hmem:
                    return False
                ptr = _kernel32.GlobalLock(hmem)
                if not ptr:
                    _kernel32.GlobalFree(hmem)
                    return False
                ctypes.memmove(ptr, encoded, len(encoded))
                _kernel32.GlobalUnlock(hmem)
                if not _user32.SetClipboardData(CF_UNICODETEXT, hmem):
                    _kernel32.GlobalFree(hmem)
                    return False
                return True
            finally:
                _user32.CloseClipboard()
        time.sleep(0.02)
    return False


def _get_volume_interface():
    import comtypes
    from pycaw.pycaw import AudioUtilities, IAudioEndpointVolume

    comtypes.CoInitialize()
    try:
        speakers = AudioUtilities.GetSpeakers()
        # Handle both newer pycaw (EndpointVolume property) and classic Activate API
        if hasattr(speakers, "EndpointVolume"):
            return speakers.EndpointVolume
        interface = speakers.Activate(IAudioEndpointVolume._iid_, comtypes.CLSCTX_ALL, None)
        return ctypes.cast(interface, ctypes.POINTER(IAudioEndpointVolume))
    except Exception:
        comtypes.CoUninitialize()
        raise


def get_volume_state() -> dict[str, Any]:
    try:
        import comtypes

        vol = _get_volume_interface()
        try:
            level = int(round(vol.GetMasterVolumeLevelScalar() * 100))
            muted = bool(vol.GetMute())
            return {"available": True, "level": max(0, min(100, level)), "muted": muted}
        finally:
            comtypes.CoUninitialize()
    except Exception:
        return {"available": False, "level": 50, "muted": False}


def set_volume_state(level: Optional[int] = None, muted: Optional[bool] = None) -> dict[str, Any]:
    try:
        import comtypes

        vol = _get_volume_interface()
        try:
            if level is not None:
                clamped = max(0, min(100, int(level)))
                vol.SetMasterVolumeLevelScalar(clamped / 100.0, None)
            if muted is not None:
                vol.SetMute(1 if muted else 0, None)
            cur_level = int(round(vol.GetMasterVolumeLevelScalar() * 100))
            cur_muted = bool(vol.GetMute())
            return {"available": True, "level": cur_level, "muted": cur_muted}
        finally:
            comtypes.CoUninitialize()
    except Exception as exc:
        return {"available": False, "error": str(exc)}


def perform_media_action(input_ctrl: Win32InputController, action: str) -> bool:
    mapping = {
        "play_pause": "media_play_pause",
        "next": "media_next",
        "prev": "media_prev",
        "stop": "media_stop",
        "vol_up": "vol_up",
        "vol_down": "vol_down",
        "vol_mute": "vol_mute",
    }
    key = mapping.get(action)
    if not key:
        return False
    return input_ctrl.send_key(key, "tap")


def perform_power_action(action: str) -> tuple[bool, str]:
    act = action.lower()
    if act == "lock":
        _user32.LockWorkStation()
        return True, "已锁定电脑屏幕"
    if act == "display_off":
        # HWND_BROADCAST = 0xFFFF, WM_SYSCOMMAND = 0x0112, SC_MONITORPOWER = 0xF170, 2 = Off
        _user32.PostMessageW(0xFFFF, 0x0112, 0xF170, 2)
        return True, "已关闭显示器（轻触或移动鼠标可唤醒）"
    if act == "sleep":
        subprocess.Popen(["rundll32.exe", "powrprof.dll,SetSuspendState", "0,1,0"])
        return True, "电脑正在进入睡眠状态"
    if act == "restart":
        subprocess.Popen(["shutdown", "/r", "/t", "5"])
        return True, "电脑将在 5 秒后重启（可点击取消）"
    if act == "shutdown":
        subprocess.Popen(["shutdown", "/s", "/t", "5"])
        return True, "电脑将在 5 秒后关机（可点击取消）"
    if act == "cancel_shutdown":
        subprocess.Popen(["shutdown", "/a"])
        return True, "已取消计划的关机/重启"
    return False, f"不支持的电源操作: {action}"


def get_system_metrics() -> dict[str, Any]:
    mem = psutil.virtual_memory()
    bat = psutil.sensors_battery()
    vol = get_volume_state()
    return {
        "hostname": socket.gethostname(),
        "os": f"{platform.system()} {platform.release()}",
        "cpu_percent": round(psutil.cpu_percent(interval=None), 1),
        "memory_percent": round(mem.percent, 1),
        "memory_used_gb": round(mem.used / (1024**3), 1),
        "memory_total_gb": round(mem.total / (1024**3), 1),
        "battery": (
            {
                "percent": round(bat.percent, 0),
                "plugged": bool(bat.power_plugged),
            }
            if bat is not None
            else None
        ),
        "volume": vol,
    }
