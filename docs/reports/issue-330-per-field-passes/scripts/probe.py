"""Per-field probe for issue #330: each filter run on the woven interlaced
frame (what VapourBox does today with Deinterlace off) against the same filter
run per field through worker/templates/plugin_formats.per_field().

Run through run.sh (it sets up the deps bundle's Python). Writes
$SCRATCH/results.csv and, for the crops, $SCRATCH/crops/*.yuv.

Fixture: make_fixtures.sh's 25i film clip, whose fields are exact rows of a
50p ground truth. Denoisers get Gaussian noise added first (grain.Add, fixed
seed); sharpeners, anti-aliasing and dehalo run on the clean clip.

Metrics (luma, 8-bit levels), per field, split by region:
  moving / static: 16x16 blocks whose two 50p truth frames for that interlaced
    frame differ by a mean absolute difference > 4 (moving) or < 1 (static).
    Between the two fields of a frame, those are the blocks where the fields
    show different pictures, so where a woven filter can mix them.
  psnr (denoisers): output fields against the clean truth fields.
  leak: how much of the other field's picture a filter put into a field: the
    slope of (output - input) onto (other field, interpolated to this field's
    rows - input), least squares over the region's pixels. 0 is none, 1 would
    be a full blend. Indicative only: a filter that smooths a field
    vertically also moves it toward the average of its own rows, which
    correlates with the other field where the picture is smooth, so the
    per-field value is not exactly 0.
  diff: mean |woven output - per-field output|.
"""
import csv
import os
import sys
import time

sys.path.insert(0, os.environ['TPL'])
sys.path.insert(0, os.environ['NUMPY_SITE'])
import numpy as np
import vapoursynth as vs
import havsfunc as haf
import plugin_formats as pf

core = vs.core
W, H = 720, 576
S = os.environ['SCRATCH']
FX = os.path.join(S, 'fx')
NF = 60
FRAME = W * H * 3 // 2


def read_raw(path, n):
    data = np.fromfile(path, dtype=np.uint8)[:n * FRAME].reshape(n, FRAME)
    return data


