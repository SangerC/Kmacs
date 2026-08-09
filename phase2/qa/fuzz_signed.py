#!/usr/bin/env python3
"""Throw hostile arguments at every signed procedure and look for a CRASH.

A contract-violation or a raised error is fine -- that is the API saying no.
What is not fine is the process dying, hanging, or a sanitizer firing.

Calls run in BATCHES inside one process (fast, and it also exercises state
accumulating across calls). Each call is announced on stderr before it is made,
so a batch that dies names the call that killed it, and the runner then bisects
by re-running the batch's calls one at a time.
"""
import json
import os
import random
import subprocess
import sys

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE = f"{PHASE2}/bin/kmacs-core"
IMAGE = f"{PHASE2}/kmacs.scm"

ENV = dict(os.environ, KMACS_INIT="",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0")

INITIAL = "hello world\nsecond line\nthird\n"


def run(expression, timeout=60, initial=INITIAL):
    return subprocess.run([CORE, IMAGE, initial, expression],
                          capture_output=True, text=True, timeout=timeout,
                          env=ENV, cwd=PHASE2)


HOSTILE_INT = ["0", "-1", "-99999999", "999999999999", "9223372036854775807",
               "-9223372036854775808", "1000000", "2", "1.5", "+nan.0",
               "+inf.0", "-inf.0", "#xffffffff"]
HOSTILE_STRING = ['""', '"a"', '"\\n"', '"\\\\"', '"\\""',
                  '(string #\\null)', '(make-string 65536 #\\a)',
                  '"../../etc/passwd"', '"/proc/self/mem"', '"%s%s%s%n"',
                  '"/tmp"', '"/dev/null"', '"."', '"//"',
                  '"\\x1b;[2J"', '(string (integer->char 200))',
                  '"e\\xcc;\\x81;"', '"("', '"*"', '"[["', '"\\\\\\\\("',
                  '"\\x7f;"', '(string #\\x1 #\\x2 #\\x3)']
HOSTILE_ANY = HOSTILE_INT + HOSTILE_STRING + [
    "#f", "#t", "(list)", "(list 1 2 3)", "(quote sym)",
    "(list (list 1 2))", "(vector 1 2)", "(lambda () 1)",
    "(list (list -1 -1))", "(list (list 0 999999999))", "(cons 1 2)",
    "(list #f #f)", "(hash-table)", "(list (list 1 2 3 4 5))"]

TYPE_POOL = {
    "integer": HOSTILE_INT + ["#f", '"x"', "(list)"],
    "number": HOSTILE_INT + ["#f", '"x"', "(list)"],
    "string": HOSTILE_STRING + ["0", "#f", "(list)"],
    "boolean": ["#t", "#f", "0", '"x"', "(list)"],
    "array": ["(list)", "(list 1)", '"x"', "0", "#f", "(list (list 1 2))"],
    "object": ["(list)", "(list (cons \"a\" 1))", '"x"', "0", "#f"],
}

# Calls that would end the process or block on a socket: not bugs, just not
# fuzzable in a batch.
SKIP = {"core-stop", "quit", "quit!", "save-quit", "write-quit",
        "load-user-config", "load-user-plugins", "reload-config"}


def pool_for(kind):
    return TYPE_POOL.get(kind, HOSTILE_ANY)


def targets_from_schemas():
    raw = run("(tool-schemas)").stdout.strip()
    schemas = json.loads(json.loads(raw))
    out = []
    for schema in schemas:
        name = schema["name"].replace("_", "-")
        if name in SKIP:
            continue
        properties = schema["inputSchema"].get("properties", {})
        order = schema["inputSchema"].get("required") or list(properties)
        out.append((name, [(key, properties.get(key, {}).get("type", "any"))
                           for key in order]))
    return out


def scheme_batch(calls):
    body = "\n".join(
        f'(begin (format *stderr* "CALL ~A~%" {json.dumps(index)}) '
        f'(catch #t (lambda () {call}) (lambda e (car e))))'
        for index, call in enumerate(calls))
    return f"(begin {body} 'batch-done)"


def main():
    random.seed(int(sys.argv[1]) if len(sys.argv) > 1 else 0)
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 8
    targets = targets_from_schemas()
    calls = []
    for name, parameters in targets:
        for _ in range(rounds if parameters else 1):
            arguments = " ".join(random.choice(pool_for(kind))
                                 for _key, kind in parameters)
            calls.append(f"({name} {arguments})")
    print(f"fuzzing {len(targets)} procedures, {len(calls)} calls", flush=True)

    failures = []
    size = 40
    for start in range(0, len(calls), size):
        chunk = calls[start:start + size]
        try:
            result = run(scheme_batch(chunk))
        except subprocess.TimeoutExpired:
            failures.append(("HANG-BATCH", " | ".join(chunk)[:400], ""))
            continue
        blob = result.stdout + result.stderr
        bad = (result.returncode < 0 or result.returncode == 86
               or "AddressSanitizer" in blob or "runtime error" in blob)
        if not bad:
            continue
        # bisect: re-run each call alone to name the offender
        for call in chunk:
            try:
                single = run(scheme_batch([call]), timeout=25)
            except subprocess.TimeoutExpired:
                failures.append(("HANG", call, ""))
                continue
            solo = single.stdout + single.stderr
            if (single.returncode < 0 or single.returncode == 86
                    or "AddressSanitizer" in solo or "runtime error" in solo):
                failures.append(("CRASH", call,
                                 f"rc={single.returncode}\n{solo[-800:]}"))
        else:
            if not any(call in item[1] for item in failures for call in chunk):
                failures.append(("CRASH-ONLY-IN-SEQUENCE",
                                 " | ".join(chunk)[:600], blob[-800:]))

    print(f"\n{len(failures)} failures")
    for kind, call, detail in failures:
        print(f"--- {kind}: {call}\n{detail}\n")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
