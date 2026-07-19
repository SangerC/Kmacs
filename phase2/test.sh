#!/bin/sh
set -eu

cd "$(dirname "$0")"

run() {
    initial=$1
    expression=$2
    bin/kmacs-core kmacs.scm "$initial" "$expression"
}

assert_eq() {
    label=$1
    expected=$2
    actual=$3
    if [ "$actual" != "$expected" ]; then
        printf 'FAIL: %s\nexpected: %s\nactual:   %s\n' "$label" "$expected" "$actual" >&2
        exit 1
    fi
}

assert_eq "single selection compatibility" '("hio" 1)' \
    "$(run hello '(begin (replace-selection 1 4 "i") (list (core-buffer-text) (core-buffer-version)))')"

assert_eq "sequential transactions" '"zXYbc"' \
    "$(run abc '(begin (replace-selection 1 1 "XY") (replace-selection 0 1 "z") (core-buffer-text))')"

assert_eq "multicursor replacement is one authored transaction" \
    '("1 two 3" ((0 1) (6 7)) 1 ((1 "agent" "edit")))' \
    "$(run 'one two three' \
        '(begin (set-selections (list (list 0 3) (list 8 13)))
                (replace-selections (list "1" "3") "agent")
                (list (core-buffer-text) (selections) (core-buffer-version)
                      (core-transactions)))')"

assert_eq "selection policy sorts, orients, and merges ranges" '((1 7) (8 9))' \
    "$(run 0123456789 \
        '(set-selections (list (list 5 1) (list 3 7) (list 9 8)))')"

assert_eq "stale transaction rejects without mutation" '("abc" 0 "rejected")' \
    "$(run abc \
        '(let ((result (catch #t
                         (lambda () (core-apply-transaction "agent" 9
                                      (list (list 0 1 "x"))) "applied")
                         (lambda args "rejected"))))
           (list (core-buffer-text) (core-buffer-version) result))')"

assert_eq "invalid member makes transaction atomic" '("abc" 0 "rejected")' \
    "$(run abc \
        '(let ((result (catch #t
                         (lambda () (core-apply-transaction "agent" 0
                                      (list (list 0 1 "x") (list 2 9 "y"))) "applied")
                         (lambda args "rejected"))))
           (list (core-buffer-text) (core-buffer-version) result))')"

assert_eq "overlapping edits reject without mutation" '("abcdef" 0 "rejected")' \
    "$(run abcdef \
        '(let ((result (catch #t
                         (lambda () (core-apply-transaction "agent" 0
                                      (list (list 0 3 "x") (list 2 4 "y"))) "applied")
                         (lambda args "rejected"))))
           (list (core-buffer-text) (core-buffer-version) result))')"

assert_eq "empty transaction is a version-preserving no-op" '(0 "abc" 0 ())' \
    "$(run abc \
        '(list (core-apply-transaction "agent" 0 (list))
               (core-buffer-text) (core-buffer-version) (core-transactions))')"

assert_eq "undo and redo restore snapshots but advance versions" \
    '("aXc" 3 ((1 "agent" "edit") (2 "human" "undo") (3 "human" "redo")))' \
    "$(run abc \
        '(begin (core-apply-transaction "agent" 0 (list (list 1 2 "X")))
                (undo "human")
                (redo "human")
                (list (core-buffer-text) (core-buffer-version) (core-transactions)))')"

assert_eq "new edit clears redo history" '("Ybc" 3 "rejected")' \
    "$(run abc \
        '(begin (core-apply-transaction "agent" 0 (list (list 1 2 "X")))
                (undo)
                (core-apply-transaction "agent" 2 (list (list 0 1 "Y")))
                (let ((result (catch #t (lambda () (redo) "applied")
                                      (lambda args "rejected"))))
                  (list (core-buffer-text) (core-buffer-version) result)))')"

assert_eq "coordinates and selection updates are byte based" '("aEz" ((1 2)))' \
    "$(run aéz \
        '(begin (set-selections (list (list 1 3)))
                (replace-selections "E")
                (list (core-buffer-text) (selections)))')"

printf 'phase2 editing kernel: ok\n'
