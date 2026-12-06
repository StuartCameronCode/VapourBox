"""The report's figures, from data/measure.json."""
import json
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
IMG = os.path.join(HERE, "..", "img")
BLUE, RED, GREY = "#2a6fdb", "#d1495b", "#777777"


def main():
    with open(os.path.join(DATA, "measure.json")) as f:
        res = json.load(f)
    os.makedirs(IMG, exist_ok=True)

    z = res["hot"]["zoom"]
    t = (np.arange(len(z["float"])) - len(z["float"]) // 2) / 48.0
    fig, ax = plt.subplots(figsize=(8, 3.4))
    ax.plot(t, z["float"], color=BLUE, lw=1.6, label="VapourBox's build (32-bit float)")
    ax.plot(t, z["stock"], color=RED, lw=1.2, ls="--", label="upstream's build (16-bit)")
    for y in (1, -1):
        ax.axhline(y, color=GREY, lw=0.8, ls=":")
    ax.set_xlabel("ms around the loudest sample (left channel)")
    ax.set_ylabel("sample value (1.0 = 0 dBFS)")
    ax.legend(loc="lower left", fontsize=9)
    fig.tight_layout()
    fig.savefig(os.path.join(IMG, "1-clipped-peak.png"), dpi=130)
    plt.close(fig)

    fig, ax = plt.subplots(figsize=(8, 3.6))
    for key, colour, label in (("a100", BLUE, "-a 100 (default)"), ("a24", RED, "-a 24")):
        rows = sorted((r for r in res["fade"][key]["windows"] if r["snr_db"] is not None), key=lambda r: -r["level_dbfs"])
        ax.plot([r["level_dbfs"] for r in rows], [r["snr_db"] for r in rows], "o-", color=colour, label=label)
    ax.set_xlabel("level of the 2 s window, dBFS RMS (VapourBox's build)")
    ax.set_ylabel("upstream's 16-bit output:\nSNR against the float output, dB")
    ax.invert_xaxis()
    ax.grid(alpha=0.3)
    ax.legend(fontsize=9)
    fig.tight_layout()
    fig.savefig(os.path.join(IMG, "2-fade-16-bit-snr.png"), dpi=130)
    plt.close(fig)


if __name__ == "__main__":
    main()
