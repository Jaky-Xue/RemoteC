"""
Ultra-low-latency Stereo IMA-ADPCM 4:1 Audio Encoder (24kHz stereo = 192 kbps, 8x smaller than 48kHz PCM!).

Self-contained per-packet predictor headers mean ZERO drift or audio popping even if a packet
is dropped on 4G/5G Tailscale networks, with < 5ms algorithmic latency.
"""
from __future__ import annotations

import struct
import numpy as np

_INDEX_TABLE = (
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8,
)

_STEP_TABLE = (
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
    19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
    50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
    130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
    337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
    876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
    2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
    5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
)


def _encode_channel_sample(sample: int, pred: int, idx: int) -> tuple[int, int, int]:
    step = _STEP_TABLE[idx]
    diff = sample - pred
    sign = 0
    if diff < 0:
        sign = 8
        diff = -diff

    delta = 0
    vpdiff = step >> 3
    if diff >= step:
        delta |= 4
        diff -= step
        vpdiff += step
    step >>= 1
    if diff >= step:
        delta |= 2
        diff -= step
        vpdiff += step
    step >>= 1
    if diff >= step:
        delta |= 1
        vpdiff += step

    if sign:
        pred -= vpdiff
    else:
        pred += vpdiff

    if pred > 32767:
        pred = 32767
    elif pred < -32768:
        pred = -32768

    nibble = delta | sign
    idx += _INDEX_TABLE[nibble]
    if idx < 0:
        idx = 0
    elif idx > 88:
        idx = 88
    return nibble, pred, idx


def encode_stereo_ima_adpcm(pcm_int16_bytes: bytes, channels: int = 2, downsample_2x: bool = True) -> bytes:
    """
    Encode interleaved Int16 PCM into a self-contained Stereo IMA-ADPCM packet:
      Header (8 bytes): <hBBhBB  (pred_L, idx_L, flags, pred_R, idx_R, reserved)
      Payload (N bytes): 1 byte per stereo frame -> low nibble = Left, high nibble = Right.
    With downsample_2x=True on 48kHz stereo: 1.54 Mbps -> 192 kbps (8x compression!).
    """
    samples = np.frombuffer(pcm_int16_bytes, dtype=np.int16)
    if channels >= 2:
        n_frames = len(samples) // channels
        if n_frames < 2:
            return b""
        stereo = samples[: n_frames * channels].reshape((n_frames, channels))
        left = stereo[:, 0]
        right = stereo[:, 1]
    else:
        n_frames = len(samples)
        if n_frames < 2:
            return b""
        left = samples
        right = samples

    if downsample_2x and n_frames >= 4:
        m = (n_frames // 2) * 2
        left = ((left[:m:2].astype(np.int32) + left[1:m:2].astype(np.int32)) >> 1).astype(np.int16)
        right = ((right[:m:2].astype(np.int32) + right[1:m:2].astype(np.int32)) >> 1).astype(np.int16)

    n = len(left)
    if n < 2:
        return b""

    pred_l = int(left[0])
    pred_r = int(right[0])
    idx_l = 0
    idx_r = 0

    out = bytearray(8 + (n - 1))
    flags = 1 if downsample_2x else 0
    struct.pack_into("<hBBhBB", out, 0, pred_l, idx_l, flags, pred_r, idx_r, 0)

    l_list = left.tolist()
    r_list = right.tolist()
    for i in range(1, n):
        nl, pred_l, idx_l = _encode_channel_sample(l_list[i], pred_l, idx_l)
        nr, pred_r, idx_r = _encode_channel_sample(r_list[i], pred_r, idx_r)
        out[7 + i] = (nl & 0x0F) | ((nr & 0x0F) << 4)

    return bytes(out)
