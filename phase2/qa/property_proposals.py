#!/usr/bin/env python3
"""Proposals: an agent's edit sits inert while the user keeps typing.

This is the collaboration story, and its failure mode is the quiet one -- the
agent's edit lands, just somewhere else. So the oracle is a SENTINEL rather
than a second offset calculation: reimplementing the rebase arithmetic in
Python would only prove the same head agrees with itself.

The base text is a sequence of unique tokens. A proposal replaces exactly one
token's span; the user's intervening edits replace OTHER tokens. Because every
token is unique, the expected result is a string substitution -- no offsets
anywhere in the oracle -- and if the rebase is off by even one byte the
substitution and the editor disagree.

  LANDS      accept after non-overlapping edits puts the text where the token
             was, and nowhere else
  REFUSES    accept after an edit that TOUCHES the token raises, and leaves
             both the buffer and the pending proposal exactly as they were
  INERT      a proposal that is never accepted changes nothing
  REJECT     rejecting removes the proposal and its fork, and changes nothing
  BATCH      accepting several at once is all-or-nothing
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
           UBSAN_OPTIONS="print_stacktrace=0:halt_on_error=0")

# "" included so tokens can be exactly ADJACENT, which is where an
# off-by-one in "does this edit touch that one" lives.
SEPARATORS = [" ", "\n", "  ", "\n\n", "", ""]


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


class Document:
    """A text of unique tokens, so every expectation is a substitution."""

    def __init__(self, rng, count):
        self.tokens = [f"t{index:03d}" for index in range(count)]
        self.pieces = []
        for index, token in enumerate(self.tokens):
            self.pieces.append(token)
            if index + 1 < count:
                self.pieces.append(rng.choice(SEPARATORS))
        self.text = "".join(self.pieces)

    def span(self, token):
        at = self.text.index(token)
        return at, at + len(token)


def drive(steps, tail="(core-buffer-text)"):
    return evaluate("(begin " + " ".join(steps) + " " + tail + ")")


def setup(document):
    return [f'(core-buffer-create "src" {scheme_string(document.text)})',
            '(core-buffer-switch "src")']


def propose(document, name, token, replacement):
    start, end = document.span(token)
    return (f'(propose-edits "{name}" "agent" '
            f"(list (list {start} {end} {scheme_string(replacement)})))")


def user_edits(document, tokens, rename):
    """One transaction per token, applied in descending offset order.

    Descending so each edit's offsets still address the text it was measured
    against -- the point of the test is the editor's rebase, not this script's.
    """
    steps = ['(core-buffer-switch "src")']
    for token in sorted(tokens, key=lambda t: -document.span(t)[0]):
        start, end = document.span(token)
        steps.append(f'(core-apply-transaction "user" (core-buffer-version) '
                     f"(list (list {start} {end} "
                     f"{scheme_string(rename(token))})))")
    return steps


# `accept-proposal` returns a name and `accept-proposals` returns a list, so
# the outcome is reduced to a tag here rather than to the return value.
CAUGHT = ('(catch #t (lambda () (begin ACTION "ok")) '
          '(lambda e (string-append "raised:" (object->string (car e)))))')


def attempt(action, tail="(core-buffer-text)"):
    caught = CAUGHT.replace("ACTION", action)
    return f'(string-append {caught} "\\x1e;" {tail})'


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 25
    rng = random.Random(seed)
    problems = []
    checked = 0

    def note(label, subject, detail):
        problems.append((label, subject, detail))

    for _ in range(rounds):
        document = Document(rng, rng.randrange(4, 12))
        target = rng.choice(document.tokens)
        others = [t for t in document.tokens if t != target]
        touched = rng.sample(others, min(len(others), rng.randrange(0, 4)))
        rename = lambda token: token.upper() + "!"

        expected_after_user = document.text
        for token in touched:
            expected_after_user = expected_after_user.replace(token,
                                                              rename(token))

        # --- LANDS: accept after edits that avoid the token -----------------
        steps = (setup(document)
                 + [propose(document, "p", target, "PROPOSAL")]
                 + user_edits(document, touched, rename)
                 + ['(core-buffer-switch "src")'])
        answer, failure = drive(steps, attempt('(accept-proposal "p")'))
        checked += 1
        if failure:
            note("accept raised at the process level", target, failure)
        else:
            outcome, _, text = answer.partition("\x1e")
            want = expected_after_user.replace(target, "PROPOSAL")
            if not outcome.startswith("ok"):
                note("accept refused a proposal that did not conflict",
                     f"{target}, user touched {touched}", outcome)
            elif text != want:
                note("an accepted proposal landed in the wrong place",
                     f"{target}, user touched {touched}",
                     f"got  {text!r}\n    want {want!r}")

        # --- GHOST: where the overlay SAYS it will land ---------------------
        # The ghost's position comes from `proposal-rebase-overlay` in Scheme;
        # accepting goes through `core-rebase-transaction` in C. Two
        # implementations of the same arithmetic, and if they disagree the
        # user is shown the edit in one place and gets it in another. Nothing
        # compared them before.
        steps = (setup(document)
                 + [propose(document, "p", target, "PROPOSAL")]
                 + user_edits(document, touched, rename)
                 + ['(core-buffer-switch "src")'])
        answer, failure = drive(
            steps,
            '(let ((o (car (proposal-overlays))))'
            '  (string-append (number->string (list-ref o 2)) ","'
            '                 (number->string (list-ref o 3)) ","'
            '                 (if (list-ref o 5) "conflict" "clean")))')
        checked += 1
        if failure:
            note("reading the overlay raised", target, failure)
        else:
            start = len(expected_after_user[
                :expected_after_user.index(target)].encode())
            want = f"{start},{start + len(target.encode())},clean"
            if answer != want:
                note("the ghost is drawn where the edit will NOT land",
                     f"{target}, user touched {touched}",
                     f"overlay says {answer}, the accept puts it at {want}")

        # --- REFUSES: accept after an edit that touches the token -----------
        steps = (setup(document)
                 + [propose(document, "p", target, "PROPOSAL")]
                 + user_edits(document, [target], rename)
                 + ['(core-buffer-switch "src")'])
        answer, failure = drive(
            steps,
            attempt('(accept-proposal "p")',
                    '(string-append (core-buffer-text) "\\x1e;" '
                    '(apply string-append (proposal-names)))'))
        checked += 1
        if failure:
            note("a conflicting accept raised at the process level", target,
                 failure)
        else:
            outcome, _, rest = answer.partition("\x1e")
            text, _, pending = rest.partition("\x1e")
            clashed = document.text.replace(target, rename(target))
            if outcome.startswith("ok"):
                note("accept did NOT refuse an edit over the same span",
                     target, f"buffer is now {text!r}")
            elif text != clashed:
                note("a refused accept still changed the buffer", target,
                     f"got  {text!r}\n    want {clashed!r}")
            elif pending != "p":
                note("a refused accept discarded the proposal", target,
                     f"pending={pending!r} -- the user cannot retry")

        # --- INSERTION: a point edit, where "touches" is a judgement call ---
        # An insertion has no width, so whether a user edit collides with it
        # is decided by a strict-inside test rather than an overlap test, and
        # a boundary is the whole question: an insert at the exact start or
        # end of something the user replaced has to land on a definite side.
        start, _end = document.span(target)
        steps = (setup(document)
                 + [f'(propose-edits "p" "agent" (list (list {start} {start} '
                    f'{scheme_string("PROPOSAL")})))']
                 + user_edits(document, touched, rename)
                 + ['(core-buffer-switch "src")'])
        answer, failure = drive(steps, attempt('(accept-proposal "p")'))
        checked += 1
        if failure:
            note("accepting an insertion raised at the process level", target,
                 failure)
        else:
            outcome, _, text = answer.partition("\x1e")
            want = expected_after_user.replace(target, "PROPOSAL" + target)
            if not outcome.startswith("ok"):
                note("accept refused an insertion that did not conflict",
                     f"{target}, user touched {touched}", outcome)
            elif text != want:
                note("an accepted insertion landed in the wrong place",
                     f"{target}, user touched {touched}",
                     f"got  {text!r}\n    want {want!r}")

        # --- INERT and REJECT ------------------------------------------------
        steps = (setup(document)
                 + [propose(document, "p", target, "PROPOSAL")]
                 + user_edits(document, touched, rename)
                 + ['(core-buffer-switch "src")'])
        answer, failure = drive(
            steps, '(string-append (core-buffer-text) "\\x1e;" '
                   '(apply string-append (proposal-names)))')
        checked += 1
        if failure:
            note("an unaccepted proposal raised", target, failure)
        else:
            text, _, pending = answer.partition("\x1e")
            if text != expected_after_user:
                note("an unaccepted proposal changed the buffer", target,
                     f"got  {text!r}\n    want {expected_after_user!r}")
            if pending != "p":
                note("a pending proposal was not listed", target,
                     f"pending={pending!r}")

        answer, failure = drive(
            steps + ['(reject-proposal "p")'],
            '(string-append (core-buffer-text) "\\x1e;" '
            '(apply string-append (proposal-names)) "\\x1e;" '
            '(apply string-append (core-buffer-names)))')
        checked += 1
        if failure:
            note("reject raised", target, failure)
        else:
            text, _, rest = answer.partition("\x1e")
            pending, _, buffers = rest.partition("\x1e")
            if text != expected_after_user:
                note("reject changed the buffer", target,
                     f"got  {text!r}\n    want {expected_after_user!r}")
            if pending:
                note("reject left the proposal listed", target, pending)
            if "p" in [b for b in buffers.split() if b == "p"]:
                note("reject left the fork buffer behind", target, buffers)

        # --- BATCH: several proposals, all-or-nothing ------------------------
        if len(others) >= 2:
            second = rng.choice([t for t in others if t not in touched]
                                or [others[0]])
            if second != target:
                steps = (setup(document)
                         + [propose(document, "p", target, "PROPOSAL"),
                            propose(document, "q", second, "SECOND")]
                         + user_edits(document,
                                      [t for t in touched if t != second],
                                      rename)
                         + ['(core-buffer-switch "src")'])
                answer, failure = drive(steps, attempt("(accept-proposals)"))
                checked += 1
                if failure:
                    note("accept-proposals raised at the process level",
                         f"{target}+{second}", failure)
                else:
                    outcome, _, text = answer.partition("\x1e")
                    want = document.text
                    for token in touched:
                        if token != second:
                            want = want.replace(token, rename(token))
                    want = want.replace(target, "PROPOSAL")
                    want = want.replace(second, "SECOND")
                    if not outcome.startswith("ok"):
                        note("accept-proposals refused a clean batch",
                             f"{target}+{second}, touched {touched}", outcome)
                    elif text != want:
                        note("a batch of proposals landed wrong",
                             f"{target}+{second}",
                             f"got  {text!r}\n    want {want!r}")

    print(f"checked {checked} proposal outcomes, {len(problems)} problems")
    shown = {}
    for label, subject, detail in problems:
        shown.setdefault(label, 0)
        if shown[label] >= 2:
            continue
        shown[label] += 1
        print(f"--- {label}\n    target {subject}\n    {detail}")
    if problems:
        print("\ncounts:", {label: sum(1 for p in problems if p[0] == label)
                            for label in shown})
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
