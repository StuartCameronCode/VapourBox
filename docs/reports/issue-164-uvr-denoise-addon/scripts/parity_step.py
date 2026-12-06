"""The candidate step (audio_uvr_denoise.py, beside this script) against task
#153's NumPy port of UVR (../../issue-164-uvr-rnnoise-addons/scripts/
uvr_numpy.py, itself 126-143 dB from UVR's PyTorch output), on #153's
speech + room-noise fixture at 44.1 kHz tiled to 70 s:
  - one piece (UVR's own shape): SI-SDR against the port;
  - 60 s pieces, 2 s cross-fades, the whole input's scale: against one piece;
  - two runs byte-identical; a mono input runs.

  python parity_step.py <44.1 kHz stereo WAV> <audio-uvr-denoise-lite.onnx>
(a Python with NumPy, ONNX Runtime and soundfile; #153's venv does.)
"""
import json
import os
import sys

import numpy as np
import onnxruntime as ort
import soundfile as sf

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "issue-164-uvr-rnnoise-addons", "scripts"))
sys.path.insert(0, HERE)
import uvr_numpy  # noqa: E402
import audio_uvr_denoise as A  # noqa: E402


def sisdr(ref, y):
    ref, y = ref.ravel().astype(np.float64), y.ravel().astype(np.float64)
    a = (ref @ y) / (ref @ ref)
    e = y - a * ref
    return 10 * np.log10((a * ref) @ (a * ref) / (e @ e))


def main():
    x, sr = sf.read(sys.argv[1], dtype="float32")
    assert sr == 44100 and x.shape[1] == 2
    x = np.tile(x, (int(np.ceil(70 * sr / len(x))), 1))[:70 * sr]
    sess = ort.InferenceSession(sys.argv[2], providers=["CPUExecutionProvider"])

    def net(b):
        return sess.run(None, {"mag": b})[0]

    ref = uvr_numpy.run(x, net, "UVR-DeNoise-Lite")
    ref = np.pad(ref, ((0, len(x) - len(ref)), (0, 0)))
    whole = np.zeros_like(x)
    A.process(x, whole, net, 1.0, 10 ** 9, 0)
    chunked = np.zeros_like(x)
    A.process(x, chunked, net, 1.0, 60 * sr, 2 * sr)
    again = np.zeros_like(x)
    A.process(x, again, net, 1.0, 60 * sr, 2 * sr)
    mono = np.zeros((len(x), 1), np.float32)
    A.process(np.ascontiguousarray(x[:, :1]), mono, net, 0.5, 60 * sr, 2 * sr)
    out = {"whole_vs_port_sisdr_db": round(sisdr(ref, whole), 1),
           "whole_vs_port_max_abs": float(np.abs(ref - whole).max()),
           "chunked_vs_whole_sisdr_db": round(sisdr(whole, chunked), 1),
           "deterministic": bool(np.array_equal(chunked, again)), "mono_finite": bool(np.isfinite(mono).all())}
    print(json.dumps(out, indent=1))
    with open(os.path.join(HERE, "..", "data", "parity_step.json"), "w") as f:
        json.dump(out, f, indent=1)


if __name__ == "__main__":
    main()
