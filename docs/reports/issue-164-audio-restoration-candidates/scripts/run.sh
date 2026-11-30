#!/bin/sh
# Reproduce every number and image in the report.
#
#   WORK=/scratch/dir [FFMPEG=<deps>/ffmpeg/ffmpeg] [DEEP_FILTER=<deep-filter 0.5.6>] ./run.sh
#
# Needs Python 3 with NumPy and Matplotlib, and a Rust toolchain (stable, 1.87+).
# The cathar_probe build fetches its crates (cathar 0.8.0 and its
# dependencies, pinned by Cargo.lock) from crates.io the first time; everything
# after that runs offline. FFMPEG defaults to the macOS arm64 deps bundle
# beside the repo; DEEP_FILTER to the add-on as the app installs it, if present.
# Writes data/*.json and img/*.png beside this directory.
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

(cd "$HERE/cathar_probe" && CARGO_TARGET_DIR="$WORK/target" cargo build --release --locked)
export CATHAR_PROBE="$WORK/target/release/cathar_probe"

PY="${PYTHON:-python3}"
cd "$HERE"
"$PY" fixtures.py
"$PY" quality.py
"$PY" cost.py
"$PY" chunk_hum.py
"$PY" plots.py
"$PY" render.py
