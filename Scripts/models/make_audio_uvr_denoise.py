#!/usr/bin/env python3
"""Convert UVR-DeNoise and UVR-DeNoise-Lite (TRvlvr/model_repo, release
all_public_uvr_models) to ONNX, network only.

Written for task #153's probe (docs/reports/issue-164-uvr-rnnoise-addons);
task #155 added `--hosted`, which writes only the Lite model, as
audio-uvr-denoise-lite.onnx: the file the `audio-uvr-denoise` add-on
(app/assets/addons/audio-uvr-denoise.json) downloads from addon-models-v1.
The export is not byte-identical across PyTorch builds (same graph; macOS
arm64 torch 2.15.0 gives 8817e505..., the Linux CI wheel 4934cd99...), so
the manifest's hash is the uploaded file's: the one made on macOS arm64
(docs/reports/issue-164-uvr-denoise-addon). The checkpoint is pinned below by
URL and SHA-256. ONNX opset 17 (IR version 8 with onnx 1.23.2), loadable by
ONNX Runtime 1.23.2, the oldest the ai-runtime add-on installs (Intel Macs).

What the models are: Ultimate Vocal Remover's VR-architecture v5.1 networks
(CascadedNet: three cascaded U-Nets with ASPP and a bidirectional LSTM,
lib_v5/vr_network/nets_new.py), trained to output the *noise* of a
recording as a magnitude mask. UVR's VR model table
(models/VR_Models/model_data/model_data.json, keyed by the MD5 of each file's
last 10,240,000 bytes) gives:

    UVR-DeNoise.pth       44c55d8b...  4band_v3              nout 48, nout_lstm 128
    UVR-DeNoise-Lite.pth  51ea8c43...  1band_sr44100_hl1024  nout 16, nout_lstm 128

The network is rebuilt from python-audio-separator's copy of UVR's lib_v5
(audio_separator 0.49.1, audio_separator/separator/uvr_lib_v5/vr_network,
MIT; UVR's own code is MIT too) and loaded with
torch.load(weights_only=True) and strict=True: every tensor of each
checkpoint is used and none is missing.

The exported graph is UVR's CascadedNet.predict_mask for one window, batch 1,
at UVR's default window of 512 frames, static shapes (so Core ML can take the
whole graph):

    input   "mag"   (1, 2, bins + 1, 512) float32, the stereo magnitude
                     spectrogram scaled as UVR scales it (divided by the
                     padded file's largest value)
    output  "mask"  (1, 2, bins + 1, 384) float32, the noise mask for the
                     window's middle 384 frames (64 dropped at each edge)

bins + 1 = 673 for UVR-DeNoise, 1025 for the Lite model. One departure:
ASPP's AdaptiveAvgPool2d((1, None)) is exported as a mean over the frequency
axis (the same operation), because Core ML refuses the AveragePool it
otherwise becomes. The parity check compares the export with the network as
UVR builds it, unmodified. Everything around
the network (band split, STFT, windowing, aggression, inverse STFT) is NumPy
code: worker/templates/audio_uvr_denoise.py (the Lite model's path, which
the add-on runs), ported from docs/reports/issue-164-uvr-rnnoise-addons/scripts/uvr_numpy.py.

Licence: the weights state none (the repository has no licence file and an
empty README); per CLAUDE.md "Attribution" they are offered only as a
user-chosen add-on, credited as "no licence stated". The network code is MIT.

Usage (a venv with torch, onnx, onnxruntime and audio-separator==0.49.1):

    python Scripts/models/make_audio_uvr_denoise.py <dir with the .pth files> <out dir> [--hosted]

Writes uvr-denoise.onnx, uvr-denoise-lite.onnx and conversion.json (hashes,
opset, and PyTorch-vs-ONNX Runtime agreement on random and spectrogram-like
input); with --hosted, only audio-uvr-denoise-lite.onnx and conversion.json.
The checkpoints: TRvlvr/model_repo's release all_public_uvr_models
(https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/<file>),
each checked against the SHA-256 below.
"""
import hashlib
import json
import math
import os
import sys

import numpy as np

MODELS = {
    "UVR-DeNoise": {
        "file": "UVR-DeNoise.pth",
        "sha256": "5addf43ece5bddd18da9f575a02d7ffdb32342414e6ad7ac8d1dd7a04138a628",
        "uvr_hash": "44c55d8b5d2e3edea98c2b2bf93071c7",
        "bins": 672, "nout": 48, "nout_lstm": 128,
        "out": "uvr-denoise.onnx",
    },
    "UVR-DeNoise-Lite": {
        "file": "UVR-DeNoise-Lite.pth",
        "sha256": "0023492fe98c406817b5253965de19ede65d1c147db015a3a428f07602e99571",
        "uvr_hash": "51ea8c43a6928ed3c10ef5cb2707d57b",
        "bins": 1024, "nout": 16, "nout_lstm": 128,
        "out": "uvr-denoise-lite.onnx",
    },
}
HOSTED_OUT = "audio-uvr-denoise-lite.onnx"
WINDOW = 512
OPSET = 17
# audio-separator's VRSeparator picks nn_arch_size as the nearest of these to
# the file size in KiB; only 218409 changes the network (nout 64).
NN_ARCH_SIZES = [31191, 33966, 56817, 123821, 123812, 129605, 218409, 537238, 537227]


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def uvr_hash(path):
    with open(path, "rb") as f:
        f.seek(-10000 * 1024, 2)
        return hashlib.md5(f.read()).hexdigest()


