"""Is chunked dehum_adaptive as good as whole-file? (data/chunk_hum.json)

cost.py found chunked output differs from whole-file output (dehum_adaptive
decides which harmonics stand out over the whole input it is given). This asks
the question that matters for a bounded-memory integration: does each version
remove the hum as well? 3 minutes of each programme with the wandering hum
(the 14 s fixtures tiled; the hum regenerated over the full length so it keeps
wandering), whole against 30 s and 60 s chunks with 1 s cross-fades.
"""
import os

import numpy as np

from common import RATE, WORK, align, cathar_cmd, read_wav, run_child, save, si_sdr, tone_level_db, write_f32
from fixtures import hum

FX = os.path.join(WORK, "fx")
D = os.path.join(WORK, "chunkhum")
os.makedirs(D, exist_ok=True)
rng = np.random.default_rng(1640)
rows = []
for prog in ("speech", "music"):
    ref14 = read_wav(os.path.join(FX, f"{prog}_ref.wav"))
    n = 180 * RATE
    ref = np.tile(ref14, (-(-n // len(ref14)), 1))[:n]
    src = ref + hum(n, 50, rng, 0.005)
    inp = os.path.join(D, f"{prog}_in.wav")
    write_f32(inp, src)

    def residual(y):
        return 10 * np.log10(sum(10 ** (tone_level_db(y - ref, 50 * k, 0.012) / 10) for k in range(1, 9)))

    for label, chunk in (("whole file", None), ("30 s chunks", (30, 1)), ("60 s chunks", (60, 1))):
        out = os.path.join(D, f"{prog}_{label.replace(' ', '_')}.wav")
        run_child(cathar_cmd(inp, out, "dehum_adaptive", 0, 8, chunk=chunk))
        _, y = align(ref, read_wav(out))
        rows.append({"programme": prog, "variant": label, "sdr": round(si_sdr(ref, y), 2),
                     "sdr_in": round(si_sdr(ref, src), 2), "hum_residual_db": round(float(residual(y)), 2),
                     "hum_in_db": round(float(residual(src)), 2)})
        print(rows[-1], flush=True)
save("chunk_hum.json", rows)
