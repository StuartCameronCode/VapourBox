"""Draw the report's figures (img/*.png) from quality.py's outputs and data."""
import os

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402

from lib import FX, HERE, OUT, RATE, load, read_wav  # noqa: E402

IMG = os.path.join(HERE, "..", "img")
os.makedirs(IMG, exist_ok=True)
plt.rcParams.update({"font.size": 9, "figure.dpi": 110})


def out_of(prog, noise, label):
    tag = f"q_{prog}_{noise}_" + "".join(c if c.isalnum() else "_" for c in label)
    if label.startswith("DeepFilterNet"):
        return os.path.join(OUT, tag + "_dfn", f"{prog}_{noise}.wav")
    return os.path.join(OUT, tag + ".wav")


def spec_db(x, nfft=1024, hop=256):
    m = x.mean(axis=1).astype(np.float64)
    w = np.hanning(nfft)
    frames = [np.abs(np.fft.rfft(m[i:i + nfft] * w)) for i in range(0, len(m) - nfft, hop)]
    return 20 * np.log10(np.array(frames).T + 1e-9)


def spectrograms(prog, noise, name, title):
    panels = [("Clean reference", os.path.join(FX, f"{prog}_ref.wav")),
              (f"Input: + {title}", os.path.join(FX, f"{prog}_{noise}.wav")),
              ("afftdn (worker default)", out_of(prog, noise, "afftdn nr=12 (worker default)")),
              ("DeepFilterNet -a 100 (default)", out_of(prog, noise, "DeepFilterNet -a 100 (pass default)")),
              ("RNNoise (arnndn, std)", out_of(prog, noise, "arnndn std")),
              ("UVR-DeNoise", out_of(prog, noise, "UVR-DeNoise"))]
    fig, axs = plt.subplots(1, 6, figsize=(14, 3.0), sharey=True)
    f = np.fft.rfftfreq(1024, 1 / RATE)
    sel = f <= 8000
    for ax, (t, path) in zip(axs, panels):
        s = spec_db(read_wav(path))
        ax.imshow(s[sel], origin="lower", aspect="auto", cmap="magma", vmin=-60, vmax=20,
                  extent=[0, 14, 0, f[sel][-1] / 1000], interpolation="nearest")
        ax.set_title(t, fontsize=8)
        ax.set_xlabel("s")
    axs[0].set_ylabel("kHz")
    fig.tight_layout()
    fig.savefig(os.path.join(IMG, name))
    plt.close(fig)


spectrograms("speech", "room", "1-speech-room-spectrograms.png", "room noise")
spectrograms("music", "hiss", "2-music-hiss-spectrograms.png", "pink hiss")

# 3. The trade-off: noise removed in speech pauses against SI-SDR, per family.
Q = load("quality.json")
fig, axs = plt.subplots(1, 3, figsize=(13, 4))
families = [
    ("afftdn (worker)", lambda c: c.startswith("afftdn"), "#555", "s", False),
    ("DeepFilterNet, -a 6 … 100", lambda c: c.startswith("DeepFilterNet"), "#c33", "o", True),
    ("RNNoise std, mix 0.25 … 1", lambda c: c == "arnndn std" or c.startswith("arnndn std mix"), "#e90", "^", True),
    ("RNNoise, Gregor Richards' five", lambda c: c.startswith("arnndn ") and " std" not in c, "#e90", "x", False),
    ("UVR-DeNoise", lambda c: c.startswith("UVR-DeNoise") and "Lite" not in c, "#26c", "D", False),
    ("UVR-DeNoise-Lite", lambda c: c == "UVR-DeNoise-Lite", "#7ad", "D", False),
]


def order(label):
    if label.startswith("DeepFilterNet"):
        return int(label.split("-a ")[1].split()[0])
    if label.startswith("arnndn std"):
        return float(label.split("mix=")[1]) if "mix=" in label else 1.0
    return 0


for ax, (prog, noise, xkey, xlab) in zip(axs, [("speech", "hiss", "noise_removed_db", "noise removed in speech pauses, dB"),
                                               ("speech", "room", "noise_removed_db", "noise removed in speech pauses, dB"),
                                               ("music", "hiss", None, None)]):
    rows = [r for r in Q if r["programme"] == prog and r["noise"] == noise]
    for name, pick, col, mk, line in families:
        pts = sorted([r for r in rows if pick(r["candidate"])], key=lambda r: order(r["candidate"]))
        if not pts:
            continue
        if xkey:
            xs = [r[xkey] for r in pts]
        else:
            xs = [r.get("clean_sdr") or 0 for r in [x for x in Q if x["programme"] == prog and x["noise"] == "hiss"
                                                    and pick(x["candidate"])]]
            xs = [x for _, x in sorted(zip([order(r["candidate"]) for r in pts], xs))]
        ys = [r["sdr"] - r["sdr_in"] for r in pts]
        ax.plot(xs, ys, marker=mk, color=col, ls="-" if line else "none", lw=1, ms=5, label=name)
    ax.axhline(0, color="#999", lw=0.6)
    ax.set_ylabel("ΔSI-SDR over the input, dB")
    ax.set_xlabel(xlab or "SI-SDR on the clean music (damage when there is no noise), dB")
    ax.set_title({"hiss": "Speech + pink hiss", "room": "Speech + room noise"}[noise] if prog == "speech"
                 else "Music + pink hiss", fontsize=9)
axs[0].legend(fontsize=7, loc="lower left")
fig.tight_layout()
fig.savefig(os.path.join(IMG, "3-tradeoff.png"))
plt.close(fig)
print("figures in", IMG)

# 4. Quiet programme: 50 ms levels over the speech's quiet stretch, room noise.
win = RATE // 20


def lv(x):
    m = x.mean(axis=1).astype(np.float64)
    n = len(m) // win
    return 10 * np.log10((m[:n * win].reshape(n, win) ** 2).mean(axis=1) + 1e-12)


ref = read_wav(os.path.join(FX, "speech_ref.wav"))
src = read_wav(os.path.join(FX, "speech_room.wav"))
t = np.arange(len(ref) // win) * win / RATE
fig, ax = plt.subplots(figsize=(10, 3.4))
ax.plot(t, lv(src - ref), color="#bbb", lw=1, label="the added noise alone")
ax.plot(t, lv(ref), color="#222", lw=2, label="clean programme")
for label, name, col in [("afftdn (worker default)", "afftdn nr=12 (worker default)", "#555"),
                         ("DeepFilterNet -a 100", "DeepFilterNet -a 100 (pass default)", "#c33"),
                         ("RNNoise std", "arnndn std", "#e90"),
                         ("UVR-DeNoise-Lite", "UVR-DeNoise-Lite", "#7ad"),
                         ("UVR-DeNoise", "UVR-DeNoise", "#26c")]:
    y = read_wav(out_of("speech", "room", name))
    if name == "arnndn std":
        y = y[480:]  # its 10 ms delay
    ax.plot(t[:len(lv(y))], lv(y)[:len(t)], color=col, lw=1, label=label)
ax.set_xlim(2, 10)
ax.set_ylim(-100, -10)
ax.set_xlabel("s")
ax.set_ylabel("level, dBFS (50 ms)")
ax.legend(fontsize=7, ncol=3, loc="lower left")
fig.tight_layout()
fig.savefig(os.path.join(IMG, "4-quiet-programme-levels.png"))
plt.close(fig)
