"""Chunked deep-filter against the whole-file run.

Part A (convergence): deep-filter started part-way into a track, against the
whole-file run over the same samples, by time since that start. Its
recurrent state and running normalisation start from zero, so its output
differs at first and converges; how long that takes is the warm-up a chunk
needs.

Part B (geometries): the worker's chunking (one deep-filter process per
chunk, linear cross-fade at each seam) over whole tracks, against the
whole-file run, and both against the clean programme (the same fixture with
no hiss), so a difference can be judged as a loss or not.

Writes data/chunk_convergence.json and data/chunk_parity.json.
Usage: chunk_parity.py [A] [B]   (default both)
"""
import json
import os
import shutil
import sys
from concurrent.futures import ThreadPoolExecutor

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

MINUTES = 10
FIXTURES = [
    # name, rate, channels, kind, seed
    ("speech_48k_stereo", 48000, 2, "speech", 11),
    ("music_48k_stereo", 48000, 2, "music", 12),
    ("steps_48k_stereo", 48000, 2, "steps", 13),
    ("speech_44k1_stereo", 44100, 2, "speech", 14),
    ("speech_48k_mono", 48000, 1, "speech", 15),
]
STARTS_S = [61, 127, 190, 255, 318, 381, 447, 503]  # not on any whole minute
WINDOW_S = 90
GEOMETRIES = [(60, 500), (60, 2000), (60, 5000), (60, 10000), (60, 20000), (60, 30000), (120, 10000), (300, 30000)]
FADES = [50, 200]
JOBS = max(1, (os.cpu_count() or 2) - 2)
LSB = 1 / 32768


def fixture(name, rate, ch, kind, seed, clean=False):
    tag = "clean" if clean else "noisy"
    return c.make_fixture(os.path.join(c.WORK, f"parity_{name}_{tag}.wav"), MINUTES, rate, ch, seed, kind,
                          step_at=90.0 if kind == "steps" else None, hiss_on=not clean)


def run_piece(x, rate, a, b, d, tag):
    inp = os.path.join(d, f"{tag}.wav")
    c.write_wav_f32(inp, rate, x[a:b])
    r = c.deep_filter(inp, os.path.join(d, "out"))
    orate, y = c.read_wav(r["output"])
    os.remove(inp)
    os.remove(r["output"])
    assert orate == rate
    return y, r


def part_a(pool, wholes):
    rows = {}
    for name, rate, ch, kind, seed in FIXTURES:
        _, x = c.read_wav(fixture(name, rate, ch, kind, seed))
        w = wholes[name]
        d = os.path.join(c.WORK, "conv", name)
        os.makedirs(d, exist_ok=True)

        def one(s):
            a = s * rate
            y, _ = run_piece(x, rate, a, a + WINDOW_S * rate, d, f"s{s}")
            diff = np.abs(w[a:a + len(y)] - y).max(axis=1)
            per_s = [float(diff[t * rate:(t + 1) * rate].max()) / LSB for t in range(WINDOW_S - 1)]
            return s, per_s

        rows[name] = {str(s): v for s, v in pool.map(one, STARTS_S)}
        shutil.rmtree(d, ignore_errors=True)
        worst = np.max(np.array(list(rows[name].values())), axis=0)
        print(name, "worst max|Δ| (LSB) at t=0,1,2,5,10,20,30,45,60,85 s:",
              [round(float(worst[t]), 1) for t in (0, 1, 2, 5, 10, 20, 30, 45, 60, 85)], flush=True)
    c.save_json("chunk_convergence.json", {"minutes": MINUTES, "window_s": WINDOW_S, "starts_s": STARTS_S,
                                           "unit": "max |Δ| per second, in 16-bit steps (1/32768)",
                                           "per_fixture": rows})


def seam_mask(n, rate, core, radius):
    m = np.zeros(n, bool)
    for s in range(core * rate, n, core * rate):
        m[max(s - radius, 0):s + radius] = True
    return m


def sdr(ref, x):
    n = min(len(ref), len(x))
    e = np.sum((ref[:n] - x[:n]) ** 2)
    return float(10 * np.log10(np.sum(ref[:n] ** 2) / e)) if e > 0 else None


