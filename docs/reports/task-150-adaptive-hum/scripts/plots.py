"""The report's figures, from the arrays measure.py saved (img/*.png)."""
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402

RATE = 48000
WORK = os.environ["WORK"]
D = os.path.join(WORK, "t150")
HERE = os.path.dirname(os.path.abspath(__file__))
IMG = os.path.join(HERE, "..", "img")
os.makedirs(IMG, exist_ok=True)


def spectrum_db(x, n=16384):
    m = x.mean(axis=1).astype(np.float64)
    w = np.hanning(n)
    p = np.mean([np.abs(np.fft.rfft(m[s:s + n] * w)) ** 2 for s in range(0, len(m) - n + 1, n // 4)], axis=0)
    return np.fft.rfftfreq(n, 1 / RATE), 10 * np.log10(p / (w ** 2).sum() * 2 + 1e-20)


def panel(ax, curves, title):
    for x, label, style in curves:
        f, s = spectrum_db(x)
        sel = f <= 450
        ax.plot(f[sel], s[sel], style, label=label, linewidth=1.1)
    for k in range(1, 9):
        ax.axvline(50 * k, color="0.85", linewidth=0.6, zorder=0)
    ax.set_xlabel("Hz")
    ax.set_ylabel("dB (mean power spectrum)")
    ax.set_title(title, fontsize=10)
    ax.legend(fontsize=8)


real, worker, notch = np.load(os.path.join(D, "real.npy"))
hummed, worker_h, notch_h = np.load(os.path.join(D, "real_hum.npy"))

fig, ax = plt.subplots(figsize=(8, 3.6))
panel(ax, [(real, "clip as it is", "k-"), (notch, "fixed notches 50/100/150", "C3--"),
           (worker, "tracking", "C0:")],
      "interlaced_test.avi as it is, 0–450 Hz")
fig.tight_layout()
fig.savefig(os.path.join(IMG, "real_as_is.png"), dpi=120)

fig, ax = plt.subplots(figsize=(8, 3.6))
panel(ax, [(hummed, "with #164's wandering 50 Hz hum", "0.6"), (real, "clip as it is (reference)", "k-"),
           (notch_h, "fixed notches", "C3--"), (worker_h, "tracking", "C0-")],
      "interlaced_test.avi + wandering hum, 0–450 Hz")
fig.tight_layout()
fig.savefig(os.path.join(IMG, "real_with_hum.png"), dpi=120)
print("wrote img/real_as_is.png, img/real_with_hum.png")
