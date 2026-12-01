"""What ffmpeg's arnndn does with its input, measured on the bundled ffmpeg:
the rate it runs at, how it treats channels, its delay and length, what
`mix` does, and whether two runs agree. Writes data/rnnoise_facts.json.
"""
import hashlib
import os
import subprocess

import numpy as np

from lib import FFMPEG, FX, MODELS, OUT, RATE, align, read_wav, run_child, save, write_f32

STD = os.path.join(MODELS, "std.rnnn")


def arnndn(inp, out, model=STD, mix=None, threads=None, extra=""):
    af = f"arnndn=m={model}" + (f":mix={mix}" if mix is not None else "") + extra
    cmd = [FFMPEG, "-hide_banner", "-nostdin", "-v", "error", "-y"]
    if threads is not None:
        cmd += ["-filter_threads", str(threads)]
    cmd += ["-i", inp, "-af", af, "-c:a", "pcm_f32le", out]
    run_child(cmd)
    return out


def probe_rate(path):
    r = subprocess.run([FFMPEG.replace("ffmpeg/ffmpeg", "ffmpeg/ffprobe"), "-v", "error", "-show_entries",
                        "stream=sample_rate,channels", "-of", "csv=p=0", path],
                       capture_output=True, text=True, check=True)
    return r.stdout.strip()


def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


def lag_between(a, b, max_lag=4800):
    """Samples b is late against a (integer, mono cross-correlation)."""
    lag, _ = align(a, b, max_lag)
    return lag


def main():
    facts = {}
    src = os.path.join(FX, "speech_hiss.wav")
    x = read_wav(src)

    # Rate: feed 44.1 kHz and 32 kHz; ask ffmpeg's graph what it inserted.
    for rate in (44100, 32000):
        r_in = os.path.join(OUT, f"rn_in_{rate}.wav")
        run_child([FFMPEG, "-v", "error", "-y", "-i", src, "-ar", str(rate), "-c:a", "pcm_f32le", r_in])
        r_out = arnndn(r_in, os.path.join(OUT, f"rn_out_{rate}.wav"))
        v = subprocess.run([FFMPEG, "-hide_banner", "-nostdin", "-v", "verbose", "-i", r_in, "-af",
                            f"arnndn=m={STD}", "-f", "null", "-"], capture_output=True, text=True).stderr
        inserted = [l.strip() for l in v.splitlines() if "auto_aresample" in l or "auto-inserting" in l.lower()]
        facts[f"input_{rate}"] = {"output_stream": probe_rate(r_out), "graph_lines": inserted[:4]}

    # Delay and length at 48 kHz: against the input itself (the output is the
    # input with noise removed, so cross-correlation finds the shift).
    out = arnndn(src, os.path.join(OUT, "rn_std.wav"))
    y = read_wav(out)
    facts["lag_samples_vs_input"] = lag_between(x, y)
    facts["length_change"] = int(len(y) - len(x))
    # Same on a click train in silence: where does a click come out?
    n = RATE * 2
    clicks = np.zeros((n, 2), np.float32)
    for p in range(RATE // 4, n - RATE // 4, RATE // 4):
        clicks[p:p + 48] += 0.5 * np.exp(-np.arange(48) / 14.4)[:, None]
    cin = os.path.join(OUT, "rn_clicks.wav")
    write_f32(cin, clicks)
    cy = read_wav(arnndn(cin, os.path.join(OUT, "rn_clicks_out.wav")))
    facts["lag_samples_click_train"] = lag_between(clicks, cy)
    facts["click_train_out_peak"] = float(np.abs(cy).max())

    # Channels: one silent channel; identical channels.
    one = x.copy()
    one[:, 1] = 0
    p1 = os.path.join(OUT, "rn_onech.wav")
    write_f32(p1, one)
    y1 = read_wav(arnndn(p1, os.path.join(OUT, "rn_onech_out.wav")))
    facts["silent_channel_out_peak"] = float(np.abs(y1[:, 1]).max())
    facts["left_equal_to_stereo_run_left"] = bool(np.array_equal(y1[:, 0], y[:, 0]))
    same = np.repeat(x[:, :1], 2, axis=1)
    p2 = os.path.join(OUT, "rn_same.wav")
    write_f32(p2, same)
    y2 = read_wav(arnndn(p2, os.path.join(OUT, "rn_same_out.wav")))
    facts["identical_channels_stay_identical"] = bool(np.array_equal(y2[:, 0], y2[:, 1]))

    # mix: is it a blend of the wet output and the input (delayed by the lag)?
    lag = facts["lag_samples_vs_input"]
    dry = np.zeros_like(x)
    if lag >= 0:
        dry[lag:] = x[:len(x) - lag]
    mix_rows = []
    for m in (1, 0.5, 0, -0.5, -1):
        ym = read_wav(arnndn(src, os.path.join(OUT, f"rn_mix_{m}.wav"), mix=m))
        k = min(len(ym), len(y), len(dry))
        blend = m * y[:k] + (1 - m) * dry[:k]
        mix_rows.append({"mix": m,
                         "max_abs_vs_blend_with_delayed_input": float(np.abs(ym[:k] - blend).max()),
                         "max_abs_vs_blend_with_undelayed_input": float(np.abs(ym[:k] - (m * y[:k] + (1 - m) * x[:k])).max()),
                         # Below 0: the removed part (delayed input minus output), scaled by -mix?
                         "max_abs_vs_removed_part": float(np.abs(ym[:k] - (-m) * (dry[:k] - y[:k])).max()) if m < 0 else None,
                         "rms_db": float(20 * np.log10(np.sqrt((ym.astype(np.float64) ** 2).mean()) + 1e-20))})
    facts["mix"] = mix_rows

    # Determinism: twice with default threads, once with one filter thread.
    a = arnndn(src, os.path.join(OUT, "rn_det_a.wav"))
    b = arnndn(src, os.path.join(OUT, "rn_det_b.wav"))
    c = arnndn(src, os.path.join(OUT, "rn_det_c.wav"), threads=1)
    facts["deterministic_two_runs"] = sha(a) == sha(b)
    facts["same_with_one_filter_thread"] = sha(a) == sha(c)
    for k, v in facts.items():
        print(k, v)
    save("rnnoise_facts.json", facts)


if __name__ == "__main__":
    main()
