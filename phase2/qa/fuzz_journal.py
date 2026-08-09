#!/usr/bin/env python3
"""Crash recovery, which only matters when it is exactly right.

Three questions, and the third is the one nobody asks.

Does replaying a journal reproduce the buffer byte for byte? Does a journal cut
off mid-write -- which is what a journal from a real crash IS -- survive being
replayed at all? And does it recover to a state the session was ACTUALLY in,
rather than to a buffer that is subtly wrong and looks fine?

Offsets are clamped at run time against the live length rather than tracked
here, so undo and redo can be in the mix without the generator drifting out of
range.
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

ALPHABET = "abcdefgh\n"
FRAME = "\\x1e;"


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
    """Undo s7's own string writing, which is not JSON and not a Python literal."""
    body = raw.strip()
    assert body.startswith(b'"') and body.endswith(b'"'), body[:80]

    def replace(match):
        if match.group(1) is not None:
            return bytes([int(match.group(1), 16) & 0xFF])
        return {b"n": b"\n", b"t": b"\t", b"r": b"\r",
                b"\\": b"\\", b'"': b'"'}.get(match.group(2), match.group(2))

    return re.sub(rb"\\x([0-9a-fA-F]+);|\\(.)", replace, body[1:-1])


def framed(blob):
    """Length-framed texts, so a newline in the buffer is not a delimiter."""
    out, at = [], 0
    while at < len(blob):
        colon = blob.index(b":", at)
        size = int(blob[at:colon])
        out.append(blob[colon + 1:colon + 1 + size])
        at = colon + 1 + size + 1
    return out


def session_calls(rng, steps):
    """Random edits whose offsets are resolved against the LIVE length."""
    calls = []
    for _ in range(steps):
        choice = rng.random()
        if choice < 0.75:
            start, span = rng.randrange(0, 40), rng.randrange(0, 6)
            insert = "".join(rng.choice(ALPHABET)
                             for _ in range(rng.choice([0, 1, 2, 4])))
            calls.append(
                f'(let* ((n (core-buffer-length)) (s (min {start} n)) '
                f'(e (min (+ s {span}) n))) '
                f'(core-apply-transaction "m" (core-buffer-version) '
                f'(list (list s e {scheme_string(insert)}))))')
        elif choice < 0.88:
            calls.append('(catch #t (lambda () (core-undo "m")) (lambda e #f))')
        else:
            calls.append('(catch #t (lambda () (core-redo "m")) (lambda e #f))')
    return calls


def record(calls):
    """Scheme that runs the calls and reports the text after each one."""
    body = " ".join(f"(begin {call} (set! seen (cons (core-buffer-text) seen)))"
                    for call in calls)
    return (f"(let ((seen (list))) {body} (apply string-append "
            f"(map (lambda (t) (string-append (number->string (core-byte-length t)) "
            f"\":\" t \"{FRAME}\")) (reverse seen))))")


