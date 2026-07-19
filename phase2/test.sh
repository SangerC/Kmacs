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

assert_eq "keymaps resolve redefined commands late" '("first" "second")' \
    "$(run '' \
        '(begin (define-command "demo" (lambda () "first") "live command")
                (map-key "normal" "q" "demo")
                (let ((before (handle-key "q")))
                  (define-command "demo" (lambda () "second") "redefined")
                  (list before (handle-key "q"))))')"

assert_eq "insert mode dispatches unbound keys through Scheme self-insert" \
    '("éx" ((3 3)) "normal" 2)' \
    "$(run '' \
        '(begin (handle-key "i") (handle-key "é") (handle-key "x")
                (handle-key "escape")
                (list (core-buffer-text) (selections) (mode) (core-buffer-version)))')"

assert_eq "stock yank delete and paste use Scheme registers" \
    '("abc" ("b") ((1 2)))' \
    "$(run abc \
        '(begin (set-selections (list (list 0 1))) (handle-key "y")
                (set-selections (list (list 1 2))) (handle-key "d")
                (handle-key "p")
                (list (core-buffer-text) (register "\"") (selections)))')"

assert_eq "hook failures are contained and later hooks still run" \
    '(8 ("first:tab-width" "last:8") ("hook error: option-set"))' \
    "$(run '' \
        '(begin
           (define events (list))
           (define-option "tab-width" 4 (lambda (value) (and (integer? value) (> value 0))))
           (add-hook "option-set" (lambda (name old new)
                                     (set! events (append events (list (string-append "first:" name))))))
           (add-hook "option-set" (lambda args (error (quote broken-hook) "boom")))
           (add-hook "option-set" (lambda (name old new)
                                     (set! events (append events (list (string-append "last:" (number->string new)))))))
           (list (set-option "tab-width" 8) events (messages)))')"

assert_eq "option validation rejects without changing state" '(4 "rejected")' \
    "$(run '' \
        '(begin
           (define-option "tab-width" 4 (lambda (value) (and (integer? value) (> value 0))))
           (let ((result (catch #t (lambda () (set-option "tab-width" 0) "applied")
                                (lambda args "rejected"))))
             (list (option "tab-width") result)))')"

assert_eq "image loading is runtime-relative" '"ok"' \
    "$(cd .. && phase2/bin/kmacs-core phase2/kmacs.scm '' \
        '(begin (define-command "cwd-proof" (lambda () "ok")) (execute-command "cwd-proof"))')"

assert_eq "character movement preserves UTF-8 byte boundaries" \
    '(((3 1)) ("é") ((1 3)))' \
    "$(run aéx \
        '(begin (set-selections (list (list 1 1)))
                (handle-key "l") (handle-key "H")
                (list (selections) (selected-texts) (selection-ranges)))')"

assert_eq "line motions are Scheme policy over byte coordinates" \
    '(((4 4)) ((7 7)))' \
    "$(run 'abc
def' \
        '(begin (set-selections (list (list 5 5)))
                (handle-key "0")
                (let ((start (selections)))
                  (handle-key "$")
                  (list start (selections))))')"

assert_eq "selection then operator composes through independent commands" \
    '("one " ("two") ((4 4)) 1)' \
    "$(run 'one two' \
        '(begin (handle-key "w") (handle-key "w") (handle-key "d")
                (list (core-buffer-text) (register "\"")
                      (selections) (core-buffer-version)))')"

assert_eq "word selection works across Unicode and punctuation" '((4 7) "β2")' \
    "$(run 'α, β2!' \
        '(begin (set-selections (list (list 2 2)))
                (select-next-word)
                (list (car (selection-ranges)) (car (selected-texts))))')"

printf 'phase2 scheme editor: ok\n'
