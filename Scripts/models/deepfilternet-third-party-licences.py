#!/usr/bin/env python3
"""Third-party notices for VapourBox's deep-filter build (task #161).

deep-filter statically links its Rust dependencies. Their licences (MIT, BSD
and the like) ask for their notices to go with a binary, so the build
publishes this file beside the binaries as LICENSE-DeepFilterNet-third-party.txt.

    deepfilternet-third-party-licences.py --manifest-path <clone>/libDF/Cargo.toml \
        --target <triple> --features <list> --out <file> [--merge <file> ...]

Lists what the binary links with `cargo tree --locked -e normal -p
deep_filter` for the target and features that are built (not `cargo
metadata`'s resolve, which unifies the workspace's features: pyDF-data
turns on `dataset` and brings in hdf5, which deep-filter never links), and
for each crate writes its name, version, licence and every licence/notice
file it ships. It fails when a crate's licence is not one of PERMISSIVE (an
SPDX expression is evaluated: "A OR B" needs one, "A AND B" both), or when a
crate ships no licence file and is not in NO_LICENCE_FILE (reviewed by hand:
its stated licence, authors and repository are written instead, with the
licence's standard text), so a copyleft or unlicensed dependency can never
reach the add-on unnoticed.

--merge combines the per-target files the CI jobs wrote into one (crates
named once, sorted), so one notices file covers every platform.
"""
import argparse
import json
import os
import re
import subprocess
import sys

PERMISSIVE = {
    "MIT", "MIT-0", "Apache-2.0", "Apache-2.0 WITH LLVM-exception", "BSD-2-Clause",
    "BSD-3-Clause", "Zlib", "Unlicense", "ISC", "BSL-1.0", "0BSD", "CC0-1.0",
    "Unicode-DFS-2016", "Unicode-3.0",
}
# Crates that publish no licence file, reviewed by hand (task #161): their
# Cargo.toml states MIT and nothing else. Anything else without a file fails.
NO_LICENCE_FILE = {"crunchy", "realfft"}
MIT_TEXT = """Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE."""
LICENCE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|COPYRIGHT|NOTICE|UNLICENSE)", re.I)
SEPARATOR = "=" * 78


def allowed(expr):
    """Evaluate an SPDX expression ("/" is the old spelling of OR)."""
    tokens = re.findall(r"\(|\)|[^\s()]+", expr.replace("/", " OR "))
    pos = 0

    def atom():
        nonlocal pos
        if tokens[pos] == "(":
            pos += 1
            v = disj()
            pos += 1  # ')'
            return v
        name = tokens[pos]
        pos += 1
        if pos + 1 < len(tokens) and tokens[pos] == "WITH":
            name = f"{name} WITH {tokens[pos + 1]}"
            pos += 2
        return name in PERMISSIVE

    def conj():
        nonlocal pos
        v = atom()
        while pos < len(tokens) and tokens[pos] == "AND":
            pos += 1
            v = atom() and v
        return v

    def disj():
        nonlocal pos
        v = conj()
        while pos < len(tokens) and tokens[pos] == "OR":
            pos += 1
            v = conj() or v
        return v

    try:
        ok = disj()
        return ok and pos == len(tokens)
    except IndexError:
        return False


def licence_files(crate_dir):
    found = []
    for root, dirs, files in os.walk(crate_dir):
        depth = os.path.relpath(root, crate_dir).count(os.sep) + (root != crate_dir)
        # The crate's own files, and one level down for vendored C code
        # (tikv-jemalloc-sys carries jemalloc's COPYING in jemalloc/).
        if depth >= 1:
            dirs[:] = []
        dirs[:] = [d for d in dirs if d not in ("tests", "benches", "examples", "target", ".git")]
        for f in sorted(files):
            if LICENCE_FILE.match(f):
                found.append(os.path.join(root, f))
    return found


