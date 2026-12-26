r"""
RemoteC Windows SYSTEM -> Active Console Session Launcher.

When installed as an NT AUTHORITY\SYSTEM boot service (via install_service.bat),
this lightweight watchdog runs in Session 0, obtains the active physical console
session ID (Session 1 — works both at the Windows 11 Login/Lock Screen AND after login),
duplicates its SYSTEM token into that session via SetTokenInformation(TokenSessionId),
and launches `python -m server.main` inside Session 1 with SYSTEM privileges.

Result:
  - Starts automatically at Windows boot BEFORE login
  - Sees and renders the real Windows 11 Lock Screen (WinSta0\Winlogon)
  - Allows remote PIN/password unlock + UAC/Task Manager control
  - Full DXGI 60FPS H.264 capture and WASAPI audio loopback in Session 1
"""
from __future__ import annotations

import ctypes
import logging
import subprocess
import sys
import time
from ctypes import wintypes
from pathlib import Path

IS_FROZEN = bool(getattr(sys, "frozen", False))
PROJECT_ROOT = Path(sys.executable).resolve().parent if IS_FROZEN else Path(__file__).resolve().parent.parent
LOG_DIR = PROJECT_ROOT / "logs"
LOG_DIR.mkdir(parents=True, exist_ok=True)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    handlers=[
        logging.FileHandler(LOG_DIR / "service.log", encoding="utf-8"),
        logging.StreamHandler(sys.stdout),
    ],
)
logger = logging.getLogger("remotec.launcher")

_kernel32 = ctypes.windll.kernel32
_advapi32 = ctypes.windll.advapi32
_userenv = ctypes.windll.userenv

TOKEN_ALL_ACCESS = 0xF01FF
MAXIMUM_ALLOWED = 0x02000000
SecurityIdentification = 2
TokenPrimary = 1
TokenSessionId = 12

CREATE_UNICODE_ENVIRONMENT = 0x00000400
CREATE_NO_WINDOW = 0x08000000
STILL_ACTIVE = 259


class STARTUPINFOW(ctypes.Structure):
    _fields_ = [
        ("cb", wintypes.DWORD),
        ("lpReserved", wintypes.LPWSTR),
        ("lpDesktop", wintypes.LPWSTR),
        ("lpTitle", wintypes.LPWSTR),
        ("dwX", wintypes.DWORD),
        ("dwY", wintypes.DWORD),
        ("dwXSize", wintypes.DWORD),
        ("dwYSize", wintypes.DWORD),
        ("dwXCountChars", wintypes.DWORD),
        ("dwYCountChars", wintypes.DWORD),
        ("dwFillAttribute", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("wShowWindow", wintypes.WORD),
        ("cbReserved2", wintypes.WORD),
        ("lpReserved2", ctypes.POINTER(ctypes.c_byte)),
        ("hStdInput", wintypes.HANDLE),
        ("hStdOutput", wintypes.HANDLE),
        ("hStdError", wintypes.HANDLE),
    ]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("hProcess", wintypes.HANDLE),
        ("hThread", wintypes.HANDLE),
        ("dwProcessId", wintypes.DWORD),
        ("dwThreadId", wintypes.DWORD),
    ]


_kernel32.WTSGetActiveConsoleSessionId.argtypes = []
_kernel32.WTSGetActiveConsoleSessionId.restype = wintypes.DWORD

_kernel32.GetCurrentProcess.argtypes = []
_kernel32.GetCurrentProcess.restype = wintypes.HANDLE

_kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
_kernel32.CloseHandle.restype = wintypes.BOOL

_kernel32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
_kernel32.GetExitCodeProcess.restype = wintypes.BOOL

_kernel32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
_kernel32.TerminateProcess.restype = wintypes.BOOL

_advapi32.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
_advapi32.OpenProcessToken.restype = wintypes.BOOL

_advapi32.DuplicateTokenEx.argtypes = [
    wintypes.HANDLE,
    wintypes.DWORD,
    ctypes.c_void_p,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.POINTER(wintypes.HANDLE),
]
_advapi32.DuplicateTokenEx.restype = wintypes.BOOL

_advapi32.SetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
_advapi32.SetTokenInformation.restype = wintypes.BOOL

_advapi32.CreateProcessAsUserW.argtypes = [
    wintypes.HANDLE,
    wintypes.LPCWSTR,
    wintypes.LPWSTR,
    ctypes.c_void_p,
    ctypes.c_void_p,
    wintypes.BOOL,
    wintypes.DWORD,
    ctypes.c_void_p,
    wintypes.LPCWSTR,
    ctypes.POINTER(STARTUPINFOW),
    ctypes.POINTER(PROCESS_INFORMATION),
]
_advapi32.CreateProcessAsUserW.restype = wintypes.BOOL

_userenv.CreateEnvironmentBlock.argtypes = [ctypes.POINTER(ctypes.c_void_p), wintypes.HANDLE, wintypes.BOOL]
_userenv.CreateEnvironmentBlock.restype = wintypes.BOOL

