"""Where each click sits against its white frame in an output file.

usage: measure.py <ffmpeg dir> <file>...  -> one JSON line per file

Flashes: pictures whose mean luma is above 200, at their PTS. Clicks: the
first sample above |0.37| (12000 of 32767) after a quiet stretch, counted
two ways: by timestamp (the decoder's, as a player that follows timestamps
places it) and by sample count from the stream's first decoded sample (as a
player that counts samples does; an AVI stores no start, so there that is 0).
"""
import json, os, re, struct, subprocess, sys

FF = sys.argv[1]
RATE = 48000


def run(args):
    return subprocess.run([os.path.join(FF, args[0])] + args[1:], capture_output=True)


def flashes(path):
    err = run(["ffmpeg", "-v", "info", "-copyts", "-i", path, "-map", "0:v:0", "-vf",
               "signalstats,metadata=print:key=lavfi.signalstats.YAVG", "-f", "null", "-"]).stderr.decode()
    out, t = [], None
    for line in err.splitlines():
        m = re.search(r"pts_time:([-\d.]+)", line)
        if m:
            t = float(m.group(1))
        m = re.search(r"YAVG=([\d.]+)", line)
        if m and float(m.group(1)) > 200:
            out.append(t)
    return out


def first_audio_pts(path):
    # The first decoded sample's time (after any priming the decoder drops;
    # a primed first packet decodes to nothing, so read a few).
    r = run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-read_intervals", "%+#4",
             "-show_entries", "frame=pts_time", "-of", "csv=p=0", path]).stdout.decode()
    for tok in r.replace(",", " ").split():
        try:
            return float(tok)
        except ValueError:
            pass
    return 0.0


def samples(path, by_timestamp):
    # By timestamp: pad to the stream's own start (first_pts in samples from
    # 0) and fill every gap, so sample k is at k / RATE. By count: as stored.
    start = first_audio_pts(path)
    af = "aresample=first_pts=0:min_hard_comp=0.001" if by_timestamp else "anull"
    pcm = run(["ffmpeg", "-v", "error", "-copyts", "-i", path, "-map", "0:a:0", "-af", af,
               "-ac", "1", "-ar", str(RATE), "-f", "s16le", "-"]).stdout
    n = len(pcm) // 2
    return struct.unpack("<%dh" % n, pcm[:2 * n]), start


def clicks(s):
    out, i = [], 0
    while i < len(s):
        if abs(s[i]) > 12000:
            out.append(i / RATE)
            i += RATE // 4
        else:
            i += 1
    return out


def lead_silence(s):
    i = 0
    while i < len(s) and s[i] == 0:
        i += 1
    return i


for path in sys.argv[2:]:
    f = flashes(path)
    ts, _ = samples(path, True)
    cnt, start = samples(path, False)
    by_ts, by_count = clicks(ts), [start + c for c in clicks(cnt)]

    def lags(cs):
        return [round(min(cs, key=lambda c: abs(c - x)) - x, 4) for x in f] if cs else []

    print(json.dumps({
        "file": os.path.basename(path),
        "flashes": [round(x, 4) for x in f],
        "audioStart": round(start, 4),
        "lagByTimestamp": lags(by_ts),
        "lagByCount": lags(by_count),
        "zeroSamplesAtHead": lead_silence(cnt),
    }))
