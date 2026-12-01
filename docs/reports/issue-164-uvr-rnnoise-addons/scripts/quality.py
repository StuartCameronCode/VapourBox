"""Every denoiser on every programme and noise class; data/quality.json.

Per (programme, noise, candidate), as task #147's quality.py measures them:
  lag, length        samples late against the reference / frames added
  sdr, sdr_in        SI-SDR (dB) of the aligned output / of the noisy input
  noise_removed_db,  ventura8's two figures (quiet frames / loud frames,
  programme_dev_db   300-3400 Hz), after gain-matching on the loud frames
  clean_sdr          SI-SDR when run on the clean reference instead
  quiet_*            programme that is quiet but audible above the noise:
                     kept, or gated away (quiet_programme below)

REUSE_OUTPUTS=1 measures the outputs an earlier run left in $WORK instead of
rendering them again (their "secs" are then null).

Candidates: the worker's afftdn as AudioPlan builds it (measured floor,
25 ms trimmed), DeepFilterNet (the add-on) at the pass's default attenuation
(100) and at 30 down to 6 dB, arnndn with each of the six RNNoise models
(mix 1) and the original model at mix 0.75 / 0.5 / 0.25, UVR-DeNoise (UVR's
aggression 5, and 10) and -Lite (ONNX + NumPy, CPU), and the
48 -> 44.1 -> 48 kHz resampling UVR needs, on its own.
"""
import json
import os
import sys

import numpy as np

from lib import (DEEP_FILTER, FX, MODELS, OUT, RATE, align, ffmpeg_filter, read_wav, run_child, save,
                 si_sdr, two_sided, worker_afftdn)

HERE = os.path.dirname(os.path.abspath(__file__))
PROGS = ["speech", "music", "tone"]
NOISES = ["hiss", "room"]
RNN = ["std", "bd", "cb", "lq", "mp", "sh"]


def candidates(src_path):
    from lib import read_wav as rw
    src = rw(src_path)
    c = [("afftdn nr=12 (worker default)", "ff", worker_afftdn(src, 12)),
         ("afftdn nr=24", "ff", worker_afftdn(src, 24))]
    if DEEP_FILTER:
        c += [("DeepFilterNet -a 100 (pass default)", "dfn", 100)]
        c += [(f"DeepFilterNet -a {a}", "dfn", a) for a in (30, 24, 18, 12, 6)]
    c += [(f"arnndn {m}", "ff", f"arnndn=m={os.path.join(MODELS, m + '.rnnn')}") for m in RNN]
    c += [(f"arnndn std mix={m}", "ff", f"arnndn=m={os.path.join(MODELS, 'std.rnnn')}:mix={m}") for m in (0.75, 0.5, 0.25)]
    c += [("UVR-DeNoise", "uvr", "UVR-DeNoise"),
          ("UVR-DeNoise aggression 10", "uvr", ("UVR-DeNoise", 10)),
          ("UVR-DeNoise-Lite", "uvr", "UVR-DeNoise-Lite"),
          ("44.1 kHz round trip only", "ff", "aresample=44100,aresample=48000")]
    return c


def render(kind, payload, inp, tag):
    out = os.path.join(OUT, f"{tag}.wav")
    if os.environ.get("REUSE_OUTPUTS"):  # re-measure an earlier run's outputs
        done = os.path.join(OUT, tag + "_dfn", os.path.basename(inp)) if kind == "dfn" else out
        if os.path.exists(done):
            return read_wav(done), None
    if kind == "ff":
        dt, _ = run_child(ffmpeg_filter(inp, out, payload))
    elif kind == "dfn":
        d = os.path.join(OUT, tag + "_dfn")
        os.makedirs(d, exist_ok=True)
        dt, _ = run_child([DEEP_FILTER, "-D", "-a", str(payload), "-o", d, inp])
        out = os.path.join(d, os.path.basename(inp))
    elif kind == "uvr":
        model, aggr = payload if isinstance(payload, tuple) else (payload, None)
        cmd = [sys.executable, os.path.join(HERE, "uvr_run.py"), inp, out, model]
        dt, _ = run_child(cmd + (["--aggression", str(aggr)] if aggr is not None else []))
    return read_wav(out), dt


def quiet_programme(ref, y, noise, win=RATE // 20):
    """What happens to programme that is quiet but audible above the noise:
    over 50 ms windows where the clean reference is below -30 dBFS but at
    least 3 dB above the added noise in the same window (programme at or
    under the noise can't be told from it, so no denoiser is asked to keep
    it), the median of the output's level minus the reference's (noise left
    in reads above 0, programme gated away far below), and the share of those
    windows more than 10 dB below the reference. ventura8's figures miss
    this: their deviation is measured in loud frames, their noise in the
    quietest fifth."""
    def levels(x):
        m = x.mean(axis=1).astype(np.float64)
        n = len(m) // win
        return 10 * np.log10((m[:n * win].reshape(n, win) ** 2).mean(axis=1) + 1e-20)
    lr, ly, ln = levels(ref), levels(y), levels(noise)
    sel = (lr < -30) & (lr - ln >= 3)
    if not sel.any():
        return None, None, 0.0
    d = ly[sel] - lr[sel]
    return float(np.median(d)), float((d < -10).mean()), float(sel.mean())


def measure(ref, src, out):
    lag, y = align(ref, out)
    _, ys = align(ref, src)
    rem, dev = two_sided(ref, src, y)
    n = min(len(ref), len(src))
    noise = src[:n] - ref[:n]
    qmed, qgated, qshare = quiet_programme(ref[:n], y[:n], noise)
    qmed_in, qgated_in, _ = quiet_programme(ref[:n], ys[:n], noise)
    r2 = lambda v, n: None if v is None else round(v, n)  # noqa: E731
    return {"quiet_level_db": r2(qmed, 2), "quiet_level_in_db": r2(qmed_in, 2),
            "quiet_gated_share": r2(qgated, 3), "quiet_gated_share_in": r2(qgated_in, 3),
            "quiet_window_share": round(qshare, 3),"lag": lag, "length": int(len(out) - len(src)), "sdr": round(si_sdr(ref, y), 2),
            "sdr_in": round(si_sdr(ref, ys), 2), "noise_removed_db": round(rem, 2),
            "programme_dev_db": round(dev, 2)}


def main():
    rows = []
    for prog in PROGS:
        ref_path = os.path.join(FX, f"{prog}_ref.wav")
        ref = read_wav(ref_path)
        for noise in NOISES:
            inp = os.path.join(FX, f"{prog}_{noise}.wav")
            src = read_wav(inp)
            for label, kind, payload in candidates(inp):
                tag = f"q_{prog}_{noise}_" + "".join(ch if ch.isalnum() else "_" for ch in label)
                out, dt = render(kind, payload, inp, tag)
                row = {"programme": prog, "noise": noise, "candidate": label, "kind": kind, "secs": None if dt is None else round(dt, 3)}
                row.update(measure(ref, src, out))
                if noise == NOISES[0]:
                    # The clean reference through the same candidate (afftdn
                    # measures its floor on the input it is given).
                    cp = worker_afftdn(ref, 12 if "nr=12" in label else 24) if label.startswith("afftdn") else payload
                    cout, _ = render(kind, cp, ref_path, tag + "_clean")
                    _, cy = align(ref, cout)
                    row["clean_sdr"] = round(si_sdr(ref, cy), 2)
                rows.append(row)
                print(json.dumps(row), flush=True)
    save("quality.json", rows)


if __name__ == "__main__":
    main()
