#!/usr/bin/env python3
"""Hostile buffer content through the render model and into the viewer.

File text and agent output are untrusted, and they reach the terminal through
one JSON model. Two things must hold for every byte sequence: the model must be
parseable by the viewer, and painting it must not let the CONTENT drive the
terminal -- an escape sequence in a file is text, not a command.
"""
import ast
import importlib.util
import json
import os
import re
import subprocess
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86")

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", f"{PHASE2}/kmacs-view.py")
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)


def run(initial, expression):
    return subprocess.run([f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm",
                           initial, expression],
                          capture_output=True, timeout=30, env=ENV, cwd=PHASE2)


PAYLOADS = {
    "escape sequence": "\x1b[2J\x1b[31mred",
    "osc title": "\x1b]0;pwned\x07",
    "osc hyperlink": "\x1b]8;;http://evil\x1b\\click\x1b]8;;\x1b\\",
    "csi cursor": "\x1b[999;999H",
    "carriage return": "a\rb\rc",
    "backspace": "abc\x08\x08\x08xyz",
    "bell": "ding\x07\x07",
    "nul": "a\x00b",
    "all c0": "".join(chr(index) for index in range(1, 32)),
    "del": "a\x7fb",
    "quote and backslash": 'he said "hi" \\ and \\" more',
    "newline mix": "a\r\nb\n\rc",
    "tab": "a\tb\tc",
    "utf8 accents": "café naïve",
    "cjk": "你好世界",
    "emoji": "a\U0001f600b",
    "combining": "é́́",
    "rtl override": "a‮b‬c",
    "zero width": "a​b﻿c",
    "nonchar": "a�b",
    "surrogate-ish bytes": "a\udcffb",         # will be sent as replacement
    "long line": "x" * 5000,
    "many lines": "y\n" * 500,
    "json trap": '{"a": [1,2], "b": "\\u0000"}',
    "scheme trap": '(begin (core-stop)) #\\x "\\" ;',
}


def main():
    problems = []
    for label, payload in PAYLOADS.items():
        try:
            encoded = payload.encode("utf-8", "surrogateescape")
        except UnicodeError:
            continue
        # the initial buffer text arrives as a process argument, so a NUL
        # cannot travel that way; write it through a transaction instead
        expression = ('(begin (core-apply-transaction "qa" (core-buffer-version) '
                      '(list (list 0 (core-buffer-length) BYTES))) '
                      '(list (render-view-window 4096) (render-view)))')
        literal = "(string " + " ".join(f"(integer->char {byte})"
                                        for byte in encoded) + ")"
        if not encoded:
            literal = '""'
        result = run("seed", expression.replace("BYTES", literal))
        blob = result.stdout.decode("utf-8", "replace") + result.stderr.decode("utf-8", "replace")
        if result.returncode != 0:
            problems.append((label, "core failed", blob[-400:]))
            continue
        if "AddressSanitizer" in blob or "runtime error" in blob:
            problems.append((label, "sanitizer", blob[-600:]))
            continue
        # the two model strings come back as a scheme list of two strings
        try:
            texts = re.findall(r'"((?:[^"\\]|\\.)*)"', result.stdout.decode(
                "utf-8", "replace"), re.S)
        except Exception as failure:            # noqa: BLE001
            problems.append((label, "unreadable output", str(failure)))
            continue
        if len(texts) < 2:
            problems.append((label, "no model returned", blob[:300]))
            continue
        for which, raw in (("window", texts[0]), ("whole", texts[1])):
            try:
                model = json.loads(ast.literal_eval('"' + raw + '"'))
            except Exception as failure:        # noqa: BLE001
                problems.append((label, f"{which} model unparseable", str(failure)[:200]))
                continue
            if which != "window":
                continue
            try:
                rows = viewer.screen_rows(model, None, (80, 24))
            except Exception as failure:        # noqa: BLE001
                problems.append((label, "viewer raised", repr(failure)[:300]))
                continue
            painted = "".join(rows)
            # Every escape the viewer emits must be one IT chose: SGR (m),
            # cursor position (H) and erase (K/J) are the viewer's vocabulary,
            # and anything else in the output came from the buffer.
            for match in re.finditer(r"\x1b(\][^\x07\x1b]*(?:\x07|\x1b\\)|"
                                     r"\[[0-9;?]*[a-zA-Z]|[^\[\]])", painted):
                sequence = match.group()
                if re.fullmatch(r"\x1b\[[0-9;]*[mHKJ]", sequence):
                    continue
                problems.append((label, "content drove the terminal",
                                 repr(sequence) + " in " + repr(painted[:160])))
                break
            for control in ("\x07", "\r", "\x00", "\x08"):
                if control in painted:
                    problems.append((label, "raw control byte painted",
                                     repr(control) + " in " + repr(painted[:160])))
                    break

    print(f"{len(problems)} problems")
    for label, kind, detail in problems:
        print(f"--- {label}: {kind}\n    {detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
