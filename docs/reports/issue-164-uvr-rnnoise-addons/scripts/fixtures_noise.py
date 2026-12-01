"""A second noise class beside task #147's pink hiss (its fixtures.py builds
$WORK/fx first; run that, then this). Writes {speech,music,tone}_room.wav.

"room": what a camcorder or a VHS deck's microphone records besides the
programme, rather than tape hiss. Low-passed pink noise (a 1.5 kHz one-pole:
fans, air conditioning, traffic) plus a little broadband hiss, its level
following a slow random envelope (+-6 dB over 2-6 s), mean -40 dBFS RMS
(17 dB below the programme). Non-stationary, as stationary-noise estimators
(afftdn) handle worst and speech models are trained on. Synthetic, seed 1530.
"""
import os

import numpy as np

from lib import FX, RATE, read_wav, write_f32

SECS = 14
N = SECS * RATE


def pink(n, ch, rng):
    w = rng.standard_normal((n, ch))
    f = np.fft.rfftfreq(n, 1 / RATE)
    p = np.fft.irfft(np.fft.rfft(w, axis=0) * (1 / np.sqrt(np.maximum(f, 20.0)))[:, None], n, axis=0)
    return p / p.std()


def one_pole_lowpass(x, fc):
    a = np.exp(-2 * np.pi * fc / RATE)
    y = np.empty_like(x)
    acc = np.zeros(x.shape[1])
    for i in range(len(x)):  # 14 s: fine in a probe
        acc = (1 - a) * x[i] + a * acc
        y[i] = acc
    return y


def envelope(n, rng):
    """Smooth random level in dB, +-6, with knots every 2-6 s."""
    knots = [0]
    while knots[-1] < n:
        knots.append(knots[-1] + int(rng.uniform(2, 6) * RATE))
    levels = rng.uniform(-6, 6, len(knots))
    return 10 ** (np.interp(np.arange(n), knots, levels) / 20)


def main():
    rng = np.random.default_rng(1530)
    for name in ("speech", "music", "tone"):
        ref = read_wav(os.path.join(FX, f"{name}_ref.wav"))
        room = one_pole_lowpass(pink(N, 2, rng), 1500.0)
        room = room / room.std() + 0.25 * pink(N, 2, rng)
        room *= envelope(N, rng)[:, None]
        room *= 10 ** (-40 / 20) / np.sqrt((room ** 2).mean())
        write_f32(os.path.join(FX, f"{name}_room.wav"), ref + room)
    print("room noise fixtures in", FX)


if __name__ == "__main__":
    main()
