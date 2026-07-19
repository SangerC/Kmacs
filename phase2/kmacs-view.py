#!/usr/bin/env python3
"""Minimal terminal viewer for a live Phase 2 Kmacs session."""

import argparse
import ast
import json
import os
import select
import socket
import sys
import termios
import tty


def scheme_string(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


class Session:
    def __init__(self, path, name):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(path)
        assert self.request("HELLO", name) == "#t"

    def read_exact(self, count):
        output = bytearray()
        while len(output) < count:
            chunk = self.socket.recv(count - len(output))
            if not chunk:
                raise RuntimeError("session closed")
            output.extend(chunk)
        return bytes(output)

    def request(self, kind, text):
        payload = text.encode()
        self.socket.sendall(f"{kind} {len(payload)}\n".encode() + payload)
        while True:
            response, result = self.read_frame()
            if response == "EVENT":
                continue
            if response != "OK":
                raise RuntimeError(result)
            return result

    def read_frame(self):
        header = bytearray()
        while not header.endswith(b"\n"):
            header.extend(self.read_exact(1))
        response, length = header[:-1].decode().split(" ", 1)
        result = self.read_exact(int(length)).decode()
        return response, result

    def watch_versions(self):
        return self.request("WATCH", "version")

    def evaluate(self, expression):
        return self.request("EVAL", expression)

    def close(self):
        self.socket.close()


def state(session):
    return json.loads(ast.literal_eval(session.evaluate("(render-view)")))


def send_key(session, key):
    session.evaluate(f"(handle-key {scheme_string(key)})")


def paint(model):
    encoded = model["text"].encode()
    ranges = sorted((min(a, b), max(a, b)) for a, b in model["selections"] if a != b)
    pieces = []
    offset = 0
    for start, end in ranges:
        if start < offset:
            continue
        pieces.append(encoded[offset:start].decode(errors="replace"))
        pieces.append("\x1b[7m" + encoded[start:end].decode(errors="replace") + "\x1b[0m")
        offset = end
    pieces.append(encoded[offset:].decode(errors="replace"))
    marker = " [+]" if model.get("modified") else ""
    status = (f"[{model['mode']}] {model['buffer']}{marker} v{model['version']} "
              f"{model['client']} ({model['profile']})")
    sys.stdout.write("\x1b[2J\x1b[H" + "".join(pieces) + "\n\x1b[7m" + status + "\x1b[0m")
    sys.stdout.flush()


def interactive(session):
    descriptor = sys.stdin.fileno()
    previous = termios.tcgetattr(descriptor)
    decoder = ""
    try:
        tty.setraw(descriptor)
        session.watch_versions()
        paint(state(session))
        while True:
            readable, _, _ = select.select([descriptor, session.socket], [], [])
            if session.socket in readable:
                response, _version = session.read_frame()
                if response == "EVENT":
                    paint(state(session))
                continue
            data = os.read(descriptor, 8)
            if not data:
                break
            decoder += data.decode("utf-8", "replace")
            for character in decoder:
                key = "escape" if character == "\x1b" else character
                if character == "\x03":
                    return
                send_key(session, key)
            decoder = ""
            paint(state(session))
    finally:
        termios.tcsetattr(descriptor, termios.TCSADRAIN, previous)
        sys.stdout.write("\x1b[0m\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("socket")
    parser.add_argument("--client", default=f"view-{os.getpid()}")
    parser.add_argument("--keys-json", help="headless JSON key array")
    parser.add_argument("--watch-once", action="store_true",
                        help="announce readiness, print state after one external edit")
    arguments = parser.parse_args()
    session = Session(arguments.socket, arguments.client)
    try:
        if arguments.watch_once:
            session.watch_versions()
            print("READY", flush=True)
            while True:
                response, _version = session.read_frame()
                if response == "EVENT":
                    print(json.dumps(state(session), ensure_ascii=False))
                    break
        elif arguments.keys_json is not None:
            for key in json.loads(arguments.keys_json):
                send_key(session, key)
            print(json.dumps(state(session), ensure_ascii=False))
        else:
            interactive(session)
    finally:
        session.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
