"""Fill the report's tables from data/*.json, so no number is copied by hand.

index.html holds markers <!--T:name--> ... <!--/T:name-->; everything between
a pair is replaced with the table built here. Run after quality.py and cost.py.
"""
import json
import math
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
Q = json.load(open(os.path.join(ROOT, "data", "quality.json")))
C = json.load(open(os.path.join(ROOT, "data", "cost.json")))
CH = json.load(open(os.path.join(ROOT, "data", "chunk_hum.json")))


def get(prog, defect, cand, key):
    for r in Q:
        if r["programme"] == prog and r["defect"] == defect and r["candidate"] == cand:
            if key == "dsdr":
                return r["sdr"] - r["sdr_in"]
            if key.startswith("d:"):  # gain over the input on a named metric
                k = key[2:]
                return r[k] - r[k + "_in"]
            return r.get(key)
    return None


def fmt(v, digits=1, signed=False, ident=False):
    if v is None:
        return "–"
    if isinstance(v, bool):
        return "yes" if v else "no"
    if isinstance(v, (int, float)) and (math.isinf(v) or math.isnan(v)):
        return "−∞" if v < 0 else "∞"
    if ident and isinstance(v, float) and v > 200:
        return "identical"  # SI-SDR of a byte-identical output (only the float floor left)
    if isinstance(v, (int, float)):
        s = f"{v:+.{digits}f}" if signed else f"{v:.{digits}f}"
        return s.replace("-", "−")
    return str(v)


def table(caption, cands, cols, best=None):
    """cols: [(header, prog, defect, key, signed, digits)]"""
    h = [f"<div class=tablewrap><table><caption>{caption}</caption><tr><th>Candidate</th>"]
    h += [f"<th>{c[0]}</th>" for c in cols] + ["</tr>"]
    for cand, defect_override in cands:
        cls = " class=best" if best and cand in best else ""
        h.append(f"<tr{cls}><td>{cand}</td>")
        for head, prog, defect, key, signed, digits in cols:
            v = get(prog, defect_override or defect, cand, key)
            h.append(f"<td>{fmt(v, digits, signed, ident='sdr' in key)}</td>")
        h.append("</tr>")
    h.append("</table></div>")
    return "".join(h)


def cands_of(defect, prog="speech"):
    return [(r["candidate"], None) for r in Q if r["programme"] == prog and r["defect"] == defect]


T = {}
T["hiss"] = table(
    "Hiss (pink, 20 dB below the programme). ΔSDR = SI-SDR gain over the noisy input; "
    "noise removed / programme deviation are ventura8's two figures (speech only: the music "
    "and tone have no quiet frames); clean = SI-SDR when run on the clean reference; lag in samples.",
    cands_of("hiss"),
    [("ΔSDR speech", "speech", "hiss", "dsdr", True, 2), ("ΔSDR music", "music", "hiss", "dsdr", True, 2),
     ("ΔSDR tone", "tone", "hiss", "dsdr", True, 2),
     ("noise removed dB", "speech", "hiss", "noise_removed_db", False, 1),
     ("programme dev dB", "speech", "hiss", "programme_dev_db", False, 2),
     ("clean SDR (speech)", "speech", "hiss", "clean_sdr", False, 1),
     ("lag", "speech", "hiss", "lag", False, 0)],
    best=["afftdn nr=12 (worker default)"])
T["hum"] = table(
    "Hum: a 50 Hz series of 8 harmonics at −35 dBFS, steady and wandering ±0.5 %. "
    "Residual = hum energy left at the 8 harmonics (dBFS, lower is better; input −33.5); "
    "low band = mean |dB| from the reference at 40–400 Hz away from the harmonics, loud frames (input in brackets in the text).",
    cands_of("hum"),
    [("ΔSDR speech", "speech", "hum", "dsdr", True, 1), ("ΔSDR music", "music", "hum", "dsdr", True, 1),
     ("ΔSDR speech, wandering", "speech", "humwander", "dsdr", True, 1),
     ("ΔSDR music, wandering", "music", "humwander", "dsdr", True, 1),
     ("ΔSDR tone", "tone", "hum", "dsdr", True, 1),
     ("ΔSDR tone, wandering", "tone", "humwander", "dsdr", True, 1),
     ("residual speech", "speech", "hum", "hum_residual_db", False, 1),
     ("residual speech, wandering", "speech", "humwander", "hum_residual_db", False, 1),
     ("residual music", "music", "hum", "hum_residual_db", False, 1),
     ("residual music, wandering", "music", "humwander", "hum_residual_db", False, 1),
     ("low band speech", "speech", "hum", "low_band_dev_db", False, 2),
     ("clean SDR speech", "speech", "hum", "clean_sdr", False, 1)],
    best=["cathar dehum_adaptive auto x8"])
