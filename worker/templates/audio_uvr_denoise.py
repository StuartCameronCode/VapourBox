"""Soundtrack noise removal with UVR-DeNoise-Lite: Audio Restoration's
step 9a (worker/src/audio_restoration.rs, task #155, issue #164).

A standalone program, not a VapourSynth script: the worker runs it with the
deps bundle's Python between two ffmpeg runs:

    python audio_uvr_denoise.py --model <addons>/audio-uvr-denoise/audio-uvr-denoise-lite.onnx
        --ai-runtime <addons>/ai-runtime --in in.f32 --out out.f32
        --channels N --mix M [--piece 60] [--overlap 2] [--force-cpu]

`in.f32` is raw interleaved float32 at 44.1 kHz (the model's rate; ffmpeg
resamples on either side); `out.f32` gets exactly as many frames.

The model is Ultimate Vocal Remover's UVR-DeNoise-Lite (VR architecture v5.1,
TRvlvr/model_repo, release all_public_uvr_models; its weights state no
licence and are the user-chosen `audio-uvr-denoise` add-on), exported to ONNX
by Scripts/models/make_audio_uvr_denoise.py. It outputs the *noise* of a
recording as a magnitude mask; the result is (1 - mask) |X| e^{i phase}.

Everything around the network is a NumPy port of UVR's VR path for this
model (one band: a 2048-point STFT at 44.1 kHz, hop 1024, the v5.1 low-pass
pre-filter, 512-frame windows stepping 384, aggression 5, the inverse STFT),
from Ultimate Vocal Remover's lib_v5 (Anjok07/ultimatevocalremovergui, MIT,
"Copyright (c) 2022 Anjok07, Aufr33"; the VR architecture from
tsurumeso/vocal-remover, MIT, "Copyright (c) 2019 tsurumeso") as copied in
python-audio-separator 0.49.1 (MIT, "Copyright (c) 2023 karaokenerds").

    Permission is hereby granted, free of charge, to any person obtaining a
    copy of this software and associated documentation files (the
    "Software"), to deal in the Software without restriction, including
    without limitation the rights to use, copy, modify, merge, publish,
    distribute, sublicense, and/or sell copies of the Software, and to
    permit persons to whom the Software is furnished to do so, subject to
    the following conditions: The above copyright notice and this permission
    notice shall be included in all copies or substantial portions of the
    Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
    EXPRESS OR IMPLIED.

docs/reports/issue-164-uvr-rnnoise-addons measured the port against UVR's
own PyTorch output (126-143 dB SI-SDR); docs/reports/issue-164-uvr-denoise-addon
measures this streaming version against it (142.9 dB as one piece, 38.7 dB
chunked against the whole file).

Streaming, in bounded memory:
  - the input is read in pieces of `--piece` seconds (each mapped only
    while it is read, so memory does not grow with the length) with
    linear cross-fades of `--overlap` seconds, each piece fed TAIL more
    samples than it keeps (UVR's output ends up to ~950 samples short);
  - the network's input is divided by the largest STFT magnitude of the
    *whole* input, as UVR does, found by a first pass over the same pieces,
    so the result does not depend on where the pieces fall (each piece's
    own maximum would turn a near-silent piece up to full scale; the report
    measures both); an all-zero input is copied through unchanged;
  - channels go through the stereo network in adjacent pairs (a mono
    channel, or the last of an odd count, as a pair of itself);
  - the output is the dry/wet mix x + mix (y - x) (UVR adds no delay), so
    wherever the model gates the sound it falls by at most
    -20 log10(1 - mix) dB.

Progress: "UVR_PROGRESS <frames done> <total frames>" lines on stdout (both
passes count, so the total is twice the frames per pair), and one
"UVR_PROVIDER <provider>" line. Errors: a Python traceback on stderr and a
non-zero exit. Deterministic: two runs write identical bytes.
"""
import argparse
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)
import ai_runtime  # noqa: E402  (beside this file in templates/)


def _setup_from_argv():
    """NumPy, like ONNX Runtime, comes from the ai-runtime add-on, so its
    site-packages must be on sys.path before NumPy is imported."""
    known, _ = _parser().parse_known_args()
    if known.ai_runtime:
        ai_runtime.setup(os.path.abspath(known.ai_runtime))


