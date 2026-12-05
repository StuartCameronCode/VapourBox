"""The gate's verdict from the probe runs in data/speed-*.json
(speed_probe.py's output, one file per platform and workflow run).

Rule (task #155's plan, stated before measuring): every x86 runner's median
x real time with the CPU provider, chunked (--piece 60 --overlap 2), at 10
minutes must be >= 10. Writes data/gate.json and prints a table.
"""
import glob
import json
import os
import statistics
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "data")
GATE = 10.0
X86 = ("linux-x64", "windows-x64", "macos-x64")


def main():
    rows = []
    for path in sorted(glob.glob(os.path.join(DATA, "speed-*.json"))):
        d = json.load(open(path))
        groups = defaultdict(list)
        for r in d["runs"]:
            groups[(r["minutes"], r["shape"], r["provider"])].append(r)
        for (minutes, shape, provider), runs in sorted(groups.items()):
            x = [r["x_realtime"] for r in runs]
            rows.append({
                "file": os.path.basename(path), "platform": d["label"], "cpu": d["machine"].get("cpu"),
                "logical_cpus": d["machine"].get("logical_cpus"), "physical_cpus": d["machine"].get("physical_cpus"),
                "minutes": minutes, "shape": shape, "provider": provider,
                "provider_used": runs[0]["provider_used"],
                "x_realtime": [round(v, 2) for v in x], "median": round(statistics.median(x), 2),
                "step_share": round(statistics.median(r["step_seconds"] / r["seconds"] for r in runs), 3),
                "peak_rss_mb": round(max(r["peak_rss_mb"] or 0 for r in runs)),
            })
    gating = [r for r in rows if r["platform"] in X86 and r["minutes"] == 10 and r["shape"] == "chunked"
              and r["provider"] == "cpu"]
    failures = [r for r in gating if r["median"] < GATE]
    verdict = {"rule": f"median x real time >= {GATE}, CPU provider, chunked, 10 min, every x86 runner",
               "passes": not failures and {r["platform"] for r in gating} >= set(X86),
               "gating_rows": gating, "failures": failures}
    with open(os.path.join(DATA, "gate.json"), "w") as f:
        json.dump({"verdict": verdict, "rows": rows}, f, indent=1)
    for r in rows:
        print(f"{r['platform']:12} {r['file']:32} {r['minutes']:>4} {r['shape']:8} {r['provider']:5} "
              f"median {r['median']:5.1f}  {r['x_realtime']}  rss {r['peak_rss_mb']} MB  {r['provider_used']}")
    print("PASS" if verdict["passes"] else "FAIL", [(r["platform"], r["file"], r["median"]) for r in failures])


if __name__ == "__main__":
    main()
