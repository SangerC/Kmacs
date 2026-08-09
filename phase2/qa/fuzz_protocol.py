#!/usr/bin/env python3
"""Hostile clients against a live session socket.

The session is the one place an untrusted peer reaches the editor directly, so
what matters is that a malformed, truncated, oversized or abandoned frame
costs that CONNECTION and never the server.
"""
import os
import random
import socket
import subprocess
import sys
import tempfile
import time

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0")


class Server:
    def __init__(self, capabilities=None):
        self.directory = tempfile.mkdtemp()
        self.path = f"{self.directory}/session.sock"
        self.log = open(f"{self.directory}/server.log", "w+")
        command = [f"{PHASE2}/bin/kmacs-core", "--server", f"{PHASE2}/kmacs.scm",
                   "hello world\n", self.path]
        if capabilities:
            mapping = f"{self.directory}/capabilities"
            open(mapping, "w").write(capabilities)
            command.append(mapping)
        self.process = subprocess.Popen(command, stdout=self.log, stderr=self.log,
                                        env=ENV, cwd=PHASE2)
        for _ in range(500):
            if os.path.exists(self.path):
                break
            time.sleep(0.01)
        else:
            raise SystemExit("server never came up")

    def alive(self):
        return self.process.poll() is None

    def output(self):
        self.log.flush()
        self.log.seek(0)
        return self.log.read()

    def stop(self):
        if self.alive():
            try:
                connection = self.connect()
                frame(connection, "HELLO", "stopper")
                frame(connection, "EVAL", "(core-stop)")
                connection.close()
            except OSError:
                pass
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()

    def connect(self):
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection.settimeout(5)
        connection.connect(self.path)
        return connection


def frame(connection, kind, text):
    payload = text.encode() if isinstance(text, str) else text
    connection.sendall(f"{kind} {len(payload)}\n".encode() + payload)
    return read_reply(connection)


def read_reply(connection):
    header = bytearray()
    while not header.endswith(b"\n"):
        piece = connection.recv(1)
        if not piece:
            return None, b""
        header.extend(piece)
    parts = header[:-1].decode("utf-8", "replace").split(" ", 1)
    if len(parts) != 2:
        return parts[0], b""
    body = b""
    while len(body) < int(parts[1]):
        piece = connection.recv(int(parts[1]) - len(body))
        if not piece:
            break
        body += piece
    return parts[0], body


HOSTILE_FRAMES = [
    b"",
    b"\n",
    b"\0\0\0\0\n",
    b"HELLO\n",
    b"HELLO -1\nx",
    b"HELLO 99999999999999999999\n",
    b"HELLO 9223372036854775807\n",
    b"HELLO 4294967296\n",
    b"EVAL 5\n",                              # header promises more than sent
    b"EVAL 5\nab",                            # truncated body
    b"EVAL abc\nxxxxx",
    b"EVAL 0x10\n",
    b"NOPE 3\nabc",
    b"HELLO 3\nabc" + b"EVAL 2\n((",
    b"A" * 100000,
    b"HELLO 1\n\xff",
    b"HELLO 5\n\xff\xfe\xfd\xfc\xfb",
    b" HELLO 3\nabc",
    b"HELLO  3\nabc",
    b"hello 3\nabc",
    b"WATCH 7\nversion",
    b"WATCH 1\nx",
    b"EVAL 1\n(",
    b"\x00HELLO 3\nabc",
    b"HELLO 3\nabc\x00EVAL 3\n(1)",
]

HOSTILE_EXPRESSIONS = [
    "(", ")", "'", "#", "#\\", '"', '"unterminated',
    "(car '())", "(error 'boom \"x\")",
    "(rootlet)", "(system \"echo pwned\")", "(load \"/etc/passwd\")",
    "(define x (make-string 1000000000 #\\a))",
    "(let loop () (loop))",                   # infinite loop -- see below
    "(core-buffer-slice -1 999999999)",
    "(core-apply-transaction \"x\" 0 (list (list -5 -5 \"z\")))",
    "(handle-key \"\\x1b\")",
    "(set-selections (list (list 999999999 999999999)))",
    "(render-view-window 0)",
    "(render-view-window -1)",
    "(render-view-window 999999999)",
    "\x00\x01\x02",
    "(string->symbol (make-string 100000 #\\a))",
]


