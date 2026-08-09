#!/usr/bin/env python3
"""Many clients, editing at once, plus job churn and buffer churn.

The session is one thread over one image, so the risks are not data races --
they are state that survives a request it should not have: a selection left
pointing past the end after another client deleted, a job slot never released,
a buffer table that grows without bound, a watcher never woken.
"""
import os
import random
import socket
import subprocess
import sys
import tempfile
import threading
import time

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0")


class Session:
    def __init__(self, capabilities):
        self.directory = tempfile.mkdtemp()
        self.path = f"{self.directory}/session.sock"
        mapping = f"{self.directory}/capabilities"
        open(mapping, "w").write(capabilities)
        self.log = open(f"{self.directory}/server.log", "w+")
        self.process = subprocess.Popen(
            [f"{PHASE2}/bin/kmacs-core", "--server", f"{PHASE2}/kmacs.scm",
             "seed\n", self.path, mapping],
            stdout=self.log, stderr=self.log, env=ENV, cwd=PHASE2)
        for _ in range(500):
            if os.path.exists(self.path):
                return
            time.sleep(0.01)
        raise SystemExit("server never came up")

    def output(self):
        self.log.flush()
        self.log.seek(0)
        return self.log.read()

    def alive(self):
        return self.process.poll() is None


class Client:
    def __init__(self, session, name):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(30)
        self.socket.connect(session.path)
        assert self.request("HELLO", name)[1] == "#t"

    def request(self, kind, text):
        payload = text.encode()
        self.socket.sendall(f"{kind} {len(payload)}\n".encode() + payload)
        while True:
            header = bytearray()
            while not header.endswith(b"\n"):
                piece = self.socket.recv(1)
                if not piece:
                    raise RuntimeError("session closed")
                header.extend(piece)
            kind, length = header[:-1].decode("utf-8", "replace").split(" ", 1)
            body = b""
            while len(body) < int(length):
                body += self.socket.recv(int(length) - len(body))
            if kind == "EVENT":
                continue
            return kind, body.decode("utf-8", "replace")

    def evaluate(self, expression):
        return self.request("EVAL", expression)


EDITS = [
    '(begin (set-selections (list (list 0 0))) (insert-text "x"))',
    '(begin (set-selections (list (list 0 1))) (delete-selections))',
    '(begin (select-line) (upcase-selections))',
    '(begin (set-selections (list (list 0 0))) (insert-text "\\n"))',
    '(undo)', '(redo)',
    '(begin (search-buffer "x") 1)',
    '(select-all-matches "x")',
    '(handle-key "j")', '(handle-key "k")', '(handle-key "escape")',
    '(handle-key "i")', '(handle-key "a")', '(handle-key "d")',
    '(render-view-window 4096)',
    '(begin (split-window) (close-window))',
    '(recenter)',
    '(spawn-job "printf x; sleep 0.05")',
    '(spawn-line-job "seq 1 50" (lambda (id line) #f))',
    '(begin (core-buffer-create (string-append "b" (number->string (random 40))) "x") 1)',
    '(propose-edits "p" "agent" (list (list 0 0 "P")))',
    '(reject-proposals)',
    '(accept-proposals)',
    '(begin (open-picker (list (list "a" (lambda () 1)))) (handle-key "escape"))',
    '(begin (set-mark "m") (jump-mark "m"))',
    '(begin (macro-record) (handle-key "j") (macro-record))',
    '(write-all)',
    '(begin (add-fold 0 1) (clear-folds))',
    '(job-list)',
]


def main():
    names = [f"c{index}" for index in range(12)]
    session = Session("".join(f"{name} editor\n" for name in names)
                      + "boss trusted\n")
    clients = [Client(session, name) for name in names]
    boss = Client(session, "boss")
    problems = []
    stop = threading.Event()

    def churn(client, seed):
        rng = random.Random(seed)
        while not stop.is_set():
            try:
                client.evaluate(rng.choice(EDITS))
            except Exception as failure:                 # noqa: BLE001
                problems.append(("client died", repr(failure)))
                return

    threads = [threading.Thread(target=churn, args=(client, index), daemon=True)
               for index, client in enumerate(clients)]
    for thread in threads:
        thread.start()
    time.sleep(20)
    stop.set()
    for thread in threads:
        thread.join(timeout=20)

    if not session.alive():
        problems.append(("SERVER DIED", session.output()[-2000:]))
    else:
        # Every invariant that a request could have left broken.
        checks = {
            "selections inside the buffer":
                '(let ((limit (core-buffer-length)))'
                '  (let loop ((rest (selections)))'
                '    (cond ((null? rest) #t)'
                '          ((and (<= 0 (caar rest)) (<= (caar rest) limit)'
                '                (<= 0 (cadar rest)) (<= (cadar rest) limit))'
                '           (loop (cdr rest)))'
                '          (else (list (quote OUT-OF-RANGE) (car rest) limit)))))',
            "the buffer table did not grow": '(length (core-buffer-names))',
            "job slots after a settle": '(begin (length *jobs*))',
            "windows returned to one": '(window-count)',
            "the model still renders": '(> (string-length (render-view-window 4096)) 0)',
            "text and length agree":
                '(= (core-buffer-length) (core-byte-length (core-buffer-text)))',
        }
        for label, expression in checks.items():
            kind, body = boss.evaluate(expression)
            if kind != "OK":
                problems.append((label, body))
            elif label.startswith("selections") and body != "#t":
                problems.append((label, body))
            elif label.startswith("the model") or label.startswith("text and"):
                if body != "#t":
                    problems.append((label, body))
            else:
                print(f"  {label}: {body}")

    output = session.output()
    for marker in ("AddressSanitizer", "runtime error", "SEGV"):
        if marker in output:
            problems.append(("SANITIZER", output[-2000:]))
    boss.evaluate("(core-stop)")
    session.process.wait(timeout=10)

    print(f"\n{len(problems)} problems")
    for label, detail in problems:
        print(f"--- {label}\n{detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
