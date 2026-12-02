#!/bin/sh
# Reproduce every number, table and image in the report.
#
#   WORK=/scratch/dir [FFMPEG=<deps>/ffmpeg/ffmpeg] [DEEP_FILTER=<deep-filter 0.5.6>] \
#   [PYTHON=<venv>/bin/python] ./run.sh
#
# PYTHON needs NumPy, Matplotlib, torch, onnx, onnxruntime 1.31.1 (the
# ai-runtime add-on's) and audio-separator 0.49.1 (the PyTorch reference;
# with audioread, soundfile, resampy, soxr). The pins this report ran with are
# in data/environment.txt. fetch_models.py downloads the model files (pinned
# by SHA-256) into $WORK/models: the only network step. FFMPEG defaults to the
# macOS arm64 deps bundle beside the repo; DEEP_FILTER to the add-on as the app
# installs it, if present (its rows are skipped without it).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
: "${WORK:?set WORK to a scratch directory}"
: "${FFMPEG:=$REPO/deps/macos-arm64/ffmpeg/ffmpeg}"
if [ -z "$DEEP_FILTER" ]; then
  for f in "$REPO"/addons/deepfilternet/deep-filter-0.5.6-*; do
    [ -x "$f" ] && DEEP_FILTER="$f"
  done
fi
[ -n "$DEEP_FILTER" ] && export DEEP_FILTER
export WORK FFMPEG REPO
PY="${PYTHON:-python3}"

cd "$HERE"
"$PY" fetch_models.py
(cd "$HERE/../../issue-164-audio-restoration-candidates/scripts" && "$PY" fixtures.py)
"$PY" fixtures_noise.py
"$PY" "$REPO/Scripts/models/make_audio_uvr_denoise.py" "$WORK/models" "$WORK/onnx"
"$PY" rnnoise_std_origin.py
"$PY" rnnoise_facts.py
"$PY" quality.py
"$PY" parity.py
"$PY" cost.py
"$PY" plots.py
"$PY" render.py
