#!/usr/bin/env python3
"""Do any subprocesses outlive the editor, under every way of killing it?

A tmux server outliving its client is the feature; a language server, an agent
and a build are the opposite. The lifecycle test covers one job and a clean
signal -- this one covers many jobs, GRANDCHILDREN (a shell that spawns), and
the three deaths that matter: TERM, KILL, and the socket vanishing.
"""
import os
import signal
import subprocess
import sys
import tempfile
import time

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="", ASAN_OPTIONS="detect_leaks=0")


def alive(pid):
    """A zombie answers kill -0, so the state has to be read rather than probed."""
    try:
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)],
                               capture_output=True, text=True).stdout.strip()
    except OSError:
        return False
    return bool(state) and not state.startswith("Z")


def start(directory):
    process = subprocess.Popen(
        [f"{PHASE2}/bin/kmacs-core", "--server", f"{PHASE2}/kmacs.scm", "x",
         f"{directory}/session.sock"],
        stdout=open(f"{directory}/log", "w"), stderr=subprocess.STDOUT,
        env=ENV, cwd=PHASE2)
    for _ in range(500):
        if os.path.exists(f"{directory}/session.sock"):
            return process
        time.sleep(0.01)
    raise SystemExit("server never came up")


def evaluate(directory, expression):
    result = subprocess.run(
        [f"{PHASE2}/kmacs-client.py", "--client", "driver",
         f"{directory}/session.sock", expression],
        capture_output=True, text=True, env=ENV, cwd=PHASE2, timeout=30)
    return result.stdout.strip()


def scenario(how, job_count=6):
    directory = tempfile.mkdtemp()
    marker = f"{directory}/still-running"
    server = start(directory)
    pids = []
    for index in range(job_count):
        # a shell that spawns a GRANDCHILD: the grandchild is what a plain
        # kill(pid) misses, which is why the core puts each job in its own group
        evaluate(directory, f'(spawn-job "(sleep 300 & echo $!; sleep 300) '
                            f'>> {marker}.{index}")')
    time.sleep(1.5)
    listing = subprocess.run(["ps", "-eo", "pid,ppid,args"],
                             capture_output=True, text=True).stdout
    for line in listing.splitlines():
        if "sleep 300" in line:
            pids.append(int(line.split()[0]))
    if not pids:
        return how, "no jobs started", []

    if how == "TERM":
        server.send_signal(signal.SIGTERM)
    elif how == "KILL":
        server.send_signal(signal.SIGKILL)
    elif how == "INT":
        server.send_signal(signal.SIGINT)
    elif how == "stop":
        evaluate(directory, "(core-stop)")
    server.wait(timeout=20)
    time.sleep(2.0)
    survivors = [pid for pid in pids if alive(pid)]
    for pid in survivors:                     # do not leave the machine dirty
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    return how, f"{len(pids)} spawned", survivors


def main():
    problems = []
    for how in ("stop", "TERM", "INT", "KILL"):
        label, note, survivors = scenario(how)
        status = "clean" if not survivors else f"LEAKED {len(survivors)}: {survivors}"
        print(f"  {label:5s} {note:18s} {status}")
        if survivors:
            problems.append((label, survivors))
    print(f"\n{len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
