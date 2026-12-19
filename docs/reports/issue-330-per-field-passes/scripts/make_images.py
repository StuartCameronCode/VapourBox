"""Crops for the report: frame 30 of each probe output, around the block with
the most motion between its two fields, as raw 8-bit grey (crop_*.gray) that
images.sh turns into PNGs. Reads probe.py's $SCRATCH/crops/*.npy."""
import os
import sys
sys.path.insert(0, os.environ['NUMPY_SITE'])
import numpy as np

S = os.environ['SCRATCH']
C = os.path.join(S, 'crops')
truth = np.load(os.path.join(C, 'truth.npy'))
# Most combing in the truth frame: rows of one field against the other.
comb = np.abs(truth[0::2] - truth[1::2])
H2, W = comb.shape
best, at = -1, (0, 0)
for y in range(0, H2 - 48, 8):
    for x in range(0, W - 160, 16):
        v = comb[y:y + 48, x:x + 160].mean()
        if v > best:
            best, at = v, (y * 2, x)
y, x = at
print('crop at x=%d y=%d (160x96)' % (x, y))
for name in sorted(os.listdir(C)):
    if name.endswith('.npy'):
        a = np.clip(np.load(os.path.join(C, name)), 0, 255).astype(np.uint8)[y:y + 96, x:x + 160]
        a.tofile(os.path.join(C, 'crop_' + name[:-4] + '.gray'))
