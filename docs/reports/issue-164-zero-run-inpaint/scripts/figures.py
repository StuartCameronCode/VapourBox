"""The report's figures, as plain SVG (NumPy only, no plotting library).

1-dv-frame-fill.svg     one PAL DV frame of audio errors in music: original,
                        as decoded (40 ms of zeros), and filled
2-packet-render.svg     sound against picture after a dropped-packet burst,
                        as the worker renders it (data/packets.json)
3-border-levels.svg     the quieter border of every run the rule fills: DV
                        errors against fades and a gate (data/dv.json,
                        data/silences.json)
"""
import json
import os

import numpy as np

from common import DATA, IMG, RATE, RULE_ARGS, WORK, probe, read_f32

FONT = 'font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif" font-size="12"'
INK, MUTED, GRID = "#1f2328", "#6e7781", "#d0d7de"
C1, C2, C3 = "#0969da", "#cf222e", "#1a7f37"


def svg(w, h, body):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" {FONT}>'
            f'<rect width="{w}" height="{h}" fill="#ffffff"/>{body}</svg>\n')


def write(name, text):
    with open(os.path.join(IMG, name), "w") as f:
        f.write(text)
    print("wrote", name)


def poly(xs, ys, color, width=1.2):
    pts = " ".join(f"{x:.1f},{y:.1f}" for x, y in zip(xs, ys))
    return f'<polyline points="{pts}" fill="none" stroke="{color}" stroke-width="{width}"/>'


def dv_figure():
    rows = json.load(open(os.path.join(DATA, "dv.json")))
    row = next(r for r in rows if r["standard"] == "pal" and r["programme"] == "music"
               and r["mode"] == "errcode" and r["part"] == "whole")
    run = next(r for r in row["final"]["runs_ge_1ms"] if r[2] == "filled")
    start, ln = run[0], run[1]
    mech = os.path.join(WORK, "mech")
    damaged = os.path.join(mech, "dv_pal_music_errcode_whole.dv.wav")
    clean = os.path.join(mech, "dv_pal_music_clean.wav")
    if not os.path.exists(clean):
        from common import render
        render(os.path.join(mech, "dv_pal_music.dv"), clean)
    filled = damaged + ".fig.wav"
    probe("fill", damaged, filled, *RULE_ARGS)
    a, b, c = read_f32(clean)[:, 0], read_f32(damaged)[:, 0], read_f32(filled)[:, 0]
    pad = ln // 2
    lo, hi = start - pad, start + ln + pad
    w, h, left, top = 760, 420, 60, 20
    panels = [("Original (the clean DV render)", a, C1), ("Decoded with the frame's audio in error: 40 ms of zeros", b, C2),
              ("Filled (detector + cathar inpaint_gap)", c, C3)]
    ph = (h - top - 40) / 3
    peak = float(np.abs(a[lo:hi]).max()) * 1.1 or 1.0
    body = ""
    for i, (title, x, col) in enumerate(panels):
        y0 = top + i * ph
        mid = y0 + ph / 2 + 6
        xs = left + (np.arange(hi - lo) / (hi - lo)) * (w - left - 20)
        ys = mid - x[lo:hi] / peak * (ph / 2 - 14)
        gx0 = left + pad / (hi - lo) * (w - left - 20)
        gx1 = left + (pad + ln) / (hi - lo) * (w - left - 20)
        body += f'<rect x="{gx0:.1f}" y="{y0 + 12:.1f}" width="{gx1 - gx0:.1f}" height="{ph - 14:.1f}" fill="#fff8c5"/>'
        body += f'<line x1="{left}" x2="{w - 20}" y1="{mid:.1f}" y2="{mid:.1f}" stroke="{GRID}"/>'
        body += poly(xs, ys, col)
        body += f'<text x="{left}" y="{y0 + 10:.1f}" fill="{INK}">{title}</text>'
    body += (f'<text x="{left}" y="{h - 12}" fill="{MUTED}">{(hi - lo) / RATE * 1000:.0f} ms of the left channel; '
             f'shaded: the frame ({ln} samples) the error zeroed</text>')
    write("1-dv-frame-fill.svg", svg(w, h, body))


