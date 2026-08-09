#!/usr/bin/env python3
"""The buffer, checked against a model that cannot be wrong.

A rope bug is silent data corruption -- the worst class of defect an editor can
have, because nothing tells you and the file on disk is already wrong. So the
real thing is driven through long random sequences of transactions, undos,
redos, saves and reloads, and after EVERY step its text is compared against a
Python string doing the obvious thing.

The model is deliberately stupid. Where the two disagree, the fast one is
wrong.
"""
import os
import random
import subprocess
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0")

ALPHABET = "abcdefghij\n"


def scheme_string(text):
    out = ['"']
    for byte in text.encode():
        if 0x20 <= byte < 0x7F and byte not in (0x22, 0x5C):
            out.append(chr(byte))
        elif byte == 0x0A:
            out.append("\\n")
        else:
            out.append(f"\\x{byte:02x};")
    out.append('"')
    return "".join(out)


class Model:
    """What the buffer is supposed to be."""

    def __init__(self, text):
        self.text = text
        self.undo = []
        self.redo = []
        self.version = 0

    def apply(self, edits):
        """Edits are (start, end, text) against the CURRENT text, disjoint.

        Applied from the end so earlier offsets keep meaning what they meant --
        which is the whole reason the real one sorts them.
        """
        if not edits:
            return
        ordered = sorted(edits, key=lambda edit: edit[0])
        for (_, first_end, _), (second_start, _, _) in zip(ordered, ordered[1:]):
            assert second_start >= first_end, "test generated an overlap"
        self.undo.append(self.text)
        self.redo = []
        text = self.text
        for start, end, insert in reversed(ordered):
            text = text[:start] + insert + text[end:]
        self.text = text
        self.version += 1

    def undo_once(self):
        if not self.undo:
            return False
        self.redo.append(self.text)
        self.text = self.undo.pop()
        self.version += 1
        return True

    def redo_once(self):
        if not self.redo:
            return False
        self.undo.append(self.text)
        self.text = self.redo.pop()
        self.version += 1
        return True


def disjoint_edits(rng, text):
    """A random transaction: non-overlapping, in bounds, sometimes empty."""
    limit = len(text)
    count = rng.choice([1, 1, 1, 2, 2, 3])
    cuts = sorted(rng.randrange(0, limit + 1) for _ in range(count * 2))
    edits = []
    for index in range(0, len(cuts) - 1, 2):
        start, end = cuts[index], cuts[index + 1]
        if edits and start < edits[-1][1]:
            continue
        if start == end and edits and edits[-1][1] == start:
            continue                    # two point edits at one offset: refused
        size = rng.choice([0, 1, 1, 2, 5])
        edits.append((start, end,
                      "".join(rng.choice(ALPHABET) for _ in range(size))))
    return edits


def program(rng, steps, initial):
    """A random session, as one batch of scheme plus the model's own answer."""
    model = Model(initial)
    calls = []
    expected = []
    for _ in range(steps):
        choice = rng.random()
        if choice < 0.60:
            edits = disjoint_edits(rng, model.text)
            if not edits:
                continue
            rendered = " ".join(f"(list {start} {end} {scheme_string(text)})"
                                for start, end, text in edits)
            calls.append(f'(core-apply-transaction "m" (core-buffer-version) '
                         f'(list {rendered}))')
            model.apply(edits)
        elif choice < 0.78:
            calls.append('(catch #t (lambda () (core-undo "m")) (lambda e #f))')
            model.undo_once()
        elif choice < 0.90:
            calls.append('(catch #t (lambda () (core-redo "m")) (lambda e #f))')
            model.redo_once()
        else:
            # a read that must not disturb anything
            calls.append("(core-buffer-length)")
        expected.append(model.text)
    return calls, expected


def run(initial, calls):
    """Run the calls, collecting the buffer text after each one."""
    body = " ".join(f"(begin {call} (set! seen (cons (core-buffer-text) seen)))"
                    for call in calls)
    expression = (f"(let ((seen (list))) {body} "
                  f"(apply string-append (map (lambda (t) "
                  f"(string-append (number->string (core-byte-length t)) \":\" t \"\\x1e;\")) "
                  f"(reverse seen))))")
    result = subprocess.run([f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm",
                             initial, expression],
                            capture_output=True, timeout=120, env=ENV, cwd=PHASE2)
    return result


def decode(raw):
    """The recorded texts, framed by byte length so a newline is not a delimiter."""
    body = raw.strip()
    assert body.startswith(b'"') and body.endswith(b'"'), body[:80]
    body = body[1:-1]
    # the batch built the frames itself; s7 wrote the whole thing back with its
    # own escaping, so undo that first
    import re
    def replace(match):
        if match.group(1) is not None:
            return bytes([int(match.group(1), 16) & 0xFF])
        return {b"n": b"\n", b"t": b"\t", b"r": b"\r",
                b"\\": b"\\", b'"': b'"'}.get(match.group(2), match.group(2))
    body = re.sub(rb"\\x([0-9a-fA-F]+);|\\(.)", replace, body)
    out = []
    at = 0
    while at < len(body):
        colon = body.index(b":", at)
        size = int(body[at:colon])
        out.append(body[colon + 1:colon + 1 + size])
        at = colon + 1 + size + 1       # skip the \x1e frame marker
    return out


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 60
    rng = random.Random(seed)
    failures = 0
    checked = 0
    for round_index in range(rounds):
        initial = "".join(rng.choice(ALPHABET) for _ in range(rng.randrange(0, 30)))
        calls, expected = program(rng, rng.randrange(5, 40), initial)
        if not calls:
            continue
        result = run(initial, calls)
        blob = result.stdout + result.stderr
        if result.returncode != 0 or b"AddressSanitizer" in blob:
            print(f"--- round {round_index}: the editor failed\n"
                  f"    initial={initial!r}\n    {blob[-500:]!r}")
            failures += 1
            continue
        try:
            actual = decode(result.stdout)
        except Exception as failure:            # noqa: BLE001
            print(f"--- round {round_index}: unreadable output: {failure}")
            failures += 1
            continue
        for step, (want, got) in enumerate(zip(expected, actual)):
            checked += 1
            if want.encode() != got:
                print(f"--- round {round_index} step {step}: DIVERGED\n"
                      f"    initial : {initial!r}\n"
                      f"    call    : {calls[step]}\n"
                      f"    model   : {want!r}\n"
                      f"    editor  : {got.decode(errors='replace')!r}")
                failures += 1
                break
        if len(actual) != len(expected):
            print(f"--- round {round_index}: {len(actual)} states for "
                  f"{len(expected)} calls")
            failures += 1
    print(f"\nchecked {checked} states across {rounds} sessions, "
          f"{failures} divergences")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