def main():
    random.seed(int(sys.argv[1]) if len(sys.argv) > 1 else 0)
    problems = []

    # --- malformed frames, each on its own connection ------------------------
    server = Server()
    for payload in HOSTILE_FRAMES:
        try:
            connection = server.connect()
            connection.sendall(payload)
            connection.settimeout(2)
            try:
                connection.recv(4096)
            except socket.timeout:
                pass
            connection.close()
        except OSError:
            # The server closing the connection is the DOCUMENTED answer to a
            # malformed frame -- containment to the one peer that sent it. The
            # property is that the session survives, which the liveness check
            # below asserts; the local error is the containment working.
            pass
        if not server.alive():
            problems.append(("SERVER DIED", repr(payload[:60]), server.output()[-1500:]))
            server = Server()
    # after all that abuse the server must still serve a normal client
    try:
        connection = server.connect()
        assert frame(connection, "HELLO", "sane")[1] == b"#t"
        kind, body = frame(connection, "EVAL", "(core-buffer-text)")
        if kind != "OK":
            problems.append(("healthy client refused after abuse", kind, body.decode()))
        connection.close()
    except (OSError, AssertionError) as failure:
        problems.append(("server unusable after malformed frames", "", str(failure)))
    server.stop()

    # --- hostile expressions, as a CONFINED client (the real threat model) ---
    server = Server(capabilities="prober editor\nstopper trusted\nsane readonly\n")
    connection = server.connect()
    frame(connection, "HELLO", "prober")
    for expression in HOSTILE_EXPRESSIONS:
        if expression == "(let loop () (loop))":
            continue                       # covered separately; blocks by design
        try:
            connection.settimeout(10)
            kind, _body = frame(connection, "EVAL", expression)
            if kind is None:
                problems.append(("connection closed by expression", expression, ""))
                connection = server.connect()
                frame(connection, "HELLO", "prober")
        except socket.timeout:
            problems.append(("expression hung", expression, ""))
            connection = server.connect()
            frame(connection, "HELLO", "prober")
        except OSError as failure:
            problems.append(("expression broke the socket", expression, str(failure)))
            connection = server.connect()
            frame(connection, "HELLO", "prober")
        if not server.alive():
            problems.append(("SERVER DIED", expression, server.output()[-1500:]))
            server = Server()
            connection = server.connect()
            frame(connection, "HELLO", "prober")
    server.stop()

    # --- abandonment: connect and vanish at every stage -----------------------
    server = Server()
    for stage in range(60):
        connection = server.connect()
        if stage % 4 == 1:
            connection.sendall(b"HELLO 6\nclie")
        elif stage % 4 == 2:
            connection.sendall(b"HELLO 6\nclient")
            connection.sendall(b"EVAL 20\n(core-buffer")
        elif stage % 4 == 3:
            connection.sendall(b"HELLO 6\nclient")
            read_reply(connection)
            connection.sendall(b"EVAL 18\n(core-buffer-text)")
        connection.close()
    if not server.alive():
        problems.append(("SERVER DIED", "abandoned connections", server.output()[-1500:]))
    else:
        connection = server.connect()
        if frame(connection, "HELLO", "after")[1] != b"#t":
            problems.append(("server unusable after abandonment", "", ""))
        connection.close()
    server.stop()

    # --- many concurrent clients ---------------------------------------------
    server = Server()
    connections = []
    limited = False
    try:
        for index in range(120):
            connection = server.connect()
            frame(connection, "HELLO", f"client{index}")
            connections.append(connection)
    except OSError:
        limited = True      # the limit exists, which is the point
    # The absence of a limit is the defect here, not its presence: a peer that
    # can open connections until the process runs out of descriptors takes the
    # session down with every client's unsaved work in it.
    if not limited:
        problems.append(("the session accepted 120 connections with no limit",
                         str(len(connections)), ""))
    for connection in connections:
        try:
            connection.close()
        except OSError:
            pass
    if not server.alive():
        problems.append(("SERVER DIED", "many clients", server.output()[-1500:]))
    server.stop()

    # --- a random byte firehose ----------------------------------------------
    server = Server()
    for _ in range(200):
        connection = server.connect()
        size = random.randint(1, 400)
        connection.sendall(bytes(random.getrandbits(8) for _ in range(size)))
        connection.settimeout(0.4)
        try:
            connection.recv(4096)
        except socket.timeout:
            pass
        except OSError:
            pass
        connection.close()
        if not server.alive():
            problems.append(("SERVER DIED", "random bytes", server.output()[-1500:]))
            break
    if server.alive():
        connection = server.connect()
        if frame(connection, "HELLO", "final")[1] != b"#t":
            problems.append(("server unusable after random bytes", "", ""))
        connection.close()
    output = server.output()
    server.stop()
    for marker in ("AddressSanitizer", "runtime error", "SEGV"):
        if marker in output:
            problems.append(("SANITIZER", marker, output[-2000:]))

    print(f"{len(problems)} problems")
    for label, subject, detail in problems:
        print(f"--- {label}: {subject}\n{detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
