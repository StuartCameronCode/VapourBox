# Sourced by run.sh; defaults for the macOS arm64 layout beside the repo.
HERE="$(cd "$(dirname "$0")" && pwd)"
export REPO="${REPO:-$(cd "$HERE/../../../.." && pwd)}"
export FFMPEG="${FFMPEG:-$REPO/deps/macos-arm64/ffmpeg/ffmpeg}"
export CLIP="${CLIP:-$REPO/Tests/TestResources/small_clip.mp4}"
# PY: a Python with numpy and matplotlib.
export PY="${PY:-python3}"
: "${DFN_STOCK:?set DFN_STOCK to upstream's deep-filter 0.5.6 binary (add-on 1.0.0)}"
: "${DFN_FLOAT:?set DFN_FLOAT to VapourBox's build (add-on 2.0.0, the float-output patch)}"
: "${WORK:?set WORK to a scratch directory (~100 MB)}"
export DFN_STOCK DFN_FLOAT WORK
