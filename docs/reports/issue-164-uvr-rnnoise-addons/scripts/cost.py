"""Speed, peak memory, determinism and chunking; writes data/cost.json.

Long inputs are the 14 s speech + room-noise fixture tiled to 1 and 10
minutes (48 kHz stereo float WAV), as task #147's cost.py tiles its own. Each
run is its own process, timed whole (decode, resampling, model, write), so
×RT is what a user would wait; peak RSS is that process tree's largest child.
10 minutes only for runs that took 1 minute in under 90 s.
"""
import hashlib
import json
import os
import sys

import numpy as np

from lib import (DEEP_FILTER, FX, MODELS, RATE, WORK, align, ffmpeg_filter, peak_rss_mb, read_wav,
                 run_child, save, si_sdr, worker_afftdn, write_f32)

HERE = os.path.dirname(os.path.abspath(__file__))
LONG = os.path.join(WORK, "long153")
os.makedirs(LONG, exist_ok=True)
base = read_wav(os.path.join(FX, "speech_room.wav"))
STD = os.path.join(MODELS, "std.rnnn")


def tiled(minutes):
    path = os.path.join(LONG, f"speech_room_{minutes}min.wav")
    if not os.path.exists(path):
        n = int(minutes * 60 * RATE)
        write_f32(path, np.tile(base, (-(-n // len(base)), 1))[:n])
    return path


def uvr(model, provider="cpu", chunk=None):
    def cmd(inp, out):
        c = [sys.executable, os.path.join(HERE, "uvr_run.py"), inp, out, model, "--provider", provider]
        return c + (["--chunk", str(chunk), "--overlap", "2"] if chunk else [])
    return cmd


def ff(af):
    return lambda inp, out: ffmpeg_filter(inp, out, af)


def dfn(atten):
    def cmd(inp, out):
        d = out + "_dfn"
        os.makedirs(d, exist_ok=True)
        return [DEEP_FILTER, "-D", "-a", str(atten), "-o", d, inp]
    return cmd


OPS = [
    ("afftdn (worker)", ff(worker_afftdn(base, 12))),
    ("arnndn std", ff(f"arnndn=m={STD}")),
]
if DEEP_FILTER:
    OPS.append(("DeepFilterNet -a 100", dfn(100)))
OPS += [
    ("UVR-DeNoise-Lite, CPU", uvr("UVR-DeNoise-Lite")),
    ("UVR-DeNoise-Lite, Core ML", uvr("UVR-DeNoise-Lite", "coreml")),
    ("UVR-DeNoise-Lite, CPU, 60 s chunks", uvr("UVR-DeNoise-Lite", chunk=60)),
    ("UVR-DeNoise, CPU", uvr("UVR-DeNoise")),
    ("UVR-DeNoise, Core ML", uvr("UVR-DeNoise", "coreml")),
    ("UVR-DeNoise, Core ML, 60 s chunks", uvr("UVR-DeNoise", "coreml", chunk=60)),
]


def output_of(cmd, out):
    """Where the run left its output (deep-filter writes into a directory)."""
    if cmd[0] == DEEP_FILTER:
        return os.path.join(cmd[cmd.index("-o") + 1], os.path.basename(cmd[-1]))
    return out


def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


# Whole-file runs that were not measured at 10 minutes, and why.
SKIP_10 = {
    "UVR-DeNoise, Core ML": "whole-file at 10 minutes swapped on the 8 GB test machine (the run spent 6 minutes "
                            "with 26 s of CPU time and was stopped); the 60 s chunks row is the one that matters",
}
CACHE = os.path.join(LONG, "speed_cache.json")
# More lengths for some runs (none now: DeepFilterNet at 30 minutes thrashed on
# the 8 GB test machine, 14 minutes of wall time for 1.7 of CPU when stopped).
EXTRA_MINUTES = {}


def cached():
    try:
        with open(CACHE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def main():
    result = {"speed": [], "determinism": [], "chunking": []}
    cache = cached()  # delete $WORK/long153/speed_cache.json to measure again

    for label, make in OPS:
        row = {"op": label, "runs": []}
        for minutes in (1, 10) + EXTRA_MINUTES.get(label, ()):
            if minutes == 10 and row["runs"][0]["secs"] > 90:
                break
            if minutes == 10 and label in SKIP_10:
                row["not_measured_at_10"] = SKIP_10[label]
                break
            key = f"{label}|{minutes}"
            if key in cache:
                row["runs"].append(cache[key])
                print(label, cache[key], "(cached)", flush=True)
                continue
            inp = tiled(minutes)
            out = os.path.join(LONG, "out.wav")
            cmd = make(inp, out)
            dt, stdout = run_child(cmd)
            rss = peak_rss_mb(cmd)
            run = {"minutes": minutes, "secs": round(dt, 2), "realtime_x": round(minutes * 60 / dt, 2),
                   "peak_rss_mb": round(rss)}
            if stdout.strip().startswith("{"):
                run.update({k: (round(v, 2) if isinstance(v, float) else v)
                            for k, v in json.loads(stdout.strip().splitlines()[-1]).items()})
            row["runs"].append(run)
            cache[key] = run
            with open(CACHE, "w") as f:
                json.dump(cache, f)
            print(label, run, flush=True)
        result["speed"].append(row)

    # Determinism: two runs on the 14 s fixture, byte for byte.
    inp = os.path.join(FX, "speech_room.wav")
    outs = {}
    for label, make in OPS:
        if "chunks" in label:
            continue
        a, b = os.path.join(LONG, "d1.wav"), os.path.join(LONG, "d2.wav")
        ca, cb = make(inp, a), make(inp, b)
        run_child(ca)
        ha = sha(output_of(ca, a))
        outs[label] = read_wav(output_of(ca, a))
        run_child(cb)
        same = ha == sha(output_of(cb, b))
        result["determinism"].append({"op": label, "identical": same})
        print(label, "identical" if same else "DIFFERS", flush=True)
    # Core ML against CPU, same model: how far apart?
    for m in ("UVR-DeNoise-Lite", "UVR-DeNoise"):
        c, g = outs[f"{m}, CPU"], outs[f"{m}, Core ML"]
        result["determinism"].append({"op": f"{m}: Core ML vs CPU", "identical": bool(np.array_equal(c, g)),
                                      "sdr_between": round(si_sdr(c, g), 1),
                                      "max_abs_diff": float(np.abs(c - g).max())})

    # Chunking: 3 minutes whole against 30 s and 60 s chunks (2 s cross-fades).
    inp = tiled(3)
    ref = np.tile(read_wav(os.path.join(FX, "speech_ref.wav")), (13, 1))[:len(read_wav(inp))]
    for m in ("UVR-DeNoise-Lite", "UVR-DeNoise"):
        whole = os.path.join(LONG, "whole.wav")
        run_child(uvr(m, "coreml")(inp, whole))
        w = read_wav(whole)
        for chunk in (30, 60):
            part = os.path.join(LONG, "part.wav")
            run_child(uvr(m, "coreml", chunk=chunk)(inp, part))
            p = read_wav(part)
            seam = np.zeros(len(w), bool)
            step = (chunk - 2) * RATE
            for s in range(step, len(w), step):
                seam[max(0, s - RATE):s + 3 * RATE] = True
            diff = np.abs(w - p).max(axis=1)
            row = {"op": m, "chunk_secs": chunk, "sdr_chunked_vs_whole": round(si_sdr(w, p), 1),
                   "max_abs_diff_near_seams": float(diff[seam].max()),
                   "max_abs_diff_elsewhere": float(diff[~seam].max()),
                   "sdr_vs_reference_whole": round(si_sdr(ref, align(ref, w)[1]), 2),
                   "sdr_vs_reference_chunked": round(si_sdr(ref, align(ref, p)[1]), 2)}
            result["chunking"].append(row)
            print(row, flush=True)

    save("cost.json", result)


if __name__ == "__main__":
    main()
