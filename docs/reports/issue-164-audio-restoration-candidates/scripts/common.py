"""Shared helpers for the issue #164 probes.

Environment (run.sh sets them):
  FFMPEG        the deps bundle's ffmpeg
  CATHAR_PROBE  the built cathar_probe binary (scripts/cathar_probe)
  DEEP_FILTER   deep-filter 0.5.6 (optional; its rows are skipped without it)
  WORK          scratch directory (fixtures, outputs)
  REPO          repository root (for Tests/TestResources)

Signals are float32 numpy arrays shaped (frames, channels) at 48 kHz.
Everything runs single-process and deterministic (fixed seeds), so a re-run
gives the same numbers on the same machine; times and memory are the machine's.
"""
import json
import os
import resource
import subprocess
import sys
import time
import wave

import numpy as np

RATE = 48000
FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
CATHAR = os.environ.get("CATHAR_PROBE")
DEEP_FILTER = os.environ.get("DEEP_FILTER")
WORK = os.environ.get("WORK")
REPO = os.environ.get("REPO")
if not WORK:
    sys.exit("set WORK to a scratch directory")
os.makedirs(WORK, exist_ok=True)
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
os.makedirs(DATA, exist_ok=True)


# ---------------------------------------------------------------- file I/O

def write_f32(path, x, rate=RATE):
    """Write a float32 WAV (WAVE_FORMAT_IEEE_FLOAT) with the stdlib only."""
    x = np.asarray(x, dtype=np.float32)
    if x.ndim == 1:
        x = x[:, None]
    ch = x.shape[1]
    data = x.astype("<f4").tobytes()
    with open(path, "wb") as f:
        f.write(b"RIFF")
        f.write((36 + len(data)).to_bytes(4, "little"))
        f.write(b"WAVEfmt ")
        f.write((16).to_bytes(4, "little"))
        f.write((3).to_bytes(2, "little"))  # IEEE float
        f.write(ch.to_bytes(2, "little"))
        f.write(rate.to_bytes(4, "little"))
        f.write((rate * ch * 4).to_bytes(4, "little"))
        f.write((ch * 4).to_bytes(2, "little"))
        f.write((32).to_bytes(2, "little"))
        f.write(b"data")
        f.write(len(data).to_bytes(4, "little"))
        f.write(data)