def clip_from(raw, fps=25):
    blank = core.std.BlankClip(width=W, height=H, format=vs.YUV420P8, length=len(raw), fpsnum=fps)

    def put(n, f):
        out = f.copy()
        buf = raw[n]
        y = buf[:W * H].reshape(H, W)
        u = buf[W * H:W * H + W * H // 4].reshape(H // 2, W // 2)
        v = buf[W * H + W * H // 4:].reshape(H // 2, W // 2)
        for p, a in enumerate((y, u, v)):
            np.copyto(np.asarray(out[p]), a)
        return out
    return core.std.ModifyFrame(blank, blank, put)


def luma(clip):
    return np.stack([np.asarray(f[0]).astype(np.float64) for f in clip.frames()])


ref50 = read_raw(os.path.join(FX, 'film_ref.yuv'), 2 * NF)
clean_raw = read_raw(os.path.join(FX, 'film_clean.yuv'), NF)
clean = core.std.SetFieldBased(clip_from(clean_raw), 2)

# Region masks per interlaced frame, at frame resolution.
ry = ref50[:, :W * H].reshape(2 * NF, H, W).astype(np.float64)
mad = np.abs(ry[0::2] - ry[1::2]).reshape(NF, H // 16, 16, W // 16, 16).mean(axis=(2, 4))
moving = np.repeat(np.repeat(mad > 4, 16, axis=1), 16, axis=2)
static = np.repeat(np.repeat(mad < 1, 16, axis=1), 16, axis=2)
truth = luma(clean)


def noisy(sigma):
    return core.std.SetFieldBased(core.grain.Add(clean, var=sigma * sigma, uvar=sigma * sigma / 2,
                                                 seed=330, constant=False), 2)


def other_at_rows(frames, parity):
    """The opposite field interpolated to [parity]'s rows (average of the two
    neighbouring rows of the woven frame; edge rows repeat)."""
    up = np.concatenate([frames[:, 1:2], frames[:, :-1]], axis=1)
    down = np.concatenate([frames[:, 1:], frames[:, -2:-1]], axis=1)
    return ((up + down) / 2)[:, parity::2]


def psnr(a, b, m):
    e = ((a - b) ** 2)[m].mean()
    return 10 * np.log10(255 * 255 / e) if e > 0 else float('inf')


def leak(out, inp, m):
    num = den = 0.0
    for p in (0, 1):
        d = (out[:, p::2] - inp[:, p::2])[m[:, p::2]]
        o = (other_at_rows(inp, p) - inp[:, p::2])[m[:, p::2]]
        num += (d * o).sum()
        den += (o * o).sum()
    return num / den


def per_field(c, fn):
    return pf.per_field(c, fn, tff=True, label='probe')


def smdegrain(c):
    return haf.SMDegrain(c, tr=2, thSAD=300, thSADC=150, RefineMotion=True, prefilter=2, thSCD1=400)


def dfttest(c):
    return core.dfttest.DFTTest(c, sigma=8, tbsize=3, sbsize=16)


def nlmeans(c):
    return core.vszip.NLMeans(c, d=1, a=2, s=4, h=1.2)


def lsfmod(c):
    return haf.LSFmod(c, strength=100)


def cas(c):
    return core.cas.CAS(c, sharpness=0.5)


def daa(c):
    # The app marks the clip 0 inside the wrapper; daa needs 0 or 2 on znedi3.
    return haf.daa(c)


def dehalo(c):
    return haf.DeHalo_alpha(c)


FILTERS = [
    ('SMDegrain', 'denoise', smdegrain),
    ('DFTTest', 'denoise', dfttest),
    ('NLMeans', 'denoise', nlmeans),
    ('LSFmod', 'sharpen', lsfmod),
    ('CAS', 'sharpen', cas),
    ('daa', 'aa', daa),
    ('DeHalo_alpha', 'dehalo', dehalo),
]
SIGMAS = [int(s) for s in os.environ.get('SIGMAS', '4 8').split()]

os.makedirs(os.path.join(S, 'crops'), exist_ok=True)
rows = []
for name, kind, fn in FILTERS:
    inputs = [(s, noisy(s)) for s in SIGMAS] if kind == 'denoise' else [(0, clean)]
    for sigma, src in inputs:
        inp = luma(src)
        t0 = time.time()
        woven = luma(fn(src))
        t_woven = time.time() - t0
        t0 = time.time()
        fields = luma(per_field(src, fn))
        t_field = time.time() - t0
        np.save(os.path.join(S, 'crops', '%s_%d_woven.npy' % (name, sigma)), woven[30])
        np.save(os.path.join(S, 'crops', '%s_%d_field.npy' % (name, sigma)), fields[30])
        np.save(os.path.join(S, 'crops', '%s_%d_input.npy' % (name, sigma)), inp[30])
        for region, m in (('moving', moving), ('static', static)):
            row = dict(filter=name, kind=kind, sigma=sigma, region=region,
                       share=round(float(m.mean()), 3),
                       psnr_input=round(psnr(inp, truth, m), 2) if kind == 'denoise' else '',
                       psnr_woven=round(psnr(woven, truth, m), 2) if kind == 'denoise' else '',
                       psnr_field=round(psnr(fields, truth, m), 2) if kind == 'denoise' else '',
                       leak_woven=round(leak(woven, inp, m), 4),
                       leak_field=round(leak(fields, inp, m), 4),
                       diff=round(float(np.abs(woven - fields)[m].mean()), 3),
                       fps_woven=round(NF / t_woven, 1), fps_field=round(NF / t_field, 1))
            rows.append(row)
            print(row, flush=True)
np.save(os.path.join(S, 'crops', 'truth.npy'), truth[30])

with open(os.path.join(S, 'results.csv'), 'w', newline='') as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0]))
    w.writeheader()
    w.writerows(rows)
