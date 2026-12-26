from __future__ import annotations

import ctypes
import io
import logging
import threading
import time
from dataclasses import dataclass
from typing import Optional

import mss
import numpy as np
from PIL import Image

from .win32_desktop import attach_thread_to_input_desktop, get_input_desktop_name

logger = logging.getLogger("remotec.capture")

try:
    import dxcam_cpp as _dxcam  # type: ignore
except Exception:
    _dxcam = None  # type: ignore

try:
    import simplejpeg as _simplejpeg  # type: ignore
except Exception:
    _simplejpeg = None  # type: ignore


def enable_dpi_awareness() -> None:
    """Ensure physical pixel coordinates match DXGI/mss and Win32 SendInput on HiDPI displays."""
    try:
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    except Exception:
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:
            try:
                ctypes.windll.user32.SetProcessDPIAware()
            except Exception:
                pass


@dataclass
class MonitorInfo:
    index: int  # 1-based for individual displays, 0 for "All Monitors"
    name: str
    left: int
    top: int
    width: int
    height: int


@dataclass
class CapturedFrame:
    jpeg_bytes: bytes
    full_width: int
    full_height: int
    x: int
    y: int
    width: int
    height: int
    is_partial: bool
    monitor_index: int
    timestamp_ms: int
    changed: bool


