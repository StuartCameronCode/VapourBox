"""Phase 0 of task #155: UVR-DeNoise-Lite's speed as the worker would run it,
on one machine. Standard library only; run it with the deps bundle's Python.

  speed_probe.py --python <deps python> --ffmpeg <deps ffmpeg>
                 --model audio-uvr-denoise-lite.onnx --ai-runtime <dir>
                 --label <platform> [--minutes 1,10] [--repeats 3]
                 [--providers cpu[,auto]] --out speed-<platform>.json

Each run is timed whole, as a user waits for it, in fresh processes:
  1. ffmpeg: the 48 kHz stereo fixture -> aresample=44100 -> raw f32le
     (what AudioPlan's step 9a writes);
  2. the deps Python running worker/templates/audio_uvr_denoise.py on it
     (session creation included);
  3. ffmpeg: raw f32le at 44.1 kHz -> aresample=48000 -> WAV.
x real time = programme seconds / those three runs' wall-clock seconds.
Peak RSS is step 2's (os.wait4 on Unix, GetProcessMemoryInfo on Windows).

Shapes: "chunked" = --piece 60 --overlap 2 (what the add-on runs);
"whole" = one piece (UVR's own shape, memory grows with length).
Providers: "cpu" = --force-cpu; "auto" = ai_runtime.preferred_providers()
(DirectML on Windows, Core ML on Apple Silicon, the CPU on an Intel Mac).

The fixture is synthetic (pink-ish noise + three tones with a slow tremolo,
ffmpeg lavfi): the network's cost does not depend on what it hears; every
window is the same size whatever the content.
"""
import argparse
import json
import os
import platform
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", "..", ".."))
STEP = os.path.join(REPO, "worker", "templates", "audio_uvr_denoise.py")


def cpu_info():
    info = {"machine": platform.machine(), "system": platform.system(), "release": platform.release(),
            "logical_cpus": os.cpu_count()}
    try:
        if sys.platform.startswith("linux"):
            for line in open("/proc/cpuinfo"):
                if line.startswith("model name"):
                    info["cpu"] = line.split(":", 1)[1].strip()
                    break
        elif sys.platform == "darwin":
            info["cpu"] = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True,
                                         text=True).stdout.strip()
            info["physical_cpus"] = int(subprocess.run(["sysctl", "-n", "hw.physicalcpu"], capture_output=True,
                                                       text=True).stdout)
        elif os.name == "nt":
            out = subprocess.run(["powershell", "-NoProfile", "-Command",
                                  "(Get-CimInstance Win32_Processor | Select-Object -First 1).Name + '|' + "
                                  "(Get-CimInstance Win32_Processor | Measure-Object NumberOfCores -Sum).Sum"],
                                 capture_output=True, text=True).stdout.strip()
            name, _, cores = out.rpartition("|")
            info["cpu"], info["physical_cpus"] = name.strip(), int(cores or 0)
    except Exception as e:  # informational only
        info["cpu_error"] = str(e)
    return info


def run_measured(cmd):
    """(seconds, peak RSS in MB, stdout) of one process."""
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if os.name == "nt":
        out, err = p.communicate()
        rss = _peak_windows(p)
    else:
        # wait4 reaps the child; read its pipes first so it can't block.
        out, err = p.stdout.read(), p.stderr.read()
        _, status, ru = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status)
        rss = ru.ru_maxrss / (1024 * 1024 if sys.platform == "darwin" else 1024)
    dt = time.perf_counter() - t0
    if p.returncode != 0:
        sys.stderr.write(err.decode(errors="replace"))
        raise SystemExit(f"{cmd[0]} exited {p.returncode}")
    return dt, rss, out.decode(errors="replace")


