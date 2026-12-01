"""Quality (§6): the gated detector + inpaint_gap against cathar's own
inpaint_auto and no repair, on #147's dropout fixtures (12 zeroed runs of
5-40 ms in speech, music and a tone; the same 12 runs 20 dB down for a tape
dropout), on whole-frame DV errors, and on clean sound.

Writes data/quality.json.
"""
import os

import numpy as np

from common import (RATE, RULE_ARGS, WORK, probe, programmes, read_f32, render, save, si_sdr, write_f32)

W = os.path.join(WORK, "quality")
os.makedirs(W, exist_ok=True)


def main():
    rng = np.random.default_rng(164)  # #147's seed and recipe (its fixtures.py)
    progs = programmes()
    n = len(progs["speech"])
    starts = np.sort(rng.choice(np.arange(RATE, n - RATE, RATE // 4), 12, replace=False))
    lens = rng.integers(RATE * 5 // 1000, RATE * 40 // 1000, 12)
    mask = np.zeros(n, bool)
    for s, ln in zip(starts, lens):
        mask[s:s + ln] = True
    rows = []
    for name, ref in progs.items():
        zero = ref.astype(np.float64).copy()
        down = ref.astype(np.float64).copy()
        zero[mask] = 0
        down[mask] *= 0.1
        for defect, x in (("zeroed", zero), ("20 dB down", down), ("clean", ref)):
            src = os.path.join(W, f"{name}_{defect.replace(' ', '')}.wav")
            write_f32(src, x)
            xin = read_f32(src)
            row = {"programme": name, "defect": defect}
            for variant, args in (("gated", ["fill", src, src + ".g.wav", *RULE_ARGS]),
                                  ("cathar inpaint_auto 50 ms", ["auto", src, src + ".a.wav", "50"])):
                info = probe(*args)
                out = read_f32(args[2])
                row[variant] = {
                    "dsdr": round(si_sdr(ref, out) - si_sdr(ref, xin), 2),
                    "gap_sdr": round(si_sdr(ref, out, mask), 2) if defect != "clean" else None,
                    "changed_samples": int((out != xin).sum()),
                    "filled": sum(c["filled"] for c in info["channels"]) if variant == "gated" else None,
                }
            rows.append(row)
            print(row)

    # Real decodes of clean sound: what each changes. small_clip's AAC and the
    # DVB-T MP2 as the worker renders them, and a 16-bit PCM copy of the speech
    # (small_clip decoded to s16, where quiet passages hit exact zero).
    clean = []
    res = os.path.join(os.environ["REPO"], "Tests", "TestResources")
    s16 = os.path.join(W, "speech_s16.wav")
    from common import ff
    ff("-i", os.path.join(W, "speech_clean.wav"), "-c:a", "pcm_s16le", s16)
    for label, src in (("small_clip.mp4 (AAC)", os.path.join(res, "small_clip.mp4")),
                       ("pal-dvbt-fieldcoded-25i.ts (MP2)", os.path.join(res, "pal-dvbt-fieldcoded-25i.ts")),
                       ("speech as 16-bit PCM", s16)):
        wav = render(src, os.path.join(W, "real_" + os.path.basename(src) + ".wav"))
        x = read_f32(wav)
        r = {"source": label, "samples": int(x.size)}
        for variant, args in (("gated", ["fill", wav, wav + ".g.wav", *RULE_ARGS]),
                              ("cathar inpaint_auto 50 ms", ["auto", wav, wav + ".a.wav", "50"])):
            probe(*args)
            r[variant] = int((read_f32(args[2]) != x).sum())
        clean.append(r)
        print(r)
    save("quality.json", {"dropouts": rows, "clean_real": clean,
                          "runs": [[int(s), int(ln)] for s, ln in zip(starts, lens)]})


if __name__ == "__main__":
    main()
