"""Draw the report's figures from quality.py's outputs (img/*.png)."""
import os

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402

from common import HERE, RATE, WORK, read_wav  # noqa: E402

FX = os.path.join(WORK, "fx")
OUT = os.path.join(WORK, "out")
IMG = os.path.join(HERE, "..", "img")
os.makedirs(IMG, exist_ok=True)
plt.rcParams.update({"font.size": 9, "figure.dpi": 110})


def tag(prog, defect, label):
    return os.path.join(OUT, f"{prog}_{defect}_" + "".join(c if c.isalnum() else "_" for c in label) + ".wav")


def spec_db(x, nfft=8192, hop=1024):
    m = x.mean(axis=1).astype(np.float64)
    w = np.hanning(nfft)
    frames = [np.abs(np.fft.rfft(m[i:i + nfft] * w)) for i in range(0, len(m) - nfft, hop)]
    return 20 * np.log10(np.array(frames).T + 1e-9)


# 1. Wandering hum: low-band spectrograms
panels = [("Clean reference", os.path.join(FX, "speech_ref.wav")),
          ("Input: + 50 Hz series wandering ±0.5 %", os.path.join(FX, "speech_humwander.wav")),
          ("Worker: bandreject 50/100/150, q=8", tag("speech", "humwander", "bandreject 50/100/150 q=8 (worker)")),
          ("cathar dehum_adaptive (auto, 8 harmonics)", tag("speech", "humwander", "cathar dehum_adaptive auto x8"))]
fig, axs = plt.subplots(1, 4, figsize=(12, 3.2), sharey=True)
f = np.fft.rfftfreq(8192, 1 / RATE)
sel = f <= 450
for ax, (title, path) in zip(axs, panels):
    s = spec_db(read_wav(path))
    ax.imshow(s[sel], origin="lower", aspect="auto", cmap="magma", vmin=-40, vmax=50,
              extent=[0, 14, 0, f[sel][-1]], interpolation="nearest")
    ax.set_title(title, fontsize=8)
    ax.set_xlabel("s")
axs[0].set_ylabel("Hz")
fig.tight_layout()
fig.savefig(os.path.join(IMG, "1-hum-wander-spectrograms.png"))
plt.close(fig)

# 2. Clipping: one clipped peak
ref = read_wav(os.path.join(FX, "speech_clipref.wav"))
src = read_wav(os.path.join(FX, "speech_clip.wav"))
outs = [("adeclip (worker)", read_wav(tag("speech", "clip", "adeclip (worker default)"))),
        ("cathar A-SPADE", read_wav(tag("speech", "clip", "cathar declip A-SPADE")))]
i = int(np.argmax(np.abs(ref[:, 0] - src[:, 0])))  # the deepest cut
a, b = i - 72, i + 72
t = (np.arange(a, b) - i) / RATE * 1000
fig, ax = plt.subplots(figsize=(8, 3))
ax.plot(t, ref[a:b, 0], color="#888", lw=2.5, label="truth (unclipped)")
ax.plot(t, src[a:b, 0], color="#c33", lw=1.2, label="clipped input")
for (lbl, o), col, ls in zip(outs, ["#e90", "#26c"], ["--", "-"]):
    ax.plot(t, o[a:b, 0], color=col, lw=1.2, ls=ls, label=lbl)
ax.set_xlabel("ms around the deepest clipped peak (left channel)")
ax.legend(fontsize=7, ncol=4, loc="upper center", bbox_to_anchor=(0.5, 1.18), frameon=False)
fig.tight_layout()
fig.savefig(os.path.join(IMG, "2-declip-peak.png"))
plt.close(fig)

# 3. Azimuth: mono-sum spectrum
def mono_spec(x):
    m = x.mean(axis=1).astype(np.float64)
    n = 8192
    w = np.hanning(n)
    sp = np.mean([np.abs(np.fft.rfft(m[k:k + n] * w)) ** 2 for k in range(0, len(m) - n, n // 2)], axis=0)
    return 10 * np.log10(sp + 1e-20)

fig, ax = plt.subplots(figsize=(8, 3))
fr = np.fft.rfftfreq(8192, 1 / RATE)
r = mono_spec(read_wav(os.path.join(FX, "music_ref.wav")))
for lbl, path, col in [("input: right 0.3 ms late", os.path.join(FX, "music_azimuth.wav"), "#c33"),
                       ("cathar azimuth (GCC-PHAT)", tag("music", "azimuth", "cathar azimuth GCC-PHAT"), "#26c")]:
    ax.semilogx(fr[1:], (mono_spec(read_wav(path)) - r)[1:], color=col, lw=1, label=lbl)
ax.set_xlim(200, 24000)
ax.set_ylim(-25, 3)
ax.set_xlabel("Hz")
ax.set_ylabel("mono sum vs reference, dB")
ax.legend(fontsize=7)
ax.grid(alpha=0.3)
fig.tight_layout()
fig.savefig(os.path.join(IMG, "3-azimuth-mono-sum.png"))
plt.close(fig)

# 4. Zeroed dropout, inpainted
ref = read_wav(os.path.join(FX, "speech_ref.wav"))
src = read_wav(os.path.join(FX, "speech_dropzero.wav"))
out = read_wav(tag("speech", "dropzero", "cathar inpaint_auto 50 ms"))
z = np.nonzero(src[:, 0] == 0)[0]
runs = np.split(z, np.nonzero(np.diff(z) > 1)[0] + 1)
run = max(runs, key=len)
a, b = run[0] - 480, run[-1] + 480
t = np.arange(a, b) / RATE * 1000
fig, ax = plt.subplots(figsize=(8, 3))
ax.plot(t, ref[a:b, 0], color="#888", lw=2.5, label="truth")
ax.plot(t, src[a:b, 0], color="#c33", lw=1, label="input (zeroed)")
ax.plot(t, out[a:b, 0], color="#26c", lw=1, label="cathar inpaint_auto")
ax.set_xlabel("ms")
ax.legend(fontsize=7, ncol=3)
fig.tight_layout()
fig.savefig(os.path.join(IMG, "4-inpaint-dropout.png"))
plt.close(fig)
print("figures in img/")
