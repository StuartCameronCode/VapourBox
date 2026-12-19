#!/bin/bash
# Turns make_images.py's crops into the report's PNGs (each 160x96, shown 3x,
# nearest neighbour so each field line stays visible).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../../.." && pwd)"
DEPS="$ROOT/deps/macos-arm64"
: "${SCRATCH:?set SCRATCH}" "${NUMPY_SITE:?set NUMPY_SITE}"
PYTHONHOME="$DEPS/python" SCRATCH="$SCRATCH" NUMPY_SITE="$NUMPY_SITE" \
  "$DEPS/python/bin/python3" "$HERE/make_images.py"
for f in "$SCRATCH"/crops/crop_*.gray; do
  n=$(basename "$f" .gray); n=${n#crop_}
  "$DEPS/ffmpeg/ffmpeg" -v error -y -f rawvideo -pix_fmt gray -s 160x96 -i "$f" \
    -vf scale=480:288:flags=neighbor "$HERE/../img/$n.png"
done
