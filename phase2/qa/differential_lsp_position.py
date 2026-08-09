#!/usr/bin/env python3
"""LSP (line, character) <-> byte offset, against Python as the reference.

This is the same class as the selection-boundary bug: an offset that has
stopped making sense looks exactly like one that still does. An LSP server
speaks (line, character) with `character` counted in utf-16 code units by
default; the buffer is flat bytes. Get the conversion wrong by one and a
rename lands one byte off -- inside a multibyte character, or one word over --
and the edit is applied, saved, and silent.

Python is a sound oracle here, unlike diff3 for merge: the conversion IS a
function with one right answer. `.encode("utf-16-le")` counts code units the
way the spec defines them, astral characters included.

Three questions:

  FORWARD   byte -> position agrees with Python, for EVERY offset in the text
  BACKWARD  position -> byte agrees with Python, for every (line, character)
  ROUND     a character-boundary offset survives byte -> position -> byte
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

# Deliberately the awkward ones: 1-, 2-, 3- and 4-byte sequences, a combining
# mark, a zero-width joiner sequence, and CR (LSP's other line terminator).
FRAGMENTS = [
    "a", "bc", "", "x", "é", "ß", "你", "好", "\U0001f389", "\U0001f1fa\U0001f1f8",
    "é", "→", "\t", " ", "Дом", "\U00010348", "ab\U0001f600cd", "\r",
]


def scheme_string(text):
    out = ['"']
    for byte in text.encode():
        if 0x20 <= byte < 0x7F and byte not in (0x22, 0x5C):
            out.append(chr(byte))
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


def evaluate(expression):
    result = subprocess.run(
        [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", "x", expression],
        capture_output=True, timeout=120, env=ENV, cwd=PHASE2)
    blob = result.stdout + result.stderr
    if result.returncode != 0 or b"AddressSanitizer" in blob:
        return None, blob[-400:].decode(errors="replace")
    body = result.stdout.strip()
    if not (body.startswith(b'"') and body.endswith(b'"')):
        return None, body[:300].decode(errors="replace")
    return unescape(body[1:-1]).decode(errors="replace"), None


# --- the reference ---------------------------------------------------------

def line_table(encoded):
    """(line start offsets, one per line including a trailing empty one)."""
    starts = [0]
    for index, byte in enumerate(encoded):
        if byte == 0x0A:
            starts.append(index + 1)
    return starts


def character_start(encoded, offset):
    """Snap back to the start of the character containing `offset`."""
    at = max(0, min(offset, len(encoded)))
    steps = 0
    while 0 < at < len(encoded) and steps < 3 and 0x80 <= encoded[at] < 0xC0:
        at -= 1
        steps += 1
    return at


def reference_position(encoded, offset, encoding):
    offset = character_start(encoded, offset)
    starts = line_table(encoded)
    line = max(index for index, start in enumerate(starts) if start <= offset)
    start = starts[line]
    if encoding == "utf-8":
        return line, offset - start
    chunk = encoded[start:offset].decode("utf-8", "replace")
    return line, len(chunk.encode("utf-16-le")) // 2


def reference_byte(encoded, line, character, encoding):
    starts = line_table(encoded)
    start = starts[line] if line < len(starts) else len(encoded)
    end = encoded.find(b"\n", start)
    end = len(encoded) if end < 0 else end
    if encoding == "utf-8":
        return character_start(encoded, min(start + max(0, character), end))
    # Walk whole characters. A `character` landing inside a surrogate pair
    # stops BEFORE that character -- the spec leaves the case
    # implementation-defined, and snapping down is what the rest of the editor
    # does with an offset that is not a boundary.
    at, seen = start, 0
    while at < end:
        length = 1 if encoded[at] < 0x80 else \
            2 if encoded[at] < 0xE0 else 3 if encoded[at] < 0xF0 else 4
        step = 2 if length == 4 else 1
        if seen + step > character:
            break
        at += length
        seen += step
    return character_start(encoded, min(at, end))


# --- the harness -----------------------------------------------------------

FORWARD = """
(let* ((text {text}) (n (string-length text)))
  (let loop ((i 0) (parts '()))
    (if (> i n)
        (apply string-append (reverse parts))
        (let ((a (lsp-position-of-byte text i "utf-8"))
              (b (lsp-position-of-byte text i "utf-16")))
          (loop (+ i 1)
                (cons (string-append
                        (number->string (car a)) "," (number->string (cadr a))
                        "," (number->string (car b)) ","
                        (number->string (cadr b)) ";")
                      parts))))))
"""

BACKWARD = """
(let* ((text {text}))
  (let outer ((line 0) (parts '()))
    (if (> line {lines})
        (apply string-append (reverse parts))
        (let inner ((character 0) (parts parts))
          (if (> character {columns})
              (outer (+ line 1) parts)
              (inner (+ character 1)
                     (cons (string-append
                             (number->string
                               (lsp-byte-of-position text line character "utf-8"))
                             ","
                             (number->string
                               (lsp-byte-of-position text line character "utf-16"))
                             ";")
                           parts)))))))
"""


def sample(rng):
    lines = []
    for _ in range(rng.randrange(1, 5)):
        lines.append("".join(rng.choice(FRAGMENTS)
                             for _ in range(rng.randrange(0, 6))))
    text = "\n".join(lines)
    return text + "\n" if rng.random() < 0.4 else text


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 30
    rng = random.Random(seed)
    problems = []
    checked = 0

    for _ in range(rounds):
        text = sample(rng)
        encoded = text.encode()
        literal = scheme_string(text)

        # --- forward: every byte offset, one past the end included ----------
        answer, failure = evaluate(FORWARD.format(text=literal))
        if failure:
            problems.append(("byte -> position raised", repr(text), failure))
        else:
            starts = {len(text[:index].encode())
                      for index in range(len(text) + 1)}
            fields = [row for row in answer.split(";") if row]
            for offset, row in enumerate(fields):
                line8, column8, line16, column16 = (int(v)
                                                    for v in row.split(","))
                checked += 2
                # An offset in the middle of a character is not a position any
                # encoding defines, so it is reported apart -- what matters
                # there is which way it rounds, not that it matches Python.
                where = "" if offset in starts else " [mid-character]"
                for got, encoding in (((line8, column8), "utf-8"),
                                      ((line16, column16), "utf-16")):
                    want = reference_position(encoded, offset, encoding)
                    if got != want:
                        problems.append((
                            f"byte -> position disagreed ({encoding}){where}",
                            repr(text),
                            f"offset {offset}: got {got}, python says {want}"))

        # --- backward: every (line, character) in a generous grid -----------
        lines = text.count("\n") + 1
        columns = max(len(encoded), 2)
        answer, failure = evaluate(
            BACKWARD.format(text=literal, lines=lines, columns=columns))
        if failure:
            problems.append(("position -> byte raised", repr(text), failure))
            continue
        fields = [row for row in answer.split(";") if row]
        index = 0
        for line in range(lines + 1):
            for character in range(columns + 1):
                byte8, byte16 = (int(v) for v in fields[index].split(","))
                index += 1
                checked += 2
                for got, encoding in ((byte8, "utf-8"), (byte16, "utf-16")):
                    want = reference_byte(encoded, line, character, encoding)
                    if got != want:
                        problems.append((
                            f"position -> byte disagreed ({encoding})",
                            repr(text),
                            f"line {line} character {character}: "
                            f"got {got}, python says {want}"))

        # --- round trip: a boundary offset must come back unchanged ---------
        boundaries = [len(text[:index].encode())
                      for index in range(len(text) + 1)]
        for encoding in ("utf-8", "utf-16"):
            for offset in boundaries:
                line, character = reference_position(encoded, offset, encoding)
                back = reference_byte(encoded, line, character, encoding)
                checked += 1
                if back != offset:
                    problems.append((
                        f"a boundary offset did not survive the round trip "
                        f"({encoding})", repr(text),
                        f"{offset} -> ({line}, {character}) -> {back}"))

    print(f"checked {checked} conversions, {len(problems)} problems")
    shown = {}
    for label, subject, detail in problems:
        shown.setdefault(label, 0)
        if shown[label] >= 3:
            continue
        shown[label] += 1
        print(f"--- {label}\n    text={subject}\n    {detail}")
    if problems:
        print("\ncounts:", {label: sum(1 for p in problems if p[0] == label)
                            for label in shown})
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
