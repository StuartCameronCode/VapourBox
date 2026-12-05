"""Write ../index.html from data/: gate.json (summarise.py), parity_step.json,
profile_m1.txt. Run summarise.py first."""
import html
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
DATA = os.path.join(ROOT, "data")

RUNNER = {
    "linux-x64": "ubuntu-24.04", "windows-x64": "windows-latest", "macos-x64": "macos-15-intel",
    "macos-arm64": "macos-15",
}


def run_id(fname):
    return fname.rsplit("-run", 1)[1][:-5] if "-run" in fname else "local"


def table(rows, gating_only):
    out = ["<table><tr><th>Platform</th><th>Machine</th><th>CPU (logical / physical)</th><th>Run</th>"
           "<th>Minutes</th><th>Shape</th><th>Provider asked → used</th><th>× real time, 3 runs</th>"
           "<th>Median</th><th>Step's share</th><th>Peak RSS</th></tr>"]
    for r in rows:
        gate = r["platform"] in ("linux-x64", "windows-x64", "macos-x64") and r["minutes"] == 10 \
            and r["shape"] == "chunked" and r["provider"] == "cpu"
        if gating_only and not gate:
            continue
        cls = ""
        if gate:
            cls = ' class="fail"' if r["median"] < 10 else ' class="pass"'
        used = r["provider_used"].replace("ExecutionProvider", "")
        machine = RUNNER.get(r["platform"], "") if run_id(r["file"]) != "local" else "MacBook (M1), local"
        out.append(
            f"<tr{cls}><td>{r['platform']}</td><td>{machine}</td><td>{html.escape(r['cpu'] or '?')} "
            f"({r['logical_cpus']} / {r.get('physical_cpus') or '?'})</td><td>{run_id(r['file'])}</td>"
            f"<td>{r['minutes']:g}</td><td>{r['shape']}</td><td>{r['provider']} → {used}</td>"
            f"<td>{', '.join(f'{v:.1f}' for v in r['x_realtime'])}</td><td><b>{r['median']:.1f}</b></td>"
            f"<td>{r['step_share'] * 100:.0f}%</td><td>{r['peak_rss_mb']} MB</td></tr>")
    out.append("</table>")
    return "\n".join(out)


def main():
    gate = json.load(open(os.path.join(DATA, "gate.json")))
    parity = json.load(open(os.path.join(DATA, "parity_step.json")))
    profile = open(os.path.join(DATA, "profile_m1.txt")).read().strip()
    rows = gate["rows"]
    v = gate["verdict"]
    fails = ", ".join(f"{r['platform']} run {run_id(r['file'])}: {r['median']:.1f}×" for r in v["failures"])
    page = TEMPLATE.format(
        verdict="PASS" if v["passes"] else "FAIL",
        fails=html.escape(fails or "none"),
        gating=table(rows, True),
        everything=table(rows, False),
        parity_whole=parity["whole_vs_port_sisdr_db"],
        parity_chunk=parity["chunked_vs_whole_sisdr_db"],
        parity_det="yes" if parity["deterministic"] else "NO",
        profile=html.escape(profile),
    )
    with open(os.path.join(ROOT, "index.html"), "w") as f:
        f.write(page)
    print("wrote index.html")


