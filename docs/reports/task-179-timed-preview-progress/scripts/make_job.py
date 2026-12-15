#!/usr/bin/env python3
"""A timed-preview job from a saved preset (task #179).

Usage: make_job.py <preset.json> <source> <model.json> <out.mkv> <start> <frames> [--span]

<model.json> is `vapourbox-worker --probe-source <source>`'s output; the job
carries it inline, as the app's encodeJobFor does. --span adds Crop &
Resize's Live Action SPAN 2x (the upscale-general add-on), as in the
reported job. Prints the job JSON.
"""
import json
import sys
import uuid

preset, source, model_path, out, start, frames = sys.argv[1:7]
start, frames = int(start), int(frames)
p = json.load(open(preset))
model = json.load(open(model_path))
pl = p["pipeline"]
pl["deinterlace"]["tff"] = True
if "--span" in sys.argv:
    pl["cropResize"].update(enabled=True, useIntegerUpscale=True,
                            upscaleMethod="liveAction", upscaleFactor=2)
job = dict(
    id=str(uuid.uuid4()),
    inputPath=source,
    outputPath=out,
    startFrame=start,
    endFrame=start + frames - 1,
    totalFrames=frames,
    qtgmcParameters=pl["deinterlace"],
    processingPipeline=pl,
    encodingSettings=p["encodingSettings"],
    detectedFieldOrder="tff",
    previewClip=True,
    source=model,
)
print(json.dumps(job))
