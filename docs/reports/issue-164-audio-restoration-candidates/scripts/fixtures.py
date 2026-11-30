"""Build the clean references and the defective copies (into $WORK/fx).

Programme (14 s, 48 kHz stereo, RMS -23 dBFS):
  speech  small_clip.mp4 5-19 s (the only speech in the clip)
  music   small_clip.mp4 40-54 s
  tone    a 1 kHz sine at -20 dBFS over the music at -12 dB (dewow's best case:
          a stable reference pitch, as on a transfer with a test tone)

Each defect is injected on its own, with the ground truth kept in
$WORK/fx/meta.json. Seeds are fixed.
"""
import json
import os

import numpy as np

from common import RATE, REPO, WORK, decode, write_f32

FX = os.path.join(WORK, "fx")
os.makedirs(FX, exist_ok=True)
SECS = 14
N = SECS * RATE
CLIP = os.path.join(REPO, "Tests", "TestResources", "small_clip.mp4")


def rms_db(x):
    return 20 * np.log10(np.sqrt((x.astype(np.float64) ** 2).mean()) + 1e-20)


def at_level(x, db):
    return (x * 10 ** ((db - rms_db(x)) / 20)).astype(np.float32)


# small_clip.mp4 carries mains hum of its own (50 and 60 Hz lines 20-23 dB
# above their neighbours in the speech, 7-14 dB in the music), which would
# count as "programme" against every hum remover. Narrow notches take it out of
# the references; nothing else in the programme is touched.
OWN_HUM = ",".join(f"bandreject=f={f}:width_type=q:w=30" for f in (50, 60, 100, 120, 150, 180))


def programme():
    speech = at_level(decode(CLIP, ss=5, t=SECS, af=OWN_HUM)[:N], -23)
    music = at_level(decode(CLIP, ss=40, t=SECS, af=OWN_HUM)[:N], -23)
    t = np.arange(N) / RATE
    sine = (10 ** (-20 / 20) * np.sqrt(2) * np.sin(2 * np.pi * 1000 * t)).astype(np.float32)
    tone = sine[:, None] + at_level(music, -35)
    return {"speech": speech, "music": music, "tone": tone.astype(np.float32)}


def pink(n, ch, rng):
    """Pink noise by 1/f shaping in the frequency domain."""
    w = rng.standard_normal((n, ch))
    f = np.fft.rfftfreq(n, 1 / RATE)
    shape = 1 / np.sqrt(np.maximum(f, 20.0))
    p = np.fft.irfft(np.fft.rfft(w, axis=0) * shape[:, None], n, axis=0)
    return p / p.std()


def frac_delay(x, d):
    """Delay x (1-D) by d samples (fractional), circularly, via FFT."""
    n = len(x)
    f = np.fft.rfftfreq(n)
    return np.fft.irfft(np.fft.rfft(x) * np.exp(-2j * np.pi * f * d), n)


def warp(x, speed):
    """Play x at a time-varying speed (as a tape transport would): output
    sample i reads x at phi(i) = cumulative sum of speed."""
    phi = np.cumsum(speed) - speed[0]
    idx = np.arange(len(x))
    return np.stack([np.interp(phi, idx, x[:, c]) for c in range(x.shape[1])], axis=1)


def hum(n, base, rng, wander):
    """Mains hum: base + 7 harmonics (-35 dBFS fundamental, odd harmonics
    stronger, as a rectifier buzz), optionally wandering ±wander with a slow
    tape-speed curve."""
    t = np.arange(n) / RATE
    speed = 1 + wander * np.sin(2 * np.pi * 0.3 * t + 0.4)
    phase = 2 * np.pi * base * np.cumsum(speed) / RATE
    amps = {1: -35, 2: -45, 3: -40, 4: -52, 5: -46, 6: -58, 7: -50, 8: -62}
    h = sum(10 ** (a / 20) * np.sqrt(2) * np.sin(k * phase + rng.uniform(0, 6.28))
            for k, a in amps.items())
    return np.stack([h, h * 0.9], axis=1)


