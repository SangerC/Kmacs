#!/usr/bin/env python3
"""Minimal terminal viewer for a live Phase 2 Kmacs session."""

import argparse
import ast
import json
import os
import re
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
    model = json.loads(ast.literal_eval(session.evaluate("(render-view-window 32768)")))
    # only a split client pays for the second round trip
    if model.get("windowCount", 1) > 1:
        model["_windows"] = json.loads(
            ast.literal_eval(session.evaluate("(render-windows 32768)")))
    return model


def content_state(model):
    """Return fields relevant to a watched buffer/view, excluding roster churn."""
    return {key: value for key, value in model.items() if key != "activity"}


def send_key(session, key):
    session.evaluate(f"(handle-key {scheme_string(key)})")


FACE_STYLES = {"keyword": "\x1b[35m", "type": "\x1b[36m",
               "string": "\x1b[32m", "value": "\x1b[33m",
               "comment": "\x1b[2m", "meta": "\x1b[34m",
               "function": "\x1b[1;34m"}


def styled_source(encoded, start, end, ranges, highlights=()):
    boundaries = {start, end}
    for left, right in ranges:
        if left < end and right > start:
            boundaries.update((max(start, left), min(end, right)))
    for highlight in highlights:
        left, right = highlight["start"], highlight["end"]
        if left < end and right > start:
            boundaries.update((max(start, left), min(end, right)))
    points = sorted(boundaries)
    pieces = []
    for left, right in zip(points, points[1:]):
        piece = encoded[left:right].decode(errors="replace")
        selected = any(a <= left and right <= b for a, b in ranges)
        highlight = next((item for item in highlights
                          if item["start"] <= left and right <= item["end"]), None)
        style = "\x1b[7m" if selected else (
            FACE_STYLES.get(highlight["face"], "") if highlight else "")
        if style:
            pieces.append(style + piece.replace("\n", "\x1b[0m\n" + style) + "\x1b[0m")
        else:
            pieces.append(piece)
    return "".join(pieces)


def styled_rows(model):
    encoded = model["text"].encode()
    ranges = sorted((min(a, b), max(a, b)) for a, b in model["selections"] if a != b)
    overlays = sorted(model.get("proposals", []),
                      key=lambda item: (item["start"], item["end"], item["name"]))
    overlays += [{"start": item["offset"], "end": item["offset"],
                  "text": item["label"], "name": "", "conflict": False,
                  "inlay": True} for item in model.get("inlayHints", [])]
    overlays.sort(key=lambda item: (item["start"], item["end"], item["name"]))
    highlights = sorted(model.get("highlights", []),
                        key=lambda item: (item["start"], item["end"], item["face"]))
    pieces = []
    cursor = 0
    for overlay in overlays:
        start, end = overlay["start"], overlay["end"]
        if not (0 <= start <= end <= len(encoded)) or start < cursor:
            continue
        pieces.append(styled_source(encoded, cursor, start, ranges, highlights))
        style = ("\x1b[2;35m" if overlay.get("inlay") else
                 "\x1b[2;31m" if overlay.get("conflict") else "\x1b[2;36m")
        pieces.append(style + overlay["text"].replace(
            "\n", "\x1b[0m\n" + style) + "\x1b[0m")
        cursor = end
    pieces.append(styled_source(encoded, cursor, len(encoded), ranges, highlights))
    return "".join(pieces).split("\n")


# how many picker rows to paint; a fuzzy list can be thousands of entries
PICKER_ROWS = 12


# Terminal size when there is no tty (headless runs); a real viewer overrides
# this from the terminal itself.
FALLBACK_SIZE = (80, 24)

ANSI = re.compile(r"\x1b\[[0-9;]*m")


def terminal_size():
    try:
        size = os.get_terminal_size()
        return size.columns, size.lines
    except OSError:
        return FALLBACK_SIZE


def visible_length(text):
    """Width on screen: styling sequences occupy no columns."""
    return len(ANSI.sub("", text))


def clip_pad(text, width):
    """Trim to `width` visible columns and pad out, keeping styles intact.

    Truncating a styled string naively can cut through an escape sequence or
    leave a colour switched on, so escapes are copied without being counted and
    a reset is appended.
    """
    out = []
    shown = 0
    index = 0
    while index < len(text) and shown < width:
        match = ANSI.match(text, index)
        if match:
            out.append(match.group())
            index = match.end()
            continue
        out.append(text[index])
        shown += 1
        index += 1
    out.append("\x1b[0m")
    if shown < width:
        out.append(" " * (width - shown))
    return "".join(out)


