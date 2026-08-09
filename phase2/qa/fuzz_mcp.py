#!/usr/bin/env python3
"""Hostile JSON-RPC at the MCP bridge.

The bridge is the other place an untrusted peer speaks to the editor, and it
speaks a format with more shapes to get wrong than the session protocol has.
"""
import json
import os
import subprocess
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="", ASAN_OPTIONS="detect_leaks=0:exitcode=86")

BRIDGE = f"{PHASE2}/kmacs-mcp.py"


HOSTILE = [
    "", "\n", "{", "}", "[]", "null", "true", "0",
    '{"jsonrpc":"2.0"}',
    '{"jsonrpc":"2.0","id":1}',
    '{"jsonrpc":"2.0","method":"nope","id":1}',
    '{"jsonrpc":"2.0","method":"tools/call","id":1}',
    '{"jsonrpc":"2.0","method":"tools/call","id":1,"params":{}}',
    '{"jsonrpc":"2.0","method":"tools/call","id":1,"params":{"name":"nope"}}',
    '{"jsonrpc":"2.0","method":"tools/call","id":1,'
    '"params":{"name":"core_buffer_text","arguments":null}}',
    '{"jsonrpc":"2.0","method":"tools/call","id":1,'
    '"params":{"name":"core_buffer_slice","arguments":{"start":-1,"end":1e309}}}',
    '{"jsonrpc":"2.0","method":"tools/call","id":1,'
    '"params":{"name":"core_buffer_slice","arguments":[1,2]}}',
    '{"jsonrpc":"2.0","method":"initialize","id":1,"params":{"x":' + "[" * 200 + "]" * 200 + "}}",
    '{"jsonrpc":"2.0","id":' + "9" * 400 + ',"method":"tools/list"}',
    '{"jsonrpc":"2.0","method":"tools/list","id":1,"params":{"a":"\\ud800"}}',
    '{"method":"tools/list","id":1}',
    '{"jsonrpc":"1.0","method":"tools/list","id":1}',
    '{"jsonrpc":"2.0","method":"' + "m" * 5000 + '","id":1}',
    " " * 1000 + '{"jsonrpc":"2.0","method":"tools/list","id":1}',
    '{"jsonrpc":"2.0","method":"tools/list","id":1}' * 3,
]


def start_session(directory):
    mapping = f"{directory}/capabilities"
    open(mapping, "w").write("agent editor\nboss trusted\n")
    path = f"{directory}/session.sock"
    process = subprocess.Popen(
        [f"{PHASE2}/bin/kmacs-core", "--server", f"{PHASE2}/kmacs.scm", "seed",
         path, mapping],
        stdout=open(f"{directory}/log", "w"), stderr=subprocess.STDOUT,
        env=ENV, cwd=PHASE2)
    import time
    for _ in range(500):
        if os.path.exists(path):
            return process, path
        time.sleep(0.01)
    raise SystemExit("server never came up")


def main():
    import tempfile
    directory = tempfile.mkdtemp()
    server, socket_path = start_session(directory)
    ENV.update(KMACS_SOCKET=socket_path, KMACS_CLIENT="agent")
    print("bridge:", BRIDGE)
    problems = []
    # everything down one stdin, then a legitimate request last: the bridge
    # must still answer it
    payload = "\n".join(HOSTILE) + "\n" + \
        '{"jsonrpc":"2.0","method":"tools/list","id":999}\n'
    try:
        result = subprocess.run([sys.executable, BRIDGE], input=payload,
                                capture_output=True, text=True, timeout=90,
                                env=ENV, cwd=PHASE2)
    except subprocess.TimeoutExpired:
        print("--- HANG: the bridge never finished")
        return 1
    blob = result.stdout + result.stderr
    if result.returncode not in (0, 1):
        problems.append(("exit status", str(result.returncode), blob[-800:]))
    if "Traceback" in blob:
        problems.append(("python traceback", "",
                         blob[blob.index("Traceback"):][:900]))
    answered = False
    for line in result.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except ValueError:
            problems.append(("non-JSON on stdout", line[:200], ""))
            continue
        if message.get("id") == 999 and "result" in message:
            answered = True
    if not answered:
        problems.append(("the bridge stopped answering",
                         "a valid request after the hostile ones got no result",
                         result.stdout[-600:]))
    server.terminate()
    server.wait(timeout=10)
    session_log = open(f"{directory}/log").read()
    for marker in ("AddressSanitizer", "runtime error", "SEGV"):
        if marker in session_log:
            problems.append(("SANITIZER in the session", marker, session_log[-1200:]))
    print(f"\n{len(problems)} problems")
    for label, subject, detail in problems:
        print(f"--- {label}: {subject}\n{detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
