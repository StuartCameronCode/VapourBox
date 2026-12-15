#!/bin/bash
# A tree a debug worker runs in with the wrapper as its ffmpeg (task #180).
# Usage: make_wrapper_tree.sh <worker binary> <templates dir> <deps/macos-arm64> <out dir>
# Then: VB_REAL_FFMPEG=<deps>/ffmpeg/ffmpeg VB_WRAPPER_LOG=<file> VB_VARIANT=t \
#       time_preview_clip.py <out>/worker/target/debug/vapourbox-worker job.json --json r.json
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
worker=$1 templates=$2 deps=$3 out=$4
mkdir -p "$out/worker/target/debug" "$out/deps/macos-arm64/ffmpeg"
cp "$worker" "$out/worker/target/debug/"
ln -sfn "$templates" "$out/worker/templates"
for e in "$deps"/*; do [ "$(basename "$e")" = ffmpeg ] || ln -sfn "$e" "$out/deps/macos-arm64/"; done
ln -sfn "$deps/ffmpeg/ffprobe" "$out/deps/macos-arm64/ffmpeg/ffprobe"
cp "$HERE/ffmpeg_wrapper.py" "$out/deps/macos-arm64/ffmpeg/ffmpeg"
chmod +x "$out/deps/macos-arm64/ffmpeg/ffmpeg"
