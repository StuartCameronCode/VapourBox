"""Is std.rnnn Xiph's original RNNoise model (xiph/rnnoise v0.1, BSD-3)?

Reads every weight array of src/rnn_data.c and the layer table that wires
them (DenseLayer / GRULayer: inputs, neurons, activation), and the
rnnoise-nu text file layer by layer (a "<inputs> <neurons> <activation>" line,
then weights [recurrent weights] bias for each layer), and compares them value
for value. Also states whether the other five files differ from std.
Writes data/rnnoise_origin.json.
"""
import os
import re

from lib import MODELS, save

ACT = {"ACTIVATION_TANH": 0, "ACTIVATION_SIGMOID": 1, "ACTIVATION_RELU": 2}


def xiph_layers(path):
    c = open(path).read()
    arrays = {n: [int(v) for v in re.findall(r"-?\d+", body)]
              for n, _, body in re.findall(r"static const rnn_weight (\w+)\[(\d+)\] = \{(.*?)\};", c, re.S)}
    layers = []
    for kind, name, body in re.findall(r"const (DenseLayer|GRULayer) (\w+) = \{(.*?)\};", c, re.S):
        parts = [p.strip() for p in body.split(",")]
        if kind == "DenseLayer":
            bias, w, nin, nout, act = parts
            seq = arrays[w] + arrays[bias]
        else:
            bias, w, rw, nin, nout, act = parts
            seq = arrays[w] + arrays[rw] + arrays[bias]
        layers.append({"name": name, "kind": kind, "head": [int(nin), int(nout), ACT[act]], "values": seq})
    return layers


def rnnn_layers(path, kinds):
    toks = open(path).read().split("\n", 1)[1].split()
    vals = [int(t) for t in toks]
    i, layers = 0, []
    for kind in kinds:
        nin, nout, act = vals[i:i + 3]
        i += 3
        n = nin * nout + nout if kind == "DenseLayer" else 3 * nin * nout + 3 * nout * nout + 3 * nout
        layers.append({"head": [nin, nout, act], "values": vals[i:i + n]})
        i += n
    return layers, len(vals) - i


def main():
    xl = xiph_layers(os.path.join(MODELS, "rnn_data_v0.1.c"))
    kinds = [l["kind"] for l in xl]
    out = {"xiph_layers": [{"name": l["name"], "kind": l["kind"], "head": l["head"], "count": len(l["values"])} for l in xl],
           "models": {}}
    for m in ("std", "bd", "cb", "lq", "mp", "sh"):
        rl, left = rnnn_layers(os.path.join(MODELS, f"{m}.rnnn"), kinds)
        same_heads = all(a["head"] == b["head"] for a, b in zip(rl, xl))
        diffs = sum(sum(1 for p, q in zip(a["values"], b["values"]) if p != q) for a, b in zip(rl, xl))
        total = sum(len(b["values"]) for b in xl)
        out["models"][m] = {"same_layer_shapes_as_xiph": same_heads, "values_differing_from_xiph": diffs,
                            "values": total, "trailing_values": left,
                            "identical_to_xiph_v0_1": same_heads and diffs == 0 and left == 0}
        print(m, out["models"][m])
    save("rnnoise_origin.json", out)


if __name__ == "__main__":
    main()
