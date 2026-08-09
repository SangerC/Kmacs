#!/usr/bin/env python3
"""The regex engine, against the one in the Python standard library.

Search and replace is the most-used thing in an editor after typing, so a
matcher that is subtly wrong is a matcher that quietly edits the wrong bytes.
This one is hand-written in Scheme, which is the right call for the boundary
rule and exactly the sort of code that benefits from a second opinion.

Only the intersection of the two syntaxes is generated, and only patterns whose
semantics genuinely agree: this engine matches BYTES (s7 strings are byte
strings), so the reference runs on bytes too, and `.` means "any byte but
newline" on both sides.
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


def scheme_string(text):
    out = ['"']
    for byte in text.encode():
        if 0x20 <= byte < 0x7F and byte not in (0x22, 0x5C):
            out.append(chr(byte))
        elif byte == 0x0A:
            out.append("\\n")
        elif byte == 0x09:
            out.append("\\t")
        else:
            out.append(f"\\x{byte:02x};")
    out.append('"')
    return "".join(out)


ATOMS = [
    "a", "b", "c", "x", ".", "\\d", "\\w", "\\s", "\\D", "\\W", "\\S",
    "[ab]", "[^ab]", "[a-c]", "[^a-c]", "[abx]", "\\.", "\\*",
]
QUANTIFIERS = ["", "", "", "*", "+", "?", "*?", "+?", "??",
               "{2}", "{1,2}", "{0,3}", "{2,}"]


def pattern(rng, depth=0):
    """A random pattern in the shared subset of both syntaxes."""
    pieces = []
    for _ in range(rng.randrange(1, 4)):
        if depth < 2 and rng.random() < 0.18:
            inner = "|".join(pattern(rng, depth + 1)
                             for _ in range(rng.randrange(1, 3)))
            piece = f"({inner})"
        else:
            piece = rng.choice(ATOMS)
        pieces.append(piece + rng.choice(QUANTIFIERS))
    body = "".join(pieces)
    if depth == 0:
        if rng.random() < 0.12:
            body = "^" + body
        if rng.random() < 0.12:
            body = body + "$"
    return body


def subject(rng):
    return "".join(rng.choice("aabbccxy .\t\n123_") for _ in range(rng.randrange(0, 25)))


def reference(pattern_text, text):
    """Python's answer, on bytes, with the same non-overlapping walk.

    `finditer` skips an empty match adjacent to a previous non-empty one in a
    way that differs between versions, so the walk is explicit: match at a
    position, and advance by one when the match was empty.
    """
    try:
        compiled = re.compile(pattern_text.encode(), re.MULTILINE)
    except re.error:
        return None
    data = text.encode()
    out = []
    at = 0
    while at <= len(data):
        found = compiled.search(data, at)
        if not found:
            break
        start, end = found.span()
        out.append((start, end))
        at = end + 1 if end == start else end
    return out


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 400
    rng = random.Random(seed)

    cases = []
    while len(cases) < rounds:
        pattern_text = pattern(rng)
        text = subject(rng)
        expected = reference(pattern_text, text)
        if expected is None:
            continue
        cases.append((pattern_text, text, expected))

    # one batch per run of the editor, so this is minutes not hours
    problems = []
    checked = 0
    size = 40
    for start in range(0, len(cases), size):
        chunk = cases[start:start + size]
        # Formatted into a string by the editor rather than returned as a
        # list: s7's writer truncates a long one with an ellipsis, which
        # silently turns a comparison into a comparison of prefixes.
        body = " ".join(
            f'(set! seen (cons (catch #t (lambda () '
            f'(rx--render (regex-matches {scheme_string(pattern_text)} '
            f'{scheme_string(text)}))) '
            f'(lambda e "ERROR")) seen))'
            for pattern_text, text, _ in chunk)
        expression = (
            '(let ((seen (list)) '
            ' (rx--render (lambda (spans) '
            '   (apply string-append (map (lambda (s) '
            '     (string-append (number->string (car s)) "," '
            '                    (number->string (cadr s)) ";")) spans))))) '
            f'{body} (apply string-append (map (lambda (s) (string-append s "|")) '
            '(reverse seen))))')
        result = subprocess.run(
            [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", "x", expression],
            capture_output=True, text=True, timeout=180, env=ENV, cwd=PHASE2)
        blob = result.stdout + result.stderr
        if result.returncode != 0 or "AddressSanitizer" in blob:
            problems.append(("the batch failed", "", blob[-400:]))
            continue
        answers = parse_answers(result.stdout.strip())

        if len(answers) != len(chunk):
            problems.append(("wrong number of answers",
                             f"{len(answers)} for {len(chunk)}", result.stdout[:200]))
            continue
        for (pattern_text, text, expected), actual in zip(chunk, answers):
            checked += 1
            if actual is None:
                problems.append(("the engine raised", pattern_text, repr(text)))
            elif actual != expected:
                problems.append(("disagreed with the reference", pattern_text,
                                 f"text={text!r}\n    python={expected}\n"
                                 f"    kmacs ={actual}"))
    print(f"checked {checked} patterns, {len(problems)} problems")
    for label, subject_text, detail in problems[:10]:
        print(f"--- {label}: /{subject_text}/\n    {detail}\n")
    return 1 if problems else 0


def parse_answers(raw):
    """One case per `|`, one span per `start,end;`."""
    assert raw.startswith('"') and raw.endswith('"'), raw[:120]
    answers = []
    for item in raw[1:-1].split("|")[:-1]:
        if item == "ERROR":
            answers.append(None)
            continue
        spans = []
        for pair in item.split(";"):
            if not pair:
                continue
            start, end = pair.split(",")
            spans.append((int(start), int(end)))
        answers.append(spans)
    return answers


if __name__ == "__main__":
    raise SystemExit(main())
