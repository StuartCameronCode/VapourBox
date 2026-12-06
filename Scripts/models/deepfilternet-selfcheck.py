#!/usr/bin/env python3
"""Check a deep-filter binary is VapourBox's build (task #161).

    deepfilternet-selfcheck.py <deep-filter binary> <scratch dir>

1. `--version` carries the marker the patch adds.
2. Run on 0.5 s of a 48 kHz stereo float WAV peaking at 1.5 (+3.5 dBFS),
   with `-a 1` (at most 1 dB of noise attenuation, so the level survives),
   the output is 32-bit float WAV and still has samples above 1.0. The stock
   build writes 16-bit integer, clipped at full scale.

Standard library only; run it on every platform the add-on ships for.
"""
import math
import os
import struct
import subprocess
import sys

MARKER = "(VapourBox: 32-bit float WAV output, task #161)"
RATE = 48_000


def write_wav(path, frames):
    data = b"".join(struct.pack("<ff", l, r) for l, r in frames)
    fmt = struct.pack("<HHIIHH", 3, 2, RATE, RATE * 8, 8, 32)
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 4 + 8 + len(fmt) + 8 + len(data)) + b"WAVE")
        f.write(b"fmt " + struct.pack("<I", len(fmt)) + fmt)
        f.write(b"data" + struct.pack("<I", len(data)) + data)


def read_wav(path):
    buf = open(path, "rb").read()
    if buf[:4] != b"RIFF" or buf[8:12] != b"WAVE":
        sys.exit(f"{path} is not a WAV file")
    pos, fmt = 12, None
    while pos + 8 <= len(buf):
        cid, size = buf[pos:pos + 4], struct.unpack("<I", buf[pos + 4:pos + 8])[0]
        body = buf[pos + 8:pos + 8 + size]
        if cid == b"fmt ":
            tag, channels, rate, _, _, bits = struct.unpack("<HHIIHH", body[:16])
            if tag == 0xFFFE:
                tag = struct.unpack("<H", body[24:26])[0]
            fmt = (tag, channels, rate, bits)
        elif cid == b"data":
            return fmt, body
        pos += 8 + size + (size & 1)
    sys.exit(f"{path} has no data chunk")


def main():
    binary, work = sys.argv[1], sys.argv[2]
    os.makedirs(work, exist_ok=True)
    version = subprocess.run([binary, "--version"], capture_output=True, text=True, check=True).stdout.strip()
    print(f"--version: {version}")
    if MARKER not in version:
        sys.exit(f"the marker {MARKER!r} is missing: not VapourBox's build")
    # A chord of three tones, so the network has something it keeps.
    n = RATE // 2
    frames = []
    for i in range(n):
        t = i / RATE
        v = 0.5 * (math.sin(2 * math.pi * 220 * t) + math.sin(2 * math.pi * 330 * t) + math.sin(2 * math.pi * 550 * t))
        frames.append((v, v))
    peak = max(abs(v) for v, _ in frames)
    frames = [(1.5 * l / peak, 1.5 * r / peak) for l, r in frames]
    src = os.path.join(work, "selfcheck.wav")
    out_dir = os.path.join(work, "out")
    os.makedirs(out_dir, exist_ok=True)
    write_wav(src, frames)
    subprocess.run([binary, "-D", "-a", "1", "-o", out_dir, src], check=True, capture_output=True)
    (tag, channels, rate, bits), data = read_wav(os.path.join(out_dir, "selfcheck.wav"))
    print(f"output: tag {tag}, {channels} ch, {rate} Hz, {bits} bits, {len(data)} bytes")
    if (tag, bits) != (3, 32):
        sys.exit("the output is not 32-bit float WAV")
    if (channels, rate) != (2, RATE):
        sys.exit("the output's channels or rate changed")
    samples = struct.unpack(f"<{len(data) // 4}f", data)
    top = max(abs(s) for s in samples)
    over = sum(1 for s in samples if abs(s) > 1.0)
    print(f"output peak {top:.3f} ({20 * math.log10(top):+.2f} dBFS), {over} samples above 1.0")
    if over == 0:
        sys.exit("no sample above 1.0 survived: the output was clipped")
    print("ok")


if __name__ == "__main__":
    main()
