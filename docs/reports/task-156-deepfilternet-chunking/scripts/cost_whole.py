"""Peak memory and time of one whole-file deep-filter run, by length.

Writes data/cost_whole.json. A run is stopped when its wall time passes 3x
its CPU time (the machine is paging); that is recorded, not retried.
Usage: cost_whole.py [minutes ...]   (default 1 5 10 20 30)
"""
import os
import platform
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402


def machine():
    mem = None
    if sys.platform == "darwin":
        mem = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout)
        cpu = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    else:
        cpu = platform.processor()
        with open("/proc/meminfo") as f:
            mem = int(f.readline().split()[1]) * 1024
    return {"cpu": cpu, "memory_gb": round(mem / 2 ** 30, 1), "os": platform.platform(), "cores": os.cpu_count()}


def main():
    mins = [float(m) for m in sys.argv[1:]] or [1, 5, 10, 20, 30]
    os.makedirs(c.WORK, exist_ok=True)
    rows = []
    for m in mins:
        fx = c.make_fixture(os.path.join(c.WORK, f"whole_{m:g}min.wav"), m)
        before = c.vm_pageouts() if sys.platform == "darwin" else {}
        out = os.path.join(c.WORK, f"whole_out_{m:g}")
        r = c.deep_filter(fx, out, stop_ratio=3.0)
        after = c.vm_pageouts() if sys.platform == "darwin" else {}
        r.pop("output")
        r["minutes"] = m
        r["input_mb"] = round(os.path.getsize(fx) / 1e6, 1)
        r["pageouts"] = {k: after[k] - before.get(k, 0) for k in after}
        r["x_realtime"] = round(m * 60 / r["wall_s"], 1)
        print(r, flush=True)
        rows.append(r)
        shutil.rmtree(out, ignore_errors=True)
    c.save_json("cost_whole.json", {"machine": machine(), "deep_filter": "0.5.6", "format": "48 kHz stereo, 32-bit float in",
                                    "runs": rows})


if __name__ == "__main__":
    main()
