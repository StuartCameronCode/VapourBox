"""Write ../index.html from data/: gate.json (summarise.py), parity_step.json,
profile_m1.txt, and worker_parity.json / worker_sweep.json / worker_cost.json
(worker_measure.py). Run summarise.py first."""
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


def r1(v):
    return "–" if v is None else f"{v:.1f}"


def parity_table(d):
    out = ["<table><tr><th>Shape</th><th>SI-SDR from one piece</th><th>SI-SDR vs clean (input → output)</th>"
           "<th>Noise removed (pauses)</th><th>Programme deviation</th><th>Quiet programme: median, gated</th>"
           "<th>Lag, length</th></tr>"]
    for r in d["rows"]:
        out.append(f"<tr><td>{html.escape(r['shape'])}</td><td>{r1(r['vs_one_piece_sdr'])} dB</td>"
                   f"<td>{r['sdr_in']:.2f} → <b>{r['sdr']:.2f}</b> dB</td><td>{r['noise_removed_db']:.1f} dB</td>"
                   f"<td>{r['programme_dev_db']:.2f} dB</td>"
                   f"<td>{r1(r['quiet_level_db'])} dB, {r['quiet_gated_share'] * 100:.0f}%</td>"
                   f"<td>{r['lag']}, {r['length']}</td></tr>")
    out.append("</table>")
    return "\n".join(out)


def sweep_table(d):
    out = ["<table><tr><th>Programme</th><th>Noise</th><th>A (dB)</th><th>SI-SDR in → out</th><th>ΔSDR</th>"
           "<th>Noise removed (pauses)</th><th>Programme deviation</th><th>Quiet programme median</th>"
           "<th>Quiet windows gated (&gt; 10 dB down)</th></tr>"]
    for r in d["rows"]:
        cls = ' class="pass"' if r["attenuation"] == d["default"] else ""
        g = "–" if r["quiet_gated_share"] is None else f"{r['quiet_gated_share'] * 100:.0f}%"
        out.append(f"<tr{cls}><td>{r['programme']}</td><td>{r['noise']}</td><td>{r['attenuation']}</td>"
                   f"<td>{r['sdr_in']:.1f} → {r['sdr']:.1f}</td><td>{r['sdr'] - r['sdr_in']:+.1f}</td>"
                   f"<td>{r['noise_removed_db']:.1f} dB</td><td>{r['programme_dev_db']:.2f} dB</td>"
                   f"<td>{r1(r['quiet_level_db'])} dB</td><td>{g}</td></tr>")
    out.append("</table>")
    return "\n".join(out)


def sweep_svg(d):
    """Two panels over A: noise removed in speech pauses, and the share of
    quiet speech windows gated, for hiss and room."""
    attens = sorted({r["attenuation"] for r in d["rows"]})
    w, h, pad = 420, 240, 44
    xs = {a: pad + i * (w - 2 * pad) / (len(attens) - 1) for i, a in enumerate(attens)}
    colours = {"hiss": "#3b6fb6", "room": "#c2571a"}

    def panel(key, ymax, label, fmt, scale=1.0):
        y = lambda v: h - pad - (v * scale) / ymax * (h - 2 * pad)  # noqa: E731
        s = [f'<svg width="{w}" height="{h}" viewBox="0 0 {w} {h}" role="img" aria-label="{label}">',
             f'<line x1="{pad}" y1="{h - pad}" x2="{w - pad}" y2="{h - pad}" stroke="#999"/>',
             f'<line x1="{pad}" y1="{pad}" x2="{pad}" y2="{h - pad}" stroke="#999"/>',
             f'<text x="{w / 2}" y="16" text-anchor="middle" font-size="13">{label}</text>']
        for k in range(5):
            v = ymax * k / 4
            s.append(f'<text x="{pad - 6}" y="{y(v / scale) + 4:.1f}" text-anchor="end" font-size="11">{fmt(v)}</text>')
        for a in attens:
            s.append(f'<text x="{xs[a]:.1f}" y="{h - pad + 16}" text-anchor="middle" font-size="11">{a}</text>')
        s.append(f'<text x="{w / 2}" y="{h - 6}" text-anchor="middle" font-size="11">A, noise removed limit (dB)</text>')
        dx = xs[d["default"]]
        s.append(f'<line x1="{dx:.1f}" y1="{pad}" x2="{dx:.1f}" y2="{h - pad}" stroke="#2a8a2a" stroke-dasharray="4 3"/>')
        for i, (noise, c) in enumerate(colours.items()):
            pts = [(xs[r["attenuation"]], y(r[key] or 0)) for r in d["rows"]
                   if r["programme"] == "speech" and r["noise"] == noise]
            s.append('<polyline fill="none" stroke="%s" stroke-width="2" points="%s"/>'
                     % (c, " ".join(f"{px:.1f},{py:.1f}" for px, py in pts)))
            s.append(f'<text x="{pad + 8}" y="{pad + 14 + i * 14}" font-size="11" fill="{c}">speech + {noise}</text>')
        s.append("</svg>")
        return "".join(s)
    return (panel("noise_removed_db", 25, "Noise removed in speech pauses (dB)", lambda v: f"{v:.0f}")
            + panel("quiet_gated_share", 100, "Quiet speech gated, &gt; 10 dB down (%)", lambda v: f"{v:.0f}",
                    scale=100))