T["clicks"] = table(
    "Clicks (40 decaying pops, ~1 ms) and ticks (40 one- or two-sample spikes). "
    "Gain in SI-SDR within ±1 ms of each defect; clean = SI-SDR on the clean reference.",
    cands_of("clicks"),
    [("clicks speech", "speech", "clicks", "d:sdr_at_clicks", True, 1),
     ("clicks music", "music", "clicks", "d:sdr_at_clicks", True, 1),
     ("ticks speech", "speech", "ticks", "d:sdr_at_clicks", True, 1),
     ("ticks music", "music", "ticks", "d:sdr_at_clicks", True, 1),
     ("clean SDR speech", "speech", "clicks", "clean_sdr", False, 1),
     ("clean SDR music", "music", "clicks", "clean_sdr", False, 1)],
    best=["adeclick t=2 (worker default)"])
T["clip"] = table(
    "Clipping: the programme raised 12 dB and cut at its 99.5th-percentile peak (1–1.7 % of samples). "
    "ΔSDR overall and inside the clipped runs (±4 samples). Speed is in §5.",
    cands_of("clip"),
    [("ΔSDR speech", "speech", "clip", "dsdr", True, 1), ("ΔSDR music", "music", "clip", "dsdr", True, 1),
     ("ΔSDR tone", "tone", "clip", "dsdr", True, 1),
     ("in clipped runs, speech", "speech", "clip", "d:sdr_clipped", True, 1),
     ("in clipped runs, music", "music", "clip", "d:sdr_clipped", True, 1)],
    best=["cathar declip A-SPADE"])
T["wow"] = table(
    "Wow & flutter (0.5 Hz ±0.3 % + 6 Hz ±0.1 %). Pitch deviation = std (Hz) of the 1 kHz tone's "
    "instantaneous frequency (reference: 0.0 lone tone, 0.4 tone over music); lag and length in samples.",
    [(c, None) for c in ("no correction (worker)", "cathar dewow")],
    [("pitch dev, lone tone", "puretone", "wow", "pitch_dev_hz", False, 2),
     ("pitch dev, tone + music", "tone", "wow", "pitch_dev_hz", False, 2),
     ("ΔSDR speech", "speech", "wow", "dsdr", True, 1),
     ("lag, lone tone", "puretone", "wow", "lag", False, 0),
     ("length change, music", "music", "wow", "length", False, 0)])
T["azimuth"] = table(
    "Azimuth: right channel 0.3 ms (14.4 samples) late. L/R lag by GCC-PHAT (samples; reference 0); "
    "mono loss = the mono sum's 8–16 kHz level below the reference's.",
    cands_of("azimuth"),
    [("ΔSDR speech", "speech", "azimuth", "dsdr", True, 1), ("ΔSDR music", "music", "azimuth", "dsdr", True, 1),
     ("L/R lag speech", "speech", "azimuth", "lr_lag", False, 2),
     ("L/R lag music", "music", "azimuth", "lr_lag", False, 2),
     ("mono loss speech dB", "speech", "azimuth", "mono_8_16k_loss_db", False, 2),
     ("clean SDR speech", "speech", "azimuth", "clean_sdr", False, 1)],
    best=["cathar azimuth GCC-PHAT"])
T["dropouts"] = table(
    "Dropouts: 12 runs of 5–40 ms, zeroed (a capture glitch) or 20 dB down (a tape dropout). "
    "SI-SDR inside the gaps (zeroed input: −∞).",
    [(c, None) for c in ("no repair (worker)", "cathar inpaint_auto 50 ms")],
    [("ΔSDR speech, zeroed", "speech", "dropzero", "dsdr", True, 1),
     ("ΔSDR music, zeroed", "music", "dropzero", "dsdr", True, 1),
     ("ΔSDR tone, zeroed", "tone", "dropzero", "dsdr", True, 1),
     ("in gaps speech, zeroed", "speech", "dropzero", "sdr_in_gaps", False, 1),
     ("in gaps music, zeroed", "music", "dropzero", "sdr_in_gaps", False, 1),
     ("ΔSDR speech, 20 dB down", "speech", "dropdown", "dsdr", True, 1)])
T["crackle"] = table(
    "Crackle (300 small impulses a second, −50 to −30 dBFS).",
    cands_of("crackle"),
    [("ΔSDR speech", "speech", "crackle", "dsdr", True, 2), ("ΔSDR music", "music", "crackle", "dsdr", True, 2),
     ("ΔSDR tone", "tone", "crackle", "dsdr", True, 2),
     ("clean SDR speech", "speech", "crackle", "clean_sdr", False, 1)])
