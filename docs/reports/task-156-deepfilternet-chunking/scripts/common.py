"""Shared helpers for the task #156 scripts: fixtures, WAV I/O, running
deep-filter with its peak memory measured, and the chunked emulation.

Environment (set by run.sh):
  FFMPEG       ffmpeg binary (deps bundle)
  DEEP_FILTER  the deepfilternet add-on's program
  REPO         repository root (for Tests/TestResources/small_clip.mp4)
  WORK         scratch directory (fixtures and outputs; several GB)
"""
import json
import os
import struct
import subprocess
import sys
import time

import numpy as np

FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
DEEP_FILTER = os.environ.get("DEEP_FILTER", "deep-filter")
REPO = os.environ.get("REPO", ".")
WORK = os.environ.get("WORK", "/tmp/task156")
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
IMG = os.path.join(HERE, "..", "img")


def db(x):
    return 20 * np.log10(max(float(x), 1e-12))


# ---------------------------------------------------------------- WAV I/O

def write_wav_f32(path, rate, data):
    """data: (frames, channels) float32. Plain RIFF (< 4 GB)."""
    data = np.ascontiguousarray(data, dtype="<f4")
    ch = data.shape[1]
    n = data.nbytes
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 36 + n) + b"WAVE")
        f.write(b"fmt " + struct.pack("<IHHIIHH", 16, 3, ch, rate, rate * ch * 4, ch * 4, 32))
        f.write(b"data" + struct.pack("<I", n))
        f.write(data.tobytes())


class WavWriter:
    """Streaming float WAV writer (header patched on close)."""

    def __init__(self, path, rate, ch):
        self.f = open(path, "wb")
        self.rate, self.ch, self.n = rate, ch, 0
        self.f.write(b"\0" * 44)

    def write(self, data):
        b = np.ascontiguousarray(data, dtype="<f4").tobytes()
        self.f.write(b)
        self.n += len(b)

    def close(self):
        self.f.seek(0)
        ch, rate = self.ch, self.rate
        self.f.write(b"RIFF" + struct.pack("<I", 36 + self.n) + b"WAVE")
        self.f.write(b"fmt " + struct.pack("<IHHIIHH", 16, 3, ch, rate, rate * ch * 4, ch * 4, 32))
        self.f.write(b"data" + struct.pack("<I", self.n))
        self.f.close()


def read_wav(path):
    """(rate, (frames, ch) float32) for 16-bit int or 32-bit float PCM;
    s16 scaled by 1/32768 as ffmpeg does."""
    with open(path, "rb") as f:
        buf = f.read()
    assert buf[:4] == b"RIFF" and buf[8:12] == b"WAVE", path
    pos, fmt = 12, None
    while pos + 8 <= len(buf):
        cid, size = buf[pos:pos + 4], struct.unpack("<I", buf[pos + 4:pos + 8])[0]
        body = pos + 8
        if cid == b"fmt ":
            fmt = struct.unpack("<HHIIHH", buf[body:body + 16])
        elif cid == b"data":
            tag, ch, rate, _, _, bits = fmt
            raw = buf[body:body + size]
            if bits == 16:
                x = np.frombuffer(raw, "<i2").astype(np.float32) / 32768.0
            elif bits == 32 and tag in (3, 0xFFFE):
                x = np.frombuffer(raw, "<f4").astype(np.float32)
            else:
                raise ValueError(f"{path}: unsupported format {fmt}")
            return rate, x.reshape(-1, ch)
        pos = body + size + (size & 1)
    raise ValueError(f"{path}: no data chunk")


# ---------------------------------------------------------------- fixtures

_SPEECH = {}


def speech(rate):
    """small_clip.mp4's speech window (5-19 s), stereo float at `rate`,
    scaled to -24 dBFS RMS."""
    if rate not in _SPEECH:
        src = os.path.join(REPO, "Tests", "TestResources", "small_clip.mp4")
        raw = subprocess.run(
            [FFMPEG, "-v", "error", "-ss", "5", "-t", "14", "-i", src, "-map", "0:a:0",
             "-ac", "2", "-ar", str(rate), "-f", "f32le", "-"],
            check=True, capture_output=True).stdout
        x = np.frombuffer(raw, "<f4").reshape(-1, 2).astype(np.float64)
        x *= 10 ** (-24 / 20) / np.sqrt(np.mean(x ** 2))
        _SPEECH[rate] = x
    return _SPEECH[rate]


def pink(rng, n, ch):
    """Pink-ish noise (white plus three one-pole low-passed copies), unit RMS."""
    w = rng.standard_normal((n, ch))
    out = w.copy()
    for a, g in ((0.997, 0.029591), (0.985, 0.032534), (0.950, 0.048056)):
        y = _onepole(w, a) * g
        out += y
    out -= out.mean(axis=0)
    out /= np.sqrt(np.mean(out ** 2))
    return out