def part_b(pool, wholes, geometries):
    rows, whole_rows = [], {}
    for name, rate, ch, kind, seed in FIXTURES:
        _, x = c.read_wav(fixture(name, rate, ch, kind, seed))
        _, clean = c.read_wav(fixture(name, rate, ch, kind, seed, clean=True))
        w = wholes[name].astype(np.float64)
        whole_rows[name] = {"sdr_vs_clean_db": round(sdr(clean, w), 2), "input_sdr_vs_clean_db": round(sdr(clean, x), 2)}
        print(name, whole_rows[name], flush=True)
        for core, warm in geometries:
            n = len(x)
            geo, _ = c.geometry(n, rate, core, warm, 0)
            d = os.path.join(c.WORK, "geo", f"{name}_{core}_{warm}")
            os.makedirs(d, exist_ok=True)
            res = list(pool.map(lambda k: run_piece(x, rate, geo[k][0], geo[k][1], d, f"c{k}"), range(len(geo))))
            shutil.rmtree(d, ignore_errors=True)
            for fade in FADES:
                g, H = c.geometry(n, rate, core, warm, fade)
                st = c.stitch([(gg, r[0]) for gg, r in zip(g, res)], n, ch, H)
                m = min(len(w), len(st))
                diff = np.abs(w[:m] - st[:m]).max(axis=1)
                near = seam_mask(m, rate, core, rate)  # ±1 s of a seam
                row = {"fixture": name, "rate": rate, "channels": ch, "core_s": core, "warm_ms": warm, "fade_ms": fade,
                       "chunks": len(res), "compute_factor": round(sum(gg[1] - gg[0] for gg in g) / n, 3),
                       "chunk_peak_footprint_mb": max((r[1]["peak_footprint_mb"] or r[1]["peak_rss_mb"]) for r in res),
                       "chunk_shortfalls": sorted({int(gg[1] - gg[0] - len(r[0])) for gg, r in zip(g, res)}),
                       "max_abs_lsb": round(float(diff.max()) / LSB, 1),
                       "max_abs_near_seams_lsb": round(float(diff[near].max()) / LSB, 1),
                       "max_abs_elsewhere_lsb": round(float(diff[~near].max()) / LSB, 1),
                       "p999_abs_lsb": round(float(np.quantile(diff, 0.999)) / LSB, 1),
                       "samples_differing_pct": round(100 * float(np.mean(diff > LSB / 2)), 3),
                       "sdr_vs_whole_db": round(sdr(w, st), 2) if sdr(w, st) else None,
                       "sdr_vs_whole_near_seams_db": round(sdr(w[:m][near], st[:m][near]) or 999, 2),
                       "sdr_vs_whole_elsewhere_db": round(sdr(w[:m][~near], st[:m][~near]) or 999, 2),
                       "sdr_vs_clean_db": round(sdr(clean, st), 2)}
                print({k: row[k] for k in ("fixture", "core_s", "warm_ms", "fade_ms", "max_abs_near_seams_lsb",
                                           "max_abs_elsewhere_lsb", "sdr_vs_whole_db", "sdr_vs_clean_db")}, flush=True)
                rows.append(row)
    # Rows of geometries not run this time are kept from an earlier run.
    try:
        with open(os.path.join(c.DATA, "chunk_parity.json")) as f:
            old = json.load(f)["rows"]
    except (OSError, ValueError, KeyError):
        old = []
    ran = set(geometries)
    rows = [r for r in old if (r["core_s"], r["warm_ms"]) not in ran] + rows
    rows.sort(key=lambda r: ([f[0] for f in FIXTURES].index(r["fixture"]), r["core_s"], r["warm_ms"], r["fade_ms"]))
    c.save_json("chunk_parity.json", {"minutes": MINUTES, "whole": whole_rows,
                                      "lsb": "one step of deep-filter's 16-bit output (1/32768)", "rows": rows})


def main():
    parts = [a for a in sys.argv[1:] if a in ("A", "B")] or ["A", "B"]
    os.makedirs(c.WORK, exist_ok=True)
    wholes, info = {}, {}
    with ThreadPoolExecutor(JOBS) as pool:
        def whole(f):
            name, rate, ch, kind, seed = f
            fx = fixture(name, rate, ch, kind, seed)
            fixture(name, rate, ch, kind, seed, clean=True)
            d = os.path.join(c.WORK, "whole", name)
            cache = d + ".npz"
            if os.path.exists(cache):
                z = np.load(cache)
                return name, z["y"], json.loads(str(z["info"]))
            r1 = c.deep_filter(fx, d + "_1")
            r2 = c.deep_filter(fx, d + "_2")
            _, y1 = c.read_wav(r1["output"])
            _, y2 = c.read_wav(r2["output"])
            shutil.rmtree(d + "_1", ignore_errors=True)
            shutil.rmtree(d + "_2", ignore_errors=True)
            info = {"repeatable": bool(np.array_equal(y1, y2)), "peak_footprint_mb": r1["peak_footprint_mb"]}
            np.savez(cache, y=y1, info=json.dumps(info))
            return name, y1, info
        # Two at a time: a 10-minute whole-file run takes ~750 MB.
        with ThreadPoolExecutor(2) as few:
            done = list(few.map(whole, FIXTURES))
        for name, y, i in done:
            wholes[name], info[name] = y, i
            print(name, i, flush=True)
        c.save_json("chunk_whole_runs.json", info)
        if "A" in parts:
            part_a(pool, wholes)
        if "B" in parts:
            # G<core>:<warm ms> runs only those geometries.
            geos = [tuple(int(v) for v in a[1:].split(":")) for a in sys.argv[1:] if a.startswith("G")]
            part_b(pool, wholes, geos or GEOMETRIES)


if __name__ == "__main__":
    main()
