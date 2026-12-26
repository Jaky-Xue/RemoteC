from __future__ import annotations

import ctypes
import time
from ctypes import wintypes

from .win32_desktop import attach_thread_to_input_desktop

# Ensure ULONG_PTR exists on 64-bit / 32-bit Windows
ULONG_PTR = ctypes.c_uint64 if ctypes.sizeof(ctypes.c_void_p) == 8 else ctypes.c_uint32

INPUT_MOUSE = 0
INPUT_KEYBOARD = 1

MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_WHEEL = 0x0800
MOUSEEVENTF_HWHEEL = 0x1000
MOUSEEVENTF_VIRTUALDESK = 0x4000
MOUSEEVENTF_ABSOLUTE = 0x8000

KEYEVENTF_EXTENDEDKEY = 0x0001
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
KEYEVENTF_SCANCODE = 0x0008

SM_XVIRTUALSCREEN = 76
SM_YVIRTUALSCREEN = 77
SM_CXVIRTUALSCREEN = 78
SM_CYVIRTUALSCREEN = 79


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [
        ("uMsg", wintypes.DWORD),
        ("wParamL", wintypes.WORD),
        ("wParamH", wintypes.WORD),
    ]


class _INPUT_UNION(ctypes.Union):
    _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("union", _INPUT_UNION)]


_user32 = ctypes.windll.user32
_SendInput = _user32.SendInput
_SendInput.argtypes = (wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int)
_SendInput.restype = wintypes.UINT
_MapVirtualKeyW = _user32.MapVirtualKeyW
_GetSystemMetrics = _user32.GetSystemMetrics

# Comprehensive key mapping: supports both W3C KeyboardEvent.code and friendly shortcut names
KEY_TO_VK: dict[str, int] = {
    # Letters
    **{f"Key{chr(c)}": c for c in range(ord("A"), ord("Z") + 1)},
    **{chr(c).lower(): c for c in range(ord("A"), ord("Z") + 1)},
    # Digits
    **{f"Digit{d}": ord(str(d)) for d in range(10)},
    **{str(d): ord(str(d)) for d in range(10)},
    # Function keys
    **{f"F{i}": 0x6F + i for i in range(1, 13)},
    **{f"f{i}": 0x6F + i for i in range(1, 13)},
    # Control / Editing
    "Backspace": 0x08, "backspace": 0x08,
    "Tab": 0x09, "tab": 0x09,
    "Enter": 0x0D, "enter": 0x0D, "NumpadEnter": 0x0D,
    "ShiftLeft": 0xA0, "ShiftRight": 0xA1, "Shift": 0x10, "shift": 0x10,
    "ControlLeft": 0xA2, "ControlRight": 0xA3, "Control": 0x11, "ctrl": 0x11,
    "AltLeft": 0xA4, "AltRight": 0xA5, "Alt": 0x12, "alt": 0x12,
    "Pause": 0x13, "pause": 0x13,
    "CapsLock": 0x14, "capslock": 0x14,
    "Escape": 0x1B, "esc": 0x1B, "escape": 0x1B,
    "Space": 0x20, "space": 0x20, " ": 0x20,
    "PageUp": 0x21, "pageup": 0x21,
    "PageDown": 0x22, "pagedown": 0x22,
    "End": 0x23, "end": 0x23,
    "Home": 0x24, "home": 0x24,
    "ArrowLeft": 0x25, "left": 0x25,
    "ArrowUp": 0x26, "up": 0x26,
    "ArrowRight": 0x27, "right": 0x27,
    "ArrowDown": 0x28, "down": 0x28,
    "PrintScreen": 0x2C, "printscreen": 0x2C, "prtsc": 0x2C,
    "Insert": 0x2D, "insert": 0x2D,
    "Delete": 0x2E, "delete": 0x2E, "del": 0x2E,
    "MetaLeft": 0x5B, "OSLeft": 0x5B, "Meta": 0x5B, "win": 0x5B, "meta": 0x5B,
    "MetaRight": 0x5C, "OSRight": 0x5C,
    "ContextMenu": 0x5D, "menu": 0x5D,
    # Punctuation / OEM
    "Semicolon": 0xBA, ";": 0xBA,
    "Equal": 0xBB, "=": 0xBB,
    "Comma": 0xBC, ",": 0xBC,
    "Minus": 0xBD, "-": 0xBD,
    "Period": 0xBE, ".": 0xBE,
    "Slash": 0xBF, "/": 0xBF,
    "Backquote": 0xC0, "`": 0xC0,
    "BracketLeft": 0xDB, "[": 0xDB,
    "Backslash": 0xDC, "\\": 0xDC,
    "BracketRight": 0xDD, "]": 0xDD,
    "Quote": 0xDE, "'": 0xDE,
    # Numpad
    **{f"Numpad{d}": 0x60 + d for d in range(10)},
    "NumpadMultiply": 0x6A,
    "NumpadAdd": 0x6B,
    "NumpadSubtract": 0x6D,
    "NumpadDecimal": 0x6E,
    "NumpadDivide": 0x6F,
    "NumLock": 0x90,
    "ScrollLock": 0x91,
    # Media & Volume
    "AudioVolumeMute": 0xAD, "vol_mute": 0xAD,
    "AudioVolumeDown": 0xAE, "vol_down": 0xAE,
    "AudioVolumeUp": 0xAF, "vol_up": 0xAF,
    "MediaTrackNext": 0xB0, "media_next": 0xB0,
    "MediaTrackPrevious": 0xB1, "media_prev": 0xB1,
    "MediaStop": 0xB2, "media_stop": 0xB2,
    "MediaPlayPause": 0xB3, "media_play_pause": 0xB3,
}