TEMPLATE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>Issue #164: UVR-DeNoise-Lite add-on, x86 speed gate (task #155)</title>
<style>
body {{ font: 15px/1.5 -apple-system, "Segoe UI", sans-serif; max-width: 1100px; margin: 2em auto; padding: 0 1em; color: #222; }}
h1 {{ font-size: 1.5em; }} h2 {{ margin-top: 2em; border-bottom: 1px solid #ddd; }}
table {{ border-collapse: collapse; font-size: 13px; margin: 1em 0; }}
td, th {{ border: 1px solid #ccc; padding: 3px 7px; text-align: left; vertical-align: top; }}
th {{ background: #f3f3f3; }}
tr.fail td {{ background: #fde8e8; }} tr.pass td {{ background: #e8f6e8; }}
.box {{ border-left: 4px solid #c33; background: #fbf3f3; padding: .6em 1em; }}
code {{ background: #f4f4f4; padding: 0 3px; }}
</style></head><body>
<h1>UVR-DeNoise-Lite as a soundtrack denoiser: the x86 speed gate (issue #164, task #155)</h1>
<p>Date: 2026-12-05. Follow-up to task #153's probe,
<a href="../issue-164-uvr-rnnoise-addons/index.html">issue-164-uvr-rnnoise-addons</a>, which found
UVR-DeNoise-Lite clearly better than DeepFilterNet on speech under hiss and room noise, and left one condition
before building it as an add-on: <b>measure its CPU speed on x86 Linux, Windows and the Intel Mac first</b>
(it had only been timed on an M1), and stop below 10× real time.</p>

<div class="box"><b>Verdict: {verdict}.</b> The plan's rule, stated before measuring:
<i>median ≥ 10× real time with the CPU provider, chunked (60 s pieces, 2 s cross-fades), at 10 minutes, on each
of the three x86 runners.</i> Below it: {fails}. Linux passed (13.6× and 19.0×, two different CPUs), Windows
barely (10.3×, two physical cores). <b>The add-on was not built</b>; whether to build it anyway, accept a lower
bar for Intel Macs, or switch to RNNoise (<code>arnndn</code> with Xiph's BSD-3 model, ~110×) is the user's
decision.</div>

<h2>1. What was measured</h2>
<p>Exactly what a user would wait for, in the shape the add-on would run (the plan's Phase 2), with the deps
bundle's own Python and FFmpeg (deps 1.18.0) and the <code>ai-runtime</code> add-on's pinned wheels for each
platform (ONNX Runtime 1.31.1 on Linux and macOS arm64, onnxruntime-directml 1.24.4 on Windows, 1.23.2 on Intel
Macs; NumPy 2.5.4), installed from the manifest and checked by SHA-256
(<code>scripts/install_ai_runtime.py</code>). Each run, in fresh processes, timed whole
(<code>scripts/speed_probe.py</code>):</p>
<ol>
<li>FFmpeg: the 48 kHz stereo fixture → <code>aresample=44100</code> → raw <code>f32le</code>;</li>
<li>the deps Python running <code>scripts/audio_uvr_denoise.py</code>, the step the worker would have run:
session creation, a first pass for the whole input's largest magnitude (UVR's scale), then the network over
60 s pieces with 2 s cross-fades, written as it goes (<code>--piece 60 --overlap 2</code>, “chunked”), or as one
piece (“whole”, UVR's own shape, memory grows with length);</li>
<li>FFmpeg: back to 48 kHz WAV.</li>
</ol>
<p>× real time = programme seconds ÷ wall-clock seconds of the three. Three repeats per case; the median
decides. Peak RSS is step 2's. The fixture is synthetic (pink noise and three tones with a slow tremolo,
FFmpeg lavfi): the network's cost does not depend on the content, as every window has the same shape. The
model: <code>Scripts/models/make_audio_uvr_denoise.py --hosted</code> on the CI Linux runner, from
<code>UVR-DeNoise-Lite.pth</code> (SHA-256 0023492f…, TRvlvr/model_repo) — the same graph as #153's export, though
not byte-identical to it (§4). Workflow: <code>.github/workflows/probe-uvr-speed.yml</code>, runs
47492387822 and 47492664353 (on branch <code>stuart/155-probe-uvr-speed</code>; the first run's Windows leg
failed on a relative add-on path, fixed for the second).</p>

<h2>2. The gate</h2>
{gating}
<p><b>Limits.</b> Hosted runners are virtual machines with 2–4 cores, shared hardware and noisy neighbours: the
same Intel Mac image gave 8.9× and 7.7×, Linux 13.6× (AMD EPYC 7763) and 19.0× (Xeon 6975P-C) on two draws. A
user's desktop with more cores would be faster, an older Intel Mac slower; the i7-8700B runner (a 2018 Mac mini,
4 of its 6 cores) is newer than many Intel Macs still in use. The gate was meant to be conservative and is
applied as stated.</p>

<h2>3. Where the time goes</h2>
<p>On the M1 (<code>scripts/profile_step.py</code>, one minute of stereo, 60 s pieces):</p>
<pre>{profile}</pre>
<p>The network is ~90 % of the step. The plan allowed one speed-up of the NumPy side before judging (the
inverse STFT's overlap-add is already two slices rather than #153's Python loop, and the STFT a strided view):
even a free NumPy path would lift the Intel Mac's 8.9× to under 10×. The rest is ONNX Runtime running the
network (4.4 M parameters, but convolutions over a 2 × 1025 × 512 spectrogram window per call, batch 1); ONNX Runtime already uses every core by
default.</p>

<h2>4. Everything else measured</h2>
{everything}
<ul>
<li><b>Windows: DirectML fell back to the CPU</b> on the GPU-less runner (“auto → CPU”): the session failed on
DirectML and <code>ai_runtime.session()</code> retried on the CPU, at the same speed. A real GPU was not
measured.</li>
<li><b>The hosted Apple Silicon runner is slow on the CPU</b> (5.3–5.8× at 10 min; Core ML 12–13.5×), against
12–17× on a real M1 in #153 (10.2× CPU and 21.1× Core ML on the local M1 here, a laptop doing other work): a 3-core VM. Apple Silicon is not gated (Core ML is
what it would use).</li>
<li><b>Memory.</b> Chunked peak RSS was 1.0–1.1 GB at 1 minute and 1.4–1.9 GB at 10; whole-file 3.5 GB at 10.
The growth in the chunked rows is the input and output memory maps (file-backed pages, ~0.2 GB each at 10
minutes, counted in RSS but reclaimable); a shipped step would read and write the files in pieces instead.
ONNX Runtime's working memory is the ~1 GB floor.</li>
<li><b>The step is UVR's path.</b> As one piece it matches #153's NumPy port of UVR (126–143 dB from UVR's own
PyTorch output) to <b>{parity_whole} dB</b> SI-SDR; chunked with the whole input's scale it is
<b>{parity_chunk} dB</b> from one piece (#153's per-piece scaling: 27–29 dB); two runs byte-identical:
{parity_det} (<code>scripts/parity_step.py</code>, #153's speech + room-noise fixture tiled to 70 s; SI-SDR
against the port, not against a clean reference).</li>
<li><b>The ONNX export is not byte-identical across PyTorch builds</b>: 8817e505… on macOS arm64 (#153's,
torch 2.15.0) and 4934cd99… from the Linux CPU wheel of the same version, from the same checkpoint. A hosted
file's hash must be the uploaded file's; the conversion script now says so.</li>
<li>The ONNX file (opset 17, IR 8) loads and runs in ONNX Runtime 1.23.2 (the Intel Mac rows), the oldest the
<code>ai-runtime</code> add-on installs.</li>
</ul>

<h2>5. Decisions and what was not done</h2>
<ul>
<li><b>Stopped at the gate</b>, as the plan required: no manifest, worker step, app setting or credits were
built. The step itself, the probe and the conversion option are kept so a decision to build can start from
measured code: <code>scripts/audio_uvr_denoise.py</code> would move to <code>worker/templates/</code>.</li>
<li>The options for the user: (a) build it anyway, saying in the panel that Intel Macs run it at ~8× (a
2-hour film's soundtrack in ~15 minutes, beside a picture pipeline that is usually far slower); (b) offer it
only where it passes (not on Intel Macs); (c) RNNoise <code>std.rnnn</code> through FFmpeg's
<code>arnndn</code>, #153's fallback: ~110× real time, an exact dry/wet <code>mix</code>, BSD-3, but it removes
much less noise and treats music as noise (#153 §5).</li>
<li>Not measured: real Intel Mac hardware, a Windows machine with a GPU (DirectML), desktop CPUs with more than
4 cores, quality on a real capture (#153's condition 3; none with sound in the repository).</li>
</ul>

<h2>Reproducing</h2>
<pre>
# CI (all four platforms): push a change to the workflow on a stuart/155-probe-* branch, or dispatch it.
#   gh run download &lt;run&gt; -n speed-&lt;platform&gt;  →  data/speed-&lt;platform&gt;-run&lt;run&gt;.json
# Local, with a deps bundle and the ai-runtime add-on installed:
&lt;deps&gt;/python/bin/python3.12 scripts/speed_probe.py --python &lt;deps&gt;/python/bin/python3.12 \\
    --ffmpeg &lt;deps&gt;/ffmpeg/ffmpeg --model audio-uvr-denoise-lite.onnx --ai-runtime &lt;addons&gt;/ai-runtime \\
    --label macos-arm64-m1 --minutes 10 --shapes chunked --providers cpu,auto --out data/speed-macos-arm64-m1-local.json
&lt;deps&gt;/python/bin/python3.12 scripts/profile_step.py &lt;addons&gt;/ai-runtime audio-uvr-denoise-lite.onnx &gt; data/profile_m1.txt
python scripts/parity_step.py &lt;#153's sh44.wav&gt; audio-uvr-denoise-lite.onnx   # #153's venv
python3 scripts/summarise.py &amp;&amp; python3 scripts/render.py
</pre>
</body></html>
"""

if __name__ == "__main__":
    main()
