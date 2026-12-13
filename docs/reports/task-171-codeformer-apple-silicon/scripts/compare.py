"""Largest absolute difference of each saved output from out_all.npy."""
import glob
import os
import sys

import numpy as np

d = sys.argv[1]
ref = np.load(os.path.join(d, "out_all.npy"))
for f in sorted(glob.glob(os.path.join(d, "out_*.npy"))):
    x = np.load(f)
    print("%-28s max|d| %.3g  nan %s" % (os.path.basename(f), float(np.nanmax(np.abs(x - ref))), bool(np.isnan(x).any())))
