#!/bin/sh
# Reproduce every number and image in the report.
#
#   WORK=/scratch/dir [FFMPEG=<deps>/ffmpeg/ffmpeg] [PYTHON=python3] ./run.sh
#
# Needs Python 3 with NumPy and Matplotlib, a Rust toolchain, and the deps
# bundle at deps/<platform> in the repository (the worker's debug build finds
# it there). Builds the worker from this tree; every lag in the report is
# measured by the worker itself (--audio-plan, and its encode). FFMPEG
# defaults to the macOS arm64 deps bundle. Writes data/results.json and
# img/*.png, then fills index.html's tables.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
: "${WORK:?set WORK to a scratch directory}"
: "${FFMPEG:=$REPO/deps/macos-arm64/ffmpeg/ffmpeg}"
(cd "$REPO/worker" && cargo build)
WORKER="$REPO/worker/target/debug/vapourbox-worker"
export WORK FFMPEG REPO WORKER

PY="${PYTHON:-python3}"
cd "$HERE"
"$PY" measure.py
"$PY" plots.py
"$PY" render.py
