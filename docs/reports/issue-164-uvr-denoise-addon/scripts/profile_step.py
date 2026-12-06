"""How much of audio_uvr_denoise.py's time is the network: one minute of
stereo noise through process() (60 s pieces), timing each ONNX run.

  <deps python> profile_step.py <ai-runtime dir> <audio-uvr-denoise-lite.onnx>
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(os.path.abspath(sys.argv[1]), "site-packages"))
import numpy as np  # noqa: E402
import onnxruntime as ort  # noqa: E402
import audio_uvr_denoise as A  # noqa: E402

rng = np.random.default_rng(0)
x = (rng.standard_normal((60 * A.RATE, 2)) * 0.1).astype(np.float32)
sess = ort.InferenceSession(sys.argv[2], providers=["CPUExecutionProvider"])
spent = [0.0]


def net(b):
    t = time.perf_counter()
    r = sess.run(None, {"mag": b})[0]
    spent[0] += time.perf_counter() - t
    return r


out = np.zeros_like(x)
t = time.perf_counter()
A.process(x, out, net, 1.0, 60 * A.RATE, 2 * A.RATE)
total = time.perf_counter() - t
t = time.perf_counter()
s = A.spectrogram(x)
t_stft = time.perf_counter() - t
t = time.perf_counter()
for c in range(2):
    A.istft(s[c])
t_istft = time.perf_counter() - t
print(f"process {total:.2f} s, network {spent[0]:.2f} s ({100 * spent[0] / total:.0f}%), "
      f"stft {t_stft:.3f} s, istft {t_istft:.3f} s per minute of stereo")
