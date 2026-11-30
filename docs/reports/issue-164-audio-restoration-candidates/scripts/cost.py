"""Speed, peak memory, chunking and determinism; writes data/cost.json.

Long inputs are the 14 s speech "all defects" fixture tiled to 1, 10 and 30
minutes (48 kHz stereo float WAV). Each op runs alone, in its own process, so
its peak RSS is its own. 30 min only for ops that ran 1 min in under 6 s.
"""
import hashlib
import json
import os

import numpy as np

from common import (RATE, WORK, align, cathar_cmd, ffmpeg_filter, peak_rss_mb, read_wav,
                    run_child, save, si_sdr, worker_afftdn, write_f32)

FX = os.path.join(WORK, "fx")
LONG = os.path.join(WORK, "long")
os.makedirs(LONG, exist_ok=True)
base = read_wav(os.path.join(FX, "speech_all.wav"))


def tiled(minutes):
    path = os.path.join(LONG, f"speech_all_{minutes}min.wav")
    if not os.path.exists(path):
        n = minutes * 60 * RATE
        reps = -(-n // len(base))
        write_f32(path, np.tile(base, (reps, 1))[:n])
    return path


AFFTDN = worker_afftdn(base, 12)
OPS = [
    ("ffmpeg adeclip", "ff", "adeclip"),
    ("ffmpeg adeclick t=2", "ff", "adeclick=t=2"),
    ("ffmpeg bandreject x3", "ff", ",".join(f"bandreject=f={50*k}:width_type=q:w=8" for k in (1, 2, 3))),
    ("ffmpeg afftdn (worker)", "ff", AFFTDN),
    # anlmdn is left out: it crashes on any input longer than ~30 s (below).
    ("ffmpeg afwtdn", "ff", "afwtdn=sigma=0.007"),
    ("cathar declip A-SPADE", "cathar", ("declip", "0.2", "spade")),
    ("cathar declick AR", "cathar", ("declick", 10, 64, "ar")),
    ("cathar dehum_adaptive", "cathar", ("dehum_adaptive", 0, 8)),
    ("cathar denoise coherent", "cathar", ("denoise", 2, 0.01, "coherent")),
    ("cathar decrackle", "cathar", ("decrackle", 5)),
    ("cathar dewow", "cathar", ("dewow",)),
    ("cathar azimuth GCC-PHAT", "cathar", ("azimuth", 5, "gcc")),
    ("cathar inpaint_auto", "cathar", ("inpaint", 50)),
    ("cathar vhs_restore", "cathar", ("vhs",)),
]


def cmd_for(kind, payload, inp, out, chunk=None):
    if kind == "ff":
        return ffmpeg_filter(inp, out, payload)
    return cathar_cmd(inp, out, *payload, chunk=chunk)


def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


result = {"speed": [], "determinism": [], "chunking": [], "anlmdn_crash": []}

# --- anlmdn on plain noise, by length (found when the 1-minute speed run died)
import subprocess  # noqa: E402
from common import FFMPEG  # noqa: E402
for secs in (30, 35, 60):
    for threads in ("auto", "1"):
        codes = []
        for _ in range(3):
            r = subprocess.run([FFMPEG, "-nostdin", "-v", "error", "-filter_threads",
                                "0" if threads == "auto" else threads, "-f", "lavfi", "-i",
                                f"anoisesrc=d={secs}:a=0.1", "-af", "anlmdn", "-f", "null", "-"],
                               capture_output=True)
            codes.append(r.returncode)
        result["anlmdn_crash"].append({"seconds": secs, "filter_threads": threads, "exit_codes": codes})
        print("anlmdn", secs, threads, codes, flush=True)

# --- speed and memory
for label, kind, payload in OPS:
    row = {"op": label, "runs": []}
    for minutes in (1, 10, 30):
        if minutes == 30 and row["runs"] and row["runs"][0]["secs"] > 6:
            break
        if minutes == 10 and row["runs"] and row["runs"][0]["secs"] > 30:
            break
        inp = tiled(minutes)
        out = os.path.join(LONG, "out.wav")
        cmd = cmd_for(kind, payload, inp, out)
        dt, _ = run_child(cmd)
        rss = peak_rss_mb(cmd)
        row["runs"].append({"minutes": minutes, "secs": round(dt, 2),
                            "realtime_x": round(minutes * 60 / dt, 1), "peak_rss_mb": round(rss)})
        print(label, row["runs"][-1], flush=True)
    result["speed"].append(row)

# --- determinism: twice each, byte for byte (14 s fixture)
inp = os.path.join(FX, "speech_all.wav")
for label, kind, payload in OPS:
    a, b = os.path.join(LONG, "d1.wav"), os.path.join(LONG, "d2.wav")
    run_child(cmd_for(kind, payload, inp, a))
    run_child(cmd_for(kind, payload, inp, b))
    result["determinism"].append({"op": label, "identical": sha(a) == sha(b)})
    print(label, "identical" if sha(a) == sha(b) else "DIFFERS", flush=True)

# --- chunking: 3 min, whole vs 30 s chunks with 1 s cross-fades
inp = tiled(3)
for label, kind, payload in OPS:
    if kind != "cathar" or payload[0] in ("denoise", "azimuth", "vhs"):
        continue  # not per-channel: the driver chunks per-channel ops only
    whole, part = os.path.join(LONG, "whole.wav"), os.path.join(LONG, "part.wav")
    run_child(cmd_for(kind, payload, inp, whole))
    run_child(cmd_for(kind, payload, inp, part, chunk=(30, 1)))
    w, p = read_wav(whole), read_wav(part)
    n = min(len(w), len(p))
    w, p = w[:n], p[:n]
    seam = np.zeros(n, bool)
    for s in range(29 * RATE, n, 29 * RATE):
        seam[max(0, s - RATE):s + 2 * RATE] = True
    diff = np.abs(w - p).max(axis=1)
    row = {"op": label,
           "identical": bool(np.array_equal(w, p)),
           "sdr_whole_vs_chunked": round(si_sdr(w, p), 1) if not np.array_equal(w, p) else None,
           "max_abs_diff_at_seams": float(diff[seam].max()),
           "max_abs_diff_elsewhere": float(diff[~seam].max())}
    result["chunking"].append(row)
    print(row, flush=True)

save("cost.json", result)
