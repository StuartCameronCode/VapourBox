"""The PyTorch reference: UVR-DeNoise / -Lite exactly as UVR runs them, through
python-audio-separator (MIT; the VR code is UVR's lib_v5), on the CPU, at UVR's
VR defaults (window 512, aggression 5, no TTA, no post-process, no high-end
process). Writes the "No Noise" stem.

  uvr_reference.py <model.pth> <in.wav at 44.1 kHz> <out.wav>

audio-separator looks a model's parameters up by the MD5 of its last
10,240,000 bytes in UVR's VR model table. That table is written here, with
the two entries UVR's models/VR_Models/model_data/model_data.json gives
(Anjok07/ultimatevocalremovergui @ a5f88453), so nothing is downloaded.
MPS is switched off after Separator() picks it: on Apple Silicon audio-separator would otherwise run on
the GPU and change every band's resampler to polyphase.
"""
import json
import logging
import os
import sys
import time

import numpy as np
import torch

from audio_separator.separator import Separator  # noqa: E402

from lib import read_native, write_f32  # noqa: E402

VR_MODEL_DATA = {
    "44c55d8b5d2e3edea98c2b2bf93071c7": {"vr_model_param": "4band_v3", "primary_stem": "Noise", "nout": 48, "nout_lstm": 128},
    "51ea8c43a6928ed3c10ef5cb2707d57b": {"vr_model_param": "1band_sr44100_hl1024", "primary_stem": "Noise", "nout": 16, "nout_lstm": 128},
}


def main():
    model, inp, out = sys.argv[1:4]
    mdir = os.path.dirname(os.path.abspath(model))
    with open(os.path.join(mdir, "vr_model_data.json"), "w") as f:
        json.dump(VR_MODEL_DATA, f)
    with open(os.path.join(mdir, "mdx_model_data.json"), "w") as f:
        json.dump({}, f)
    sep = Separator(model_file_dir=mdir, output_dir=os.path.dirname(os.path.abspath(out)),
                    log_level=logging.WARNING, sample_rate=44100,
                    normalization_threshold=1.0, amplification_threshold=0.0)
    # CPU reference, with UVR's own resamplers (MPS would switch them).
    sep.torch_device = sep.torch_device_cpu
    sep.torch_device_mps = None
    sep.onnx_execution_provider = ["CPUExecutionProvider"]
    sep.load_model(os.path.basename(model))
    assert str(sep.model_instance.torch_device) == "cpu" and sep.model_instance.torch_device_mps is None
    x, rate = read_native(inp)
    assert rate == 44100, rate
    t0 = time.perf_counter()
    stems = sep.separate_numpy(x, 44100)
    dt = time.perf_counter() - t0
    y = stems["No Noise"]
    write_f32(out, y, rate=44100)
    print(json.dumps({"secs": dt, "frames": len(y), "stems": sorted(stems)}))


if __name__ == "__main__":
    main()