def _parser():
    ap = argparse.ArgumentParser(description="Soundtrack noise removal with UVR-DeNoise-Lite.")
    ap.add_argument("--model", required=True)
    ap.add_argument("--ai-runtime", help="the ai-runtime add-on's directory (omit to use the current sys.path)")
    ap.add_argument("--in", dest="inp", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--channels", type=int, required=True)
    ap.add_argument("--mix", type=float, default=1.0)
    ap.add_argument("--piece", type=float, default=60.0)
    ap.add_argument("--overlap", type=float, default=2.0)
    ap.add_argument("--force-cpu", action="store_true")
    return ap


if __name__ == "__main__":
    _setup_from_argv()

import numpy as np  # noqa: E402

RATE = 44100
N_FFT = 2048
HOP = 1024
BINS = 1024           # bins kept (the 1025th is cut by the pre-filter below)
PRE_FILTER = (1023, 1024)
WINDOW = 512
OFFSET = 64
ROI = WINDOW - 2 * OFFSET
AGGRESSION = 5        # UVR's default, a percentage
TAIL = 4096


# ------------------------------------------------------------------ STFT

def _hann(n):
    return 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n) / n)


_WIN32 = _hann(N_FFT).astype(np.float32)
_WIN64 = _hann(N_FFT)


def stft(x):
    """librosa.stft(x, n_fft=2048, hop_length=1024): Hann (periodic),
    centred, zero padding. (bins + 1, frames) complex64."""
    pad = N_FFT // 2
    xp = np.pad(x.astype(np.float32), (pad, pad))
    frames = np.lib.stride_tricks.sliding_window_view(xp, N_FFT)[::HOP]
    return np.fft.rfft(frames * _WIN32[None, :], axis=1).T.astype(np.complex64)


