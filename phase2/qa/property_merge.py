#!/usr/bin/env python3
"""Three-way merge, against GNU diff3 and against its own invariants.

`merge-disk-buffer` runs when a file changed on disk under a buffer that has
unsaved edits -- the moment where a wrong answer costs somebody real work, and
does it quietly.

The self-checks are the easy half:

  IDENTITY    only one side changed -> the answer IS that side, exactly
  NO CHANGE   neither changed -> the base
  SYMMETRY    swapping the sides gives the same conflict count
  MARKED      a counted conflict is a marked one

GNU diff3 is used as an oracle, but only where it IS one. Merge is not a
function with a single right answer at the boundaries: two correct
implementations legitimately differ on where a conflict begins, and diff3
conflicts on adjacent independent changes that this one merges. So the
comparison is confined to the case where both call the merge clean -- there the
answer is not a judgement call and the texts must be identical.
"""
import os
import random
import re
import subprocess
import sys
import tempfile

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
        else:
            out.append(f"\\x{byte:02x};")
    out.append('"')
    return "".join(out)


def unescape(raw):
    def replace(match):
        if match.group(1) is not None:
            return bytes([int(match.group(1), 16) & 0xFF])
        return {b"n": b"\n", b"t": b"\t", b"r": b"\r",
                b"\\": b"\\", b'"': b'"'}.get(match.group(2), match.group(2))

    return re.sub(rb"\\x([0-9a-fA-F]+);|\\(.)", replace, raw)


def merge(base, mine, theirs):
    expression = (f"(let ((r (merge-diff3 {scheme_string(base)} "
                  f"{scheme_string(mine)} {scheme_string(theirs)}))) "
                  f'(string-append (number->string (cdr r)) "\\x1e;" (car r)))')
    result = subprocess.run(
        [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", "x", expression],
        capture_output=True, timeout=60, env=ENV, cwd=PHASE2)
    blob = result.stdout + result.stderr
    if result.returncode != 0 or b"AddressSanitizer" in blob:
        return None, blob[-300:].decode(errors="replace")
    body = result.stdout.strip()
    if not (body.startswith(b'"') and body.endswith(b'"')):
        return None, body[:200].decode(errors="replace")
    count, _, text = unescape(body[1:-1]).partition(b"\x1e")
    return (int(count), text.decode(errors="replace")), None


def reference(directory, base, mine, theirs):
    """GNU diff3's answer: (conflicted?, merged text with markers)."""
    for name, content in (("base", base), ("mine", mine), ("theirs", theirs)):
        open(f"{directory}/{name}", "w").write(content)
    result = subprocess.run(
        ["diff3", "-m", f"{directory}/mine", f"{directory}/base",
         f"{directory}/theirs"],
        capture_output=True, text=True, timeout=60)
    if result.returncode > 1:
        return None
    return result.returncode == 1, result.stdout


def resolve(merged, side, markers):
    """Take one side at every conflict; `markers` is (ours, base, sep, theirs)."""
    ours_marker, base_marker, separator, theirs_marker = markers
    out, state = [], "plain"
    for line in merged.split("\n")[:-1]:
        if line.startswith(ours_marker):
            state = "ours"
        elif base_marker and line.startswith(base_marker):
            state = "base"
        elif line == separator:
            state = "theirs"
        elif line.startswith(theirs_marker):
            state = "plain"
        elif state in ("plain", side):
            out.append(line)
    return "".join(line + "\n" for line in out)


KMACS_MARKERS = ("<<<<<<< buffer", None, "=======", ">>>>>>> disk")
DIFF3_MARKERS = ("<<<<<<<", "|||||||", "=======", ">>>>>>>")


def variant(rng, base_lines):
    out = []
    for line in base_lines:
        roll = rng.random()
        if roll < 0.70:
            out.append(line)
        elif roll < 0.85:
            out.append(line.upper() + "!")
        elif roll < 0.95:
            pass
        else:
            out.append(line)
            out.append("added-" + str(rng.randrange(100)))
    return out


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 50
    rng = random.Random(seed)
    directory = tempfile.mkdtemp()
    problems = []
    checked = conflicted = compared = 0

    for _ in range(rounds):
        base_lines = [f"line{index}" for index in range(rng.randrange(1, 12))]
        base = "".join(line + "\n" for line in base_lines)
        mine = "".join(line + "\n" for line in variant(rng, base_lines))
        theirs = "".join(line + "\n" for line in variant(rng, base_lines))

        for label, ours, disk in (("only the buffer changed", mine, base),
                                  ("only the disk changed", base, theirs),
                                  ("neither side changed", base, base)):
            answer, failure = merge(base, ours, disk)
            checked += 1
            expected = ours if disk == base else disk
            if failure:
                problems.append((label, repr(base), failure))
            elif answer[0] != 0 or answer[1] != expected:
                problems.append((label, repr(base),
                                 f"conflicts={answer[0]}\n"
                                 f"    expected={expected!r}\n"
                                 f"    got     ={answer[1]!r}"))

        answer, failure = merge(base, mine, theirs)
        swapped, failure_two = merge(base, theirs, mine)
        checked += 1
        if failure or failure_two:
            problems.append(("both sides", repr(base), failure or failure_two))
            continue
        count, text = answer
        if count:
            conflicted += 1
        if count != swapped[0]:
            problems.append(("swapping the sides changed the conflict count",
                             repr(base), f"{count} vs {swapped[0]}\n"
                             f"    mine={mine!r}\n    theirs={theirs!r}"))
        if count and not all(marker in text
                             for marker in ("<<<<<<< buffer", "=======",
                                            ">>>>>>> disk")):
            problems.append(("a counted conflict was not marked", repr(base),
                             f"got={text!r}"))
            continue

        # --- no invention, conflict blocks included -------------------------
        sources = set(base.splitlines()) | set(mine.splitlines()) \
            | set(theirs.splitlines())
        invented = [line for line in text.splitlines()
                    if line not in sources
                    and not line.startswith(("<<<<<<<", "=======", ">>>>>>>"))]
        if invented:
            problems.append(("the merge invented lines", repr(base),
                             f"{invented}\n    got={text!r}"))

        # --- against GNU diff3, only where it is a sound oracle --------------
        # Merge is not a function with one right answer at the boundaries: two
        # correct implementations legitimately differ on where a conflict
        # begins, and diff3 conflicts on ADJACENT independent changes that this
        # one merges. So the comparison is confined to the case where both say
        # the merge is clean -- there, the answer is not a judgement call.
        answer_reference = reference(directory, base, mine, theirs)
        if answer_reference is None:
            continue
        their_conflict, their_text = answer_reference
        if count or their_conflict:
            continue
        compared += 1
        if text != their_text:
            problems.append(("a clean merge disagreed with diff3", repr(base),
                             f"mine={mine!r}\n    theirs={theirs!r}\n"
                             f"    kmacs={text!r}\n    diff3={their_text!r}"))

    print(f"checked {checked} merges ({conflicted} conflicted, "
          f"{compared} clean merges vs diff3), {len(problems)} problems")
    shown = {}
    for label, subject, detail in problems:
        shown.setdefault(label, 0)
        if shown[label] >= 2:
            continue
        shown[label] += 1
        print(f"--- {label}\n    base={subject}\n    {detail}")
    if problems:
        print("\ncounts:", {label: sum(1 for p in problems if p[0] == label)
                            for label in shown})
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
