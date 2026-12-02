"""Task #151: Audio Restoration's stereo alignment, measured (data/results.json).

Environment (run.sh sets them):
  FFMPEG   the deps bundle's ffmpeg
  WORKER   the worker binary (vapourbox-worker), built from this tree
  WORK     scratch directory
  REPO     repository root

Every lag here is the worker's own: its `--audio-plan` (the measurement and
the decision exactly as a job makes them) and its encode (the stage). The
fixtures are one mono programme on both channels, the right channel delayed
by a whole number of samples at 10x the rate and resampled down, so a delay
of k samples there is k/10 samples at the output rate.

  A. Detection: four programmes x six skews x two rates, and a left-late skew.
  B. What it does to stereo that is not one recording twice: independent
     channels, a simulated spaced pair (direct paths 1.2 ms and 4 ms apart,
     with reflections), and small_clip.mp4's own stereo music.
  C. The delay kernel's response beside linear interpolation (what cathar's
     shift_fractional does).
  D. Rendered: the lag left, the mono sum's 8-16 kHz loss, and the right
     channel's SI-SDR against the left, for the worker's stage and for a
     linear-interpolation shift by the same lag.
  E. Tape-like sound: the 0.3 ms fixtures band-limited (4 and 8 kHz) with
     independent hiss in each channel (-50, -40, -30 dBFS), measured by the
     worker (coherence weight) and, per block in NumPy, by cathar's PHAT
     weight, which the worker first used.
  F. Part A's tone again with independent hiss in each channel (-90, -70,
     -50 dBFS): the noise-free tone in A is perfectly periodic, so every bin
     reads as coherent; any hiss at all makes it refused.

PARTS=f (say) runs only the named parts and keeps the others' results.
"""
import json
import os
import subprocess
import uuid

import numpy as np

FFMPEG = os.environ["FFMPEG"]
WORKER = os.environ["WORKER"]
WORK = os.environ["WORK"]
REPO = os.environ["REPO"]
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
os.makedirs(DATA, exist_ok=True)
D = os.path.join(WORK, "t151")
os.makedirs(D, exist_ok=True)
CLIP = os.path.join(REPO, "Tests", "TestResources", "small_clip.mp4")
SECONDS = 30

# The worker's kernel (stereo_align.rs): HALF_TAPS, KAISER_BETA.
HALF_TAPS = 64
BETA = 9.0


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, check=True, **kw)


def ffmpeg(*args):
    run([FFMPEG, "-hide_banner", "-nostdin", "-v", "error", "-y", *args])


def decode(path, rate, channels=1, ss=None, t=None, af=None):
    cmd = [FFMPEG, "-hide_banner", "-nostdin", "-v", "error"]
    if ss is not None:
        cmd += ["-ss", str(ss)]
    if t is not None:
        cmd += ["-t", str(t)]
    cmd += ["-i", path, "-map", "0:a:0"]
    if af:
        cmd += ["-af", af]
    cmd += ["-ac", str(channels), "-ar", str(rate), "-f", "f32le", "-"]
    raw = run(cmd).stdout
    return np.frombuffer(raw, dtype=np.float32).reshape(-1, channels).copy()


# ---------------------------------------------------------------- programmes

def programme(name, rate):
    """One mono programme, SECONDS long, at `rate`."""
    if name == "speech":
        # small_clip.mp4 holds speech only from about 5 to 19 s: 14 s.
        return decode(CLIP, rate, ss=5, t=14)[:, 0]
    if name == "music":
        return decode(CLIP, rate, ss=30, t=SECONDS)[:, 0]
    n = SECONDS * rate
    if name == "noise":
        rng = np.random.default_rng(7)
        w = rng.standard_normal(n)
        # Pink: 1/f in power.
        spec = np.fft.rfft(w)
        f = np.arange(len(spec))
        spec[1:] /= np.sqrt(f[1:])
        spec[0] = 0
        x = np.fft.irfft(spec, n)
        return (0.1 * x / np.sqrt(np.mean(x * x))).astype(np.float32)
    if name == "tone":
        t = np.arange(n) / rate
        return (0.25 * np.sin(2 * np.pi * 1000 * t)).astype(np.float32)
    raise ValueError(name)


