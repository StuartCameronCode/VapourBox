"""Run UVR-DeNoise (or -Lite) the way an add-on on `ai-runtime` would: the
ONNX network (Scripts/models/make_audio_uvr_denoise.py) in ONNX Runtime, the
rest in NumPy (uvr_numpy.py), ffmpeg's aresample for 48 -> 44.1 -> 48 kHz.

  uvr_run.py <in.wav> <out.wav> <UVR-DeNoise|UVR-DeNoise-Lite>
             [--provider cpu|coreml] [--chunk SECS --overlap SECS] [--aggression N]

Output: float WAV at the input's rate, exactly the input's length (UVR's
inverse STFT ends a few hundred samples short; the tail is zero-padded).
--chunk runs the path on pieces of the 44.1 kHz signal with linear
cross-fades over the overlap, each piece scaled by its own largest
magnitude (UVR scales by the whole file's), which bounds memory.
Prints one JSON line: seconds to create the session (Core ML compiles here)
and to run the model path (Core ML's first run compiles too), the provider.
"""
import argparse
import json
import os
import tempfile
import time

import numpy as np
import onnxruntime as ort

import uvr_numpy
from lib import WORK, read_native, resample_file, write_f32

ONNX = {"UVR-DeNoise": "uvr-denoise.onnx", "UVR-DeNoise-Lite": "uvr-denoise-lite.onnx"}
PROVIDERS = {
    "cpu": ["CPUExecutionProvider"],
    # ai_runtime.PROVIDER_OPTIONS' Core ML options.
    "coreml": [("CoreMLExecutionProvider", {"ModelFormat": "MLProgram", "MLComputeUnits": "ALL"}),
               "CPUExecutionProvider"],
}


TAIL = 4096


def chunked(x, fn, rate, chunk, overlap):
    n = len(x)
    size, ov = int(chunk * rate), int(overlap * rate)
    if n <= size:
        return fn(x)
    out = np.zeros_like(x)
    weight = np.zeros(n, np.float32)
    start = 0
    while start < n:
        end = min(n, start + size)
        # UVR's output ends a few hundred samples short of its input: give
        # each piece a little more input than it keeps.
        y = fn(x[start:min(n, end + TAIL)])
        if len(y) < end - start:
            y = np.pad(y, ((0, end - start - len(y)), (0, 0)))
        w = np.ones(end - start, np.float32)
        if start > 0:
            w[:ov] = np.linspace(0, 1, ov, endpoint=False, dtype=np.float32)
        if end < n:
            w[-ov:] = np.minimum(w[-ov:], np.linspace(1, 0, ov, endpoint=False, dtype=np.float32))
        out[start:end] += y[:end - start] * w[:, None]
        weight[start:end] += w
        if end == n:
            break
        start = end - ov
    return out / np.maximum(weight, 1e-9)[:, None]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("inp")
    ap.add_argument("out")
    ap.add_argument("model", choices=sorted(ONNX))
    ap.add_argument("--provider", choices=sorted(PROVIDERS), default="cpu")
    ap.add_argument("--chunk", type=float)
    ap.add_argument("--overlap", type=float, default=2.0)
    ap.add_argument("--aggression", type=float, default=uvr_numpy.AGGRESSION)
    ap.add_argument("--onnx-dir", default=os.path.join(WORK, "onnx"))
    a = ap.parse_args()

    t_s = time.perf_counter()
    sess = ort.InferenceSession(os.path.join(a.onnx_dir, ONNX[a.model]), providers=PROVIDERS[a.provider])
    session_secs = time.perf_counter() - t_s

    def net(batch):
        return sess.run(None, {"mag": batch})[0]

    with tempfile.TemporaryDirectory(dir=WORK) as tmp:
        x48, rate = read_native(a.inp)
        x44, r44 = read_native(resample_file(a.inp, os.path.join(tmp, "in44.wav"), 44100))
        assert r44 == 44100
        t0 = time.perf_counter()
        fn = lambda piece: uvr_numpy.run(piece, net, a.model, aggression=a.aggression)  # noqa: E731
        y44 = chunked(x44, fn, 44100, a.chunk, a.overlap) if a.chunk else fn(x44)
        dt = time.perf_counter() - t0
        y44 = np.pad(y44, ((0, len(x44) - len(y44)), (0, 0)))
        write_f32(os.path.join(tmp, "out44.wav"), y44, rate=44100)
        y, _ = read_native(resample_file(os.path.join(tmp, "out44.wav"), os.path.join(tmp, "back.wav"), rate))
    y = y[:len(x48)]
    y = np.pad(y, ((0, len(x48) - len(y)), (0, 0)))
    write_f32(a.out, y, rate=rate)
    print(json.dumps({"session_secs": session_secs, "model_secs": dt, "provider": sess.get_providers()[0], "frames": len(y)}))


if __name__ == "__main__":
    main()
