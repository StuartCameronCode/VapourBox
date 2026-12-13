"""Issue #312: how much does Noise Reduction's "Restore detail after
denoising" (havsfunc's ContraSharpening) change the picture, and how much
does its mode (the Repair mode, `rep`) matter?

Decodes frames of two committed fixtures with the bundle's ffmpeg, loads them
into VapourSynth, optionally adds Gaussian noise (sigma 6, 8-bit levels, fixed
seed), denoises them three ways and runs ContraSharpening after each, as the
template does (`haf.ContraSharpening(clip, <input>, rep=N)`). For every case
it measures, on luma, in 8-bit levels:

  removed   mean |input - denoised|        (what the denoise took away)
  mean      mean |on - off|                (what Restore detail changed)
  p99       99th percentile of |on - off|  (1/16-level resolution)
  max       largest |on - off|

and the same between modes (13 against 1, 4, 24 and 0).

With --images it also writes, for the SD fixture with noise, a 2x
nearest-neighbour crop of the denoised frame with Restore detail off and on,
and their difference amplified 8x about grey, to ../img/.

Usage (macOS/Linux; the bundle's own Python):
  D=<repo>/deps/<platform>
  PYTHONHOME=$D/python XDG_CONFIG_HOME=$D/config \\
    $D/python/bin/python3 -I probe_detail_restore.py $D [--images]
Writes ../data/results.json and prints a table. Scratch files go to
$VB_SCRATCH (default: a temporary directory).
"""
import ctypes
import json
import os
import random
import subprocess
import sys
import tempfile
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, '..', '..', '..', '..'))
deps = os.path.abspath(sys.argv[1])
want_images = '--images' in sys.argv
sys.path.insert(0, deps)
sys.path.insert(0, os.path.join(deps, 'python-packages'))
import vapoursynth as vs  # noqa: E402
import havsfunc as haf  # noqa: E402

core = vs.core
FFMPEG = os.path.join(deps, 'ffmpeg', 'ffmpeg')
SCRATCH = os.environ.get('VB_SCRATCH') or tempfile.mkdtemp(prefix='vb312_')
N = 12          # frames decoded; the middle N-4 are measured
SIGMA = 6.0

FIXTURES = [
    # name, file, seek (s), width, height
    ('small_clip 320x240', 'small_clip.mp4', 30, 320, 240),
    ('VHS capture 720x576', 'interlaced_test.avi', 0.5, 720, 576),
]


def decode(name, file, seek, w, h):
    out = os.path.join(SCRATCH, name.split()[0] + '.yuv')
    subprocess.run([FFMPEG, '-v', 'error', '-ss', str(seek),
                    '-i', os.path.join(REPO, 'Tests', 'TestResources', file),
                    '-frames:v', str(N), '-f', 'rawvideo', '-pix_fmt', 'yuv420p',
                    '-y', out], check=True)
    return open(out, 'rb').read()


