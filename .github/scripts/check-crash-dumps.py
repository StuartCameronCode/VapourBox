#!/usr/bin/env python3
"""Prove that a crash leaves a minidump, by crashing a process (task #192).

usage: check-crash-dumps.py DUMP_DIR

LocalDumps was on from task #158 and never wrote a dump for a real crash;
nothing said so until one was needed. enable-crash-dumps.ps1 runs this after
setting the keys: it prints the error mode this step inherited, then crashes a
python.exe (one of the programs with a LocalDumps key) twice, with the
inherited mode and with Windows' default one, and says whether each left a
dump in DUMP_DIR. The test steps run with the default mode
(default-error-mode.py), so that arm's miss is a workflow warning. The dumps
made here are deleted. Diagnostic only: always exits 0.
"""
import ctypes
import glob
import os
import subprocess
import sys
import time

CREATE_DEFAULT_ERROR_MODE = 0x04000000
WAIT_SECONDS = 30

# A thread started at address 1 faults at once, outside ctypes' own exception
# handling. (Not faulthandler's crash helpers: they turn WER off first.)
CRASH = (
    "import ctypes; k = ctypes.windll.kernel32; "
    "k.CreateThread.restype = ctypes.c_void_p; "
    "k.CreateThread.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, "
    "ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p]; "
    "k.CreateThread(None, 0, 1, None, 0, None); k.Sleep(60000)"
)


def crash(dump_dir, flags):
    """(exit code, dumps written)."""
    before = set(glob.glob(os.path.join(dump_dir, '*.dmp')))
    code = subprocess.run([sys.executable, '-I', '-c', CRASH], creationflags=flags,
                          timeout=120).returncode & 0xFFFFFFFF
    deadline = time.monotonic() + WAIT_SECONDS
    while True:
        new = set(glob.glob(os.path.join(dump_dir, '*.dmp'))) - before
        if new or time.monotonic() > deadline:
            break
        time.sleep(1)
    for path in new:
        try:
            os.remove(path)
        except OSError as e:
            print(f'could not delete {path}: {e}')
    return code, len(new)


def main(argv):
    if len(argv) != 1:
        sys.exit(__doc__)
    if sys.platform != 'win32':
        print('crash dump check: Windows only')
        return
    mode = ctypes.windll.kernel32.GetErrorMode()
    print(f'inherited error mode {mode:#x}: Windows Error Reporting is '
          f'{"OFF (0x2)" if mode & 2 else "on"} for what this step starts')
    for arm, flags in (('inherited', 0), ('default', CREATE_DEFAULT_ERROR_MODE)):
        code, dumps = crash(argv[0], flags)
        print(f'crash with the {arm} error mode: exit {code:#010x}, {dumps} dump(s)')
        if arm == 'default' and not dumps:
            print('::warning::a crashed process left no minidump: a native crash in this job '
                  'will have an exit code and nothing else (task #192)')


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except Exception as e:  # diagnostic only
        print(f'::warning::crash dump check failed: {e}')
