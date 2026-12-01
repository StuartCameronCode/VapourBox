"""Fill the report's tables from data/*.json, so no number is copied by hand.

index.html holds markers <!--T:name--> ... <!--/T:name-->; everything between
a pair is replaced with the table built here. Run last.
"""
import os
import re

from lib import HERE, load

ROOT = os.path.join(HERE, "..")
Q = load("quality.json")
C = load("cost.json")
P = load("uvr_parity.json")
FACTS = load("rnnoise_facts.json")
ORIGIN = load("rnnoise_origin.json")


def fmt(v, digits=1, signed=False):
    if v is None:
        return "–"
    if isinstance(v, bool):
        return "yes" if v else "no"
    if isinstance(v, (int, float)):
        s = f"{v:+.{digits}f}" if signed else f"{v:.{digits}f}"
        return s.replace("-", "−")
    return str(v)


def row_of(prog, noise, cand):
    for r in Q:
        if r["programme"] == prog and r["noise"] == noise and r["candidate"] == cand:
            return r
    return None


def wrap(caption, head, rows, best=()):
    h = [f"<div class=tablewrap><table><caption>{caption}</caption><tr>"]
    h += [f"<th>{c}</th>" for c in head] + ["</tr>"]
    for r in rows:
        cls = " class=best" if r[0] in best else ""
        h.append(f"<tr{cls}>" + "".join(f"<td>{c}</td>" for c in r) + "</tr>")
    h.append("</table></div>")
    return "".join(h)


def quality_table(noise, caption, best):
    cands = [r["candidate"] for r in Q if r["programme"] == "speech" and r["noise"] == noise]
    head = ["Candidate", "ΔSDR speech", "ΔSDR music", "ΔSDR tone", "noise removed (speech pauses) dB",
            "programme dev (speech) dB", "quiet programme, median level change dB",
            "quiet windows gated (&gt;10 dB down)"]
    if noise == "hiss":
        head += ["clean SDR speech", "clean SDR music"]
    head += ["lag"]
    rows = []
    for c in cands:
        s, m, t = (row_of(p, noise, c) for p in ("speech", "music", "tone"))
        r = [c] + [fmt(x["sdr"] - x["sdr_in"], 2, True) for x in (s, m, t)]
        r += [fmt(s["noise_removed_db"]), fmt(s["programme_dev_db"], 2), fmt(s["quiet_level_db"], 1, True),
              f"{s['quiet_gated_share'] * 100:.0f} %"]
        if noise == "hiss":
            r += [fmt(s.get("clean_sdr")), fmt(m.get("clean_sdr"))]
        r += [fmt(s["lag"], 0)]
        rows.append(r)
    return wrap(caption, head, rows, best)


T = {}
T["origin"] = wrap(
    "Each arnndn model file against xiph/rnnoise v0.1's src/rnn_data.c (BSD-3-Clause), weight by weight "
    "(rnnoise_std_origin.py).",
    ["Model", "Values", "Values differing from Xiph's", "Identical to Xiph's v0.1 model"],
    [[m, v["values"], v["values_differing_from_xiph"], fmt(v["identical_to_xiph_v0_1"])]
     for m, v in ORIGIN["models"].items()], best=("std",))

mix = {r["mix"]: r for r in FACTS["mix"]}
T["facts"] = wrap(
    "What the bundled ffmpeg's arnndn does (rnnoise_facts.py, model std, the speech + hiss fixture).",
    ["Question", "Measured"],
    [["Rate it runs at", f"48 kHz only: fed 44.1 or 32 kHz, ffmpeg inserts aresample before it "
                        f"(output {FACTS['input_44100']['output_stream'].split(',')[0]} Hz)"],
     ["Delay", f"{FACTS['lag_samples_vs_input']} samples (10 ms; a click train: "
               f"{FACTS['lag_samples_click_train']}), constant"],
     ["Length", f"{FACTS['length_change']:+d} frames: the last 10 ms of input are never output"],
     ["Channels", "independent: a silent channel stays silent (peak "
                  f"{FACTS['silent_channel_out_peak']:g}), the other channel is identical to the stereo run's "
                  f"({fmt(FACTS['left_equal_to_stereo_run_left'])}); identical channels stay identical "
                  f"({fmt(FACTS['identical_channels_stay_identical'])})"],
     ["mix 0 … 1", "exactly mix × output + (1 − mix) × the input delayed by 480 samples (largest difference "
                   f"{max(mix[m]['max_abs_vs_blend_with_delayed_input'] for m in (1, 0.5, 0)):g})"],
     ["mix −1", "exactly the removed part (delayed input − output; largest difference "
                f"{mix[-1]['max_abs_vs_removed_part']:g})"],
     ["Deterministic", f"two runs byte-identical: {fmt(FACTS['deterministic_two_runs'])}; one filter thread "
                       f"against the default: {fmt(FACTS['same_with_one_filter_thread'])}"]])

