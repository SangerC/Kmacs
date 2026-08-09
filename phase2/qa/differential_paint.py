#!/usr/bin/env python3
"""Incremental repaint against a full repaint, through a modelled terminal.

The viewer writes only the rows that changed. That is sound exactly when a
row's escape sequence puts the terminal into the same state a full repaint
would have -- and the ways it can fail are invisible in the emitted bytes and
loud on screen:

  * a row that ends without resetting SGR colours every row painted after it,
    and `\\x1b[2K` erases with the CURRENT background in a real terminal, so the
    leak paints blank space too;
  * a row skipped as "unchanged" that a full repaint would have drawn
    differently;
  * a shrinking frame leaving the old frame's tail on screen.

So the oracle is a full repaint of the same rows into a fresh terminal, and the
comparison is made after EVERY step of a session rather than at the end --
state leaks accumulate, and the step that introduces one is the only step that
identifies it.
"""
import contextlib
import importlib.util
import io
import random
import subprocess
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VIEWER = os.path.join(PHASE2, "kmacs-view.py")
SIZE = (48, 12)


def load():
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("kmacs_view", VIEWER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Terminal:
    """Enough of a terminal to tell two paints apart.

    Each cell carries its character AND the SGR state in force when it was
    written, because that is where the interesting failures live. `\\x1b[2K`
    erases using the current SGR state, which is how a missing reset turns into
    a coloured blank.
    """

    def __init__(self, width, height):
        self.width, self.height = width, height
        self.sgr = ""
        self.row = self.column = 0
        self.cells = [[(" ", "") for _ in range(width)] for _ in range(height)]

    def snapshot(self):
        return tuple(tuple(row) for row in self.cells)

    def put(self, character):
        if self.row >= self.height:
            return
        if self.column >= self.width:      # the viewer must not overrun
            self.column = self.width - 1
        self.cells[self.row][self.column] = (character, self.sgr)
        self.column += 1

    def feed(self, text):
        index = 0
        while index < len(text):
            character = text[index]
            if character != "\x1b":
                if character == "\n":
                    self.row, self.column = self.row + 1, 0
                elif character == "\r":
                    self.column = 0
                else:
                    self.put(character)
                index += 1
                continue
            if index + 1 >= len(text) or text[index + 1] != "[":
                raise AssertionError(f"escape that is not CSI at {index}: "
                                     f"{text[index:index + 8]!r}")
            end = index + 2
            while end < len(text) and text[end] not in "ABCDEFGHJKSTfmnsu":
                end += 1
            if end >= len(text):
                raise AssertionError(f"unterminated CSI at {index}")
            body, final = text[index + 2:end], text[end]
            index = end + 1
            parameters = [int(p) if p else 0 for p in body.split(";")] or [0]
            if final == "H" or final == "f":
                self.row = (parameters[0] or 1) - 1
                self.column = (parameters[1] if len(parameters) > 1 else 1) - 1
                self.column = max(0, self.column)
            elif final == "J" and parameters[0] == 2:
                self.cells = [[(" ", self.sgr) for _ in range(self.width)]
                              for _ in range(self.height)]
            elif final == "K":
                if 0 <= self.row < self.height:
                    start = 0 if parameters[0] == 2 else self.column
                    stop = self.width if parameters[0] != 1 else self.column + 1
                    for column in range(start, stop):
                        self.cells[self.row][column] = (" ", self.sgr)
            elif final == "m":
                self.sgr = "" if parameters == [0] else self.sgr + body + ";"
            # anything else is movement we do not need to model


def capture(viewer, rows, old_rows):
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        viewer.paint_rows(rows, old_rows, None)
    return output.getvalue()


TEXTS = [
    "one\ntwo\nthree",
    "one\nTWO\nthree",
    "one\ntwo\nthree\nfour\nfive",
    "one",
    "",
    "a very long line that will have to wrap somewhere around here, twice even",
    "café\n你好\n\U0001f389 party",
    "one\n\ntwo\n\n\nthree",
]
MODES = ["normal", "insert", "prompt"]


def session(rng, viewer, rounds):
    base = {"text": "one\ntwo\nthree", "selections": [[0, 0]], "proposals": [],
            "mode": "normal", "buffer": "*scratch*", "modified": False,
            "version": 1, "client": "viewer", "profile": "editor"}
    models = []
    for step in range(rounds):
        text = rng.choice(TEXTS)
        model = dict(base, text=text, version=step + 1,
                     mode=rng.choice(MODES),
                     modified=rng.random() < 0.5,
                     selections=[[0, min(3, len(text.encode()))]]
                     if rng.random() < 0.6 else [])
        if rng.random() < 0.35:
            model["proposals"] = [{"name": "p", "author": "agent", "start": 0,
                                   "end": min(3, len(text.encode())),
                                   "text": "GHOST",
                                   "conflict": rng.random() < 0.5}]
        if rng.random() < 0.3:
            model["diagnostics"] = [{"line": 0, "character": 0, "severity": 1,
                                     "message": "boom"}]
            model["textStart"], model["textLine"] = 0, 0
        if rng.random() < 0.3:
            model["lineNumbers"] = True
        if rng.random() < 0.25:
            model["gutter"] = [[0, "added"], [1, "modified"]]
        if rng.random() < 0.2:
            model["approvals"] = rng.randrange(1, 4)
        # Every overlay the viewer knows how to draw, because the diff has to
        # be sound for the transitions BETWEEN them -- a picker closing is the
        # frame most likely to leave something behind.
        if rng.random() < 0.3:
            model["picker"] = {"query": rng.choice(["", "th", "zzz"]),
                               "items": ["one.txt", "two.txt", "three.txt"][
                                   :rng.randrange(0, 4)],
                               "index": rng.randrange(0, 3)}
        if rng.random() < 0.25:
            model["prompt"] = {"label": "eval:", "text": "(+ 1 2)",
                               "cursor": rng.randrange(0, 8)}
        if rng.random() < 0.25:
            model["hints"] = [["f", "find"], ["b", "buffers"], ["T", "theme"]]
        if rng.random() < 0.25:
            model["completion"] = {"items": ["alpha", "beta", "gamma"],
                                   "index": rng.randrange(0, 3)}
        if rng.random() < 0.3:
            model["highlights"] = [
                {"start": 0, "end": 3, "face": "keyword", "capture": "keyword"},
                {"start": 4, "end": 7, "face": "string", "capture": "string"}]
        if rng.random() < 0.2:
            model["folds"] = [[4, 8]]
        if rng.random() < 0.2:
            model["inlayHints"] = [{"offset": 3, "label": ": str", "kind": 2}]
        if rng.random() < 0.3:
            model["wrap"] = rng.random() < 0.5
        if rng.random() < 0.25:
            model["windowCount"] = rng.randrange(1, 4)
        if rng.random() < 0.2:
            model["recenterSerial"] = rng.randrange(0, 3)
        if rng.random() < 0.2:
            model["textStart"], model["textLine"] = 0, 0
        models.append(model)
    return models


_RECORDED = None


def recorded():
    """The frames a real session produces, in the order it produces them.

    Captured HERE rather than read from a file next to the harness: a recorded
    dump goes stale the moment the view model gains a field, and a stale dump
    is a test that quietly stops covering the thing it names. Running the
    capture means the frames always belong to the editor being tested.
    """
    global _RECORDED
    if _RECORDED is not None:
        return [dict(model) for model in _RECORDED]
    import json
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "capture_views.scm")
    result = subprocess.run(
        [os.path.join(PHASE2, "bin", "kmacs-core"),
         os.path.join(PHASE2, "kmacs.scm"), "x", f'(load "{script}")'],
        capture_output=True, timeout=120,
        env=dict(os.environ, KMACS_INIT=""), cwd=PHASE2)
    frames = [chunk for chunk in result.stdout.split(b"\x1e")
              if chunk.strip().startswith(b"{")]
    if not frames:
        raise AssertionError("the view capture produced no frames: "
                             + (result.stdout + result.stderr)[-400:]
                             .decode(errors="replace"))
    _RECORDED = [json.loads(chunk.decode("utf-8", "replace"))
                 for chunk in frames]
    return [dict(model) for model in _RECORDED]


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    sessions = int(sys.argv[2]) if len(sys.argv) > 2 else 20
    rng = random.Random(seed)
    viewer = load()
    problems = []
    checked = 0

    # First the real thing: a recorded session's frames, in order, at several
    # terminal sizes -- a narrow terminal wraps and scrolls where a wide one
    # does not, and the diff has to hold for both.
    for size in ((48, 12), (20, 8), (100, 30), (16, 4)):
        for models in (recorded(), list(reversed(recorded()))):
            incremental = Terminal(*size)
            viewports = viewer.Viewports()
            previous_rows = None
            for model in models:
                rows = viewer.screen_rows(model, model.get("_windows"), size,
                                          viewports)
                incremental.feed(capture(viewer, rows, previous_rows))
                previous_rows = rows
                full = Terminal(*size)
                full.feed(capture(viewer, rows, None))
                checked += 1
                if incremental.snapshot() != full.snapshot():
                    index = next(i for i in range(size[1])
                                 if incremental.cells[i] != full.cells[i])
                    problems.append((
                        "a recorded frame repainted differently",
                        f"size {size}, version {model.get('version')}, "
                        f"mode {model.get('mode')}",
                        f"    row {index}: incremental "
                        f"{''.join(c for c, _ in incremental.cells[index])!r}\n"
                        f"             full        "
                        f"{''.join(c for c, _ in full.cells[index])!r}"))
                    break

    for _ in range(sessions):
        incremental = Terminal(*SIZE)
        viewports = viewer.Viewports()
        previous_rows = None
        history = []
        for model in session(rng, viewer, rng.randrange(2, 7)):
            rows = viewer.screen_rows(model, model.get("_windows"), SIZE,
                                      viewports)
            history.append((model["text"], model["mode"]))

            # incremental: only the damage, on top of everything before it
            incremental.feed(capture(viewer, rows, previous_rows))
            previous_rows = rows

            # the oracle: the same rows onto a terminal that knows nothing
            full = Terminal(*SIZE)
            full.feed(capture(viewer, rows, None))

            checked += 1
            if incremental.snapshot() != full.snapshot():
                differing = [
                    (index,
                     "".join(c for c, _ in incremental.cells[index]).rstrip(),
                     "".join(c for c, _ in full.cells[index]).rstrip(),
                     sorted({s for _, s in incremental.cells[index]}),
                     sorted({s for _, s in full.cells[index]}))
                    for index in range(SIZE[1])
                    if incremental.cells[index] != full.cells[index]]
                problems.append((
                    "an incremental repaint differed from a full one",
                    repr(history[-3:]),
                    "\n".join(
                        f"    row {index}: incremental {got!r} {got_sgr}\n"
                        f"             full        {want!r} {want_sgr}"
                        for index, got, want, got_sgr, want_sgr
                        in differing[:3])))
                break     # the first divergence is the informative one

    print(f"checked {checked} frames, {len(problems)} problems")
    for label, subject, detail in problems[:3]:
        print(f"--- {label}\n    after {subject}\n{detail}")
    if problems:
        print(f"\n{len(problems)} sessions diverged")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
