#!/usr/bin/env python3
"""Check that the packaged Linux app resolves its libraries on other distributions.

The app is built on Ubuntu, and Scripts/bundle-linux-libs.py leaves out what
Flutter's engine library pulls in there. A library Ubuntu provides under one
soname and another distribution under another (libjpeg.so.8 vs Fedora's and
Debian's libjpeg.so.62, issue #329) then stops the app starting there. This
runs `ldd` on the executable and every file in lib/ inside a container of
each IMAGE that has only GTK 3 installed, with the package mounted read-only.

It fails on
  * a soname that is not found, unless packaging/linux/bundle-libs-exclude.txt
    matches it (GPU, display, sound and glibc interfaces: a bare container
    may lack them, a desktop has them);
  * a symbol version that is not found (a library of the right name but the
    wrong ABI).
A soname a library in lib/ does not find is not a problem when the
executable itself finds it in lib/: the executable loads it first, from its
own RUNPATH, and the loader then matches the later request by soname.
Flutter's plugins keep the build tree's RUNPATH, so their own ldd finds no
libflutter_linux_gtk.so, which the app loads before them (task #191).
A failure is fixed by adding the soname to bundle-libs-always.txt.

Usage: check-linux-portability.py PACKAGE_DIR EXCLUDE_FILE IMAGE...
Needs docker. Exit 1 when any image has a problem; every problem of every
image is printed.
"""

import fnmatch
import os
import re
import subprocess
import sys

# How each distribution installs GTK 3, by image name.
INSTALL = {
    "fedora": "dnf install -y -q gtk3",
    "debian": "apt-get update -qq && DEBIAN_FRONTEND=noninteractive "
              "apt-get install -y -qq libgtk-3-0t64",
    "archlinux": "pacman -Sy --noconfirm --needed gtk3",
}

# Every ELF file the app loads: the executable and lib/. A non-ELF file makes
# ldd say "not a dynamic executable", which is ignored.
LDD_ALL = ('for f in /pkg/vapourbox /pkg/lib/*; do echo "== $f"; '
           'env -u LD_LIBRARY_PATH ldd "$f" 2>&1; done')

NOT_FOUND = re.compile(r"^\s*(\S+)\s+=>\s+not found")
IN_PACKAGE = re.compile(r"^\s*(\S+)\s+=>\s+/pkg/lib/")
VERSION = re.compile(r"version `([^']+)' not found \(required by ([^)]+)\)")


def read_patterns(path):
    with open(path, encoding="utf-8") as f:
        text = f.read().replace("\r\n", "\n")
    return [l.strip() for l in text.split("\n") if l.strip() and not l.startswith("#")]


def problems(ldd_output, patterns):
    """[problem] in the output of LDD_ALL, given the exclude patterns."""
    lines = ldd_output.replace("\r\n", "\n").split("\n")
    # What the executable finds in lib/: loaded before any library needs it.
    loaded = set()
    current = "?"
    for line in lines:
        if line.startswith("== "):
            current = line[3:].strip()
            continue
        m = IN_PACKAGE.match(line)
        if m and current == "/pkg/vapourbox":
            loaded.add(m.group(1))
    found = []
    current = "?"
    for line in lines:
        if line.startswith("== "):
            current = os.path.basename(line[3:].strip())
            continue
        m = NOT_FOUND.match(line)
        if m:
            name = m.group(1)
            if name in loaded:
                continue
            if not any(fnmatch.fnmatch(name, pat) for pat in patterns):
                found.append(f"{current}: {name} not found")
            continue
        m = VERSION.search(line)
        if m:
            found.append(f"{os.path.basename(m.group(2))}: version {m.group(1)} not found")
    return sorted(set(found))


def install_command(image):
    family = image.split("/")[-1].split(":")[0]
    if family not in INSTALL:
        raise SystemExit(f"ERROR: no GTK install command for {image}")
    return INSTALL[family]


def main():
    if len(sys.argv) < 4:
        print(__doc__)
        return 2
    package, exclude_file, images = sys.argv[1], sys.argv[2], sys.argv[3:]
    package = os.path.realpath(package)
    patterns = read_patterns(exclude_file)
    failed = False
    for image in images:
        print(f"--- {image}")
        run = subprocess.run(
            ["docker", "run", "--rm", "-v", f"{package}:/pkg:ro", image,
             "sh", "-c", f"{install_command(image)} >/dev/null && {LDD_ALL}"],
            capture_output=True, text=True)
        if run.returncode != 0 or "== /pkg/vapourbox" not in run.stdout:
            print(f"ERROR: the container did not run (exit {run.returncode}):")
            print(run.stdout[-4000:] + run.stderr[-4000:])
            failed = True
            continue
        found = problems(run.stdout, patterns)
        if found:
            failed = True
            print(f"ERROR: on {image} (add each soname to "
                  "packaging/linux/bundle-libs-always.txt):")
            print("\n".join(f"  {p}" for p in found))
        else:
            print(f"every library resolves on {image}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
