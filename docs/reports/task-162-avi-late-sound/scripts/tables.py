"""Print the report's before/after table (HTML rows) from data/*.jsonl.

usage: tables.py <data dir>
"""
import json, os, sys

D = sys.argv[1]
rows = {}
for label in ("before", "after"):
    for line in open(os.path.join(D, label + ".jsonl")):
        r = json.loads(line)
        rows.setdefault((r["case"], r["trim"]), {})[label] = r


def ms(lags):
    worst = max(lags, key=abs)
    return "%+.1f" % (worst * 1000)


for (case, trim), v in rows.items():
    b, a = v["before"], v["after"]
    cls = ' class="bad"' if abs(max(a["lagByCount"], key=abs)) > 0.002 else (
        ' class="best"' if abs(max(b["lagByCount"], key=abs)) > 0.002 else "")
    print("<tr%s><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%d</td><td>%s</td></tr>" % (
        cls, case, trim, ms(b["lagByCount"]), ms(a["lagByCount"]), a["zeroSamplesAtHead"],
        "warning" if any("early" in n for n in a["notes"]) else ("padded" if a["notes"] else "")))
