#!/usr/bin/env python3
"""x264 options for the timed preview's clip (task #179): first-frame delay,
speed and size at CRF 14.

Usage: x264_latency.py <ffmpeg> <source> <workdir> [--json out.json]

Builds two stand-ins for a preview clip's frames from <source> (the repo's
Tests/TestResources/interlaced_test.avi, Lagarith 720x576 4:2:2, played
twice): a 2880x1152 composite (source | processed at a 2x upscale) and a
1440x576 one, yuv422p like the clip of a 4:2:2 source. Each candidate is
encoded as the worker encodes a preview clip (MKV, 500 ms clusters,
flushed) and measured three ways:

  speed   unthrottled, raw frames from a file: frames / wall seconds
  size    of that encode
  delay   frames fed at FEED_FPS through a pipe (a slow pipeline); for
          each, how many frames had been fed when ffmpeg's -progress first
          reported a frame encoded, and the seconds that took. Also the
          steady-state lag (fed - encoded) at the end.

The metric's limits: one machine (whatever runs it), one picture, ffmpeg's
-progress granularity (-stats_period 0.1 s); the delay is in frames fed,
so it does not depend on FEED_FPS except for the 0.1 s granularity.
"""
import json
import os
import subprocess
import sys
import threading
import time

CANDIDATES = {
    "A veryfast (before task #179)": [],
    "B + tune zerolatency": ["-tune", "zerolatency"],
    "C + rc-lookahead=0:sync-lookahead=0 (shipped)": ["-x264-params", "rc-lookahead=0:sync-lookahead=0"],
}
SIZES = {"2880x1152": (2880, 1152), "1440x576": (1440, 576)}
FEED_FPS = 4.0
FEED_FRAMES = 60


def raw_frames(ffmpeg, source, w, h, path):
    half = f"{w // 2}:{h}"
    graph = (f"[0:v]split[a][b];[a]scale={half}:flags=bicubic[l];"
             f"[b]scale={half}:flags=lanczos,unsharp=5:5:1.0[r];[l][r]hstack,format=yuv422p")
    subprocess.run([ffmpeg, "-v", "error", "-y", "-stream_loop", "1", "-i", source,
                    "-filter_complex", graph, "-f", "rawvideo", path], check=True)
    return os.path.getsize(path) // (w * h * 2)


def encoder(ffmpeg, w, h, extra, out, progress=None):
    args = [ffmpeg, "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv422p",
            "-s", f"{w}x{h}", "-r", "50", "-i", "-",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "14", *extra,
            "-cluster_time_limit", "500", "-flush_packets", "1", "-f", "matroska", out]
    if progress:
        args[1:1] = ["-progress", progress, "-stats_period", "0.1"]
    return args


def encoded_frames(progress):
    try:
        frames = [l for l in open(progress).read().splitlines() if l.startswith("frame=")]
        return int(frames[-1][6:]) if frames else 0
    except (OSError, ValueError):
        return 0


def measure(ffmpeg, raw, w, h, n, extra, work):
    frame_bytes = w * h * 2
    out = os.path.join(work, "out.mkv")
    with open(raw, "rb") as f:
        t = time.monotonic()
        subprocess.run(encoder(ffmpeg, w, h, extra, out), stdin=f, check=True)
        wall = time.monotonic() - t
    size = os.path.getsize(out)

    progress = os.path.join(work, "progress.txt")
    if os.path.exists(progress):
        os.remove(progress)
    p = subprocess.Popen(encoder(ffmpeg, w, h, extra, out, progress), stdin=subprocess.PIPE)
    fed = 0
    first = None
    t0 = time.monotonic()
    stop = threading.Event()

    def watch():
        nonlocal first
        while not stop.is_set() and first is None:
            if encoded_frames(progress) > 0:
                first = (fed, time.monotonic() - t0)
            time.sleep(0.02)

    watcher = threading.Thread(target=watch)
    watcher.start()
    with open(raw, "rb") as f:
        for i in range(min(FEED_FRAMES, n)):
            p.stdin.write(f.read(frame_bytes))
            p.stdin.flush()
            fed += 1
            time.sleep(1 / FEED_FPS)
    time.sleep(0.3)
    lag = fed - encoded_frames(progress)
    stop.set()
    watcher.join()
    p.stdin.close()
    p.wait()
    return {"fps": round(n / wall, 1), "bytes": size,
            "first_after_frames": first[0] if first else None,
            "first_after_secs": round(first[1], 2) if first else None,
            "lag_frames": lag}


def main():
    ffmpeg, source, work = sys.argv[1:4]
    out_json = sys.argv[sys.argv.index("--json") + 1] if "--json" in sys.argv else None
    os.makedirs(work, exist_ok=True)
    results = {}
    for name, (w, h) in SIZES.items():
        raw = os.path.join(work, f"{name}.yuv")
        n = raw_frames(ffmpeg, source, w, h, raw)
        for cand, extra in CANDIDATES.items():
            r = measure(ffmpeg, raw, w, h, n, extra, work)
            results[f"{name} {cand}"] = r
            print(f"{name:10} {cand:40} {r}", flush=True)
        os.remove(raw)
    if out_json:
        json.dump(results, open(out_json, "w"), indent=2)


if __name__ == "__main__":
    main()