def cost_table(d):
    out = ["<table><tr><th>Minutes</th><th>Provider asked → used</th><th>restore</th><th>uvrIn</th>"
           "<th>uvrStep</th><th>uvrOut</th><th>finish</th><th>Total</th><th>× real time</th>"
           "<th>Step's share</th><th>Step's peak RSS</th></tr>"]
    for r in d["rows"]:
        used = (r["provider_used"] or "?").replace("ExecutionProvider", "")
        runs = "".join(f"<td>{r['runs'][k]:.2f} s</td>" for k in ("restore", "uvrIn", "uvrStep", "uvrOut", "finish"))
        out.append(f"<tr><td>{r['minutes']}</td><td>{r['provider']} → {used}</td>{runs}"
                   f"<td>{r['total_secs']:.1f} s</td><td><b>{r['x_realtime']:.1f}</b></td>"
                   f"<td>{r['step_share'] * 100:.0f}%</td><td>{r['step_rss_mb']} MB</td></tr>")
    out.append("</table>")
    return "\n".join(out)


def derived(wparity, wsweep, wcost):
    ship = next(r for r in wparity["rows"] if r["shape"].startswith("shipped"))
    per = next(r for r in wparity["rows"] if "own scale" in r["shape"])
    at = [r for r in wsweep["rows"] if r["programme"] == "speech" and r["attenuation"] == wsweep["default"]]
    rows = wcost["rows"]
    longest = max(r["minutes"] for r in rows)
    x = {r["provider"]: r["x_realtime"] for r in rows if r["minutes"] == longest}
    rss = [r["step_rss_mb"] for r in rows]
    xs = [r["x_realtime"] for r in rows]
    share = [r["step_share"] for r in rows]
    cost_text = (f"The step is {min(share) * 100:.0f}–{max(share) * 100:.0f} % of the render; the four ffmpeg runs "
                 f"take seconds even at {longest} minutes. Its peak RSS stays between {min(rss)} and {max(rss)} MB "
                 f"from 1 to {longest} minutes (ONNX Runtime's working memory; the gate's copy, which mapped "
                 f"whole files, grew by about 0.2 GB per file every 10 minutes). The output of the "
                 f"one-piece-at-a-time mapping is byte-identical to the whole-file mapping's. "
                 f"× real time {min(xs):.1f}–{max(xs):.1f} on this machine; x86 speeds are the gate's (§2).")
    return {
        "ship_vs_whole": f"{ship['vs_one_piece_sdr']:.1f}",
        "per_vs_whole": f"{per['vs_one_piece_sdr']:.1f}",
        "default_removed": "–".join(f"{v:.1f}" for v in sorted(r["noise_removed_db"] for r in at)),
        "cost_summary": "{}× real time on an M1's CPU and {}× with Core ML from 1 to {} minutes".format(
            *("–".join(f"{v:.0f}" for v in (min(s), max(s))) for s in
              ([r["x_realtime"] for r in rows if r["provider"] == p] for p in ("cpu", "auto"))), longest),
        "cost_text": cost_text,
    }


def main():
    wparity = json.load(open(os.path.join(DATA, "worker_parity.json")))
    wsweep = json.load(open(os.path.join(DATA, "worker_sweep.json")))
    wcost = json.load(open(os.path.join(DATA, "worker_cost.json")))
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
        wparity=parity_table(wparity),
        wparity_secs=wparity["seconds"],
        wsweep=sweep_table(wsweep),
        wsweep_svg=sweep_svg(wsweep),
        default=wsweep["default"],
        passing=", ".join(str(a) for a in wsweep["rule_passing"]) or "none",
        wcost=cost_table(wcost),
        cost_cpus=wcost["cpu_count"],
        **derived(wparity, wsweep, wcost),
    )
    with open(os.path.join(ROOT, "index.html"), "w") as f:
        f.write(page)
    print("wrote index.html")


