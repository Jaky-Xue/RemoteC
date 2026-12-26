from __future__ import annotations

import asyncio
import logging
import threading
from dataclasses import dataclass
from typing import Optional

import numpy as np

logger = logging.getLogger("remotec.audio")

try:
    import pyaudiowpatch as pyaudio  # type: ignore
except Exception:
    pyaudio = None  # type: ignore


@dataclass
class AudioFormat:
    sample_rate: int
    channels: int
    device_name: str


class AudioLoopbackHub:
    """
    Captures Windows system output audio via WASAPI Loopback (pyaudiowpatch)
    and fans out PCM16 frames to subscribed async queues.
    Runs lazily only when at least one client is listening.
    """

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._subscribers: set[tuple[asyncio.AbstractEventLoop, asyncio.Queue[bytes]]] = set()
        self._thread: Optional[threading.Thread] = None
        self._stop_event = threading.Event()
        self._format: Optional[AudioFormat] = None
        self._last_error: Optional[str] = None

    @property
    def available(self) -> bool:
        return pyaudio is not None

    @property
    def current_format(self) -> Optional[AudioFormat]:
        return self._format

    @property
    def last_error(self) -> Optional[str]:
        return self._last_error

    def probe_default_loopback(self) -> Optional[AudioFormat]:
        if pyaudio is None:
            self._last_error = "未安装 pyaudiowpatch，系统音频回传不可用"
            return None
        try:
            with pyaudio.PyAudio() as p:
                wasapi_info = p.get_host_api_info_by_type(pyaudio.paWASAPI)
                default_speakers = p.get_device_info_by_index(wasapi_info["defaultOutputDevice"])
                if not default_speakers.get("isLoopbackDevice", False):
                    for loopback in p.get_loopback_device_info_generator():
                        if default_speakers["name"] in loopback["name"]:
                            default_speakers = loopback
                            break
                rate = int(default_speakers["defaultSampleRate"])
                ch = min(2, max(1, int(default_speakers["maxInputChannels"])))
                fmt = AudioFormat(
                    sample_rate=rate,
                    channels=ch,
                    device_name=str(default_speakers["name"]),
                )
                self._format = fmt
                self._last_error = None
                return fmt
        except Exception as exc:
            self._last_error = f"无法检测 WASAPI 音频回环设备: {exc}"
            logger.warning(self._last_error)
            return None

    def subscribe(self, loop: asyncio.AbstractEventLoop) -> tuple[asyncio.Queue[bytes], Optional[AudioFormat]]:
        queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=12)
        fmt = self.probe_default_loopback()
        if fmt is None:
            return queue, None
        with self._lock:
            self._subscribers.add((loop, queue))
            if self._thread is None or not self._thread.is_alive():
                self._stop_event.clear()
                self._thread = threading.Thread(target=self._capture_loop, daemon=True, name="AudioLoopback")
                self._thread.start()
        return queue, fmt

    def unsubscribe(self, loop: asyncio.AbstractEventLoop, queue: asyncio.Queue[bytes]) -> None:
        with self._lock:
            self._subscribers.discard((loop, queue))
            if not self._subscribers:
                self._stop_event.set()

    def stop(self) -> None:
        with self._lock:
            self._subscribers.clear()
            self._stop_event.set()

    def _broadcast(self, pcm_bytes: bytes) -> None:
        with self._lock:
            subs = list(self._subscribers)
        for loop, q in subs:
            if loop.is_closed():
                continue
            try:
                loop.call_soon_threadsafe(self._enqueue_drop_oldest, q, pcm_bytes)
            except Exception:
                pass

    @staticmethod
    def _enqueue_drop_oldest(q: asyncio.Queue[bytes], data: bytes) -> None:
        if q.full():
            try:
                q.get_nowait()
            except asyncio.QueueEmpty:
                pass
        try:
            q.put_nowait(data)
        except asyncio.QueueFull:
            pass

    def _capture_loop(self) -> None:
        if pyaudio is None:
            return
        try:
            with pyaudio.PyAudio() as p:
                wasapi_info = p.get_host_api_info_by_type(pyaudio.paWASAPI)
                default_speakers = p.get_device_info_by_index(wasapi_info["defaultOutputDevice"])
                if not default_speakers.get("isLoopbackDevice", False):
                    for loopback in p.get_loopback_device_info_generator():
                        if default_speakers["name"] in loopback["name"]:
                            default_speakers = loopback
                            break

                rate = int(default_speakers["defaultSampleRate"])
                in_channels = max(1, int(default_speakers["maxInputChannels"]))
                out_channels = min(2, in_channels)
                # ~20ms per chunk for ultra-low latency
                frames_per_buffer = max(256, int(rate * 0.02))

                self._format = AudioFormat(
                    sample_rate=rate,
                    channels=out_channels,
                    device_name=str(default_speakers["name"]),
                )

                stream = p.open(
                    format=pyaudio.paInt16,
                    channels=in_channels,
                    rate=rate,
                    frames_per_buffer=frames_per_buffer,
                    input=True,
                    input_device_index=int(default_speakers["index"]),
                )
                try:
                    while not self._stop_event.is_set():
                        data = stream.read(frames_per_buffer, exception_on_overflow=False)
                        if not data:
                            continue
                        if in_channels > 2:
                            arr = np.frombuffer(data, dtype=np.int16).reshape(-1, in_channels)
                            data = arr[:, :2].tobytes()
                        self._broadcast(data)
                finally:
                    stream.stop_stream()
                    stream.close()
        except Exception as exc:
            self._last_error = f"音频采集异常: {exc}"
            logger.warning(self._last_error)
