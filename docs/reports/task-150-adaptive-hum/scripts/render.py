"""Fill index.html's tables from data/results.json, so no number is copied
by hand. index.html holds markers <!--T:name--> ... <!--/T:name-->."""
import json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
R = json.load(open(os.path.join(ROOT, "data", "results.json")))


def f(v, d=1, signed=False):
    if v is None:
        return "–"
    return f"{v:+.{d}f}" if signed else f"{v:.{d}f}"


def table(caption, head, rows, classes=None):
    out = ['<div class="tablewrap"><table>', f"<caption>{caption}</caption>",
           "<tr>" + "".join(f"<th>{h}</th>" for h in head) + "</tr>"]
    for i, r in enumerate(rows):
        cls = f' class="{classes[i]}"' if classes and classes[i] else ""
        out.append(f"<tr{cls}>" + "".join(f"<td>{c}</td>" for c in r) + "</tr>")
    out.append("</table></div>")
    return "\n".join(out)


def table_a():
    rows = []
    for r in R["a"]:
        if r["case"] == "clean":
            rows.append([r["programme"], "none (clean)", "identical" if r["clean_identical_worker"] else f(r["sdr_worker"]),
                         "identical" if r["clean_identical_cathar"] else f(r["sdr_cathar"]),
                         f(r["sdr_notches"]), "–", "–", "–", f"{r['maxdiff']:.1e}"])
        else:
            g = lambda k: r[k] - r["sdr_in"]  # noqa: E731
            rows.append([r["programme"], r["case"], f(g("sdr_worker"), signed=True), f(g("sdr_cathar"), signed=True),
                         f(g("sdr_notches"), signed=True), f(r["res_worker"]), f(r["res_cathar"]), f(r["res_notches"]),
                         f"{r['maxdiff']:.1e}"])
    return table(
        "A. The worker's stage against cathar 0.8.0 (whole file) and the fixed notches, #164's 14 s programmes. "
        "ΔSDR = SI-SDR gain over the input (clean rows: SI-SDR of the output, dB); residual = hum left at the 8 "
        "harmonics, dBFS (input −33.5); max |Δ| = largest sample difference, worker vs cathar.",
        ["Programme", "Hum", "ΔSDR worker", "ΔSDR cathar", "ΔSDR notches", "residual worker", "residual cathar",
         "residual notches", "max |Δ|"], rows)


def table_b():
    rows, cls = [], []
    for r in R["b"]:
        rows.append([r["programme"], r["variant"], f(r["sdr"], 2), f(r["sdr_in"], 2), f(r["res"], 2),
                     f"{r['maxdiff_vs_whole']:.1e}"])
        cls.append("best" if r["variant"].startswith("worker") else ("bad" if "chunks" in r["variant"] else ""))
    return table(
        "B. 3 minutes of each programme with the wandering hum: one whole-file call, #164's 30 s chunks "
        "(1 s cross-fades), and the worker's stage (decided on the whole track, cancelled in 60 s blocks with "
        "10 s margins). Residual in dBFS (input −33.5); max |Δ| against the whole-file call.",
        ["Programme", "Variant", "SI-SDR", "input", "hum residual", "max |Δ| vs whole"], rows, cls)


def table_c1():
    c = R["c"]
    rows = []
    for k in range(8):
        rows.append([f"{50 * (k + 1)} Hz", f(c["excess_in_50"][k]), f(c["excess_notches"][k]), f(c["excess_worker"][k]),
                     f(c["excess_in_60"][k]) + f" ({60 * (k + 1)} Hz)"])
    rows.append(["mean", f(sum(c["excess_in_50"]) / 8), f(sum(c["excess_notches"]) / 8),
                 f(sum(c["excess_worker"]) / 8), f(sum(c["excess_in_60"]) / 8)])
    return table(
        "C1. interlaced_test.avi as it is: each 50 Hz harmonic's excess over its neighbourhood (dB, mean "
        "spectrum; ~0–3 dB is no line), before and after each remover, and the 60 Hz series for comparison.",
        ["Harmonic", "input", "fixed notches", "tracking", "60 Hz series, input"], rows)


def table_c2():
    c = R["c"]
    rows = []
    for r in c["added"]:
        mean = lambda v: sum(v) / len(v)  # noqa: E731
        for label, sdr, res, exc in (
            ("none (input)", r["sdr_in"], r["res_in"], r["excess_in"]),
            ("tracking, Automatic", r["sdr_worker"], r["res_worker"], r["excess_worker"]),
            ("tracking, 50 Hz chosen", r["sdr_worker_50"], r["res_worker_50"], r["excess_worker_50"]),
            ("fixed notches, 50 Hz", r["sdr_notches"], r["res_notches"], r["excess_notches"]),
        ):
            rows.append([r["case"], label, f(sdr - r["sdr_in"], signed=True), f(res), f(mean(exc))])
    return table(
        "C2. interlaced_test.avi with #164's 50 Hz series added (the clip as it is is the reference). ΔSDR "
        "= SI-SDR gain over the input; residual = hum left at the 8 harmonics (dBFS); excess = mean "
        "harmonic excess (dB).",
        ["Hum", "Remover", "ΔSDR", "residual", "mean excess"], rows)


def table_d():
    rows = []
    for r in R["d"]:
        rows.append([f"{r['minutes']} min", "worker stage", r["lines"], f(r["x_rt"], 0), f(r["decide_s"], 1),
                     f(r["cancel_s"], 1), f(r["rss_mb"], 0)])
        if "cathar_x_rt" in r:
            rows.append([f"{r['minutes']} min", "cathar 0.8.0, whole file", r["lines"], f(r["cathar_x_rt"], 0),
                         "–", "–", f(r["cathar_rss_mb"], 0)])
    return table(
        "D. The stage (hum_probe, release build) on 48 kHz stereo float: speed as minutes of audio per minute "
        "of wall time, the two passes' times, and the process's peak memory. Apple M1, one process per run.",
        ["Length", "Run", "lines cancelled", "× real time", "decide (s)", "cancel (s)", "peak RSS (MB)"], rows)


TABLES = {"a": table_a, "b": table_b, "c1": table_c1, "c2": table_c2, "d": table_d}
path = os.path.join(ROOT, "index.html")
html = open(path).read()
for name, fn in TABLES.items():
    html, n = re.subn(rf"<!--T:{name}-->.*?<!--/T:{name}-->", lambda _: f"<!--T:{name}-->\n{fn()}\n<!--/T:{name}-->",
                      html, flags=re.S)
    assert n == 1, name
open(path, "w").write(html)
print("filled index.html")
