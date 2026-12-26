from __future__ import annotations

import asyncio
import logging
import threading
import time
import winreg
from typing import Optional

import av
import simplejpeg

logger = logging.getLogger("remotec.camera")

# DirectShow KSCATEGORY_VIDEO_CAMERA / KSCATEGORY_CAPTURE registry class
_CAPTURE_CLASSES = (
    r"SYSTEM\CurrentControlSet\Control\DeviceClasses\{e5323777-f976-4f5b-9b55-b94699c46e44}",
    r"SYSTEM\CurrentControlSet\Control\DeviceClasses\{65e8773d-8f56-11d0-a3b9-00a0c9223196}",
)


def list_camera_devices() -> list[dict[str, str | bool]]:
    """
    Fast (<2ms) Windows webcam discovery via DirectShow DeviceClasses registry.
    Prioritizes standard RGB cameras over Windows Hello IR cameras.
    """
    names: list[str] = []
    for cls_path in _CAPTURE_CLASSES:
        try:
            with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, cls_path) as root:
                i = 0
                while True:
                    try:
                        sub_name = winreg.EnumKey(root, i)
                        i += 1
                    except OSError:
                        break
                    # Only inspect video/USB/camera device entries
                    for sub_suffix in (r"\#GLOBAL\Device Parameters", r"\#GLOBAL"):
                        try:
                            with winreg.OpenKey(root, sub_name + sub_suffix) as sub:
                                friendly, _ = winreg.QueryValueEx(sub, "FriendlyName")
                                fn = str(friendly).strip()
                                if fn and fn not in names and "audio" not in fn.lower() and "mic" not in fn.lower() and "麦克风" not in fn:
                                    names.append(fn)
                                break
                        except OSError:
                            continue
        except OSError:
            continue
        if names:
            break

    if not names:
        names = ["Integrated Camera"]

    def _sort_key(name: str) -> tuple[int, str]:
        low = name.lower()
        is_ir = "ir " in low or low.endswith(" ir") or "infrared" in low
        return (1 if is_ir else 0, name.lower())

    names.sort(key=_sort_key)
    return [{"name": n, "is_default": idx == 0} for idx, n in enumerate(names)]


class CameraSession:
    """
    Per-connection DirectShow webcam streamer.
    Opens the camera lazily on start() and releases hardware immediately on stop().
    """

    def __init__(self, device_name: str, quality: int = 80) -> None:
        self.device_name = device_name
        self.quality = max(45, min(95, int(quality)))
        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._error: Optional[str] = None

    def start(self, loop: asyncio.AbstractEventLoop) -> asyncio.Queue[bytes | dict]:
        queue: asyncio.Queue[bytes | dict] = asyncio.Queue(maxsize=3)
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._run,
            args=(loop, queue),
            daemon=True,
            name=f"Camera-{self.device_name}",
        )
        self._thread.start()
        return queue

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread and self._thread.is_alive():
            self._thread.join(timeout=2.0)

    @staticmethod
    def _push_latest(q: asyncio.Queue, item) -> None:
        if q.full():
            try:
                q.get_nowait()
            except asyncio.QueueEmpty:
                pass
        try:
            q.put_nowait(item)
        except asyncio.QueueFull:
            pass

    def _open_container(self):
        url = f"video={self.device_name}"
        # Try 1280x720 @ 30fps first, then fallback to camera native defaults
        attempts = [
            {"video_size": "1280x720", "framerate": "30"},
            {"video_size": "640x480", "framerate": "30"},
            {},
        ]
        last_exc: Optional[Exception] = None
        for opts in attempts:
            try:
                return av.open(url, format="dshow", options=opts)
            except Exception as exc:
                last_exc = exc
        raise RuntimeError(f"无法打开摄像头「{self.device_name}」: {last_exc}")

    def _run(self, loop: asyncio.AbstractEventLoop, queue: asyncio.Queue) -> None:
        container = None
        try:
            container = self._open_container()
            stream = container.streams.video[0]
            w = stream.width or 1280
            h = stream.height or 720
            loop.call_soon_threadsafe(
                self._push_latest,
                queue,
                {"type": "camera_info", "device": self.device_name, "width": w, "height": h},
            )

            last_sent = 0.0
            for frame in container.decode(video=0):
                if self._stop_event.is_set():
                    break
                now = time.monotonic()
                # Cap at ~30 FPS for crisp, low-bandwidth viewing
                if now - last_sent < 0.032:
                    continue
                last_sent = now
                rgb = frame.to_ndarray(format="rgb24")
                jpg = simplejpeg.encode_jpeg(rgb, quality=self.quality, colorspace="RGB", fastdct=True)
                if not loop.is_closed():
                    loop.call_soon_threadsafe(self._push_latest, queue, jpg)
        except Exception as exc:
            self._error = str(exc)
            logger.warning("Camera stream error: %s", exc)
            if not loop.is_closed():
                loop.call_soon_threadsafe(
                    self._push_latest,
                    queue,
                    {"type": "camera_error", "message": str(exc)},
                )
        finally:
            if container is not None:
                try:
                    container.close()
                except Exception:
                    pass
            if not loop.is_closed():
                loop.call_soon_threadsafe(self._push_latest, queue, {"type": "camera_closed"})