def decode(path, channels=2, af=None, rate=RATE, ss=None, t=None):
    """Decode anything ffmpeg reads to float32 (frames, channels)."""
    cmd = [FFMPEG, "-hide_banner", "-nostdin", "-v", "error"]
    if ss is not None:
        cmd += ["-ss", str(ss)]
    if t is not None:
        cmd += ["-t", str(t)]
    cmd += ["-i", path]
    if af:
        cmd += ["-af", af]
    cmd += ["-ac", str(channels), "-ar", str(rate), "-f", "f32le", "-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32).reshape(-1, channels).copy()


# ---------------------------------------------------------------- running

def _child_maxrss_mb():
    r = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    # macOS reports bytes, Linux kilobytes.
    return r / 1e6 if sys.platform == "darwin" else r / 1e3


def run_child(cmd):
    """Run cmd; return (wall seconds, stdout). Raises on failure."""
    t0 = time.perf_counter()
    r = subprocess.run(cmd, capture_output=True, text=True)
    dt = time.perf_counter() - t0
    if r.returncode != 0:
        raise RuntimeError(" ".join(cmd) + "\n" + r.stderr[-2000:])
    return dt, r.stdout


def peak_rss_mb(cmd):
    """Peak RSS of one child, measured in a fresh Python so earlier children
    don't hold the RUSAGE_CHILDREN maximum."""
    code = (
        "import resource,subprocess,sys,json;"
        "subprocess.run(json.loads(sys.argv[1]),check=True,capture_output=True);"
        "r=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss;"
        "print(r/1e6 if sys.platform=='darwin' else r/1e3)"
    )
    out = subprocess.run([sys.executable, "-c", code, json.dumps(cmd)],
                         capture_output=True, text=True, check=True).stdout
    return float(out.strip())


def ffmpeg_filter(inp, out, af):
    """The worker's render shape: float WAV in, one -af, float WAV out."""
    return [FFMPEG, "-hide_banner", "-nostdin", "-v", "error", "-y", "-i", inp,
            "-af", af, "-c:a", "pcm_f32le", out]


def cathar_cmd(inp, out, op, *args, chunk=None):
    cmd = [CATHAR, inp, out]
    if chunk:
        cmd += ["--chunk", str(chunk[0]), "--overlap", str(chunk[1])]
    return cmd + [op, *[str(a) for a in args]]


def read_wav(path):
    """Read the float WAVs this probe writes (and ffmpeg's pcm_f32le)."""
    return decode(path, channels=wav_channels(path))


def wav_channels(path):
    try:
        with wave.open(path) as w:
            return w.getnchannels()
    except wave.Error:  # float WAVs: read the header ourselves
        with open(path, "rb") as f:
            head = f.read(64)
        i = head.find(b"fmt ")
        return int.from_bytes(head[i + 10:i + 12], "little")


# ---------------------------------------------------------------- the worker's own choices

def noise_floor_db(mono, rate=RATE):
    """Twin of audio_restoration::noise_floor_db (quietest tenth of 50 ms
    windows, clamped to -80..-30)."""
    win = rate // 20
    n = len(mono) // win
    w = mono[: n * win].astype(np.float64).reshape(n, win)
    lv = np.sort(20 * np.log10(np.sqrt((w ** 2).mean(axis=1)) + 1e-12))
    return float(np.clip(lv[int(round((n - 1) * 0.10))], -80, -30))


def worker_afftdn(x, nr=12.0):
    """afftdn as AudioPlan builds it, with its 25 ms trimmed (rate/40)."""
    floor = noise_floor_db(x.mean(axis=1))
    return f"afftdn=nr={nr:g}:nf={floor:.0f},atrim=start_sample={RATE // 40},asetpts=N/SR/TB"


# ---------------------------------------------------------------- metrics

def align(ref, out, max_lag=2400):
    """Integer lag (samples, + = out late) maximising mono cross-correlation,
    and out shifted onto ref (zero-padded), same length as ref."""
    r = ref.mean(axis=1).astype(np.float64)
    o = out.mean(axis=1).astype(np.float64)
    n = 1 << int(np.ceil(np.log2(len(r) + len(o))))
    c = np.fft.irfft(np.fft.rfft(o, n) * np.conj(np.fft.rfft(r, n)), n)
    lags = np.r_[np.arange(0, max_lag + 1), np.arange(-max_lag, 0)]
    idx = np.r_[np.arange(0, max_lag + 1), n + np.arange(-max_lag, 0)]
    lag = int(lags[np.argmax(c[idx])])
    y = np.zeros_like(ref)
    if lag >= 0:
        m = min(len(ref), len(out) - lag)
        y[:m] = out[lag:lag + m]
    else:
        m = min(len(ref) + lag, len(out))
        y[-lag:-lag + m] = out[:m]
    return lag, y


def si_sdr(ref, est, mask=None):
    """Scale-invariant SDR in dB, over all channels (optionally a sample mask)."""
    r = ref.astype(np.float64).ravel()
    e = est.astype(np.float64).ravel()
    if mask is not None:
        m = np.repeat(mask, ref.shape[1]) if ref.ndim == 2 else mask
        r, e = r[m], e[m]
    a = np.dot(e, r) / (np.dot(r, r) + 1e-20)
    t = a * r
    return float(10 * np.log10(np.dot(t, t) / (np.dot(e - t, e - t) + 1e-20)))


def frame_levels(x, win=RATE // 50):
    m = x.mean(axis=1).astype(np.float64)
    n = len(m) // win
    return 10 * np.log10((m[: n * win].reshape(n, win) ** 2).mean(axis=1) + 1e-20)


def band_spectra(x, frames, win=2048):
    """Magnitude spectra (dB) of mono x at the start of each listed 20 ms frame."""
    m = x.mean(axis=1).astype(np.float64)
    hann = np.hanning(win)
    out = []
    for f in frames:
        s = f * (RATE // 50)
        seg = m[s:s + win]
        if len(seg) < win:
            continue
        out.append(20 * np.log10(np.abs(np.fft.rfft(seg * hann)) + 1e-9))
    return np.array(out)


def two_sided(ref, src, out):
    """ventura8's two figures, with a clean reference available:
    noise removed = level drop in the frames the reference marks quiet
    (bottom 20 %); programme deviation = mean |dB| of out vs ref spectra,
    300-3400 Hz, in the loud frames (top 30 %). Both after gain-matching out
    to ref on the loud frames. Never combined."""
    lr = frame_levels(ref)
    quiet = lr <= np.percentile(lr, 20)
    loud = lr >= np.percentile(lr, 70)
    win = RATE // 50
    def lvl(x, sel):
        m = x.mean(axis=1).astype(np.float64)
        n = len(sel)
        e = (m[: n * win].reshape(n, win) ** 2).mean(axis=1)
        return 10 * np.log10(e[sel].mean() + 1e-20)
    g = lvl(ref, loud) - lvl(out, loud)
    out_m = out * (10 ** (g / 20))
    gs = lvl(ref, loud) - lvl(src, loud)
    src_m = src * (10 ** (gs / 20))
    removed = lvl(src_m, quiet) - lvl(out_m, quiet)
    fr = np.nonzero(loud)[0][::3]
    freqs = np.fft.rfftfreq(2048, 1 / RATE)
    band = (freqs >= 300) & (freqs <= 3400)
    dev = np.abs(band_spectra(out_m, fr)[:, band] - band_spectra(ref, fr)[:, band]).mean()
    return float(removed), float(dev)


def tone_level_db(x, f, width=0.0):
    """Level (dBFS, mono) of the energy within f*(1±width) (or the bin at f)."""
    m = x.mean(axis=1).astype(np.float64)
    spec = np.abs(np.fft.rfft(m * np.hanning(len(m)))) ** 2
    freqs = np.fft.rfftfreq(len(m), 1 / RATE)
    lo, hi = f * (1 - width) - 1.0, f * (1 + width) + 1.0
    sel = (freqs >= lo) & (freqs <= hi)
    norm = (np.hanning(len(m)) ** 2).sum() * len(m) / 2
    return float(10 * np.log10(spec[sel].sum() / norm + 1e-20))


def save(name, obj):
    with open(os.path.join(DATA, name), "w") as f:
        json.dump(obj, f, indent=1, sort_keys=True)
    print(f"wrote data/{name}")
