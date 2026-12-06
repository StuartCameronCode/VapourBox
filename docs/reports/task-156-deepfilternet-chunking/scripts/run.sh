#!/usr/bin/env bash
# Reproduces every number and image in index.html.
# Needs: DEEP_FILTER (the deepfilternet add-on's program), WORK (a scratch
# directory with ~10 GB free), Python 3 with numpy and matplotlib, and the
# repo's deps bundle for ffmpeg (or FFMPEG). WORKER (a vapourbox-worker
# build) is needed for the last step only.
set -euo pipefail
. "$(dirname "$0")/env.sh"
cd "$(dirname "$0")"
PY="${PY:-python3}"
"$PY" -I cost_whole.py 1 5 10 20 30      # data/cost_whole.json   (~6 min)
"$PY" -I chunk_parity.py A B             # data/chunk_*.json      (~2 h on 8 cores)
"$PY" -I cost_chunked.py 10 30 120       # data/cost_chunked.json (~30 min)
if [ -n "${WORKER:-}" ]; then
  "$PY" -I worker_render.py 10; "$PY" -I worker_render.py 30; "$PY" -I worker_render.py 120  # data/worker_render.json (~20 min)
fi
"$PY" -I plots.py                        # img/*.png
