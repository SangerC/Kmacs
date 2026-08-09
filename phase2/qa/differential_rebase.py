#!/usr/bin/env python3
"""Rebase, checked by the only property that actually matters.

`core-rebase-transaction` takes edits computed against an OLD version and
forwards them through everything committed since -- the mechanism that lets a
slow agent's edit land without clobbering what a human typed meanwhile. It is
the most arithmetic-heavy path in the file, and a bug in it is silent: the edit
lands, just in the wrong place.

The property: an edit that does not overlap anything committed since must
rewrite THE SAME TEXT it was computed to rewrite. So the model works in terms
of a marked region -- put a unique sentinel in the old text, apply intervening
edits that avoid it, rebase an edit onto the sentinel's old offsets, and check
the sentinel is what got replaced.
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


def evaluate(initial, expression, timeout=60):
    return subprocess.run([f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm",
                           initial, expression],
                          capture_output=True, timeout=timeout, env=ENV, cwd=PHASE2)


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


def unescape(raw):
    body = raw.strip()
    if not (body.startswith(b'"') and body.endswith(b'"')):
        return None

    def replace(match):
        if match.group(1) is not None:
            return bytes([int(match.group(1), 16) & 0xFF])
        return {b"n": b"\n", b"t": b"\t", b"r": b"\r",
                b"\\": b"\\", b'"': b'"'}.get(match.group(2), match.group(2))

    return re.sub(rb"\\x([0-9a-fA-F]+);|\\(.)", replace, body[1:-1])


def apply_edits(text, edits):
    for start, end, insert in sorted(edits, key=lambda e: e[0], reverse=True):
        text = text[:start] + insert + text[end:]
    return text


def case(rng):
    """A base text with a marked region, plus edits that avoid the mark."""
    filler = "abcdefgh"
    left = "".join(rng.choice(filler) for _ in range(rng.randrange(0, 25)))
    mark = "MARK" + str(rng.randrange(10, 99))
    right = "".join(rng.choice(filler) for _ in range(rng.randrange(0, 25)))
    base = left + mark + right
    mark_start, mark_end = len(left), len(left) + len(mark)

    # Intervening edits, strictly outside the mark and STRICTLY SEPARATED from
    # each other -- a gap of at least one byte. Touching edits, and two edits
    # sharing an offset, are legal for the editor but ambiguous for a model
    # that has to pick an order to apply them in; generating them tests the
    # model's tie-breaking rather than the editor's arithmetic.
    def carve(low, high, budget):
        """Disjoint, gapped (start, end) pairs inside [low, high)."""
        out = []
        at = low
        while at < high and len(out) < budget:
            if rng.random() < 0.4:
                at += 1
                continue
            start = at
            end = min(high, start + rng.randrange(0, 4))
            out.append((start, end))
            at = end + 1                # the gap that removes the ambiguity
        return out

    spans = []
    if mark_start > 0:
        spans += carve(0, mark_start, 2)
    if len(base) > mark_end:
        spans += carve(mark_end, len(base), 2)
    intervening = [(start, end,
                    "".join(rng.choice("XYZ")
                            for _ in range(rng.choice([0, 1, 3, 6]))))
                   for start, end in spans]
    if not intervening:
        return None
    return base, mark, mark_start, mark_end, intervening


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 200
    rng = random.Random(seed)
    problems = []
    checked = 0
    batch = []

    for _ in range(rounds):
        built = case(rng)
        if not built:
            continue
        base, mark, mark_start, mark_end, intervening = built
        replacement = "<>"
        # the intervening edits go in one transaction, then the stale edit --
        # computed against `base` -- is rebased through it
        rendered = " ".join(f"(list {s} {e} {scheme_string(t)})"
                            for s, e, t in intervening)
        expression = (
            f'(begin (core-apply-transaction "human" 0 (list {rendered})) '
            f'(core-rebase-transaction "agent" 0 '
            f'(list (list {mark_start} {mark_end} {scheme_string(replacement)}))) '
            f'(core-buffer-text))')
        expected = apply_edits(apply_edits(base, intervening),
                              [])  # placeholder; computed below
        # the model: apply the intervening edits to base, then replace the mark
        # WHEREVER IT NOW IS -- which is what "the same text" means
        after = apply_edits(base, intervening)
        assert after.count(mark) == 1, (base, intervening, after)
        expected = after.replace(mark, replacement)
        batch.append((base, expression, expected, intervening, mark))

    for base, expression, expected, intervening, mark in batch:
        result = evaluate(base, expression)
        blob = result.stdout + result.stderr
        if result.returncode < 0 or result.returncode == 86 or \
                b"AddressSanitizer" in blob or b"runtime error" in blob:
            problems.append(("crash", base, blob[-400:].decode(errors="replace")))
            continue
        text = unescape(result.stdout)
        if text is None:
            problems.append(("rebase refused a non-conflicting edit", base,
                             result.stdout.strip()[:200].decode(errors="replace")))
            continue
        checked += 1
        if text != expected.encode():
            problems.append(("rebase moved the edit", base,
                             f"intervening={intervening}\n"
                             f"    mark={mark}\n"
                             f"    expected={expected!r}\n"
                             f"    actual  ={text.decode(errors='replace')!r}"))

    print(f"checked {checked} rebases, {len(problems)} problems")
    for label, subject, detail in problems[:8]:
        print(f"--- {label}: base={subject!r}\n    {detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