def load(data, w, h, noise):
    fs = w * h * 3 // 2
    rng = random.Random(312)
    frames = []
    for n in range(N):
        planes, off = [], n * fs
        for pw, ph in [(w, h), (w // 2, h // 2), (w // 2, h // 2)]:
            raw = data[off:off + pw * ph]
            off += pw * ph
            if noise:
                raw = bytes(min(255, max(0, round(v + rng.gauss(0, SIGMA)))) for v in raw)
            planes.append((raw, pw, ph))
        frames.append(planes)
    blank = core.std.BlankClip(width=w, height=h, format=vs.YUV420P8, length=N,
                               fpsnum=25, fpsden=1)

    def fill(n, f):
        fo = f.copy()
        for p, (raw, pw, ph) in enumerate(frames[n]):
            ptr = fo.get_write_ptr(p).value
            stride = fo.get_stride(p)
            for y in range(ph):
                ctypes.memmove(ptr + y * stride, raw[y * pw:(y + 1) * pw], pw)
        return fo
    return core.std.ModifyFrame(blank, blank, fill)


def luma_stats(a, b):
    """mean, p99 and max of |a - b| on luma, in 8-bit levels."""
    bits = a.format.bits_per_sample
    scale = 16.0 / (1 << (bits - 8))
    ya = core.std.ShufflePlanes(a, 0, vs.GRAY)
    yb = core.std.ShufflePlanes(b, 0, vs.GRAY)
    d = core.std.Expr([ya, yb], f'x y - abs {scale} *', format=vs.GRAY16)
    hist, total = Counter(), 0
    for i in range(2, N - 2):
        f = d.get_frame(i)
        stride, w = f.get_stride(0), f.width
        buf = ctypes.string_at(f.get_read_ptr(0).value, stride * f.height)
        for y in range(f.height):
            hist.update(memoryview(buf[y * stride:y * stride + 2 * w]).cast('H'))
        total += f.width * f.height
    s = sum(k * v for k, v in hist.items())
    acc, p99 = 0, 0
    for k in sorted(hist):
        acc += hist[k]
        if acc >= 0.99 * total:
            p99 = k
            break
    return s / total / 16.0, p99 / 16.0, max(hist) / 16.0


def denoisers():
    return [
        # The app's Strength steps (docs/reports/issue-177-strength-mapping,
        # data/steps.json) with the schema's prefilter=2 and RefineMotion.
        ('SMDegrain Medium', lambda c: haf.SMDegrain(
            c, tr=2, thSAD=300, thSADC=150, thSCD1=400, prefilter=2, RefineMotion=True)),
        ('SMDegrain Strong', lambda c: haf.SMDegrain(
            c, tr=3, thSAD=1200, thSADC=600, thSCD1=800, prefilter=2, RefineMotion=True)),
        ('DFTTest sigma=8', lambda c: core.dfttest.DFTTest(c, sigma=8)),
    ]


def main():
    results = []
    images_done = False
    for name, file, seek, w, h in FIXTURES:
        data = decode(name, file, seek, w, h)
        for noise in (False, True):
            src8 = load(data, w, h, noise)
            for bits in (8, 10):
                src = src8 if bits == 8 else core.resize.Point(src8, format=vs.YUV420P10)
                for dname, fn in denoisers():
                    den = fn(src)
                    reps = {r: haf.ContraSharpening(den, src, rep=r) for r in (13, 1, 4, 24, 0)}
                    row = {
                        'clip': name, 'noise': SIGMA if noise else 0, 'bits': bits,
                        'denoise': dname,
                        'removed': luma_stats(src, den)[0],
                        'on_vs_off': {r: luma_stats(c, den) for r, c in reps.items()},
                        'mode_vs_13': {r: luma_stats(c, reps[13]) for r, c in reps.items() if r != 13},
                    }
                    results.append(row)
                    o = row['on_vs_off'][13]
                    print(f"{name:20} noise {row['noise']:3.0f} {bits:2}-bit {dname:25} "
                          f"removed {row['removed']:6.3f} | rep13 on-off mean {o[0]:.3f} "
                          f"p99 {o[1]:.2f} max {o[2]:.2f} | rep1 {row['on_vs_off'][1][0]:.3f} "
                          f"rep0 {row['on_vs_off'][0][0]:.3f} | 1 vs 13 {row['mode_vs_13'][1][0]:.3f}",
                          flush=True)
                    if (want_images and not images_done and w == 720 and noise
                            and bits == 8 and dname == 'SMDegrain Strong'):
                        write_images(den, reps[13])
                        images_done = True
    os.makedirs(os.path.join(HERE, '..', 'data'), exist_ok=True)
    with open(os.path.join(HERE, '..', 'data', 'results.json'), 'w') as f:
        json.dump({'frames_measured': N - 4, 'sigma': SIGMA, 'results': results}, f, indent=1)


def write_images(off, on):
    """2x nearest-neighbour crops of frame 6: off, on, and (on - off) x8 about grey."""
    x, y, cw, ch = 260, 200, 200, 150
    img = os.path.join(HERE, '..', 'img')
    os.makedirs(img, exist_ok=True)
    diff = core.std.Expr([on, off], ['x y - 8 * 128 +', '128', '128'])
    for label, clip in [('1-off', off), ('2-on', on), ('3-difference-x8', diff)]:
        c = core.std.CropAbs(clip, cw, ch, x, y)
        c = core.resize.Point(c, cw * 2, ch * 2, format=vs.RGB24, matrix_in_s='470bg')
        f = c.get_frame(6)
        raw = os.path.join(SCRATCH, label + '.rgb')
        s = f.get_stride(0)
        planes = [ctypes.string_at(f.get_read_ptr(p).value, s * f.height) for p in range(3)]
        with open(raw, 'wb') as out:
            for row in range(f.height):
                line = bytearray(3 * f.width)
                for p in range(3):
                    line[p::3] = planes[p][row * s:row * s + f.width]
                out.write(line)
        subprocess.run([FFMPEG, '-v', 'error', '-f', 'rawvideo', '-pix_fmt', 'rgb24',
                        '-s', f'{f.width}x{f.height}', '-i', raw,
                        '-y', os.path.join(img, f'{label}.png')], check=True)


if __name__ == '__main__':
    main()
