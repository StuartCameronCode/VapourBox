"""Every number in the report: upstream's deep-filter 0.5.6 against
VapourBox's build of it (the float-output patch), on speech from
small_clip.mp4 made hot and made to fade. Writes data/measure.json.

Environment: see env.sh (FFMPEG, CLIP, DFN_STOCK, DFN_FLOAT, WORK).
"""
import json
import os
import struct
import subprocess

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
FF = os.environ["FFMPEG"]
STOCK = os.environ["DFN_STOCK"]
FLOAT = os.environ["DFN_FLOAT"]
WORK = os.environ["WORK"]
SR = 48000
STEP = 32768.0  # one 16-bit step, as FFmpeg reads s16 (value / 32768)


def db(x):
    return float(20 * np.log10(x)) if x > 0 else -600.0


def read(path):
    """Any audio file as float64 frames x 2 (FFmpeg's decode, exact for s16/f32 WAV)."""
    out = subprocess.run([FF, "-v", "error", "-i", path, "-f", "f32le", "-c:a", "pcm_f32le", "-"],
                         capture_output=True, check=True).stdout
    return np.frombuffer(out, dtype="<f4").reshape(-1, 2).astype(np.float64)


def codec(path):
    """The WAV's sample format from its fmt chunk, named as FFmpeg names it."""
    buf = open(path, "rb").read()
    pos = 12
    while pos + 8 <= len(buf):
        cid, size = buf[pos:pos + 4], struct.unpack("<I", buf[pos + 4:pos + 8])[0]
        if cid == b"fmt ":
            tag, bits = struct.unpack("<H", buf[pos + 8:pos + 10])[0], struct.unpack("<H", buf[pos + 22:pos + 24])[0]
            if tag == 0xFFFE:  # WAVE_FORMAT_EXTENSIBLE (hound writes float so): the sub-format
                tag = struct.unpack("<H", buf[pos + 32:pos + 34])[0]
            return {(1, 16): "pcm_s16le", (3, 32): "pcm_f32le"}.get((tag, bits), f"tag {tag}, {bits} bits")
        pos += 8 + size + (size & 1)
    return "unknown"


def write_f32(path, x):
    data = x.astype("<f4").tobytes()
    fmt = struct.pack("<HHIIHH", 3, 2, SR, SR * 8, 8, 32)
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 4 + 8 + 16 + 8 + len(data)) + b"WAVE")
        f.write(b"fmt " + struct.pack("<I", 16) + fmt + b"data" + struct.pack("<I", len(data)) + data)


def run(binary, src, tag, atten):
    """deep-filter as the worker runs it (-D, -a <atten>); returns (samples, codec)."""
    out_dir = os.path.join(WORK, f"{tag}_a{atten}")
    os.makedirs(out_dir, exist_ok=True)
    subprocess.run([binary, "-D", "-a", str(atten), "-o", out_dir, src], capture_output=True, check=True)
    out = os.path.join(out_dir, os.path.basename(src))
    return read(out), codec(out)


def upstream_quantise(y):
    """upstream's write_wav_arr2: (s * i16::MAX) as i16 — saturating, toward zero."""
    return np.clip(np.trunc(y * 32767), -32768, 32767) / STEP


def windows(ref, test, seconds=2):
    """Per window: the float output's level, the SNR of `test` against it, and test's share of zeros."""
    rows = []
    n = min(len(ref), len(test))
    for w in range(0, n - SR, seconds * SR):
        s = slice(w, w + seconds * SR)
        lvl = np.sqrt(np.mean(ref[s] ** 2))
        err = np.sqrt(np.mean((test[s] - ref[s]) ** 2))
        rows.append({"start_s": w // SR, "level_dbfs": round(db(lvl), 1),
                     "snr_db": round(db(lvl) - db(err), 1) if lvl > 0 and err > 0 else None,
                     "zeros_pct": round(float(np.mean(test[s] == 0)) * 100, 1)})
    return rows


