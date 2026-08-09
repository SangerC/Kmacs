#!/usr/bin/env python3
"""Hostile input to every parser in the Scheme layer.

Each of these reads text somebody else wrote -- a language server, an agent, a
build tool, git, tmux, a file on disk -- so what matters is that garbage in
produces a refusal or an empty result, never a hang and never a crash.
"""
import os
import subprocess
import sys
import time

import os.path
PHASE2 = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV = dict(os.environ, KMACS_INIT=f"{PHASE2}/config/init.scm",
           ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:exitcode=86",
           UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0")


def run(expression, initial="alpha beta\ngamma\n", timeout=25):
    return subprocess.run([f"{PHASE2}/bin/kmacs-core", f"{PHASE2}/kmacs.scm",
                           initial, expression],
                          capture_output=True, text=True, timeout=timeout,
                          env=ENV, cwd=PHASE2)


SAFE = set(range(0x20, 0x7F)) - {0x22, 0x5C}


def scheme_string(text):
    """A byte string as an s7 literal, compactly: argv has a size limit."""
    out = ['"']
    for byte in text.encode("utf-8", "surrogateescape"):
        if byte in SAFE:
            out.append(chr(byte))
        elif byte == 0x22:
            out.append('\\"')
        elif byte == 0x5C:
            out.append("\\\\")
        elif byte == 0x0A:
            out.append("\\n")
        elif byte == 0x09:
            out.append("\\t")
        else:
            out.append(f"\\x{byte:02x};")
    out.append('"')
    return "".join(out)


# Text nobody wrote on purpose. The shapes that break parsers: empty, only a
# delimiter, unterminated, deeply nested, enormous, and the parser's own
# grammar repeated until something quadratic shows up.
CORPUS = [
    "", " ", "\n", "\n" * 200, "\x00", "\xff\xfe",
    "(" * 500, "[" * 500, "{" * 500, '"' * 200,
    "a" * 20000, "a\n" * 2000, ("x" * 200 + "\n") * 200,
    "@@ @@", "@@ -x +y @@", "@@ -0,0 +0,0 @@", "@@ -" + "9" * 40 + " +1 @@",
    "diff --git", "diff --git a/ b/", "--- \n+++ \n@@ -1 +1 @@",
    "\x1b[31merror\x1b[0m: x.c:1:1: bad",
    "x.c:99999999999999999999:1: error: x",
    "x.c:-1:-1: error: x", ":::::", "  --> a.rs:1:1", "\t--> a.rs:1:1",
    "* TODO ", "*" * 300 + " head", "** \n*** \n**** ",
    ":PROPERTIES:\n:ID:\n", ":PROPERTIES:\n" * 500,
    "[[id:", "[[id:x][", "[[id:x][y]]", "[[" * 300,
    "#+title:", "#+title: " + "t" * 5000,
    "%begin 1 2 3", "%end", "%output %0 ", "%error",
    "%begin\n%end\n" * 500, "%output %0 \\033\\033\\033",
    'Content-Length: 0\r\n\r\n', 'Content-Length: -1\r\n\r\n{}',
    'Content-Length: 99999999\r\n\r\n{}',
    '{"jsonrpc":', '{"a":' * 300 + "1" + "}" * 300,
    '{"a":"\\u0000\\ud800"}', "[" * 300 + "]" * 300,
    "null", "true", "[]", "{}", '{"":""}',
    "?" * 500, "*" * 500, "+" * 500, "a**b", "(((a)))", "[a-", "\\",
    "a{1000000}", "(a|a|a|a)*b", "^(a+)+$",
]

# name -> how to call it with the corpus string bound to TEXT
PROBES = {
    "regex-matches": '(regex-matches TEXT "a")',
    "regex-matches inverse": '(regex-matches "aaaaaaaaaaaaaaaaaaaaaaaaX" TEXT)',
    "regex-captures": '(regex-captures "aaaa" TEXT)',
    "fuzzy-filter": '(fuzzy-filter TEXT (list "alpha" "beta/gamma.c"))',
    "fuzzy-score": '(fuzzy-score TEXT "some/path/file.c")',
    "search-buffer": '(search-buffer TEXT)',
    "json-parse": '(json-parse TEXT)',
    "json-escape": '(json-escape TEXT)',
    "git-gutter-parse": '(git-gutter-parse TEXT)',
    "compile gnu": '(compile--parse-gnu TEXT)',
    "compile arrow": '(compile--parse-arrow TEXT)',
    "compile python": '(compile--parse-python TEXT)',
    "compile split": '(compile--split TEXT)',
    "compile trim": '(compile--trim TEXT)',
    "magit parse": '(magit--parse TEXT)',
    "git render status": '(git--split-lines TEXT)',
    "git gutter words": '(git-gutter--words TEXT)',
    "org headline title": '(org-headline-title TEXT)',
    "roam parse": '(org-roam--parse TEXT "/tmp/qa.org")',
    "roam line links": '(org-roam--line-links TEXT)',
    "acp content": '(acp--content-text TEXT)',
    "acp edit": '(acp-replacement-edit TEXT "abc")',
    "ediff diff parse": '(ediff-parse-diff TEXT)',
    "lsp frame": '(lsp--extract-frame TEXT)',
    "tmux receive": '(tmux--receive 1 TEXT)',
    "pipe quoting": '(pipe--shell-quote TEXT)',
    "capability check": '(capability-check-expression TEXT)',
    "set-face name": '(set-face TEXT (list (cons (quote fg) "red")))',
    "canonical-name": '(canonical-name TEXT)',
    "buffer create": '(core-buffer-create TEXT "x")',
}


def batch(label, template, texts):
    """Every corpus case for one parser, in ONE process.

    A process per case meant a full editor start per case -- sixty seconds for
    the sweep, which is the difference between a harness that runs on every
    change and one that runs when somebody remembers. Batching costs the
    ability to say WHICH case crashed, so a batch that fails is re-run one case
    at a time; the slow path is then only ever paid on the way to a real
    finding.
    """
    calls = " ".join(
        "(catch #t (lambda () %s 'ok) (lambda e (car e)))"
        % template.replace("TEXT", scheme_string(text))
        for text in texts)
    return run(f"(begin {calls} 'batch-ok)")


def verdict(result, elapsed, budget):
    blob = result.stdout + result.stderr
    if result.returncode < 0 or result.returncode == 86:
        return f"CRASH rc={result.returncode}", blob[-500:]
    if "AddressSanitizer" in blob or "runtime error" in blob:
        return "SANITIZER", blob[-500:]
    if elapsed > budget:
        return f"SLOW {elapsed:.1f}s", ""
    return None, ""


def main():
    limit = int(sys.argv[2]) if len(sys.argv) > 2 else len(CORPUS)
    corpus = CORPUS if limit >= len(CORPUS) else CORPUS[:max(2, limit)]

    problems = []
    checked = 0
    for label, template in PROBES.items():
        name = template.split()[0][1:]
        if run(f"(defined? (quote {name}))").stdout.strip() != "#t":
            print(f"  (skipping {label}: {name} not defined)")
            continue
        checked += len(corpus)
        started = time.time()
        try:
            result = batch(label, template, corpus)
        except subprocess.TimeoutExpired:
            result, elapsed = None, 0.0
        else:
            elapsed = time.time() - started
        kind = None
        if result is not None:
            kind, detail = verdict(result, elapsed, 5.0 * len(corpus))
        if result is None or kind:
            # narrow it to the case: this is the only path that pays for a
            # process per input, and it only runs when there is something real
            for text in corpus:
                one = time.time()
                try:
                    # a hang is established in five seconds as well as in
                    # twenty-five, and the narrowing pays this per case
                    single = run("(catch #t (lambda () %s 'ok) (lambda e (car e)))"
                                 % template.replace("TEXT", scheme_string(text)),
                                 timeout=6)
                except subprocess.TimeoutExpired:
                    problems.append(("HANG", label, repr(text[:60])))
                    continue
                kind, detail = verdict(single, time.time() - one, 5.0)
                if kind:
                    problems.append((kind, label, repr(text[:60]) + "\n" + detail))

    # A skipped probe reports nothing, so an image that fails to load skips
    # every one and the sweep passes having checked nothing at all. That is the
    # same shape as a property that holds because the setup silently did not
    # happen, and it is a failure of the harness, not a clean run.
    if checked == 0:
        problems.append(("NOTHING WAS CHECKED",
                         "every probe was skipped -- did the image load?", ""))

    print(f"checked {checked} parses across {len(PROBES)} parsers, "
          f"{len(problems)} problems")
    for kind, label, detail in problems:
        print(f"--- {kind} in {label}: {detail}")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
