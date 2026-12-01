"""Run every candidate on every defect and programme; write data/quality.json.

For each (programme, defect, candidate):
  lag       samples the output is late against the reference (cross-correlation)
  length    output frames minus input frames
  sdr       SI-SDR (dB) of the output, aligned, against the clean reference
  sdr_in    the same for the defective input (so the gain is sdr - sdr_in)
  clean_sdr SI-SDR when the candidate is run on the clean reference instead
            ("does it leave undamaged sound alone?")
plus defect-specific figures (see measure()). "secs" is the wall time of that one
run as it happened; it is not a speed measurement (cost.py measures speed alone).

Candidates are the worker's current ffmpeg step (exactly as AudioPlan builds
it), a few parameter settings of the ffmpeg filters the bundle already has,
and the cathar 0.8.0 library functions through cathar_probe.
"""
import json
import os
import sys

import numpy as np

from common import (CATHAR, DEEP_FILTER, RATE, WORK, align, cathar_cmd, ffmpeg_filter,
                    noise_floor_db, read_wav, run_child, save, si_sdr, tone_level_db,
                    two_sided, worker_afftdn, write_f32)

FX = os.path.join(WORK, "fx")
OUT = os.path.join(WORK, "out")
os.makedirs(OUT, exist_ok=True)
META = json.load(open(os.path.join(FX, "meta.json")))
PROGS = ["speech", "music", "tone"]
WORKER_CHAIN_PRE = "adeclip,adeclick=t=2,highpass=f=40:poles=2,"
HUM_NOTCHES = ",".join(f"bandreject=f={50 * k}:width_type=q:w=8" for k in (1, 2, 3))


def candidates(defect, src):
    """[(label, kind, payload)]; kind ff = -af string, cathar = op+args,
    dfn = deep-filter, none = passthrough."""
    floor = noise_floor_db(src.mean(axis=1))
    lin = 10 ** (floor / 20)
    c = []
    if defect == "hiss":
        c += [("afftdn nr=12 (worker default)", "ff", worker_afftdn(src, 12)),
              ("afftdn nr=24", "ff", worker_afftdn(src, 24)),
              ("anlmdn s=1e-4", "ff", "anlmdn=s=0.0001"),
              ("anlmdn s=1e-3", "ff", "anlmdn=s=0.001"),
              ("anlmdn s=1e-2", "ff", "anlmdn=s=0.01"),
              ("anlmdn s=1e-1", "ff", "anlmdn=s=0.1"),
              (f"afwtdn sigma=floor", "ff", f"afwtdn=sigma={lin:.6f}"),
              (f"afwtdn sigma=2x floor", "ff", f"afwtdn=sigma={2 * lin:.6f}"),
              ("cathar denoise a=2 coherent", "cathar", ("denoise", 2, 0.01, "coherent")),
              ("cathar denoise a=3 coherent", "cathar", ("denoise", 3, 0.01, "coherent")),
              ("cathar denoise a=2 quiet-window print", "cathar", ("denoise", 2, 0.01, "qw"))]
        if DEEP_FILTER:
            c.append(("DeepFilterNet (add-on, -a 100)", "dfn", 100))
    elif defect in ("hum", "humwander"):
        c += [("bandreject 50/100/150 q=8 (worker)", "ff", HUM_NOTCHES),
              ("cathar dehum 50 Hz x8 (fixed)", "cathar", ("dehum", 50, 8)),
              ("cathar dehum_adaptive auto x8", "cathar", ("dehum_adaptive", 0, 8))]
    elif defect in ("clicks", "ticks"):
        c += [("adeclick t=2 (worker default)", "ff", "adeclick=t=2"),
              ("cathar declick 10/64 AR (CLI default)", "cathar", ("declick", 10, 64, "ar")),
              ("cathar declick 8/64 AR (vhs chain)", "cathar", ("declick", 8, 64, "ar")),
              ("cathar declick 5/512 AR", "cathar", ("declick", 5, 512, "ar")),
              ("cathar declick 3/512 AR", "cathar", ("declick", 3, 512, "ar")),
              ("cathar declick 8/64 cubic", "cathar", ("declick", 8, 64, "cubic"))]
    elif defect == "clip":
        thr = META_PROG["clip_threshold"] * 0.999
        c += [("adeclip (worker default)", "ff", "adeclip"),
              ("cathar declip A-SPADE", "cathar", ("declip", f"{thr:.6f}", "spade")),
              ("cathar declip cubic", "cathar", ("declip", f"{thr:.6f}", "cubic"))]
    elif defect == "wow":
        c += [("no correction (worker)", "none", None),
              ("cathar dewow", "cathar", ("dewow",))]
    elif defect == "azimuth":
        c += [("no correction (worker)", "none", None),
              ("cathar azimuth correlation", "cathar", ("azimuth", 5, "corr")),
              ("cathar azimuth GCC-PHAT", "cathar", ("azimuth", 5, "gcc"))]
    elif defect in ("dropzero", "dropdown"):
        c += [("no repair (worker)", "none", None),
              ("cathar inpaint_auto 50 ms", "cathar", ("inpaint", 50))]
    elif defect == "crackle":
        c += [("no repair", "none", None),
              ("adeclick t=2 (worker default)", "ff", "adeclick=t=2"),
              ("cathar decrackle 5", "cathar", ("decrackle", 5)),
              ("cathar decrackle 8", "cathar", ("decrackle", 8))]
    elif defect == "all":
        c += [("worker chain (declip, declick, rumble, hum, afftdn)", "ff",
               WORKER_CHAIN_PRE + HUM_NOTCHES + "," + worker_afftdn(src, 12)),
              ("cathar vhs_restore (defaults)", "cathar", ("vhs",))]
    return c