def window_cells(window, columns, rows):
    """Map a window's fractional rectangle onto character cells."""
    x = int(round(window.get("x", 0) * columns))
    y = int(round(window.get("y", 0) * rows))
    width = max(1, int(round(window.get("width", 1) * columns)))
    height = max(2, int(round(window.get("height", 1) * rows)))
    width = min(width, columns - x)
    height = min(height, rows - y)
    return x, y, width, height


def split_rows(model, windows, size=None):
    """Composite the windows into a grid.

    Each window paints through the same styling path as a single view, so
    selections and syntax behave identically inside a split. Only the client's
    own status line is global; window headers carry the per-window state.
    """
    columns, lines = size or terminal_size()
    body_rows = max(2, lines - 1)          # last line is the client status
    grid = [[] for _ in range(body_rows)]
    for index, window in enumerate(windows["windows"]):
        x, y, width, height = window_cells(window, columns, body_rows)
        active = index == windows["active"]
        marker = " [+]" if window.get("modified") else ""
        header = f"{window['buffer']}{marker} v{window['version']}"
        style = "\x1b[7m" if active else "\x1b[2m"
        painted = [style + clip_pad(header, width) + "\x1b[0m"]
        painted += styled_rows({"text": window["text"],
                                "selections": window.get("selections", []),
                                "highlights": window.get("highlights", []),
                                "proposals": [], "inlayHints": []})
        for offset in range(height):
            row = y + offset
            if row >= body_rows:
                break
            piece = painted[offset] if offset < len(painted) else ""
            grid[row].append((x, clip_pad(piece, width)))
    rows = []
    for cells in grid:
        cells.sort(key=lambda cell: cell[0])
        line = ""
        for x, piece in cells:
            if visible_length(line) < x:
                line += " " * (x - visible_length(line))
            line += piece
        rows.append(line)
    status = (f"[{model['mode']}] {model['client']} ({model['profile']})"
              f"  {len(windows['windows'])} windows")
    rows.append("\x1b[7m" + status + "\x1b[0m")
    return rows


def screen_rows(model, windows=None, size=None):
    if windows and len(windows.get("windows", [])) > 1:
        return split_rows(model, windows, size)
    marker = " [+]" if model.get("modified") else ""
    diagnostics = model.get("diagnostics", [])
    status = (f"[{model['mode']}] {model['buffer']}{marker} v{model['version']} "
              f"{model['client']} ({model['profile']})")
    if diagnostics:
        status += f"  ⚠ {len(diagnostics)}"
    rows = styled_rows(model) + ["\x1b[7m" + status + "\x1b[0m"]
    # each diagnostic gets its own line below the status, colored by severity
    severity_color = {1: "\x1b[31m", 2: "\x1b[33m"}
    for diagnostic in diagnostics:
        color = severity_color.get(diagnostic["severity"], "\x1b[36m")
        rows.append(f"{color}{diagnostic['line'] + 1}:{diagnostic['character'] + 1} "
                    f"{diagnostic['message']}\x1b[0m")
    completion = model.get("completion")
    if completion:
        for index, label in enumerate(completion["items"]):
            marker = "> " if index == completion["index"] else "  "
            style = "\x1b[7m" if index == completion["index"] else "\x1b[2m"
            rows.append(f"{style}{marker}{label}\x1b[0m")
    # the picker is a menu with an optional fuzzy query line; without painting
    # it the terminal user cannot see what a picker is offering at all
    picker = model.get("picker")
    if picker:
        query = picker.get("query", "")
        rows.append(f"\x1b[1m>\x1b[0m {query}\x1b[7m \x1b[0m"
                    f"  \x1b[2m({len(picker['items'])})\x1b[0m")
        for index, label in enumerate(picker["items"][:PICKER_ROWS]):
            marker = "> " if index == picker["index"] else "  "
            style = "\x1b[7m" if index == picker["index"] else ""
            rows.append(f"{style}{marker}{label}\x1b[0m")
    # the prompt is an input line with a visible caret, painted last so it sits
    # closest to where the user is typing
    prompt = model.get("prompt")
    if prompt:
        rows.append(f"\x1b[1m{prompt['label']}:\x1b[0m {prompt['text']}\x1b[7m \x1b[0m")
    return rows


def paint(model, previous=None):
    rows = screen_rows(model, model.get("_windows"))
    old_rows = (screen_rows(previous, previous.get("_windows"))
                if previous is not None else [])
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
            model = state(session)
            print("READY", flush=True)
            while True:
                response, _version = session.read_frame()
                if response == "EVENT":
                    next_model = state(session)
                    if content_state(next_model) != content_state(model):
                        print(json.dumps(next_model, ensure_ascii=False))
                        break
                    model = next_model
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
