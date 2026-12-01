"""Exactness and cost (§7): the streamed detector against the whole-file one,
byte for byte, at several chunk sizes; time and the streamed buffer's peak for
the gated detector (whole and streamed) and cathar's inpaint_auto, on 1 and 10
minutes of music with 12 or 100 zeroed runs (1-42 ms). Each fill of a
gap near 2000 samples is a dense solve of ~30-60 ms, so the cost is per gap.

Writes data/cost.json.
"""
import os

import numpy as np

from common import RATE, RULE_ARGS, WORK, probe, programmes, read_f32, save, write_f32

W = os.path.join(WORK, "cost")
os.makedirs(W, exist_ok=True)


def with_gaps(x, count, rng):
    y = x.astype(np.float64).copy()
    n = len(y)
    starts = np.sort(rng.choice(np.arange(RATE // 2, n - RATE // 2, RATE // 200), count, replace=False))
    for s in starts:
        y[s:s + int(rng.integers(RATE // 1000, RATE * 42 // 1000))] = 0
    return y.astype(np.float32)


def main():
    rng = np.random.default_rng(152)
    music = programmes()["music"]
    rows, exact = [], []
    for minutes in (1, 10):
        reps = int(np.ceil(minutes * 60 * RATE / len(music)))
        base = np.tile(music, (reps, 1))[: minutes * 60 * RATE]
        for gaps in (12, 100):
            x = with_gaps(base, gaps, rng)
            src = os.path.join(W, f"m{minutes}_g{gaps}.wav")
            write_f32(src, x)
            whole_out = src + ".whole.wav"
            r = {"minutes": minutes, "gaps": gaps}
            info = probe("fill", src, whole_out, *RULE_ARGS)
            r["gated whole (s)"] = info["secs"]
            ref = read_f32(whole_out)
            for chunk in (1000, 48000, 1 << 20):
                out = src + f".c{chunk}.wav"
                info = probe("fill", src, out, *RULE_ARGS, "--chunk", chunk)
                same = bool(np.array_equal(read_f32(out).view(np.uint32), ref.view(np.uint32)))
                exact.append({"minutes": minutes, "gaps": gaps, "chunk": chunk, "byte_identical": same,
                              "secs": info["secs"], "peak_buf_samples": info["peak_buf"]})
                if chunk == 48000:
                    r["gated streamed 1 s chunks (s)"] = info["secs"]
                    r["streamed peak buffer (samples/channel)"] = info["peak_buf"]
            info = probe("auto", src, src + ".auto.wav", "50")
            r["cathar inpaint_auto (s)"] = info["secs"]
            r["x realtime, streamed"] = round(minutes * 60 / max(r["gated streamed 1 s chunks (s)"], 1e-9))
            r["x realtime, inpaint_auto"] = round(minutes * 60 / max(info["secs"], 1e-9))
            rows.append(r)
            print(r)
    save("cost.json", {"speed": rows, "exact": exact})


if __name__ == "__main__":
    main()
