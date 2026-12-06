#!/bin/sh
# Reproduce every number in the report.
#
#   WORK=/scratch/dir [PLATFORM=macos-arm64] [PYTHON=python3] ./run.sh
#
# Uses the deps bundle's ffmpeg/ffprobe (deps/<PLATFORM> in the repo). Writes
# data/probe.json and data/edges.json, and prints the tables.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
: "${WORK:?set WORK to a scratch directory}"
: "${PLATFORM:=macos-arm64}"
FF="$REPO/deps/$PLATFORM/ffmpeg/ffmpeg"
PY="${PYTHON:-python3}"
mkdir -p "$HERE/../data" "$WORK"
"$PY" -I "$HERE/probe.py" --ffmpeg "$FF" --work "$WORK" --json "$HERE/../data/probe.json"
"$PY" -I "$HERE/edges.py" --ffmpeg "$FF" --work "$WORK" --json "$HERE/../data/edges.json"