def istft(spec):
    """librosa.istft(spec, hop_length=1024) with its defaults. With
    n_fft = 2 hop every output block of `hop` samples is the second half of
    one frame plus the first half of the next, so the overlap-add is two
    slices rather than a loop."""
    n = spec.shape[1]
    frames = np.fft.irfft(spec.T.astype(np.complex128), n=N_FFT, axis=1) * _WIN64[None, :]
    length = N_FFT + HOP * (n - 1)
    y = np.zeros((n + 1, HOP))
    y[:n] += frames[:, :HOP]
    y[1:] += frames[:, HOP:]
    w2 = _WIN64 ** 2
    wss = np.zeros((n + 1, HOP))
    wss[:n] += w2[:HOP]
    wss[1:] += w2[HOP:]
    y, wss = y.reshape(-1), wss.reshape(-1)
    nz = wss > np.finfo(np.float64).tiny
    y[nz] /= wss[nz]
    return y[N_FFT // 2:length - N_FFT // 2].astype(np.float32)


_LP = np.concatenate([np.ones(PRE_FILTER[0] - 1), np.linspace(1, 0, PRE_FILTER[1] - PRE_FILTER[0] + 1),
                      np.zeros(BINS + 1 - PRE_FILTER[1])]).astype(np.float32)[:, None]


def spectrogram(pair):
    """(frames, 2) -> (2, bins + 1, stft frames), the v5.1 pre-filter applied."""
    return np.stack([stft(pair[:, c]) for c in range(2)]) * _LP


# ------------------------------------------------------------------ the model

def noise_mask(mag, net, scale):
    """UVR's inference_vr._execute: the network over 512-frame windows of
    the padded magnitude divided by `scale`, the middle 384 frames of each."""
    frames = mag.shape[2]
    pad_r = ROI - frames % ROI + OFFSET
    xp = np.pad(mag, ((0, 0), (0, 0), (OFFSET, pad_r))) / np.float32(scale)
    patches = (xp.shape[2] - 2 * OFFSET) // ROI
    out = [net(np.ascontiguousarray(xp[None, :, :, i * ROI:i * ROI + WINDOW], dtype=np.float32))[0]
           for i in range(patches)]
    return np.concatenate(out, axis=2)[:, :, :frames]


def adjust_aggr(mask, aggression=AGGRESSION):
    """UVR's adjust_aggr for a one-band model whose band spans every bin."""
    aggr = aggression / 100 * 2
    return np.power(mask, 1 + aggr / 3)


def denoise(pair, net, scale):
    """(frames, 2) at 44.1 kHz -> the "No Noise" stem, as many frames as the
    inverse STFT gives (at most the input's)."""
    spec = spectrogram(pair)
    mag = np.abs(spec)
    mask = adjust_aggr(noise_mask(mag, net, scale))
    y = np.stack([istft(((1 - mask[c]) * spec[c]).astype(np.complex64)) for c in range(2)], axis=1)
    return y[:len(pair)]


# ------------------------------------------------------------------ streaming

def pieces(n, size, overlap):
    """(start, end) of each piece: `size` frames, the next starting
    `overlap` before the end. One piece when the input fits."""
    if n <= size:
        return [(0, n)]
    out = []
    start = 0
    while True:
        end = min(n, start + size)
        out.append((start, end))
        if end == n:
            return out
        start = end - overlap


def fade_weights(start, end, n, overlap):
    w = np.ones(end - start, np.float32)
    if start > 0:
        w[:overlap] = np.linspace(0, 1, overlap, endpoint=False, dtype=np.float32)
    if end < n:
        w[-overlap:] = np.minimum(w[-overlap:], np.linspace(1, 0, overlap, endpoint=False, dtype=np.float32))
    return w


def channel_pairs(channels):
    """Adjacent pairs; a lone channel is paired with itself."""
    return [(c, min(c + 1, channels - 1)) for c in range(0, channels, 2)]


class Progress:
    def __init__(self, total):
        self.total, self.done = total, 0

    def add(self, frames):
        self.done += frames
        print("UVR_PROGRESS %d %d" % (self.done, self.total), flush=True)


class Frames:
    """A raw f32le file of (frames, channels), sliced like an array but
    mapped one slice at a time: a whole-file np.memmap stays resident as it
    is read and written, 0.6 GB per file for an hour of stereo."""

    def __init__(self, path, frames, channels, mode):
        self.path, self.mode = path, mode
        self.shape = (frames, channels)

    def _rows(self, key):
        rows, cols = key
        start, stop, step = rows.indices(self.shape[0])
        if step != 1:
            raise ValueError("Frames takes contiguous rows only")
        return start, max(start, stop), cols

    def _map(self, start, stop):
        return np.memmap(self.path, dtype="<f4", mode=self.mode, offset=start * 4 * self.shape[1],
                         shape=(stop - start, self.shape[1]))

    def __getitem__(self, key):
        start, stop, cols = self._rows(key)
        if stop == start:
            return np.zeros((0, self.shape[1]), np.float32)[:, cols]
        m = self._map(start, stop)
        try:
            return np.array(m[:, cols])
        finally:
            del m

    def __setitem__(self, key, value):
        start, stop, cols = self._rows(key)
        if stop == start:
            return
        m = self._map(start, stop)
        try:
            m[:, cols] = value
            m.flush()
        finally:
            del m


def process(x, out, net, mix, piece_frames, overlap_frames, progress=None):
    """x: (frames, channels) float32, an array or Frames; out: a writable
    one of the same shape. Each pair is streamed through the model in
    pieces; out gets x + mix (y - x)."""
    n, channels = x.shape
    spans = pieces(n, piece_frames, overlap_frames)
    for a, b in channel_pairs(channels):
        def piece(start, end):
            return np.stack([x[start:min(n, end + TAIL), a], x[start:min(n, end + TAIL), b]], axis=1)

        # Pass 1: the whole input's largest magnitude, which UVR divides by.
        scale = 0.0
        for start, end in spans:
            scale = max(scale, float(np.abs(spectrogram(piece(start, end))).max()))
            if progress:
                progress.add(end - start - (overlap_frames if start > 0 else 0))
        keep = [a] if a == b else [a, b]
        if scale == 0.0:
            out[:, keep] = x[:, keep]
            if progress:
                progress.add(n)
            continue
        # Pass 2: denoise, cross-fade, mix, write as each piece's overlap
        # with the next is the only part still open.
        carry = None
        for start, end in spans:
            p = piece(start, end)
            y = denoise(p, net, scale)
            if len(y) < end - start:
                y = np.pad(y, ((0, end - start - len(y)), (0, 0)))
            y = y[:end - start] * fade_weights(start, end, n, overlap_frames)[:, None]
            if carry is not None:
                y[:len(carry)] += carry
            last = end == n
            stop = end - start if last else end - start - overlap_frames
            dry = p[:end - start]
            wet = dry + np.float32(mix) * (y - dry)
            for k, c in enumerate(keep):
                out[start:start + stop, c] = wet[:stop, k]
            carry = None if last else y[stop:].copy()
            if progress:
                progress.add(end - start - (overlap_frames if start > 0 else 0))


def main(argv=None):
    a = _parser().parse_args(argv)
    if a.ai_runtime:
        ai_runtime.setup(os.path.abspath(a.ai_runtime))
    runner = ai_runtime.Runner(a.model, force_cpu=a.force_cpu)
    print("UVR_PROVIDER %s%s" % (runner.provider, runner.provider_note()), flush=True)

    def net(batch):
        return runner.run(None, {"mag": batch})[0]

    size = os.path.getsize(a.inp)
    frame_bytes = 4 * a.channels
    if size % frame_bytes:
        raise SystemExit("%s: %d bytes is not a whole number of %d-channel frames" % (a.inp, size, a.channels))
    n = size // frame_bytes
    with open(a.out, "wb") as f:
        f.truncate(size)
    if n == 0:
        return
    x = Frames(a.inp, n, a.channels, "r")
    out = Frames(a.out, n, a.channels, "r+")
    mix = min(1.0, max(0.0, a.mix))
    progress = Progress(2 * n * len(channel_pairs(a.channels)))
    process(x, out, net, mix, int(round(a.piece * RATE)), int(round(a.overlap * RATE)), progress)


if __name__ == "__main__":
    main()
