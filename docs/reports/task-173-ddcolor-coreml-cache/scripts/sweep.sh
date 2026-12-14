#!/bin/bash
# The session-level measurements (A1-A3): compute units, Core ML's model cache
# per render size (build, then two loads in new processes), its size on disk,
# and what happens when one cache directory is opened at another size.
#
#   VB_PYTHON=<deps>/python/bin/python3 VB_AI_RUNTIME=<addons>/ai-runtime \
#   OUT_DIR=<scratch dir> ./sweep.sh <addons>/colorize-ddcolor/colorize-ddcolor-tiny.onnx
#
# Writes JSON lines to $OUT_DIR/sweep.jsonl. Each cache directory is deleted
# once measured (each holds about 0.9 GB).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${VB_PYTHON:-python3}"
M="$1"
OUT="$OUT_DIR/sweep.jsonl"
export OUT_DIR
: > "$OUT"
cmp_() {
  local line
  line=$(PYTHONPATH="$VB_AI_RUNTIME/site-packages" "$PY" "$HERE/compare.py" "$OUT_DIR" "$1" "$2" 2>/dev/null || echo '{"error":"missing output"}')
  echo "{\"step\":\"compare\",${line#\{}" >> "$OUT"
}
run() { # step size opts tag
  local step="$1" size="$2" opts="$3" tag="${4:-}"
  local line
  line=$("$PY" "$HERE/session.py" "$M" "$size" "$opts" $tag 2>/dev/null || true)
  echo "{\"step\":\"$step\",${line#\{}" >> "$OUT"
  tail -1 "$OUT"
}
gpu='"ModelFormat": "MLProgram", "MLComputeUnits": "CPUAndGPU"'
all='"ModelFormat": "MLProgram", "MLComputeUnits": "ALL"'

# A1: compute units at 512, uncached; the CPU at every size (the reference).
run A1 512 "{$all}" all512
run A1 512 "{$gpu}" gpu512
for s in 256 384 512 640 768; do run A1 $s '{}' cpu$s; done
cmp_ all512 gpu512
cmp_ all512 cpu512
cmp_ gpu512 cpu512

# A2: CPUAndGPU with the cache, per size: build, load, load.
for s in 256 384 512 640 768; do
  C="$OUT_DIR/cache-gpu-$s"; rm -rf "$C"
  run A2-build $s "{$gpu, \"ModelCacheDirectory\": \"$C\"}" gb$s
  run A2-load1 $s "{$gpu, \"ModelCacheDirectory\": \"$C\"}" gl$s
  run A2-load2 $s "{$gpu, \"ModelCacheDirectory\": \"$C\"}"
  echo "{\"step\":\"A2-disk\",\"size\":$s,\"kb\":$(du -sk "$C" | cut -f1),\"entries\":\"$(ls "$C" | tr '\n' ' ')\",\"model_txt\":\"$(cat "$C"/*/model.txt 2>/dev/null | head -1)\"}" >> "$OUT"
  cmp_ gb$s gl$s
  cmp_ cpu$s gl$s
  if [ "$s" = 512 ]; then
    cmp_ gpu512 gl512
    # A3: the 512 entry opened at 384 and at 640.
    run A3-384-from-512 384 "{$gpu, \"ModelCacheDirectory\": \"$C\"}" a3_384
    cmp_ cpu384 a3_384
    run A3-640-from-512 640 "{$gpu, \"ModelCacheDirectory\": \"$C\"}" a3_640
    cmp_ cpu640 a3_640
    echo "{\"step\":\"A3-disk\",\"kb\":$(du -sk "$C" | cut -f1),\"entries\":\"$(ls "$C" | tr '\n' ' ')\"}" >> "$OUT"
  fi
  rm -rf "$C"
done

# A2 with ALL at 512, for comparison with task #171's CodeFormer finding.
C="$OUT_DIR/cache-all-512"; rm -rf "$C"
run A2-all-build 512 "{$all, \"ModelCacheDirectory\": \"$C\"}"
run A2-all-load1 512 "{$all, \"ModelCacheDirectory\": \"$C\"}" al512
cmp_ all512 al512
rm -rf "$C"