def packet_figure():
    rows = json.load(open(os.path.join(DATA, "packets.json")))
    w, h, left, top, right, bottom = 760, 340, 70, 30, 20, 60
    xmax, ymin, ymax = 260.0, -110.0, 10.0
    X = lambda v: left + v / xmax * (w - left - right)
    Y = lambda v: top + (ymax - v) / (ymax - ymin) * (h - top - bottom)
    body = ""
    for v in range(-100, 11, 20):
        body += f'<line x1="{left}" x2="{w - right}" y1="{Y(v):.1f}" y2="{Y(v):.1f}" stroke="{GRID}"/>'
        body += f'<text x="{left - 8}" y="{Y(v) + 4:.1f}" text-anchor="end" fill="{MUTED}">{v}</text>'
    for v in range(0, 261, 50):
        body += f'<text x="{X(v):.1f}" y="{h - bottom + 18}" text-anchor="middle" fill="{MUTED}">{v}</text>'
    body += f'<line x1="{X(100):.1f}" x2="{X(100):.1f}" y1="{top}" y2="{h - bottom}" stroke="{MUTED}" stroke-dasharray="4 3"/>'
    body += f'<text x="{X(100) + 6:.1f}" y="{top + 12}" fill="{MUTED}">aresample min_hard_comp = 100 ms</text>'
    colors = {"pcm_s16le": C1, "aac": C3, "mp2": C2}
    names = {"pcm_s16le": "PCM in NUT (4096-sample packets)", "aac": "AAC in MP4", "mp2": "MP2 in MPEG-TS"}
    for i, (codec, col) in enumerate(colors.items()):
        pts = [(r["dropped_ms"], r["lag_after_ms"], bool(r["zero_runs_ge_1ms"])) for r in rows if r["codec"] == codec]
        pts = [p for p in pts if p[0] <= xmax]
        spliced = [p for p in pts if not p[2]]
        body += poly([X(p[0]) for p in spliced], [Y(p[1]) for p in spliced], col, 1.5)
        for x, y, padded in pts:
            fill = "#ffffff" if padded else col
            body += f'<circle cx="{X(x):.1f}" cy="{Y(y):.1f}" r="4" fill="{fill}" stroke="{col}" stroke-width="1.5"/>'
        body += f'<circle cx="{left + 10 + i * 230}" cy="{h - 16}" r="4" fill="{col}"/>'
        body += f'<text x="{left + 18 + i * 230}" y="{h - 12}" fill="{INK}">{names[codec]}</text>'
    body += (f'<text x="{left}" y="18" fill="{INK}">Sound against the intact render, 2 s after the drop (ms; '
             f'filled dot: spliced, hollow: zeros inserted)</text>')
    body += f'<text x="{(left + w - right) / 2:.1f}" y="{h - bottom + 34}" text-anchor="middle" fill="{MUTED}">sound dropped (ms)</text>'
    write("2-packet-render.svg", svg(w, h, body))


def border_figure():
    dv = json.load(open(os.path.join(DATA, "dv.json")))
    si = json.load(open(os.path.join(DATA, "silences.json")))
    groups = {}
    for r in dv:
        if r["mode"] == "errcode" and r["part"] == "whole":
            for x in r["final"]["runs_ge_1ms"]:
                if x[2] == "filled":
                    groups.setdefault(f"DV frame error, {r['programme']}", []).append(min(x[3], x[4]))
    for r in si:
        kind = r["case"].split("_", 1)[1]
        label = {"hard": "edited gap, hard cut", "fade": "edited gap, 30 ms fades", "gated": "gated speech",
                 "quiet": "gap between quiet passages"}[kind]
        for x in r["runs_ge_1ms"]:
            if x[2] == "filled":
                groups.setdefault(label, []).append(min(x[3], x[4]))
    order = ["DV frame error, speech", "DV frame error, music", "edited gap, hard cut",
             "edited gap, 30 ms fades", "gated speech", "gap between quiet passages"]
    w, rowh, left, top = 760, 34, 230, 40
    h = top + rowh * len(order) + 40
    lo, hi = -52.0, -16.0
    X = lambda v: left + (v - lo) / (hi - lo) * (w - left - 20)
    body = f'<text x="10" y="18" fill="{INK}">Quieter border (dBFS RMS of 10 ms) of every run the rule fills; DV: PAL and NTSC, both channels</text>'
    for v in range(-50, -15, 5):
        body += f'<line x1="{X(v):.1f}" x2="{X(v):.1f}" y1="{top - 8}" y2="{h - 34}" stroke="{GRID}"/>'
        body += f'<text x="{X(v):.1f}" y="{h - 18}" text-anchor="middle" fill="{MUTED}">{v}</text>'
    rng = np.random.default_rng(0)
    for i, name in enumerate(order):
        y = top + i * rowh + rowh / 2
        vals = groups.get(name, [])
        col = C1 if name.startswith("DV") else (MUTED if "hard cut" in name else C2)
        body += f'<text x="{left - 10}" y="{y + 4:.1f}" text-anchor="end" fill="{INK}">{name} ({len(vals)})</text>'
        for v in vals:
            body += (f'<circle cx="{X(v):.1f}" cy="{y + rng.uniform(-8, 8):.1f}" r="3" fill="{col}" '
                     f'fill-opacity="0.55"/>')
    write("3-border-levels.svg", svg(w, h, body))


if __name__ == "__main__":
    dv_figure()
    packet_figure()
    border_figure()
