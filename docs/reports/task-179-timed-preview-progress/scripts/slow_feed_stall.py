#!/usr/bin/env python3
"""Does a preview clip's encoder keep writing when frames arrive slowly?
(task #179: `-tune zerolatency` did not.)

Usage: slow_feed_stall.py <ffmpeg> <y4m> <sound-source> <seek-secs> [runs]

Feeds <y4m> (raw frames of a preview clip, e.g. decoded from one: `ffmpeg
-i clip.mkv -map 0:v -pix_fmt yuv422p clip.y4m`) to ffmpeg at 10 fps,
60 frames, with the sound read from <sound-source> seeked to <seek-secs>,
exactly as the worker's preview-clip encode does (MKV, 500 ms clusters,
AAC through the gap fill, -shortest). Each candidate's run is killed after
40 s; a run that writes as it is fed ends ~0.5 s after the last frame.

Its limits: it answers for the sound source given. The stall was seen with
a non-interleaved Lagarith/PCM AVI on an SMB share, seeked 480 s in, and
not with the repo's local test files; on that share an unrelated pause
(the machine sleeping, the share stalling) looks the same, so run it
several times, with the machine kept awake (`caffeinate -i` on macOS).
"""
import subprocess
import sys
import threading
import time

CANDIDATES = {
    "tune zerolatency": ["-tune", "zerolatency"],
    "rc-lookahead=0:sync-lookahead=0 (shipped)": ["-x264-params", "rc-lookahead=0:sync-lookahead=0"],
}
FEED_FPS, FRAMES, DEADLINE = 10.0, 60, 40.0


def one(ffmpeg, y4m, sound, seek, extra):
    cmd = [ffmpeg, "-v", "error", "-y", "-f", "yuv4mpegpipe", "-i", "-",
           "-ss", seek, "-i", sound, "-map", "0:v", "-map", "1:a?",
           "-c:v", "libx264", "-crf", "14", "-preset", "veryfast", *extra,
           "-cluster_time_limit", "500", "-flush_packets", "1",
           "-c:a", "aac", "-b:a", "192k", "-af", "aresample=async=1:min_hard_comp=0.01",
           "-shortest", "-f", "matroska", "-"]
    data = open(y4m, "rb")
    header = data.readline()
    w = int(next(t for t in header.split() if t.startswith(b"W"))[1:])
    h = int(next(t for t in header.split() if t.startswith(b"H"))[1:])
    frame_bytes = w * h * 2  # yuv422p
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    killed = []

    def watchdog():
        time.sleep(DEADLINE)
        if p.poll() is None:
            killed.append(True)
            p.kill()

    threading.Thread(target=watchdog, daemon=True).start()
    t0 = time.monotonic()
    try:
        p.stdin.write(header)
        for _ in range(FRAMES):
            p.stdin.write(data.readline() + data.read(frame_bytes))
            p.stdin.flush()
            time.sleep(1 / FEED_FPS)
        p.stdin.close()
    except BrokenPipeError:
        pass
    p.wait()
    return f"killed at {DEADLINE:.0f} s" if killed else f"done at {time.monotonic() - t0:.1f} s"


def main():
    ffmpeg, y4m, sound, seek = sys.argv[1:5]
    runs = int(sys.argv[5]) if len(sys.argv) > 5 else 3
    for i in range(runs):
        for name, extra in CANDIDATES.items():
            print(f"run {i + 1}  {name:45s} {one(ffmpeg, y4m, sound, seek, extra)}", flush=True)


if __name__ == "__main__":
    main()
