#!/usr/bin/env python3
"""Run a command under Windows' default process error mode (task #192).

usage: default-error-mode.py COMMAND [ARG...]

A process inherits its parent's error mode, and SEM_NOGPFAULTERRORBOX (0x2) in
it turns Windows Error Reporting off for that process: a crash then leaves no
LocalDumps minidump, only an exit code. Anything above a test can set it (Node
and Go programs do), and every vspipe the tests start inherits it. So the
Windows test steps start through here: CREATE_DEFAULT_ERROR_MODE gives the
command mode 0, whatever this process inherited. CI only. On any other system
the command just runs.
"""
import shutil
import subprocess
import sys

CREATE_DEFAULT_ERROR_MODE = 0x04000000


def main(argv):
    if not argv:
        sys.exit(__doc__)
    # CreateProcess finds only .exe by itself; flutter is a .bat.
    command = [shutil.which(argv[0]) or argv[0], *argv[1:]]
    flags = CREATE_DEFAULT_ERROR_MODE if sys.platform == 'win32' else 0
    return subprocess.run(command, creationflags=flags).returncode


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
