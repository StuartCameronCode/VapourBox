#!/usr/bin/env python3
"""Copy the libraries the Linux app needs beyond Flutter's own into its lib/.

The timed preview's player (task #169) is media_kit, whose Linux plugin
(libmedia_kit_video_plugin.so) links libmpv by soname. The app is built on
ubuntu-22.04, where that is libmpv.so.1; Ubuntu 24.04 ships only
libmpv.so.2, and a machine without mpv has neither. The executable loads
every plugin at start, so without this the app would not start at all there.

What is copied: every library the bundle's ELF files resolve (by `ldd`) that
is not already in the bundle and that the system must provide anyway:

  * whatever Flutter's own engine library (libflutter_linux_gtk.so) needs —
    GTK, GLib, cairo, X11/Wayland, libstdc++: a system that runs Flutter has
    them, and a copy could clash with the desktop's own;
  * the names matched by packaging/linux/bundle-libs-exclude.txt — glibc,
    the GPU drivers' interfaces (GL, EGL, Vulkan, DRM, VA-API, VDPAU) and
    ALSA, which must match the machine's drivers and sound server.

Flutter's closure is what ldd resolves on the build machine (Ubuntu), so it
is no proof that another distribution has a library under the same soname:
libjpeg.so.8 came in through Ubuntu's gdk-pixbuf, and Fedora and Debian
ship only libjpeg.so.62 (issue #329). The names matched by
packaging/linux/bundle-libs-always.txt are therefore copied even when
Flutter's closure has them. Scripts/check-linux-portability.py checks the
result on other distributions.

Each copied library and each plugin library that needs one gets RUNPATH
$ORIGIN, so it is found beside it; AppRun still exports nothing.

Usage: bundle-linux-libs.py PACKAGE_DIR EXCLUDE_FILE ALWAYS_FILE
Exit 1 if anything is unresolved before or after, or if libmpv ends up
outside the bundle.
"""

import fnmatch
import os
import re
import shutil
import subprocess
import sys

LDD_LINE = re.compile(r"^\s*(\S+)\s+=>\s+(\S+|not found)")


def is_elf(path):
    try:
        with open(path, "rb") as f:
            return f.read(4) == b"\x7fELF"
    except OSError:
        return False


def ldd(path, env=None):
    """{soname: resolved path or None} for every library `path` needs."""
    out = subprocess.run(["ldd", path], capture_output=True, text=True, env=env)
    deps = {}
    for line in out.stdout.splitlines():
        m = LDD_LINE.match(line)
        if m:
            deps[m.group(1)] = None if m.group(2) == "not found" else m.group(2)
    return deps


def read_patterns(path):
    with open(path, encoding="utf-8") as f:
        text = f.read().replace("\r\n", "\n")
    return [l.strip() for l in text.split("\n") if l.strip() and not l.startswith("#")]


def matches(name, patterns):
    return any(fnmatch.fnmatch(name, pat) for pat in patterns)


def select_libraries(package, seeds, system, patterns, ldd_of, always=()):
    """({soname: resolved path} to copy into lib/, [unresolved]) for `seeds`.

    A library the bundle already holds is never copied, wherever ldd finds
    it: Flutter's plugins keep the build tree's RUNPATH, so ldd resolves
    libflutter_linux_gtk.so to app/linux/flutter/ephemeral/, outside the
    package, and it was taken for a system library (copied over the bundle's
    own, then no Ubuntu package owned it: the 1.10.0 build failed so).

    A name matched by `always` is copied even when it is in `system`
    (Flutter's closure on the build machine), never when `patterns`
    excludes it.
    """
    libdir = os.path.join(package, "lib")
    wanted = {}
    unresolved = []
    for seed in seeds:
        for name, resolved in ldd_of(seed).items():
            if os.path.exists(os.path.join(libdir, name)):
                continue
            if resolved is None:
                unresolved.append(f"{os.path.basename(seed)} needs {name}")
                continue
            if os.path.realpath(resolved).startswith(os.path.realpath(package) + os.sep):
                continue
            if matches(name, patterns):
                continue
            if name in system and not matches(name, always):
                continue
            wanted[name] = resolved
    return wanted, unresolved