def _peak_windows(p):
    import ctypes
    from ctypes import wintypes

    class PMC(ctypes.Structure):
        _fields_ = [("cb", wintypes.DWORD), ("PageFaultCount", wintypes.DWORD),
                    ("PeakWorkingSetSize", ctypes.c_size_t), ("WorkingSetSize", ctypes.c_size_t),
                    ("QuotaPeakPagedPoolUsage", ctypes.c_size_t), ("QuotaPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t), ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                    ("PagefileUsage", ctypes.c_size_t), ("PeakPagefileUsage", ctypes.c_size_t)]
    pmc = PMC()
    pmc.cb = ctypes.sizeof(PMC)
    ok = ctypes.windll.psapi.GetProcessMemoryInfo(wintypes.HANDLE(int(p._handle)), ctypes.byref(pmc), pmc.cb)
    return pmc.PeakWorkingSetSize / (1024 * 1024) if ok else None


def make_fixture(ffmpeg, path, minutes):
    secs = int(minutes * 60)
    graph = ("anoisesrc=r=48000:c=pink:a=0.05:seed=155[n];"
             "sine=f=220:r=48000[a];sine=f=330:r=48000[b];sine=f=1250:r=48000[c];"
             "[a][b][c]amix=inputs=3,tremolo=f=0.3:d=0.7,volume=0.6[t];"
             "[t][n]amix=inputs=2:normalize=0,pan=stereo|c0=c0|c1=0.8*c0")
    subprocess.run([ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-filter_complex", graph,
                    "-t", str(secs), "-c:a", "pcm_f32le", path], check=True)
    return secs


def one_run(a, fixture, secs, tmp, shape, provider):
    inp, outp, back = (os.path.join(tmp, n) for n in ("uvr_in.f32", "uvr_out.f32", "uvr.wav"))
    t_a, _, _ = run_measured([a.ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-i", fixture,
                              "-af", "aresample=44100", "-f", "f32le", "-c:a", "pcm_f32le", inp])
    cmd = [a.python, STEP, "--model", a.model, "--ai-runtime", a.ai_runtime, "--in", inp, "--out", outp,
           "--channels", "2", "--mix", "1"]
    cmd += ["--piece", "60", "--overlap", "2"] if shape == "chunked" else ["--piece", "1000000"]
    if provider == "cpu":
        cmd.append("--force-cpu")
    t_b, rss, out = run_measured(cmd)
    used = next((l.split(" ", 1)[1] for l in out.splitlines() if l.startswith("UVR_PROVIDER ")), "?")
    t_c, _, _ = run_measured([a.ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-f", "f32le", "-ar", "44100",
                              "-ch_layout", "stereo", "-i", outp, "-af", "aresample=48000", "-c:a", "pcm_f32le", back])
    for p in (inp, outp, back):
        os.remove(p)
    total = t_a + t_b + t_c
    return {"seconds": total, "step_seconds": t_b, "ffmpeg_seconds": t_a + t_c, "x_realtime": secs / total,
            "peak_rss_mb": rss, "provider_used": used}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--python", required=True)
    ap.add_argument("--ffmpeg", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--ai-runtime", required=True)
    ap.add_argument("--label", required=True)
    ap.add_argument("--minutes", default="1,10")
    ap.add_argument("--repeats", type=int, default=3)
    ap.add_argument("--shapes", default="chunked,whole")
    ap.add_argument("--providers", default="cpu")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    result = {"label": a.label, "machine": cpu_info(), "runs": []}
    print(json.dumps(result["machine"]), flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        for minutes in [float(m) for m in a.minutes.split(",")]:
            fixture = os.path.join(tmp, "fixture.wav")
            secs = make_fixture(a.ffmpeg, fixture, minutes)
            for provider in a.providers.split(","):
                for shape in a.shapes.split(","):
                    for rep in range(a.repeats):
                        row = {"minutes": minutes, "shape": shape, "provider": provider, "repeat": rep}
                        row.update(one_run(a, fixture, secs, tmp, shape, provider))
                        print(json.dumps(row), flush=True)
                        result["runs"].append(row)
                        with open(a.out, "w") as f:
                            json.dump(result, f, indent=1)


if __name__ == "__main__":
    main()
