#!/usr/bin/env python3
"""Each run's freeze (task #180), from time_preview_clip.py's --json.

Usage: freeze.py <run.json>...

max gap: the most frames delivered (`frame`) but not yet in the file
(`encodedFrame`); longest freeze: the longest time the file's count stood
still while frames were delivered; longest step: the longest time between
two changes of either count. A worker without `encodedFrame` (main before
task #179) reports the file's count as `frame`, so only the last column
means anything there.
"""
import json
import sys

for f in sys.argv[1:]:
    m = json.load(open(f))
    tr = m["trace"]
    gap = max(t[1] - t[2] for t in tr)
    worst, since, last = 0.0, None, None
    for t, fr, enc, *_ in tr:
        if last is None or enc != last:
            since, last = (t, fr), enc
        elif fr > since[1]:
            worst = max(worst, t - since[0])
    step = max(b[0] - a[0] for a, b in zip(tr, tr[1:]))
    print(f"{f}: done {m['done']} s, max gap {gap}, longest freeze {worst:.1f} s, longest step {step:.1f} s")
