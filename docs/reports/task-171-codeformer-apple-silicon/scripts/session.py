"""One ONNX Runtime session for a model, with the Core ML options given as
JSON, timed: session creation, first run, then the mean of 5 runs on one
random 512x512 face (CodeFormer's fidelity input w = 0.7). Prints one JSON
line. Saves the output as out_<tag>.npy in $OUT_DIR (for comparing settings).

    VB_AI_RUNTIME=<addons>/ai-runtime python3 session.py MODEL.onnx '{"ModelFormat": "MLProgram", "MLComputeUnits": "CPUAndGPU"}' [tag]

'{}' means the CPU provider alone. Add "ModelCacheDirectory" to the options
to measure the cache; run it again in a new process to time a cached load.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.environ["VB_AI_RUNTIME"], "site-packages"))
import numpy as np  # noqa: E402
import onnxruntime as ort  # noqa: E402

path, opts = sys.argv[1], json.loads(sys.argv[2])
tag = sys.argv[3] if len(sys.argv) > 3 else None
o = ort.SessionOptions()
o.log_severity_level = 3
prov = [("CoreMLExecutionProvider", opts), "CPUExecutionProvider"] if opts else ["CPUExecutionProvider"]
t = time.perf_counter()
s = ort.InferenceSession(path, sess_options=o, providers=prov)
session_s = time.perf_counter() - t
rng = np.random.default_rng(1)
feed = {}
for i in s.get_inputs():
    feed[i.name] = np.array([0.7], np.float32) if i.name == "w" else rng.uniform(-1, 1, i.shape).astype(np.float32)
t = time.perf_counter()
out = s.run(None, feed)[0]
first = time.perf_counter() - t
t = time.perf_counter()
for _ in range(5):
    s.run(None, feed)
ms = (time.perf_counter() - t) / 5 * 1000
if tag:
    np.save(os.path.join(os.environ.get("OUT_DIR", "."), "out_%s.npy" % tag), out)
print(json.dumps({"model": os.path.basename(path), "opts": opts, "session_s": round(session_s, 1),
                  "first_ms": round(first * 1000), "ms": round(ms)}), flush=True)
