"""The report's figures, from data/*.json."""
import json
import os
import sys

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

COL = ["#2a6fdb", "#d1495b", "#3c9d5d", "#e09f3e", "#7b5ea7", "#555555"]


def load(name):
    with open(os.path.join(c.DATA, name)) as f:
        return json.load(f)


def save(fig, name):
    os.makedirs(c.IMG, exist_ok=True)
    fig.tight_layout()
    fig.savefig(os.path.join(c.IMG, name), dpi=130)
    plt.close(fig)


def memory():
    whole = load("cost_whole.json")["runs"]
    m = np.array([r["minutes"] for r in whole])
    f = np.array([r["peak_footprint_mb"] for r in whole])
    slope, icept = np.polyfit(m, f, 1)
    fig, ax = plt.subplots(figsize=(7.5, 4))
    ax.plot(m, f / 1000, "o", color=COL[1], label="one run, measured")
    xs = np.array([0, 125])
    ax.plot(xs, (icept + slope * xs) / 1000, "--", color=COL[1], lw=1,
            label=f"one run, fit: {icept:.0f} MB + {slope:.1f} MB/min")
    try:
        ch = load("cost_chunked.json")["runs"]
        ax.plot([r["minutes"] for r in ch], [r["chunk_peak_footprint_mb_max"] / 1000 for r in ch], "s-",
                color=COL[0], label="in chunks (largest chunk), measured")
    except FileNotFoundError:
        pass
    ax.axhline(8, color="#999", lw=0.8)
    ax.text(100, 8.15, "8 GB machine", color="#777", fontsize=9, ha="right")
    ax.set_xlabel("track length (minutes, 48 kHz stereo)")
    ax.set_ylabel("deep-filter peak memory (GB)")
    ax.set_xlim(0, 125)
    ax.set_ylim(0, 9.5)
    ax.legend(frameon=False, fontsize=9, loc="upper left")
    ax.grid(alpha=0.25)
    save(fig, "memory.png")


def convergence():
    d = load("chunk_convergence.json")["per_fixture"]
    fig, ax = plt.subplots(figsize=(7.5, 4))
    for i, (name, starts) in enumerate(d.items()):
        a = np.array(list(starts.values()))
        t = np.arange(a.shape[1]) + 0.5
        ax.semilogy(t, np.maximum(a.max(axis=0), 0.5), color=COL[i], lw=1.3, label=name.replace("_", " "))
        ax.semilogy(t, np.maximum(np.median(a, axis=0), 0.5), color=COL[i], lw=0.8, ls=":")
    ax.set_xlabel("seconds since deep-filter started")
    ax.set_ylabel("max |Δ| per second vs one run (16-bit steps)")
    ax.set_title("solid: worst of 8 starts; dotted: median", fontsize=9)
    ax.grid(alpha=0.25, which="both")
    ax.legend(frameon=False, fontsize=8)
    save(fig, "convergence.png")


def parity():
    d = load("chunk_parity.json")
    rows = [r for r in d["rows"] if r["fade_ms"] == 50]
    geos = sorted({(r["core_s"], r["warm_ms"]) for r in rows})
    fix = list(d["whole"].keys())
    fig, ax = plt.subplots(figsize=(7.5, 4))
    for i, f in enumerate(fix):
        ys = [next(r["sdr_vs_clean_db"] for r in rows if r["fixture"] == f and (r["core_s"], r["warm_ms"]) == g)
              - d["whole"][f]["sdr_vs_clean_db"] for g in geos]
        ax.plot(range(len(geos)), ys, "o-", color=COL[i], label=f.replace("_", " "))
    ax.axhline(0, color="#999", lw=0.8)
    ax.set_xticks(range(len(geos)), [f"{L}s / {W / 1000:g}s" for L, W in geos], fontsize=8)
    ax.set_xlabel("chunk core / warm-up")
    ax.set_ylabel("SDR vs clean: chunked − one run (dB)")
    ax.grid(alpha=0.25)
    ax.legend(frameon=False, fontsize=8)
    save(fig, "parity_sdr.png")


if __name__ == "__main__":
    memory()
    convergence()
    parity()
