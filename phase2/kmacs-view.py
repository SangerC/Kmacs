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


def styled_rows(model):
    encoded = model["text"].encode()
    ranges = sorted((min(a, b), max(a, b)) for a, b in model["selections"] if a != b)
    rows = []
    offset = 0
    for line in encoded.split(b"\n"):
        end_offset = offset + len(line)
        pieces = []
        cursor = offset
        for start, end in ranges:
            start = max(start, offset)
            end = min(end, end_offset)
            if start >= end or start < cursor:
                continue
            pieces.append(encoded[cursor:start].decode(errors="replace"))
            pieces.append("\x1b[7m" + encoded[start:end].decode(errors="replace") + "\x1b[0m")
            cursor = end
        pieces.append(encoded[cursor:end_offset].decode(errors="replace"))
        rows.append("".join(pieces))
        offset = end_offset + 1
    return rows


def screen_rows(model):
    marker = " [+]" if model.get("modified") else ""
    status = (f"[{model['mode']}] {model['buffer']}{marker} v{model['version']} "
              f"{model['client']} ({model['profile']})")
    return styled_rows(model) + ["\x1b[7m" + status + "\x1b[0m"]


def paint(model, previous=None):
    rows = screen_rows(model)
    old_rows = screen_rows(previous) if previous is not None else []
    output = ["\x1b[2J"] if previous is None else []
    for index in range(max(len(rows), len(old_rows))):
        row = rows[index] if index < len(rows) else ""
        old_row = old_rows[index] if index < len(old_rows) else None
        if row != old_row:
            output.append(f"\x1b[{index + 1};1H\x1b[2K{row}")
    sys.stdout.write("".join(output))
    sys.stdout.flush()


def interactive(session):
    descriptor = sys.stdin.fileno()
    previous = termios.tcgetattr(descriptor)
    decoder = ""
    try:
        tty.setraw(descriptor)
        session.watch_versions()
        model = state(session)
        paint(model)
        while True:
            readable, _, _ = select.select([descriptor, session.socket], [], [])
            if session.socket in readable:
                response, _version = session.read_frame()
                if response == "EVENT":
                    next_model = state(session)
                    paint(next_model, model)
                    model = next_model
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
            next_model = state(session)
            paint(next_model, model)
            model = next_model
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
