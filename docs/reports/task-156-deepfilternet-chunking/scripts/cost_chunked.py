"""DeepFilterNet in the worker's chunks, by length: every chunk's peak
footprint and the run's total time, one process per chunk in sequence (as
the worker runs it), with the shipped constants.

Writes data/cost_chunked.json. Usage: cost_chunked.py [minutes ...]
(default 10 30 120). The fixture is made one minute at a time and each chunk
read from it with a seek, so this script's own memory stays small too.
"""
import os
import shutil
import sys
import time

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402
from cost_whole import machine  # noqa: E402

CORE_S, WARM_MS, FADE_MS = 300, 30000, 50


def read_range(path, a, b, ch):
    with open(path, "rb") as f:
        f.seek(44 + a * ch * 4)
        return np.frombuffer(f.read((b - a) * ch * 4), "<f4").reshape(-1, ch)


def main():
    mins = [float(m) for m in sys.argv[1:]] or [10, 30, 120]
    rows = []
    for m in mins:
        rate, ch = 48000, 2
        fx = c.make_fixture(os.path.join(c.WORK, f"whole_{m:g}min.wav"), m)
        n = (os.path.getsize(fx) - 44) // (ch * 4)
        geo, _ = c.geometry(n, rate, CORE_S, WARM_MS, FADE_MS)
        d = os.path.join(c.WORK, f"chunked_{m:g}")
        os.makedirs(d, exist_ok=True)
        before = c.vm_pageouts() if sys.platform == "darwin" else {}
        t0 = time.monotonic()
        peaks, user = [], 0.0
        for k, (ra, rb, _, _) in enumerate(geo):
            inp = os.path.join(d, "chunk.wav")
            c.write_wav_f32(inp, rate, read_range(fx, ra, rb, ch))
            r = c.deep_filter(inp, os.path.join(d, "out"))
            peaks.append(r["peak_footprint_mb"] or r["peak_rss_mb"])
            user += r["user_s"] + r["sys_s"]
            os.remove(r["output"])
        wall = time.monotonic() - t0
        after = c.vm_pageouts() if sys.platform == "darwin" else {}
        shutil.rmtree(d, ignore_errors=True)
        row = {"minutes": m, "chunks": len(geo), "wall_s": round(wall, 1), "cpu_s": round(user, 1),
               "x_realtime": round(m * 60 / wall, 1), "chunk_peak_footprint_mb_max": max(peaks),
               "chunk_peak_footprint_mb_median": float(np.median(peaks)),
               "pageouts": {k: after[k] - before.get(k, 0) for k in after}}
        print(row, flush=True)
        rows.append(row)
    c.save_json("cost_chunked.json", {"machine": machine(), "deep_filter": "0.5.6",
                                      "core_s": CORE_S, "warmup_ms": WARM_MS, "fade_ms": FADE_MS,
                                      "format": "48 kHz stereo, 32-bit float in", "runs": rows})


if __name__ == "__main__":
    main()
