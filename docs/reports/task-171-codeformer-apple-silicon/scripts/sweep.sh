#!/bin/bash
# The compute-unit sweep and the cache timings of the report, on one model.
#   VB_AI_RUNTIME=<addons>/ai-runtime OUT_DIR=<scratch> ./sweep.sh <addons>/face-codeformer/face-codeformer-v0.1.0.onnx
# Needs the deps bundle's Python ($VB_PYTHON, default python3) and an empty $OUT_DIR.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${VB_PYTHON:-python3}"
M="$1"
run() { "$PY" "$HERE/session.py" "$M" "$@"; }
run '{"ModelFormat": "MLProgram", "MLComputeUnits": "ALL"}' all
run '{"ModelFormat": "MLProgram", "MLComputeUnits": "CPUAndGPU"}' gpu
run '{"ModelFormat": "MLProgram", "MLComputeUnits": "CPUAndNeuralEngine"}' ane
run '{"ModelFormat": "MLProgram", "MLComputeUnits": "ALL", "SpecializationStrategy": "FastPrediction"}' fast
run '{"ModelFormat": "MLProgram", "MLComputeUnits": "ALL", "AllowLowPrecisionAccumulationOnGPU": "1"}' lowprec
run '{"ModelFormat": "NeuralNetwork", "MLComputeUnits": "ALL"}' nn
run '{}' cpu
for units in ALL CPUAndGPU; do
  C="$OUT_DIR/cache-$units"
  for i in 1 2 3; do  # one process each: the 2nd and 3rd load the cache
    run "{\"ModelFormat\": \"MLProgram\", \"MLComputeUnits\": \"$units\", \"ModelCacheDirectory\": \"$C\"}" "cache-$units-$i"
  done
done
"$PY" "$HERE/compare.py" "$OUT_DIR"
