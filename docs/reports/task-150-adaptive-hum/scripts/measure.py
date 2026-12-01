"""Task #150: the worker's tracking hum stage, measured (data/results.json).

Environment (run.sh sets them):
  FFMPEG        the deps bundle's ffmpeg
  HUM_PROBE     scripts/hum_probe, built (the worker's own stage)
  CATHAR_PROBE  the #164 report's cathar_probe, built (cathar 0.8.0 itself)
  WORK          scratch directory
  REPO          repository root

Four questions:
  A. Does the worker's stage give cathar's whole-file result? (#164's 14 s
     programmes, steady and wandering hum, and clean.)
  B. Does deciding on the whole track close #164's chunking gap? (3 minutes
     of each programme, wandering hum: cathar whole, cathar in 30 s chunks,
     the worker's stage in its 60 s blocks.)
  C. The real capture the user chose, Tests/TestResources/interlaced_test.avi:
     as it is (what is decided, what changes), and with #164's hum added
     (the clip as it is is the reference).
  D. Memory and speed of the stage on 10 and 60 minutes of stereo.
"""
import json
import os
import subprocess
import sys
import time

import numpy as np

RATE = 48000
FFMPEG = os.environ["FFMPEG"]
HUM_PROBE = os.environ["HUM_PROBE"]
CATHAR = os.environ["CATHAR_PROBE"]
WORK = os.environ["WORK"]
REPO = os.environ["REPO"]
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
os.makedirs(DATA, exist_ok=True)
D = os.path.join(WORK, "t150")
os.makedirs(D, exist_ok=True)
CLIP = os.path.join(REPO, "Tests", "TestResources", "small_clip.mp4")
REAL = os.path.join(REPO, "Tests", "TestResources", "interlaced_test.avi")

# The worker's fixed notches, at 50 Hz (AudioPlan::new, HUM_Q = 8).
NOTCHES = ",".join(f"bandreject=f={50 * k}:width_type=q:w=8" for k in (1, 2, 3))
# small_clip.mp4's own mains hum, taken out of the references (#164 §2).
OWN_HUM = ",".join(f"bandreject=f={f}:width_type=q:w=30" for f in (50, 60, 100, 120, 150, 180))


# ---------------------------------------------------------------- I/O

