"""One ONNX Runtime session for DDColor at one render size, with the Core ML
options given as JSON, timed: session creation, first run, then the mean of
10 runs on one fixed grey picture (a smooth gradient with noise, in [0, 1],
the luma the pass feeds the model). Prints one JSON line. Saves the a/b output
as out_<tag>.npy in $OUT_DIR, so settings can be compared (compare.py).

    VB_AI_RUNTIME=<addons>/ai-runtime python3 session.py MODEL.onnx SIZE \
        '{"ModelFormat": "MLProgram", "MLComputeUnits": "CPUAndGPU"}' [tag]

'{}' means the CPU provider alone. Add "ModelCacheDirectory" to the options
to measure Core ML's model cache; run it again in a new process to time a
cached load. The render size is fixed with ONNX Runtime's free-dimension
overrides ("height", "width"), as ai_runtime.session(dims=) does.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.environ["VB_AI_RUNTIME"], "site-packages"))
import numpy as np  # noqa: E402
import onnxruntime as ort  # noqa: E402

path, size, opts = sys.argv[1], int(sys.argv[2]), json.loads(sys.argv[3])
tag = sys.argv[4] if len(sys.argv) > 4 else None
o = ort.SessionOptions()
o.log_severity_level = 3
o.add_free_dimension_override_by_name("height", size)
o.add_free_dimension_override_by_name("width", size)
prov = [("CoreMLExecutionProvider", opts), "CPUExecutionProvider"] if opts else ["CPUExecutionProvider"]
t = time.perf_counter()
try:
    s = ort.InferenceSession(path, sess_options=o, providers=prov)
except Exception as e:  # noqa: BLE001 - the probe records what failed
    print(json.dumps({"size": size, "opts": opts, "error": str(e)[:300],
                      "session_s": round(time.perf_counter() - t, 1)}), flush=True)
    sys.exit(1)
session_s = time.perf_counter() - t
yy, xx = np.mgrid[0:size, 0:size].astype(np.float32) / size
rng = np.random.default_rng(1)
grey = np.clip(0.2 + 0.5 * xx + 0.2 * np.sin(yy * 12) + rng.normal(0, 0.02, (size, size)), 0, 1)
feed = {s.get_inputs()[0].name: grey[None, None].astype(np.float32)}
t = time.perf_counter()
try:
    out = s.run(None, feed)[0]
except Exception as e:  # noqa: BLE001
    print(json.dumps({"size": size, "opts": opts, "session_s": round(session_s, 1),
                      "run_error": str(e)[:300]}), flush=True)
    sys.exit(1)
first = time.perf_counter() - t
t = time.perf_counter()
for _ in range(10):
    s.run(None, feed)
ms = (time.perf_counter() - t) / 10 * 1000
if tag:
    np.save(os.path.join(os.environ.get("OUT_DIR", "."), "out_%s.npy" % tag), out)
print(json.dumps({"size": size, "opts": opts, "providers": s.get_providers()[0],
                  "out_shape": list(out.shape), "session_s": round(session_s, 1),
                  "first_ms": round(first * 1000), "ms": round(ms, 1),
                  "load": round(os.getloadavg()[0], 1)}), flush=True)
