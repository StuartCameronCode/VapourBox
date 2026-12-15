#!/usr/bin/python3 -I
"""Stands in for the bundle's ffmpeg (task #180) and changes only the
encoder's arguments (the run reading `-f yuv4mpegpipe -i -`), by
VB_VARIANT. Everything else (the decoder, probes) runs unchanged.

Environment: VB_REAL_FFMPEG (the real binary), VB_WRAPPER_LOG (a log file),
VB_VARIANT, one of:
  (unset)   unchanged
  t         -t 5.0 in place of -shortest (a 125-frame 25 fps window)
  shortest  -shortest in place of the worker's -t (the fixed worker's control)
  nut, wav  the sound from a local copy of the window, made first, in place
            of `-ss T -i <source>`
  tqs       -thread_queue_size 4096 on the sound input
  mid       -max_interleave_delta 1000000
"""
import os
import subprocess
import sys
import time

REAL = os.environ["VB_REAL_FFMPEG"]
a = sys.argv[1:]
v = os.environ.get("VB_VARIANT", "")
log = open(os.environ.get("VB_WRAPPER_LOG", os.devnull), "a")
if "yuv4mpegpipe" in a and v:
    i = a.index("-ss")  # the encoder's only -ss: its sound input's
    seek, src = a[i + 1], a[i + 3]
    if v in ("nut", "wav"):
        out = os.path.join(os.path.dirname(os.environ["VB_WRAPPER_LOG"]), "window." + v)
        t0 = time.monotonic()
        # -nostdin: without it this ffmpeg reads the encoder's stdin and
        # takes the Y4M header (the first runs of these variants failed so).
        subprocess.run([REAL, "-nostdin", "-v", "error", "-y", "-ss", seek, "-i", src, "-map", "0:a",
                        "-c", "copy" if v == "nut" else "pcm_s16le", "-t", "7", "-f", v, out])
        log.write(f"copy {v} {time.monotonic() - t0:.2f}s\n")
        a[i:i + 4] = ["-i", out]
    elif v == "t":
        a[a.index("-shortest"):a.index("-shortest") + 1] = ["-t", "5.0"]
    elif v == "shortest":
        j = a.index("-t")
        a[j:j + 2] = ["-shortest"]
    elif v == "tqs":
        a[i:i] = ["-thread_queue_size", "4096"]
    elif v == "mid":
        a[-2:-2] = ["-max_interleave_delta", "1000000"]
    log.write(f"{v} pid {os.getpid()} {a}\n")
log.close()
os.execv(REAL, [REAL] + a)