def decode(path, channels=2, af=None, ss=None, t=None):
    cmd = [FFMPEG, "-hide_banner", "-nostdin", "-v", "error"]
    if ss is not None:
        cmd += ["-ss", str(ss)]
    if t is not None:
        cmd += ["-t", str(t)]
    cmd += ["-i", path]
    if af:
        cmd += ["-af", af]
    cmd += ["-ac", str(channels), "-ar", str(RATE), "-f", "f32le", "-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32).reshape(-1, channels).copy()


def write_raw(path, x):
    np.asarray(x, dtype="<f4").tofile(path)


def read_raw(path, ch):
    return np.fromfile(path, dtype="<f4").reshape(-1, ch)


def write_wav(path, x):
    """float32 WAV for cathar_probe."""
    x = np.asarray(x, dtype=np.float32)
    ch = x.shape[1]
    data = x.astype("<f4").tobytes()
    with open(path, "wb") as f:
        f.write(b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt ")
        f.write((16).to_bytes(4, "little") + (3).to_bytes(2, "little") + ch.to_bytes(2, "little"))
        f.write(RATE.to_bytes(4, "little") + (RATE * ch * 4).to_bytes(4, "little"))
        f.write((ch * 4).to_bytes(2, "little") + (32).to_bytes(2, "little"))
        f.write(b"data" + len(data).to_bytes(4, "little") + data)


def peak_rss(cmd):
    """(wall seconds, peak RSS MB, stdout) of one child, in a fresh Python."""
    code = (
        "import resource,subprocess,sys,json,time;t=time.perf_counter();"
        "o=subprocess.run(json.loads(sys.argv[1]),check=True,capture_output=True,text=True).stdout;"
        "r=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss;"
        "print(json.dumps([time.perf_counter()-t,r/1e6 if sys.platform=='darwin' else r/1e3,o]))"
    )
    out = subprocess.run([sys.executable, "-c", code, json.dumps(cmd)], capture_output=True, text=True, check=True)
    return json.loads(out.stdout)


# ---------------------------------------------------------------- the three removers

def worker(x, base=0):
    """The worker's stage (hum_probe): the decision JSON and the output."""
    i, o = os.path.join(D, "w_in.f32"), os.path.join(D, "w_out.f32")
    write_raw(i, x)
    out = subprocess.run([HUM_PROBE, i, o, str(x.shape[1]), str(RATE), str(base)],
                         capture_output=True, text=True, check=True).stdout
    return json.loads(out), read_raw(o, x.shape[1])


def cathar(x, base=0, chunk=None):
    i, o = os.path.join(D, "c_in.wav"), os.path.join(D, "c_out.wav")
    write_wav(i, x)
    cmd = [CATHAR, i, o]
    if chunk:
        cmd += ["--chunk", str(chunk), "--overlap", "1"]
    subprocess.run(cmd + ["dehum_adaptive", str(base), "8"], capture_output=True, check=True)
    return decode(o, channels=x.shape[1])


def notches(x):
    i = os.path.join(D, "n_in.wav")
    write_wav(i, x)
    return decode(i, channels=x.shape[1], af=NOTCHES)


# ---------------------------------------------------------------- metrics

def si_sdr(ref, est):
    r = ref.astype(np.float64).ravel()
    e = est.astype(np.float64).ravel()
    a = np.dot(e, r) / (np.dot(r, r) + 1e-20)
    t = a * r
    return float(10 * np.log10(np.dot(t, t) / (np.dot(e - t, e - t) + 1e-20)))


def tone_level_db(x, f, width):
    m = x.mean(axis=1).astype(np.float64)
    spec = np.abs(np.fft.rfft(m * np.hanning(len(m)))) ** 2
    freqs = np.fft.rfftfreq(len(m), 1 / RATE)
    sel = (freqs >= f * (1 - width) - 1.0) & (freqs <= f * (1 + width) + 1.0)
    norm = (np.hanning(len(m)) ** 2).sum() * len(m) / 2
    return float(10 * np.log10(spec[sel].sum() / norm + 1e-20))


def residual(y, ref, base=50):
    """Hum left at the 8 harmonics (dBFS), as #164 measured it."""
    return float(10 * np.log10(sum(10 ** (tone_level_db(y - ref, base * k, 0.012) / 10) for k in range(1, 9))))


def mean_spectrum(x, n=16384):
    """Welch mean power spectrum of the mono mix (cathar's frame and hop)."""
    m = x.mean(axis=1).astype(np.float64)
    w = np.hanning(n)
    frames = [np.abs(np.fft.rfft(m[s:s + n] * w)) ** 2 for s in range(0, len(m) - n + 1, n // 4)]
    return np.mean(frames, axis=0), RATE / n


def harmonic_excess(x, base=50):
    """Each harmonic's peak (±2 bins) over its neighbourhood (median of the
    bins 3–16 away), dB, from the mean spectrum: ventura8's kind of figure,
    which needs no clean reference."""
    p, hz = mean_spectrum(x)
    out = []
    for k in range(1, 9):
        b = int(round(base * k / hz))
        peak = p[b - 2:b + 3].max()
        nb = np.r_[p[b - 16:b - 2], p[b + 3:b + 17]]
        out.append(float(10 * np.log10(peak / np.median(nb))))
    return out


def programme_change(x, y):
    """Mean |dB| between output and input spectra, 300–3400 Hz, over 40 ms
    frames: how much the remover moved the programme (no reference needed)."""
    win = 2048
    m, n = x.mean(axis=1), y.mean(axis=1)
    freqs = np.fft.rfftfreq(win, 1 / RATE)
    band = (freqs >= 300) & (freqs <= 3400)
    h = np.hanning(win)
    d = []
    for s in range(0, len(m) - win, win):
        a = 20 * np.log10(np.abs(np.fft.rfft(m[s:s + win] * h))[band] + 1e-9)
        b = 20 * np.log10(np.abs(np.fft.rfft(n[s:s + win] * h))[band] + 1e-9)
        d.append(np.abs(a - b).mean())
    return float(np.mean(d))


# ---------------------------------------------------------------- fixtures

def at_level(x, db):
    r = 20 * np.log10(np.sqrt((x.astype(np.float64) ** 2).mean()) + 1e-20)
    return (x * 10 ** ((db - r) / 20)).astype(np.float32)


def hum(n, base, rng, wander):
    """#164's hum: 8 harmonics, -35 dBFS fundamental, optionally wandering."""
    t = np.arange(n) / RATE
    speed = 1 + wander * np.sin(2 * np.pi * 0.3 * t + 0.4)
    phase = 2 * np.pi * base * np.cumsum(speed) / RATE
    amps = {1: -35, 2: -45, 3: -40, 4: -52, 5: -46, 6: -58, 7: -50, 8: -62}
    h = sum(10 ** (a / 20) * np.sqrt(2) * np.sin(k * phase + rng.uniform(0, 6.28)) for k, a in amps.items())
    return np.stack([h, h * 0.9], axis=1).astype(np.float32)


def programmes(secs=14):
    n = secs * RATE
    speech = at_level(decode(CLIP, ss=5, t=14, af=OWN_HUM)[:14 * RATE], -23)
    music = at_level(decode(CLIP, ss=40, t=14, af=OWN_HUM)[:14 * RATE], -23)
    t = np.arange(14 * RATE) / RATE
    sine = (10 ** (-20 / 20) * np.sqrt(2) * np.sin(2 * np.pi * 1000 * t)).astype(np.float32)
    tone = (sine[:, None] + at_level(music, -35)).astype(np.float32)
    out = {"speech": speech, "music": music, "tone": tone}
    if secs != 14:
        out = {k: np.tile(v, (-(-n // len(v)), 1))[:n] for k, v in out.items() if k != "tone"}
    return out


# ---------------------------------------------------------------- A, B, C, D

def part_a():
    rng = np.random.default_rng(150)
    rows = []
    for prog, ref in programmes().items():
        n = len(ref)
        cases = {"clean": ref}
        cases["steady"] = (ref + hum(n, 50, rng, 0.0)).astype(np.float32)
        cases["wandering"] = (ref + hum(n, 50, rng, 0.005)).astype(np.float32)
        for case, src in cases.items():
            dec, w = worker(src)
            c = cathar(src)
            nt = notches(src)
            row = {"programme": prog, "case": case, "sdr_in": si_sdr(ref, src),
                   "maxdiff": float(np.abs(w - c).max()),
                   "decision": dec["describe"]}
            for name, y in (("worker", w), ("cathar", c), ("notches", nt)):
                row[f"sdr_{name}"] = si_sdr(ref, y)
                row[f"res_{name}"] = residual(y, ref) if case != "clean" else None
            row["clean_identical_worker"] = bool(case == "clean" and np.array_equal(w, src))
            row["clean_identical_cathar"] = bool(case == "clean" and np.array_equal(c, src))
            rows.append(row)
            print(prog, case, {k: v for k, v in row.items() if k not in ("decision",)}, flush=True)
    return rows


def part_b():
    rng = np.random.default_rng(1640)
    rows = []
    for prog, ref in programmes(180).items():
        src = (ref + hum(len(ref), 50, rng, 0.005)).astype(np.float32)
        whole = cathar(src)
        for label, y in (
            ("cathar, whole file", whole),
            ("cathar, 30 s chunks", cathar(src, chunk=30)),
            ("worker stage (60 s blocks, decided on the whole)", worker(src)[1]),
        ):
            rows.append({"programme": prog, "variant": label, "sdr_in": si_sdr(ref, src),
                         "sdr": si_sdr(ref, y), "res": residual(y, ref), "res_in": residual(src, ref),
                         "maxdiff_vs_whole": float(np.abs(y - whole).max())})
            print(rows[-1], flush=True)
    return rows


def part_c():
    real = decode(REAL)
    out = {"seconds": len(real) / RATE, "rms_db": float(20 * np.log10(np.sqrt((real ** 2).mean()) + 1e-12))}
    dec, w = worker(real)
    nt = notches(real)
    out["decision"] = dec
    out["identical_worker"] = bool(np.array_equal(w, real))
    out["identical_cathar"] = bool(np.array_equal(cathar(real), real))
    out["excess_in_50"] = harmonic_excess(real, 50)
    out["excess_in_60"] = harmonic_excess(real, 60)
    out["excess_notches"] = harmonic_excess(nt, 50)
    out["excess_worker"] = harmonic_excess(w, 50)
    out["change_notches"] = programme_change(real, nt)
    out["change_worker"] = programme_change(real, w)
    # The clip with #164's hum added; the clip as it is is the reference.
    rng = np.random.default_rng(1500)
    added = []
    for case, wander in (("steady", 0.0), ("wandering", 0.005)):
        src = (real + hum(len(real), 50, rng, wander)).astype(np.float32)
        dec2, w2 = worker(src)
        dec50, w50 = worker(src, base=50)
        c2 = cathar(src)
        nt2 = notches(src)
        added.append({
            "case": case, "decision": dec2["describe"], "decision_50": dec50["describe"],
            "sdr_in": si_sdr(real, src),
            "sdr_worker": si_sdr(real, w2), "sdr_worker_50": si_sdr(real, w50), "sdr_notches": si_sdr(real, nt2),
            "maxdiff_cathar": float(np.abs(w2 - c2).max()),
            "res_in": residual(src, real), "res_worker": residual(w2, real), "res_worker_50": residual(w50, real),
            "res_notches": residual(nt2, real), "excess_worker_50": harmonic_excess(w50),
            "excess_in": harmonic_excess(src), "excess_worker": harmonic_excess(w2),
            "excess_notches": harmonic_excess(nt2),
        })
        if case == "wandering":
            np.save(os.path.join(D, "real_hum.npy"), np.stack([src, w2, nt2]))
        print(added[-1], flush=True)
    out["added"] = added
    np.save(os.path.join(D, "real.npy"), np.stack([real, w, nt]))
    return out


def part_d():
    rng = np.random.default_rng(7)
    rows = []
    music = programmes()["music"]
    for minutes in (10, 60):
        n = minutes * 60 * RATE
        path = os.path.join(D, f"long_{minutes}.f32")
        with open(path, "wb") as f:  # written in pieces, so this script stays small too
            for s in range(0, n, 60 * RATE):
                m = min(60 * RATE, n - s)
                piece = np.tile(music, (-(-m // len(music)), 1))[:m] + hum(m, 50, rng, 0.005)
                piece.astype("<f4").tofile(f)
        o = os.path.join(D, f"long_{minutes}_out.f32")
        secs, rss, stdout = peak_rss([HUM_PROBE, path, o, "2", str(RATE), "0"])
        j = json.loads(stdout)
        row = {"minutes": minutes, "wall": secs, "rss_mb": rss, "x_rt": minutes * 60 / secs,
               "decide_s": j["decideSecs"], "cancel_s": j["cancelSecs"],
               "lines": sum(len(c["lines"]) for c in j["channels"])}
        if minutes == 10:
            # cathar 0.8.0 itself, whole file, on the same track (a WAV for its driver).
            wav, cw = os.path.join(D, "long_10.wav"), os.path.join(D, "long_10_cathar.wav")
            write_wav(wav, read_raw(path, 2))
            csecs, crss, _ = peak_rss([CATHAR, wav, cw, "dehum_adaptive", "0", "8"])
            row.update({"cathar_wall": csecs, "cathar_rss_mb": crss, "cathar_x_rt": minutes * 60 / csecs})
            os.remove(wav)
            os.remove(cw)
        rows.append(row)
        print(rows[-1], flush=True)
        os.remove(path)
        os.remove(o)
    return rows


if __name__ == "__main__":
    # `measure.py d` re-runs one part into the existing results; no argument runs them all.
    parts = sys.argv[1:] or ["a", "b", "c", "d"]
    path = os.path.join(DATA, "results.json")
    results = json.load(open(path)) if os.path.exists(path) and sys.argv[1:] else {}
    for name in parts:
        results[name] = {"a": part_a, "b": part_b, "c": part_c, "d": part_d}[name]()
    with open(path, "w") as f:
        json.dump(results, f, indent=1, sort_keys=True)
    print("wrote data/results.json")
