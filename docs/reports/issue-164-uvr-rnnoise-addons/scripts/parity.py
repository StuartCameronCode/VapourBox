"""Does the ONNX + NumPy path give UVR's own output? data/uvr_parity.json.

Three levels:
  network   the exported graph against the network as UVR builds it, on
            random and spectrogram-like windows (make_audio_uvr_denoise.py's
            conversion.json, copied here);
  end to end, CPU   uvr_numpy.run with ONNX Runtime's CPU provider against
            UVR's own run (uvr_reference.py: audio-separator 0.49.1, PyTorch,
            CPU) on the same 44.1 kHz input: SI-SDR between the two outputs
            and the largest sample difference;
  end to end, Core ML   the same with the Core ML provider.
Also the reference's own wall time (PyTorch, CPU) for context.
"""
import json
import os
import subprocess
import sys
import time

import numpy as np
import onnxruntime as ort

import uvr_numpy
from lib import FX, OUT, WORK, read_native, resample_file, save, si_sdr
from uvr_run import ONNX, PROVIDERS

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    onnx_dir = os.path.join(WORK, "onnx")
    with open(os.path.join(onnx_dir, "conversion.json")) as f:
        result = {"conversion": json.load(f), "end_to_end": []}
    for fixture in ("speech_room", "music_hiss"):
        inp44 = resample_file(os.path.join(FX, f"{fixture}.wav"), os.path.join(OUT, f"p_{fixture}_44.wav"), 44100)
        x, rate = read_native(inp44)
        for model in ("UVR-DeNoise-Lite", "UVR-DeNoise"):
            ref_path = os.path.join(OUT, f"p_{fixture}_{model}_ref.wav")
            r = subprocess.run([sys.executable, os.path.join(HERE, "uvr_reference.py"),
                                os.path.join(os.environ.get("MODELS") or os.path.join(WORK, "models"), model + ".pth"),
                                inp44, ref_path], capture_output=True, text=True, check=True)
            ref_secs = json.loads(r.stdout.strip().splitlines()[-1])["secs"]
            ref, _ = read_native(ref_path)
            for provider in ("cpu", "coreml"):
                sess = ort.InferenceSession(os.path.join(onnx_dir, ONNX[model]), providers=PROVIDERS[provider])
                t0 = time.perf_counter()
                y = uvr_numpy.run(x, lambda b: sess.run(None, {"mag": b})[0], model)
                dt = time.perf_counter() - t0
                n = min(len(y), len(ref))
                row = {"fixture": fixture, "model": model, "provider": sess.get_providers()[0],
                       "frames_ours": len(y), "frames_uvr": len(ref),
                       "sdr_vs_uvr": round(si_sdr(ref[:n], y[:n]), 1),
                       "max_abs_diff": float(np.abs(ref[:n] - y[:n]).max()),
                       "secs_ours": round(dt, 2), "secs_uvr_pytorch_cpu": round(ref_secs, 2),
                       "audio_secs": round(len(x) / rate, 2)}
                result["end_to_end"].append(row)
                print(json.dumps(row), flush=True)
    save("uvr_parity.json", result)


if __name__ == "__main__":
    main()
