"""The shipped step, as the worker runs it (task #155, report sections 5-7).

Every render here is the worker's own: a source file is made from a fixture,
`vapourbox-worker --audio-plan` prints the job's argument lists, and this
script runs them in order in a scratch directory -- the first ffmpeg run
(`restore`), the step's three (`uvrIn`, `uvrStep` with the worker's own
templates/audio_uvr_denoise.py, `uvrOut`) and `finish` -- then reads
restored.wav, which is what the encoder maps. Only the step's three file
names are made absolute, as AudioRestorer::uvr_denoise does.

  parity    a 3-minute programme whose loudness changes from piece to piece
            (speech, music, quiet speech, noise alone): the shipped step
            (60 s pieces, the whole input's scale) against the same step as
            one piece (UVR's own shape) and with each piece scaled by its own
            maximum (task #153's chunking); SI-SDR against the clean
            reference for all three, and between them.
  sweep     task #147's speech and music fixtures under #153's hiss and room
            noise, at every A the plan's default rule names; #153's measures
            (quality.measure). Chooses the default by the plan's rule.
  cost      1, 10 and 60 minutes of the speech + room fixture, looped, at the
            default (9 dB), with the CPU provider and with automatic choice (Core ML
            on Apple Silicon): wall time of every run and the step's peak RSS.

Run with the deps bundle's Python, NumPy from the ai-runtime add-on:

  WORK=/scratch FFMPEG=<deps>/ffmpeg/ffmpeg REPO=<repo> \\
  PYTHONPATH=<repo>/addons/ai-runtime/site-packages \\
  <deps>/python/bin/python3 worker_measure.py [parity] [sweep] [cost]

It needs the debug worker built (worker/target/debug), deps/<platform> where
the worker finds it, and the audio-uvr-denoise and ai-runtime add-ons in
<repo>/addons. Writes ../data/worker_<section>.json.
"""
import json
import os
import shutil
import subprocess
import sys
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "issue-164-uvr-rnnoise-addons", "scripts"))

from lib import FX, RATE, align, read_wav, si_sdr, write_f32  # noqa: E402  (#153's, which loads #147's)
import importlib.util  # noqa: E402

# #153's quality.py by path: `lib` puts #147's scripts (with a quality.py of
# their own) first on sys.path.
_spec = importlib.util.spec_from_file_location(
    "quality153", os.path.join(HERE, "..", "..", "issue-164-uvr-rnnoise-addons", "scripts", "quality.py"))
_q153 = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_q153)
measure = _q153.measure  # #153's measures, unchanged

REPO = os.environ["REPO"]
WORK = os.environ["WORK"]
FFMPEG = os.environ["FFMPEG"]
DATA = os.path.join(HERE, "..", "data")
EXE = ".exe" if os.name == "nt" else ""
WORKER = os.path.join(REPO, "worker", "target", "debug", "vapourbox-worker" + EXE)
TEMPLATES = os.path.join(REPO, "worker", "templates")
ADDONS = os.path.join(REPO, "addons")
MODEL = os.path.join(ADDONS, "audio-uvr-denoise", "audio-uvr-denoise-lite.onnx")
PYTHON = sys.executable
RUNS = os.path.join(WORK, "uvr155")
os.makedirs(RUNS, exist_ok=True)

SWEEP_A = [6, 9, 12, 15, 18, 24, 30]
DEFAULT_A = 9  # the worker's UVR_DENOISE_DEFAULT_ATTENUATION, chosen by `sweep`


def save(name, obj):
    with open(os.path.join(DATA, name), "w") as f:
        json.dump(obj, f, indent=1, sort_keys=True)
    print("wrote data/" + name, flush=True)


def source(wav, name, seconds):
    """An MKV of the fixture's sound (float, lossless) and a 1 fps picture."""
    out = os.path.join(RUNS, name + ".mkv")
    if not os.path.exists(out):
        subprocess.run([FFMPEG, "-hide_banner", "-nostdin", "-v", "error", "-y",
                        "-f", "lavfi", "-i", f"color=black:s=64x48:r=1:d={seconds}",
                        "-stream_loop", "-1", "-i", wav, "-map", "0:v", "-map", "1:a",
                        "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "pcm_f32le",
                        "-t", str(seconds), out], check=True)
    return out


def plan(src, seconds, attenuation):
    job = {"id": "15515515-5155-1551-5515-515515515515", "inputPath": src,
           "outputPath": os.path.join(RUNS, "unused.mkv"), "qtgmcParameters": {"enabled": False},
           "processingPipeline": {"deinterlace": {"enabled": False},
                                  "audio": {"enabled": True, "uvrDenoise": True,
                                            "uvrDenoiseAttenuation": attenuation}},
           "encodingSettings": {"container": "mkv", "codec": "libx264", "encoderPreset": "ultrafast"},
           "inputFrameRate": 1.0, "inputWidth": 64, "inputHeight": 48, "inputPixelFormat": "yuv420p",
           "totalFrames": seconds}
    path = os.path.join(RUNS, "job.json")
    with open(path, "w") as f:
        json.dump(job, f)
    out = subprocess.run([WORKER, "--audio-plan", "--config", path], capture_output=True, text=True, check=True).stdout
    return json.loads([ln for ln in out.splitlines() if ln.startswith("{")][-1])


