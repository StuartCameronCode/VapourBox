#!/usr/bin/env python3
"""Task #159: time vspipe's exit after its last frame, on macOS, in a loop.

The 2026-11-30 macOS x64 v2 nightly's colorize 10-bit encode left a vspipe
that printed `Output 16 frames`, had not exited 30 s later, and was still
there 10 s after the worker's SIGKILL. This runs that encode through the
worker directly (job, environment and source written by
app/test/repro_colorize_exit_test.dart), with the worker's own exit guard off
(VAPOURBOX_VSPIPE_EXIT_GRACE_SECS=0), and watches vspipe itself:

  * every run: how long after the encoder had every frame vspipe was gone;
  * a vspipe still there STUCK_AFTER seconds after that is examined before
    anything touches it (ps state/wchan/rss, `sample`, `vmmap --summary`,
    vm_stat, memory_pressure), then sent SIGKILL, and its state logged every
    second until it is gone (at most KILL_LIMIT seconds).

Usage: repro-vspipe-unkillable-macos.py DUMP_DIR OUT_DIR ITERATIONS PARALLEL
Writes OUT_DIR/runs.jsonl, OUT_DIR/summary.md and a directory per stuck run.
"""

import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

STUCK_AFTER = 30.0
KILL_LIMIT = 600.0
TOTAL = 16


def ps_rows():
    out = subprocess.run(['ps', '-A', '-o', 'pid=,ppid=,stat=,comm='],
                         capture_output=True, text=True).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4:
            rows.append((int(parts[0]), int(parts[1]), parts[2], parts[3]))
    return rows


def vspipe_of(root):
    """The vspipe in root's process tree: (pid, stat), or None."""
    rows = ps_rows()
    tree = {root}
    grew = True
    while grew:
        grew = False
        for pid, ppid, _, _ in rows:
            if ppid in tree and pid not in tree:
                tree.add(pid)
                grew = True
    for pid, _, stat, comm in rows:
        if pid in tree and 'vspipe' in os.path.basename(comm):
            return pid, stat
    return None


def alive(pid):
    r = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True)
    stat = r.stdout.strip()
    return bool(stat) and not stat.startswith('Z'), stat


def capture(cmd, path, timeout=60):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        path.write_text(f'$ {" ".join(cmd)}\n{r.stdout}\n{r.stderr}')
    except Exception as e:  # noqa: BLE001: a diagnostic must never stop the loop
        path.write_text(f'$ {" ".join(cmd)}\nfailed: {e}\n')


def examine_and_kill(pid, d):
    d.mkdir(parents=True, exist_ok=True)
    capture(['ps', '-o', 'pid,ppid,stat,wchan,rss,vsz,%cpu,etime,comm', '-p', str(pid)], d / 'ps.txt')
    capture(['sample', str(pid), '5', '-mayDie'], d / 'sample.txt', timeout=120)
    capture(['vmmap', '--summary', str(pid)], d / 'vmmap.txt', timeout=120)
    capture(['vm_stat'], d / 'vm_stat.txt')
    capture(['memory_pressure', '-Q'], d / 'memory_pressure.txt')
    capture(['ps', '-A', '-o', 'pid,ppid,stat,rss,%cpu,comm', '-r'], d / 'ps-all.txt')
    t0 = time.monotonic()
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return 0.0, []
    states = []
    while time.monotonic() - t0 < KILL_LIMIT:
        up, stat = alive(pid)
        states.append((round(time.monotonic() - t0, 1), stat))
        if not up:
            return round(time.monotonic() - t0, 2), states
        time.sleep(1.0)
    capture(['sample', str(pid), '5', '-mayDie'], d / 'sample-after-kill.txt', timeout=120)
    return None, states


