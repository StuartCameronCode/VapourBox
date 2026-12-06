"""The worker itself on a long source: Audio Restoration with DeepFilterNet
on, encoded end to end. Records the worker's own peak footprint and the job's
wall time, and checks the output's length.

Needs WORKER (a vapourbox-worker build that finds the deps bundle and the
deepfilternet add-on). Writes data/worker_render.json.
Usage: worker_render.py [minutes]   (default 120; rows of other lengths are kept)
"""
import json
import os
import subprocess
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402
from cost_whole import machine  # noqa: E402

WORKER = os.environ.get("WORKER", "vapourbox-worker")


def main():
    minutes = float(sys.argv[1]) if len(sys.argv) > 1 else 120
    secs = int(minutes * 60)
    wav = c.make_fixture(os.path.join(c.WORK, f"whole_{minutes:g}min.wav"), minutes)
    src = os.path.join(c.WORK, f"source_{minutes:g}min.mkv")
    if not os.path.exists(src):
        # A 1 fps grey picture keeps the video side of the job trivial.
        subprocess.run([c.FFMPEG, "-v", "error", "-y", "-f", "lavfi", "-i", f"color=c=gray:s=160x120:r=1:d={secs}",
                        "-i", wav, "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast",
                        "-c:a", "flac", "-shortest", src], check=True)
    out = os.path.join(c.WORK, f"render_{minutes:g}min.mkv")
    job = {
        "id": str(uuid.uuid4()), "inputPath": src, "outputPath": out,
        "qtgmcParameters": {"enabled": False},
        "processingPipeline": {"deinterlace": {"enabled": False},
                               "audio": {"enabled": True, "deepFilter": True, "deepFilterAttenuation": 100}},
        "encodingSettings": {"container": "mkv", "codec": "libx264", "encoderPreset": "ultrafast"},
        "inputFrameRate": 1.0, "inputWidth": 160, "inputHeight": 120, "inputPixelFormat": "yuv420p",
    }
    cfg = os.path.join(c.WORK, "render_job.json")
    with open(cfg, "w") as f:
        json.dump(job, f)
    log = os.path.join(c.WORK, f"render_{minutes:g}min.log")
    t0 = time.monotonic()
    with open(log, "w") as lf:
        p = subprocess.run(["/usr/bin/time", "-l", WORKER, "--config", cfg], stdout=lf, stderr=subprocess.PIPE,
                           text=True)
    wall = time.monotonic() - t0
    footprint = next((int(l.split()[0]) for l in p.stderr.splitlines() if l.strip().endswith("peak memory footprint")),
                     None)
    if p.returncode != 0:
        print(p.stderr[-3000:])
        raise SystemExit(f"worker failed ({p.returncode}); log: {log}")
    # The rendered track's length, by decoding it.
    dec = subprocess.Popen([c.FFMPEG, "-v", "error", "-i", out, "-map", "0:a:0", "-f", "f32le", "-ac", "1", "-"],
                           stdout=subprocess.PIPE)
    nbytes = 0
    while True:
        b = dec.stdout.read(1 << 22)
        if not b:
            break
        nbytes += len(b)
    dec.wait()
    lines = open(log).read().splitlines()
    chunk_line = next((l for l in lines if "pieces" in l), "")
    row = {"minutes": minutes, "job_wall_s": round(wall, 1), "worker_peak_footprint_mb": round(footprint / 1e6, 1)
           if footprint else None, "decode_ok": dec.returncode == 0,
           "output_samples": nbytes // 4, "expected_samples": secs * 48000,
           "chunk_log_line": json.loads(chunk_line).get("message") if chunk_line.startswith("{") else chunk_line}
    print(row)
    # Rows of other lengths are kept from earlier runs.
    try:
        with open(os.path.join(c.DATA, "worker_render.json")) as f:
            old = [r for r in json.load(f)["runs"] if r["minutes"] != minutes]
    except (OSError, ValueError, KeyError):
        old = []
    runs = sorted(old + [row], key=lambda r: r["minutes"])
    c.save_json("worker_render.json", {"machine": machine(), "runs": runs})


if __name__ == "__main__":
    main()
