# The bundle's environment for running vspipe-bin directly (macOS/Linux).
# Source it with VAPOURBOX_DEPS_DIR set to a deps/<platform> directory, e.g.
#   VAPOURBOX_DEPS_DIR="$(git rev-parse --show-toplevel)/deps/macos-arm64" . ./env.sh
# vspipe-bin, not the vspipe wrapper: the wrapper is a shell script, so on
# macOS SIP strips the Malloc* variables before they reach the process.
: "${VAPOURBOX_DEPS_DIR:?set VAPOURBOX_DEPS_DIR to deps/<platform>}"
D="$VAPOURBOX_DEPS_DIR"
export PYTHONHOME="$D/python"
export PYTHONPATH="$D:$D/python-packages"
export DYLD_LIBRARY_PATH="$D/vapoursynth:$D/python/lib"
export LD_LIBRARY_PATH="$D/vapoursynth:$D/python/lib"
export XDG_CONFIG_HOME="$D/config"
export PATH="$D/python/bin:$PATH"
VSPIPE="$D/vapoursynth/vspipe-bin"