def main():
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    package, exclude_file, always_file = sys.argv[1], sys.argv[2], sys.argv[3]
    libdir = os.path.join(package, "lib")
    patterns = read_patterns(exclude_file)
    always = read_patterns(always_file)
    overlap = [a for a in always if matches(a, patterns)]
    if overlap:
        print(f"ERROR: both bundled and excluded: {', '.join(overlap)}")
        return 1
    flutter = os.path.join(libdir, "libflutter_linux_gtk.so")
    if not os.path.isfile(flutter):
        print(f"ERROR: {flutter} not found: not a Flutter Linux bundle")
        return 1

    system = {os.path.basename(p) for p in ldd(flutter).values() if p}
    system |= set(ldd(flutter).keys())

    seeds = [os.path.join(libdir, n) for n in sorted(os.listdir(libdir))]
    seeds = [p for p in seeds if is_elf(p)]
    wanted, unresolved = select_libraries(package, seeds, system, patterns, ldd, always)
    if unresolved:
        print("ERROR: unresolved before bundling (is libmpv-dev installed?):")
        print("\n".join(f"  {u}" for u in unresolved))
        return 1

    total = 0
    for name, resolved in sorted(wanted.items()):
        dest = os.path.join(libdir, name)
        shutil.copy2(os.path.realpath(resolved), dest)
        os.chmod(dest, 0o755)
        subprocess.run(["patchelf", "--set-rpath", "$ORIGIN", dest], check=True)
        total += os.path.getsize(dest)
        print(f"  bundled {name}  ({resolved})")
    # Plugins that need a bundled library find it beside them.
    for seed in seeds:
        needs = subprocess.run(["patchelf", "--print-needed", seed],
                               capture_output=True, text=True, check=True).stdout.split()
        if any(n in wanted for n in needs):
            subprocess.run(["patchelf", "--set-rpath", "$ORIGIN", seed], check=True)
            print(f"  RUNPATH $ORIGIN on {os.path.basename(seed)}")
    print(f"bundled {len(wanted)} libraries, {total / 1e6:.1f} MB")

    # Each library's licence travels with it: the Ubuntu package's own
    # copyright file, under licenses/linux-libraries/<package>.copyright.
    notices = os.path.join(package, "licenses", "linux-libraries")
    os.makedirs(notices, exist_ok=True)
    packages = set()
    for name, resolved in sorted(wanted.items()):
        owner = subprocess.run(["dpkg", "-S", os.path.realpath(resolved)],
                               capture_output=True, text=True)
        if owner.returncode != 0:
            owner = subprocess.run(["dpkg", "-S", resolved], capture_output=True, text=True)
        if owner.returncode != 0:
            print(f"ERROR: no package owns {resolved}, so its licence is unknown")
            return 1
        packages.add(owner.stdout.split(":")[0].strip())
    for pkg in sorted(packages):
        src = f"/usr/share/doc/{pkg}/copyright"
        if not os.path.isfile(src):
            print(f"ERROR: {src} missing: {pkg}'s licence would not be shipped")
            return 1
        shutil.copyfile(src, os.path.join(notices, f"{pkg}.copyright"))
    with open(os.path.join(notices, "README.txt"), "w", encoding="utf-8") as f:
        f.write("Libraries copied from Ubuntu into lib/ for the timed preview's player\n"
                "(libmpv and what it needs), with each Ubuntu package's copyright file.\n"
                "Their source is in Ubuntu's archive under the same package names.\n\n")
        for name, resolved in sorted(wanted.items()):
            f.write(f"{name}\n")
    print(f"licences of {len(packages)} packages in licenses/linux-libraries/")

    # Check: everything resolves, and libmpv from the bundle. LD_LIBRARY_PATH
    # is cleared so the check sees what a user's machine would.
    env = {k: v for k, v in os.environ.items() if k != "LD_LIBRARY_PATH"}
    problems = []
    mpv_seen = False
    for path in [os.path.join(libdir, n) for n in sorted(os.listdir(libdir))]:
        if not is_elf(path):
            continue
        for name, resolved in ldd(path, env).items():
            if resolved is None:
                problems.append(f"{os.path.basename(path)}: {name} not found")
            elif name.startswith("libmpv.so"):
                mpv_seen = True
                if not os.path.realpath(resolved).startswith(os.path.realpath(libdir)):
                    problems.append(f"{os.path.basename(path)}: {name} from {resolved}, not the bundle")
    if not mpv_seen:
        problems.append("no library in the bundle needs libmpv: was media_kit built in?")
    if problems:
        print("ERROR: after bundling:")
        print("\n".join(f"  {p}" for p in problems))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
