#!/usr/bin/env python3
"""The JSON reader and writer, against Python's.

This is the LSP wire, so everything a language server says arrives through it
and everything the editor says leaves through it. A parser is also the one
place in an editor where the input is chosen by somebody else, so the malformed
cases matter as much as the well-formed ones: the requirement there is a raised
error, never a crash and never a hang.

  ROUND TRIP   python value -> json.dumps -> kmacs parse -> kmacs serialize
               -> json.loads must give the value back, unchanged
  REFUSES      malformed input raises rather than returning something
  SURVIVES     hostile input (deep nesting, huge numbers, lone surrogates)
               neither crashes the process nor runs forever
"""
import json
import math
import os
import random
import re
import subprocess
import tempfile
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=0:halt_on_error=0")


def scheme_string(text):
    out = ['"']
    for byte in text.encode("utf-8", "surrogatepass"):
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


def evaluate(expression, timeout=20):
    try:
        result = subprocess.run(
            [f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm", "x", expression],
            capture_output=True, timeout=timeout, env=ENV, cwd=PHASE2)
    except subprocess.TimeoutExpired:
        return None, "TIMEOUT"
    blob = result.stdout + result.stderr
    if b"AddressSanitizer" in blob or b"Segmentation" in blob:
        return None, "CRASH: " + blob[-200:].decode(errors="replace")
    if result.returncode != 0:
        return None, f"exit {result.returncode}: " + \
            blob[-200:].decode(errors="replace")
    body = result.stdout.strip()
    if not (body.startswith(b'"') and body.endswith(b'"')):
        return None, body[:200].decode(errors="replace")
    return unescape(body[1:-1]).decode("utf-8", "replace"), None


CAUGHT = ('(catch #t (lambda () (string-append "ok" BODY)) '
          '(lambda e (string-append "raised:" (object->string (car e)))))')


DOCUMENT = os.path.join(tempfile.mkdtemp(), "json-input")


def reserialize(document):
    """kmacs: parse this text, then write it back out.

    The document goes through a FILE rather than through argv -- the hostile
    cases are hundreds of kilobytes, and routing them this way exercises the
    editor's own reader on the way in as a bonus.
    """
    open(DOCUMENT, "wb").write(document.encode("utf-8", "surrogatepass"))
    body = (f'(json-serialize (json-parse '
            f'(begin (core-buffer-switch (open-file "{DOCUMENT}")) '
            f"(core-buffer-text))))")
    return evaluate(CAUGHT.replace("BODY", body))


# --- generators --------------------------------------------------------------

STRINGS = ["", "a", "hello world", "quote\"inside", "back\\slash",
           "new\nline", "tab\there", "\x01\x02control", "café", "你好",
           "\U0001f389", " line sep", "slash/here", "\x7f"]


def value(rng, depth=0):
    roll = rng.random()
    if depth > 3 or roll < 0.30:
        leaf = rng.random()
        if leaf < 0.2:
            return None
        if leaf < 0.35:
            return rng.choice([True, False])
        if leaf < 0.65:
            return rng.choice([0, 1, -1, 42, -17, 1000000, 2 ** 31,
                               2 ** 53 - 1, -(2 ** 53)])
        if leaf < 0.8:
            return rng.choice([0.5, -1.25, 3.0, 1e10, 1e-10, 2.5e-3])
        return rng.choice(STRINGS)
    if roll < 0.65:
        return [value(rng, depth + 1) for _ in range(rng.randrange(0, 4))]
    return {rng.choice(STRINGS) or f"k{rng.randrange(9)}": value(rng, depth + 1)
            for _ in range(rng.randrange(0, 4))}


MALFORMED = [
    "", " ", "{", "}", "[", "]", "[1", "{\"a\"", "{\"a\":}", "{a:1}",
    "{\"a\" 1}", "[1,]", "[,1]", "[1 2]", "tru", "nul", "flase",
    '"unterminated', '"bad \\q escape"', '"\\u12"', '"\\uZZZZ"',
    "1.2.3", "--1", "+1", "1e", "1e+", ".", "-", "0x10", "01x",
    "[1] extra", "{} {}", "\"a\" \"b\"", "'single'", "NaN", "Infinity",
    "{\"a\":1,}", "[[[", "\x00", "\\", "{\"a\":1}}", "[1,2]]",
    '"\\ud800"', '"\\ud800\\u0041"', '"\\udc00"', '"\\ud800\\ud800"',
]

HOSTILE = [
    ("1000 levels of nesting", "[" * 1000 + "]" * 1000),
    ("10000 levels of nesting", "[" * 10000 + "]" * 10000),
    ("1000 levels of objects", '{"a":' * 1000 + "1" + "}" * 1000),
    ("a very long string", '"' + "x" * 200000 + '"'),
    ("a huge exponent", "1e400"),
    ("a huge negative exponent", "1e-400"),
    ("a 400-digit integer", "1" + "0" * 400),
    ("many keys", "{" + ",".join(f'"k{i}":{i}' for i in range(5000)) + "}"),
    ("a deeply unbalanced prefix", "[" * 100000),
]


def _reject(name):
    raise ValueError(f"{name} is not JSON")


def _has_lone_surrogate(document):
    try:
        text = json.loads(document)
    except Exception:
        return True
    if not isinstance(text, str):
        return False
    return any(0xD800 <= ord(ch) <= 0xDFFF for ch in text)


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 40
    rng = random.Random(seed)
    problems = []
    checked = 0

    # --- round trip ---------------------------------------------------------
    for _ in range(rounds):
        original = value(rng)
        document = json.dumps(original, ensure_ascii=rng.random() < 0.5)
        answer, failure = reserialize(document)
        checked += 1
        if failure:
            problems.append(("a well-formed document broke the parser",
                             document[:120], failure))
            continue
        if not answer.startswith("ok"):
            problems.append(("a well-formed document was refused",
                             document[:120], answer))
            continue
        written = answer[2:]
        try:
            back = json.loads(written)
        except Exception as error:
            problems.append(("the writer produced invalid JSON",
                             document[:120], f"{error}\n    wrote {written[:200]!r}"))
            continue
        if back != original:
            problems.append(("a value did not survive the round trip",
                             document[:120],
                             f"got  {back!r}\n    want {original!r}\n"
                             f"    wrote {written[:200]!r}"))

    # --- malformed input must raise -----------------------------------------
    for document in MALFORMED:
        answer, failure = reserialize(document)
        checked += 1
        # Python's json is LENIENT where the spec is not: it accepts NaN,
        # Infinity and lone surrogates, none of which are JSON, and the last
        # of which cannot even be encoded as UTF-8. Refusing them is the
        # stricter and the correct answer, so the oracle is "strict JSON",
        # which means asking Python with the extensions turned off.
        python_accepts = True
        try:
            json.loads(document, parse_constant=_reject)
            if "\\ud" in document.lower() or "\\uD" in document:
                python_accepts = not _has_lone_surrogate(document)
        except Exception:
            python_accepts = False
        if failure:
            problems.append(("malformed input broke the process",
                             repr(document), failure))
        elif answer.startswith("ok") and not python_accepts:
            problems.append(("malformed input was accepted", repr(document),
                             f"parsed to {answer[2:][:120]!r}"))
        elif not answer.startswith("ok") and python_accepts:
            problems.append(("valid input was refused", repr(document),
                             answer))

    # --- hostile input must not crash or hang -------------------------------
    for label, document in HOSTILE:
        answer, failure = reserialize(document)
        checked += 1
        if failure:
            problems.append((f"hostile input: {label}",
                             f"{len(document)} bytes", failure))
        elif answer.startswith("ok"):
            written = answer[2:]
            try:
                # Python's own recursion limit is not a verdict on the output,
                # so the deep cases are re-parsed with room to do it.
                sys.setrecursionlimit(200000)
                json.loads(written)
            except RecursionError:
                pass
            except Exception as error:
                problems.append((f"hostile input: {label}",
                                 f"{len(document)} bytes",
                                 f"accepted but wrote invalid JSON: {error}\n"
                                 f"    wrote {written[:160]!r}"))

    print(f"checked {checked} documents, {len(problems)} problems")
    shown = {}
    for label, subject, detail in problems:
        shown.setdefault(label, 0)
        if shown[label] >= 3:
            continue
        shown[label] += 1
        print(f"--- {label}\n    input {subject}\n    {detail}")
    if problems:
        print("\ncounts:", {label: sum(1 for p in problems if p[0] == label)
                            for label in shown})
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