def _onepole(x, a):
    # y[n] = a y[n-1] + x[n], via scipy-free cumulative trick in blocks.
    y = np.empty_like(x)
    acc = np.zeros(x.shape[1])
    blk = 4096
    powers = a ** np.arange(blk)[:, None]
    for i in range(0, len(x), blk):
        seg = x[i:i + blk]
        m = len(seg)
        # y = acc*a^(k+1) + sum_{j<=k} a^(k-j) x[j]
        c = np.cumsum(seg / powers[:m], axis=0) * powers[:m]
        y[i:i + m] = c + acc * (a * powers[:m])
        acc = y[i + m - 1]
    return y


def programme(minutes, rate=48000, ch=2, seed=1, kind="speech", step_at=None, hiss_on=True):
    """Yield (frames, ch) float32 blocks of `minutes` of programme.

    kind: "speech"  speech with pauses, a quiet music bed, hiss 30 dB below
          "music"   a louder chord bed, hiss, sparse speech
          "steps"   speech, digital silences (exact zeros) and a 12 dB step in
                    the hiss level at `step_at` seconds
    Every minute differs (gains, gaps, noise drawn per minute)."""
    rng = np.random.default_rng(seed)
    sp = speech(rate)
    total = int(round(minutes * 60 * rate))
    done = 0
    t0 = 0
    while done < total:
        n = min(60 * rate, total - done)
        t = (np.arange(n) + done) / rate
        x = np.zeros((n, 2))
        # Speech placed with random gaps.
        pos = int(rng.uniform(0, 3) * rate)
        sp_gain = 10 ** (rng.uniform(-3, 3) / 20) * (0.3 if kind == "music" else 1.0)
        while pos < n:
            seg = sp[: min(len(sp), n - pos)]
            x[pos:pos + len(seg)] += seg * sp_gain
            pos += len(seg) + int(rng.uniform(1.5, 6) * rate) * (3 if kind == "music" else 1)
        # Music bed: a slowly changing chord.
        bed_db = -30 if kind == "music" else -40
        for f0 in rng.choice([110, 147, 165, 196, 220, 262, 294, 330], 3, replace=False):
            env = 0.5 + 0.5 * np.sin(2 * np.pi * t / rng.uniform(5, 13) + rng.uniform(0, 6))
            ph = rng.uniform(0, 2 * np.pi)
            tone = np.sin(2 * np.pi * f0 * t + ph) + 0.3 * np.sin(4 * np.pi * f0 * t + ph)
            x += (10 ** (bed_db / 20) * env * tone)[:, None] * np.array([1.0, 0.8])
        # Hiss 30 dB under the speech.
        hiss_db = -54
        hiss = pink(rng, n, 2) * 10 ** (hiss_db / 20)
        if kind == "steps" and step_at is not None:
            hiss = np.where((t >= step_at)[:, None], hiss * 10 ** (12 / 20), hiss)
        if hiss_on:
            x += hiss
        if kind == "steps":
            # Two digital silences a minute (exact zeros), 1.5 s each.
            for c in rng.uniform(0, max(n / rate - 2, 1), 2):
                a = int(c * rate)
                x[a:a + int(1.5 * rate)] = 0.0
        x = x[:, :ch] if ch == 2 else x.mean(axis=1, keepdims=True)
        yield x.astype(np.float32)
        done += n
        t0 += 1


def make_fixture(path, minutes, rate=48000, ch=2, seed=1, kind="speech", step_at=None, hiss_on=True):
    """The programme as a float WAV; with hiss_on=False the same programme
    without its hiss (the clean reference: every other draw is the same)."""
    if os.path.exists(path):
        return path
    tmp = path + ".part"
    w = WavWriter(tmp, rate, ch)
    for blk in programme(minutes, rate, ch, seed, kind, step_at, hiss_on):
        w.write(blk)
    w.close()
    os.replace(tmp, path)
    return path


# ---------------------------------------------------------------- running deep-filter

