#!/bin/bash
# Runs probe.py with the deps bundle's Python and VapourSynth (macOS arm64).
#   SCRATCH     where make_fixtures.sh wrote fx/; results go here too
#   NUMPY_SITE  a site-packages holding NumPy for Python 3.12 (the bundle has
#               none; the ai-runtime add-on's site-packages works)
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../../.." && pwd)"
DEPS="$ROOT/deps/macos-arm64"
: "${SCRATCH:?set SCRATCH}" "${NUMPY_SITE:?set NUMPY_SITE}"
export PYTHONHOME="$DEPS/python"
export PYTHONPATH="$DEPS:$DEPS/python-packages"
export DYLD_LIBRARY_PATH="$DEPS/vapoursynth:$DEPS/python/lib"
export XDG_CONFIG_HOME="$DEPS/config"
export TPL="$ROOT/worker/templates" SCRATCH NUMPY_SITE
exec "$DEPS/python/bin/python3" "$HERE/probe.py"