def mkv(path, stereo, rate):
    """A small picture and `stereo` (n x 2 float) as 24-bit FLAC."""
    raw = path + ".f32"
    np.asarray(stereo, dtype="<f4").tofile(raw)
    secs = len(stereo) / rate
    ffmpeg("-f", "lavfi", "-i", f"testsrc2=s=160x120:r=25:d={secs}",
           "-f", "f32le", "-ar", str(rate), "-ch_layout", "stereo", "-i", raw,
           "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
           "-c:a", "flac", "-sample_fmt", "s32", "-t", f"{secs}", path)
    os.remove(raw)
    return path


def skewed(name, rate, late10):
    """`name` on both channels, the right `late10` samples late at 10x the
    rate (negative: the left late), made at 10x and resampled down."""
    path = os.path.join(D, f"{name}_{rate}_{late10}.mkv")
    if os.path.exists(path):
        return path
    hi = programme(name, rate * 10) if name in ("noise", "tone") else decode(
        CLIP, rate * 10, ss=5 if name == "speech" else 30, t=14 if name == "speech" else SECONDS)[:, 0]
    k = abs(late10)
    a = np.concatenate([hi, np.zeros(k, np.float32)])
    b = np.concatenate([np.zeros(k, np.float32), hi])
    left, right = (a, b) if late10 >= 0 else (b, a)
    raw = path + ".hi.f32"
    np.stack([left, right], axis=1).astype("<f4").tofile(raw)
    lo = path + ".lo.f32"
    ffmpeg("-f", "f32le", "-ar", str(rate * 10), "-ch_layout", "stereo", "-i", raw,
           "-ar", str(rate), "-f", "f32le", lo)
    x = np.fromfile(lo, dtype="<f4").reshape(-1, 2)
    os.remove(raw)
    os.remove(lo)
    return mkv(path, x[: len(hi) // 10], rate)


def job(path, audio, out=None):
    j = {
        "id": str(uuid.uuid4()),
        "inputPath": path,
        "outputPath": out or os.path.join(D, "out.mkv"),
        "qtgmcParameters": {"enabled": False},
        "processingPipeline": {"deinterlace": {"enabled": False}, "audio": {"enabled": True, **audio}},
        "encodingSettings": {"container": "mkv", "codec": "libx264", "encoderPreset": "ultrafast"},
        "inputFrameRate": 25.0, "inputWidth": 160, "inputHeight": 120, "inputPixelFormat": "yuv420p",
    }
    cfg = os.path.join(D, f"job_{j['id']}.json")
    with open(cfg, "w") as f:
        json.dump(j, f)
    return cfg


def plan(path, audio=None):
    cfg = job(path, {"stereoAlign": True, **(audio or {})})
    r = run([WORKER, "--audio-plan", "--config", cfg], text=True)
    os.remove(cfg)
    p = json.loads(r.stdout.strip().splitlines()[-1])
    lags = coherent = None
    for line in r.stderr.splitlines():
        if "block lags" in line:
            msg = json.loads(line)["message"].split("(samples) ")[1]
            a, b = msg.split(" coherent Hz ")
            lags, coherent = json.loads(a), json.loads(b)
    note = next((n for n in p.get("notes", []) if n.startswith("Stereo alignment")), None)
    a = p.get("stereoAlign")
    return {"applied": a["rightAdvanceSamples"] if a else None, "note": note, "blocks": lags, "coherent_hz": coherent}


def encode(path, audio):
    out = path.replace(".mkv", "_out.mkv")
    cfg = job(path, audio, out)
    run([WORKER, "--config", cfg])
    os.remove(cfg)
    return out


# ---------------------------------------------------------------- measures

def phat_lag(l, r, rate, up=64):
    """The right channel's lag behind the left (samples), GCC-PHAT, peak
    found on a 64x zero-padded spectrum: independent of the worker's code."""
    n = 1 << int(np.ceil(np.log2(2 * len(l))))
    X = np.fft.rfft(l, n)
    Y = np.fft.rfft(r, n)
    c = Y * np.conj(X)
    c /= np.abs(c) + 1e-20
    # 100 Hz to 12 kHz only: the fixtures' top band is resampler and
    # quantisation noise, partly identical in the two channels (lag 0).
    f = np.arange(len(c)) / n
    c[(f < 100 / rate) | (f > 12000 / rate)] = 0
    cc = np.fft.irfft(c, n * up)
    m = 400 * up
    w = np.concatenate([cc[-m:], cc[: m + 1]])
    return (np.argmax(w) - m) / up


def band_db(x, rate, lo=8000, hi=16000):
    s = np.abs(np.fft.rfft(x * np.hanning(len(x)))) ** 2
    f = np.fft.rfftfreq(len(x), 1 / rate)
    return 10 * np.log10(np.sum(s[(f >= lo) & (f < hi)]) + 1e-30)


def mono_loss(x, rate):
    """How much quieter the mono sum's 8-16 kHz band is than the left's."""
    return band_db(x[:, 0], rate) - band_db(0.5 * (x[:, 0] + x[:, 1]), rate)


def si_sdr(ref, est):
    a = np.dot(est, ref) / np.dot(ref, ref)
    e = est - a * ref
    return 10 * np.log10(np.dot(a * ref, a * ref) / np.dot(e, e))


def linear_shift(x, lag):
    """cathar's shift_fractional: x read at i + lag, linear interpolation."""
    i = np.arange(len(x)) + lag
    j = np.floor(i).astype(int)
    f = i - j
    xp = np.concatenate([x, [0.0, 0.0]])
    jj = np.clip(j, 0, len(x))
    a = np.where((j >= 0) & (j < len(x)), xp[jj], 0.0)
    b = np.where((j + 1 >= 0) & (j + 1 < len(x)), xp[np.clip(j + 1, 0, len(x))], 0.0)
    return a * (1 - f) + b * f


def kernel(frac):
    t = np.arange(-HALF_TAPS + 1, HALF_TAPS + 1) - frac
    r = np.clip(t / HALF_TAPS, -1, 1)
    k = np.sinc(t) * np.i0(BETA * np.sqrt(1 - r * r)) / np.i0(BETA)
    return t, k / k.sum()


def response_db(taps, coeffs, freqs, rate):
    w = 2 * np.pi * np.asarray(freqs)[:, None] / rate
    h = np.sum(coeffs[None, :] * np.exp(-1j * w * taps[None, :]), axis=1)
    return 20 * np.log10(np.abs(h))


# ---------------------------------------------------------------- A

def part_a():
    rows = []
    for rate in (48000, 44100):
        for name in ("speech", "music", "noise", "tone"):
            for ms in (0, 0.05, 0.1, 0.3, 1.0, 2.5):
                late10 = round(ms * rate * 10 / 1000)
                p = plan(skewed(name, rate, late10))
                rows.append({"rate": rate, "programme": name, "ms": ms, "true": late10 / 10, **p})
                print("A", rate, name, ms, late10 / 10, p["applied"], p["note"], flush=True)
    for name in ("speech", "music"):
        late10 = -round(0.3 * 48000 * 10 / 1000)
        p = plan(skewed(name, 48000, late10))
        rows.append({"rate": 48000, "programme": name, "ms": -0.3, "true": late10 / 10, **p})
        print("A", name, -0.3, p["applied"], p["note"], flush=True)
    return rows


# ---------------------------------------------------------------- B

def part_b():
    rate = 48000
    rows = []
    noise = programme("noise", rate)
    rng = np.random.default_rng(11)
    other = rng.standard_normal(len(noise)).astype(np.float32)
    other = np.fft.irfft(np.fft.rfft(other) * np.r_[0, 1 / np.sqrt(np.arange(1, len(noise) // 2 + 1))], len(noise))
    other = (0.1 * other / np.sqrt(np.mean(other ** 2))).astype(np.float32)
    path = mkv(os.path.join(D, "independent.mkv"), np.stack([noise, other], 1), rate)
    rows.append({"case": "independent pink noise", **plan(path)})

    music = programme("music", rate).astype(np.float64)

    def delayed(x, ms, gain):
        k = int(round(ms * rate / 1000))
        return gain * np.concatenate([np.zeros(k), x[: len(x) - k]])

    for gap in (1.2, 4.0):
        # Two microphones: the source reaches the right one `gap` ms later
        # and quieter, and each hears two wall reflections of its own.
        left = music + delayed(music, 7.0, 0.35) + delayed(music, 13.0, 0.2)
        right = delayed(music, gap, 0.8) + delayed(music, 9.5, 0.35) + delayed(music, 17.0, 0.2)
        x = np.stack([left, right], 1)
        x = 0.5 * x / np.max(np.abs(x))
        path = mkv(os.path.join(D, f"spaced_{gap}.mkv"), x, rate)
        rows.append({"case": f"spaced pair, direct paths {gap} ms apart", "gap_samples": gap * rate / 1000, **plan(path)})

    rows.append({"case": "small_clip.mp4 as it is (its own stereo)", **plan(CLIP)})
    for r in rows:
        print("B", r["case"], r["applied"], r["note"], flush=True)
    return rows


# ---------------------------------------------------------------- C

def part_c():
    out = {}
    for rate in (48000, 44100):
        freqs = np.arange(0, 20001, 100)
        t, k = kernel(0.5)
        lin = response_db(np.array([0.0, 1.0]) - 0.5, np.array([0.5, 0.5]), freqs, rate)
        ours = response_db(t, k, freqs, rate)
        worst = 0.0
        for frac in (0.1, 0.25, 0.5, 0.75, 0.9):
            tt, kk = kernel(frac)
            worst = max(worst, float(np.max(np.abs(response_db(tt, kk, freqs, rate)))))
        out[str(rate)] = {
            "freqs": freqs.tolist(), "ours_half": ours.tolist(), "linear_half": lin.tolist(),
            "ours_worst_any_frac_db": worst,
            "linear_half_at": {str(f): float(lin[freqs == f][0]) for f in (5000, 10000, 15000, 20000)},
        }
        print("C", rate, worst, out[str(rate)]["linear_half_at"], flush=True)
    return out


# ---------------------------------------------------------------- D

def part_d():
    rows = []
    for rate in (48000, 44100):
        for name in ("music", "speech"):
            for ms in (0.1, 0.3, 1.0):
                late10 = round(ms * rate * 10 / 1000)
                src = skewed(name, rate, late10)
                out = encode(src, {"stereoAlign": True})
                x = decode(src, rate, channels=2)
                y = decode(out, rate, channels=2)
                trim = slice(rate, len(x) - rate)
                lag = plan(src)["applied"]
                lin = np.stack([x[:, 0], linear_shift(x[:, 1].astype(np.float64), lag)], 1)
                r = {
                    "rate": rate, "programme": name, "ms": ms, "true": late10 / 10, "applied": lag,
                    "length_same": len(x) == len(y),
                    "left_identical": bool(np.array_equal(x[:, 0], y[:, 0])),
                    "lag_before": phat_lag(x[trim, 0], x[trim, 1], rate),
                    "lag_after": phat_lag(y[trim, 0], y[trim, 1], rate),
                    "loss_before": mono_loss(x[trim], rate),
                    "loss_after": mono_loss(y[trim], rate),
                    "loss_linear": mono_loss(lin[trim], rate),
                    "sdr_before": si_sdr(x[trim, 0].astype(np.float64), x[trim, 1].astype(np.float64)),
                    "sdr_after": si_sdr(y[trim, 0].astype(np.float64), y[trim, 1].astype(np.float64)),
                    "sdr_linear": si_sdr(lin[trim, 0].astype(np.float64), lin[trim, 1]),
                }
                rows.append(r)
                print("D", {k: (round(v, 3) if isinstance(v, float) else v) for k, v in r.items()}, flush=True)
    return rows


# ---------------------------------------------------------------- E

def phat_blocks(x, rate, block=1 << 16):
    """cathar's GCC-PHAT per block (Hann, 2^17 FFT, unit weights), its peak
    found to 1/16 sample: the estimator the worker replaced."""
    out = []
    for s in range(0, len(x) - block + 1, block):
        l, r = x[s:s + block, 0], x[s:s + block, 1]
        w = np.hanning(block)
        n = 1 << 17
        g = np.fft.rfft(r * w, n) * np.conj(np.fft.rfft(l * w, n))
        g /= np.abs(g) + 1e-20
        cc = np.fft.irfft(g, n * 16)
        m = int(3e-3 * rate) * 16
        win = np.concatenate([cc[-m:], cc[: m + 1]])
        out.append((np.argmax(win) - m) / 16)
    return out


def agreement(lags, tol=0.25):
    lags = np.asarray(lags, dtype=float)
    med = float(np.median(lags))
    return med, float(np.mean(np.abs(lags - med) <= tol))


def part_e():
    rows = []
    rate = 48000
    for name in ("music", "speech"):
        late10 = round(0.3 * rate * 10 / 1000)
        x = decode(skewed(name, rate, late10), rate, channels=2).astype(np.float64)
        level = 10 * np.log10(np.mean(x[:, 0] ** 2))
        for lp in (8000, 4000):
            for hiss in (-50, -40, -30):
                y = x.copy()
                spec = np.fft.rfft(y, axis=0)
                spec[np.fft.rfftfreq(len(y), 1 / rate) > lp] = 0
                y = np.fft.irfft(spec, len(y), axis=0)
                rng = np.random.default_rng(3)
                y += 10 ** (hiss / 20) * rng.standard_normal(y.shape)
                path = mkv(os.path.join(D, f"tape_{name}_{lp}_{-hiss}.mkv"), y, rate)
                p = plan(path)
                med, agree = agreement(phat_blocks(y, rate))
                row = {"programme": name, "level_db": level, "lowpass": lp, "hiss_db": hiss, "true": late10 / 10,
                       **p, "phat_median": med, "phat_agree": agree}
                if p["blocks"]:
                    row["worker_median"], row["worker_agree"] = agreement(p["blocks"])
                rows.append(row)
                print("E", name, lp, hiss, p["applied"], round(med, 2), round(agree, 2), p["note"][:60], flush=True)
    return rows


def part_f():
    rows = []
    rate = 48000
    for ms in (0.05, 0.3, 2.5):
        late10 = round(ms * rate * 10 / 1000)
        x = decode(skewed("tone", rate, late10), rate, channels=2).astype(np.float64)
        for hiss in (-90, -70, -50):
            y = x + 10 ** (hiss / 20) * np.random.default_rng(3).standard_normal(x.shape)
            p = plan(mkv(os.path.join(D, f"tonehiss_{late10}_{-hiss}.mkv"), y, rate))
            rows.append({"ms": ms, "true": late10 / 10, "hiss_db": hiss, **p})
            print("F", ms, hiss, p["applied"], p["note"][:80], flush=True)
    return rows


PART_FNS = {"a": part_a, "b": part_b, "c": part_c, "d": part_d, "e": part_e, "f": part_f}

if __name__ == "__main__":
    out = os.path.join(DATA, "results.json")
    want = os.environ.get("PARTS", "".join(PART_FNS))
    results = json.load(open(out)) if os.path.exists(out) and want != "".join(PART_FNS) else {}
    for k in want:
        results[k] = PART_FNS[k]()
    with open(out, "w") as f:
        json.dump(results, f, indent=1)