def render(label, kind, payload, inp, tag):
    out = os.path.join(OUT, f"{tag}.wav")
    if kind == "none":
        return read_wav(inp), 0.0
    if kind == "ff":
        dt, _ = run_child(ffmpeg_filter(inp, out, payload))
    elif kind == "cathar":
        dt, _ = run_child(cathar_cmd(inp, out, *payload))
    elif kind == "dfn":
        d = os.path.join(OUT, tag + "_dfn")
        os.makedirs(d, exist_ok=True)
        dt, _ = run_child([DEEP_FILTER, "-D", "-a", str(payload), "-o", d, inp])
        out = os.path.join(d, os.path.basename(inp))
    return read_wav(out), dt


def inst_freq_dev(x, f0=1000.0):
    """Std (Hz) of the instantaneous frequency of the band f0±150 Hz, middle
    80 % of the file (the analytic signal by FFT)."""
    m = x.mean(axis=1).astype(np.float64)
    n = len(m)
    spec = np.fft.fft(m)
    freqs = np.fft.fftfreq(n, 1 / RATE)
    spec[(freqs < f0 - 150) | (freqs > f0 + 150)] = 0
    a = np.fft.ifft(spec)
    ph = np.unwrap(np.angle(a))
    f = np.diff(ph) * RATE / (2 * np.pi)
    k = n // 10
    f = f[k:-k]
    # 10 ms moving average: the 6 Hz flutter survives, sample noise doesn't.
    w = RATE // 100
    f = np.convolve(f, np.ones(w) / w, mode="valid")
    return float(f.std())


def lr_lag(x):
    """Sub-sample lag (samples, + = right late) between the channels, GCC-PHAT."""
    l, r = x[:, 0].astype(np.float64), x[:, 1].astype(np.float64)
    n = 1 << int(np.ceil(np.log2(2 * len(l))))
    cross = np.fft.rfft(r, n) * np.conj(np.fft.rfft(l, n))
    cc = np.fft.irfft(cross / (np.abs(cross) + 1e-12), n)
    cc = np.r_[cc[-240:], cc[:241]]
    i = int(np.argmax(cc))
    y0, y1, y2 = cc[i - 1], cc[i], cc[(i + 1) % len(cc)]
    frac = 0.5 * (y0 - y2) / (y0 - 2 * y1 + y2 + 1e-20)
    return float(i - 240 + frac)


def low_band_dev(ref, y):
    """ventura8's "low band moved": mean |dB| between out and ref spectra,
    40-400 Hz, in the loud frames, leaving out ±3 % around each 50 Hz
    harmonic (the hum itself is hum_residual)."""
    from common import band_spectra, frame_levels
    lr = frame_levels(ref)
    fr = np.nonzero(lr >= np.percentile(lr, 70))[0][::3]
    f = np.fft.rfftfreq(2048, 1 / RATE)
    sel = (f >= 40) & (f <= 400)
    for k in range(1, 9):
        sel &= np.abs(f - 50 * k) > 50 * k * 0.03 + 12
    return float(np.abs(band_spectra(y, fr)[:, sel] - band_spectra(ref, fr)[:, sel]).mean())


def mask_from(spans, n, pad=0):
    m = np.zeros(n, bool)
    for s, ln in spans:
        m[max(0, s - pad):s + ln + pad] = True
    return m


