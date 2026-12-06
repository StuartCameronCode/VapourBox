#!/usr/bin/env python3
"""Task #160: the gap fill (`aresample=async=1:min_hard_comp=0.01`) must not
move the sound's start, and must work beside the encoder's other audio
arguments.

1. Start: a sound 0.5 s after the picture (MKV), a picture 1 s after the
   sound (TS, DVB-T style), and probe.py's plain MP2/TS and AAC/MP4, each
   converted to AAC into MP4, MKV and AVI without and with the fill: the
   sound's start_time and the md5 of its decode, which must be identical.
2. Trim + AVI priming: probe.py's gapped MP2/TS (3 packets lost at 2.4 s)
   and its intact twin, read as the worker reads a trimmed Convert into AVI
   (picture `-ss 1`, sound `-ss 1.024` = in-point + libmp3lame's priming,
   `-avoid_negative_ts disabled`, `-t 7`), the click onsets in samples.

Run after probe.py (it reads probe.py's sources from --work).
Usage: edges.py --ffmpeg PATH --work DIR [--json OUT]
"""
import argparse
import array
import hashlib
import json
import os
import subprocess

GAP_FILL = "aresample=async=1:min_hard_comp=0.01"
CLICKS = ("aevalsrc='0.05*sin(2*PI*440*t)+0.8*sin(2*PI*3000*t)*lt(mod(t\\,1)\\,0.003)'"
          ":s=48000:d=10")


def run(ff, args):
    subprocess.run([ff, "-hide_banner", "-nostdin", "-y", "-v", "error", *args], check=True)


def probe_start(fp, path, kind):
    return subprocess.run([fp, "-v", "error", "-select_streams", kind, "-show_entries",
                           "stream=start_time", "-of", "csv=p=0", path],
                          check=True, capture_output=True, text=True).stdout.strip().rstrip(",")


def decode(ff, path):
    return subprocess.run([ff, "-v", "error", "-i", path, "-map", "0:a", "-ac", "1", "-f", "f32le", "-"],
                          check=True, stdout=subprocess.PIPE).stdout


def onsets(raw):
    a = array.array("f")
    a.frombytes(raw)
    out, last = [], -10**9
    for i, v in enumerate(a):
        if abs(v) > 0.3:
            if i - last > 4800:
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
    fp = os.path.join(os.path.dirname(ff), "ffprobe" + (".exe" if ff.endswith(".exe") else ""))
    late_audio = os.path.join(work, "late_audio.mkv")
    run(ff, ["-f", "lavfi", "-i", "testsrc=s=64x48:r=25:d=10", "-itsoffset", "0.5", "-f", "lavfi",
             "-i", CLICKS, "-c:v", "mpeg4", "-c:a", "aac", late_audio])
    late_video = os.path.join(work, "late_video.ts")
    run(ff, ["-itsoffset", "1", "-f", "lavfi", "-i", "testsrc=s=64x48:r=25:d=9", "-f", "lavfi",
             "-i", CLICKS, "-c:v", "mpeg2video", "-c:a", "mp2", late_video])
    starts = []
    for src in [late_audio, late_video, os.path.join(work, "mp2_ts.ts"), os.path.join(work, "aac_mp4.mp4")]:
        for k in ["mp4", "mkv", "avi"]:
            r = {"source": os.path.basename(src), "container": k}
            for fill in (False, True):
                out = os.path.join(work, f"edge.{k}")
                run(ff, ["-i", src, "-map", "0:v", "-map", "0:a", "-c:v", "copy", "-c:a", "aac",
                         *(["-af", GAP_FILL] if fill else []), out])
                r["fill" if fill else "none"] = {"audioStart": probe_start(fp, out, "a"),
                                                 "videoStart": probe_start(fp, out, "v"),
                                                 "md5": hashlib.md5(decode(ff, out)).hexdigest()}
            r["identical"] = r["fill"] == r["none"]
            starts.append(r)
            print(f"{r['source']:16} {k:4} sound starts {r['none']['audioStart']} / {r['fill']['audioStart']}"
                  f"  identical: {r['identical']}", flush=True)
    trims = []
    for src in ["mp2_ts.ts", "mp2_ts_drop3.ts"]:
        for fill in (False, True):
            path = os.path.join(work, src)
            out = os.path.join(work, "trim.avi")
            run(ff, ["-ss", "1", "-i", path, "-ss", "1.024", "-i", path, "-map", "0:v", "-map", "1:a",
                     "-c:v", "copy", "-c:a", "libmp3lame", *(["-af", GAP_FILL] if fill else []),
                     "-avoid_negative_ts", "disabled", "-t", "7", out])
            o = onsets(decode(ff, out))
            trims.append({"source": src, "fill": fill, "onsets": o})
            print(f"trim + priming {src:16} fill={fill!s:5} onsets {o}", flush=True)
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"starts": starts, "trims": trims}, f, indent=1)


if __name__ == "__main__":
    main()
