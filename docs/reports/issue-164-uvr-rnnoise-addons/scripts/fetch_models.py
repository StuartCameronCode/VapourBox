"""Download every model file this report measures into $MODELS, each checked
by SHA-256. Nothing here is committed; this is the only step that needs the
network.

RNNoise (arnndn's text format, "rnnoise-nu model file version 1"):
  richardpl/arnndn-models @ 0fda24c4: std (Xiph's original model, its README
  says) and bd, cb, lq, mp, sh (Gregor Richards'). GregorR/rnnoise-models @
  3eee541a holds the same five as git blobs with identical object ids
  (bd 0173a186, cb bcbf6b56, lq 6087b2b2, mp bb6c3d41, sh f86e9efd), i.e.
  byte-identical files.
xiph/rnnoise v0.1 (cdf196b1, BSD-3-Clause): src/rnn_data.c and src/rnn.c,
  to check where std.rnnn comes from (rnnoise_std_origin.py).
UVR (TRvlvr/model_repo, release all_public_uvr_models): UVR-DeNoise.pth,
  UVR-DeNoise-Lite.pth.
"""
import hashlib
import os
import sys
import urllib.request

from lib import MODELS

ARNNDN = "https://raw.githubusercontent.com/richardpl/arnndn-models/0fda24c46d78f0207d820bb970fbe85c1971b39c/"
XIPH = "https://raw.githubusercontent.com/xiph/rnnoise/cdf196b1e9de2f8ff1003328ebf9a4316477429d/src/"
UVR = "https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/"

FILES = {
    "std.rnnn": (ARNNDN + "std.rnnn", "6b8943dc4a9b6b24425873992a44f29c0577503276456af46a8854774faeb294"),
    "bd.rnnn": (ARNNDN + "bd.rnnn", "ae3f7411e1e6a884f839a4a145c394408398f09854dbc1216ee02faafc98a17b"),
    "cb.rnnn": (ARNNDN + "cb.rnnn", "f1357c4e5be9dee8467bead486dfced2d75b640c26ad0b594fa7f102322371d9"),
    "lq.rnnn": (ARNNDN + "lq.rnnn", "1957528b752799fddf06270bc5469af7cf54c3badc358544ae2abed730943ff9"),
    "mp.rnnn": (ARNNDN + "mp.rnnn", "4e84a448a4baf937992aaf4d10c8258007ec5d24219b6647dfd5fb4b563ad231"),
    "sh.rnnn": (ARNNDN + "sh.rnnn", "70bb6685eb0c2a1d18e2918dca3fbfbd39317010b1802eb1b6ea73a92f3fdec0"),
    "rnn_data_v0.1.c": (XIPH + "rnn_data.c", "f0cdb52b30501aab489f90fedbc7a023c719d91b337db2da7f26fc3036556b95"),
    "rnn_v0.1.c": (XIPH + "rnn.c", "dd0ee0df0fa7aa4ee7a5a0c5a64aec270ef7e4e7001362268c365448f2ffb40d"),
    "UVR-DeNoise.pth": (UVR + "UVR-DeNoise.pth", "5addf43ece5bddd18da9f575a02d7ffdb32342414e6ad7ac8d1dd7a04138a628"),
    "UVR-DeNoise-Lite.pth": (UVR + "UVR-DeNoise-Lite.pth", "0023492fe98c406817b5253965de19ede65d1c147db015a3a428f07602e99571"),
}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def main():
    os.makedirs(MODELS, exist_ok=True)
    for name, (url, want) in FILES.items():
        path = os.path.join(MODELS, name)
        if not (os.path.exists(path) and sha256(path) == want):
            print("fetching", name, flush=True)
            urllib.request.urlretrieve(url, path + ".part")
            got = sha256(path + ".part")
            if got != want:
                sys.exit(f"{name}: sha256 {got}, expected {want}")
            os.replace(path + ".part", path)
    print("models in", MODELS)


if __name__ == "__main__":
    main()
