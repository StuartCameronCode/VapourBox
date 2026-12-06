#!/usr/bin/env python3
"""Print the report's per-source tables (HTML) from data/probe.json.

Usage: tables.py [data/probe.json]
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "data", "probe.json")
rows = json.load(open(path))["rows"]
CONTAINERS = ["mp4", "mov", "mkv", "avi"]
NAMES = {"mp2_ts": "MP2 / MPEG-TS (72 ms lost)", "ac3_ts": "AC-3 / MPEG-TS (96 ms)",
         "aac_mp4": "AAC / MP4 (64 ms)", "aac_mkv": "AAC / MKV (64 ms)", "pcm_mkv": "PCM / MKV (64 ms)"}
by = {(r["source"], r["mode"], r["container"]): r for r in rows}
modes = list(dict.fromkeys(r["mode"] for r in rows))


def cell(r):
    if r is None:
        return "<td>refused</td>"
    h, p = r["honourMs"], r["plainMs"]
    cls = ' class="bad"' if abs(h) > 2 or abs(p) > 2 else ""
    return f"<td{cls}>{h:+.1f} / {p:+.1f}</td>"


for s, name in NAMES.items():
    print(f'<div class="tablewrap"><table><caption>{name}: last click against the intact output\'s, '
          'ms (timestamp-honouring / sample-counting)</caption>')
    print("<tr><th>Mode</th>" + "".join(f"<th>{k.upper()}</th>" for k in CONTAINERS) + "</tr>")
    for m in modes:
        tr = ' class="best"' if m.endswith("+fill") else ""
        print(f"<tr{tr}><td><code>{m}</code></td>" + "".join(cell(by.get((s, m, k))) for k in CONTAINERS) + "</tr>")
    print("</table></div>")
