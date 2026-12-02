"""Task #151's figures, from data/results.json (img/*.png)."""
import json
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
R = json.load(open(os.path.join(ROOT, "data", "results.json")))
IMG = os.path.join(ROOT, "img")
os.makedirs(IMG, exist_ok=True)

BLUE, ORANGE, GREY = "#2a6fdb", "#d9822b", "#8a8986"


def style(ax):
    ax.grid(True, color="#e4e3df", linewidth=0.8)
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)


# 1. The delay kernel's magnitude at half a sample, beside linear interpolation.
fig, axes = plt.subplots(1, 2, figsize=(10, 3.6), sharey=True)
for ax, rate in zip(axes, ("48000", "44100")):
    c = R["c"][rate]
    f = [v / 1000 for v in c["freqs"]]
    ax.plot(f, c["ours_half"], color=BLUE, linewidth=2, label="worker: Kaiser-windowed sinc, 128 taps")
    ax.plot(f, c["linear_half"], color=ORANGE, linewidth=2, label="linear interpolation (cathar's shift_fractional)")
    ax.set_title(f"{int(rate) / 1000:g} kHz, a lag of n + 0.5 samples")
    ax.set_xlabel("frequency (kHz)")
    ax.set_xlim(0, 20)
    ax.set_ylim(-8, 1)
    style(ax)
axes[0].set_ylabel("gain (dB)")
axes[0].legend(loc="lower left", frameon=False, fontsize=9)
fig.tight_layout()
fig.savefig(os.path.join(IMG, "1_kernel_response.png"), dpi=150)
plt.close(fig)

# 2. Rendered: the mono sum's 8-16 kHz loss before, after, and with a linear shift.
rows = R["d"]
labels = [f"{r['programme']}\n{r['ms']:g} ms\n{r['rate'] / 1000:g} kHz" for r in rows]
x = range(len(rows))
fig, ax = plt.subplots(figsize=(10, 3.8))
w = 0.27
ax.bar([i - w for i in x], [r["loss_before"] for r in rows], w, color=GREY, label="skewed source")
ax.bar(list(x), [r["loss_linear"] for r in rows], w, color=ORANGE, label="shifted by linear interpolation")
ax.bar([i + w for i in x], [r["loss_after"] for r in rows], w, color=BLUE, label="worker's stage")
for i, r in zip(x, rows):
    ax.text(i + w, max(r["loss_after"], 0) + 0.05, f"{abs(r['loss_after']):.2f}", ha="center", va="bottom",
            fontsize=7, color=BLUE)
ax.set_xticks(list(x))
ax.set_xticklabels(labels, fontsize=8)
ax.set_ylabel("mono sum below the left channel,\n8-16 kHz (dB)")
ax.legend(frameon=False, fontsize=9)
style(ax)
fig.tight_layout()
fig.savefig(os.path.join(IMG, "2_mono_sum_loss.png"), dpi=150)
plt.close(fig)
print("wrote img/1_kernel_response.png, img/2_mono_sum_loss.png")