def main():
    os.makedirs(WORK, exist_ok=True)
    os.makedirs(DATA, exist_ok=True)
    speech_path = os.path.join(WORK, "speech.wav")
    # 20 s of small_clip.mp4 from 5 s: its speech (the rest of the clip is music).
    subprocess.run([FF, "-v", "error", "-y", "-ss", "5", "-t", "20", "-i", os.environ["CLIP"], "-vn",
                    "-ac", "2", "-ar", str(SR), "-c:a", "pcm_f32le", speech_path], check=True)
    sp = read(speech_path)
    base = sp / np.abs(sp).max()
    hiss = np.random.default_rng(1).standard_normal(sp.shape) * 10 ** (-54 / 20)
    n = len(base)
    fixtures = {
        # Peaks at +4 dBFS: what a hot source, a channel fix or declipping can hand on.
        "hot": base * 10 ** (4 / 20) + hiss,
        # The whole programme fading by 60 dB from speech peaking at -12 dBFS.
        "fade": (base * 10 ** (-12 / 20) + hiss) * (10 ** (np.linspace(0, -60, n) / 20))[:, None],
    }
    paths = {}
    for name, x in fixtures.items():
        paths[name] = os.path.join(WORK, name + ".wav")
        write_f32(paths[name], x)
    res = {"input": {"clip": "Tests/TestResources/small_clip.mp4, 5–25 s", "rate": SR, "channels": 2,
                     "hiss_dbfs_rms": -54}}

    # 1. Clipping: the hot speech.
    ys, cs = run(STOCK, paths["hot"], "stock_hot", 100)
    yf, cf = run(FLOAT, paths["hot"], "float_hot", 100)
    m = min(len(ys), len(yf))
    ys, yf = ys[:m], yf[:m]
    q = upstream_quantise(yf)
    res["hot"] = {
        "input_peak_dbfs": round(db(np.abs(fixtures["hot"]).max()), 2),
        "stock_codec": cs, "float_codec": cf,
        "stock_peak_dbfs": round(db(np.abs(ys).max()), 2),
        "float_peak_dbfs": round(db(np.abs(yf).max()), 2),
        "stock_pinned": int(np.sum(np.abs(ys) >= 32767 / STEP)),
        "float_over_0dbfs": int(np.sum(np.abs(yf) > 1.0)),
        "float_quantised_differs": int(np.sum(q != ys)),
        "float_quantised_max_diff_steps": float(np.abs(q - ys).max() * STEP),
        "samples": int(ys.size),
    }
    i = int(np.argmax(np.abs(yf[:, 0])))
    res["hot"]["zoom"] = {"centre": i, "stock": ys[i - 96:i + 96, 0].tolist(), "float": yf[i - 96:i + 96, 0].tolist()}

    # 2. The 16-bit floor: the fade, at -a 100 (the default) and -a 24.
    res["fade"] = {}
    for atten in (100, 24):
        ys, _ = run(STOCK, paths["fade"], "stock_fade", atten)
        yf, _ = run(FLOAT, paths["fade"], "float_fade", atten)
        m = min(len(ys), len(yf))
        ys, yf = ys[:m], yf[:m]
        res["fade"][f"a{atten}"] = {
            "stock_equals_float_quantised": bool(np.array_equal(upstream_quantise(yf), ys)),
            "windows": windows(yf, ys),
        }

    # 3. Headroom scaling (rejected): the hot speech 6 dB down, doubled after,
    # against the unscaled run, both through the float build, where neither clips.
    full, _ = run(FLOAT, paths["hot"], "float_hot", 100)
    half_path = os.path.join(WORK, "hot_m6.wav")
    write_f32(half_path, fixtures["hot"] * 0.5)
    half, _ = run(FLOAT, half_path, "float_hot_m6", 100)
    m = min(len(full), len(half))
    a, b = full[:m], 2 * half[:m]
    mask = (np.abs(a) < 0.9) & (np.abs(b) < 0.9)
    d = a[mask] - b[mask]
    res["headroom"] = {"sdr_db": round(db(np.sqrt(np.sum(a[mask] ** 2))) - db(np.sqrt(np.sum(d ** 2))), 1),
                       "max_diff_steps": round(float(np.abs(d).max() * STEP))}

    # 4. Converting to 16-bit before deep-filter and back after (rejected).
    res["roundtrip"] = {}
    for name, atten in (("hot", 100), ("fade", 24)):
        s16 = os.path.join(WORK, name + "_s16.wav")
        subprocess.run([FF, "-v", "error", "-y", "-i", paths[name], "-c:a", "pcm_s16le", s16], check=True)
        ref, _ = run(FLOAT, paths[name], "float_" + name, atten)
        today, _ = run(STOCK, paths[name], "stock_" + name, atten)
        rt, _ = run(STOCK, s16, "rt_" + name, atten)
        m = min(len(ref), len(today), len(rt))
        ref, today, rt = ref[:m], today[:m], rt[:m]
        entry = {}
        for label, y in (("today", today), ("roundtrip", rt)):
            entry[label] = {"pinned": int(np.sum(np.abs(y) >= 32767 / STEP)),
                            "peak_dbfs": round(db(np.abs(y).max()), 2),
                            "max_dev_steps": round(float(np.abs(y - ref).max() * STEP))}
            if name == "fade":
                entry[label]["windows"] = windows(ref, y, seconds=4)
        entry["float_peak_dbfs"] = round(db(np.abs(ref).max()), 2)
        res["roundtrip"][name] = entry

    with open(os.path.join(DATA, "measure.json"), "w") as f:
        json.dump(res, f, indent=1)
    print(json.dumps({k: v for k, v in res.items() if k not in ("fade",)}, indent=1)[:3000])


if __name__ == "__main__":
    main()