class _SharedDXGIManager:
    """Shared DXGI Desktop Duplication manager (one duplication per monitor output)."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cams: dict[int, object] = {}
        self._last_frames: dict[int, tuple[np.ndarray, int]] = {}
        self._failed_monitors: set[int] = set()

    def grab_rgb(self, monitor_index: int) -> tuple[Optional[np.ndarray], int, bool]:
        if _dxcam is None or monitor_index <= 0 or monitor_index in self._failed_monitors:
            return None, 0, False

        output_idx = monitor_index - 1
        with self._lock:
            cam = self._cams.get(monitor_index)
            if cam is None:
                try:
                    cam = _dxcam.create(output_idx=output_idx, output_color="RGB")
                    self._cams[monitor_index] = cam
                except Exception as exc:
                    logger.debug("DXGI init unavailable on monitor %s: %s", monitor_index, exc)
                    return None, 0, False

            try:
                frame = cam.grab()  # type: ignore[attr-defined]
            except Exception as exc:
                logger.debug("DXGI grab error on monitor %s (likely desktop switch): %s", monitor_index, exc)
                self._cams.pop(monitor_index, None)
                return None, 0, False

            if frame is not None:
                prev_seq = self._last_frames.get(monitor_index, (None, 0))[1]
                seq = prev_seq + 1
                self._last_frames[monitor_index] = (frame, seq)
                return frame, seq, True

            cached = self._last_frames.get(monitor_index)
            if cached is not None:
                return None, cached[1], True
            return None, 0, True

    def get_latest_cached(self, monitor_index: int) -> Optional[np.ndarray]:
        with self._lock:
            cached = self._last_frames.get(monitor_index)
            return cached[0] if cached is not None else None


_SHARED_DXGI = _SharedDXGIManager()

# Exact IEC 61966-2-1 linear -> sRGB OETF LUT (fixes Windows HDR DXGI dark/shifted colors)
_LIN_RAMP = np.arange(256, dtype=np.float32) / 255.0
_SRGB_CURVE = np.where(
    _LIN_RAMP <= 0.0031308,
    _LIN_RAMP * 12.92,
    1.055 * np.power(np.maximum(_LIN_RAMP, 1e-7), 1.0 / 2.4) - 0.055,
)
SRGB_LUT: np.ndarray = np.clip(np.round(_SRGB_CURVE * 255.0), 0, 255).astype(np.uint8)


def _encode_jpeg_rgb(rgb: np.ndarray, quality: int, crisp_444: bool) -> bytes:
    q = max(35, min(95, int(quality)))
    if _simplejpeg is not None:
        contig = rgb if rgb.flags["C_CONTIGUOUS"] else np.ascontiguousarray(rgb)
        return _simplejpeg.encode_jpeg(
            contig,
            quality=q,
            colorspace="RGB",
            colorsubsampling="444" if crisp_444 else "420",
            fastdct=not crisp_444,
        )
    img = Image.fromarray(rgb, mode="RGB")
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=q, subsampling=0 if crisp_444 else 2, optimize=False)
    return buf.getvalue()


def _resize_rgb(rgb: np.ndarray, max_width: int) -> np.ndarray:
    h, w = rgb.shape[:2]
    if max_width <= 0 or w <= max_width:
        return rgb
    scale = max_width / float(w)
    new_w = max(320, int(round(w * scale)))
    new_h = max(180, int(round(h * scale)))
    img = Image.fromarray(rgb, mode="RGB").resize((new_w, new_h), Image.Resampling.BILINEAR)
    return np.asarray(img)


class ScreenCapturer:
    """
    Ultra-low-latency Windows screen capturer supporting:
    - Fast DXGI Desktop Duplication (~0.5ms grab)
    - Automatic Winlogon Lock Screen / UAC desktop switching when running as SYSTEM service
    - Raw RGB delivery for H.264 60FPS streaming
    - Motion-adaptive TurboJPEG + dirty-rect fallback for non-WebCodecs clients
    """

    def __init__(self) -> None:
        enable_dpi_awareness()
        self._tls = threading.local()
        self._prev_rgb: Optional[np.ndarray] = None
        self._prev_monitor: int = -1
        self._last_dxgi_seq: int = -1
        self._last_h264_thumb: Optional[np.ndarray] = None
        self._needs_crisp_refine: bool = False
        self._last_motion_time: float = 0.0
        self._last_desktop_name: str = "Default"
        self._last_desk_check_t: float = 0.0
        self._cached_desk_name: str = "Default"
        self._hdr_linear_detected: Optional[bool] = None

    @property
    def needs_srgb_lut(self) -> bool:
        return bool(self._hdr_linear_detected)

    def _detect_hdr_linear(self, monitor_index: int, dx_rgb: np.ndarray) -> bool:
        """
        Detect if Windows HDR is active (DXGI outputs linear scRGB without sRGB gamma).
        Compares midtone brightness against a single GDI mss reference frame.
        """
        if self._hdr_linear_detected is not None:
            return self._hdr_linear_detected
        try:
            ref = self._grab_mss_rgb(monitor_index)
            if ref is None or ref.shape != dx_rgb.shape:
                return False
            # Subsample for instant (<1ms) comparison
            r_sub = ref[::8, ::8].astype(np.float32)
            d_sub = dx_rgb[::8, ::8].astype(np.float32)
            mask = (r_sub > 40) & (r_sub < 190)
            if int(mask.sum()) < 200:
                return False
            ratio = float(d_sub[mask].mean() / max(1.0, r_sub[mask].mean()))
            self._hdr_linear_detected = ratio < 0.72
            if self._hdr_linear_detected:
                logger.info(
                    "Detected Windows HDR linear DXGI surface (midtone ratio=%.2f); enabling exact sRGB LUT.",
                    ratio,
                )
            return self._hdr_linear_detected
        except Exception:
            return False

    def _get_sct(self) -> mss.MSS:
        sct = getattr(self._tls, "sct", None)
        if sct is None:
            sct = mss.MSS()
            self._tls.sct = sct
        return sct

    def _reset_tls_sct(self) -> None:
        sct = getattr(self._tls, "sct", None)
        if sct is not None:
            try:
                sct.close()
            except Exception:
                pass
            self._tls.sct = None

    def list_monitors(self) -> list[MonitorInfo]:
        attach_thread_to_input_desktop()
        sct = self._get_sct()
        monitors = sct.monitors
        result: list[MonitorInfo] = []
        for idx in range(1, len(monitors)):
            m = monitors[idx]
            result.append(
                MonitorInfo(
                    index=idx,
                    name=f"显示器 {idx} ({m['width']}×{m['height']})",
                    left=int(m["left"]),
                    top=int(m["top"]),
                    width=int(m["width"]),
                    height=int(m["height"]),
                )
            )
        if len(monitors) > 2:
            m0 = monitors[0]
            result.append(
                MonitorInfo(
                    index=0,
                    name=f"全部显示器 ({m0['width']}×{m0['height']})",
                    left=int(m0["left"]),
                    top=int(m0["top"]),
                    width=int(m0["width"]),
                    height=int(m0["height"]),
                )
            )
        elif not result and monitors:
            m0 = monitors[0]
            result.append(
                MonitorInfo(
                    index=0,
                    name=f"主显示器 ({m0['width']}×{m0['height']})",
                    left=int(m0["left"]),
                    top=int(m0["top"]),
                    width=int(m0["width"]),
                    height=int(m0["height"]),
                )
            )
        return result

    def get_monitor_rect(self, monitor_index: int) -> dict[str, int]:
        sct = self._get_sct()
        monitors = sct.monitors
        if 0 <= monitor_index < len(monitors):
            return monitors[monitor_index]
        return monitors[1] if len(monitors) > 1 else monitors[0]

    def reset_diff(self, monitor_index: Optional[int] = None) -> None:
        self._prev_rgb = None
        self._last_dxgi_seq = -1
        self._last_h264_thumb = None
        self._needs_crisp_refine = False
        self._hdr_linear_detected = None

    def _grab_mss_rgb(self, monitor_index: int) -> Optional[np.ndarray]:
        ok, desk_name = attach_thread_to_input_desktop()
        if desk_name != self._last_desktop_name:
            self._last_desktop_name = desk_name
            self._reset_tls_sct()
        if not ok and desk_name == "Locked":
            return None
        try:
            sct = self._get_sct()
            rect = self.get_monitor_rect(monitor_index)
            raw = sct.grab(rect)
            arr = np.frombuffer(raw.bgra, dtype=np.uint8).reshape((raw.height, raw.width, 4))
            return np.ascontiguousarray(arr[:, :, 2::-1])
        except Exception:
            self._reset_tls_sct()
            return None

    def grab_rgb_if_changed(self, monitor_index: int = 1, force: bool = False) -> tuple[Optional[np.ndarray], bool]:
        """
        Fast raw RGB grab for H.264 60FPS pipeline.
        Returns (rgb_or_None, apply_srgb_lut).
        """
        if monitor_index != self._prev_monitor:
            self._prev_monitor = monitor_index
            self._last_dxgi_seq = -1
            self._last_h264_thumb = None
            self._hdr_linear_detected = None
            force = True

        now_t = time.monotonic()
        if force or (now_t - self._last_desk_check_t) >= 0.25:
            self._cached_desk_name = get_input_desktop_name()
            self._last_desk_check_t = now_t
        desk = self._cached_desk_name
        if desk == "Winlogon":
            rgb = self._grab_mss_rgb(monitor_index)
            if rgb is None:
                return None, False
            thumb = rgb[::16, ::16, 1]
            if not force and self._last_h264_thumb is not None and self._last_h264_thumb.shape == thumb.shape:
                if np.array_equal(thumb, self._last_h264_thumb):
                    return None, False
            self._last_h264_thumb = thumb.copy()
            return rgb, False
        elif desk == "Locked":
            return None, False

        dxgi_frame, seq, used_dxgi = _SHARED_DXGI.grab_rgb(monitor_index)
        if used_dxgi:
            if dxgi_frame is not None:
                self._last_dxgi_seq = seq
                need_lut = self._detect_hdr_linear(monitor_index, dxgi_frame)
                return dxgi_frame, need_lut
            if seq != self._last_dxgi_seq and seq > 0:
                cached = _SHARED_DXGI.get_latest_cached(monitor_index)
                if cached is not None:
                    self._last_dxgi_seq = seq
                    need_lut = self._detect_hdr_linear(monitor_index, cached)
                    return cached, need_lut
            if force:
                cached = _SHARED_DXGI.get_latest_cached(monitor_index)
                if cached is not None:
                    need_lut = self._detect_hdr_linear(monitor_index, cached)
                    return cached, need_lut
                return self._grab_mss_rgb(monitor_index), False
            return None, False

        rgb = self._grab_mss_rgb(monitor_index)
        if rgb is None:
            return None, False
        thumb = rgb[::16, ::16, 1]
        if not force and self._last_h264_thumb is not None and self._last_h264_thumb.shape == thumb.shape:
            if np.array_equal(thumb, self._last_h264_thumb):
                return None, False
        self._last_h264_thumb = thumb.copy()
        return rgb, False

    def capture(
        self,
        monitor_index: int = 1,
        max_width: int = 0,
        quality: int = 86,
        force: bool = False,
    ) -> CapturedFrame:
        """Motion-adaptive TurboJPEG + dirty-rect capture (fallback when WebCodecs H.264 isn't active)."""
        now = time.monotonic()
        ts_ms = int(time.time() * 1000)

        if monitor_index != self._prev_monitor:
            self._prev_rgb = None
            self._prev_monitor = monitor_index
            self._last_dxgi_seq = -1
            self._needs_crisp_refine = False
            force = True

        now_t = time.monotonic()
        if force or (now_t - self._last_desk_check_t) >= 0.25:
            self._cached_desk_name = get_input_desktop_name()
            self._last_desk_check_t = now_t
        desk = self._cached_desk_name
        rgb: Optional[np.ndarray] = None

        if desk == "Locked":
            return CapturedFrame(b"", 0, 0, 0, 0, 0, 0, False, monitor_index, ts_ms, False)
        elif desk == "Winlogon":
            rgb = self._grab_mss_rgb(monitor_index)
            if rgb is None:
                return CapturedFrame(b"", 0, 0, 0, 0, 0, 0, False, monitor_index, ts_ms, False)
        else:
            dxgi_frame, seq, used_dxgi = _SHARED_DXGI.grab_rgb(monitor_index)
            if used_dxgi:
                if dxgi_frame is not None:
                    rgb = dxgi_frame
                    self._last_dxgi_seq = seq
                elif seq != self._last_dxgi_seq and seq > 0:
                    cached = _SHARED_DXGI.get_latest_cached(monitor_index)
                    if cached is not None:
                        rgb = cached
                        self._last_dxgi_seq = seq
                elif force:
                    cached = _SHARED_DXGI.get_latest_cached(monitor_index)
                    rgb = cached if cached is not None else self._grab_mss_rgb(monitor_index)
                elif self._needs_crisp_refine and self._prev_rgb is not None and (now - self._last_motion_time) >= 0.18:
                    self._needs_crisp_refine = False
                    full_h, full_w = self._prev_rgb.shape[:2]
                    jpeg = _encode_jpeg_rgb(self._prev_rgb, min(92, max(quality, 86)), crisp_444=True)
                    return CapturedFrame(jpeg, full_w, full_h, 0, 0, full_w, full_h, False, monitor_index, ts_ms, True)
                else:
                    return CapturedFrame(b"", 0, 0, 0, 0, 0, 0, False, monitor_index, ts_ms, False)
            else:
                rgb = self._grab_mss_rgb(monitor_index)

        if rgb is None:
            return CapturedFrame(b"", 0, 0, 0, 0, 0, 0, False, monitor_index, ts_ms, False)

        # Downscale FIRST before applying sRGB LUT so LUT runs on far fewer pixels (3ms vs 27ms!)
        needs_lut = desk == "Default" and self._detect_hdr_linear(monitor_index, rgb)
        scaled = _resize_rgb(rgb, max_width if max_width > 0 else 1920)
        if needs_lut:
            scaled = SRGB_LUT[scaled]
        full_h, full_w = scaled.shape[:2]

        prev = self._prev_rgb
        if force or prev is None or prev.shape != scaled.shape:
            self._prev_rgb = scaled.copy()
            self._needs_crisp_refine = False
            self._last_motion_time = now
            jpeg = _encode_jpeg_rgb(scaled, quality, crisp_444=True)
            return CapturedFrame(jpeg, full_w, full_h, 0, 0, full_w, full_h, False, monitor_index, ts_ms, True)

        step = 8
        diff = (
            (scaled[::step, ::step, 1] != prev[::step, ::step, 1])
            | (scaled[::step, ::step, 0] != prev[::step, ::step, 0])
            | (scaled[::step, ::step, 2] != prev[::step, ::step, 2])
        )
        ys = np.any(diff, axis=1)
        y_idx = np.flatnonzero(ys)
        if y_idx.size == 0:
            if self._needs_crisp_refine and (now - self._last_motion_time) >= 0.18:
                self._needs_crisp_refine = False
                jpeg = _encode_jpeg_rgb(scaled, min(92, max(quality, 86)), crisp_444=True)
                return CapturedFrame(jpeg, full_w, full_h, 0, 0, full_w, full_h, False, monitor_index, ts_ms, True)
            return CapturedFrame(b"", 0, 0, 0, 0, 0, 0, False, monitor_index, ts_ms, False)

        xs = np.any(diff[y_idx[0] : y_idx[-1] + 1], axis=0)
        x_idx = np.flatnonzero(xs)

        pad = 16
        y0 = max(0, (int(y_idx[0]) * step - pad) & ~15)
        y1 = min(full_h, ((int(y_idx[-1]) + 1) * step + pad + 15) & ~15)
        x0 = max(0, (int(x_idx[0]) * step - pad) & ~15)
        x1 = min(full_w, ((int(x_idx[-1]) + 1) * step + pad + 15) & ~15)

        rw = max(16, x1 - x0)
        rh = max(16, y1 - y0)
        area_ratio = (rw * rh) / float(max(1, full_w * full_h))

        self._prev_rgb = scaled.copy()
        self._last_motion_time = now

        if area_ratio <= 0.45:
            patch = np.ascontiguousarray(scaled[y0:y1, x0:x1])
            jpeg = _encode_jpeg_rgb(patch, min(92, max(quality, 86)), crisp_444=True)
            return CapturedFrame(jpeg, full_w, full_h, x0, y0, rw, rh, True, monitor_index, ts_ms, True)

        # Heavy full-screen motion in JPEG fallback: dynamically downscale to fast 1280px (~35KB, 50FPS!)
        # Keep logical full_w/full_h constant so the client canvas never resizes or clips partial patches!
        self._needs_crisp_refine = True
        motion_img = _resize_rgb(scaled, 1280) if full_w > 1280 else scaled
        jpeg = _encode_jpeg_rgb(motion_img, 68, crisp_444=False)
        return CapturedFrame(jpeg, full_w, full_h, 0, 0, full_w, full_h, False, monitor_index, ts_ms, True)
