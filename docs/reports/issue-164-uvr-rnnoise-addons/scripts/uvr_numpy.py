"""UVR-DeNoise's signal path in NumPy only: what an add-on on the `ai-runtime`
add-on (ONNX Runtime + NumPy, no librosa, no SciPy) would have to run around
the ONNX network.

A port of UVR's lib_v5 (Anjok07/ultimatevocalremovergui, MIT; the copy in
python-audio-separator 0.49.1, audio_separator/separator/uvr_lib_v5) for the
two models measured here, at UVR's VR defaults (window 512, aggression 5, no
TTA, no post-process, no high-end process), as UVR runs them on Apple Silicon:

  - band split: each band's STFT (librosa's: Hann, centred, zero-padded),
    lower bands resampled down from the band above with
    scipy.signal.resample_poly (librosa's "polyphase");
  - combine_spectrograms: crop and stack the bands, the v5.1 low-pass mask;
  - the network over 512-frame windows stepping 384 (offset 64 each side), its
    input scaled by the whole file's largest magnitude;
  - adjust_aggr, then "No Noise" = (1 - noise mask) * |X| e^{i phase};
  - cmb_spectrogram_to_wave: each band's masks, inverse STFT, resample up,
    sum.

Two choices of UVR's are platform-dependent and pinned here to the ARM ones:
on x86, lib_v5 resamples the output bands with libsamplerate's
"sinc_fastest" instead of polyphase (spec_utils.wav_resolution). The input
is expected at 44.1 kHz (the worker would resample with ffmpeg).

`run(x, net, model)` takes (frames, 2) float32 at 44.1 kHz and a callable
net(batch (1, 2, bins+1, 512) float32) -> noise mask (1, 2, bins+1, 384).
"""
import math

import numpy as np

# The two models' parameters: UVR's vr_network/modelparams/4band_v3.json and
# 1band_sr44100_hl1024.json, and its VR model table's nout/nout_lstm.
PARAMS = {
    "UVR-DeNoise": {
        "nout": 48, "nout_lstm": 128,
        "bins": 672, "sr": 44100, "pre_filter_start": 668, "pre_filter_stop": 672,
        "band": {
            1: {"sr": 7350, "hl": 80, "n_fft": 640, "crop_start": 0, "crop_stop": 85, "lpf_start": 25, "lpf_stop": 53},
            2: {"sr": 7350, "hl": 80, "n_fft": 320, "crop_start": 4, "crop_stop": 87, "hpf_start": 25, "hpf_stop": 12,
                "lpf_start": 31, "lpf_stop": 62},
            3: {"sr": 14700, "hl": 160, "n_fft": 512, "crop_start": 17, "crop_stop": 216, "hpf_start": 48, "hpf_stop": 24,
                "lpf_start": 139, "lpf_stop": 210},
            4: {"sr": 44100, "hl": 480, "n_fft": 960, "crop_start": 78, "crop_stop": 383, "hpf_start": 130, "hpf_stop": 86},
        },
    },
    "UVR-DeNoise-Lite": {
        "nout": 16, "nout_lstm": 128,
        "bins": 1024, "sr": 44100, "pre_filter_start": 1023, "pre_filter_stop": 1024,
        "band": {1: {"sr": 44100, "hl": 1024, "n_fft": 2048, "crop_start": 0, "crop_stop": 1024, "hpf_start": -1}},
    },
}
WINDOW = 512
OFFSET = 64
ROI = WINDOW - 2 * OFFSET
AGGRESSION = 5  # UVR's default, a percentage


# ------------------------------------------------------------------ STFT

def _hann(n):
    return (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n) / n)).astype(np.float32)


def stft(x, n_fft, hop):
    """librosa.stft(x, n_fft, hop): Hann (periodic), centred, zero padding."""
    pad = n_fft // 2
    xp = np.pad(x.astype(np.float32), (pad, pad))
    n = 1 + (len(xp) - n_fft) // hop
    idx = np.arange(n_fft)[None, :] + hop * np.arange(n)[:, None]
    frames = xp[idx] * _hann(n_fft)[None, :]
    return np.fft.rfft(frames, axis=1).T.astype(np.complex64)


