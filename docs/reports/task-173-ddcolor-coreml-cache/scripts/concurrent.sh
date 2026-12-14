#!/bin/bash
# A4: three processes create DDColor's cached session at once on an empty
# cache, through ai_runtime.Runner (the lock on the entry), at one render
# size; then a fourth at another size, which must build an entry of its own.
#
#   VB_PYTHON=<deps>/python/bin/python3 VB_AI_RUNTIME=<addons>/ai-runtime \
#   OUT_DIR=<scratch dir> ./concurrent.sh <addons>/colorize-ddcolor/colorize-ddcolor-tiny.onnx [SIZE]
#
# Prints each process's provider and cache note, then the cache's entries
# and sizes. Deletes the cache afterwards.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
PY="${VB_PYTHON:-python3}"
M="$1"; SIZE="${2:-384}"; C="$OUT_DIR/concurrent-cache"; rm -rf "$C"
run() {
  "$PY" - "$REPO/worker/templates" "$VB_AI_RUNTIME" "$M" "$C" "$1" <<'PYEOF'
import sys, time
sys.path.insert(0, sys.argv[1])
import ai_runtime
ai_runtime.setup(sys.argv[2])
n = int(sys.argv[5])
t = time.perf_counter()
r = ai_runtime.Runner(sys.argv[3], dims={"height": n, "width": n}, coreml_units="CPUAndGPU", coreml_cache=sys.argv[4])
print("%d: %s%s (%.1f s)" % (n, r.provider, r.coreml_cache_note(), time.perf_counter() - t))
PYEOF
}
for i in 1 2 3; do run "$SIZE" > "$OUT_DIR/conc_$i.txt" 2>&1 & done
wait
cat "$OUT_DIR"/conc_*.txt
run 256
du -sk "$C"/*/ | sed "s|$C/||"
rm -rf "$C"
