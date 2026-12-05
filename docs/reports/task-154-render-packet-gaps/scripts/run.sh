#!/bin/sh
# Reproduce every number in the report.
#
#   WORK=/scratch/dir [PLATFORM=macos-arm64] [PYTHON=python3] ./run.sh
#
# Uses the deps bundle's ffmpeg/ffprobe (deps/<PLATFORM> in the repo) and the
# debug worker (built here) for the TS/PS continuous copies. Writes
# data/probe.json and data/repo_fixtures.json, and prints the tables.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
: "${WORK:?set WORK to a scratch directory}"
: "${PLATFORM:=macos-arm64}"
FF="$REPO/deps/$PLATFORM/ffmpeg"
PY="${PYTHON:-python3}"
(cd "$REPO/worker" && cargo build)
WORKER="$REPO/worker/target/debug/vapourbox-worker"
[ -x "$WORKER" ] || WORKER="$WORKER.exe"
mkdir -p "$HERE/../data"
"$PY" -I "$HERE/probe.py" --ffmpeg "$FF/ffmpeg" --work "$WORK/probe" --json "$HERE/../data/probe.json"
"$PY" -I "$HERE/repo_fixtures.py" --ffmpeg "$FF/ffmpeg" --ffprobe "$FF/ffprobe" --worker "$WORKER" \
  --resources "$REPO/Tests/TestResources" --work "$WORK/repo" --json "$HERE/../data/repo_fixtures.json"
