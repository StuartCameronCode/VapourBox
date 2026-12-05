#!/usr/bin/env python3
"""Task #154: does the new step 1 change the render of any committed fixture?

Renders every audio stream of every file in Tests/TestResources (and, for a
TS/PS whose timestamps reset, the worker's continuous copy, which is what a
job decodes) through step 1 as the worker's first run does (MP1/MP2 with the
float decoder, `render_decoder`), with `min_hard_comp` at its 0.1 s default
and at 0.02, 0.01 and 0.005 s, and compares the md5 of the float output.

Usage: repo_fixtures.py --ffmpeg PATH --ffprobe PATH --worker PATH
                        --resources DIR --work DIR [--json OUT]
"""
import argparse
import hashlib
import json
import os
import subprocess

THRESHOLDS = [None, 0.02, 0.01, 0.005]


def step1(x):
    return "aresample=first_pts=0" + ("" if x is None else f":min_hard_comp={x}")


def audio_streams(ffprobe, path):
    r = subprocess.run([ffprobe, "-v", "error", "-select_streams", "a", "-show_entries",
                        "stream=codec_name", "-of", "json", path],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if r.returncode != 0:
        return []
    return [s["codec_name"] for s in json.loads(r.stdout).get("streams", [])]


def render_md5(ffmpeg, path, stream, codec, x):
    dec = ["-c:a:%d" % stream, codec + "float"] if codec in ("mp1", "mp2") else []
    r = subprocess.run([ffmpeg, "-v", "error", "-nostdin", *dec, "-i", path, "-map", f"0:a:{stream}",
                        "-af", step1(x), "-f", "f32le", "-"], check=True, stdout=subprocess.PIPE)
    return hashlib.md5(r.stdout).hexdigest(), len(r.stdout)


def main():
    ap = argparse.ArgumentParser()
    for k in ("ffmpeg", "ffprobe", "worker", "resources", "work"):
        ap.add_argument("--" + k, required=True)
    ap.add_argument("--json")
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    targets = []
    for name in sorted(os.listdir(a.resources)):
        path = os.path.join(a.resources, name)
        if not os.path.isfile(path):
            continue
        codecs = audio_streams(a.ffprobe, path)
        if not codecs:
            continue
        targets.append((name, path, codecs))
        if "reset" in name:
            joined = os.path.join(a.work, "joined_" + name)
            r = subprocess.run([a.worker, "--make-continuous", path, "--output", joined],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if r.returncode == 0 and os.path.exists(joined):
                targets.append((name + " (continuous copy)", joined, audio_streams(a.ffprobe, joined)))
            else:
                print(f"- {name}: no continuous copy made (exit {r.returncode})")
    rows = []
    print("| fixture | stream | codec | " + " | ".join("default" if x is None else f"{x:g}" for x in THRESHOLDS[1:]) + " |")
    print("|---|---|---|" + "---|" * (len(THRESHOLDS) - 1))
    for name, path, codecs in targets:
        for i, codec in enumerate(codecs):
            ref = render_md5(a.ffmpeg, path, i, codec, None)
            cells = []
            for x in THRESHOLDS[1:]:
                got = render_md5(a.ffmpeg, path, i, codec, x)
                same = got == ref
                cells.append("identical" if same else f"DIFFERENT ({(got[1] - ref[1]) // 4:+d} values)")
                rows.append({"fixture": name, "stream": i, "codec": codec, "threshold": x, "identical": same})
            print(f"| {name} | {i} | {codec} | " + " | ".join(cells) + " |")
    if a.json:
        with open(a.json, "w") as f:
            json.dump(rows, f, indent=1)


if __name__ == "__main__":
    main()