def run_measured(argv, stop_ratio=None, grace=60.0):
    """Run argv; return wall, user, sys seconds and peak RSS (bytes).

    With stop_ratio, the run is stopped when wall time exceeds stop_ratio x
    CPU time after `grace` seconds (paging), and `stopped` is True."""
    t0 = time.monotonic()
    # macOS: resident size falls when the system compresses or swaps the
    # process's pages, so the peak *footprint* (what it allocated and
    # touched) is the measure; /usr/bin/time -l prints it.
    timed = sys.platform == "darwin" and os.path.exists("/usr/bin/time")
    if timed:
        argv = ["/usr/bin/time", "-l"] + list(argv)
    p = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    stopped = False
    while True:
        pid, status, ru = os.wait4(p.pid, os.WNOHANG)
        if pid:
            break
        wall = time.monotonic() - t0
        if stop_ratio and wall > grace:
            cpu = _cpu_of(_child(p.pid) if timed else p.pid)
            if cpu is not None and wall > stop_ratio * max(cpu, 1.0):
                os.kill(_child(p.pid) if timed else p.pid, 9)
                stopped = True
        time.sleep(0.5)
    wall = time.monotonic() - t0
    err = p.stderr.read().decode(errors="replace")
    rss = ru.ru_maxrss if sys.platform == "darwin" else ru.ru_maxrss * 1024
    ok = os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0
    if not ok and not stopped:
        raise RuntimeError(f"{argv[0]} failed ({status}):\n{err[-2000:]}")
    footprint = None
    for line in err.splitlines():
        parts = line.split()
        if line.strip().endswith("peak memory footprint") and parts:
            footprint = int(parts[0])
    return {"wall_s": round(wall, 2), "user_s": round(ru.ru_utime, 2), "sys_s": round(ru.ru_stime, 2),
            "peak_rss_mb": round(rss / 1e6, 1),
            "peak_footprint_mb": round(footprint / 1e6, 1) if footprint else None, "stopped": stopped}


def _child(pid):
    out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    return int(out[0]) if out else pid


def _cpu_of(pid):
    try:
        out = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    except OSError:
        return None
    if not out:
        return None
    parts = out.replace("-", ":").split(":")
    s = 0.0
    for p in parts:
        s = s * 60 + float(p)
    return s


def deep_filter(inp, out_dir, atten=100, **kw):
    os.makedirs(out_dir, exist_ok=True)
    r = run_measured([DEEP_FILTER, "-D", "-a", str(atten), "-o", out_dir, inp], **kw)
    r["output"] = os.path.join(out_dir, os.path.basename(inp))
    return r


def vm_pageouts():
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if line.startswith("Pageouts") or line.startswith("Swapouts"):
            pass
    vals = {}
    for line in out.splitlines():
        k, _, v = line.partition(":")
        if k in ("Pageouts", "Swapouts"):
            vals[k] = int(v.strip().rstrip("."))
    return vals


# ---------------------------------------------------------------- chunk geometry (mirrors the worker)

def geometry(n, rate, core_s, warm_ms, fade_ms):
    """The worker's ChunkGeometry: chunk k reads [kL-W, (k+1)L+W] ∩ [0,n],
    its output is used on [kL - X/2, (k+1)L + X/2] ∩ [0,n], fading linearly
    across [kL - X/2, kL + X/2); a remainder shorter than W past the last
    whole core is part of the last chunk. Returns a list of (read_a, read_b, use_a,
    use_b) in samples."""
    L = core_s * rate
    W = warm_ms * rate // 1000
    H = (fade_ms * rate // 1000) // 2
    # A remainder shorter than W joins the last chunk (review fix; every
    # length measured here is a whole number of cores, so no number moved).
    k_n = max(1, n // L + (1 if n % L >= max(W, 1) else 0))
    out = []
    for k in range(k_n):
        a, b = k * L, (n if k == k_n - 1 else min((k + 1) * L, n))
        out.append((max(a - W, 0), min(b + W, n), max(a - H, 0) if k else 0, min(b + H, n) if k < k_n - 1 else n))
    return out, H


def stitch(chunks, n, ch, H):
    """chunks: list of ((read_a, read_b, use_a, use_b), output array aligned
    to read_a). Linear fades of 2H samples centred on each seam."""
    out = np.zeros((n, ch), np.float64)
    for i, ((ra, rb, ua, ub), y) in enumerate(chunks):
        seg = np.zeros((ub - ua, ch))
        m = min(len(y), rb - ra)
        full = np.zeros((rb - ra, ch))
        full[:m] = y[:m]
        seg[:] = full[ua - ra:ub - ra]
        w = np.ones(ub - ua)
        if i > 0 and H > 0:  # fade in over [seam-H, seam+H)
            r = np.arange(2 * H)
            w[:2 * H] = (r + 0.5) / (2 * H)
        if i < len(chunks) - 1 and H > 0:  # fade out
            r = np.arange(2 * H)
            w[-2 * H:] *= 1 - (r + 0.5) / (2 * H)
        out[ua:ub] += seg * w[:, None]
    return out


def save_json(name, obj):
    os.makedirs(DATA, exist_ok=True)
    with open(os.path.join(DATA, name), "w") as f:
        json.dump(obj, f, indent=1)
