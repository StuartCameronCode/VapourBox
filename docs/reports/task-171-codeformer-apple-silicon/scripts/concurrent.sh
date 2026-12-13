#!/bin/bash
# Three processes create a cached CodeFormer session at once on an empty cache.
#   VB_AI_RUNTIME=... OUT_DIR=<scratch> ./concurrent.sh MODEL.onnx raw|locked
# raw: ONNX Runtime alone (2 of 3 failed: "A valid manifest does not exist").
# locked: through ai_runtime.Runner, which holds a lock on the entry (all load).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
PY="${VB_PYTHON:-python3}"
M="$1"; MODE="$2"; C="$OUT_DIR/concurrent-$MODE"; rm -rf "$C"
for i in 1 2 3; do
  if [ "$MODE" = raw ]; then
    "$PY" "$HERE/session.py" "$M" "{\"ModelFormat\": \"MLProgram\", \"MLComputeUnits\": \"CPUAndGPU\", \"ModelCacheDirectory\": \"$C\"}" > "$OUT_DIR/conc_$i.txt" 2>&1 &
  else
    "$PY" - "$REPO/worker/templates" "$VB_AI_RUNTIME" "$M" "$C" > "$OUT_DIR/conc_$i.txt" 2>&1 <<'PYEOF' &
import sys
sys.path.insert(0, sys.argv[1])
import ai_runtime
ai_runtime.setup(sys.argv[2])
r = ai_runtime.Runner(sys.argv[3], coreml_units="CPUAndGPU", coreml_cache=sys.argv[4])
print(r.provider, r.coreml_cache_note())
PYEOF
  fi
done
wait
cat "$OUT_DIR"/conc_*.txt
