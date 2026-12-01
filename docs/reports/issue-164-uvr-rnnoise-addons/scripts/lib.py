"""Shared setup for this report's scripts.

Reuses task #147's helpers (../../issue-164-audio-restoration-candidates/
scripts/common.py: decoding, alignment, SI-SDR, ventura8's two figures, the
worker's afftdn) rather than copying them, and sends this report's numbers to
this report's data/.

Environment (run.sh sets them): FFMPEG, WORK, REPO, DEEP_FILTER (optional),
MODELS (where fetch_models.py put the model files).
"""
import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
SIBLING = os.path.join(_HERE, "..", "..", "issue-164-audio-restoration-candidates", "scripts")
sys.path.insert(0, os.path.abspath(SIBLING))

from common import *  # noqa: E402,F401,F403  (task #147's helpers)
import common  # noqa: E402

# (Not HERE / DATA from common: `import *` brings #147's, which point at its
# own directory.)
HERE = _HERE
DATA = os.path.join(_HERE, "..", "data")
os.makedirs(DATA, exist_ok=True)
FX = os.path.join(common.WORK, "fx")
OUT = os.path.join(common.WORK, "out153")
os.makedirs(OUT, exist_ok=True)
MODELS = os.environ.get("MODELS") or os.path.join(common.WORK, "models")


def save(name, obj):
    """common.save writes into #147's data/; this report keeps its own."""
    with open(os.path.join(DATA, name), "w") as f:
        json.dump(obj, f, indent=1, sort_keys=True)
    print(f"wrote data/{name}")


def load(name):
    with open(os.path.join(DATA, name)) as f:
        return json.load(f)


def wav_rate(path):
    with open(path, "rb") as f:
        head = f.read(64)
    i = head.find(b"fmt ")
    return int.from_bytes(head[i + 12:i + 16], "little")


def read_native(path):
    """(frames, channels) float32 at the file's own rate, and that rate.
    (#147's read_wav decodes at 48 kHz, which resamples a 44.1 kHz file.)"""
    rate = wav_rate(path)
    return decode(path, channels=wav_channels(path), rate=rate), rate


def resample_file(inp, out, rate):
    """The worker's way: ffmpeg's aresample (swr defaults), float WAV out."""
    run_child([FFMPEG, "-hide_banner", "-nostdin", "-v", "error", "-y", "-i", inp,
               "-af", f"aresample={rate}", "-c:a", "pcm_f32le", out])
    return out
