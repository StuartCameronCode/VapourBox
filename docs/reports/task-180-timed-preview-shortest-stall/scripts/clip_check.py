#!/usr/bin/env python3
"""A clip's packets (task #180): counts, where each stream ends, and how far
apart the two streams get in file order. Usage: clip_check.py <ffprobe> <clip.mkv>"""
import json,subprocess,sys
fp,f=sys.argv[1:3]
o=json.loads(subprocess.run([fp,"-v","error","-show_entries","packet=stream_index,pts_time,duration_time,pos","-of","json",f],capture_output=True,text=True).stdout)["packets"]
v=[p for p in o if p["stream_index"]==0]; a=[p for p in o if p["stream_index"]==1]
vend=max(float(p["pts_time"])+float(p.get("duration_time") or 0) for p in v)
aend=max(float(p["pts_time"])+float(p.get("duration_time") or 0) for p in a) if a else None
# interleave: for each packet in file order, how far ahead its time is of the other stream's latest written time
last={0:0.0,1:0.0}; lead=0.0
for p in sorted(o,key=lambda p:int(p["pos"])):
    s=p["stream_index"]; t=float(p["pts_time"]); last[s]=max(last[s],t); lead=max(lead,abs(last[0]-last[1]))
print(f"video {len(v)} pkts end {vend:.3f}s  audio {len(a)} pkts end {aend}  max lead in file {lead:.2f}s")