def recover(path, timeout=60):
    return evaluate("", f'(begin (core-journal-recover {scheme_string(path)} "rec") '
                        f'(core-buffer-text))', timeout=timeout)


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 20
    rng = random.Random(seed)
    problems = []
    directory = tempfile.mkdtemp()
    sessions = []

    exact = 0
    for round_index in range(rounds):
        initial = "".join(rng.choice(ALPHABET) for _ in range(rng.randrange(1, 40)))
        calls = session_calls(rng, rng.randrange(3, 25))
        path = f"{directory}/journal-{round_index}.bin"
        live = evaluate(initial,
                        f'(begin (core-journal-enable {scheme_string(path)}) '
                        f'{record(calls)})')
        if live.returncode != 0:
            problems.append(("the journalled session itself failed", initial,
                             (live.stdout + live.stderr)[-400:].decode(errors="replace")))
            continue
        states = framed(unescape(live.stdout))
        replay = recover(path)
        if replay.returncode != 0:
            problems.append(("recovery failed on a healthy journal", initial,
                             (replay.stdout + replay.stderr)[-400:].decode(errors="replace")))
            continue
        if unescape(replay.stdout) != states[-1]:
            problems.append(("recovery did not reproduce the buffer", initial,
                             f"live={states[-1][:120]!r}\n"
                             f"    replayed={unescape(replay.stdout)[:120]!r}"))
            continue
        exact += 1
        sessions.append((path, initial.encode(), states))

    # --- a journal cut off mid-write -----------------------------------------
    # What a journal from a real crash looks like. Recovery must produce a state
    # the session was ACTUALLY in -- the baseline or one of the recorded ones --
    # or refuse. A buffer that is neither is silent corruption of the file the
    # user is trying to get back.
    truncations = 0
    wrong_prefix = 0
    for path, initial, states in sessions[:12]:
        whole = open(path, "rb").read()
        legitimate = {initial, *states}
        for fraction in (0.05, 0.2, 0.4, 0.6, 0.8, 0.95, 0.999):
            cut = int(len(whole) * fraction)
            damaged = f"{directory}/cut.bin"
            open(damaged, "wb").write(whole[:cut])
            truncations += 1
            try:
                result = recover(damaged)
            except subprocess.TimeoutExpired:
                problems.append(("HANG on a truncated journal", path, str(cut)))
                continue
            blob = result.stdout + result.stderr
            if result.returncode < 0 or result.returncode == 86 or \
                    b"AddressSanitizer" in blob or b"runtime error" in blob:
                problems.append(("crash on a truncated journal", f"{path} at {cut}",
                                 blob[-500:].decode(errors="replace")))
                continue
            # A refusal is a fine answer, and the batch host reports one by
            # printing the error symbol rather than a string.
            if result.returncode != 0 or not result.stdout.strip().startswith(b'"'):
                continue
            text = unescape(result.stdout)
            if text not in legitimate:
                wrong_prefix += 1
                if wrong_prefix <= 3:
                    problems.append(
                        ("a truncated journal recovered to a state the session "
                         "was never in", f"{path} cut at {cut}/{len(whole)}",
                         f"got={text[:120]!r}"))

    # --- flipped bytes --------------------------------------------------------
    corruptions = 0
    for path, _initial, _states in sessions[:12]:
        whole = bytearray(open(path, "rb").read())
        for _ in range(8):
            damaged_bytes = bytearray(whole)
            for _ in range(rng.randrange(1, 5)):
                if damaged_bytes:
                    damaged_bytes[rng.randrange(len(damaged_bytes))] = rng.randrange(256)
            damaged = f"{directory}/bad.bin"
            open(damaged, "wb").write(damaged_bytes)
            corruptions += 1
            try:
                result = recover(damaged)
            except subprocess.TimeoutExpired:
                problems.append(("HANG on a corrupted journal", path, ""))
                continue
            blob = result.stdout + result.stderr
            if result.returncode < 0 or result.returncode == 86 or \
                    b"AddressSanitizer" in blob or b"runtime error" in blob:
                problems.append(("crash on a corrupted journal", path,
                                 blob[-600:].decode(errors="replace")))

    # --- hostile headers ------------------------------------------------------
    hostile = {
        "empty": b"",
        "magic only": b"KMACSJ1\n",
        "wrong magic": b"KMACSXX\n" + b"S" + b"\x00" * 8,
        "huge baseline length": b"KMACSJ1\nS" + (2**63).to_bytes(8, "big"),
        "huge edit count": b"KMACSJ1\nS" + (0).to_bytes(8, "big") + b"T"
                           + (1).to_bytes(8, "big") + (0).to_bytes(8, "big")
                           + (0).to_bytes(8, "big") + (2**40).to_bytes(8, "big"),
        "record byte only": b"KMACSJ1\nS" + (0).to_bytes(8, "big") + b"T",
        "nul flood": b"\x00" * 512,
        "text is the journal": b"hello, this is not a journal at all\n" * 20,
    }
    for label, blob in hostile.items():
        damaged = f"{directory}/hostile.bin"
        open(damaged, "wb").write(blob)
        try:
            result = recover(damaged, timeout=30)
        except subprocess.TimeoutExpired:
            problems.append(("HANG on a hostile journal", label, ""))
            continue
        output = result.stdout + result.stderr
        if result.returncode < 0 or result.returncode == 86 or \
                b"AddressSanitizer" in output or b"runtime error" in output:
            problems.append(("crash on a hostile journal", label,
                             output[-600:].decode(errors="replace")))

    print(f"replayed {exact}/{rounds} sessions exactly; "
          f"{truncations} truncations ({wrong_prefix} to a state that never "
          f"existed), {corruptions} corruptions, {len(hostile)} hostile headers")
    print(f"{len(problems)} problems")
    for label, subject, detail in problems:
        print(f"--- {label}: {subject}\n    {detail}\n")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
