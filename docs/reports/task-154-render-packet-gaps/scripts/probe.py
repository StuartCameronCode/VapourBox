#!/usr/bin/env python3
"""Task #154: Audio Restoration's step 1 (`aresample=first_pts=0`) against
sources that lost audio packets, at several `min_hard_comp` values.

For each container/codec it makes a 10 s click track (a 3 ms click at every
whole second over a quiet 440 Hz tone), copies it with bursts of k packets
dropped (`-bsf:a noise=drop=...`), renders each through step 1 exactly as
the worker's first run does (decode, `-af`, f32 WAV-equivalent raw), and
reports where the clicks land against the intact file's render. It also
renders Matroska copies whose odd packets are shifted by j ms (`setts`) to
see when the threshold starts reacting to timestamp jitter, and checks that
the intact files render byte-identical at every threshold.

Usage: probe.py --ffmpeg PATH --work DIR [--json OUT]
"""
import argparse
import array
import hashlib
import json
import os
import subprocess

RATE = 48000
SOURCE = ("aevalsrc='0.05*sin(2*PI*440*t)+0.8*sin(2*PI*3000*t)*lt(mod(t\\,1)\\,0.003)'"
          f":s={RATE}:d=10")
# (name, extension, codec arguments)
FORMATS = [
    ("aac_mp4", "mp4", ["-c:a", "aac", "-b:a", "128k"]),
    ("mp2_ts", "ts", ["-c:a", "mp2", "-b:a", "192k"]),
    ("pcm_nut", "nut", ["-c:a", "pcm_s16le"]),
    ("aac_mkv", "mkv", ["-c:a", "aac", "-b:a", "128k"]),
    ("pcm_mka", "mka", ["-c:a", "pcm_s16le"]),
    ("mp3_avi", "avi", ["-c:a", "libmp3lame", "-b:a", "192k"]),
]
DROP_AT = 100          # first dropped packet
BURSTS = [1, 3]        # packets dropped
# None = the filter as it was (min_hard_comp's 0.1 s default).
THRESHOLDS = [None, 0.02, 0.01, 0.005, 0.001, 0.0001]
JITTER_MS = [1, 2, 5, 15]


def step1(x):
    return "aresample=first_pts=0" + ("" if x is None else f":min_hard_comp={x}")


def label(x):
    return "default (0.1)" if x is None else f"{x:g}"


def run(ff, args):
    subprocess.run([ff, "-hide_banner", "-nostdin", "-y", "-v", "error", *args], check=True)


def render(ff, path, x):
    """The render's first run, up to step 1: mono float samples."""
    out = subprocess.run(
        [ff, "-v", "error", "-nostdin", "-i", path, "-map", "0:a:0", "-af", step1(x),
         "-ac", "1", "-f", "f32le", "-"], check=True, stdout=subprocess.PIPE).stdout
    a = array.array("f")
    a.frombytes(out)
    return out, a


def onsets(a, threshold=0.3, gap=0.1):
    """Sample index of each click's first sample above the threshold."""
    out, last = [], -10**9
    for i, v in enumerate(a):
        if abs(v) > threshold:
            if i - last > gap * RATE:
                out.append(i)
            last = i
    return out


def make(ff, work):
    files = {}
    for name, ext, codec in FORMATS:
        base = os.path.join(work, f"{name}.{ext}")
        run(ff, ["-f", "lavfi", "-i", SOURCE, *codec, base])
        files[(name, 0)] = base
        for k in BURSTS:
            dropped = os.path.join(work, f"{name}_drop{k}.{ext}")
            run(ff, ["-i", base, "-c", "copy",
                     "-bsf:a", f"noise=drop=between(n\\,{DROP_AT}\\,{DROP_AT + k - 1})", dropped])
            files[(name, k)] = dropped
    for j in JITTER_MS:
        jit = os.path.join(work, f"aac_mkv_jitter{j}.mkv")
        # Matroska's time base is 1 ms: odd packets j ticks late.
        run(ff, ["-i", files[("aac_mkv", 0)], "-c", "copy",
                 "-bsf:a", f"setts=pts=PTS+mod(N\\,2)*{j}:dts=DTS+mod(N\\,2)*{j}", jit])
        files[("jitter", j)] = jit
    return files


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ffmpeg", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--json")
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    files = make(a.ffmpeg, a.work)
    result = {"gaps": [], "jitter": [], "identity": []}

    print("## Last click (sample) after the dropped burst, and its error against the intact file\n")
    print("| source | packets dropped | " + " | ".join(label(x) for x in THRESHOLDS) + " |")
    print("|---|---|" + "---|" * len(THRESHOLDS))
    for name, _, _ in FORMATS:
        intact = onsets(render(a.ffmpeg, files[(name, 0)], None)[1])[-1]
        print(f"| {name} | 0 | " + " | ".join(str(intact) for _ in THRESHOLDS) + " |")
        for k in BURSTS:
            cells = []
            for x in THRESHOLDS:
                last = onsets(render(a.ffmpeg, files[(name, k)], x)[1])[-1]
                err = (last - intact) / RATE * 1000
                cells.append(f"{last} ({err:+.2f} ms)")
                result["gaps"].append({"source": name, "dropped": k, "threshold": x,
                                       "lastClick": last, "intact": intact, "errorMs": err})
            print(f"| {name} | {k} | " + " | ".join(cells) + " |")

    print("\n## Intact sources: render md5 at every threshold\n")
    for name, _, _ in FORMATS:
        sums = {label(x): hashlib.md5(render(a.ffmpeg, files[(name, 0)], x)[0]).hexdigest()
                for x in THRESHOLDS}
        same = len(set(sums.values())) == 1
        result["identity"].append({"source": name, "identical": same, "md5": sums})
        print(f"- {name}: {'identical' if same else 'DIFFERENT'} ({next(iter(sums.values()))})")

    print("\n## Matroska jitter (odd packets +j ms): does the render change from the default's?\n")
    print("| j (ms) | " + " | ".join(label(x) for x in THRESHOLDS[1:]) + " |")
    print("|---|" + "---|" * (len(THRESHOLDS) - 1))
    for j in JITTER_MS:
        ref = hashlib.md5(render(a.ffmpeg, files[("jitter", j)], None)[0]).hexdigest()
        cells = []
        for x in THRESHOLDS[1:]:
            changed = hashlib.md5(render(a.ffmpeg, files[("jitter", j)], x)[0]).hexdigest() != ref
            cells.append("changed" if changed else "same")
            result["jitter"].append({"jitterMs": j, "threshold": x, "changed": changed})
        print(f"| {j} | " + " | ".join(cells) + " |")

    if a.json:
        with open(a.json, "w") as f:
            json.dump(result, f, indent=1)


if __name__ == "__main__":
    main()
