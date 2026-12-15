#!/usr/bin/env python3
"""When a timed preview's first status can appear (task #179).

Usage:
  time_preview_clip.py <worker> <job.json> [--model model.json]
                       [--concurrent-preview N] [--json out.json]

Runs `<worker> --config <job>` as the app's WorkerManager does (the job
carries the source model inline, as `encodeJobFor` sends it) and times,
from the spawn: the first message of any kind, the first progress message,
the first progress with frame > 0 (what the window can show), the first
with the encoder's count > 0 (`encodedFrame`, or `frame` from a worker
without it: the old reporting), the first fps/ETA and its value, and the
end. With --concurrent-preview N, a `--preview --frame N` of the same job
(what the main window renders when the playhead moves) starts at the same
moment, and its end is timed too.

make_job.py builds the job from a saved preset.
"""
import json
import subprocess
import sys
import threading
import time


def main():
    worker, job = sys.argv[1], sys.argv[2]
    concurrent = None
    if "--concurrent-preview" in sys.argv:
        concurrent = sys.argv[sys.argv.index("--concurrent-preview") + 1]
    out_json = sys.argv[sys.argv.index("--json") + 1] if "--json" in sys.argv else None

    t0 = time.monotonic()
    marks = {}
    trace = []
    first_rate = None
    preview_done = {}

    def preview():
        subprocess.run([worker, "--config", job, "--preview", "--frame", concurrent],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        preview_done["secs"] = round(time.monotonic() - t0, 1)

    p = subprocess.Popen([worker, "--config", job], stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True)
    if concurrent:
        threading.Thread(target=preview, daemon=True).start()

    def mark(key):
        marks.setdefault(key, round(time.monotonic() - t0, 1))

    for line in p.stdout:
        mark("first_message")
        try:
            m = json.loads(line)
        except ValueError:
            continue
        if m.get("type") == "log" and m.get("message", "").startswith("Decoder args"):
            mark("decoder_spawned")
        if m.get("type") != "progress" or m.get("phase"):
            continue
        mark("first_progress")
        frame = m.get("frame", 0)
        encoded = m.get("encodedFrame", frame)
        trace.append([round(time.monotonic() - t0, 1), frame, encoded,
                      round(m.get("fps", 0), 2), round(m.get("eta", 0), 1)])
        if frame > 0:
            mark("first_frame_shown")
        if encoded > 0:
            mark("first_encoded")
        if m.get("eta", 0) > 0 and first_rate is None:
            first_rate = {"at": round(time.monotonic() - t0, 1), "fps": round(m["fps"], 2),
                          "eta": round(m["eta"], 1), "frame": frame, "total": m["totalFrames"]}
        marks["last"] = {"frame": frame, "encoded": encoded, "fps": round(m.get("fps", 0), 2),
                         "eta": round(m.get("eta", 0), 1)}
    p.wait()
    mark("done")
    marks["first_rate"] = first_rate
    marks["exit"] = p.returncode
    # (seconds, frame, encoded, fps, eta) at each change of frame or encoded.
    marks["trace"] = [t for i, t in enumerate(trace)
                      if i == 0 or t[1:3] != trace[i - 1][1:3]]
    if concurrent:
        while "secs" not in preview_done:
            time.sleep(0.2)
        marks["concurrent_preview_done"] = preview_done["secs"]
    print(json.dumps({k: v for k, v in marks.items() if k != "trace"}, indent=2))
    if out_json:
        json.dump(marks, open(out_json, "w"), indent=2)


if __name__ == "__main__":
    main()