def entries(manifest_path, target, features):
    tree = subprocess.run(
        ["cargo", "tree", "--locked", "-e", "normal", "--target", target,
         "-p", "deep_filter", "--features", features, "--prefix", "none",
         "-f", "{p}", "--manifest-path", manifest_path],
        check=True, capture_output=True, encoding="utf-8").stdout
    linked = set()
    for line in tree.splitlines():
        m = re.match(r"^(\S+) v(\S+)", line.strip())
        if m and m.group(1) != "deep_filter":  # its own licence: LICENSE-DeepFilterNet.txt
            linked.add((m.group(1), m.group(2)))
    meta = json.loads(subprocess.run(
        ["cargo", "metadata", "--locked", "--format-version", "1",
         "--all-features", "--manifest-path", manifest_path],
        check=True, capture_output=True, encoding="utf-8").stdout)
    packages = {(p["name"], p["version"]): p for p in meta["packages"]}
    problems, out = [], []
    for key in sorted(linked):
        p = packages[key]
        name = f"{p['name']} {p['version']}"
        lic = p.get("license") or ""
        crate_dir = os.path.dirname(p["manifest_path"])
        files = licence_files(crate_dir)
        if not lic or not allowed(lic):
            problems.append(f"{name}: licence '{lic or 'none stated'}' is not on the permissive list")
        body = []
        for f in files:
            with open(f, encoding="utf-8", errors="replace") as fh:
                text = fh.read().replace("\r\n", "\n").strip()
            body.append(f"--- {os.path.relpath(f, crate_dir)} ---\n{text}")
        if not files:
            if p["name"] not in NO_LICENCE_FILE or lic != "MIT":
                problems.append(f"{name}: ships no licence file")
            body.append(
                "This crate ships no licence file. Its Cargo.toml states the licence\n"
                f"above; authors: {', '.join(p.get('authors') or ['not stated'])};\n"
                f"repository: {p.get('repository') or 'not stated'}.\n\n"
                "--- MIT licence (standard text) ---\n" + MIT_TEXT)
        out.append((name, lic, "\n\n".join(body)))
    return out, problems


def render(items):
    head = (
        "Third-party software in VapourBox's build of deep-filter 0.5.6 (task #161)\n"
        "https://github.com/Rikorose/DeepFilterNet at 978576aa8400552a4ce9730838c635aa30db5e61\n"
        "deep-filter's own licence: LICENSE-DeepFilterNet.txt\n\n"
        "The program statically links the Rust crates below. Each is listed with\n"
        "its version, its licence as its author states it, and the licence and\n"
        "notice files it ships.\n")
    parts = [head]
    for name, lic, body in items:
        parts.append(f"{SEPARATOR}\n{name}\nLicence: {lic}\n{SEPARATOR}\n\n{body}\n")
    return "\n".join(parts)


def parse(path):
    text = open(path, encoding="utf-8").read()
    blocks = text.split(SEPARATOR + "\n")
    items = {}
    # blocks: [head, "name\nLicence: x\n", body, "name\n...", body, ...]
    for k in range(1, len(blocks) - 1, 2):
        name, lic_line = blocks[k].rstrip("\n").split("\n", 1)
        items[name] = (name, lic_line.removeprefix("Licence: "), blocks[k + 1].strip("\n"))
    return items


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest-path")
    ap.add_argument("--target")
    ap.add_argument("--features")
    ap.add_argument("--merge", nargs="+")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    if a.merge:
        merged = {}
        for f in a.merge:
            merged.update(parse(f))
        items = [merged[k] for k in sorted(merged, key=str.lower)]
    else:
        items, problems = entries(a.manifest_path, a.target, a.features)
        if problems:
            print("\n".join(problems), file=sys.stderr)
            sys.exit(f"{len(problems)} problem(s) with deep-filter's dependencies for {a.target}")
    with open(a.out, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(render(items))
    print(f"{a.out}: {len(items)} crates")


if __name__ == "__main__":
    main()
