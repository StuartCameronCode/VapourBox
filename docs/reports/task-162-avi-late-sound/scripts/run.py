"""Encode the late-sound fixture through a worker and measure every output.

usage: run.py <ffmpeg dir> <worker binary> <label> <out dir> > data/<label>.jsonl

The fixture is Tests/TestResources/conf_late_sound.mkv (H.264 + AAC, the
sound 0.16 s after the picture, a click on each white frame), and a copy of
it with the sound decoded to 16-bit PCM (late_pcm.mkv). Each job is a plain
FFV1 encode (no passes); trims: untrimmed, from frame 2 (0.08 s, before the
sound starts) and from frame 40 (after it). The worker is run as the app
runs it (--config); its log lines that mention the late sound are kept.
"""
import json, os, subprocess, sys, uuid

FF, WORKER, LABEL, OUT = sys.argv[1:5]
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", "..", ".."))
FIXTURE = os.path.join(REPO, "Tests", "TestResources", "conf_late_sound.mkv")
os.makedirs(OUT, exist_ok=True)

pcm = os.path.join(OUT, "late_pcm.mkv")
subprocess.run([os.path.join(FF, "ffmpeg"), "-y", "-v", "error", "-i", FIXTURE, "-map", "0",
                "-c:v", "copy", "-c:a", "pcm_s16le", pcm], check=True)

TRIMS = {"untrimmed": None, "from-2": (2, 51), "from-40": (40, 89)}
CASES = [
    # (name, source, container, audio mode, convert codec, restore)
    ("avi/passthrough-aac", FIXTURE, "avi", "passthrough", "aac", False),
    ("avi/passthrough-pcm", pcm, "avi", "passthrough", "aac", False),
    ("avi/convert-aac", FIXTURE, "avi", "convert", "aac", False),
    ("avi/convert-mp3", FIXTURE, "avi", "convert", "libmp3lame", False),
    ("avi/convert-pcm", FIXTURE, "avi", "convert", "pcm_s16le", False),
    ("avi/restore", FIXTURE, "avi", "passthrough", "aac", True),
    ("mkv/passthrough-aac", FIXTURE, "mkv", "passthrough", "aac", False),
    ("mkv/convert-aac", FIXTURE, "mkv", "convert", "aac", False),
]

for name, src, cont, mode, codec, restore in CASES:
    for trim_id, trim in TRIMS.items():
        stem = (name + "-" + trim_id).replace("/", "_")
        job = {
            "id": str(uuid.uuid4()), "inputPath": src,
            "outputPath": os.path.join(OUT, stem + "." + cont),
            "qtgmcParameters": {"enabled": False},
            "processingPipeline": {"deinterlace": {"enabled": False},
                                   "audio": {"enabled": restore, "driftCorrection": restore}},
            "encodingSettings": {"codec": "ffv1", "container": cont, "audioMode": mode,
                                 "audioCodec": codec, "audioQuality": 192},
        }
        if trim:
            job["startFrame"], job["endFrame"] = trim
        cfg = os.path.join(OUT, stem + ".json")
        json.dump(job, open(cfg, "w"))
        r = subprocess.run([WORKER, "--config", cfg], capture_output=True, text=True)
        notes = []
        for line in r.stdout.splitlines():
            try:
                m = json.loads(line)
            except ValueError:
                continue
            msg = str(m.get("message", ""))
            if m.get("type") == "log" and m.get("level") in ("info", "warning") and "after the picture" in msg:
                notes.append(msg)
        row = {"label": LABEL, "case": name, "trim": trim_id, "exit": r.returncode, "notes": notes}
        if r.returncode == 0:
            m = subprocess.run([sys.executable, os.path.join(HERE, "measure.py"), FF, job["outputPath"]],
                               capture_output=True, text=True, check=True)
            row.update(json.loads(m.stdout))
        print(json.dumps(row), flush=True)