def istft(spec, hop):
    """librosa.istft(spec, hop_length=hop) with its defaults."""
    n_fft = 2 * (spec.shape[0] - 1)
    n = spec.shape[1]
    win = _hann(n_fft).astype(np.float64)
    frames = np.fft.irfft(spec.T.astype(np.complex128), n=n_fft, axis=1) * win[None, :]
    length = n_fft + hop * (n - 1)
    y = np.zeros(length)
    wss = np.zeros(length)
    for i in range(n):
        y[i * hop:i * hop + n_fft] += frames[i]
        wss[i * hop:i * hop + n_fft] += win ** 2
    nz = wss > np.finfo(np.float64).tiny
    y[nz] /= wss[nz]
    return y[n_fft // 2:length - n_fft // 2].astype(np.float32)


# ------------------------------------------------------------------ resampling

def _firwin_kaiser(numtaps, cutoff, beta=5.0):
    """scipy.signal.firwin(numtaps, cutoff, window=('kaiser', beta)), low-pass,
    scaled to unit gain at DC."""
    alpha = 0.5 * (numtaps - 1)
    m = np.arange(numtaps) - alpha
    h = cutoff * np.sinc(cutoff * m)
    h *= np.kaiser(numtaps, beta)
    return h / h.sum()


def _upfirdn_len(len_h, n_in, up, down):
    n = n_in + (len_h + (-len_h % up)) // up - 1
    nt = n * up
    return nt // down + bool(nt % down)


def resample_poly(x, up, down):
    """scipy.signal.resample_poly(x, up, down) (Kaiser 5.0, zero padding) along
    axis 0, for the integer ratios the bands use."""
    g = math.gcd(up, down)
    up, down = up // g, down // g
    if up == down == 1:
        return x.copy()
    n_in = x.shape[0]
    n_out = n_in * up // down + bool(n_in * up % down)
    max_rate = max(up, down)
    half_len = 10 * max_rate
    h = _firwin_kaiser(2 * half_len + 1, 1.0 / max_rate) * up
    n_pre_pad = down - half_len % down
    n_post_pad = 0
    n_pre_remove = (half_len + n_pre_pad) // down
    while _upfirdn_len(len(h) + n_pre_pad + n_post_pad, n_in, up, down) < n_out + n_pre_remove:
        n_post_pad += 1
    h = np.concatenate([np.zeros(n_pre_pad), h, np.zeros(n_post_pad)])
    out_len = _upfirdn_len(len(h), n_in, up, down)
    cols = []
    for c in np.atleast_2d(x.T):
        xu = np.zeros(n_in * up)
        xu[::up] = c
        y = np.convolve(xu, h)[::down][:out_len]
        cols.append(y[n_pre_remove:n_pre_remove + n_out])
    y = np.stack(cols, axis=1)
    return y if x.ndim == 2 else y[:, 0]


def resample(x, orig, target):
    """librosa.resample(..., res_type="polyphase"), length fixed to
    ceil(len * target / orig)."""
    if orig == target:
        return x
    g = math.gcd(orig, target)
    y = resample_poly(x, target // g, orig // g)
    n = int(math.ceil(x.shape[0] * target / orig))
    if y.shape[0] > n:
        y = y[:n]
    elif y.shape[0] < n:
        y = np.pad(y, [(0, n - y.shape[0])] + [(0, 0)] * (y.ndim - 1))
    return y


# ------------------------------------------------------------------ masks

def _lp_mask(n_bins, start, stop):
    return np.concatenate([np.ones((start - 1, 1)), np.linspace(1, 0, stop - start + 1)[:, None],
                           np.zeros((n_bins - stop, 1))], axis=0)


def _hp_mask(n_bins, start, stop):
    return np.concatenate([np.zeros((stop + 1, 1)), np.linspace(0, 1, 1 + start - stop)[:, None],
                           np.ones((n_bins - start - 2, 1))], axis=0)


# ------------------------------------------------------------------ the path

def spectrogram(x, mp):
    """loading_mix + combine_spectrograms: (2, bins+1, frames) complex64."""
    bands = mp["band"]
    n = len(bands)
    waves, specs = {}, {}
    for d in range(n, 0, -1):
        bp = bands[d]
        waves[d] = x if d == n else resample(waves[d + 1], bands[d + 1]["sr"], bp["sr"])
        specs[d] = np.stack([stft(waves[d][:, c], bp["n_fft"], bp["hl"]) for c in range(2)])
    frames = min(s.shape[2] for s in specs.values())
    out = np.zeros((2, mp["bins"] + 1, frames), np.complex64)
    off = 0
    for d in range(1, n + 1):
        bp = bands[d]
        h = bp["crop_stop"] - bp["crop_start"]
        out[:, off:off + h] = specs[d][:, bp["crop_start"]:bp["crop_stop"], :frames]
        off += h
    if mp["pre_filter_start"] > 0:
        out *= _lp_mask(out.shape[1], mp["pre_filter_start"], mp["pre_filter_stop"]).astype(np.float32)
    return out


def to_wave(spec, mp):
    """cmb_spectrogram_to_wave for a v5.1 model: (frames, 2) at 44.1 kHz."""
    bands = mp["band"]
    n = len(bands)
    off = 0
    wave = None
    for d in range(1, n + 1):
        bp = bands[d]
        s = np.zeros((2, bp["n_fft"] // 2 + 1, spec.shape[2]), complex)
        h = bp["crop_stop"] - bp["crop_start"]
        s[:, bp["crop_start"]:bp["crop_stop"]] = spec[:, off:off + h]
        off += h
        if d == n:
            if bp.get("hpf_start", -1) > 0:
                s *= _hp_mask(s.shape[1], bp["hpf_start"], bp["hpf_stop"] - 1)
            w = np.stack([istft(s[c], bp["hl"]) for c in range(2)], axis=1)
            wave = w if n == 1 else wave + w
        else:
            sr = bands[d + 1]["sr"]
            if d == 1:
                s *= _lp_mask(s.shape[1], bp["lpf_start"], bp["lpf_stop"])
                wave = resample(np.stack([istft(s[c], bp["hl"]) for c in range(2)], axis=1), bp["sr"], sr)
            else:
                s *= _hp_mask(s.shape[1], bp["hpf_start"], bp["hpf_stop"] - 1)
                s *= _lp_mask(s.shape[1], bp["lpf_start"], bp["lpf_stop"])
                w = np.stack([istft(s[c], bp["hl"]) for c in range(2)], axis=1)
                wave = resample(wave + w, bp["sr"], sr)
    return wave.astype(np.float32)


def noise_mask(mag, net, scale=None):
    """inference_vr's _execute: the network over windows of the padded,
    normalised magnitude; mask (2, bins+1, frames). `scale` is the value the
    input is divided by (UVR: the padded file's largest magnitude)."""
    frames = mag.shape[2]
    pad_l = OFFSET
    pad_r = ROI - frames % ROI + OFFSET
    xp = np.pad(mag, ((0, 0), (0, 0), (pad_l, pad_r)))
    xp = xp / (xp.max() if scale is None else scale)
    patches = (xp.shape[2] - 2 * OFFSET) // ROI
    out = [net(xp[None, :, :, i * ROI:i * ROI + WINDOW].astype(np.float32))[0] for i in range(patches)]
    return np.concatenate(out, axis=2)[:, :, :frames]


def adjust_aggr(mask, mp, aggression=AGGRESSION):
    aggr = aggression / 100 * 2  # "Noise" is not a non-accompaniment stem in UVR
    split = mp["band"][1]["crop_stop"]
    mask = mask.copy()
    mask[:, :split] = np.power(mask[:, :split], 1 + aggr / 3)
    mask[:, split:] = np.power(mask[:, split:], 1 + aggr)
    return mask


def run(x, net, model, scale=None, aggression=AGGRESSION):
    """x: (frames, 2) float32 at 44.1 kHz -> the "No Noise" stem, same rate,
    as many frames as UVR returns (its inverse STFT's length, then cut to the
    input's)."""
    mp = PARAMS[model]
    spec = spectrogram(x, mp)
    mag, phase = np.abs(spec), np.angle(spec)
    mask = adjust_aggr(noise_mask(mag, net, scale), mp, aggression)
    clean = (1 - mask) * mag * np.exp(1j * phase)
    y = to_wave(clean, mp)
    return y[:len(x)]