def render(src, seconds, attenuation, tag, force_cpu=False, piece=None, step=None):
    """The worker's render of src; (restored float array, timings)."""
    p = plan(src, seconds, attenuation)
    d = os.path.join(RUNS, tag)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    env = dict(os.environ)
    env.pop("PYTHONPATH", None)  # the worker's environment has none; the step sets its own path
    if force_cpu:
        env["VAPOURBOX_AI_FORCE_CPU"] = "1"
    times = {}
    step_args = list(p["uvrStep"])
    step_args[0] = step or os.path.join(TEMPLATES, "audio_uvr_denoise.py")
    step_args[step_args.index("--model") + 1] = MODEL
    step_args[step_args.index("--ai-runtime") + 1] = os.path.join(ADDONS, "ai-runtime")
    if piece is not None:
        step_args[step_args.index("--piece") + 1] = str(piece)
    for name, cmd in (("restore", [FFMPEG] + p["restore"]), ("uvrIn", [FFMPEG] + p["uvrIn"]),
                      ("uvrStep", [PYTHON] + step_args), ("uvrOut", [FFMPEG] + p["uvrOut"]),
                      ("finish", [FFMPEG] + p["finish"])):
        if name == "uvrStep":
            dt, rss, out = timed_rss(cmd, d, env)
            times["step_rss_mb"] = rss
            times["provider"] = next((ln.split(None, 1)[1] for ln in out.splitlines()
                                      if ln.startswith("UVR_PROVIDER")), None)
        else:
            dt, rss, _ = timed_rss(cmd, d, env)
        times[name] = round(dt, 3)
    y = read_wav(os.path.join(d, "restored.wav"))
    shutil.rmtree(d, ignore_errors=True)
    return y, times


def timed_rss(cmd, cwd, env):
    """Run cmd in a fresh Python that reports its one child's peak RSS
    (RUSAGE_CHILDREN of a process with no other children)."""
    code = ("import resource,subprocess,sys,json,time;"
            "t=time.perf_counter();"
            "r=subprocess.run(json.loads(sys.argv[1]),capture_output=True,text=True);"
            "dt=time.perf_counter()-t;"
            "m=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss;"
            "print(json.dumps({'rc':r.returncode,'dt':dt,"
            "'rss':m/1e6 if sys.platform=='darwin' else m/1e3,'out':r.stdout,'err':r.stderr[-3000:]}))")
    r = subprocess.run([PYTHON, "-c", code, json.dumps(cmd)], cwd=cwd, env=env, capture_output=True, text=True)
    res = json.loads(r.stdout)
    if res["rc"] != 0:
        raise RuntimeError(" ".join(cmd) + "\n" + res["err"])
    return res["dt"], round(res["rss"]), res["out"]


# ------------------------------------------------------------------ parity

def room_noise(n, rng):
    """#153's room noise (fixtures_noise.py), at any length: low-passed pink
    (one pole at 1.5 kHz, applied in the frequency domain) plus a quarter of
    broadband pink, a +-6 dB envelope with knots every 2-6 s, -40 dBFS."""
    def pink():
        w = rng.standard_normal((n, 2))
        f = np.fft.rfftfreq(n, 1 / RATE)
        x = np.fft.irfft(np.fft.rfft(w, axis=0) * (1 / np.sqrt(np.maximum(f, 20.0)))[:, None], n, axis=0)
        return x / x.std()
    a = np.exp(-2 * np.pi * 1500.0 / RATE)
    w = np.fft.rfftfreq(n) * 2 * np.pi
    h = (1 - a) / (1 - a * np.exp(-1j * w))
    lp = np.fft.irfft(np.fft.rfft(pink(), axis=0) * h[:, None], n, axis=0)
    room = lp / lp.std() + 0.25 * pink()
    knots = [0]
    while knots[-1] < n:
        knots.append(knots[-1] + int(rng.uniform(2, 6) * RATE))
    room *= (10 ** (np.interp(np.arange(n), knots, rng.uniform(-6, 6, len(knots))) / 20))[:, None]
    return room * (10 ** (-40 / 20) / np.sqrt((room ** 2).mean()))


