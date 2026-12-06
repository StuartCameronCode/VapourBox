#!/usr/bin/env bash
# Reproduces every number (data/measure.json) and image (img/) in the report.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/env.sh"
"$PY" "$HERE/measure.py"
"$PY" "$HERE/plots.py"