def measure(defect, ref, src, out, meta):
    lag, y = align(ref, out)
    _, ys = align(ref, src)
    r = {"lag": lag, "length": int(len(out) - len(src)),
         "sdr": round(si_sdr(ref, y), 2), "sdr_in": round(si_sdr(ref, ys), 2)}
    if defect in ("hiss", "all"):
        rem, dev = two_sided(ref, src, y)
        r["noise_removed_db"], r["programme_dev_db"] = round(rem, 2), round(dev, 2)
    if defect in ("hum", "humwander", "all"):
        width = 0.012 if defect != "hum" else 0.0
        res = lambda z: 10 * np.log10(sum(10 ** (tone_level_db(z - ref, 50 * k, width) / 10)
                                          for k in range(1, 9)) + 1e-20)
        r["hum_residual_db"] = round(float(res(y)), 2)
        r["hum_in_db"] = round(float(res(ys)), 2)
        r["low_band_dev_db"] = round(low_band_dev(ref, y), 2)
        r["low_band_dev_in_db"] = round(low_band_dev(ref, ys), 2)
    if defect in ("clicks", "ticks"):
        m = mask_from([[p, 48] for p in meta[defect]], len(ref), pad=48)
        r["sdr_at_clicks"] = round(si_sdr(ref, y, m), 2)
        r["sdr_at_clicks_in"] = round(si_sdr(ref, ys, m), 2)
    if defect == "clip":
        m = np.abs(src.mean(axis=1)) >= meta["clip_threshold"] * 0.999
        m = np.convolve(m, np.ones(9), mode="same") > 0
        r["sdr_clipped"] = round(si_sdr(ref, y, m), 2)
        r["sdr_clipped_in"] = round(si_sdr(ref, ys, m), 2)
        r["clipped_share"] = round(float(m.mean()), 4)
    if defect == "wow" and meta.get("_tone"):
        r["pitch_dev_hz"] = round(inst_freq_dev(out), 3)
        r["pitch_dev_in_hz"] = round(inst_freq_dev(src), 3)
        r["pitch_dev_ref_hz"] = round(inst_freq_dev(ref), 3)
    if defect == "azimuth":
        r["lr_lag"] = round(lr_lag(out), 2)
        r["lr_lag_in"] = round(lr_lag(src), 2)
        r["lr_lag_ref"] = round(lr_lag(ref), 2)
        # The mono sum's top octave against the reference's (comb loss).
        hf = lambda z: tone_level_db(z, 12000, 0.33)
        r["mono_8_16k_loss_db"] = round(hf(ref) - hf(y), 2)
        r["mono_8_16k_loss_in_db"] = round(hf(ref) - hf(ys), 2)
    if defect in ("dropzero", "dropdown"):
        m = mask_from(meta["dropouts"], len(ref))
        r["sdr_in_gaps"] = round(si_sdr(ref, y, m), 2)
        r["sdr_in_gaps_in"] = round(si_sdr(ref, ys, m), 2)
    return r


DEFECTS = ["hiss", "hum", "humwander", "clicks", "ticks", "clip", "wow", "azimuth",
           "dropzero", "dropdown", "crackle", "all"]
REFS = {"clip": "clipref", "all": "allref"}

results = []
for prog in PROGS + ["puretone"]:
    META_PROG = META[prog]
    for defect in (DEFECTS if prog != "puretone" else ["wow"]):
        refname = REFS.get(defect, "ref")
        ref = read_wav(os.path.join(FX, f"{prog}_{refname}.wav"))
        inp = os.path.join(FX, f"{prog}_{defect}.wav")
        src = read_wav(inp)
        for label, kind, payload in candidates(defect, src):
            tag = f"{prog}_{defect}_" + "".join(ch if ch.isalnum() else "_" for ch in label)
            out, dt = render(label, kind, payload, inp, tag)
            row = {"programme": prog, "defect": defect, "candidate": label, "kind": kind,
                   "secs": round(dt, 3)}
            META_PROG["_tone"] = prog in ("tone", "puretone")
            row.update(measure(defect, ref, src, out, META_PROG))
            if kind != "none":
                cref = os.path.join(FX, f"{prog}_{refname}.wav")
                if kind == "ff" and "afftdn" in payload:
                    # The worker measures the floor on the input it is given.
                    payload = payload.split("afftdn")[0] + worker_afftdn(ref, 12 if "nr=12" in payload else 24)
                cout, _ = render(label, kind, payload, cref, tag + "_clean")
                _, cy = align(ref, cout)
                row["clean_sdr"] = round(si_sdr(ref, cy), 2)
            results.append(row)
            print(json.dumps(row))
            sys.stdout.flush()

save("quality.json", results)