def run_once(dump, out, worker, env, slot, k, lock, results):
    job = json.loads((dump / 'job.json').read_text())
    job['id'] = f'{job["id"][:24]}{slot:04d}{k:08d}'
    job['outputPath'] = str(out / f'out-{slot}-{k}.mkv')
    cfg = out / f'job-{slot}-{k}.json'
    cfg.write_text(json.dumps(job))
    started = time.monotonic()
    p = subprocess.Popen([worker, '--config', str(cfg)], env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                         cwd=os.path.dirname(worker))
    state = {'frame': 0, 'done_at': None, 'success': None, 'error': None}

    def read():
        for line in p.stdout:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if msg.get('type') == 'progress':
                state['frame'] = max(state['frame'], int(msg.get('frame', 0)))
                if state['frame'] >= TOTAL and state['done_at'] is None:
                    state['done_at'] = time.monotonic()
            elif msg.get('type') == 'complete':
                state['success'] = msg.get('success')
            elif msg.get('type') == 'error':
                state['error'] = msg.get('message')

    t = threading.Thread(target=read, daemon=True)
    t.start()
    rec = {'slot': slot, 'run': k, 'vspipe_exit_s': None, 'stuck': False,
           'killed_gone_s': None, 'kill_states': None}
    seen = None
    while p.poll() is None:
        v = vspipe_of(p.pid)
        if v:
            seen = v[0]
        done = state['done_at']
        if done is not None and seen is not None:
            up, _ = alive(seen)
            if not up:
                rec['vspipe_exit_s'] = round(time.monotonic() - done, 2)
                seen = None
                done = None
                state['done_at'] = float('inf')  # measured
            elif time.monotonic() - done >= STUCK_AFTER:
                rec['stuck'] = True
                gone, states = examine_and_kill(seen, out / f'stuck-{slot}-{k}')
                rec['killed_gone_s'] = gone
                rec['kill_states'] = states
                state['done_at'] = float('inf')
                seen = None
        time.sleep(0.25)
    t.join(10)
    rec['success'] = state['success']
    rec['error'] = state['error']
    rec['seconds'] = round(time.monotonic() - started, 1)
    try:
        os.remove(job['outputPath'])
    except OSError:
        pass
    with lock:
        results.append(rec)
        with open(out / 'runs.jsonl', 'a') as f:
            f.write(json.dumps(rec) + '\n')
        print(f'slot {slot} run {k}: {rec["seconds"]} s, vspipe gone {rec["vspipe_exit_s"]} s '
              f'after the last frame, stuck={rec["stuck"]}, killed gone {rec["killed_gone_s"]}, '
              f'success={rec["success"]}', flush=True)


def main():
    # Absolute: the worker runs from its own directory.
    dump, out = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    iterations, parallel = int(sys.argv[3]), int(sys.argv[4])
    out.mkdir(parents=True, exist_ok=True)
    worker = (dump / 'worker.txt').read_text().strip()
    env = json.loads((dump / 'env.json').read_text())
    lock = threading.Lock()
    results = []

    def slot_loop(slot):
        for k in range(1, iterations + 1):
            run_once(dump, out, worker, env, slot, k, lock, results)

    threads = [threading.Thread(target=slot_loop, args=(s,)) for s in range(parallel)]
    for th in threads:
        th.start()
    for th in threads:
        th.join()

    exits = sorted(r['vspipe_exit_s'] for r in results if r['vspipe_exit_s'] is not None)
    stuck = [r for r in results if r['stuck']]
    ok = sum(1 for r in results if r['success'])
    lines = [
        '| runs | ok | vspipe exit after last frame: median / p90 / max s | stuck > 30 s | killed: gone after s |',
        '|---|---|---|---|---|',
    ]
    if exits:
        med = exits[len(exits) // 2]
        p90 = exits[min(len(exits) - 1, int(len(exits) * 0.9))]
        ex = f'{med} / {p90} / {exits[-1]}'
    else:
        ex = '-'
    gone = ', '.join(str(r['killed_gone_s']) for r in stuck) or '-'
    lines.append(f'| {len(results)} | {ok} | {ex} | {len(stuck)} | {gone} |')
    (out / 'summary.md').write_text('\n'.join(lines) + '\n')
    print('\n'.join(lines))


if __name__ == '__main__':
    main()