def build(spec, path):
    import torch
    from audio_separator.separator.uvr_lib_v5.vr_network import nets_new

    arch = min(NN_ARCH_SIZES, key=lambda x: abs(x - math.ceil(os.stat(path).st_size / 1024)))
    net = nets_new.CascadedNet(spec["bins"] * 2, arch, nout=spec["nout"], nout_lstm=spec["nout_lstm"])
    state = torch.load(path, map_location="cpu", weights_only=True)
    missing, unexpected = net.load_state_dict(state, strict=True)
    assert not missing and not unexpected
    net.eval()

    class PredictMask(torch.nn.Module):
        def __init__(self, n):
            super().__init__()
            self.n = n

        def forward(self, mag):
            return self.n.predict_mask(mag)

    # ASPP's AdaptiveAvgPool2d((1, None)) exports as an AveragePool whose
    # kernel spans the height; Core ML's ML Program refuses it ("Required
    # param 'pad' is missing") and the session fails to compile. A mean over
    # the frequency axis is the same operation (ReduceMean).
    class MeanOverHeight(torch.nn.Module):
        def forward(self, x):
            return x.mean(dim=2, keepdim=True)

    replaced = 0
    for mod in net.modules():
        for k, child in list(mod.named_children()):
            if isinstance(child, torch.nn.AdaptiveAvgPool2d) and tuple(child.output_size) == (1, None):
                setattr(mod, k, MeanOverHeight())
                replaced += 1
    assert replaced == 5, replaced  # one per BaseNet's ASPP
    wrapped = PredictMask(net)
    wrapped.eval()  # export restores the wrapper's mode on every submodule
    return wrapped, len(state)


def build_original(spec, path):
    """The network exactly as UVR builds it (no rewrite), for the parity check."""
    import torch
    from audio_separator.separator.uvr_lib_v5.vr_network import nets_new

    arch = min(NN_ARCH_SIZES, key=lambda x: abs(x - math.ceil(os.stat(path).st_size / 1024)))
    net = nets_new.CascadedNet(spec["bins"] * 2, arch, nout=spec["nout"], nout_lstm=spec["nout_lstm"])
    net.load_state_dict(torch.load(path, map_location="cpu", weights_only=True), strict=True)
    net.eval()

    def run(x):
        return net.predict_mask(x)
    return run, None


def spectrogram_like(rng, shape):
    """A stand-in for a scaled magnitude spectrogram: positive, heavy-tailed,
    most values small, the largest 1."""
    x = np.abs(rng.standard_normal(shape)).astype(np.float32) ** 3
    x *= np.linspace(1, 0.02, shape[2], dtype=np.float32)[None, None, :, None]
    return x / x.max()


def main():
    import onnx
    import onnxruntime as ort
    import torch

    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    hosted = "--hosted" in sys.argv[1:]
    src, out = args[0], args[1]
    os.makedirs(out, exist_ok=True)
    report = {"opset": OPSET, "window": WINDOW, "torch": torch.__version__, "onnx": onnx.__version__,
              "onnxruntime": ort.__version__, "models": {}}
    rng = np.random.default_rng(153)
    for name, spec in MODELS.items():
        if hosted:
            if name != "UVR-DeNoise-Lite":
                continue
            spec = dict(spec, out=HOSTED_OUT)
        path = os.path.join(src, spec["file"])
        assert sha256(path) == spec["sha256"], f"{path}: unexpected SHA-256"
        assert uvr_hash(path) == spec["uvr_hash"], f"{path}: not the file UVR's table describes"
        model, tensors = build(spec, path)
        original, _ = build_original(spec, path)
        shape = (1, 2, spec["bins"] + 1, WINDOW)
        dummy = torch.zeros(shape)
        dst = os.path.join(out, spec["out"])
        torch.onnx.export(model, (dummy,), dst, input_names=["mag"], output_names=["mask"],
                          opset_version=OPSET, dynamo=False)
        g = onnx.load(dst)
        onnx.checker.check_model(g)
        ops = sorted({n.op_type for n in g.graph.node})
        sess = ort.InferenceSession(dst, providers=["CPUExecutionProvider"])
        rows = []
        for kind in ("uniform", "spectrogram-like"):
            x = (rng.random(shape, dtype=np.float32) if kind == "uniform" else spectrogram_like(rng, shape))
            with torch.no_grad():
                ref = original(torch.from_numpy(x)).numpy()
            got = sess.run(None, {"mag": x})[0]
            rows.append({"input": kind, "max_abs_diff": float(np.abs(ref - got).max()),
                         "mean_abs_diff": float(np.abs(ref - got).mean()),
                         "mask_range": [float(ref.min()), float(ref.max())]})
        report["models"][name] = {
            "source_sha256": spec["sha256"], "uvr_hash": spec["uvr_hash"], "tensors_loaded": tensors,
            "parameters": int(sum(p.numel() for p in model.parameters())),
            "onnx": spec["out"], "onnx_sha256": sha256(dst), "onnx_bytes": os.path.getsize(dst),
            "input_shape": list(shape), "output_shape": list(got.shape), "ops": ops,
            "lstm_nodes": sum(1 for n in g.graph.node if n.op_type == "LSTM"),
            "parity": rows,
        }
        print(name, json.dumps(report["models"][name], indent=1), flush=True)
    with open(os.path.join(out, "conversion.json"), "w") as f:
        json.dump(report, f, indent=1)


if __name__ == "__main__":
    main()