T["all"] = table(
    "Everything at once (hiss, wandering hum, clicks, clipping, tape dropouts): the worker's chain "
    "(adeclip, adeclick, rumble high-pass, 50/100/150 notches, afftdn at the measured floor) against "
    "cathar's vhs_restore with its defaults.",
    cands_of("all"),
    [("SDR speech", "speech", "all", "sdr", False, 1), ("input", "speech", "all", "sdr_in", False, 1),
     ("SDR music", "music", "all", "sdr", False, 1), ("input", "music", "all", "sdr_in", False, 1),
     ("noise removed speech", "speech", "all", "noise_removed_db", False, 1),
     ("programme dev speech", "speech", "all", "programme_dev_db", False, 1),
     ("low band speech", "speech", "all", "low_band_dev_db", False, 1),
     ("low band music", "music", "all", "low_band_dev_db", False, 1),
     ("hum residual speech", "speech", "all", "hum_residual_db", False, 1)],
    best=["worker chain (declip, declick, rumble, hum, afftdn)"])

# cost
rows = ["<div class=tablewrap><table><caption>Speed and peak memory, 48 kHz stereo float WAV in and out "
        "(×RT = minutes of audio per minute of wall time; one process per run; M1-class Apple Silicon). "
        "Longer inputs only where the 1-minute run was fast enough (§5).</caption>"
        "<tr><th>Op</th><th>1 min: ×RT</th><th>1 min: MB</th><th>10 min: ×RT</th><th>10 min: MB</th>"
        "<th>30 min: ×RT</th><th>30 min: MB</th></tr>"]
for r in C["speed"]:
    by = {x["minutes"]: x for x in r["runs"]}
    cells = []
    for m in (1, 10, 30):
        x = by.get(m)
        cells += [fmt(x["realtime_x"], 1) if x else "–", fmt(x["peak_rss_mb"], 0) if x else "–"]
    rows.append(f"<tr><td>{r['op']}</td>" + "".join(f"<td>{c}</td>" for c in cells) + "</tr>")
rows.append("</table></div>")
T["speed"] = "".join(rows)

rows = ["<div class=tablewrap><table><caption>Run twice on the same 14 s input: are the output files "
        "byte-identical?</caption><tr><th>Op</th><th>Identical</th></tr>"]
rows += [f"<tr><td>{r['op']}</td><td>{fmt(r['identical'])}</td></tr>" for r in C["determinism"]]
rows.append("</table></div>")
T["determinism"] = "".join(rows)

rows = ["<div class=tablewrap><table><caption>Chunked (30 s pieces, 1 s linear cross-fades) against "
        "whole-file, 3 minutes: largest sample difference within 1 s of a seam and elsewhere.</caption>"
        "<tr><th>Op</th><th>Identical</th><th>SI-SDR chunked vs whole</th>"
        "<th>max |Δ| near seams</th><th>max |Δ| elsewhere</th></tr>"]
for r in C["chunking"]:
    rows.append(f"<tr><td>{r['op']}</td><td>{fmt(r['identical'])}</td>"
                f"<td>{fmt(r['sdr_whole_vs_chunked'], 1)}</td>"
                f"<td>{r['max_abs_diff_at_seams']:.2e}</td><td>{r['max_abs_diff_elsewhere']:.2e}</td></tr>")
rows.append("</table></div>")
T["chunking"] = "".join(rows)

rows = ["<div class=tablewrap><table><caption>ffmpeg <code>anlmdn</code> (defaults) on mono white noise "
        "from <code>anoisesrc</code>: exit statuses of three runs as Python reports them (0 = finished; −6 = killed by SIGABRT, −11 = by SIGSEGV)."
        "</caption><tr><th>Length</th><th>filter_threads</th><th>Exit codes</th></tr>"]
rows += [f"<tr><td>{r['seconds']} s</td><td>{r['filter_threads']}</td><td>{', '.join(map(str, r['exit_codes']))}</td></tr>"
         for r in C["anlmdn_crash"]]
rows.append("</table></div>")
T["anlmdn"] = "".join(rows)

rows = ["<div class=tablewrap><table><caption>dehum_adaptive on 3 minutes with the wandering hum: whole file "
        "against chunks (1 s cross-fades). Hum residual in dBFS (input −33.5).</caption>"
        "<tr><th>Programme</th><th>Variant</th><th>SI-SDR (input)</th><th>Hum residual</th></tr>"]
rows += [f"<tr><td>{r['programme']}</td><td>{r['variant']}</td><td>{fmt(r['sdr'], 2)} ({fmt(r['sdr_in'], 2)})</td>"
         f"<td>{fmt(r['hum_residual_db'], 2)}</td></tr>" for r in CH]
rows.append("</table></div>")
T["chunkhum"] = "".join(rows)

path = os.path.join(ROOT, "index.html")
html = open(path).read()
for name, body in T.items():
    pat = re.compile(rf"<!--T:{name}-->.*?<!--/T:{name}-->", re.S)
    if not pat.search(html):
        raise SystemExit(f"index.html has no marker for {name}")
    html = pat.sub(lambda _: f"<!--T:{name}-->{body}<!--/T:{name}-->", html)
open(path, "w").write(html)
print("tables filled:", ", ".join(T))