def main():
    rng = np.random.default_rng(164)
    progs = programme()
    meta = {}
    for name, ref in progs.items():
        write_f32(os.path.join(FX, f"{name}_ref.wav"), ref)
        m = meta[name] = {}

        # Hiss: pink, -43 dBFS (20 dB below the programme), different per channel.
        hiss = ref + 10 ** (-43 / 20) * pink(N, 2, rng)
        write_f32(os.path.join(FX, f"{name}_hiss.wav"), hiss)

        # Hum: 50 Hz series, steady and wandering ±0.5 % (tape speed).
        write_f32(os.path.join(FX, f"{name}_hum.wav"), ref + hum(N, 50, rng, 0.0))
        write_f32(os.path.join(FX, f"{name}_humwander.wav"), ref + hum(N, 50, rng, 0.005))

        # Clicks: 40 decaying impulses (0.3 ms), 0.2-0.6 FS, random sign.
        pos = np.sort(rng.choice(np.arange(RATE // 2, N - RATE // 2), 40, replace=False))
        clicks = np.zeros((N, 2))
        k = np.arange(48)
        shape = np.exp(-k / 14.4)
        for p in pos:
            a = rng.uniform(0.2, 0.6) * rng.choice([-1, 1])
            clicks[p:p + 48, 0] += a * shape
            clicks[p:p + 48, 1] += a * shape * 0.8
        write_f32(os.path.join(FX, f"{name}_clicks.wav"), ref + clicks)
        m["clicks"] = pos.tolist()

        # Ticks: 40 one- or two-sample spikes (digital errors, the narrowest
        # vinyl ticks), 0.2-0.6 FS.
        tpos = np.sort(rng.choice(np.arange(RATE // 2, N - RATE // 2), 40, replace=False))
        ticks = np.zeros((N, 2))
        for p in tpos:
            a = rng.uniform(0.2, 0.6) * rng.choice([-1, 1])
            ticks[p:p + int(rng.integers(1, 3))] += a
        write_f32(os.path.join(FX, f"{name}_ticks.wav"), ref + ticks)
        m["ticks"] = tpos.tolist()

        # Clipping: the reference raised 12 dB, then hard-clipped at its own
        # 95th-percentile peak... the truth is the raised, unclipped signal.
        loud = ref * 4.0
        thr = float(np.percentile(np.abs(loud), 99.5))
        write_f32(os.path.join(FX, f"{name}_clipref.wav"), loud)
        write_f32(os.path.join(FX, f"{name}_clip.wav"), np.clip(loud, -thr, thr))
        m["clip_threshold"] = thr

        # Wow & flutter: 0.5 Hz ±0.3 % plus 6 Hz ±0.1 %.
        t = np.arange(N) / RATE
        speed = 1 + 0.003 * np.sin(2 * np.pi * 0.5 * t) + 0.001 * np.sin(2 * np.pi * 6 * t)
        write_f32(os.path.join(FX, f"{name}_wow.wav"), warp(ref, speed))

        # Azimuth: right channel 0.3 ms (14.4 samples) late.
        az = ref.astype(np.float64).copy()
        az[:, 1] = frac_delay(az[:, 1], 14.4)
        write_f32(os.path.join(FX, f"{name}_azimuth.wav"), az)

        # Dropouts: 12 runs of 5-40 ms, zeroed (digital) or 20 dB down (tape).
        starts = np.sort(rng.choice(np.arange(RATE, N - RATE, RATE // 4), 12, replace=False))
        lens = rng.integers(RATE * 5 // 1000, RATE * 40 // 1000, 12)
        zero = ref.astype(np.float64).copy()
        down = ref.astype(np.float64).copy()
        for s, ln in zip(starts, lens):
            zero[s:s + ln] = 0.0
            down[s:s + ln] *= 0.1
        write_f32(os.path.join(FX, f"{name}_dropzero.wav"), zero)
        write_f32(os.path.join(FX, f"{name}_dropdown.wav"), down)
        m["dropouts"] = [[int(s), int(ln)] for s, ln in zip(starts, lens)]

        # Crackle: 300 small impulses a second, -50..-30 dBFS, 2-4 samples.
        cr = np.zeros((N, 2))
        cpos = rng.integers(0, N - 4, 300 * SECS)
        for p in cpos:
            a = 10 ** (rng.uniform(-50, -30) / 20) * rng.choice([-1, 1])
            ln = rng.integers(2, 5)
            cr[p:p + ln] += a
        write_f32(os.path.join(FX, f"{name}_crackle.wav"), ref + cr)

        # Everything at once (the VHS chain comparison): hiss, wandering hum,
        # clicks, clipping and tape dropouts on one copy.
        allx = np.clip(ref * 2.0 + 10 ** (-43 / 20) * pink(N, 2, rng)
                       + hum(N, 50, rng, 0.005) + clicks, -thr / 2, thr / 2)
        for s, ln in zip(starts, lens):
            allx[s:s + ln] *= 0.1
        write_f32(os.path.join(FX, f"{name}_allref.wav"), ref * 2.0)
        write_f32(os.path.join(FX, f"{name}_all.wav"), allx)

    # dewow's own documented case: a lone sustained tone (1 kHz, -20 dBFS,
    # identical channels) with the same wow and flutter.
    t = np.arange(N) / RATE
    pure = (10 ** (-20 / 20) * np.sqrt(2) * np.sin(2 * np.pi * 1000 * t))
    pure = np.stack([pure, pure], axis=1)
    speed = 1 + 0.003 * np.sin(2 * np.pi * 0.5 * t) + 0.001 * np.sin(2 * np.pi * 6 * t)
    write_f32(os.path.join(FX, "puretone_ref.wav"), pure)
    write_f32(os.path.join(FX, "puretone_wow.wav"), warp(pure, speed))
    meta["puretone"] = {}

    with open(os.path.join(FX, "meta.json"), "w") as f:
        json.dump(meta, f)
    print("fixtures in", FX)


if __name__ == "__main__":
    main()
