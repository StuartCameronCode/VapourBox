# Sourced by run.sh; defaults for the macOS arm64 layout beside the repo.
HERE="$(cd "$(dirname "$0")" && pwd)"
export REPO="${REPO:-$(cd "$HERE/../../../.." && pwd)}"
export FFMPEG="${FFMPEG:-$REPO/deps/macos-arm64/ffmpeg/ffmpeg}"
: "${DEEP_FILTER:?set DEEP_FILTER to the deepfilternet add-on program}"
: "${WORK:?set WORK to a scratch directory (needs ~10 GB)}"
export DEEP_FILTER WORK