_userenv.DestroyEnvironmentBlock.argtypes = [ctypes.c_void_p]
_userenv.DestroyEnvironmentBlock.restype = wintypes.BOOL


def launch_in_session(session_id: int, extra_args: list[str]) -> tuple[int, int]:
    """
    Launch `python.exe -m server.main <extra_args>` as SYSTEM inside `session_id`.
    Returns (hProcess, pid).
    """
    h_self_token = wintypes.HANDLE()
    if not _advapi32.OpenProcessToken(_kernel32.GetCurrentProcess(), TOKEN_ALL_ACCESS, ctypes.byref(h_self_token)):
        raise OSError(f"OpenProcessToken failed: {ctypes.GetLastError()}")

    h_dup = wintypes.HANDLE()
    env_block = ctypes.c_void_p()
    try:
        if not _advapi32.DuplicateTokenEx(
            h_self_token,
            MAXIMUM_ALLOWED,
            None,
            SecurityIdentification,
            TokenPrimary,
            ctypes.byref(h_dup),
        ):
            raise OSError(f"DuplicateTokenEx failed: {ctypes.GetLastError()}")

        sid_val = wintypes.DWORD(session_id)
        if not _advapi32.SetTokenInformation(h_dup, TokenSessionId, ctypes.byref(sid_val), ctypes.sizeof(sid_val)):
            raise OSError(f"SetTokenInformation(TokenSessionId={session_id}) failed: {ctypes.GetLastError()}")

        _userenv.CreateEnvironmentBlock(ctypes.byref(env_block), h_dup, False)

        exe_path = str(Path(sys.executable).resolve())
        if IS_FROZEN:
            cmd_str = subprocess.list2cmdline([exe_path, "--server", *extra_args])
        else:
            cmd_str = subprocess.list2cmdline([exe_path, "-m", "server.main", *extra_args])
        cmd_buf = ctypes.create_unicode_buffer(cmd_str)

        si = STARTUPINFOW()
        si.cb = ctypes.sizeof(STARTUPINFOW)
        si.lpDesktop = "winsta0\\default"

        pi = PROCESS_INFORMATION()
        flags = CREATE_NO_WINDOW | (CREATE_UNICODE_ENVIRONMENT if env_block.value else 0)

        ok = _advapi32.CreateProcessAsUserW(
            h_dup,
            exe_path,
            cmd_buf,
            None,
            None,
            False,
            flags,
            env_block.value,
            str(PROJECT_ROOT),
            ctypes.byref(si),
            ctypes.byref(pi),
        )
        if not ok:
            raise OSError(f"CreateProcessAsUserW failed: {ctypes.GetLastError()}")

        _kernel32.CloseHandle(pi.hThread)
        return int(pi.hProcess), int(pi.dwProcessId)
    finally:
        if env_block.value:
            _userenv.DestroyEnvironmentBlock(env_block)
        if h_dup.value:
            _kernel32.CloseHandle(h_dup)
        if h_self_token.value:
            _kernel32.CloseHandle(h_self_token)


def is_process_alive(h_proc: int) -> bool:
    code = wintypes.DWORD(0)
    if not _kernel32.GetExitCodeProcess(h_proc, ctypes.byref(code)):
        return False
    return code.value == STILL_ACTIVE


def _kill_pid_tree(pid: int) -> None:
    if pid <= 0:
        return
    try:
        subprocess.run(
            ["taskkill", "/F", "/T", "/PID", str(pid)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
    except Exception:
        pass


def main() -> None:
    extra_args = sys.argv[1:]
    logger.info("RemoteC SYSTEM session launcher starting (args=%s)", extra_args)

    current_session = -1
    current_proc = 0
    current_pid = 0

    try:
        while True:
            active_session = int(_kernel32.WTSGetActiveConsoleSessionId())
            if active_session == 0xFFFFFFFF:
                time.sleep(1.5)
                continue

            alive = bool(current_proc) and is_process_alive(current_proc)
            if not alive or active_session != current_session:
                if current_proc:
                    if alive:
                        logger.info("Console session changed (%s -> %s), restarting worker PID %s", current_session, active_session, current_pid)
                        _kill_pid_tree(current_pid)
                    _kernel32.CloseHandle(current_proc)
                    current_proc = 0
                    current_pid = 0

                try:
                    current_proc, current_pid = launch_in_session(active_session, extra_args)
                    current_session = active_session
                    logger.info("Launched RemoteC SYSTEM worker PID %s in console session %s", current_pid, active_session)
                except Exception as exc:
                    logger.error("Failed to launch worker in session %s: %s", active_session, exc)
                    time.sleep(3.0)
                    continue

            time.sleep(2.0)
    except KeyboardInterrupt:
        pass
    finally:
        if current_pid:
            _kill_pid_tree(current_pid)
        if current_proc:
            _kernel32.CloseHandle(current_proc)


if __name__ == "__main__":
    main()
