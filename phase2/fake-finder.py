#!/usr/bin/env python3
"""A minimal stand-in for `fzf --filter` used by the test suite.

It speaks the same contract as a real external finder: the query arrives as the
single argument, candidates arrive on stdin one per line, and ranked matches go
to stdout. Matching is subsequence, case-insensitive. The ranking is
deliberately the REVERSE of a plain scan, so a test can prove the editor takes
the provider's ordering rather than re-sorting the results itself. Exits 1 with
no output when nothing matches, as fzf does.
"""
import sys


def subsequence(query, candidate):
    it = iter(candidate.lower())
    return all(character in it for character in query.lower())


def main():
    query = sys.argv[1] if len(sys.argv) > 1 else ""
    candidates = [line.rstrip("\n") for line in sys.stdin if line.strip()]
    matches = [c for c in candidates if subsequence(query, c)]
    matches.reverse()
    if not matches:
        return 1
    sys.stdout.write("\n".join(matches) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
