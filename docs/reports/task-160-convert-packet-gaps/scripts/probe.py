#!/usr/bin/env python3
"""Task #160: which container x audio mode keeps a lost packet's gap, and
whether the encode's gap fill (`audio_restoration::ENCODE_GAP_FILL`) restores
it.

For five sources (MP2/TS, AC-3/TS, AAC/MP4, AAC/MKV, PCM/MKV: a 10 s click
track, a 3 ms click every whole second on a quiet 440 Hz tone, with a 64x48
MPEG-4 picture) it copies each with 3 audio packets dropped
(`-bsf:a noise=drop=between(n\\,100\\,102)`). It then encodes the intact and
the gapped file into MP4, MOV, MKV and AVI: as a stream copy, and as a Convert
to every codec the output table allows there, without and with the gap fill.
Each output is decoded twice:
  - timestamp-honouring: `aresample=first_pts=0:min_hard_comp=0.001`;
  - sample-counting: a plain decode (a player that plays samples back to back).
It reports where the last click lands against the intact output's (ms), and
the md5 of each intact output's plain decode with and without the fill.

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
VIDEO = "testsrc=s=64x48:r=25:d=10"
SOURCES = [
    ("mp2_ts", "ts", ["-c:a", "mp2", "-b:a", "192k"]),
    ("ac3_ts", "ts", ["-c:a", "ac3", "-b:a", "192k"]),
    ("aac_mp4", "mp4", ["-c:a", "aac", "-b:a", "128k"]),
    ("aac_mkv", "mkv", ["-c:a", "aac", "-b:a", "128k"]),
    ("pcm_mkv", "mkv", ["-c:a", "pcm_s16le"]),
]
CONTAINERS = ["mp4", "mov", "mkv", "avi"]
CONVERT = ["aac", "libmp3lame", "ac3", "flac", "libopus", "pcm_s16le"]
# Convert pairs the output table refuses (Tests/TestResources/output_capabilities.json).
REFUSED = {("flac", "mov"), ("libopus", "mov"), ("libopus", "avi")}
# audio_restoration::ENCODE_GAP_FILL
GAP_FILL = "aresample=async=1:min_hard_comp=0.01"


def run(ff, args):
    subprocess.run([ff, "-hide_banner", "-nostdin", "-y", "-v", "error", *args], check=True)


def decode(ff, path, honour):
    af = ["-af", "aresample=first_pts=0:min_hard_comp=0.001"] if honour else []
    out = subprocess.run([ff, "-v", "error", "-nostdin", "-i", path, "-map", "0:a:0", *af,
                          "-ac", "1", "-f", "f32le", "-"], check=True, stdout=subprocess.PIPE).stdout
    a = array.array("f")
    a.frombytes(out)
    return out, a


def onsets(a, threshold=0.3, gap=0.1):
    out, last = [], -10**9
    for i, v in enumerate(a):
        if abs(v) > threshold:
            if i - last > gap * RATE:
                out.append(i)
            last = i
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ffmpeg", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--json")
    a = ap.parse_args()
    ff, work = a.ffmpeg, a.work
    os.makedirs(work, exist_ok=True)
    rows = []
    for name, ext, codec in SOURCES:
        intact = os.path.join(work, f"{name}.{ext}")
        run(ff, ["-f", "lavfi", "-i", VIDEO, "-f", "lavfi", "-i", SOURCE, "-c:v", "mpeg4", "-q:v", "5",
                 *codec, intact])
        gapped = os.path.join(work, f"{name}_drop3.{ext}")
        run(ff, ["-i", intact, "-map", "0", "-c", "copy", "-bsf:a", "noise=drop=between(n\\,100\\,102)", gapped])
        modes = [("copy", "copy", False)]
        for c in CONVERT:
            modes += [(f"convert-{c}", c, False), (f"convert-{c}+fill", c, True)]
        for mode, c, fill in modes:
            for k in CONTAINERS:
                if (c, k) in REFUSED:
                    continue
                row = {"source": name, "mode": mode, "container": k}
                for tag, src in (("intact", intact), ("gap", gapped)):
                    out = os.path.join(work, f"o_{name}_{mode}_{tag}.{k}")
                    run(ff, ["-i", src, "-map", "0:v", "-map", "0:a", "-c:v", "copy", "-c:a", c,
                             *(["-af", GAP_FILL] if fill else []), out])
                    _, honour = decode(ff, out, True)
                    raw, plain = decode(ff, out, False)
                    row[tag] = {"lastHonour": onsets(honour)[-1], "lastPlain": onsets(plain)[-1],
                                "md5Plain": hashlib.md5(raw).hexdigest()}
                base = row["intact"]["lastHonour"]
                row["honourMs"] = round((row["gap"]["lastHonour"] - base) / RATE * 1000, 1)
                row["plainMs"] = round((row["gap"]["lastPlain"] - base) / RATE * 1000, 1)
                rows.append(row)
                print(f"{name:8} {mode:22} {k:4} timestamp-honouring {row['honourMs']:+6.1f} ms"
                      f"   sample-counting {row['plainMs']:+6.1f} ms", flush=True)
    by = {(r["source"], r["mode"], r["container"]): r for r in rows}
    same = [by[(s, m[:-5], k)]["intact"]["md5Plain"] == r["intact"]["md5Plain"]
            for (s, m, k), r in by.items() if m.endswith("+fill")]
    print(f"intact outputs bit-identical with and without the fill: {sum(same)} of {len(same)}")
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"rows": rows, "identical": sum(same), "compared": len(same)}, f, indent=1)


if __name__ == "__main__":
    main()