TEMPLATE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>Issue #164: UVR-DeNoise-Lite add-on: the x86 speed gate and the step as built (task #155)</title>
<style>
body {{ font: 15px/1.5 -apple-system, "Segoe UI", sans-serif; max-width: 1100px; margin: 2em auto; padding: 0 1em; color: #222; }}
h1 {{ font-size: 1.5em; }} h2 {{ margin-top: 2em; border-bottom: 1px solid #ddd; }}
table {{ border-collapse: collapse; font-size: 13px; margin: 1em 0; }}
td, th {{ border: 1px solid #ccc; padding: 3px 7px; text-align: left; vertical-align: top; }}
th {{ background: #f3f3f3; }}
tr.fail td {{ background: #fde8e8; }} tr.pass td {{ background: #e8f6e8; }}
.box {{ border-left: 4px solid #c33; background: #fbf3f3; padding: .6em 1em; margin: 1em 0; }}
.box.ok {{ border-left-color: #2a8a2a; background: #f2f9f2; }}
svg {{ margin-right: 1em; }}
code {{ background: #f4f4f4; padding: 0 3px; }}
</style></head><body>
<h1>UVR-DeNoise-Lite as a soundtrack denoiser: the x86 speed gate, and the step as built (issue #164, task #155)</h1>
<p>Gate: 2026-12-05; the step as built: 2026-12-06. Follow-up to task #153's probe,
<a href="../issue-164-uvr-rnnoise-addons/index.html">issue-164-uvr-rnnoise-addons</a>, which found
UVR-DeNoise-Lite clearly better than DeepFilterNet on speech under hiss and room noise, and left one condition
before building it as an add-on: <b>measure its CPU speed on x86 Linux, Windows and the Intel Mac first</b>
(it had only been timed on an M1), and stop below 10× real time.</p>

<div class="box"><b>Verdict: {verdict}.</b> The plan's rule, stated before measuring:
<i>median ≥ 10× real time with the CPU provider, chunked (60 s pieces, 2 s cross-fades), at 10 minutes, on each
of the three x86 runners.</i> Below it: {fails}. Linux passed (13.6× and 19.0×, two different CPUs), Windows
barely (10.3×, two physical cores). Work stopped there, as the plan required, and the user chose to
<b>build it anyway</b>, telling Intel Mac users that it runs at about 8× real time there (§5).</div>

<div class="box ok"><b>As built</b> (§6–§8, the worker's own render on an M1): the shipped step is
{ship_vs_whole} dB SI-SDR from UVR's own one-piece shape; the default limit is <b>{default} dB</b>, chosen by the
rule stated in the plan; at it, speech pauses lose {default_removed} dB of noise and quiet speech is never
taken down more than that; the step runs at {cost_summary}, and its memory does not grow with the length.</div>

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
minutes, counted in RSS but reclaimable); the shipped step maps one piece at a time instead (§8).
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

<h2>5. The decision</h2>
<p>The gate failed on the Intel Mac only, so work stopped and three options went to the user: (a) build it
anyway, saying that Intel Macs run it at ~8× (a 2-hour film's soundtrack in ~15 minutes, beside a picture
pipeline that is usually far slower); (b) offer it only where it passes; (c) RNNoise <code>std.rnnn</code>
through FFmpeg's <code>arnndn</code>, #153's fallback (~110× real time, BSD-3, but much less noise removed and
music treated as noise). <b>The user chose (a).</b> The add-on is <code>audio-uvr-denoise</code>; the step is
<code>worker/templates/audio_uvr_denoise.py</code> (the gate's copy, <code>scripts/audio_uvr_denoise.py</code>,
is kept as what was measured above); the job log on an Intel Mac says how long to expect.</p>

<h2>6. The shipped step against UVR</h2>
<p>From here on every number is the worker's own render (<code>scripts/worker_measure.py</code>): a source file
is made from the fixture, <code>vapourbox-worker --audio-plan</code> prints the job's argument lists, and they
are run in order (the first ffmpeg run, <code>uvrIn</code>, the step, <code>uvrOut</code>, the finish), so the
output is the <code>restored.wav</code> the encoder maps. Measures are #153's (<code>quality.measure</code>:
SI-SDR against the clean reference, noise removed in the frames the reference marks quiet, programme deviation
in the loud ones, and the quiet-programme figures), on #147's fixtures (small_clip.mp4's speech and music at
−23 dBFS) under #153's hiss (−43 dBFS) and room noise (−40 dBFS, wandering ±6 dB).</p>
<p>A {wparity_secs} s programme whose loudness changes from piece to piece (14 s segments of speech, music,
speech 12 dB down, room noise alone, music 10 dB down, speech 6 dB down, repeated) under room noise, at
A = 100 (no limit), in three shapes:</p>
{wparity}
<p>The shipped step (60 s pieces scaled by the whole input's largest magnitude, as UVR scales) is
{ship_vs_whole} dB from UVR's one piece; #153's per-piece scaling is {per_vs_whole} dB from it. That is the
reason for the whole input's scale: a piece's output does not depend on where the boundaries fall. It is not
a quality argument: on this programme the per-piece version was slightly gentler (more SI-SDR, fewer quiet
windows gated). At A = 100 all three cost SI-SDR here: 35–41 % of the quiet-but-audible windows are
taken more than 10 dB down, #153's finding that UVR is a noise gate, which is what the limit (§7) is for. The
noise removed is large because one segment in six is noise alone.</p>

<h2>7. Strength and the default</h2>
<p>The step's output is <code>x + m (y − x)</code> with <code>m = 1 − 10<sup>−A/20</sup></code>: wherever the
model gates, the sound falls by at most A dB (A = 100 means no limit). The plan stated the rule for the default
before measuring: <i>the largest A in {{6, 9, 12, 15, 18, 24, 30}} whose share of quiet speech windows gated
(more than 10 dB down) is at most 10 % under both noises while removing at least 6 dB in the pauses; if none,
12.</i> Passing: {passing}; <b>the default is {default} dB</b> (highlighted).</p>
<figure>{wsweep_svg}
<figcaption>Speech under hiss and room noise, the worker's render at each limit. Left: noise removed in the
pauses (the reference's quietest fifth of 20 ms frames). Right: quiet-but-audible speech windows taken more
than 10 dB down. The dashed line is the default.</figcaption></figure>
{wsweep}
<p><b>Limits of the rule.</b> "Gated" counts windows more than 10 dB down, so at A ≤ 10 nothing can be gated
by construction, and the rule in effect picks the largest step below 10 dB. The quiet-programme figures need
programme quieter than −30 dBFS and 3 dB above the noise; the music fixture has none ("–"), and its noise
removed is near 0 because its quietest frames are still music. Music loses SI-SDR as A rises (−2.4 dB at
A = 100 under hiss): the model takes some of it for noise. Synthetic noise on one clip's speech and music;
no listening test.</p>

<h2>8. Cost of the worker's step</h2>
<p>The speech + room fixture looped to 1, 10 and 60 minutes, at the default, on a local M1 MacBook
({cost_cpus} cores, doing other work), one run each; every run of the render timed, and the step's peak
RSS:</p>
{wcost}
<p>{cost_text}</p>
<p><b>Limits.</b> One run per case on a laptop doing other work: the CPU's 8.9× at 60 minutes against 13.7× at 10
is that machine under seven minutes of full load, not the step slowing with length (the step's work per
second of sound is the same in every piece). Core ML gets faster with length because its one-off model
compile is spread over more sound.</p>

<h2>9. Not tested</h2>
<ul>
<li>A real capture with real noise (#153's condition 3): the repository has no source with sound but
small_clip.mp4, so every fixture is synthetic noise over its speech and music.</li>
<li>Listening tests.</li>
<li>Real Intel Mac hardware (only CI's i7-8700B VM), a Windows machine with a GPU (DirectML), desktop CPUs with
more than 4 cores, and the step's speed on x86 beyond the gate's runs.</li>
<li>Surround: 5.1 runs as three stereo pairs (FL+FR, FC+LFE, SL+SR), checked for layout and length in the heavy
test, never for quality; LFE through a stereo speech model is not what it was trained on.</li>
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
# The step as built (§6-§8): the debug worker built, deps/&lt;platform&gt; and the two add-ons in &lt;repo&gt;/addons,
# #147's fixtures (its scripts/fixtures.py) and #153's room noise (its scripts/fixtures_noise.py) in $WORK/fx:
WORK=&lt;scratch&gt; FFMPEG=&lt;deps&gt;/ffmpeg/ffmpeg REPO=&lt;repo&gt; PYTHONPATH=&lt;repo&gt;/addons/ai-runtime/site-packages \\
    &lt;deps&gt;/python/bin/python3 scripts/worker_measure.py sweep parity cost
python3 scripts/summarise.py &amp;&amp; python3 scripts/render.py
</pre>
</body></html>
"""

if __name__ == "__main__":
    main()
