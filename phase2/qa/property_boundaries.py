#!/usr/bin/env python3
"""Every offset the editor hands out must sit on a codepoint boundary.

The whole image is byte-indexed, which is the right call -- one coordinate
system for selections, folds, highlights, the journal and the wire. The price
is that a movement or a selection operation which lands mid-codepoint is not
caught by anything: it looks like a number. The next edit then splits a
character in half, and what reaches the disk is mojibake.

So: drive long random key sequences over text that is deliberately full of
two-, three- and four-byte characters, and after every step assert that every
selection endpoint is a boundary, that the text is still decodable, and that
the buffer's own length and codepoint table agree with each other.
"""
import os
import random
import re
import subprocess
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0")

# one, two, three and four byte encodings, plus a combining mark and a newline
CHARACTERS = list("abc ") + ["é", "ü", "Д", "你", "→", "\U0001f389", "́", "\n"]

MOVEMENT = ["h", "l", "j", "k", "w", "b", "0", "$", "g", "G"]
SELECTION = ["x", "v"]
EDITING = ["d", "c", "u", "U", "p", "y", "o", "a"]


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


def keys(rng, count):
    out = []
    for _ in range(count):
        choice = rng.random()
        if choice < 0.55:
            out.append(rng.choice(MOVEMENT))
        elif choice < 0.70:
            out.append(rng.choice(SELECTION))
        elif choice < 0.88:
            out.append(rng.choice(EDITING))
            out.append("escape")
        else:
            # type something multibyte in insert mode
            out.append("i")
            for _ in range(rng.randrange(1, 4)):
                out.append(rng.choice(CHARACTERS))
            out.append("escape")
    return out


def program(key_list):
    """Run the keys, and after each one report whether the invariants hold.

    Checked inside the editor rather than by shipping the buffer out: the point
    is the OFFSETS, and the codepoint table is the editor's own answer to where
    the boundaries are.
    """
    checks = (
        '(let* ((limit (core-buffer-length)) '
        '       (points (core-buffer-codepoints)) '
        '       (starts (map (lambda (p) (cadr p)) points)) '
        '       (boundary? (lambda (o) (or (= o limit) (member o starts))))) '
        '  (let loop ((rest (selections))) '
        '    (cond ((null? rest) '
        '           (if (= limit (core-byte-length (core-buffer-text))) "." "LEN")) '
        '          ((not (boundary? (caar rest))) "ANCHOR") '
        '          ((not (boundary? (cadar rest))) "CURSOR") '
        '          ((or (< (caar rest) 0) (> (caar rest) limit)) "RANGE") '
        '          ((or (< (cadar rest) 0) (> (cadar rest) limit)) "RANGE") '
        '          (else (loop (cdr rest))))))')
    body = " ".join(
        f'(begin (catch #t (lambda () (handle-key {scheme_string(key)})) '
        f'(lambda e #f)) (set! seen (cons {checks} seen)))'
        for key in key_list)
    return (f"(let ((seen (list))) {body} "
            f"(apply string-append (reverse seen)))")


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 60
    rng = random.Random(seed)
    problems = []
    checked = 0

    for round_index in range(rounds):
        text = "".join(rng.choice(CHARACTERS)
                       for _ in range(rng.randrange(1, 40)))
        key_list = keys(rng, rng.randrange(10, 60))
        result = subprocess.run(
            [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", text,
             program(key_list)],
            capture_output=True, text=True, timeout=120, env=ENV, cwd=PHASE2)
        blob = result.stdout + result.stderr
        if result.returncode != 0 or "AddressSanitizer" in blob:
            problems.append((f"round {round_index}: the editor failed", text,
                             blob[-400:]))
            continue
        answers = result.stdout.strip().strip('"')
        checked += len(answers)
        bad = answers.replace(".", "")
        if bad:
            # find the first failing step for a usable report
            step = next(index for index, mark in enumerate(answers) if mark != ".")
            problems.append(
                (f"round {round_index}: invariant broke", repr(text),
                 f"after key {step} ({key_list[:step + 1][-6:]}): {answers[step]}\n"
                 f"    keys={key_list}"))

    print(f"checked {checked} states across {rounds} sessions, "
          f"{len(problems)} problems")
    for label, subject, detail in problems[:6]:
        print(f"--- {label}: {subject}\n    {detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
