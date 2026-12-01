"""Where zero runs come from (§3, §4, §5): dropped audio packets, damaged DV,
digital silences, and the repository's own fixtures, each rendered as the
worker renders sound (common.render) and scanned with the detector.

Writes data/packets.json, data/dv.json, data/silences.json, data/fixtures.json.
"""
import glob
import os
import random
import subprocess

import numpy as np

from common import (FFPROBE, RATE, REPO, RULE_ARGS, START_RULE_ARGS, WORK, ff, programmes,
                    probe_streams, read_f32, render, save, scan, verdicts, write_f32)

W = os.path.join(WORK, "mech")
os.makedirs(W, exist_ok=True)
PROG = programmes()


def lag_coarse_fine(ref, out, at):
    """Cross-correlation by FFT over ±0.2 s, exact to a sample."""
    win, ml = RATE // 2, RATE // 5
    r = ref[at:at + win].mean(axis=1).astype(np.float64)
    lo, hi = max(0, at - ml), min(len(out), at + win + ml)
    o = out[lo:hi].mean(axis=1).astype(np.float64)
    n = 1 << int(np.ceil(np.log2(len(o) + win)))
    c = np.fft.irfft(np.fft.rfft(o, n) * np.conj(np.fft.rfft(r, n)), n)[: len(o) - win + 1]
    return int(np.argmax(c)) + lo - at


# ------------------------------------------------------------------ packets

def packet_samples(path):
    """The most common audio packet length in samples (ffprobe)."""
    out = subprocess.run([FFPROBE, "-v", "error", "-select_streams", "a:0", "-show_entries",
                          "packet=duration_time", "-of", "csv=p=0", path],
                         capture_output=True, text=True, check=True).stdout.split()
    lens = [round(float(v.strip(",")) * RATE) for v in out if v.strip(",") not in ("", "N/A")]
    return max(set(lens), key=lens.count)


def packets():
    """A capture that lost audio packets (timestamp gaps): bursts of k
    consecutive packets dropped once, about 3 s in, from PCM in NUT, AAC in
    MP4 and MP2 in MPEG-TS."""
    music = PROG["music"]
    src = os.path.join(W, "music.wav")
    write_f32(src, music)
    rows = []
    for fmt, codec, ext, extra in [("nut", "pcm_s16le", "nut", []), ("mp4", "aac", "mp4", ["-b:a", "192k"]),
                                   ("mpegts", "mp2", "ts", ["-b:a", "256k"])]:
        base = os.path.join(W, f"pk_base.{ext}")
        ff("-i", src, "-c:a", codec, *extra, "-f", fmt, base)
        ref = read_f32(render(base, os.path.join(W, f"pk_base_{ext}.wav")))
        plen = packet_samples(base)
        first = 3 * RATE // plen
        for k in (1, 2, 3, 4, 5, 6, 10):
            drop = os.path.join(W, f"pk_{ext}_{k}.{ext}")
            ff("-i", base, "-c", "copy", "-bsf:a", f"noise=drop=between(n\\,{first}\\,{first + k - 1})",
               "-f", fmt, drop)
            wav = render(drop, os.path.join(W, f"pk_{ext}_{k}.wav"))
            out = read_f32(wav)
            s = scan(wav)
            long_runs = [r for c in s["channels"] for r in c["runs"] if r[1] >= 48]
            rows.append({
                "container": fmt, "codec": codec, "packet_samples": plen, "packets_dropped": k,
                "dropped_ms": round(1000 * k * plen / RATE, 1),
                "length_change_samples": int(len(out) - len(ref)),
                "zero_runs_ge_1ms": sorted({(r[0], r[1], r[4]) for r in long_runs}),
                # Sound against the intact render 2 s after the drop (- = early).
                "lag_after_ms": round(1000 * lag_coarse_fine(ref, out, (first + k) * plen + 2 * RATE) / RATE, 2),
                "verdicts": verdicts(s),
            })
            print(rows[-1])
    save("packets.json", rows)