T["hiss"] = quality_table(
    "hiss",
    "Pink hiss, −43 dBFS (20 dB below the programme; task #147's fixture). ΔSDR = SI-SDR gain over the noisy input "
    "(positive is better). Noise removed / programme deviation: ventura8's two figures on the speech programme. Quiet "
    "programme: 50 ms windows where the clean speech is below −30 dBFS but at least 3 dB above the added noise (" +
    f"{row_of('speech', 'hiss', 'arnndn std')['quiet_window_share'] * 100:.0f} % of the fixture). Clean SDR = the "
    "candidate run on the clean reference. Lag in samples.",
    best=("afftdn nr=12 (worker default)", "UVR-DeNoise"))
T["room"] = quality_table(
    "room",
    "Room noise (low-passed pink plus a little hiss, level wandering ±6 dB, −40 dBFS mean). Columns as above.",
    best=("afftdn nr=12 (worker default)", "UVR-DeNoise"))

conv = P["conversion"]["models"]
T["conversion"] = wrap(
    "The exported networks (make_audio_uvr_denoise.py): the ONNX graph against UVR's network on one window "
    f"(opset {P['conversion']['opset']}, torch {P['conversion']['torch']}, onnxruntime "
    f"{P['conversion']['onnxruntime']}).",
    ["Model", "Parameters", "ONNX MB", "Input", "LSTM nodes", "max |Δ| uniform", "max |Δ| spectrogram-like"],
    [[m, f"{v['parameters']:,}", f"{v['onnx_bytes'] / 1e6:.1f}", "×".join(map(str, v["input_shape"])),
      v["lstm_nodes"], f"{v['parity'][0]['max_abs_diff']:.1e}", f"{v['parity'][1]['max_abs_diff']:.1e}"]
     for m, v in conv.items()])
T["parity"] = wrap(
    "End to end: the NumPy path with the ONNX network against UVR's own run (audio-separator 0.49.1, PyTorch, CPU) "
    "on the same 44.1 kHz input (parity.py). Times are of the model path alone, 14 s of audio.",
    ["Fixture", "Model", "Provider", "SI-SDR vs UVR's output", "max |Δ|", "ours s", "UVR's (PyTorch CPU) s"],
    [[r["fixture"], r["model"], r["provider"].replace("ExecutionProvider", ""), f"{r['sdr_vs_uvr']:.1f} dB",
      f"{r['max_abs_diff']:.1e}", fmt(r["secs_ours"], 2), fmt(r["secs_uvr_pytorch_cpu"], 1)]
     for r in P["end_to_end"]])

speed_rows = []
for op in C["speed"]:
    runs = {r["minutes"]: r for r in op["runs"]}
    one, ten = runs.get(1), runs.get(10)
    skip = "not measured*" if "not_measured_at_10" in op else "–"
    speed_rows.append([op["op"], fmt(one["realtime_x"], 1), fmt(one["peak_rss_mb"], 0),
                       fmt(ten["realtime_x"], 1) if ten else skip, fmt(ten["peak_rss_mb"], 0) if ten else skip,
                       fmt(one.get("session_secs"), 1) if "session_secs" in one else "–"])
T["speed"] = wrap(
    "Speed and peak memory on the speech + room fixture tiled to 1 and 10 minutes (48 kHz stereo float WAV; one "
    "process per run, timed whole: decode, resampling, model, write; M1-class Apple Silicon). ×RT = minutes of "
    "audio per minute of wall time. Session = seconds to create the ONNX Runtime session (Core ML compiles there "
    "and on the first run).",
    ["Run", "1 min ×RT", "1 min MB", "10 min ×RT", "10 min MB", "session s"], speed_rows) + "".join(
    f"<p class=limit>* {op['op']}: {op['not_measured_at_10']}.</p>" for op in C["speed"] if "not_measured_at_10" in op)

T["determinism"] = wrap(
    "Two runs on the same 14 s input: byte-identical output? And Core ML against CPU for the same model.",
    ["Run", "Identical", "Between them"],
    [[d["op"], fmt(d["identical"]), f"SI-SDR {d['sdr_between']:.1f} dB, max |Δ| {d['max_abs_diff']:.1e}"
      if "sdr_between" in d else ""] for d in C["determinism"]])
T["chunking"] = wrap(
    "3 minutes, whole against pieces with 2 s linear cross-fades, each piece scaled by its own largest magnitude "
    "(Core ML).",
    ["Model", "Chunk s", "SI-SDR chunked vs whole", "max |Δ| near seams", "max |Δ| elsewhere",
     "SI-SDR vs clean, whole", "SI-SDR vs clean, chunked"],
    [[r["op"], r["chunk_secs"], fmt(r["sdr_chunked_vs_whole"], 1), f"{r['max_abs_diff_near_seams']:.2e}",
      f"{r['max_abs_diff_elsewhere']:.2e}", fmt(r["sdr_vs_reference_whole"], 2),
      fmt(r["sdr_vs_reference_chunked"], 2)] for r in C["chunking"]])

path = os.path.join(ROOT, "index.html")
html = open(path).read()
for name, body in T.items():
    pat = re.compile(rf"(<!--T:{name}-->).*?(<!--/T:{name}-->)", re.S)
    if not pat.search(html):
        raise SystemExit(f"index.html has no marker for {name}")
    html = pat.sub(lambda m: m.group(1) + body + m.group(2), html)
open(path, "w").write(html)
print("tables written:", ", ".join(T))