EXTENDED_VKS = {
    0x21, 0x22, 0x23, 0x24,  # PgUp, PgDn, End, Home
    0x25, 0x26, 0x27, 0x28,  # Arrows
    0x2C, 0x2D, 0x2E,        # PrtSc, Ins, Del
    0x5B, 0x5C, 0x5D,        # LWin, RWin, Apps
    0x6F,                    # Numpad /
    0xA3, 0xA5,              # RCtrl, RAlt
}

MODIFIER_VKS = (0x10, 0x11, 0x12, 0x5B, 0x5C, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5)


class Win32InputController:
    """High-precision DPI-aware Windows input controller using native Win32 SendInput."""

    def __init__(self) -> None:
        self._rel_x_acc = 0.0
        self._rel_y_acc = 0.0

    @staticmethod
    def _send(inputs: list[INPUT]) -> None:
        if not inputs:
            return
        arr = (INPUT * len(inputs))(*inputs)
        sent = _SendInput(len(inputs), arr, ctypes.sizeof(INPUT))
        if sent == 0:
            # Only attempt desktop switch if SendInput actually failed (e.g. switched to Winlogon)
            attach_thread_to_input_desktop()
            _SendInput(len(inputs), arr, ctypes.sizeof(INPUT))

    def move_abs_pixel(self, px: int, py: int) -> None:
        vx = _GetSystemMetrics(SM_XVIRTUALSCREEN)
        vy = _GetSystemMetrics(SM_YVIRTUALSCREEN)
        vw = max(1, _GetSystemMetrics(SM_CXVIRTUALSCREEN))
        vh = max(1, _GetSystemMetrics(SM_CYVIRTUALSCREEN))

        # Map pixel coordinate into [0..65535] virtual desktop space
        ax = int(round(((px - vx) * 65535) / max(1, vw - 1)))
        ay = int(round(((py - vy) * 65535) / max(1, vh - 1)))
        ax = max(0, min(65535, ax))
        ay = max(0, min(65535, ay))

        inp = INPUT(
            type=INPUT_MOUSE,
            union=_INPUT_UNION(
                mi=MOUSEINPUT(
                    dx=ax,
                    dy=ay,
                    mouseData=0,
                    dwFlags=MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                    time=0,
                    dwExtraInfo=0,
                )
            ),
        )
        self._send([inp])

    def move_abs_monitor(self, nx: float, ny: float, rect: dict[str, int]) -> None:
        nx = max(0.0, min(1.0, float(nx)))
        ny = max(0.0, min(1.0, float(ny)))
        px = int(round(rect["left"] + nx * (rect["width"] - 1)))
        py = int(round(rect["top"] + ny * (rect["height"] - 1)))
        self.move_abs_pixel(px, py)

    def move_rel(self, dx: float, dy: float) -> None:
        self._rel_x_acc += float(dx)
        self._rel_y_acc += float(dy)
        ix = int(self._rel_x_acc)
        iy = int(self._rel_y_acc)
        if ix == 0 and iy == 0:
            return
        self._rel_x_acc -= ix
        self._rel_y_acc -= iy
        inp = INPUT(
            type=INPUT_MOUSE,
            union=_INPUT_UNION(
                mi=MOUSEINPUT(
                    dx=ix,
                    dy=iy,
                    mouseData=0,
                    dwFlags=MOUSEEVENTF_MOVE,
                    time=0,
                    dwExtraInfo=0,
                )
            ),
        )
        self._send([inp])

    def mouse_button(self, button: str, action: str) -> None:
        btn = button.lower()
        down_flag, up_flag = {
            "left": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
            "right": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
            "middle": (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
        }.get(btn, (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP))

        def _make(flag: int) -> INPUT:
            return INPUT(
                type=INPUT_MOUSE,
                union=_INPUT_UNION(mi=MOUSEINPUT(0, 0, 0, flag, 0, 0)),
            )

        act = action.lower()
        if act == "down":
            self._send([_make(down_flag)])
        elif act == "up":
            self._send([_make(up_flag)])
        elif act == "click":
            self._send([_make(down_flag)])
            time.sleep(0.015)
            self._send([_make(up_flag)])
        elif act == "dblclick":
            self._send([_make(down_flag)])
            time.sleep(0.015)
            self._send([_make(up_flag)])
            time.sleep(0.045)
            self._send([_make(down_flag)])
            time.sleep(0.015)
            self._send([_make(up_flag)])

    def mouse_wheel(self, dx: float = 0.0, dy: float = 0.0) -> None:
        inputs: list[INPUT] = []
        if abs(dy) >= 0.5:
            # Windows WHEEL_DELTA = 120; positive dy means scroll up
            delta_y = int(round(dy))
            inputs.append(
                INPUT(
                    type=INPUT_MOUSE,
                    union=_INPUT_UNION(
                        mi=MOUSEINPUT(0, 0, ctypes.c_uint32(delta_y).value, MOUSEEVENTF_WHEEL, 0, 0)
                    ),
                )
            )
        if abs(dx) >= 0.5:
            delta_x = int(round(dx))
            inputs.append(
                INPUT(
                    type=INPUT_MOUSE,
                    union=_INPUT_UNION(
                        mi=MOUSEINPUT(0, 0, ctypes.c_uint32(delta_x).value, MOUSEEVENTF_HWHEEL, 0, 0)
                    ),
                )
            )
        if inputs:
            self._send(inputs)

    def _vk_input(self, vk: int, up: bool = False) -> INPUT:
        flags = KEYEVENTF_KEYUP if up else 0
        if vk in EXTENDED_VKS:
            flags |= KEYEVENTF_EXTENDEDKEY
        scan = _MapVirtualKeyW(vk, 0) & 0xFF
        return INPUT(
            type=INPUT_KEYBOARD,
            union=_INPUT_UNION(
                ki=KEYBDINPUT(wVk=vk, wScan=scan, dwFlags=flags, time=0, dwExtraInfo=0)
            ),
        )

    def send_key(self, code: str, action: str = "tap") -> bool:
        vk = KEY_TO_VK.get(code) or KEY_TO_VK.get(code.lower())
        if vk is None:
            return False
        act = action.lower()
        if act == "down":
            self._send([self._vk_input(vk, up=False)])
        elif act == "up":
            self._send([self._vk_input(vk, up=True)])
        else:
            # Separate down/up with a brief hold so Windows Shell (Start Menu / Win key) & UWP apps always register it
            self._send([self._vk_input(vk, up=False)])
            time.sleep(0.02)
            self._send([self._vk_input(vk, up=True)])
        return True

    def send_hotkey(self, keys: list[str]) -> bool:
        vks: list[int] = []
        for k in keys:
            vk = KEY_TO_VK.get(k) or KEY_TO_VK.get(k.lower())
            if vk is not None:
                vks.append(vk)
        if not vks:
            return False
        for vk in vks:
            self._send([self._vk_input(vk, up=False)])
            time.sleep(0.01)
        time.sleep(0.035)
        for vk in reversed(vks):
            self._send([self._vk_input(vk, up=True)])
            time.sleep(0.01)
        return True

    def send_unicode_text(self, text: str) -> None:
        """Inject arbitrary Unicode text (Chinese, Emoji, punctuation) directly via KEYEVENTF_UNICODE."""
        if not text:
            return
        utf16 = text.encode("utf-16-le")
        units = [
            int.from_bytes(utf16[i : i + 2], "little")
            for i in range(0, len(utf16), 2)
        ]
        batch: list[INPUT] = []
        for unit in units:
            if unit == 0x000A:  # '\n' -> Enter key
                batch.append(self._vk_input(0x0D, up=False))
                batch.append(self._vk_input(0x0D, up=True))
                continue
            batch.append(
                INPUT(
                    type=INPUT_KEYBOARD,
                    union=_INPUT_UNION(
                        ki=KEYBDINPUT(wVk=0, wScan=unit, dwFlags=KEYEVENTF_UNICODE, time=0, dwExtraInfo=0)
                    ),
                )
            )
            batch.append(
                INPUT(
                    type=INPUT_KEYBOARD,
                    union=_INPUT_UNION(
                        ki=KEYBDINPUT(
                            wVk=0,
                            wScan=unit,
                            dwFlags=KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                            time=0,
                            dwExtraInfo=0,
                        )
                    ),
                )
            )
            # Send in small chunks so target message queues don't drop characters
            if len(batch) >= 32:
                self._send(batch)
                batch = []
                time.sleep(0.005)
        if batch:
            self._send(batch)

    def release_all_modifiers(self) -> None:
        inputs = [self._vk_input(vk, up=True) for vk in MODIFIER_VKS]
        self._send(inputs)
