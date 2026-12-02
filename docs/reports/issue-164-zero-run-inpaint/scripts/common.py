"""Shared helpers for the task #152 zero-run probe (issue #164).

Environment (run.sh sets them):
  FFMPEG   the deps bundle's ffmpeg (FFmpeg 9.0)
  PROBE    the built inpaint_probe binary (scripts/inpaint_probe)
  WORK     scratch directory (fixtures, renders)
  REPO     repository root (for Tests/TestResources)

Signals are float32 numpy arrays shaped (frames, channels) at 48 kHz.
Fixed seeds throughout, so a re-run gives the same numbers.
"""
import json
import os
import subprocess
import sys

import numpy as np

RATE = 48000
FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
FFPROBE = os.environ.get("FFPROBE") or (
    os.path.join(os.path.dirname(FFMPEG), "ffprobe") if os.sep in FFMPEG else "ffprobe")
PROBE = os.environ.get("PROBE")
WORK = os.environ.get("WORK")
REPO = os.environ.get("REPO")
if not WORK:
    sys.exit("set WORK to a scratch directory")
os.makedirs(WORK, exist_ok=True)
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
IMG = os.path.join(HERE, "..", "img")
os.makedirs(DATA, exist_ok=True)
os.makedirs(IMG, exist_ok=True)
CLIP = os.path.join(REPO, "Tests", "TestResources", "small_clip.mp4")

# The detector's rule (the report's final numbers): exact-zero runs of at
# least MIN_MS, at most MAX_MS but never above cathar's 2048-sample AR solve,
# interior, with the RMS of BORDER_MS before and after at least BORDER_DB.
MIN_MS, MAX_MS, BORDER_MS, BORDER_DB = 1.0, 50.0, 10.0, -50.0
RULE_ARGS = [str(v) for v in (MIN_MS, MAX_MS, BORDER_MS, BORDER_DB)]
# The plan's starting cap, before the DV result (§4): 40 ms.
START_RULE_ARGS = [str(v) for v in (MIN_MS, 40.0, BORDER_MS, BORDER_DB)]


def ff(*args):
    cmd = [FFMPEG, "-hide_banner", "-nostdin", "-nostats", "-v", "error", "-y", *args]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(" ".join(cmd) + "\n" + r.stderr[-2000:])


def probe_streams(path):
    out = subprocess.run(
        [FFPROBE, "-v", "error", "-select_streams", "a", "-show_entries", "stream=codec_name,channels,sample_rate",
         "-of", "json", path], capture_output=True, text=True).stdout
    return json.loads(out or "{}").get("streams", [])


def write_f32(path, x, rate=RATE):
    """Write a float32 WAV (WAVE_FORMAT_IEEE_FLOAT) with the stdlib only."""
    x = np.asarray(x, dtype=np.float32)
    if x.ndim == 1:
        x = x[:, None]
    ch = x.shape[1]
    data = x.astype("<f4").tobytes()
    with open(path, "wb") as f:
        f.write(b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt ")
        f.write((16).to_bytes(4, "little") + (3).to_bytes(2, "little") + ch.to_bytes(2, "little"))
        f.write(rate.to_bytes(4, "little") + (rate * ch * 4).to_bytes(4, "little"))
        f.write((ch * 4).to_bytes(2, "little") + (32).to_bytes(2, "little"))
        f.write(b"data" + len(data).to_bytes(4, "little") + data)


def read_f32(path):
    """Read a float WAV this probe or ffmpeg (pcm_f32le) wrote."""
    with open(path, "rb") as f:
        b = f.read()
    i = b.find(b"fmt ")
    ch = int.from_bytes(b[i + 10:i + 12], "little")
    j = b.find(b"data")
    n = int.from_bytes(b[j + 4:j + 8], "little")
    return np.frombuffer(b[j + 8:j + 8 + n], dtype="<f4").reshape(-1, ch).copy()


def decode(path, af=None, ss=None, t=None, channels=2):
    """Decode to float32 (frames, channels) at 48 kHz (fixture making only)."""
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


def render(src, out, stream=0):
    """The worker's first render run with no step switched on
    (AudioPlan::restore_args): MP1/MP2 with the float decoder
    (render_decoder), `aresample=first_pts=0`, float WAV."""
    codec = (probe_streams(src)[stream:stream + 1] or [{}])[0].get("codec_name")
    args = []
    if codec in ("mp1", "mp2"):
        args += [f"-c:a:{stream}", codec + "float"]
    ff(*args, "-i", src, "-map", f"0:a:{stream}", "-af", "aresample=first_pts=0",
       "-vn", "-sn", "-dn", "-map_metadata", "-1", "-c:a", "pcm_f32le", "-rf64", "auto", "-f", "wav", out)
    return out


def probe(*args):
    r = subprocess.run([PROBE, *map(str, args)], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"{args}\n{r.stderr[-2000:]}")
    return json.loads(r.stdout)


def scan(wav, rule=RULE_ARGS):
    return probe("scan", wav, *rule)


def verdicts(scan_json):
    """Counts of runs (2+ samples) by verdict, all channels together."""
    out = {}
    for c in scan_json["channels"]:
        for r in c["runs"]:
            out[r[4]] = out.get(r[4], 0) + 1
    return out


def rms_db(x):
    return 20 * np.log10(np.sqrt((np.asarray(x, dtype=np.float64) ** 2).mean()) + 1e-20)


def at_level(x, db):
    return (x * 10 ** ((db - rms_db(x)) / 20)).astype(np.float32)


# small_clip.mp4 carries mains hum of its own; #147 notched it out of its
# references the same way (its fixtures.py).
OWN_HUM = ",".join(f"bandreject=f={f}:width_type=q:w=30" for f in (50, 60, 100, 120, 150, 180))


def programmes(secs=14):
    """#147's programmes: speech (5-19 s of small_clip) and music (40-54 s),
    both at -23 dBFS RMS, and a 1 kHz tone at -20 dBFS over music at -35."""
    n = secs * RATE
    speech = at_level(decode(CLIP, ss=5, t=secs, af=OWN_HUM)[:n], -23)
    music = at_level(decode(CLIP, ss=40, t=secs, af=OWN_HUM)[:n], -23)
    t = np.arange(n) / RATE
    sine = (10 ** (-20 / 20) * np.sqrt(2) * np.sin(2 * np.pi * 1000 * t)).astype(np.float32)
    tone = sine[:, None] + at_level(music, -35)
    return {"speech": speech, "music": music, "tone": tone.astype(np.float32)}


def si_sdr(ref, est, mask=None):
    r = ref.astype(np.float64).ravel()
    e = est.astype(np.float64).ravel()
    if mask is not None:
        m = np.repeat(mask, ref.shape[1]) if ref.ndim == 2 else mask
        r, e = r[m], e[m]
    a = np.dot(e, r) / (np.dot(r, r) + 1e-20)
    t = a * r
    return float(10 * np.log10(np.dot(t, t) / (np.dot(e - t, e - t) + 1e-20)))


def save(name, obj):
    with open(os.path.join(DATA, name), "w") as f:
        json.dump(obj, f, indent=1, sort_keys=True)
    print("wrote", name)
