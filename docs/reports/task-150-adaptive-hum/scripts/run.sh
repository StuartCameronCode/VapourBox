#!/bin/sh
# Reproduce every number and image in the report.
#
#   WORK=/scratch/dir [FFMPEG=<deps>/ffmpeg/ffmpeg] [PYTHON=python3] ./run.sh
#
# Needs Python 3 with NumPy and Matplotlib, and a Rust toolchain (stable,
# 1.87+). Builds two drivers: hum_probe (the worker's own stage, from
# worker/src/hum_tracking.rs) and the #164 report's cathar_probe (cathar
# 0.8.0 itself); their first builds fetch crates from crates.io, everything
# after runs offline. FFMPEG defaults to the macOS arm64 deps bundle beside
# the repo. Writes data/results.json and img/*.png, then fills index.html's
# tables. Part D writes a 60-minute stereo float track (1.4 GB) to WORK.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
: "${WORK:?set WORK to a scratch directory}"
: "${FFMPEG:=$REPO/deps/macos-arm64/ffmpeg/ffmpeg}"
export WORK FFMPEG REPO

(cd "$HERE/hum_probe" && CARGO_TARGET_DIR="$WORK/target" cargo build --release --locked)
(cd "$REPO/docs/reports/issue-164-audio-restoration-candidates/scripts/cathar_probe" &&
  CARGO_TARGET_DIR="$WORK/target" cargo build --release --locked)
export HUM_PROBE="$WORK/target/release/hum_probe"
export CATHAR_PROBE="$WORK/target/release/cathar_probe"

PY="${PYTHON:-python3}"
cd "$HERE"
"$PY" measure.py
"$PY" plots.py
"$PY" render.py
