"""Fill index.html's tables from data/results.json, so no number is copied
by hand. index.html holds markers <!--T:name--> ... <!--/T:name-->."""
import json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
R = json.load(open(os.path.join(ROOT, "data", "results.json")))


def f(v, d=2, signed=False):
    if v is None:
        return "–"
    return f"{v:+.{d}f}" if signed else f"{v:.{d}f}"


def esc(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def table(caption, head, rows, classes=None):
    out = ['<div class="tablewrap"><table>', f"<caption>{caption}</caption>",
           "<tr>" + "".join(f"<th>{h}</th>" for h in head) + "</tr>"]
    for i, r in enumerate(rows):
        cls = f' class="{classes[i]}"' if classes and classes[i] else ""
        out.append(f"<tr{cls}>" + "".join(f"<td>{c}</td>" for c in r) + "</tr>")
    out.append("</table></div>")
    return "\n".join(out)


def verdict(note):
    """The worker's note, shortened to its reason."""
    if note is None:
        return "–"
    n = note.replace("Stereo alignment: ", "")
    for cut in ("; moved into step", "; the channels are left"):
        n = n.split(cut)[0]
    return esc(n)


def table_a():
    rows, cls = [], []
    for r in R["a"]:
        if "programme" not in r:
            continue
        err = None if r["applied"] is None else r["applied"] - r["true"]
        ok = (r["true"] == 0 and r["applied"] is None) or (err is not None and abs(err) < 0.01)
        rows.append([r["programme"], f"{r['rate'] / 1000:g} kHz", f"{r['ms']:g}", f(r["true"]), f(r["applied"], 3),
                     f(err, 3, signed=True), verdict(r["note"])])
        cls.append("" if ok else "bad")
    return table(
        "A. Detection by the worker's <code>--audio-plan</code>: one programme on both channels, the right one "
        "late by the skew (made at 10× the rate and resampled down). Applied = the right channel's advance the "
        "plan chose (samples); error = applied − true. Red: wrong, or refused where a skew exists.",
        ["Programme", "Rate", "Skew (ms)", "true (samples)", "applied", "error", "the worker's note"], rows, cls)


def table_b():
    rows, cls = [], []
    for r in R["b"]:
        rows.append([esc(r["case"]), f(r["applied"]), verdict(r["note"])])
        cls.append("bad" if r["applied"] is not None else "")
    return table(
        "B. Stereo that is not one recording twice. Red: the worker moved a channel that it should have left "
        "alone (a spaced pair is real stereo; nothing in the sound tells it from a skewed mono recording).",
        ["Source", "applied (samples)", "the worker's note"], rows, cls)


def table_c():
    rows = []
    for rate in ("48000", "44100"):
        c = R["c"][rate]
        lin = c["linear_half_at"]
        rows.append([f"{int(rate) / 1000:g} kHz", f(c["ours_worst_any_frac_db"], 4)] +
                    [f(lin[k], 1) for k in ("5000", "10000", "15000", "20000")])
    return table(
        "C. Gain of the delay kernels (dB). Worker: the worst |gain| from 0 to 20 kHz (100 Hz steps) at "
        "fractional delays of 0.1, 0.25, 0.5, 0.75 and 0.9 samples. Linear interpolation (cathar's <code>shift_fractional</code>): "
        "gain at a delay of n + 0.5 samples, its worst case.",
        ["Rate", "worker, worst to 20 kHz", "linear 5 kHz", "linear 10 kHz", "linear 15 kHz", "linear 20 kHz"], rows)


def table_d():
    rows = []
    for r in R["d"]:
        rows.append([r["programme"], f"{r['rate'] / 1000:g} kHz", f"{r['ms']:g}", f(r["applied"]),
                     "yes" if r["left_identical"] else "NO", "yes" if r["length_same"] else "NO",
                     f(r["lag_before"]), f(r["lag_after"]),
                     f(r["loss_before"]), f(abs(r["loss_after"])), f(r["loss_linear"]),
                     f(r["sdr_before"], 1), f(r["sdr_after"], 1), f(r["sdr_linear"], 1)])
    return table(
        "D. Rendered by the worker (an encode with only alignment on, FLAC out). Lag = the residual L/R lag "
        "by GCC-PHAT (samples, 1/64 resolution); mono loss = the mono sum's 8–16 kHz level below the left "
        "channel's (dB); SI-SDR = the right channel against the left (dB). \"linear\" = the same lag removed "
        "by linear interpolation instead.",
        ["Programme", "Rate", "Skew (ms)", "applied", "left untouched", "length kept", "lag before", "lag after",
         "loss before", "loss after", "loss linear", "SI-SDR before", "SI-SDR after", "SI-SDR linear"], rows)


def table_e():
    rows, cls = [], []
    for r in R["e"]:
        rows.append([r["programme"], f"{r['lowpass'] / 1000:g} kHz", f"{r['hiss_db']}",
                     f"{min(r['coherent_hz']):.0f}–{max(r['coherent_hz']):.0f}",
                     f(r.get("worker_median")), f"{100 * r['worker_agree']:.0f}%" if "worker_agree" in r else "–",
                     f(r["applied"], 3), f(r["phat_median"]), f"{100 * r['phat_agree']:.0f}%", verdict(r["note"])])
        cls.append("" if r["applied"] is not None else "bad")
    return table(
        "E. Tape-like sound: the 0.3 ms (14.4-sample) fixtures low-passed and given independent hiss in each "
        "channel (dBFS; the programme's mean level: music −22.8, speech −29.4 dBFS). Coherent band = the "
        "worker's per-block bandwidth with γ² > 0.5 (Hz, lowest–highest block). Agreement = share of blocks "
        "within 0.25 samples of the median. PHAT = cathar's weighting per block (NumPy), which the worker used "
        "first. Red: refused.",
        ["Programme", "low-pass", "hiss", "coherent band (Hz)", "worker median", "worker agree", "applied",
         "PHAT median", "PHAT agree", "the worker's note"], rows, cls)


def table_f():
    rows = []
    for r in R["f"]:
        rows.append([f"{r['ms']:g}", f(r["true"]), f"{r['hiss_db']}",
                     f"{min(r['coherent_hz']):.0f}–{max(r['coherent_hz']):.0f}", f(r["applied"]), verdict(r["note"])])
    return table(
        "F. Part A's 1 kHz tone, 48 kHz, with independent hiss in each channel. Every row is refused.",
        ["Skew (ms)", "true (samples)", "hiss (dBFS)", "coherent band (Hz)", "applied", "the worker's note"], rows)


TABLES = {"a": table_a, "b": table_b, "c": table_c, "d": table_d, "e": table_e, "f": table_f}
path = os.path.join(ROOT, "index.html")
html = open(path).read()
for name, fn in TABLES.items():
    html, n = re.subn(rf"<!--T:{name}-->.*?<!--/T:{name}-->", lambda _: f"<!--T:{name}-->\n{fn()}\n<!--/T:{name}-->",
                      html, flags=re.S)
    assert n == 1, name
open(path, "w").write(html)
print("filled index.html")