# ------------------------------------------------------------------ DV

def dv_damage(src, dst, mode, frames, seqs, frame_bytes, nseq, rnd):
    """Overwrite the sample bytes of every audio DIF block (SCT 3) in the given
    frames and DIF sequences. errcode: 0x8000 (IEC 61834's invalid-sample
    code), zero: 0x0000, garbage: random bytes."""
    d = bytearray(open(src, "rb").read())
    seq_bytes = frame_bytes // nseq
    for f in frames:
        for s in seqs:
            for b in range(seq_bytes // 80):
                i = f * frame_bytes + s * seq_bytes + b * 80
                if d[i] >> 5 != 3:
                    continue
                for k in range(i + 8, i + 80, 2):
                    if mode == "errcode":
                        d[k], d[k + 1] = 0x80, 0x00
                    elif mode == "zero":
                        d[k], d[k + 1] = 0, 0
                    else:
                        d[k], d[k + 1] = rnd.randrange(256), rnd.randrange(256)
    open(dst, "wb").write(d)


def dv():
    rows = []
    rnd = random.Random(152)
    for std, size, rate, fb, nseq, spf in [("pal", "720x576", "25", 144000, 12, 1920),
                                           ("ntsc", "720x480", "30000/1001", 120000, 10, 1601.6)]:
        for prog in ("speech", "music"):
            src_wav = os.path.join(W, f"dv_{prog}.wav")
            write_f32(src_wav, PROG[prog])
            clean = os.path.join(W, f"dv_{std}_{prog}.dv")
            ff("-f", "lavfi", "-i", f"testsrc=size={size}:rate={rate}", "-i", src_wav, "-t", "14",
               "-map", "0:v", "-map", "1:a", "-c:v", "dvvideo", "-pix_fmt", "yuv420p" if std == "pal" else "yuv411p",
               "-c:a", "pcm_s16le", "-ar", "48000", "-f", "dv", clean)
            nframes = os.path.getsize(clean) // fb
            # 16 single damaged frames, at least 8 apart, plus 2 two-frame bursts.
            singles = sorted(rnd.sample(range(10, nframes - 10, 8), 16))
            pairs = [singles[3] + 3, singles[11] + 3]
            frames = singles + [p for q in pairs for p in (q, q + 1)]
            for mode in ("errcode", "zero", "garbage"):
                for part, seqs in (("whole", range(nseq)), ("part", range(3))):
                    dst = os.path.join(W, f"dv_{std}_{prog}_{mode}_{part}.dv")
                    dv_damage(clean, dst, mode, frames, seqs, fb, nseq, rnd)
                    wav = render(dst, dst + ".wav")
                    out = {}
                    for name, rule in (("final", RULE_ARGS), ("start", START_RULE_ARGS)):
                        s = scan(wav, rule)
                        runs = [r for c in s["channels"] for r in c["runs"]]
                        out[name] = {
                            "verdicts": verdicts(s),
                            "runs_ge_1ms": sorted({(r[0], r[1], r[4], r[2], r[3]) for r in runs if r[1] >= 48}),
                        }
                    row = {"standard": std, "programme": prog, "mode": mode, "part": part,
                           "frames_damaged": len(frames), "single_frames": len(singles),
                           "samples_per_frame": spf, **out}
                    rows.append(row)
                    print(std, prog, mode, part, out["final"]["verdicts"])
    save("dv.json", rows)


# ------------------------------------------------------------------ silences

def silences():
    """Digital silence between sounds, as edited, broadcast or gated audio
    carries it, through PCM and the usual lossy codecs."""
    rng = np.random.default_rng(152)
    speech, music = PROG["speech"], PROG["music"]
    gaps_ms = [5, 10, 20, 40, 100, 200]
    rows = []

    def with_gaps(x, kind):
        y = x.astype(np.float64).copy()
        marks = []
        pos = RATE
        for g in gaps_ms:
            for _ in range(2):
                ln = g * RATE // 1000
                if kind == "hard":
                    y[pos:pos + ln] = 0
                elif kind == "fade":
                    f = 30 * RATE // 1000  # 30 ms fades either side
                    y[pos - f:pos] *= np.linspace(1, 0, f)[:, None]
                    y[pos:pos + ln] = 0
                    y[pos + ln:pos + ln + f] *= np.linspace(0, 1, f)[:, None]
                elif kind == "quiet":
                    q = 200 * RATE // 1000  # 200 ms at -70 dBFS around the gap
                    y[pos - q:pos + ln + q] *= 10 ** (-47 / 20)
                    y[pos:pos + ln] = 0
                marks.append([pos, ln])
                pos += RATE // 2 + int(rng.integers(0, RATE // 4))
        return y.astype(np.float32), marks

    def gated(x, thr_db=-45.0, hold_ms=20):
        m = x.mean(axis=1).astype(np.float64)
        w = RATE // 100
        env = np.sqrt(np.convolve(m * m, np.ones(w) / w, mode="same"))
        open_ = env > 10 ** (thr_db / 20)
        h = hold_ms * RATE // 1000
        o = np.convolve(open_.astype(float), np.ones(2 * h + 1), mode="same") > 0
        return (x * o[:, None]).astype(np.float32)

    cases = {}
    for prog, x in (("speech", speech), ("music", music)):
        for kind in ("hard", "fade", "quiet"):
            cases[f"{prog}_{kind}"] = with_gaps(x, kind)
    cases["speech_gated"] = (gated(speech), None)
    for name, (x, marks) in cases.items():
        src = os.path.join(W, f"sil_{name}.wav")
        write_f32(src, x)
        for codec, ext, extra in [("pcm_s16le", "wav", []), ("ac3", "ac3", ["-b:a", "192k"]),
                                  ("mp2", "mp2", ["-b:a", "256k"]), ("aac", "m4a", ["-b:a", "160k"])]:
            enc = os.path.join(W, f"sil_{name}_{codec}.{ext}")
            ff("-i", src, "-c:a", codec, *extra, enc)
            wav = render(enc, enc + ".wav")
            s = scan(wav)
            runs = [r for c in s["channels"] for r in c["runs"] if r[1] >= 48]
            rows.append({"case": name, "codec": codec, "verdicts": verdicts(s),
                         "runs_ge_1ms": sorted({(r[0], r[1], r[4], r[2], r[3]) for r in runs}),
                         "gaps": marks})
            print(name, codec, verdicts(s))
    save("silences.json", rows)


# ------------------------------------------------------------------ fixtures

def fixtures():
    rows = []
    res = os.path.join(REPO, "Tests", "TestResources")
    files = sorted(glob.glob(os.path.join(res, "*.*")) + glob.glob(os.path.join(res, "dvd_titles", "**", "*.VOB"), recursive=True))
    for f in files:
        if f.endswith((".json", ".sh", ".onnx", ".txt", ".md", ".srt", ".pitch")):
            continue
        streams = probe_streams(f)
        if not streams:
            continue
        rel = os.path.relpath(f, res)
        wav = os.path.join(W, "fx_" + rel.replace(os.sep, "_") + ".wav")
        try:
            render(f, wav)
        except RuntimeError as e:
            rows.append({"file": rel, "error": str(e).splitlines()[-1][:200]})
            continue
        s = scan(wav)
        x = read_f32(wav)
        runs = [r for c in s["channels"] for r in c["runs"]]
        rows.append({"file": rel, "codec": streams[0].get("codec_name"), "seconds": round(len(x) / RATE, 2),
                     "ones": sum(c["ones"] for c in s["channels"]), "runs_ge_2": len(runs),
                     "longest": max((r[1] for r in runs), default=0), "verdicts": verdicts(s)})
        print(rows[-1])
    save("fixtures.json", rows)


if __name__ == "__main__":
    packets()
    dv()
    silences()
    fixtures()
