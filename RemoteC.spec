# -*- mode: python ; coding: utf-8 -*-
from pathlib import Path
from PyInstaller.utils.hooks import collect_all, collect_submodules

ROOT = Path(SPECPATH)

datas = []
binaries = []
hiddenimports = [
    "uvicorn.logging",
    "uvicorn.loops",
    "uvicorn.loops.auto",
    "uvicorn.protocols",
    "uvicorn.protocols.http",
    "uvicorn.protocols.http.auto",
    "uvicorn.protocols.http.h11_impl",
    "uvicorn.protocols.http.httptools_impl",
    "uvicorn.protocols.websockets",
    "uvicorn.protocols.websockets.auto",
    "uvicorn.protocols.websockets.websockets_impl",
    "uvicorn.lifespan",
    "uvicorn.lifespan.on",
    "websockets",
    "PIL.ImageTk",
    "comtypes",
    "pycaw",
    "pycaw.pycaw",
    "server.main",
    "server.session_launcher",
    "server.native_stream",
    "server.fec_rs",
    "server.audio_codec",
    "server.udp_streamer",
    "server.h264_encoder",
    "server.screen_capture",
    "server.audio_capture",
    "server.camera_capture",
    "server.files_api",
    "server.win32_input",
    "server.win32_system",
    "server.win32_desktop",
    "server.auth",
    "server.config",
    "server.tls_util",
]

# Bundle compiled web frontend, desktop WebView2 UI, and brand icons
static_dir = ROOT / "server" / "static"
if static_dir.exists():
    datas.append((str(static_dir), "server/static"))

desktop_ui = ROOT / "server" / "desktop_ui.html"
if desktop_ui.exists():
    datas.append((str(desktop_ui), "server"))

assets_dir = ROOT / "assets"
if assets_dir.exists():
    datas.append((str(assets_dir), "assets"))

# Collect native C/FFmpeg/DXGI/TurboJPEG/WASAPI/WebView2 extensions cleanly
for pkg in ("av", "dxcam_cpp", "simplejpeg", "pyaudiowpatch", "mss", "qrcode", "webview", "pythonnet", "clr_loader"):
    try:
        d, b, h = collect_all(pkg)
        datas += d
        binaries += b
        hiddenimports += h
    except Exception:
        pass

hiddenimports += collect_submodules("server")

a = Analysis(
    [str(ROOT / "server" / "desktop_app.py")],
    pathex=[str(ROOT)],
    binaries=binaries,
    datas=datas,
    hiddenimports=list(set(hiddenimports)),
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=["pytest", "IPython", "matplotlib", "scipy", "pandas"],
    noarchive=False,
)

pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name="RemoteC",
    icon=str(ROOT / "assets" / "remotec.ico"),
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    upx_exclude=[],
    runtime_tmpdir=None,
    console=False,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
)
