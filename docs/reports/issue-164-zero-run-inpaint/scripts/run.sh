#!/bin/sh
# Reproduce every number and image in the report.
#
#   WORK=/scratch/dir [FFMPEG=<deps>/ffmpeg/ffmpeg] [PYTHON=python3] ./run.sh
#
# Needs Python 3 with NumPy, and a Rust toolchain (stable, 1.87+). The
# inpaint_probe build fetches its crates (cathar 0.8.0 and its dependencies,
# pinned by Cargo.lock) from crates.io the first time. FFMPEG defaults to the
# macOS arm64 deps bundle beside the repo. Writes data/*.json and img/*.svg.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
: "${WORK:?set WORK to a scratch directory}"
: "${FFMPEG:=$REPO/deps/macos-arm64/ffmpeg/ffmpeg}"
export WORK FFMPEG REPO

(cd "$HERE/inpaint_probe" && CARGO_TARGET_DIR="$WORK/target" cargo test --release --locked \
  && CARGO_TARGET_DIR="$WORK/target" cargo build --release --locked)
export PROBE="$WORK/target/release/inpaint_probe"

PY="${PYTHON:-python3}"
cd "$HERE"
"$PY" mechanisms.py
"$PY" quality.py
"$PY" cost.py
"$PY" figures.py
