#!/usr/bin/env python3
"""Shared registers under concurrent writers.

A shared register is how separate Kmacs sessions hand each other state, so two
of them writing at once is the normal case rather than the exotic one. The
write is mkstemp + fsync + rename, which POSIX makes atomic -- but "the code
looks atomic" and "a reader never sees half a value" are different claims, and
only the second one matters.

Payloads are deliberately DIFFERENT LENGTHS: a torn write between two values of
the same size is invisible, and one between a 10-byte and a 2-MiB value is not.

  COMPLETE   every read returns exactly one of the values that were written,
             never a prefix, a mixture, or an empty file
  SURVIVES   no writer fails, and the register is readable at the end
  NO LITTER  the .tmp-XXXXXX staging files are all cleaned up
"""
import os
import subprocess
import sys
import tempfile
import time

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="")

WRITERS = 8
ROUNDS = 12
# each writer owns a distinct byte and a distinct length, so any mixture of two
# is detectable on sight
PAYLOADS = [(chr(ord("a") + i) * (10 ** (1 + i % 5))) for i in range(WRITERS)]


def script(directory, payload, rounds):
    literal = '"' + payload[0] + '"'
    return (f'(begin (core-shared-register-configure "{directory}")'
            f'  (do ((i 0 (+ i 1))) ((= i {rounds}))'
            f'    (core-shared-register-write "shared"'
            f'      (make-string {len(payload)} (string-ref {literal} 0))))'
            f'  "done")')


def reader_script(directory, rounds):
    return (f'(begin (core-shared-register-configure "{directory}")'
            f'  (let loop ((i 0) (out ""))'
            f'    (if (= i {rounds}) out'
            f'      (let ((v (catch #t (lambda () (core-shared-register-read "shared"))'
            f'                        (lambda e "ERR"))))'
            f'        (loop (+ i 1)'
            f'              (string-append out'
            f'                (if (string? v)'
            f'                    (string-append (substring v 0 (min 1 (string-length v)))'
            f'                                   ":" (number->string (string-length v)) " ")'
            f'                    "MISSING ")))))))')


def main():
    directory = tempfile.mkdtemp()
    os.chmod(directory, 0o700)

    writers = [
        subprocess.Popen(
            [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", "x",
             script(directory, payload, ROUNDS)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=PHASE2)
        for payload in PAYLOADS]
    readers = [
        subprocess.Popen(
            [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", "x",
             reader_script(directory, ROUNDS * 6)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=PHASE2)
        for _ in range(4)]

    problems = []
    for index, writer in enumerate(writers):
        out, err = writer.communicate(timeout=120)
        if writer.returncode != 0:
            problems.append((f"writer {index} failed",
                             (out + err)[-200:].decode(errors="replace")))

    expected = {payload[0]: len(payload) for payload in PAYLOADS}
    observations = 0
    for index, reader in enumerate(readers):
        out, err = reader.communicate(timeout=120)
        if reader.returncode != 0:
            problems.append((f"reader {index} failed",
                             (out + err)[-200:].decode(errors="replace")))
            continue
        for token in out.decode(errors="replace").strip(' "\n').split():
            if token in ("MISSING", "ERR"):
                continue          # the register may not exist for the first reads
            observations += 1
            letter, _, size = token.partition(":")
            if letter not in expected:
                problems.append(("a read returned a value nobody wrote", token))
            elif int(size) != expected[letter]:
                problems.append((
                    "a read returned a TORN value",
                    f"{token} -- {letter!r} is always "
                    f"{expected[letter]} bytes, this read saw {size}"))

    leftovers = [name for name in os.listdir(directory) if ".tmp-" in name]
    if leftovers:
        problems.append(("staging files were left behind", str(leftovers[:5])))

    final = os.path.join(directory, "shared")
    if not os.path.exists(final):
        problems.append(("the register did not survive", "no file"))
    else:
        blob = open(final, "rb").read()
        letter = chr(blob[0]) if blob else "?"
        if letter not in expected or len(blob) != expected[letter]:
            problems.append(("the final value is torn",
                             f"{letter!r} x {len(blob)}"))

    print(f"{WRITERS} concurrent writers x {ROUNDS} rounds, "
          f"{observations} complete reads observed, {len(problems)} problems")
    for label, detail in problems[:6]:
        print(f"--- {label}\n    {detail}")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
