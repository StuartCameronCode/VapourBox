"""Max and mean |difference| between two saved outputs (session.py's
out_<tag>.npy), in CIELAB a/b units. Prints one JSON line.

    python3 compare.py OUT_DIR TAG_A TAG_B
"""
import json
import os
import sys

import numpy as np

d, a, b = sys.argv[1:4]
x = np.load(os.path.join(d, "out_%s.npy" % a))
y = np.load(os.path.join(d, "out_%s.npy" % b))
if x.shape != y.shape:
    print(json.dumps({"a": a, "b": b, "shape_a": list(x.shape), "shape_b": list(y.shape)}))
    sys.exit(0)
diff = np.abs(x.astype(np.float64) - y)
print(json.dumps({"a": a, "b": b, "max": float(diff.max()), "mean": float(diff.mean()),
                  "span": float(np.abs(x).max())}))