def per_piece_step():
    """The shipped step with one change: each piece divided by its own
    largest magnitude (task #153's chunking), for comparison only."""
    path = os.path.join(RUNS, "audio_uvr_denoise_per_piece.py")
    src = open(os.path.join(TEMPLATES, "audio_uvr_denoise.py")).read()
    old = "            y = denoise(p, net, scale)\n"
    assert src.count(old) == 1, "the step's denoise call moved"
    src = src.replace(old, "            y = denoise(p, net, float(np.abs(spectrogram(p)).max()) or 1.0)\n")
    src = src.replace("import ai_runtime  # noqa: E402  (beside this file in templates/)",
                      "sys.path.insert(0, %r)\nimport ai_runtime  # noqa: E402" % TEMPLATES)
    with open(path, "w") as f:
        f.write(src)
    return path


def parity():
    speech = read_wav(os.path.join(FX, "speech_ref.wav"))
    music = read_wav(os.path.join(FX, "music_ref.wav"))
    n14 = len(speech)
    # 13 segments of 14 s (182 s): the loudness changes from piece to piece.
    pattern = [(speech, 0), (music, 0), (speech, -12), (None, 0), (music, -10), (speech, -6)]
    segs = []
    for i in range(13):
        x, g = pattern[i % len(pattern)]
        segs.append(np.zeros_like(speech) if x is None else x * 10 ** (g / 20))
    ref = np.concatenate(segs).astype(np.float32)
    src = (ref + room_noise(len(ref), np.random.default_rng(1550))).astype(np.float32)
    secs = len(ref) // RATE
    ref, src = ref[:secs * RATE], src[:secs * RATE]
    write_f32(os.path.join(RUNS, "parity_ref.wav"), ref)
    write_f32(os.path.join(RUNS, "parity_room.wav"), src)
    mkv = source(os.path.join(RUNS, "parity_room.wav"), "parity_room", secs)
    outs = {
        "shipped (60 s pieces, whole input's scale)": render(mkv, secs, 100, "p_ship")[0],
        "one piece (UVR's shape)": render(mkv, secs, 100, "p_whole", piece=10 ** 6)[0],
        "60 s pieces, each its own scale (#153)": render(mkv, secs, 100, "p_per", step=per_piece_step())[0],
    }
    whole = outs["one piece (UVR's shape)"]
    rows = []
    for label, y in outs.items():
        row = {"shape": label, "vs_one_piece_sdr": None if y is whole else round(si_sdr(whole, y), 2)}
        row.update(measure(ref, src, y))
        rows.append(row)
        print(json.dumps(row), flush=True)
    save("worker_parity.json", {"seconds": secs, "rows": rows, "segment_seconds": n14 / RATE})


# ------------------------------------------------------------------ sweep

def sweep():
    rows = []
    for prog in ("speech", "music"):
        ref = read_wav(os.path.join(FX, f"{prog}_ref.wav"))
        for noise in ("hiss", "room"):
            wav = os.path.join(FX, f"{prog}_{noise}.wav")
            src = read_wav(wav)
            secs = len(src) // RATE
            mkv = source(wav, f"{prog}_{noise}", secs)
            for a in SWEEP_A + [100]:
                y, t = render(mkv, secs, a, f"s_{prog}_{noise}_{a}")
                row = {"programme": prog, "noise": noise, "attenuation": a}
                row.update(measure(ref, src, y))
                rows.append(row)
                print(json.dumps(row), flush=True)

    def ok(a):
        s = [r for r in rows if r["programme"] == "speech" and r["attenuation"] == a]
        return all((r["quiet_gated_share"] or 0) <= 0.10 and r["noise_removed_db"] >= 6 for r in s)
    passing = [a for a in SWEEP_A if ok(a)]
    default = max(passing) if passing else 12
    save("worker_sweep.json", {"rows": rows, "rule_passing": passing, "default": default,
                               "rule_met": bool(passing)})


# ------------------------------------------------------------------ cost

def cost():
    wav = os.path.join(FX, "speech_room.wav")
    rows = []
    for minutes in (1, 10, 60):
        secs = minutes * 60
        mkv = source(wav, f"cost_{minutes}", secs)
        for provider in ("cpu", "auto"):
            _, t = render(mkv, secs, DEFAULT_A, f"c_{minutes}_{provider}", force_cpu=provider == "cpu")
            total = sum(t[k] for k in ("restore", "uvrIn", "uvrStep", "uvrOut", "finish"))
            row = {"minutes": minutes, "provider": provider, "provider_used": t["provider"],
                   "runs": {k: t[k] for k in ("restore", "uvrIn", "uvrStep", "uvrOut", "finish")},
                   "total_secs": round(total, 2), "x_realtime": round(secs / total, 1),
                   "step_share": round(t["uvrStep"] / total, 3), "step_rss_mb": t["step_rss_mb"]}
            rows.append(row)
            print(json.dumps(row), flush=True)
    import platform
    save("worker_cost.json", {"machine": platform.machine(), "system": platform.system(),
                              "cpu_count": os.cpu_count(), "rows": rows})


if __name__ == "__main__":
    which = sys.argv[1:] or ["parity", "sweep", "cost"]
    for name in which:
        {"parity": parity, "sweep": sweep, "cost": cost}[name]()
