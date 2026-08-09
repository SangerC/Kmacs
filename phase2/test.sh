#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
phase2_dir=$(pwd)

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

assert_eq "stale disjoint edit rebases through multiple transactions" \
    '("Xaaa BBB!" 3)' \
    "$(run 'aaa bbb' \
        '(begin
           (core-apply-transaction "other" 0 (list (list 0 0 "X")))
           (core-apply-transaction "other" 1 (list (list 8 8 "!")))
           (core-rebase-transaction "agent" 0 (list (list 4 7 "BBB")))
           (list (core-buffer-text) (core-buffer-version)))')"

assert_eq "rebase rejects overlap without partial mutation" \
    '("aaa CCC" 1 "rejected")' \
    "$(run 'aaa bbb' \
        '(begin
           (core-apply-transaction "other" 0 (list (list 4 7 "CCC")))
           (let ((result
                   (catch #t
                     (lambda ()
                       (core-rebase-transaction "agent" 0
                                                (list (list 0 3 "AAA")
                                                      (list 4 7 "BBB")))
                       "applied")
                     (lambda error "rejected"))))
             (list (core-buffer-text) (core-buffer-version) result)))')"

assert_eq "insertion inside a stale target is a conflict" \
    '("abXcdef" 1 "rejected")' \
    "$(run abcdef \
        '(begin
           (core-apply-transaction "other" 0 (list (list 2 2 "X")))
           (let ((result
                   (catch #t
                     (lambda () (core-rebase-transaction "agent" 0
                                  (list (list 1 4 "BCD"))) "applied")
                     (lambda error "rejected"))))
             (list (core-buffer-text) (core-buffer-version) result)))')"

large_buffer=$(python3 -c 'print("a" * 4096, end="")')
assert_eq "persistent rope structurally shares retained snapshots" \
    '("aXa" #t 2 "aXa")' \
    "$(run "$large_buffer" \
        '(begin
           (core-apply-transaction "agent" 0 (list (list 2048 2048 "X")))
           (let* ((before-undo (core-buffer-slice 2047 2050))
                  (statistics (core-storage-stats))
                  (shared (< (caddr statistics) 5000))
                  (snapshots (cadddr statistics)))
             (undo) (redo)
             (list before-undo shared snapshots
                   (core-buffer-slice 2047 2050))))')"

assert_eq "buffer forks share their root then diverge independently" \
    '(#t "Xaaa" 1 "aaaa" 0)' \
    "$(run "$large_buffer" \
        '(let ((bytes-before (caddr (core-storage-stats))))
           (fork-buffer "proposal")
           (let ((shared (= bytes-before (caddr (core-storage-stats)))))
             (replace-selection 0 1 "X")
             (let ((fork-text (core-buffer-slice 0 4))
                   (fork-version (core-buffer-version)))
               (switch-buffer "*scratch*")
               (list shared fork-text fork-version
                     (core-buffer-slice 0 4) (core-buffer-version))))))')"

assert_eq "proposal branches stay inert and rebase on acceptance" \
    '("abc def" "ABC def" "ABC DEF" 2 () ("*scratch*"))' \
    "$(run 'abc def' \
        '(begin
           (propose-edits "agent-change" "agent" (list (list 0 3 "ABC")))
           (let ((before (core-buffer-text)))
             (switch-buffer "agent-change")
             (let ((preview (core-buffer-text)))
               (switch-buffer "*scratch*")
               (core-apply-transaction "human" 0 (list (list 4 7 "DEF")))
               (accept-proposal "agent-change")
               (list before preview (core-buffer-text) (core-buffer-version)
                     (proposal-names) (core-buffer-names)))))')"

assert_eq "rejecting a proposal never mutates its source" '("abc" () ("*scratch*"))' \
    "$(run abc \
        '(begin (propose-edits "discard" "agent" (list (list 0 1 "X")))
                (reject-proposal "discard")
                (list (core-buffer-text) (proposal-names) (core-buffer-names)))')"

assert_eq "conflicting acceptance keeps proposal and restores caller view" \
    '("conflict" "other" ("collision") "Hbc")' \
    "$(run abc \
        '(begin
           (propose-edits "collision" "agent" (list (list 0 1 "X")))
           (core-buffer-create "other" "view")
           (core-apply-transaction "human" 0 (list (list 0 1 "H")))
           (switch-buffer "other")
           (let ((result (catch #t (lambda () (accept-proposal "collision") "accepted")
                                     (lambda failure "conflict"))))
             (let ((view (core-buffer-name)) (pending (proposal-names)))
               (switch-buffer "*scratch*")
               (list result view pending (core-buffer-text)))))')"

assert_eq "proposal ghosts rebase without changing source bytes" \
    '((("p" "agent" 2 3 "B" #f)) "Xabc" 1)' \
    "$(run abc \
        '(begin
           (propose-edits "p" "agent" (list (list 1 2 "B")))
           (core-apply-transaction "human" 0 (list (list 0 0 "X")))
           (list (proposal-overlays) (core-buffer-text) (core-buffer-version)))')"

assert_eq "conflicting proposal ghosts preserve changed source text" \
    '((("p" "agent" 0 0 "X" #t)) "Hbc" 1)' \
    "$(run abc \
        '(begin
           (propose-edits "p" "agent" (list (list 0 1 "X")))
           (core-apply-transaction "human" 0 (list (list 0 1 "H")))
           (list (proposal-overlays) (core-buffer-text) (core-buffer-version)))')"

assert_eq "accept all preflights then applies proposals bottom-up with authorship" \
    '(("left" "right") "AbcdeF" ((1 "agent-b" "edit") (2 "agent-a" "edit")) ())' \
    "$(run abcdef \
        '(begin
           (propose-edits "left" "agent-a" (list (list 0 1 "A")))
           (propose-edits "right" "agent-b" (list (list 5 6 "F")))
           (let ((accepted (accept-proposals)))
             (list accepted (core-buffer-text)
                   (map (lambda (change) (list (car change) (cadr change) (caddr change)))
                        (core-changes-since 0))
                   (proposal-names))))')"

assert_eq "accept all rejects cross-proposal overlap before any commit" \
    '("conflict" "abcdef" 0 ("first" "second"))' \
    "$(run abcdef \
        '(begin
           (propose-edits "first" "agent-a" (list (list 1 3 "X")))
           (propose-edits "second" "agent-b" (list (list 2 4 "Y")))
           (let ((result (catch #t (lambda () (accept-proposals) "accepted")
                                  (lambda failure "conflict"))))
             (list result (core-buffer-text) (core-buffer-version) (proposal-names))))')"

assert_eq "reject all withdraws only current-buffer proposals without mutation" \
    '(("one" "two") "abc" 0 ())' \
    "$(run abc \
        '(begin
           (propose-edits "one" "agent" (list (list 0 1 "A")))
           (propose-edits "two" "agent" (list (list 2 3 "C")))
           (list (reject-proposals) (core-buffer-text) (core-buffer-version)
                 (proposal-names)))')"

assert_eq "invalid proposal input creates no branch" \
    '("rejected" "*scratch*" ("*scratch*") ())' \
    "$(run abc \
        '(let ((result
                 (catch #t
                   (lambda ()
                     (propose-edits "invalid" "agent"
                                    (list (list 0 2 "X") (list 1 3 "Y")))
                     "created")
                   (lambda failure "rejected"))))
           (list result (core-buffer-name) (core-buffer-names) (proposal-names)))')"

assert_eq "named buffers keep independent text versions and history" \
    '(("*scratch*" "notes") "root" 0 "Note!" 1)' \
    "$(run root \
        '(begin
           (core-buffer-create "notes" "note")
           (switch-buffer "notes")
           (core-apply-transaction "agent" 0 (list (list 0 1 "N") (list 4 4 "!")))
           (switch-buffer "*scratch*")
           (let ((root-text (core-buffer-text)) (root-version (core-buffer-version)))
             (switch-buffer "notes")
             (list (core-buffer-names) root-text root-version
                   (core-buffer-text) (core-buffer-version))))')"

file_buffer_test=$(mktemp)
printf 'alpha\nbeta\n' > "$file_buffer_test"
assert_eq "file buffers open once, track edits, and save atomically" \
    "(\"$file_buffer_test\" \"$file_buffer_test\" #f #t \"$file_buffer_test\" #f (\"*scratch*\" \"$file_buffer_test\"))" \
    "$(run '' \
        "(begin
           (open-file \"$file_buffer_test\")
           (let ((name (core-buffer-name)) (path (core-buffer-path))
                 (clean (core-buffer-modified?)))
             (replace-selection 0 5 \"ALPHA\")
             (let ((dirty (core-buffer-modified?)) (saved (save-buffer)))
               (open-file \"$file_buffer_test\")
               (list name path clean dirty saved (core-buffer-modified?)
                     (core-buffer-names)))))")"
assert_eq "saved file contains edited bytes" 'ALPHA
beta' "$(sed -n '1,2p' "$file_buffer_test")"
rm -f "$file_buffer_test"

reload_file_test=$(mktemp)
reload_journal_test=$reload_file_test.wal
printf 'alpha' > "$reload_file_test"
assert_eq "disk reload is authored, journaled, and refuses dirty buffers" \
    '("rejected" "BETA" 2 #t ((1 "disk" "reload" ((0 5 "beta"))) (2 "human" "edit" ((0 4 "BETA")))) "BETA" 2 ((1 "disk" "reload") (2 "human" "edit")))' \
    "$(run '' \
        "(begin
           (open-file \"$reload_file_test\")
           (journal-enable \"$reload_journal_test\")
           (system \"printf beta > $reload_file_test\")
           (reload-buffer)
           (core-apply-transaction \"human\" 1 (list (list 0 4 \"BETA\")))
           (system \"printf gamma > $reload_file_test\")
           (let ((result (catch #t (lambda () (reload-buffer) \"reloaded\")
                                      (lambda failure \"rejected\")))
                 (text (core-buffer-text)) (version (core-buffer-version))
                 (dirty (core-buffer-modified?)) (changes (core-changes-since 0)))
             (journal-disable)
             (switch-buffer \"*scratch*\")
             (journal-recover \"$reload_journal_test\" \"recovered-reload\")
             (list result text version dirty changes
                   (core-buffer-text) (core-buffer-version)
                   (map (lambda (entry) (list (car entry) (cadr entry) (caddr entry)))
                        (core-changes-since 0)))))")"
rm -f "$reload_file_test" "$reload_journal_test"

assert_eq "undo and redo restore snapshots but advance versions" \
    '("aXc" 3 ((1 "agent" "edit") (2 "human" "undo") (3 "human" "redo")))' \
    "$(run abc \
        '(begin (core-apply-transaction "agent" 0 (list (list 1 2 "X")))
                (undo "human")
                (redo "human")
                (list (core-buffer-text) (core-buffer-version) (core-transactions)))')"

# Undo and redo restore a whole snapshot, but they report only what actually
# CHANGED: bytes the two snapshots share at each end are skipped. Here "abcdef"
# and "XbcYYf" share the trailing "f", so it is outside the delta.
assert_eq "change stream retains exact replacement bytes in commit order" \
    '((1 "agent" "edit" ((0 1 "X") (3 5 "YY"))) (2 "human" "undo" ((0 5 "abcde"))) (3 "human" "redo" ((0 5 "XbcYY"))))' \
    "$(run abcdef \
        '(begin
           (core-apply-transaction "agent" 0
                                   (list (list 0 1 "X") (list 3 5 "YY")))
           (undo "human")
           (redo "human")
           (core-changes-since 0))')"

# the undo of a one-byte edit reports a one-byte change: the exact inverse of
# what was applied, which is what an incremental consumer wants
assert_eq "changes-since is exclusive and scoped to the current buffer" \
    '(((2 "human" "undo" ((1 2 "b")))) ())' \
    "$(run abc \
        '(begin
           (core-apply-transaction "agent" 0 (list (list 1 2 "X")))
           (undo "human")
           (core-buffer-create "quiet" "untouched")
           (let ((scratch-tail (core-changes-since 1)))
             (switch-buffer "quiet")
             (list scratch-tail (core-changes-since 0))))')"

assert_eq "author activity counts edits and sorts by latest version" \
    '(("agent" 2 3) ("human" 1 2))' \
    "$(run abc \
        '(begin
           (core-apply-transaction "agent" 0 (list (list 0 0 "A")))
           (core-apply-transaction "human" 1 (list (list 1 1 "H")))
           (core-apply-transaction "agent" 2 (list (list 2 2 "G")))
           (author-stats))')"

assert_eq "author activity is scoped to the current named buffer" \
    '((("agent" 1 1)) ())' \
    "$(run abc \
        '(begin
           (core-apply-transaction "agent" 0 (list (list 0 1 "A")))
           (core-buffer-create "quiet-activity" "none")
           (let ((scratch (author-stats)))
             (switch-buffer "quiet-activity")
             (list scratch (author-stats))))')"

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

assert_eq "typed register lanes keep copy text and a named mark at one address" \
    '("XXabcdef" ((4 6) (8 7)) ("COPY") "normal")' \
    "$(run abcdef \
        '(begin
           (set-register "a" (list "COPY"))
           (set-raw-selections (list (list 2 4) (list 6 5)))
           (handle-key "\"") (handle-key "a") (handle-key "Z")
           (set-selections (list (list 0 0))) (insert-text "XX")
           (handle-key "\"") (handle-key "a") (handle-key "z")
           (list (core-buffer-text) (selections) (register "a") (mode)))')"

assert_eq "global named marks jump across buffers and restore selection sets" \
    '("*scratch*" ((1 3)) "a")' \
    "$(run alpha \
        '(begin
           (core-buffer-create "other" "beta")
           (set-selections (list (list 1 3)))
           (handle-key "\"") (handle-key "a") (handle-key "Z")
           (switch-buffer "other")
           (handle-key "\"") (handle-key "a") (handle-key "z")
           (list (core-buffer-name) (selections) (jget (mark "a") "id")))')"

assert_eq "default mark uses Kakoune Z and z without replacing its copy lane" \
    '("XXabcdef" ((4 6)) ("COPY") "^")' \
    "$(run abcdef \
        '(begin
           (set-register "^" (list "COPY"))
           (set-selections (list (list 2 4))) (handle-key "Z")
           (set-selections (list (list 0 0))) (insert-text "XX")
           (handle-key "z")
           (list (core-buffer-text) (selections) (register "^")
                 (jget (mark "^") "id")))')"

# Marks use Z/z rather than Vim's m/'. `m` IS bound -- to bracket matching,
# which is what it means in the Kakoune lineage -- so what this pins is that
# marks did not claim it, and that the quote alias was never installed.
assert_eq "marks do not install Vim-style normal-mode aliases" \
    '("select-matching-bracket" #f)' \
    "$(run '' \
        '(list (key-binding "normal" "m")
               (key-binding "normal" (string (integer->char 39))))')"

assert_eq "mark endpoints inside replaced text collapse to the replacement start" \
    '("aQf" ((1 1)))' \
    "$(run abcdef \
        '(begin
           (set-selections (list (list 3 3)))
           (handle-key "\"") (handle-key "b") (handle-key "Z")
           (set-selections (list (list 1 5))) (replace-selections "Q")
           (jump-mark "b")
           (list (core-buffer-text) (selections)))')"

assert_eq "choosing an unnamed mark from the picker jumps to its buffer" \
    '("*scratch*" ((2 2)) "normal")' \
    "$(run alpha \
        '(begin
           (set-selections (list (list 2 2)))
           (set-unnamed-mark)
           (core-buffer-create "other" "beta") (switch-buffer "other")
           (open-mark-picker) (picker-choose)
           (list (core-buffer-name) (selections) (mode)))')"

assert_eq "unnamed marks appear in the mark-filtered buffer-grouped picker" \
    '(3 #t #t #t 4 "picker")' \
    "$(run alpha \
        '(begin
           (handle-key " ") (handle-key "Z")
           (core-buffer-create "other" "beta") (switch-buffer "other")
           (handle-key " ") (handle-key "Z")
           (handle-key "\"") (handle-key "c") (handle-key "Z")
           (set-register "x" (list "copied"))
           (handle-key " ") (handle-key "z")
           (let ((labels (picker-items)))
             (let ((mark-count (length labels))
                   (first-buffer? (if (string-position "[mark] *scratch*:1" (car labels)) #t #f))
                   (second-buffer? (if (string-position "[mark] other:1" (cadr labels)) #t #f))
                   (marks-only? (all? (lambda (label) (not (string-position "[copy]" label))) labels)))
               (close-picker) (open-register-picker "all")
               (list mark-count first-buffer? second-buffer? marks-only?
                     (length (picker-items)) (mode)))))')"

assert_eq "Space quote opens copy registers and choosing uses ordinary paste" \
    '(("[copy] a  1 value(s)") "COPYbc" ((0 4)) "normal")' \
    "$(run abc \
        '(begin
           (set-register "a" (list "COPY"))
           (set-selections (list (list 0 1)))
           (handle-key " ") (handle-key "\"")
           (let ((labels (picker-items)))
             (picker-choose)
             (list labels (core-buffer-text) (selections) (mode))))')"

assert_eq "investigation graph renders nested typed relations without core hierarchy" \
    '(3 2 1 #t "investigation")' \
    "$(run alpha \
        '(begin
           (let* ((root (investigation-create "Request path"))
                  (location (investigation-add-current "handle_request"))
                  (reference (investigation-add-child
                               location "reference" "parse_headers"
                               (list (cons "buffer" "*scratch*")
                                     (cons "path" #f)
                                     (cons "selections" (list (list 1 3)))))))
             (investigation-open root)
             (list (length (investigation-nodes))
                   (length (investigation-relations))
                   (length (investigation-children location))
                   (if (string-position "    ├─ parse_headers  [reference]"
                                        (core-buffer-text)) #t #f)
                   (mode))))')"

assert_eq "investigation nodes jump to their saved source selection" \
    '("source" ((1 4)) "normal")' \
    "$(run alpha \
        '(begin
           (core-buffer-create "source" "abcdef")
           (let* ((root (investigation-create "Trace"))
                  (node (investigation-add-child
                          root "reference" "callee"
                          (list (cons "buffer" "source") (cons "path" #f)
                                (cons "selections" (list (list 1 4)))))))
             (investigation-open root)
             (investigation-move 1)
             (investigation-visit-selected)
             (list (core-buffer-name) (selections) (mode))))')"

assert_eq "sidecar notes remain mutable and attached to their graph node" \
    '("remember this" "remember this" 1 "normal")' \
    "$(run alpha \
        '(begin
           (let* ((root (investigation-create "Review"))
                  (node (investigation-add-current "alpha")))
             (investigation-note node)
             (insert-text "remember this")
             (let ((first (core-buffer-text)))
               (switch-buffer "*scratch*")
               (investigation-note node)
               (list first (core-buffer-text)
                     (length (investigation-filter
                               (lambda (relation)
                                 (string=? "annotates" (jget relation "type")))
                               (investigation-relations)))
                     (mode)))))')"

assert_eq "durable sidecars recover repository-relative anchors across worktrees" \
    '(#t #t #t "persisted review" "repository")' \
    "$(run alpha \
        '(begin
           (define stored (list))
           (set-sidecar-note-storage-providers
             (lambda (key) (get-entry key stored))
             (lambda (key payload) (set! stored (put-entry key payload stored)) #t))
           (define (workspace--git directory arguments)
             (cond ((string=? arguments "rev-parse --show-toplevel")
                    (if (string-position "worktree-b" directory)
                        "/repo/worktree-b" "/repo/worktree-a"))
                   ((string=? arguments "rev-parse --path-format=absolute --git-common-dir")
                    "/repo/.git")
                   (else #f)))
           (set-workspace-id "review-space")
           (let* ((first (investigation-create-node
                           "location" "same file"
                           (list (cons "buffer" "src/a.c")
                                 (cons "path" "/repo/worktree-a/src/a.c")
                                 (cons "selections" (list (list 4 4))))))
                  (workspace-id-a (sidecar-note-identity first "workspace"))
                  (repo-id-a (sidecar-note-identity first "repository")))
             (investigation-note (jget first "id") "repository")
             (insert-text "persisted review")
             (sidecar-note-save-current)
             (set! *investigation-nodes* (list))
             (set! *investigation-relations* (list))
             (let* ((second (investigation-create-node
                              "location" "same file"
                              (list (cons "buffer" "src/a.c")
                                    (cons "path" "/repo/worktree-b/src/a.c")
                                    (cons "selections" (list (list 4 4))))))
                    (workspace-id-b (sidecar-note-identity second "workspace"))
                    (repo-id-b (sidecar-note-identity second "repository")))
               (investigation-note (jget second "id") "repository")
               (list (equal? workspace-id-a workspace-id-b)
                     (equal? repo-id-a repo-id-b)
                     (= 1 (length stored))
                     (core-buffer-text)
                     (jget (investigation-node
                             (jget (car (investigation-relations)) "target"))
                           "scope")))))')"

assert_eq "persistent investigations import fresh identities and relocate worktree paths" \
    '(1 #t "/repo/worktree-b/src/a.c" ((7 9)) 2 1)' \
    "$(run alpha \
        '(begin
           (define stored (list))
           (set-sidecar-note-storage-providers
             (lambda (key) (get-entry key stored))
             (lambda (key payload) (set! stored (put-entry key payload stored)) #t))
           (define (workspace--git directory arguments)
             (cond ((string=? arguments "rev-parse --show-toplevel")
                    (if (string-position "worktree-b" directory)
                        "/repo/worktree-b" "/repo/worktree-a"))
                   ((or (string=? arguments "rev-parse --path-format=absolute --git-common-dir")
                        (string=? arguments "rev-parse --git-common-dir"))
                    "/repo/.git")
                   ((string=? arguments "rev-parse --abbrev-ref HEAD") "agent")
                   (else #f)))
           (set! *workspace-roots* (list "/repo/worktree-a"))
           (let* ((root (investigation-create "Call graph"))
                  (location (investigation-add-child
                              root "location" "callee"
                              (list (cons "buffer" "src/a.c")
                                    (cons "path" "/repo/worktree-a/src/a.c")
                                    (cons "selections" (list (list 7 9))))))
                  (old-root root)
                  (version (jget (json-parse (investigation-export)) "version")))
             (investigation-save "repository")
             (set! *investigation-nodes* (list))
             (set! *investigation-relations* (list))
             (set! *investigation-roots* (list))
             (set! *workspace-roots* (list "/repo/worktree-b"))
             (let* ((new-root (investigation-load "Call graph" "repository"))
                    (child (investigation-node (car (investigation-children new-root)))))
               (list version (not (string=? old-root new-root))
                     (jget child "path") (jget child "selections")
                     (length (investigation-nodes))
                     (length (investigation-relations))))))')"

assert_eq "ibuffer visits buffers and composes with investigation sidecars" \
    '(#t "notes" "note" 1 "*note:buffer-2*")' \
    "$(run alpha \
        '(begin
           (core-buffer-create "notes" "note")
           (let ((count (ibuffer-open)))
             (ibuffer-select-buffer "notes")
             (let ((listed? (if (member "notes" (map car (get-entry (ibuffer-owner) *ibuffer-rows*))) #t #f)))
               (ibuffer-add-to-investigation)
               (ibuffer-note)
               (let ((note-buffer (core-buffer-name)))
                 (switch-buffer "notes")
                 (list listed? (core-buffer-name) (core-buffer-text)
                       (length (investigation-children (investigation-active-root)))
                       note-buffer)))))')"

assert_eq "default ibuffer projection groups workspace repository external and internal" \
    '(("Workspace: kmacs" "External" "Internal") "Repository: Kmacs" "buffer" "buffer" "buffer")' \
    "$(run '' \
        '(begin
           (set-workspace-id "kmacs")
           (let* ((root (path-parent (git--chomp (cadr (core-capture "pwd"))))))
             (add-workspace-root root)
             (let* ((nodes (ibuffer-workspace-provider
                           (list (list "readme" #f (string-append root "/README.md"))
                                 (list "outside" #f "/tmp/outside.c")
                                 (list "scratch" #f #f))))
                  (workspace (car nodes)))
             (list (map (lambda (node) (jget node "label")) nodes)
                   (jget (car (jget workspace "children")) "label")
                   (jget (car (jget (car (jget workspace "children")) "children")) "kind")
                   (jget (car (jget (cadr nodes) "children")) "kind")
                   (jget (car (jget (caddr nodes) "children")) "kind")))))')"

assert_eq "ibuffer providers switch views and graph-backed custom groups stay explicit" \
    '("custom" "Review set" "notes" #t)' \
    "$(run alpha \
        '(begin
           (core-buffer-create "notes" "note")
           (ibuffer-open)
           (let ((group (ibuffer-custom-group-create "Review set")))
             (ibuffer-custom-group-add group "notes")
             (ibuffer-set-grouping "custom")
             (let* ((entries (get-entry (ibuffer-owner) *ibuffer-entries*))
                    (group-node (cadar entries))
                    (buffer-node (cadadr entries)))
               (list (ibuffer-grouping) (jget group-node "label")
                     (jget buffer-node "label")
                     (if (investigation-node group) #t #f)))))')"

assert_eq "ibuffer group headers collapse without changing the buffer registry" \
    '(3 1 0)' \
    "$(run alpha \
        '(begin
           (core-buffer-create "notes" "note")
           (ibuffer-open)
           (let ((before (length (get-entry (ibuffer-owner) *ibuffer-entries*)))
                 (buffers (length (core-buffer-names))))
             (ibuffer-toggle-group)
             (list before
                   (length (get-entry (ibuffer-owner) *ibuffer-entries*))
                   (- (length (core-buffer-names)) buffers))))')"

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

# Indentation works from the selections like every other operator, so the lines
# it touches are the lines the selections touch, and each command is ONE
# transaction — a block indent is undone by a single u.
assert_eq "indent rewrites every selected line in one transaction" \
    '(2 1 "    aa
    bb
cc")' \
    "$(run 'aa
bb
cc' '(begin (set-selections (list (list 0 5)))
             (list (indent-selections) (core-buffer-version) (core-buffer-text)))')"

# the affected block stays selected, so the operator repeats rather than drifts
assert_eq "repeating indent acts on the same block" \
    '"        aa
        bb"' \
    "$(run 'aa
bb' '(begin (set-selections (list (list 0 4))) (handle-key ">") (handle-key ">")
             (core-buffer-text))')"

assert_eq "dedent reverses indent" '"aa
bb"' \
    "$(run 'aa
bb' '(begin (set-selections (list (list 0 4))) (handle-key ">") (handle-key "<")
             (core-buffer-text))')"

assert_eq "dedent removes a single leading tab" '(1 "xy")' \
    "$(run '	xy' '(begin (set-selections (list (list 0 0)))
                          (list (dedent-selections) (core-buffer-text)))')"

assert_eq "dedenting an unindented line commits nothing" '(0 "abc" 0)' \
    "$(run abc '(begin (set-selections (list (list 0 0)))
                        (list (dedent-selections) (core-buffer-text) (core-buffer-version)))')"

# line selection composes with indent without either knowing about the other
assert_eq "x then > indents the selected line" '"one
    two"' \
    "$(run 'one
two' '(begin (set-selections (list (list 4 4))) (handle-key "x") (handle-key ">")
              (core-buffer-text))')"

# Line commenting keys off a per-filetype token: a parser can say where a
# comment IS but not which token creates one, and a buffer mid-edit is often
# unparseable anyway. Like indent it works from the selections, in one
# transaction, and the block-level decision keeps a mixed block from flip-flopping.
comment_tmp=$(mktemp -d)
printf 'int a;\nint b;\n' > "$comment_tmp/x.c"
assert_eq "commenting rewrites the block in one transaction" \
    '(2 1 "// int a;
// int b;
")' \
    "$(run '' "(begin (open-file \"$comment_tmp/x.c\") (set-selections (list (list 0 8)))
                      (let ((count (toggle-comment)) (version (core-buffer-version)))
                        (list count version (core-buffer-text))))")"

assert_eq "commenting then uncommenting restores the text exactly" \
    '(2 "int a;
int b;
")' \
    "$(run '' "(begin (open-file \"$comment_tmp/x.c\") (set-selections (list (list 0 8)))
                      (toggle-comment) (set-selections (list (list 0 12)))
                      (list (toggle-comment) (core-buffer-text)))")"

printf '  int a;\n\n  int b;\n' > "$comment_tmp/y.c"
assert_eq "comments align with indentation and skip blank lines" \
    '"  // int a;

  // int b;
"' \
    "$(run '' "(begin (open-file \"$comment_tmp/y.c\") (set-selections (list (list 0 17)))
                      (toggle-comment) (core-buffer-text))")"

# a per-line decision would leave a mixed block oscillating; the block-level one
# comments everything, so the next toggle uncomments everything
printf '// int a;\nint b;\n' > "$comment_tmp/z.c"
assert_eq "a partly commented block is fully commented, not flipped" \
    '"// // int a;
// int b;
"' \
    "$(run '' "(begin (open-file \"$comment_tmp/z.c\") (set-selections (list (list 0 12)))
                      (toggle-comment) (core-buffer-text))")"

printf '(a)\n' > "$comment_tmp/s.scm"
assert_eq "the comment token follows the filetype" '";; (a)
"' \
    "$(run '' "(begin (open-file \"$comment_tmp/s.scm\") (set-selections (list (list 0 0)))
                      (toggle-comment) (core-buffer-text))")"

assert_eq "a filetype with no comment token reports and edits nothing" \
    '(0 "plain" 0 ("no comment token for this filetype"))' \
    "$(run plain '(begin (set-selections (list (list 0 0)))
                          (list (toggle-comment) (core-buffer-text) (core-buffer-version) (messages)))')"
rm -rf "$comment_tmp"

# Fuzzy matching (scm/fuzzy.scm). External finders are interactive terminal
# programs, but this editor is a headless server with separate viewer clients,
# so the integration point is their non-interactive filter mode: the tool RANKS
# and the editor's own picker renders. A built-in matcher is the default so
# fuzzy finding works with no external dependency at all.
assert_eq "fuzzy matching is subsequence based" '(#t #t #f)' \
    "$(run x '(list (fuzzy-match? "fb" "foo/bar.c") (fuzzy-match? "fb" "fooberry")
                     (fuzzy-match? "xz" "foo"))')"

# a match after a separator reads as a word start, which is what makes a path
# rank above an incidental substring
assert_eq "word starts rank above mid-word matches" '("foo/bar.c" "fooberry.c")' \
    "$(run x '(fuzzy-rank "fb" (list "fooberry.c" "foo/bar.c"))')"

assert_eq "consecutive matches outrank scattered ones" '("abc" "a-b-c")' \
    "$(run x '(fuzzy-rank "abc" (list "a-b-c" "abc"))')"

assert_eq "an empty query keeps the list intact and does not shell out" '("b" "a" "c")' \
    "$(run x '(fuzzy-filter "" (list "b" "a" "c"))')"

# grep speaks the provider contract exactly: query as argument, candidates on
# stdin, matches on stdout
assert_eq "a registered external finder does the filtering" '("foo/bar.c" "bartender")' \
    "$(run x '(begin (register-fuzzy-provider "grep -i --")
                      (fuzzy-filter "bar" (list "foo/bar.c" "baz.h" "bartender")))')"

# the provider's ORDER is the ranking we asked for, so it must not be re-sorted;
# the fixture deliberately reverses to prove the editor does not reorder
assert_eq "the external finder's ranking is preserved" '("gamma" "beta" "alpha")' \
    "$(run x "(begin (register-fuzzy-provider \"python3 $PWD/fake-finder.py\")
                      (fuzzy-filter \"a\" (list \"alpha\" \"beta\" \"gamma\")))")"

# an uninstalled tool must degrade, not break the picker
assert_eq "a missing finder falls back to the built-in matcher" '("foo/bar.c")' \
    "$(run x '(begin (register-fuzzy-provider "definitely-not-installed-xyz")
                      (fuzzy-filter "fb" (list "foo/bar.c" "nope")))')"

# exit 1 with no output means "no matches" (what fzf --filter does), which is a
# real answer rather than a reason to fall back
assert_eq "the finder reporting no matches is respected" '()' \
    "$(run x '(begin (register-fuzzy-provider "grep -i --") (fuzzy-filter "zzzz" (list "foo" "bar")))')"

assert_eq "a query cannot escape the shell into the finder command" '()' \
    "$(run x '(begin (register-fuzzy-provider "grep -i --")
                      (fuzzy-filter (string-append "a" (string (integer->char 39)) "; echo hi; #")
                                    (list "x")))')"

# Filtering lives in the picker itself, which is what makes it available
# THROUGHOUT the editor: commands, references, symbols, marks and help all run
# through this one path rather than a bespoke finder widget.
assert_eq "existing navigate-first pickers are unchanged" '("B" "normal")' \
    "$(run x '(begin (define got "none")
                      (open-picker (list (list "alpha" (lambda () (set! got "A")))
                                         (list "beta" (lambda () (set! got "B")))))
                      (handle-key "j") (handle-key "\r") (list got (mode)))')"

assert_eq "slash narrows a picker and enter runs the narrowed item" \
    '("picker-filter" ("beta") "b" "B")' \
    "$(run x '(begin (define got "none")
                      (open-picker (list (list "alpha" (lambda () (set! got "A")))
                                         (list "beta" (lambda () (set! got "B")))
                                         (list "gamma" (lambda () (set! got "G")))))
                      (handle-key "/") (handle-key "b")
                      (list (mode) (picker-items) (picker-query)
                            (begin (handle-key "\r") got)))')"

# key BINDINGS are consulted before a mode default, so filtering needs its own
# mode or typing "j" would move the highlight instead of narrowing
assert_eq "typing in a filter-first picker narrows instead of moving" \
    '("picker-filter" ("foo/bar.c") "fb")' \
    "$(run x '(begin (open-fuzzy-picker (list (list "foo/bar.c" (lambda () 1))
                                              (list "baz.h" (lambda () 2))
                                              (list "readme" (lambda () 3))))
                      (handle-key "f") (handle-key "b")
                      (list (mode) (picker-items) (picker-query)))')"

assert_eq "escape clears the filter without losing the picker" \
    '(("beta") ("alpha" "beta") "picker" #t)' \
    "$(run x '(begin (open-picker (list (list "alpha" (lambda () 1)) (list "beta" (lambda () 2))))
                      (handle-key "/") (handle-key "b")
                      (let ((narrowed (picker-items))) (handle-key "escape")
                        (list narrowed (picker-items) (mode) (picker-open?))))')"

assert_eq "the filter query reaches the render model" \
    '(("beta") 0 "b")' \
    "$(run x '(begin (open-picker (list (list "alpha" (lambda () 1)) (list "beta" (lambda () 2))))
                      (handle-key "/") (handle-key "b")
                      (list (picker-items) (picker-index) (picker-query)))')"

# registering a finder names a program to run, so it is trusted; USING one is
# not, because the command is fixed by that registration and inputs are quoted
assert_eq "agents may filter but not choose the finder command" '(("foo/bar.c") "denied")' \
    "$(run x \
        '(list (eval-string "(fuzzy-filter \"fb\" (list \"foo/bar.c\" \"nope\"))"
                            (capability-environment "readonly"))
               (catch #t (lambda ()
                           (eval-string "(register-fuzzy-provider \"evil\")"
                                        (capability-environment "editor"))
                           "allowed")
                         (lambda error "denied")))')"

# Fuzzy file finding: the candidate SOURCE and the RANKER are both external and
# both optional. The source falls back through a list until one works, so this
# finds files with no git repository and no fd/rg installed.
find_tmp=$(mktemp -d)
mkdir -p "$find_tmp/src"
printf 'x\n' > "$find_tmp/src/main.c"
printf 'y\n' > "$find_tmp/readme.md"
assert_eq "fuzzy file finding narrows on a path abbreviation and opens it" \
    '("src/main.c" "x
")' \
    "$(cd "$find_tmp" && bin="$phase2_dir/bin/kmacs-core"; \
       "$bin" "$phase2_dir/kmacs.scm" '' \
        '(begin (find-file) (handle-key "s") (handle-key "m") (handle-key "c")
                (handle-key "\r") (list (core-buffer-name) (core-buffer-text)))')"
rm -rf "$find_tmp"

assert_eq "open buffers are fuzzy-findable too" '(("notes") "no")' \
    "$(run x '(begin (core-buffer-create "notes" "n") (find-buffer)
                      (handle-key "n") (handle-key "o")
                      (list (picker-items) (picker-query)))')"

# core-capture blocks the event loop, so an unbounded command would freeze
# every client of a session. A deadline turns that into a reportable status.
assert_eq "a captured command that overruns is killed and reported" '(124 "early")' \
    "$(run x '(core-capture "printf early; sleep 30" 300)')"

assert_eq "commands finishing inside the deadline are unaffected" '((3 "hi") (0 "ok"))' \
    "$(run x '(list (core-capture "printf hi; exit 3" 5000) (core-capture "printf ok" 5000))')"

# the shell may fork its own children, so killing only the shell would leave
# the timed-out work running; the whole process group has to go
capture_tmp=$(mktemp -d)
printf '#!/bin/sh\nsleep 47\n' > "$capture_tmp/kmacs_orphan_probe.sh"
chmod +x "$capture_tmp/kmacs_orphan_probe.sh"
run x "(core-capture \"printf early; $capture_tmp/kmacs_orphan_probe.sh\" 300)" >/dev/null
sleep 0.4
if ps -eo args 2>/dev/null | grep -v grep | grep -q kmacs_orphan_probe; then
    printf 'FAIL: a timed-out command left a grandchild running\n' >&2
    exit 1
fi
rm -rf "$capture_tmp"

# Text operators (scm/text-ops.scm) are all the same shape: read the
# selections, compute one replacement each, commit once. Multicursor support
# and single-transaction undo therefore come for free.
assert_eq "case conversion applies to every cursor in one transaction" '(1 "AA BB CC")' \
    "$(run 'aa bb cc' '(begin (select-regex-matches "\\w+") (upcase-selections)
                               (list (core-buffer-version) (core-buffer-text)))')"

assert_eq "swapping case inverts each letter" '"hELLO wORLD"' \
    "$(run 'Hello World' '(begin (set-selections (list (list 0 11))) (swap-case-selections)
                                  (core-buffer-text))')"

# s7 strings are bytes, so a byte-wise upcase would corrupt UTF-8; anything
# above ASCII is left alone rather than mangled
assert_eq "multibyte characters survive case conversion" '"CAFé"' \
    "$(run 'café' '(begin (set-selections (list (list 0 5))) (upcase-selections)
                           (core-buffer-text))')"

assert_eq "surround and unsurround round-trip" '("(abc)" "abc")' \
    "$(run abc '(begin (set-selections (list (list 0 3))) (surround-selections "(")
                        (let ((wrapped (core-buffer-text)))
                          (set-selections (list (list 0 5))) (unsurround-selections)
                          (list wrapped (core-buffer-text))))')"

# stripping ends blindly would eat unrelated characters
assert_eq "unsurround leaves unmatched delimiters alone" '"(abc]"' \
    "$(run '(abc]' '(begin (set-selections (list (list 0 5))) (unsurround-selections)
                            (core-buffer-text))')"

assert_eq "trailing spaces and tabs are stripped from every line" '(2 "a
b
c")' \
    "$(run 'a   
b	
c' '(list (trim-trailing-whitespace) (core-buffer-text))')"

# a clean buffer must not gain a version from a no-op
assert_eq "trimming a clean buffer commits nothing" '(0 0)' \
    "$(run clean '(list (trim-trailing-whitespace) (core-buffer-version))')"

# Window splits (scm/windows.scm) are Scheme policy over the core's single
# current-buffer pointer: the native pointer follows whichever window is
# active, and nothing in the core learns that splits exist.
assert_eq "a client without splits has one window and no stored state" \
    '(1 0 ("*scratch*"))' \
    "$(run abc '(list (window-count) (active-window-index) (window-buffers))')"

# the point of splitting one file is comparing two places in it, so a window
# carries its own cursor rather than sharing the per-buffer one
assert_eq "two windows on one buffer keep independent cursors" '(7 1 7)' \
    "$(run abcdefghij '(begin (set-selections (list (list 1 1))) (split-window)
                               (set-selections (list (list 7 7)))
                               (let ((here (car (car (selections)))))
                                 (next-window)
                                 (let ((there (car (car (selections)))))
                                   (next-window)
                                   (list here there (car (car (selections)))))))')"

assert_eq "windows can show different buffers" \
    '(("*scratch*" "other") "*scratch*")' \
    "$(run aaa '(begin (core-buffer-create "other" "bbbbb")
                        (split-window) (switch-buffer "other")
                        (let ((buffers (window-buffers)))
                          (next-window) (list buffers (core-buffer-name))))')"

# closing re-indexes the list, so the surviving window must not inherit the
# departing buffer
assert_eq "closing a window lands on the surviving one" '(1 1 "*scratch*" ("*scratch*"))' \
    "$(run aaa '(begin (core-buffer-create "other" "bbbbb")
                        (split-window) (switch-buffer "other")
                        (list (close-window) (window-count) (core-buffer-name) (window-buffers)))')"

assert_eq "the only window cannot be closed" '(#f 1 ("cannot close the only window"))' \
    "$(run abc '(list (close-window) (window-count) (messages))')"

assert_eq "only-window collapses to the active window" '(3 1 ("other"))' \
    "$(run aaa '(begin (core-buffer-create "other" "bbbbb")
                        (split-window) (switch-buffer "other") (split-window)
                        (list (window-count) (only-window) (window-buffers)))')"

# rendering makes each window active in turn, so it must put the client back
# exactly where it was
assert_eq "rendering every window leaves the client untouched" \
    '(("other" ((5 5)) 1) ("other" ((5 5)) 1))' \
    "$(run scratchtext '(begin (core-buffer-create "other" "othertext")
                                (set-selections (list (list 2 2))) (split-window)
                                (switch-buffer "other") (set-selections (list (list 5 5)))
                                (let ((before (list (core-buffer-name) (selections) (active-window-index))))
                                  (render-windows 4096)
                                  (list before (list (core-buffer-name) (selections)
                                                     (active-window-index)))))')"

assert_eq "ctrl-w s splits through the keymap" '(2 "window")' \
    "$(run abc '(begin (handle-key "\x17;")
                        (let ((prefix (mode))) (handle-key "s")
                          (list (window-count) prefix)))')"

assert_eq "ctrl-w v splits side by side through the keymap" '(2 "window")' \
    "$(run abc '(begin (handle-key "\x17;")
                        (let ((prefix (mode))) (handle-key "v")
                          (list (window-count) prefix)))')"

# Geometry is emitted as FRACTIONS of the client area, because the editor does
# not know how large a terminal is; a viewer that does maps them onto cells.
assert_eq "stacked windows divide the height" '((0 0 1 1/2) (0 1/2 1 1/2))' \
    "$(run abc '(begin (split-window)
                        (layout-rectangles (window-layout) 0 0 1 1))')"

assert_eq "side by side windows divide the width" '((0 0 1/2 1) (1/2 0 1/2 1))' \
    "$(run abc '(begin (split-window-beside)
                        (layout-rectangles (window-layout) 0 0 1 1))')"

# a split subdivides ITS OWN space, not the screen: splitting the right half
# stacked has to leave the left half full height
assert_eq "a nested split subdivides its own window" \
    '((0 0 1/2 1) (1/2 0 1/2 1/2) (1/2 1/2 1/2 1/2))' \
    "$(run abc '(begin (split-window-beside) (split-window)
                        (layout-rectangles (window-layout) 0 0 1 1))')"

# Line numbers need the ABSOLUTE line of the slice start: the viewer is handed
# a cursor-centred byte window, so it can see how many lines are in the slice
# but not how many came before it.
assert_eq "line-index-at counts the lines before an offset" '(0 0 1 1 3)' \
    "$(run 'a
b
c
d' '(list (line-index-at 0) (line-index-at 1) (line-index-at 2)
          (line-index-at 3) (line-index-at 6))')"

assert_eq "line numbers are off until asked for" '(#f #t)' \
    "$(run abc '(let ((before (option "line-numbers")))
                  (set-option "line-numbers" #t)
                  (list before (option "line-numbers")))')"

assert_eq "the option rejects a non-boolean" '#t' \
    "$(run abc '(catch #t (lambda () (set-option "line-numbers" "yes") #f)
                          (lambda failure #t))')"

# Wrapping is on by default: a line wider than the terminal has to go
# somewhere, and truncating hides text that is really there.
assert_eq "wrapping is on until turned off" '(#t #f #t)' \
    "$(run abc '(let ((before (option "wrap")))
                  (set-option "wrap" #f)
                  (let ((json (render-view-window 64)))
                    (list before (option "wrap")
                          (and (string-position "\"wrap\":false" json) #t))))')"

# Where a window has scrolled to is the viewer's state -- only it knows how
# tall it is -- but which key means "recentre" is editor policy. The editor
# therefore bumps a serial rather than commanding a scroll, and a serial rather
# than a flag so that rendering the same frame twice does not recentre twice.
assert_eq "recentring bumps a serial the viewer can act on once" '(0 1 2 2)' \
    "$(run abc '(list (recenter-serial) (recenter) (recenter) (recenter-serial))')"

# textLine is the line of the SLICE START, not of the cursor -- that is the
# number the viewer has no way to work out for itself. A radius small enough to
# push the slice off byte zero is what makes this test mean anything.
assert_eq "the render model carries what the viewer needs to scroll" '(#t #t #t #t)' \
    "$(run 'a
b
c' '(begin (set-selections (list (list 4 4)))
            (recenter)
            (let ((json (render-view-window 2)))
              (list (and (string-position "\"textStart\":2" json) #t)
                    (and (string-position "\"textLine\":1" json) #t)
                    (and (string-position "\"lineNumbers\":false" json) #t)
                    (and (string-position "\"recenterSerial\":1" json) #t))))')"

assert_eq "ctrl-l recentres through the keymap" '1' \
    "$(run abc '(begin (handle-key "\x0c;") (recenter-serial))')"

# Undo restores a whole snapshot, but the CHANGE it represents is usually one
# character. Recording it as a whole-buffer replacement made every undo copy the
# entire buffer into the transaction log -- which is retained for the session,
# so this loop held 27 MB -- and told every incremental consumer that all of the
# buffer changed, forcing a full reparse. The delta now skips the bytes the two
# snapshots share at each end, so it is the exact inverse of the edit undone.
undo_buffer=$(awk 'BEGIN { for (i = 1; i <= 4000; i++) printf "int name_%d = %d;\n", i, i }')
assert_eq "undo records only what changed, not the whole buffer" '60' \
    "$(run "$undo_buffer" '(begin
        (let loop ((k 0))
          (if (= k 60) #t
              (begin (set-selections (list (list 0 0))) (insert-text "x") (loop (+ k 1)))))
        (let loop ((k 0)) (if (= k 60) #t (begin (undo) (loop (+ k 1)))))
        ;; 60 undos of a one-byte insert: 60 bytes of delta text, not 60 buffers
        (let sum ((rest (core-changes-since 0)) (total 0))
          (if (null? rest)
              total
              (sum (cdr rest)
                   (+ total (let inner ((changes (list-ref (car rest) 3)) (n 0))
                              (if (null? changes)
                                  n
                                  (inner (cdr changes)
                                         (+ n (core-byte-length (caddr (car changes)))))))))))))')"

# the delta must stay on character boundaries: consumers translate these bytes
# into line/character positions, and a boundary inside a character is a
# coordinate that does not exist
# stated numerically: the shell mangles multibyte in a comparison, and what
# matters is that both boundaries land between characters and the restore is
# byte-exact. Replacing the 3-byte character at [1,4) with "X" and undoing must
# give back a delta of [1,2) -> 3 bytes, never a boundary inside a character.
assert_eq "an undo delta does not split a multibyte character" '(#t 8 1 2 3)' \
    "$(run 'a世c世' '(let ((original (core-buffer-text)))
        (core-apply-transaction "agent" 0 (list (list 1 4 "X")))
        (undo "human")
        (let ((change (car (cadddr (car (core-changes-since 1))))))
          (list (string=? (core-buffer-text) original)
                (core-buffer-length)
                (car change) (cadr change)
                (core-byte-length (caddr change)))))')"

# and redo is the same shape in the other direction
assert_eq "redo also reports only what changed" '(((1 2 "b")) ((1 2 "X")))' \
    "$(run abc '(begin
        (core-apply-transaction "agent" 0 (list (list 1 2 "X")))
        (undo "human")
        (redo "human")
        (map cadddr (cdr (core-changes-since 0)))))')"

# A primitive whose result grows with the buffer must keep its accumulator
# somewhere the collector can see. A list held only in a C local is invisible
# to the s7 garbage collector, and s7 keeps only recently allocated cells alive
# on its temporaries, so a long enough accumulation gets its own contents freed
# underneath it -- surfacing as <free cell!> entries threaded through a
# well-formed list, and then as a wrong-type error somewhere far away. This
# needs a buffer big enough to force a collection mid-build; on a small one the
# unprotected version passes.
gc_buffer=$(awk 'BEGIN { for (i = 1; i <= 4000; i++) printf "line %d\n", i }')
assert_eq "codepoint records survive collection while the list is built" '0' \
    "$(run "$gc_buffer" '(let outer ((n 0) (bad 0))
        (if (= n 60)
            bad
            (outer (+ n 1)
                   (+ bad (let loop ((rest (core-buffer-codepoints)) (found 0))
                            (cond ((null? rest) found)
                                  ((pair? (car rest)) (loop (cdr rest) found))
                                  (else (loop (cdr rest) (+ found 1)))))))))')"

# JSON has no rationals, so fractions must reach the viewer as decimals
assert_eq "rendered geometry is JSON-safe" '#t' \
    "$(run abc '(begin (split-window-beside)
                        (and (string-position "\"width\":0.5" (render-windows 64)) #t))')"

# Keyboard macros (scm/macros.scm) record the KEY STREAM rather than commands.
# That is the more faithful choice: keys are what handle-key dispatches, so a
# recording captures mode changes and typed text, which are not commands.
assert_eq "a recorded macro replays its edits" '(("w" "d") " bb cc dd" "   dd")' \
    "$(run 'aa bb cc dd' '(begin (set-selections (list (list 0 0)))
                                  (handle-key "q") (handle-key "a")
                                  (handle-key "w") (handle-key "d")
                                  (handle-key "q")
                                  (let ((keys (macro-keys "a")) (once (core-buffer-text)))
                                    (replay-macro "a" 2)
                                    (list keys once (core-buffer-text))))')"

# the key that stops recording is dispatched first, so it must be dropped or
# every macro would end by stopping itself
assert_eq "the stopping key is not part of the macro" '("w" "d")' \
    "$(run 'aa bb' '(begin (handle-key "q") (handle-key "a")
                            (handle-key "w") (handle-key "d") (handle-key "q")
                            (macro-keys "a"))')"

# text typed in insert mode is not a command, which is exactly why keys are
# what gets recorded
assert_eq "insert-mode typing is captured verbatim" '(("i" "H" "i" "escape") "Hix")' \
    "$(run x '(begin (set-selections (list (list 0 0)))
                      (handle-key "q") (handle-key "c")
                      (handle-key "i") (handle-key "H") (handle-key "i") (handle-key "escape")
                      (handle-key "q")
                      (list (macro-keys "c") (core-buffer-text)))')"

assert_eq "the at key replays a macro" '("normal" "  cc")' \
    "$(run 'aa bb cc' '(begin (set-selections (list (list 0 0)))
                               (handle-key "q") (handle-key "b")
                               (handle-key "w") (handle-key "d") (handle-key "q")
                               (handle-key "@") (handle-key "b")
                               (list (mode) (core-buffer-text)))')"

# replaying inside a recording stores the invocation, not the expansion, so a
# macro stays compact instead of inlining whatever it called
assert_eq "replayed keys are not re-recorded" '(("w" "d") ("@" "a"))' \
    "$(run 'aa bb cc dd ee' '(begin (set-selections (list (list 0 0)))
                                     (handle-key "q") (handle-key "a")
                                     (handle-key "w") (handle-key "d") (handle-key "q")
                                     (handle-key "q") (handle-key "b")
                                     (handle-key "@") (handle-key "a") (handle-key "q")
                                     (list (macro-keys "a") (macro-keys "b")))')"

# key dispatch is the hot path, so the observer exists only while recording
assert_eq "the key observer is installed only while recording" '(#f #t #f)' \
    "$(run x '(let ((idle *key-observer*))
                (handle-key "q") (handle-key "a")
                (let ((during *key-observer*))
                  (handle-key "q")
                  (list idle (if during #t #f) *key-observer*)))')"

assert_eq "replaying an empty register reports rather than failing" '(0 ("no macro in @z"))' \
    "$(run x '(list (replay-macro "z") (messages))')"

# The jump list (scm/jumps.scm). Browser semantics: going back from a position
# records it so forward returns there, and a NEW jump discards forward history.
assert_eq "back and forward move between recorded places" '(("other" 4) ("*scratch*" 2) ("other" 4))' \
    "$(run aaaa '(begin (core-buffer-create "other" "bbbbbb")
                         (set-selections (list (list 2 2))) (record-jump)
                         (switch-buffer "other") (set-selections (list (list 4 4)))
                         (let ((away (list (core-buffer-name) (car (car (selections))))))
                           (jump-back)
                           (let ((home (list (core-buffer-name) (car (car (selections))))))
                             (jump-forward)
                             (list away home (list (core-buffer-name) (car (car (selections))))))))')"

assert_eq "repeated back walks the whole chain" '(5 1 5)' \
    "$(run abcdefghij '(begin (set-selections (list (list 1 1))) (record-jump)
                               (set-selections (list (list 5 5))) (record-jump)
                               (set-selections (list (list 9 9)))
                               (let ((a (begin (jump-back) (car (car (selections))))))
                                 (let ((b (begin (jump-back) (car (car (selections))))))
                                   (list a b (begin (jump-forward) (car (car (selections))))))))')"

assert_eq "a new jump discards the forward history" '(#f ("no later jump"))' \
    "$(run abcdefghij '(begin (set-selections (list (list 1 1))) (record-jump)
                               (set-selections (list (list 5 5))) (jump-back)
                               (set-selections (list (list 7 7))) (record-jump)
                               (set-selections (list (list 9 9)))
                               (list (jump-forward) (messages)))')"

assert_eq "an empty jump list reports rather than moving" '(#f ("no jump to go back to"))' \
    "$(run abc '(list (jump-back) (messages))')"

# a recorded position can outlive the text it pointed at
assert_eq "an offset past a shrunken buffer is clamped" '((1 1))' \
    "$(run abcdefghij '(begin (set-selections (list (list 9 9))) (record-jump)
                               (set-selections (list (list 0 10))) (replace-selections "x")
                               (set-selections (list (list 0 0)))
                               (jump-back) (selections))')"

assert_eq "a vanished buffer is reported, not jumped into" '(#f ("buffer is gone: temp"))' \
    "$(run a '(begin (core-buffer-create "temp" "zz") (switch-buffer "temp")
                      (set-selections (list (list 1 1))) (record-jump)
                      (switch-buffer "*scratch*") (core-buffer-delete "temp")
                      (list (jump-back) (messages)))')"

# ordinary motion must not fill the list, or going back means going back one
# character; only long-distance entry points record
assert_eq "ordinary motion records no jump" '(#f)' \
    "$(run 'abc
def' '(begin (handle-key "j") (handle-key "l") (handle-key "w") (list (jump-back)))')"

# Project-wide search (scm/grep.scm). The searcher is external and
# interchangeable like the fuzzy ranker and the file lister, and the parser
# accepts either output shape rather than assuming one tool is installed.
assert_eq "result lines parse from both searcher formats" \
    '(("src/a.c" 12 1 "some text") ("od:d/x.c" 3 9 "hit") ("src/b.c" 2 1 "alpha again") #f)' \
    "$(run x '(list (grep--parse-line "src/a.c:12:some text")
                     (grep--parse-line "od:d/x.c:3:9:hit")
                     (grep--parse-line "./src/b.c:2:1:alpha again")
                     (grep--parse-line "not a result line"))')"

# a path may contain a colon, so the boundary is the first field that is a LINE
# NUMBER rather than simply the first colon
assert_eq "a colon inside a path does not break the split" '("od:d/x.c" 3 9 "hit")' \
    "$(run x '(grep--parse-line "od:d/x.c:3:9:hit")')"

# `path:line:column:text` and `path:line:text` are indistinguishable when the
# TEXT begins with digits and a colon: `grep` reporting `f.c:5:42: warning`
# looks exactly like `rg` reporting a match at column 42, so guessing put the
# cursor 41 columns along and cut "42: " off the front of the preview. The
# searcher declares it now -- the loop always knew which tool it had run.
assert_eq "a searcher declares whether its output carries a column" \
    '(("f.c" 5 42 " warning") ("f.c" 5 1 "42: warning") ("f.c" 5 42 " warning"))' \
    "$(run x '(list (grep--parse-line "f.c:5:42: warning" #t)
                     (grep--parse-line "f.c:5:42: warning" #f)
                     (grep--parse-line "f.c:5:42: warning" (quote guess)))')"
assert_eq "the built-in searchers declare, and a registered one still guesses" \
    '((#t #f) guess)' \
    "$(run x '(list (map cdr *grep-command-templates*)
                    (begin (register-grep-command "ack --nocolor --")
                           (grep--columns (car *grep-command-templates*))))')"

grep_tmp=$(mktemp -d)
mkdir -p "$grep_tmp/src"
printf 'int alpha;\nint beta;\n' > "$grep_tmp/src/a.c"
printf 'no match here\nalpha again\n' > "$grep_tmp/src/b.c"
assert_eq "searching the project reports path, line, column and text" \
    '(("src/a.c" 1 5 "int alpha;") ("src/b.c" 2 1 "alpha again"))' \
    "$(cd "$grep_tmp" && "$phase2_dir/bin/kmacs-core" \
        "$phase2_dir/kmacs.scm" '' '(grep-project "alpha")')"

# choosing a result must land the cursor ON the match, not merely in the file
assert_eq "choosing a result jumps to the matching text" '("src/a.c" "alpha")' \
    "$(cd "$grep_tmp" && "$phase2_dir/bin/kmacs-core" \
        "$phase2_dir/kmacs.scm" '' \
        '(begin (grep-picker "alpha") (handle-key "\r")
                (let ((at (car (car (selection-ranges)))))
                  (list (core-buffer-name) (core-buffer-slice at (+ at 5)))))')"

# results land in the ordinary picker, so they narrow fuzzily for free
assert_eq "results are fuzzy-narrowable like any other picker" '("src/a.c:1  int alpha;")' \
    "$(cd "$grep_tmp" && "$phase2_dir/bin/kmacs-core" \
        "$phase2_dir/kmacs.scm" '' \
        '(begin (grep-picker "alpha") (handle-key "a") (handle-key "c") (picker-items))')"
# the payoff: a long-distance jump is undoable. Recording happens when the
# search is REQUESTED, so the departure point is the one the user was at.
assert_eq "ctrl-o returns from a grep jump and ctrl-i goes back to it" \
    '(("src/a.c" 4) ("*scratch*" 6) ("src/a.c" 4))' \
    "$(cd "$grep_tmp" && "$phase2_dir/bin/kmacs-core" \
        "$phase2_dir/kmacs.scm" 'start buffer' \
        '(begin (set-selections (list (list 6 6)))
                (grep-picker "alpha") (handle-key "\r")
                (let ((landed (list (core-buffer-name) (car (car (selections))))))
                  (handle-key "\x0f;")
                  (let ((home (list (core-buffer-name) (car (car (selections))))))
                    (handle-key "\x09;")
                    (list landed home
                          (list (core-buffer-name) (car (car (selections))))))))')"

# run in the temp tree: searching from the suite's own directory would find the
# pattern in this very file
assert_eq "a pattern with no matches reports and opens nothing" \
    '(0 ("no matches: nothing-here-at-all"))' \
    "$(cd "$grep_tmp" && "$phase2_dir/bin/kmacs-core" \
        "$phase2_dir/kmacs.scm" '' \
        '(list (grep-picker "nothing-here-at-all") (messages))')"
rm -rf "$grep_tmp"

# Discoverability (scm/help.scm) is derived from the live registries, so an
# extension's or a user init file's bindings appear without registering
# anything and documentation cannot drift from behaviour.
assert_eq "a key reports the command it runs and its documentation" \
    '(("delete" "Delete selections and save them.") ("next-line" "Move one line down.") #f)' \
    "$(run x '(list (describe-key "d") (describe-key "j") (describe-key "Q"))')"

assert_eq "control characters get readable labels" '("<space>" "<ret>" "<del>" "d")' \
    "$(run x '(list (key-label " ") (key-label "\r")
                     (key-label (string (integer->char 127))) (key-label "d"))')"

# reached through the extension leader, so these must leave the leader mode
# first or they would describe the leader's own bindings rather than the ones
# the user was just using
assert_eq "the help picker lists normal mode, not the leader" '#t' \
    "$(run x '(begin (handle-key " ") (handle-key "?")
                      (> (length (picker-items)) 20))')"

assert_eq "describing a key reports the normal-mode binding" \
    '("j -> next-line: Move one line down.")' \
    "$(run x '(begin (handle-key " ") (handle-key "h") (handle-key "j") (handle-key "\r")
                      (messages))')"

assert_eq "an unbound key is reported honestly" '("Q is unbound in normal")' \
    "$(run x '(begin (handle-key " ") (handle-key "h") (handle-key "Q") (handle-key "\r")
                      (messages))')"

# the listing is live data, so a user-defined binding shows up in it
assert_eq "a newly bound key appears in the listing" '("zz" "custom" "a custom action")' \
    "$(run x '(begin (define-command "custom" (lambda () 1) "a custom action")
                      (map-key "normal" "zz" "custom")
                      (let loop ((bindings (key-bindings "normal")))
                        (cond ((null? bindings) #f)
                              ((string=? (car (car bindings)) "zz") (car bindings))
                              (else (loop (cdr bindings))))))')"

# The command prompt makes every command reachable without a binding, which
# matters because the registry is open: extensions and a user's init file add
# commands no keymap knows about. Arguments split on spaces.
command_tmp=$(mktemp -d)
printf 'hello world\n' > "$command_tmp/f.txt"
assert_eq "the command prompt opens a file by name" \
    "(\"$command_tmp/f.txt\" \"hello world
\")" \
    "$(run '' "(begin (handle-key \":\")
                 (for-each handle-key (list \"e\" \"d\" \"i\" \"t\" \" \" \"$command_tmp/f.txt\"))
                 (handle-key \"\\r\")
                 (list (core-buffer-name) (core-buffer-text)))")"

assert_eq "the command prompt passes arguments to the command" '(((5 7)) ("at"))' \
    "$(run 'the cat sat' \
        '(begin (set-selections (list (list 0 0))) (handle-key ":")
                (for-each handle-key (list "s" "e" "a" "r" "c" "h" " " "a" "t"))
                (handle-key "\r") (list (selections) (selected-texts)))')"

assert_eq "a mistyped command reports instead of raising" '("normal" ("no such command: nope"))' \
    "$(run x '(begin (handle-key ":") (for-each handle-key (list "n" "o" "p" "e"))
                      (handle-key "\r") (list (mode) (messages)))')"

assert_eq "write saves the buffer to its file" '(#f "HELLO world
")' \
    "$(run '' "(begin (open-file \"$command_tmp/f.txt\")
                      (set-selections (list (list 0 5))) (replace-selections \"HELLO\")
                      (execute-command \"write\")
                      (list (core-buffer-modified?) (core-buffer-text)))")"
rm -rf "$command_tmp"

# discovery, not just execution: every registered command is listable
assert_eq "the command picker lists commands with their documentation" \
    '("picker" "append  Insert at the end of each selection." #t)' \
    "$(run abc '(begin (execute-command "command-picker")
                        (list (mode) (car (picker-items)) (> (length (picker-items)) 20)))')"

# The prompt (scm/prompt.scm) is the one primitive for entering TEXT, as the
# picker is for choosing among known options. Without it a key can only run a
# nullary command, so search could never be given a pattern from the keyboard.
assert_eq "the search prompt reads a pattern and runs the search" \
    '("prompt" "search" "at" "normal" ((5 7)) ("at"))' \
    "$(run 'the cat sat' \
        '(begin (set-selections (list (list 0 0))) (handle-key "/")
                (let ((entry-mode (mode)) (label (prompt-label)))
                  (handle-key "a") (handle-key "t")
                  (let ((typed (prompt-text)))
                    (handle-key "\r")
                    (list entry-mode label typed (mode) (selections) (selected-texts)))))')"

# the crux: a mode default routes unbound keys to text entry, so characters
# that are normal-mode COMMANDS type literally instead of running
assert_eq "keys that are commands elsewhere are literal text in a prompt" '("jnd" "abc jnd")' \
    "$(run 'abc jnd' '(begin (handle-key "/") (handle-key "j") (handle-key "n") (handle-key "d")
                              (list (prompt-text) (core-buffer-text)))')"

assert_eq "prompt backspace removes the last character" '"a"' \
    "$(run x '(begin (handle-key "/") (handle-key "a") (handle-key "b")
                      (handle-key "\x7f;") (prompt-text))')"

assert_eq "escape closes the prompt without running its action" '("normal" #f ((0 0)))' \
    "$(run 'the cat' '(begin (set-selections (list (list 0 0))) (handle-key "/")
                              (handle-key "a") (handle-key "escape")
                              (list (mode) (prompt-open?) (selections)))')"

assert_eq "a failing prompt action is contained" '(prompt-error "normal" ("prompt action error"))' \
    "$(run x '(begin (open-prompt "boom" (lambda (text) (error (quote nope) "x")))
                      (let ((outcome (prompt-submit)))
                        (list outcome (mode) (messages))))')"

# Stock editing commands built by composition rather than as new operations:
# change is delete plus insert, so it inherits yank/transaction/multicursor.
assert_eq "c deletes the selection, yanks it, and enters insert" \
    '("insert" " two" ("one"))' \
    "$(run 'one two' '(begin (set-selections (list (list 0 3))) (handle-key "c")
                              (list (mode) (core-buffer-text) (register "\"")))')"

assert_eq "a inserts at the end of the selection rather than replacing it" '("aXb" "insert")' \
    "$(run ab '(begin (set-selections (list (list 0 1))) (handle-key "a")
                       (handle-key "X") (list (core-buffer-text) (mode)))')"

assert_eq "o opens a line below and leaves the cursor on it" \
    '"abc
X
zzz"' \
    "$(run 'abc
zzz' '(begin (set-selections (list (list 1 1))) (handle-key "o")
              (handle-key "X") (core-buffer-text))')"

# opening above must step back over the inserted newline, not land on the text
# it pushed down
assert_eq "O opens a line above and leaves the cursor on it" \
    '"X
abc"' \
    "$(run abc '(begin (set-selections (list (list 1 1))) (handle-key "O")
                        (handle-key "X") (core-buffer-text))')"

assert_eq "g is a prefix whose targets leave goto mode" \
    '("goto" ((0 0)) ((8 8)) "normal")' \
    "$(run 'aaa
bbb
ccc' '(begin (set-selections (list (list 5 5))) (handle-key "g")
              (let ((prefix (mode))) (handle-key "g")
                (let ((first (selections))) (handle-key "g") (handle-key "e")
                  (list prefix first (selections) (mode)))))')"

assert_eq "U redoes what u undid" '("abc" "bc")' \
    "$(run abc '(begin (set-selections (list (list 0 1))) (handle-key "d") (handle-key "u")
                        (let ((undone (core-buffer-text))) (handle-key "U")
                          (list undone (core-buffer-text))))')"

# Plugins are the directory beside the init file, every .scm in it loaded in
# NAME order after the init file itself. That ordering is the whole mechanism:
# a plugin can rely on the init file's options, and numeric prefixes order
# plugins against each other without inventing a dependency system.
plugin_tmp=$(mktemp -d)
mkdir -p "$plugin_tmp/plugins"
cat > "$plugin_tmp/init.scm" <<'INIT'
(define *load-order* '())
(set! *load-order* (cons "init" *load-order*))
(define *config-saves* 0)
(add-hook "buffer-saved" (lambda (name path) (set! *config-saves* (+ *config-saves* 1))))
INIT
printf '%s\n' '(set! *load-order* (cons "second" *load-order*))' \
    > "$plugin_tmp/plugins/20-second.scm"
printf '%s\n' '(set! *load-order* (cons "first" *load-order*))' \
    > "$plugin_tmp/plugins/10-first.scm"
printf '%s\n' '(this-procedure-does-not-exist 1)' \
    > "$plugin_tmp/plugins/30-broken.scm"
printf '%s\n' '(set! *load-order* (cons "after-broken" *load-order*))' \
    > "$plugin_tmp/plugins/40-after.scm"
printf '%s\n' 'not scheme at all' > "$plugin_tmp/plugins/README.txt"

assert_eq "plugins load after the init file, in name order" \
    '("init" "first" "second" "after-broken")' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x '(reverse *load-order*)')"

# one plugin's failure must not stop the others, or the editor
assert_eq "a broken plugin is contained and reported" '(#t 1)' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        '(list (and (member "after-broken" *load-order*) #t) (length (messages)))')"

assert_eq "only .scm files are treated as plugins" '4' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x '(length (user-plugin-files))')"

# A plugin from somewhere else has to be able to be more than one file, and
# `load` alone cannot do it: it resolves against the editor's WORKING
# DIRECTORY, which is wherever the user happened to start it and has nothing to
# do with where the plugin lives. So a plugin may be a directory with an
# init.scm, and `load-beside` resolves against the loading file.
mkdir -p "$plugin_tmp/plugins/25-multi"
cat > "$plugin_tmp/plugins/25-multi/init.scm" <<'MULTI'
(load-beside "helper.scm")
(define *multi-directory* (plugin-directory))
(set! *load-order* (cons (string-append "multi:" (helper)) *load-order*))
MULTI
printf '%s\n' '(define (helper) "helped")' > "$plugin_tmp/plugins/25-multi/helper.scm"
mkdir -p "$plugin_tmp/plugins/notaplugin"
printf '%s\n' 'not scheme at all' > "$plugin_tmp/plugins/notaplugin/README.md"

assert_eq "a plugin may be a directory, and load its own files" \
    '("init" "first" "second" "multi:helped" "after-broken")' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x '(reverse *load-order*)')"

# It sorts by the NAME in the directory, not by the path loaded, so 25-multi/
# lands between 20- and 30- rather than after them -- converting a one-file
# plugin into a directory must not silently reorder loading.
assert_eq "a directory plugin sorts where its name says" \
    '("10-first.scm" "20-second.scm" "25-multi/init.scm" "30-broken.scm" "40-after.scm")' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        "(map (lambda (path) (substring path (+ 1 (string-length \"$plugin_tmp/plugins\"))))
              (user-plugin-files))")"

# A directory without an init.scm is not a plugin, and neither is a README.
assert_eq "only .scm files and directories with an init.scm count" '5' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x '(length (user-plugin-files))')"

# The binding is the loading file's own directory, and it is unwound after --
# a plugin that failed half way must not leave the next one resolving
# load-beside against its directory.
assert_eq "the loading directory is the plugin's own, and only during the load" \
    "(\"$plugin_tmp/plugins/25-multi\" #f)" \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        '(list *multi-directory* (plugin-directory))')"

assert_eq "load-beside outside a load says so rather than guessing" 'not-loading' \
    "$(run x '(catch #t (lambda () (load-beside "anything.scm"))
                (lambda failure (car failure)))')"

# A file that loads itself, directly or around a ring, never finishes: `load`
# has no idea it has seen the file before. The editor then HANGS AT STARTUP
# with nothing printed, which is the worst shape a failure can take -- there is
# nowhere for a message to appear and nothing to read.
mkdir -p "$plugin_tmp/plugins/26-cycle"
printf '%s\n' '(load-beside "init.scm")' > "$plugin_tmp/plugins/26-cycle/init.scm"
printf '%s\n' '(load-beside "28-ring-b.scm")' > "$plugin_tmp/plugins/27-ring-a.scm"
printf '%s\n' '(load-beside "27-ring-a.scm")' > "$plugin_tmp/plugins/28-ring-b.scm"

# three plugins are cycles, the fourth error is the deliberately broken one
assert_eq "a load cycle is reported, and the other plugins still load" \
    '(#t #t 4)' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        '(list (and (member "after-broken" *load-order*) #t)
               (and (member "multi:helped" *load-order*) #t)
               (let loop ((rest (messages)) (count 0))
                 (cond ((null? rest) count)
                       ((string-position "plugin error" (car rest)) (loop (cdr rest) (+ count 1)))
                       (else (loop (cdr rest) count)))))')"

assert_eq "the cycle guard names both shapes" '(load-cycle load-cycle)' \
    "$(run x '(let ((saved *loading-files*))
                (set! *loading-files* (list "/a/b.scm"))
                (let ((same (catch #t (lambda () (config--check-load-cycle "/a/b.scm") (quote none))
                              (lambda failure (car failure)))))
                  (set! *loading-files* (repeat "/x.scm" 40))
                  (let ((deep (catch #t (lambda () (config--check-load-cycle "/other.scm") (quote none))
                                (lambda failure (car failure)))))
                    (set! *loading-files* saved)
                    (list same deep)))))')"

# ...and the bookkeeping is unwound whichever way the load ends, so a plugin
# that used load-beside does not leak its directory to the plugin AFTER it.
# `dynamic-wind` was not enough here: one inside a file being `load`ed left the
# OUTER one's after-thunk unrun, and the next plugin resolved against the
# previous plugin's directory.
printf '%s\n' '(set! *load-order* (cons (string-append "next:" (or (plugin-directory) "none")) *load-order*))' \
    > "$plugin_tmp/plugins/29-next.scm"
assert_eq "a plugin that loads its own files does not leak its directory" '#t' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        "(let loop ((rest *load-order*))
           (cond ((null? rest) #f)
                 ((string-position \"next:\" (car rest))
                  (string=? (car rest) (string-append \"next:\" \"$plugin_tmp/plugins\")))
                 (else (loop (cdr rest)))))")"

assert_eq "nothing is left in flight once loading finishes" '(#f ())' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        '(list (plugin-directory) *loading-files*)')"

# Reloading has one hazard: add-hook APPENDS, so re-running a config that adds
# hooks would double them every time, and a handler running twice per save is a
# worse bug than needing a restart. The hook table as it stood when the stock
# image finished loading is snapshotted, and a reload restores it first.
assert_eq "reloading does not accumulate duplicate hooks" '(1 1)' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        '(let ((count (lambda () (length (or (get-entry "buffer-saved" *hooks*) (list))))))
           (let ((before (count)))
             (reload-config) (reload-config) (reload-config)
             (list before (count))))')"

# and a reload actually re-reads: the point of the command
printf '%s\n' '(define-command "added-late" (lambda () 1) "Added while running.")' \
    > "$plugin_tmp/late.scm"
assert_eq "a reload picks up a file written since startup" '(#f #t)' \
    "$(KMACS_INIT=$plugin_tmp/init.scm bin/kmacs-core kmacs.scm x \
        "(let ((before (and (member \"added-late\" (command-names)) #t)))
           (system \"cp $plugin_tmp/late.scm $plugin_tmp/plugins/50-late.scm\")
           (reload-config)
           (list before (and (member \"added-late\" (command-names)) #t)))")"
rm -rf "$plugin_tmp"

# Hooks are DECLARED, so attaching to one that does not exist is an error
# rather than silence. An extension registering a plausible-sounding hook used
# to be accepted and then never called -- the worst way for an extension point
# to fail, since there is nothing to debug and no reason to suspect the editor.
assert_eq "attaching to an unknown hook is refused" '(#t #t)' \
    "$(run x '(list (catch #t (lambda () (add-hook "buffer-saved-typo" (lambda a #t)) #f)
                              (lambda error (eq? (car error) (quote unknown-hook))))
                    (catch #t (lambda () (add-hook "buffer-saved" (lambda a #t)) #t)
                              (lambda error #f)))')"

assert_eq "the hooks an extension may use are listable and documented" '(#t #t #t #t #t)' \
    "$(run x '(list (and (member "buffer-opened" (hook-names)) #t)
                    (and (member "buffer-saved" (hook-names)) #t)
                    (and (member "buffer-changed" (hook-names)) #t)
                    (and (member "before-quit" (hook-names)) #t)
                    (string? (hook-documentation "buffer-saved")))')"

# The buffer lifecycle, which is what an extension most often wants: formatting
# on save, per-project setup on open, reacting to edits.
hook_tmp=$(mktemp -d)
printf 'one\n' > "$hook_tmp/a.txt"
assert_eq "opening and saving a file fire their hooks" '(1 1)' \
    "$(run '' "(begin
        (define opened 0) (define saved 0)
        (add-hook \"buffer-opened\" (lambda (name path) (set! opened (+ opened 1))))
        (add-hook \"buffer-saved\" (lambda (name path) (set! saved (+ saved 1))))
        (open-file \"$hook_tmp/a.txt\")
        (set-selections (list (list 0 0))) (insert-text \"X\") (save-buffer)
        (list opened saved))")"
rm -rf "$hook_tmp"

# Announcing is guarded on the VERSION rather than wired into each edit path,
# so calling it twice is harmless and a route that forgets to call it is still
# caught. Opening a buffer is not a change; two edits and an undo are three.
assert_eq "buffer-changed follows the version, and opening is not a change" '(0 3)' \
    "$(run '' '(begin
        (define changes 0)
        (add-hook "buffer-changed" (lambda (name version) (set! changes (+ changes 1))))
        (let ((after-start changes))
          (set-selections (list (list 0 0)))
          (insert-text "X") (insert-text "Y") (undo)
          (list after-start changes)))')"

# A handler returning #f cancels the quit: an extension holding unflushed state
# needs to say "not yet", not merely be told afterwards.
assert_eq "a before-quit handler can cancel the quit" '(#f #t)' \
    "$(run x '(begin
        (define allow #f)
        (add-hook "before-quit" (lambda () allow))
        (let ((refused (execute-command "quit")))
          (set! allow #t)
          (list refused (execute-command "quit"))))')"

# Matching brackets (scm/brackets.scm). Depth counting over BYTES, which is
# language-agnostic; bracket characters are ASCII so a byte scan cannot mistake
# part of a multibyte character for one.
assert_eq "m matches a nested pair in both directions" '(10 2 7 5)' \
    "$(run 'a (b (c) d) e' '(list (matching-bracket 2) (matching-bracket 10)
                                   (matching-bracket 5) (matching-bracket 7))')"

# the motion looks down the line, so it is usable without landing exactly on a
# delimiter first
assert_eq "matching finds the first bracket on the line" '(2 10)' \
    "$(run 'a (b (c) d) e' '(list (bracket-at-or-after 0) (matching-bracket 0))')"

assert_eq "an unmatched bracket reports nothing" '(#f #f)' \
    "$(run 'a (b c' '(list (matching-bracket 2) (bracket-range 2))')"

assert_eq "m selects the pair, M extends to it" '(((2 11)) ("(b (c) d)") ((2 10)))' \
    "$(run 'a (b (c) d) e' '(begin (set-selections (list (list 2 2))) (handle-key "m")
        (let ((selected (selections)) (text (selected-texts)))
          (set-selections (list (list 2 2))) (handle-key "M")
          (list selected text (selections))))')"

# The classic failure of a byte scan is a brace inside a comment. This editor
# already knows where comments are, so it skips them when a grammar is active
# and degrades to plain counting when one is not -- both behaviours are pinned,
# because the fallback is what a plain scanner would do, not a wrong answer.
assert_eq "a brace inside a comment is skipped when the language is known" '(17 32)' \
    "$(run 'int f(void) { /* } */ return 0; }'  '(let ((plain (matching-bracket 12)))
        (set-buffer-filetype "c")
        (list plain (matching-bracket 12)))')"

assert_eq "a bracket inside a string is skipped too" '45' \
    "$(run 'char *s = "}"; int y = 1; void g() { return; }' '(begin (set-buffer-filetype "c") (matching-bracket 35))')"

# refusing to match inside a string would be worse than matching naively, so a
# cursor that starts in one matches within it
assert_eq "a cursor inside a string matches within it" '9' \
    "$(run 'x = "(a b)" ;' '(begin (set-buffer-filetype "c") (matching-bracket 5))')"

assert_eq "the pairs are configurable" '(4 #f)' \
    "$(run '<a b> c' '(begin (set-option "matching-pairs" "<>")
                              (let ((angled (matching-bracket 0)))
                                (set-option "matching-pairs" "()")
                                (list angled (matching-bracket 0))))')"

# Quitting used to be core-stop and nothing else, so `:quit` with unsaved work
# discarded it without a word. Journals are opt-in per buffer, so by default
# those edits were simply gone -- silent data loss from the one command whose
# whole job is ending the session.
quit_tmp=$(mktemp -d)
printf 'one\n' > "$quit_tmp/a.txt"
printf 'two\n' > "$quit_tmp/b.txt"

assert_eq "quit refuses while work is unsaved, and names it" '(2 #f 1)' \
    "$(run '' "(begin
        (open-file \"$quit_tmp/a.txt\") (set-selections (list (list 0 0))) (insert-text \"X\")
        (open-file \"$quit_tmp/b.txt\") (set-selections (list (list 0 0))) (insert-text \"Y\")
        (list (length (modified-buffers))
              (execute-command \"quit\")
              (length (messages))))")"

# a scratch buffer has nowhere to be written, so it must never block quitting
assert_eq "an unsaved buffer with no file does not block quitting" '(#t #f ())' \
    "$(run '' '(begin (set-selections (list (list 0 0))) (insert-text "dirty")
                       (list (core-buffer-modified?) (core-buffer-path) (modified-buffers)))')"

# the survey makes each buffer current in turn, so it has to put the caller back
assert_eq "write-all saves every file and restores the caller's buffer" '(2 () #t)' \
    "$(run '' "(begin
        (open-file \"$quit_tmp/a.txt\") (set-selections (list (list 0 0))) (insert-text \"X\")
        (open-file \"$quit_tmp/b.txt\") (set-selections (list (list 0 0))) (insert-text \"Y\")
        (let ((here (core-buffer-name)))
          (list (write-all) (modified-buffers) (string=? here (core-buffer-name)))))")"

assert_eq "the saved files hold what was typed" '("Xone
" "Ytwo
")' \
    "$(run '' "(begin (open-file \"$quit_tmp/a.txt\")
        (let ((a (core-buffer-text)))
          (open-file \"$quit_tmp/b.txt\") (list a (core-buffer-text))))")"
rm -rf "$quit_tmp"

# A new line starts where the last one did. Without this, writing anything
# nested means retyping the leading whitespace on every line.
assert_eq "enter carries the line's indentation" '"    if (x)
    y {"' \
    "$(run '    if (x) {' '(begin (set-selections (list (list 10 10))) (handle-key "i")
        (handle-key "\r") (handle-key "y") (core-buffer-text))')"

assert_eq "auto-indent can be turned off" '"    ab
y"' \
    "$(run '    ab' '(begin (set-option "auto-indent" #f)
        (set-selections (list (list 6 6))) (handle-key "i")
        (handle-key "\r") (handle-key "y") (core-buffer-text))')"

# opening a line is the same problem in both directions
assert_eq "o opens an indented line below" '"    abc
    z"' \
    "$(run '    abc' '(begin (set-selections (list (list 2 2)))
        (handle-key "o") (handle-key "z") (core-buffer-text))')"

assert_eq "O opens an indented line above" '"    z
    abc"' \
    "$(run '    abc' '(begin (set-selections (list (list 6 6)))
        (handle-key "O") (handle-key "z") (core-buffer-text))')"

# Splitting inside the indentation is the ambiguous case. Copying the
# whitespace BEFORE the cursor means the text that moves down keeps the column
# it was already at -- "    ab" split at column 2 leaves "ab" at column 4.
assert_eq "enter inside the indent keeps the moved text at its column" '"  
    ab"' \
    "$(run '    ab' '(begin (set-selections (list (list 2 2))) (handle-key "i")
        (handle-key "\r") (core-buffer-text))')"

# Keys that are not characters need NAMES, because a keymap can only bind what
# it can spell. Until they had names the only nameable special key was
# "escape", so Enter arrived as byte 13 and the default insert action wrote it
# into the buffer -- pressing Enter put a CARRIAGE RETURN in the file instead
# of a line break, and Backspace wrote a raw \x7f. Both are silent corruption
# of the most ordinary operation there is.
assert_eq "enter inserts a line break, not a carriage return" '("ab
c" 4)' \
    "$(run 'abc' '(begin (set-selections (list (list 2 2))) (handle-key "i")
        (handle-key "\r")
        (list (core-buffer-text) (core-buffer-length)))')"

assert_eq "backspace deletes rather than typing a control byte" '"ac"' \
    "$(run 'abc' '(begin (set-selections (list (list 2 2))) (handle-key "i")
        (handle-key "\x7f;") (core-buffer-text))')"

# A raw byte from a caller and a name from a viewer have to reach the same
# binding, or every existing key sender breaks the day the viewer learns names.
assert_eq "control bytes normalise to their names" '("ret" "ret" "tab" "backspace" "backspace" "escape" "a")' \
    "$(run x '(map normalize-key (list "\r" "\n" "\x09;" "\x7f;" "\b" "\x1b;" "a"))')"

# Defence in depth: an escape sequence the viewer does not recognise, or a key
# the keymaps did not claim, must degrade to NOTHING rather than typing its own
# name into the file.
assert_eq "an unclaimed named key types nothing" '("abc" "abc" "abc")' \
    "$(run 'abc' '(begin (set-selections (list (list 3 3))) (handle-key "i")
        (handle-key "pageup")
        (let ((a (core-buffer-text)))
          (handle-key "f1")
          (let ((b (core-buffer-text)))
            (handle-key "\x01;")
            (list a b (core-buffer-text)))))')"

assert_eq "arrow keys move in insert mode without leaving it" '("ab
cd" "insert" ((0 0)))' \
    "$(run 'ab
cd' '(begin (set-selections (list (list 4 4))) (handle-key "i")
             (handle-key "up") (handle-key "left")
             (list (core-buffer-text) (mode) (selections)))')"

assert_eq "arrows and home/end work in normal mode" '((4 4) (7 7) (3 3))' \
    "$(run 'abc
def' '(begin (set-selections (list (list 5 5)))
              (handle-key "home")
              (let ((home (car (selections))))
                (handle-key "end")
                (let ((end (car (selections))))
                  (handle-key "up") (handle-key "up")
                  (list home end (car (selections))))))')"

# Typing an ordinary line of prose, which is what the editor is for. This is
# the case no test covered before: the keyboard session test only ever typed
# inside one line.
assert_eq "typing a two-line paragraph produces the text typed" '("hi
there" 8)' \
    "$(run '' '(begin (handle-key "i")
        (for-each handle-key (list "h" "i" "\r" "t" "h" "e" "r" "e"))
        (list (core-buffer-text) (core-buffer-length)))')"

# Tab meant only "take this completion", so there was no way to type
# indentation at all. It now completes only when a menu is actually open, and
# indents to the next TAB STOP otherwise, so a partly-indented line lines up
# rather than drifting by a whole width.
assert_eq "tab indents to the next tab stop" '("    " "    x   ")' \
    "$(run '' '(begin (handle-key "i") (handle-key "tab")
        (let ((first (core-buffer-text)))
          (handle-key "x") (handle-key "tab")
          (list first (core-buffer-text))))')"

assert_eq "tab can insert a tab character instead" '"\t"' \
    "$(run '' '(begin (set-option "indent-with-tabs" #t)
                       (handle-key "i") (handle-key "tab") (core-buffer-text))')"

assert_eq "tab still takes an open completion" '(#t "apple" #f)' \
    "$(run 'app' '(begin (set-selections (list (list 3 3)))
        (open-completion (list (list "apple" "apple") (list "apply" "apply")) 0 3 "app")
        (handle-key "i")
        (let ((open (completion-open?)))
          (handle-key "tab")
          (list open (core-buffer-text) (completion-open?))))')"

# The mouse (scm/mouse.scm) splits the same way recentring does: the viewer
# resolves a screen CELL into a byte offset, because only it knows the gutter,
# the wrap width and where the viewport scrolled to; what the click then MEANS
# is an ordinary binding here.
assert_eq "a click places the cursor and a drag extends from it" \
    '(7 ((7 7)) 10 ((7 10)))' \
    "$(run 'alpha
beta
gamma' '(list (handle-mouse "press" 7) (selections)
               (handle-mouse "drag" 10) (selections))')"

assert_eq "the wheel moves by a configurable number of lines" '(15 0)' \
    "$(run 'aaaa
bbbb
cccc
dddd
eeee' '(begin (set-selections (list (list 0 0)))
               (let ((down (handle-mouse "wheel-down" 0)))
                 (handle-mouse "wheel-up" 0)
                 (list down (car (car (selections))))))')"

# offsets come from a viewer that may be painting a stale frame
assert_eq "a click past the end of the buffer is clamped" '((3 3))' \
    "$(run abc '(begin (handle-mouse "press" 9999) (selections))')"

assert_eq "an unbound pointer event does nothing" '#f' \
    "$(run abc '(handle-mouse "middle-click" 1)')"

assert_eq "pointer bindings can be changed like any other" '((0 0) (1 1))' \
    "$(run abc '(begin (map-mouse "press" "mouse-extend")
                        (set-selections (list (list 0 0)))
                        (handle-mouse "press" 1)
                        (let ((extended (car (selections))))
                          (map-mouse "press" "mouse-place")
                          (handle-mouse "press" 1)
                          (list (list 0 0) (car (selections))))))')"

# Movement (scm/movement.scm) works on small slices around the cursor rather
# than a decode of the whole buffer, so it has to get UTF-8 boundaries right by
# scanning bytes. A continuation byte is 10xxxxxx and never starts a character.
# Here 'a' is 1 byte, 'é' is 2 and '世' is 3.
assert_eq "character motion steps over whole characters" '(0 1 3 6 7)' \
    "$(run 'aé世b' '(begin (set-selections (list (list 0 0)))
        (let loop ((k 0) (out (list 0)))
          (if (= k 4) (reverse out)
              (begin (move-characters 1)
                     (loop (+ k 1) (cons (car (car (selections))) out))))))')"

assert_eq "backward motion retraces the same boundaries" '(7 6 3 1 0)' \
    "$(run 'aé世b' '(begin (set-selections (list (list 7 7)))
        (let loop ((k 0) (out (list 7)))
          (if (= k 4) (reverse out)
              (begin (move-characters -1)
                     (loop (+ k 1) (cons (car (car (selections))) out))))))')"

assert_eq "columns count characters, not bytes" '(4 1)' \
    "$(run 'aé世b
xy' '(list (column-of 7) (column-of 9))')"

# Word membership is decided per byte, which is exact rather than an
# approximation: every byte of a multibyte character is >= 128, and every byte
# >= 128 already counted as part of a word.
assert_eq "word motion spans a multibyte word" '((4 10) (4 10))' \
    "$(run 'foo 世界 bar' '(begin (set-selections (list (list 4 4))) (select-next-word)
        (let ((forward (car (selections))))
          (set-selections (list (list 11 11))) (select-previous-word)
          (list forward (car (selections)))))')"

# Scanning for two DIFFERENT things in one expression is the shape that used to
# crash: passing the test as a procedure let the s7 optimizer specialise the
# call site for whichever procedure it saw first, and the second call jumped
# through a null pointer and took the session with it. One scan alone never
# showed it, which is why this test does two.
assert_eq "scanning for different byte classes in turn is safe" '(3 (4 7))' \
    "$(run 'abc
def' '(list (line-end 0) (next-word-range 4))')"

# Cursor movement must not depend on the size of the buffer. The old version
# decoded every character in the buffer three times per keystroke, which cost
# 340ms per move on a 100 KB file; this loop would have taken about ten minutes
# there. The bound is deliberately loose -- it is catching an algorithmic
# regression, not measuring anything.
movement_buffer=$(awk 'BEGIN { for (i = 1; i <= 5000; i++) printf "int name_%d = %d;\n", i, i }')
movement_start=$(date +%s)
assert_eq "movement does not scale with the buffer" '#t' \
    "$(run "$movement_buffer" '(begin (set-selections (list (list 50000 50000)))
        (let loop ((k 0)) (if (= k 2000) #t (begin (move-characters 1) (loop (+ k 1))))))')"
movement_elapsed=$(( $(date +%s) - movement_start ))
if [ "$movement_elapsed" -gt 20 ]; then
    printf 'FAIL: 2000 cursor moves on a 100 KB buffer took %ss\n' "$movement_elapsed" >&2
    exit 1
fi

# Vertical movement (scm/movement.scm). The invariant that makes j/k feel right
# is the goal column: passing through a SHORTER line must not lose the column
# you started in, so it is remembered rather than recomputed from the clamped
# cursor. Buffer "hello\nab\nworld": column 4 survives the 2-character line.
assert_eq "vertical movement keeps its goal column across a short line" \
    '(((4 4)) ((8 8)) ((13 13)))' \
    "$(run 'hello
ab
world' '(begin (set-selections (list (list 4 4)))
                (let ((start (selections))) (move-lines 1)
                  (let ((clamped (selections))) (move-lines 1)
                    (list start clamped (selections)))))')"

assert_eq "moving back up restores the original column" '((4 4))' \
    "$(run 'hello
ab
world' '(begin (set-selections (list (list 4 4))) (move-lines 1) (move-lines -1) (selections))')"

assert_eq "a horizontal motion clears the goal column" '((2 2))' \
    "$(run 'hello
ab
world' '(begin (set-selections (list (list 4 4))) (move-lines 1)
                (move-characters 0) (move-lines -1) (selections))')"

# with several cursors one remembered column cannot describe them all, so each
# keeps its own
assert_eq "multiple cursors each keep their own column" '((6 6) (7 7))' \
    "$(run 'abcd
efgh' '(begin (set-selections (list (list 1 1) (list 2 2))) (move-lines 1) (selections))')"

assert_eq "vertical movement stops at the first and last line" '(((1 1)) ((5 5)))' \
    "$(run 'abc
def' '(begin (set-selections (list (list 1 1))) (move-lines -5)
              (let ((top (selections))) (move-lines 9) (list top (selections))))')"

assert_eq "j and k step through the keymap" '(((5 5)) ((1 1)))' \
    "$(run 'abc
def' '(begin (set-selections (list (list 1 1))) (handle-key "j")
              (let ((down (selections))) (handle-key "k") (list down (selections))))')"

# line selection composes with the ordinary operators
assert_eq "x selects a whole line and d deletes it" \
    '(((4 8)) ("two
") "one
three")' \
    "$(run 'one
two
three' '(begin (set-selections (list (list 5 5))) (handle-key "x")
                (let ((range (selections)) (text (selected-texts)))
                  (handle-key "d") (list range text (core-buffer-text))))')"

assert_eq "line selection handles a final line with no newline" '(((2 4)) ("bb"))' \
    "$(run 'a
bb' '(begin (set-selections (list (list 3 3))) (select-line)
             (list (selections) (selected-texts)))')"

assert_eq "b selects the previous word" '(((6 10)) ("beta"))' \
    "$(run 'alpha beta gamma' \
        '(begin (set-selections (list (list 11 11))) (handle-key "b")
                (list (selections) (selected-texts)))')"

assert_eq "b at the buffer start is a no-op" '((0 0))' \
    "$(run abc '(begin (set-selections (list (list 0 0))) (select-previous-word) (selections))')"

# The regular-expression engine (scm/regex.scm) is pure data transformation, so
# it lives in Scheme rather than the core. It matches BYTES, keeping offsets
# consistent with every other coordinate in the image.
assert_eq "regex matches literals, any, and classes" '(((0 3) (4 7)) ((1 3) (5 8)))' \
    "$(run x '(list (regex-matches "a.c" "abc axc") (regex-matches "[0-9]+" "a12 b345"))')"

assert_eq "regex handles alternation, groups, and anchors" '(((0 4) (5 8)) ((4 7)))' \
    "$(run x '(list (regex-matches "(cat|dog)s?" "cats dog bird")
                     (regex-matches "^b.*" "abc\nbcd"))')"

# the classic distinction a backtracking engine must get right
assert_eq "greedy and lazy quantifiers differ" '(((0 6)) ((0 3) (3 6)))' \
    "$(run x '(list (regex-matches "<.*>" "<a><b>") (regex-matches "<.*?>" "<a><b>"))')"

assert_eq "counted repetition honours its bounds" '(((2 4) (5 7)) ((2 4) (5 8)) ((0 2) (2 3)))' \
    "$(run x '(list (regex-matches "a{2}" "a aa aaa")
                     (regex-matches "a{2,}" "a aa aaa")
                     (regex-matches "a{1,2}" "aaa"))')"

# An iteration that consumed NOTHING ends the loop. Rejecting it instead --
# which is the obvious way to stop a zero-width repeat spinning -- terminates
# just as well, but quietly changes what the pattern means: the matcher goes
# back to look for a non-empty way through the body, so `(x{0,3}|a)*` matched
# all of "aaa" rather than matching empty. Every Perl-family engine stops here,
# and a search that finds a different span than the user expects is a search
# that edits the wrong bytes under `replace-all`. Found by differential testing
# against another engine, which is the only way this kind of thing surfaces.
assert_eq "a repeat whose body matches empty stops there" \
    '(((0 0) (1 1) (2 2) (3 3)) ((0 2) (2 2) (3 3)) ((0 0) (1 1) (2 2) (3 3)))' \
    "$(run x '(list (regex-matches "(x{0,3}|a)*" "aaa")
                    (regex-matches "(a{0,2}|b)*" "aab")
                    (regex-matches "(x*|a)*" "aaa"))')"

# ...and it still terminates, which is what the rejection was there for
assert_eq "a zero-width repeat still terminates" '(((0 3) (3 3)) ((0 1) (1 2) (2 3)) ((0 3)))' \
    "$(run x '(list (regex-matches "(a*)*" "aaa")
                    (regex-matches "(x*)*a" "aaa")
                    (regex-matches "(a|)*b" "aab"))')"

assert_eq "an escaped metacharacter is literal" '((4 7))' \
    "$(run x '(regex-matches "a\\.c" "abc a.c")')"

assert_eq "captures report the whole match and each group" '("bob@host" "bob" "host")' \
    "$(run x '(regex-captures "(\\w+)@(\\w+)" "mail bob@host x" 0)')"

# a zero-width match must still advance, or the scan would never terminate
assert_eq "an empty-matching pattern terminates" '4' \
    "$(run x '(length (regex-matches "x*" "abc"))')"

# Backtracking has an exponential worst case. Matching runs on the request
# path, so an unbounded search would freeze the event loop for every client of
# a session; the step budget turns the hang into a reportable error.
assert_eq "a pathological pattern is bounded rather than hanging" 'regex-too-complex' \
    "$(run x '(catch #t (lambda () (regex-matches "(a+)+b" "aaaaaaaaaaaaaaaaaaaaaaaac"))
                        (lambda error (car error)))')"

# the budget must not fire on ordinary work: a 20k-character run matches fine
assert_eq "a legitimately long match stays within budget" '((0 20000))' \
    "$(run x '(regex-matches "a+" (make-string 20000 #\a))')"

# regex produces selections like literal search, so operators compose unchanged
assert_eq "regex selection drives multiple cursors" '(((1 2) (4 6) (8 11)) ("1" "22" "333"))' \
    "$(run 'a1 b22 c333' '(begin (select-regex-matches "[0-9]+")
                                  (list (selections) (selected-texts)))')"

assert_eq "s narrows the current selections by a pattern" '("foo1" "bar2")' \
    "$(run 'foo1 bar2 | foo3' \
        '(begin (set-selections (list (list 0 9))) (select-regex-within "[a-z]+[0-9]") (selected-texts))')"

# each match gets its OWN replacement, which the multicursor replace already
# supports by taking one string per selection
assert_eq "regex replacement expands per-match capture references" '(2 "host:bob site:ann")' \
    "$(run 'bob@host ann@site' \
        '(list (regex-replace-all "(\\w+)@(\\w+)" "\\2:\\1") (core-buffer-text))')"

assert_eq "a regex rewrite is one transaction" '(1 "aN bN cN")' \
    "$(run 'a1 b2 c3' '(begin (regex-replace-all "[0-9]" "N")
                               (list (core-buffer-version) (core-buffer-text)))')"

# adding regex must not change what the literal path does
assert_eq "literal search stays literal" '("a.c")' \
    "$(run 'abc a.c' '(begin (select-all-matches "a.c") (selected-texts))')"

# Refining the selection list (scm/selection-ops.scm) is what makes multiple
# cursors a way of working: split one selection into many, then filter which
# survive. All are pure selection policy — no transaction — so they compose
# with whatever operator follows.
assert_eq "splitting a selection yields one per field" \
    '(((0 1) (2 4) (5 8)) ("a" "bb" "ccc"))' \
    "$(run 'a,bb,ccc' '(begin (set-selections (list (list 0 8))) (split-selections ",")
                               (list (selections) (selected-texts)))')"

assert_eq "splitting drops empty pieces" '("a" "b")' \
    "$(run 'a,,b' '(begin (set-selections (list (list 0 4))) (split-selections ",")
                           (selected-texts))')"

assert_eq "splitting accepts a regular-expression separator" '("one" "two" "three")' \
    "$(run 'one  two   three' '(begin (set-selections (list (list 0 16)))
                                       (split-selections "\\s+") (selected-texts))')"

assert_eq "a separator that never matches leaves the selection whole" '("abc")' \
    "$(run abc '(begin (set-selections (list (list 0 3))) (split-selections ";") (selected-texts))')"

assert_eq "keep and remove are inverses over the same set" \
    '(("a1" "b2" "cc") ("a1" "b2") ("cc"))' \
    "$(run 'a1 b2 cc' \
        '(begin (select-regex-matches "\\w+")
                (let ((all (selected-texts)))
                  (keep-selections "[0-9]")
                  (let ((kept (selected-texts)))
                    (select-regex-matches "\\w+") (remove-selections "[0-9]")
                    (list all kept (selected-texts)))))')"

# an empty selection list is not representable, so a filter that would empty it
# reports and changes nothing
assert_eq "a filter refuses to leave zero selections" \
    '(#f ((0 3)) ("no selection would remain: [0-9]"))' \
    "$(run abc '(begin (set-selections (list (list 0 3)))
                        (list (keep-selections "[0-9]") (selections) (messages)))')"

assert_eq "splitting then editing drives every cursor" '"X,X,X"' \
    "$(run 'a,b,c' '(begin (set-selections (list (list 0 5))) (split-selections ",")
                            (replace-selections "X") (core-buffer-text))')"

# Adjacent matches must stay DISTINCT cursors. set-selections merges touching
# ranges (correct for user-supplied selections), which would silently collapse
# every-character matches into one, so match producers use the raw setter.
assert_eq "adjacent matches remain separate selections" \
    '((0 1) (1 2) (2 3) (3 4))' \
    "$(run aaaa '(begin (select-all-matches "a") (selections))')"

assert_eq "replacing adjacent matches rewrites each one" '(4 "bbbb")' \
    "$(run aaaa '(list (replace-all "a" "b") (core-buffer-text))')"

assert_eq "adjacent regex matches each get their own replacement" '(3 "<a><b><c>")' \
    "$(run abc '(list (regex-replace-all "([a-c])" "<\\1>") (core-buffer-text))')"

# Piping selections through external commands (scm/pipe.scm): any filter
# becomes an editor operation without the editor knowing about it.
assert_eq "a selection is replaced by the command's output" '"HELLO world"' \
    "$(run 'hello world' '(begin (set-selections (list (list 0 5)))
                                  (pipe-selections "tr a-z A-Z") (core-buffer-text))')"

assert_eq "every selection is filtered in one transaction" '(1 "A,B,C")' \
    "$(run 'a,b,c' '(begin (set-selections (list (list 0 5))) (split-selections ",")
                            (pipe-selections "tr a-z A-Z")
                            (list (core-buffer-version) (core-buffer-text)))')"

# filters like sort terminate output with a newline whether or not the input
# had one; adding it back would grow the buffer on every pipe
assert_eq "a trailing newline the input lacked is not introduced" '("a
b
c" 5)' \
    "$(run 'c
a
b' '(begin (set-selections (list (list 0 5))) (pipe-selections "sort")
            (list (core-buffer-text) (core-byte-length (core-buffer-text))))')"

# selection text is arbitrary buffer content, so the shell quoting must be
# exact; the apostrophe is built in Scheme to keep it out of the shell here
assert_eq "an apostrophe in the selection survives the round trip" '#t' \
    "$(run '' '(let ((quote-char (string (integer->char 39))))
                 (insert-text (string-append "it" quote-char "s here"))
                 (set-selections (list (list 0 6)))
                 (pipe-selections "cat")
                 (string=? (core-buffer-text) (string-append "it" quote-char "s here")))')"

# The editor profile may NAME the pipe -- whether the call proceeds is the
# broker's business, and a batch run cannot test that: `core-current-profile`
# reports the process's own authority, not the injected environment's, so a
# batch caller is trusted however it is wrapped. That is what permission-test.sh
# is for. Readonly cannot name it at all: an agent that only reads has no
# business running commands, brokered or not.
assert_eq "the editor profile may name the pipe; readonly may not" '("allowed" "denied")' \
    "$(run abc \
        '(list (catch #t (lambda ()
                           (eval-string "(pipe-selections \"cat\")" (capability-environment "editor"))
                           "allowed")
                         (lambda error "denied"))
               (catch #t (lambda ()
                           (eval-string "(pipe-selections \"cat\")" (capability-environment "readonly"))
                           "allowed")
                         (lambda error "denied")))')"

# Pipe-to (`!`), Kakoune's `<a-|>`: send the selections somewhere and KEEP
# them. Without it, sending text to a command means running it through `|`, and
# a command that writes nothing to stdout replaces the selection with nothing --
# copying to the clipboard would delete what you copied.
assert_eq "piping to a command keeps the selection; piping through it does not" \
    '(11 "hello world" "")' \
    "$(run 'hello world' '(begin
        (set-selections (list (list 0 11)))
        (let ((sent (pipe-to-selections "cat > /dev/null")))
          (let ((kept (core-buffer-text)))
            (pipe-selections "true")
            (list sent kept (core-buffer-text)))))')"

pipe_to_tmp=$(mktemp -d)
# joined and run ONCE, which is where this diverges from Kakoune: the purpose of
# piping TO a command is its side effect, and a sink run per selection keeps
# only the last -- a multicursor copy would silently lose all but one.
assert_eq "several selections arrive as lines, in one run" '"aa
bb"' \
    "$(run 'aa bb cc' "(begin
        (set-selections (list (list 0 2) (list 3 5)))
        (pipe-to-selections \"cat > $pipe_to_tmp/out\")
        (car (cdr (core-capture \"cat $pipe_to_tmp/out\"))))")"

# selection text is arbitrary buffer content on a shell command line
assert_eq "apostrophes survive the shell quoting" '"it'"'"'s a '"'"'test'"'"'"' \
    "$(run "it's a 'test'" "(begin
        (set-selections (list (list 0 13)))
        (pipe-to-selections \"cat > $pipe_to_tmp/out\")
        (car (cdr (core-capture \"cat $pipe_to_tmp/out\"))))")"

# a failing sink is reported rather than swallowed, and the buffer is untouched
assert_eq "a failing pipe-to reports and changes nothing" '("abc" 1)' \
    "$(run abc '(begin (set-selections (list (list 0 3)))
                        (pipe-to-selections "exit 3")
                        (list (core-buffer-text) (length (messages))))')"
rm -rf "$pipe_to_tmp"

# The permission broker's pure logic. The interesting half needs two clients
# and lives in permission-test.sh; what a batch run can hold is the decision
# table, since a batch caller is trusted and is therefore never brokered.
assert_eq "a trusted caller is never brokered" '(#t #t)' \
    "$(run abc '(list (require-permission "pipe" "rm -rf /")
                      (not (permission-brokered?)))')"

# a remembered rule answers before the mode does, which is what makes "always"
# mean always rather than "until you change your mind about the mode"
assert_eq "rules outrank the mode, and a one-shot grant is consumed once" \
    '(deny allow allow deny)' \
    "$(run abc '(begin
                  (permission--remember "pipe" "id" "deny")
                  (permission--grant "pipe" "date" "batch")
                  (set-option "permission-mode" "allow")
                  (let ((ruled (request-permission "pipe" "id")))
                    (set-option "permission-mode" "deny")
                    (let ((granted (request-permission "pipe" "date"))
                          (ruled-allow (begin (permission--remember "pipe" "id" "allow")
                                              (request-permission "pipe" "id"))))
                      (list ruled ruled-allow granted
                            (request-permission "pipe" "date")))))')"

assert_eq "the mode decides when no rule does" '(allow deny)' \
    "$(run abc '(begin (permission-forget-rules)
                        (set-option "permission-mode" "allow")
                        (let ((yes (request-permission "pipe" "ls")))
                          (set-option "permission-mode" "deny")
                          (list yes (request-permission "pipe" "ls"))))')"

# Tier A, so neither pipe projects to an agent tool schema either
assert_eq "piping is absent from the projected tool schemas" '(#f #f #t)' \
    "$(run '' '(let ((schemas (tool-schemas)))
                 (list (pair? (regex-matches "pipe_selections" schemas))
                       (pair? (regex-matches "pipe_to_selections" schemas))
                       (pair? (regex-matches "core_buffer_text" schemas))))')"

# Search (scm/search.scm). In the Kakoune model search CREATES SELECTIONS, so
# these assert the selection-centric contract, not a cursor motion.
assert_eq "search finds every non-overlapping match" '((0 2) (2 4))' \
    "$(run aaaa '(search-matches (core-buffer-text) "aa")')"

assert_eq "search selects all matches for multicursor editing" \
    '(((5 7) (9 11) (20 22)) ("at" "at" "at"))' \
    "$(run 'the cat sat on the mat' \
        '(begin (select-all-matches "at") (list (selections) (selected-texts)))')"

# the payoff: one search feeds the ordinary operators
assert_eq "search composes with the delete operator" '"the c s"' \
    "$(run 'the cat sat' '(begin (select-all-matches "at") (delete-selections) (core-buffer-text))')"

assert_eq "search steps forward and wraps around the buffer" '((1 2) (3 4) (1 2))' \
    "$(run aXbXc '(list (search-next "X") (search-next) (search-next))')"

assert_eq "reverse search wraps to the last match" '(3 4)' \
    "$(run aXbXc '(begin (set-selections (list (list 0 0))) (search-previous "X"))')"

assert_eq "search can be scoped to the current selections" '((0 2) (3 5))' \
    "$(run 'at at | at at' \
        '(begin (set-selections (list (list 0 6))) (select-matches-within "at") (selections))')"

# byte-indexed matching, so a multibyte pattern matches its exact bytes
assert_eq "search matches multibyte patterns by their bytes" '(((0 5) (6 11)) ("café" "café"))' \
    "$(run 'café café' '(begin (select-all-matches "café") (list (selections) (selected-texts)))')"

assert_eq "n and N step through a client's remembered pattern" '(((3 4)) ((1 2)))' \
    "$(run aXbXc \
        '(begin (search-next "X") (handle-key "n")
                (let ((forward (selections))) (handle-key "N")
                  (list forward (selections))))')"

assert_eq "a missing match reports rather than moving" '(#f ("no matches: zz"))' \
    "$(run abc '(list (search-next "zz") (messages))')"

assert_eq "searching with no remembered pattern is an error" 'no-search-pattern' \
    "$(run abc '(catch #t (lambda () (search-next)) (lambda error (car error)))')"

# Replace is search composed with the ordinary multicursor replace, so it is
# ONE transaction undone by a single u, with no replace-specific edit path.
assert_eq "replace rewrites every match in one undoable transaction" \
    '(3 1 "the cOG sOG on the mOG" "the cat sat on the mat")' \
    "$(run 'the cat sat on the mat' \
        '(let ((count (replace-all "at" "OG")) (version (core-buffer-version)))
           (let ((after (core-buffer-text))) (undo)
             (list count version after (core-buffer-text))))')"

assert_eq "replace runs through the command prompt" '"a X b X"' \
    "$(run 'a foo b foo' \
        '(begin (handle-key ":")
                (for-each handle-key (list "r" "e" "p" "l" "a" "c" "e" " " "f" "o" "o" " " "X"))
                (handle-key "\r") (core-buffer-text))')"

assert_eq "replace can be bounded by the current selections" '(2 "Z Z | at at")' \
    "$(run 'at at | at at' \
        '(begin (set-selections (list (list 0 6)))
                (list (replace-within "at" "Z") (core-buffer-text)))')"

assert_eq "replacing nothing leaves the buffer and version untouched" '(0 "abc" 0)' \
    "$(run abc '(list (replace-all "zz" "Q") (core-buffer-text) (core-buffer-version))')"

assert_eq "readonly may locate matches but not rewrite them" '("denied" 1)' \
    "$(run 'a cat' \
        '(list (catch #t (lambda ()
                           (eval-string "(replace-all \"at\" \"Z\")" (capability-environment "readonly"))
                           "allowed")
                         (lambda error "denied"))
               (eval-string "(replace-all \"at\" \"Z\")" (capability-environment "editor")))')"

assert_eq "readonly may locate matches but not select them" '(((3 5)) "denied")' \
    "$(run 'a cat' \
        '(list (eval-string "(search-buffer \"at\")" (capability-environment "readonly"))
               (catch #t (lambda ()
                           (eval-string "(select-matches \"at\")" (capability-environment "readonly"))
                           "allowed")
                         (lambda error "denied")))')"

# User configuration (scm/config.scm): the init file loads after every stock
# module, so it can redefine them; a broken one must not stop the editor.
config_tmp=$(mktemp -d)
cat > "$config_tmp/init.scm" <<'INIT'
(define-command "greet" (lambda () "hello from init"))
(map-key "normal" "g" "greet")
(define-command "delete" (lambda () "delete was redefined"))
INIT
assert_eq "user init defines commands, binds keys, and overrides stock ones" \
    '("hello from init" "greet" "delete was redefined")' \
    "$(KMACS_INIT="$config_tmp/init.scm" bin/kmacs-core kmacs.scm abc \
        '(list (execute-command "greet") (key-binding "normal" "g") (handle-key "d"))')"

printf '(this is not valid scheme\n' > "$config_tmp/bad.scm"
assert_eq "a broken user init is contained and the editor still runs" \
    '("abc" ("user config error: '"$config_tmp"'/bad.scm"))' \
    "$(KMACS_INIT="$config_tmp/bad.scm" bin/kmacs-core kmacs.scm abc \
        '(list (core-buffer-text) (messages))')"

assert_eq "an empty KMACS_INIT disables user configuration" '(#f #f)' \
    "$(KMACS_INIT= bin/kmacs-core kmacs.scm abc '(list (user-config-path) (load-user-config))')"

assert_eq "a missing user init is not an error" '#f' \
    "$(KMACS_INIT="$config_tmp/absent.scm" bin/kmacs-core kmacs.scm abc '(load-user-config)')"

assert_eq "confined profiles cannot load code as configuration" '"denied"' \
    "$(run abc \
        '(catch #t (lambda () (eval-string "(load-user-config)" (capability-environment "editor")) "allowed")
                   (lambda error "denied"))')"

# An image that raises part-way through must fail loudly: s7_load only reports
# whether the file opened, so without the readiness sentinel the host would run
# against a half-built image and fail much later and far less clearly.
printf '(define broken (error (quote boom) "deliberate"))\n' > "$config_tmp/partial.scm"
if bin/kmacs-core "$config_tmp/partial.scm" abc '(core-buffer-text)' >/dev/null 2>&1; then
    printf 'FAIL: a partially loaded image was accepted\n' >&2
    exit 1
fi
rm -rf "$config_tmp"

assert_eq "signed invocation uses the registered implementation" '"abc"' \
    "$(run abc '(invoke-tool "core_buffer_text" (list))')"

assert_eq "direct signed calls enforce runtime contracts" '"rejected"' \
    "$(run abc \
        '(catch #t (lambda () (core-buffer-slice "bad" 2) "applied")
                   (lambda error "rejected"))')"

# Workspace model (DESIGN §9.5). The migrated phase-1 invariant is longest-prefix
# root resolution with path-boundary correctness: "/w/frontends" is not inside
# root "/w/frontend", and a nested root outranks its parent.
assert_eq "workspace root-of respects path boundaries (phase-1 §9.5 invariant)" \
    '("/w/frontend" #f "/w/frontend")' \
    "$(run x \
        '(begin (add-workspace-root "/w/frontend")
                (list (root-of "/w/frontend/app/main.c")
                      (root-of "/w/frontends/other.c")
                      (root-of "/w/frontend")))')"

assert_eq "nested workspace roots win by longest prefix" '"/w/frontend"' \
    "$(run x \
        '(begin (add-workspace-root "/w") (add-workspace-root "/w/frontend")
                (root-of "/w/frontend/x"))')"

assert_eq "workspace identity and opaque metadata round-trip" \
    '("proj" ("theme") "solarized")' \
    "$(run x \
        '(begin (set-workspace-id "proj") (workspace-meta-set "theme" "solarized")
                (list (workspace-id) (workspace-meta-keys) (workspace-meta-get "theme")))')"

assert_eq "workspace roots keep insertion order and dedupe normalized paths" \
    '("/a" "/b")' \
    "$(run x \
        '(begin (add-workspace-root "/a/") (add-workspace-root "/b")
                (add-workspace-root "/a") (workspace-roots))')"

assert_eq "readonly may resolve workspace roots" '"/w"' \
    "$(run x \
        '(begin (add-workspace-root "/w")
                (eval-string "(root-of \"/w/x\")" (capability-environment "readonly")))')"

assert_eq "readonly cannot reconfigure the workspace" '"rejected"' \
    "$(run x \
        '(catch #t
           (lambda ()
             (eval-string "(add-workspace-root \"/evil\")" (capability-environment "readonly"))
             "applied")
           (lambda error "rejected"))')"

# Resolution provider chain (§9.5): providers are asked in priority order and
# the first to claim configures the workspace; an already-configured workspace
# is never re-resolved over. Phase-1 invariant: git auto-resolve then explicit.
provider_repo=$(mktemp -d)
mkdir -p "$provider_repo/.git" "$provider_repo/sub"
assert_eq "git provider walks up to .git and explicit blocks re-resolution" \
    "((\"$provider_repo\") \"git\" \"explicit\" (\"$provider_repo\"))" \
    "$(run x "(let* ((a (resolve-workspace \"$provider_repo/sub\"))
                     (roots1 (workspace-roots))
                     (b (resolve-workspace \"/elsewhere/plain\"))
                     (roots2 (workspace-roots)))
                (list roots1 (workspace-meta-get \"provider\") b roots2))")"
rm -rf "$provider_repo"

assert_eq "unclaimed paths fall through to the bare provider" \
    '("bare" ("/lone/dir") "bare")' \
    "$(run x \
        '(list (resolve-workspace "/lone/dir") (workspace-roots)
               (workspace-meta-get "provider"))')"

assert_eq "a higher-priority provider is asked first" '"custom"' \
    "$(run x \
        '(begin (register-workspace-provider 99
                  (lambda (path)
                    (list "custom" "c" (list path) (list (cons "provider" "custom")))))
                (resolve-workspace "/anything"))')"

# Workspace switcher (§9.6): discovery and host activation remain providers;
# the migrated extension composes them through the stock client-local picker.
assert_eq "workspace switcher labels sessions and activates the chosen provider entry" \
    '(("alpha - frontend" "beta") "beta" #f "normal")' \
    "$(run x \
        '(begin (define activated "none")
                (set-workspace-session-provider
                  (lambda () (list (list "alpha" "frontend")
                                   (list "beta" #f))))
                (set-workspace-window-provider
                  (lambda (session) (set! activated session)))
                (workspace-switcher)
                (let ((labels (picker-items)))
                  (handle-key "j")
                  (handle-key "\r")
                  (list labels activated (picker-open?) (mode))))')"

assert_eq "workspace switcher rejects malformed discovery entries" '"rejected"' \
    "$(run x \
        '(begin (set-workspace-session-provider (lambda () (list (list "bad" 7))))
                (catch #t (lambda () (workspace-switcher) "accepted")
                          (lambda error "rejected")))')"

assert_eq "workspace switcher labels structured fabric advertisements" \
    '("auth · feature/auth · 2 agents · 3 modified · 1 proposals" "  -> scout" "  -> worker")' \
    "$(run x \
        '(begin
           (set-workspace-session-provider
             (lambda ()
               (list (list "auth.sock"
                           (list (cons "workspace" "auth")
                                 (cons "branch" "feature/auth")
                                 (cons "agents"
                                   (vector (list (cons "name" "scout"))
                                           (list (cons "name" "worker"))))
                                 (cons "modifiedBuffers" 3)
                                 (cons "pendingProposals" 1))))))
           (workspace-switcher)
           (picker-items))')"

assert_eq "workspace switcher distinguishes switching from following an agent" \
    '(("demo · 1 agent · 0 modified" "  -> worker · waiting · src/a.c") "follow:demo.sock:worker")' \
    "$(run x \
        '(begin
           (define activation "none")
           (set-workspace-session-provider
             (lambda ()
               (list (list "demo.sock"
                      (list (cons "workspace" "demo")
                            (cons "agents"
                              (vector (list (cons "name" "worker")
                                            (cons "status" "waiting")
                                            (cons "buffer" "src/a.c")))))))))
           (set-workspace-follow-provider
             (lambda (session agent)
               (set! activation (string-append "follow:" session ":" agent))))
           (workspace-switcher)
           (let ((labels (picker-items)))
             (handle-key "j") (handle-key "\r")
             (list labels activation)))')"

assert_eq "current workspace advertisement reports scoped fabric metadata" \
    '(1 "demo" 1 1 "tmux" "kmacs:auth" #t)' \
    "$(run x \
        '(begin
           (set-workspace-id "demo")
           (add-workspace-root "/work/demo")
           (workspace-meta-set "host" "tmux")
           (workspace-meta-set "host-target" "kmacs:auth")
           (insert-text "!")
           (let ((info (workspace-current-advertisement)))
             (list (jget info "version") (jget info "workspace")
                   (vector-length (jget info "roots"))
                   (jget info "modifiedBuffers") (jget info "host")
                   (jget info "hostTarget")
                   (if (vector? (jget info "agents")) #t #f))))')"

assert_eq "tmux adapter selects the advertised stable host target" \
    '("kmacs:auth" "tmux select-window -t '\''kmacs:auth'\''" #f)' \
    "$(run x \
        '(begin
           (define command "") (define created #f)
           (set-workspace-session-provider
             (lambda ()
               (list (list "auth.sock"
                      (list (cons "workspace" "auth")
                            (cons "host" "tmux")
                            (cons "hostTarget" "kmacs:auth"))))))
           (set-tmux-command-provider
             (lambda (value) (set! command value) (list 0 "")))
           (set-tmux-create-provider
             (lambda args (set! created #t)))
           (list (tmux-workspace-activate "auth.sock") command created))')"

assert_eq "tmux adapter delegates missing-window creation by workspace identity" \
    '("created:parser:parser.sock" "parser")' \
    "$(run x \
        '(begin
           (set-workspace-session-provider
             (lambda ()
               (list (list "parser.sock" (list (cons "workspace" "parser"))))))
           (set-tmux-command-provider (lambda ignored (list 1 "missing")))
           (set-tmux-create-provider
             (lambda (session info target)
               (string-append "created:" target ":" session)))
           (list (tmux-workspace-activate "parser.sock")
                 (tmux-workspace-target "parser.sock"
                   (cadar (workspace-sessions)))))')"

assert_eq "git worktree porcelain preserves branch, detached, and locked metadata" \
    '(("main" "/repo/main" #f) ("detached" "/repo/review" "agent owns it"))' \
    "$(run x \
        '(map (lambda (entry)
                (list (git-worktree--branch entry) (jget entry "worktree")
                      (or (jget entry "locked") #f)))
              (git-worktree-parse
                "worktree /repo/main\nHEAD abc\nbranch refs/heads/main\n\nworktree /repo/review\nHEAD def\ndetached\nlocked agent owns it\n"))')"

assert_eq "worktree picker activates running sessions and delegates missing ones" \
    '("switched:main.sock" "opened:/repo/agent")' \
    "$(run x \
        '(begin
           (set-git-worktree-command-provider
             (lambda ignored
               "worktree /repo/main\nbranch refs/heads/main\n\nworktree /repo/agent\nbranch refs/heads/agent\n"))
           (set-workspace-session-provider
             (lambda () (list (list "main.sock"
                               (list (cons "worktree" "/repo/main"))))))
           (set-workspace-window-provider
             (lambda (session) (string-append "switched:" session)))
           (set-git-worktree-open-provider
             (lambda (entry) (string-append "opened:" (jget entry "worktree"))))
           (list (git-worktree-activate "/repo/main")
                 (git-worktree-activate "/repo/agent")))')"

assert_eq "worktree creation quotes inputs then delegates host launch" \
    '("worktree add -- '\''/repo/new tree'\'' '\''feature/x'\''" "opened:/repo/new tree:feature/x")' \
    "$(run x \
        '(begin
           (define command "")
           (set-git-worktree-command-provider (lambda (args) (set! command args) ""))
           (set-git-worktree-open-provider
             (lambda (entry)
               (string-append "opened:" (jget entry "worktree") ":"
                              (git-worktree--branch entry))))
           (let ((opened (git-worktree-create "/repo/new tree" "feature/x")))
             (list command opened)))')"

assert_eq "workspace advertisement includes buffer preview metadata" \
    '(#t "" #t)' \
    "$(run x \
        '(begin
           (core-buffer-create "preview" "draft")
           (switch-buffer "preview")
           (replace-selection 0 0 "x" "tester")
           (let* ((buffers (jget (workspace-current-advertisement) "buffers"))
                  (entry (vector-ref buffers (- (vector-length buffers) 1))))
             (list (string=? "preview" (jget entry "name"))
                   (jget entry "path") (jget entry "modified"))))')"

assert_eq "workspace picker previews agents and buffers and opens remote buffers" \
    '(#t #t "opened:remote.sock:lib.c:/repo/lib.c")' \
    "$(run x \
        '(begin
           (define opened "")
           (set-workspace-session-provider
             (lambda ()
               (list (list "remote.sock"
                 (list (cons "workspace" "remote")
                       (cons "branch" "agent")
                       (cons "agents" (vector (list (cons "name" "bot")
                                                   (cons "status" "working")
                                                   (cons "buffer" "lib.c")
                                                   (cons "edits" 3))))
                       (cons "buffers" (vector (list (cons "name" "lib.c")
                                                    (cons "path" "/repo/lib.c")
                                                    (cons "modified" #t)))))))))
           (set-workspace-buffer-provider
             (lambda (session buffer path)
               (set! opened (string-append "opened:" session ":" buffer ":" path))))
           (workspace-switcher)
           (let ((labels (picker-items)))
             (picker-move 2) (picker-choose)
             (list (not (not (member "  -> bot · working · lib.c · 3 edits" labels)))
                   (not (not (member "  [buf] lib.c · modified · /repo/lib.c" labels)))
                   opened)))')"

assert_eq "workspace advertisement publishes normalized dashboard status" \
    '("failed" "passing" ("build needs attention"))' \
    "$(run x \
        '(begin
           (set-workspace-dashboard-status-provider
             (lambda () (list (cons "buildStatus" "failed")
                              (cons "testStatus" "passing")
                              (cons "attention" (list "build needs attention")))))
           (let ((info (workspace-current-advertisement)))
             (list (jget info "buildStatus") (jget info "testStatus")
                   (vector->list (jget info "attention")))))')"

assert_eq "workspace dashboard sorts attention first and activates through workspace policy" \
    '(#t #t "hot.sock")' \
    "$(run x \
        '(begin
           (define activated "")
           (set-workspace-session-provider
             (lambda ()
               (list
                 (list "quiet.sock"
                   (list (cons "workspace" "quiet")
                         (cons "buildStatus" "passing")
                         (cons "testStatus" "passing")))
                 (list "hot.sock"
                   (list (cons "workspace" "hot")
                         (cons "branch" "agent/fix")
                         (cons "agents" (vector (list (cons "name" "worker"))))
                         (cons "modifiedBuffers" 2)
                         (cons "pendingProposals" 1)
                         (cons "buildStatus" "failed")
                         (cons "testStatus" "passing")
                         (cons "attention" (vector "CI failed")))))))
           (set-workspace-window-provider (lambda (session) (set! activated session)))
           (workspace-dashboard)
           (let ((labels (picker-items)))
             (picker-choose)
             (list (not (not (string-position "! hot · agent/fix" (car labels))))
                   (not (not (member "    ! CI failed" labels)))
                   activated)))')"

# Agent roster (§4.1): presence is self-reported per identity and cleared on
# demand; the phase-1 invariant preserved is that edit activity is never
# self-reported (the session roster test below derives it from transactions).
assert_eq "presence announces then clears self-reported fields" \
    '((("status" . "editing")) ())' \
    "$(run x \
        '(begin (announce-presence "status" "editing")
                (let ((announced (presence "batch")))
                  (forget-presence)
                  (list announced (presence "batch"))))')"

assert_eq "presence rejects non-string field values" '"rejected"' \
    "$(run x \
        '(catch #t (lambda () (announce-presence "n" 5) "applied")
                   (lambda error "rejected"))')"

# Menu picker (§5): label->action binding lives in Scheme; keys navigate and
# choose through the ordinary mode/keymap path, and the viewer paints only the
# labels and highlighted index.
assert_eq "picker navigates and runs the chosen item through keys" \
    '("picker" ("a" "b" "c") 2 "C" "normal" #f)' \
    "$(run x \
        '(begin (define chosen "none")
                (open-picker (list (list "a" (lambda () (set! chosen "A")))
                                   (list "b" (lambda () (set! chosen "B")))
                                   (list "c" (lambda () (set! chosen "C")))))
                (let ((opened-mode (mode)) (labels (picker-items)))
                  (handle-key "j") (handle-key "j")
                  (let ((index (picker-index)))
                    (handle-key "\r")
                    (list opened-mode labels index chosen (mode) (picker-open?)))))')"

assert_eq "picker escape cancels without running an action" \
    '("none" #f "normal")' \
    "$(run x \
        '(begin (define chosen "none")
                (open-picker (list (list "only" (lambda () (set! chosen "ran")))))
                (handle-key "escape")
                (list chosen (picker-open?) (mode)))')"

assert_eq "picker index wraps around at the ends" '(2 0)' \
    "$(run x \
        '(begin (open-picker (list (list "a" (lambda () #f))
                                   (list "b" (lambda () #f))
                                   (list "c" (lambda () #f))))
                (let ((up (picker-move -1)))
                  (list up (picker-move 1))))')"

# Generic completion UI: producers supply data, while Scheme owns stable
# filtering/ranking, per-client state, and version-stamped application.
assert_eq "completion ranks prefixes before substring matches and applies selection" \
    '(("apple" "maple") 1 "maple" "maple" #f)' \
    "$(run app \
        '(begin (set-mode "insert")
                (open-completion (list (list "maple" "maple")
                                       (list "apple" "apple")
                                       (list "pear" "pear")) 0 3 "ap")
                (let ((labels (completion-items)))
                  (completion-move 1)
                  (let ((index (completion-index)) (chosen (completion-choose)))
                    (list labels index chosen (core-buffer-text)
                          (completion-open?)))))')"

assert_eq "completion rejects a stale version without editing" \
    '(#f "completion result is stale" "x!" #f)' \
    "$(run x \
        '(begin (open-completion (list (list "xyz" "xyz")) 0 1 "x")
                (set-selections (list (list 1 1)))
                (insert-text "!")
                (let ((result (completion-choose)))
                  (list result (car (reverse (messages)))
                        (core-buffer-text) (completion-open?))))')"

assert_eq "disconnect hooks discard transient picker and completion state" \
    '(#f #f)' \
    "$(run x \
        '(begin
           (open-picker (list (list "held" (lambda () #t))))
           (open-completion (list (list "x" "x")) 0 1 "x")
           (run-hook "client-disconnected" "batch")
           (list (picker-open?) (completion-open?)))')"

# Cross-session shared registers: the native boundary owns an owner-only,
# atomic byte store while Scheme validates and serializes multi-value strings.
shared_register_dir=$(mktemp -d)
assert_eq "shared register values survive across independent editor processes" \
    '("one" "two words")' \
    "$(run x "(begin
       (shared-register-configure \"$shared_register_dir\")
       (shared-register-set \"handoff\" (list \"one\" \"two words\")))")"
assert_eq "a second process reads the shared register exactly" \
    '("one" "two words")' \
    "$(run x "(begin (shared-register-configure \"$shared_register_dir\")
                      (shared-register-get \"handoff\"))")"
assert_eq "shared register push and pull bridge ordinary session registers" \
    '("alpha" "beta")' \
    "$(run x "(begin
       (shared-register-configure \"$shared_register_dir\")
       (set-register \"local\" (list \"alpha\" \"beta\"))
       (shared-register-push \"bridge\" \"local\")
       (set-register \"local\" (list))
       (shared-register-pull \"bridge\" \"local\")
       (register \"local\"))")"
assert_eq "shared register names cannot escape the configured bank" \
    '"rejected"' \
    "$(run x "(begin
       (shared-register-configure \"$shared_register_dir\")
       (catch #t
         (lambda () (shared-register-set \"../escape\" (list \"bad\")) \"accepted\")
         (lambda failure \"rejected\")))")"
test ! -e "$(dirname "$shared_register_dir")/escape"
assert_eq "readonly may consume but cannot overwrite shared registers" \
    '(("one" "two words") "denied")' \
    "$(run x "(begin
       (shared-register-configure \"$shared_register_dir\")
       (list
         (eval-string \"(shared-register-get \\\"handoff\\\")\"
                      (capability-environment \"readonly\"))
         (catch #t
           (lambda ()
             (eval-string \"(shared-register-set \\\"handoff\\\" (list \\\"bad\\\"))\"
                          (capability-environment \"readonly\"))
             \"written\")
           (lambda failure \"denied\"))))")"
rm -f "$shared_register_dir/handoff" "$shared_register_dir/bridge"
rmdir "$shared_register_dir"

# Cross-buffer changesets (§9.2): all names, versions, and edits preflight and
# all next rope snapshots are constructed before any buffer pointer changes.
assert_eq "changeset edits two buffers with one shared history identity" \
    '((1 1) "A-one" "B-two" "changeset-1" "changeset-1")' \
    "$(run ignored \
        '(begin (core-buffer-create "a" "one")
                (core-buffer-create "b" "two")
                (apply-changeset "refactor"
                  (list (list "a" 0 (list (list 0 0 "A-")))
                        (list "b" 0 (list (list 0 0 "B-")))))
                (switch-buffer "a")
                (let ((av (core-buffer-version)) (at (core-buffer-text))
                      (ak (caddr (car (core-changes-since 0)))))
                  (switch-buffer "b")
                  (list (list av (core-buffer-version)) at (core-buffer-text)
                        ak (caddr (car (core-changes-since 0))))))')"

assert_eq "one stale changeset part leaves every buffer untouched" \
    '("stale" "!A" "B" 1 0)' \
    "$(run ignored \
        '(begin (core-buffer-create "a" "A")
                (core-buffer-create "b" "B")
                (switch-buffer "a")
                (insert-text "!" "human")
                (let ((result
                        (catch #t
                          (lambda ()
                            (apply-changeset "refactor"
                              (list (list "a" 1 (list (list 0 1 "X")))
                                    (list "b" 9 (list (list 0 1 "Y")))))
                            "applied")
                          (lambda failure "stale"))))
                  (let ((av (core-buffer-version)))
                    (switch-buffer "b")
                    (let ((bt (core-buffer-text)) (bv (core-buffer-version)))
                      (switch-buffer "a")
                      (list result (core-buffer-text) bt av bv)))))')"

# Structural syntax checkpoint 1: link the vendored pure-C runtime and both
# grammars into the thin core; Scheme sees narrow read-only parse services.
assert_eq "tree-sitter exposes both grammars and parses C" \
    '(("c" "scheme") "translation_unit")' \
    "$(run 'int main(void) { return 0; }' '(list (ts-languages) (ts-parse "c"))')"

assert_eq "tree-sitter parses the extension language itself" '"program"' \
    "$(run '(define x 1)' '(ts-parse "scheme")')"

assert_eq "tree-sitter rejects an unregistered grammar" '"unknown"' \
    "$(run x '(catch #t (lambda () (ts-parse "rust") "accepted")
                    (lambda failure "unknown"))')"

assert_eq "tree-sitter query returns capture, type, and exact byte range" \
    '(("function" "function_definition" 0 28))' \
    "$(run 'int main(void) { return 0; }' \
        '(ts-query "c" "(function_definition) @function")')"

assert_eq "tree-sitter bounded query returns only captures in its byte window" \
    '(("id" "identifier" 11 12))' \
    "$(run 'int a; int b; int c;' \
        '(ts-query-range "c" "(identifier) @id" 7 13)')"

assert_eq "tree-sitter bounded query rejects an invalid byte window" \
    '"invalid-range"' \
    "$(run 'int a;' \
        '(catch #t
           (lambda () (ts-query-range "c" "(identifier) @id" 4 99) "accepted")
           (lambda failure "invalid-range"))')"

assert_eq "tree-sitter query errors are contained" '"query-error"' \
    "$(run x '(catch #t (lambda () (ts-query "c" "(not_a_c_node) @x") "accepted")
                    (lambda failure "query-error"))')"

assert_eq "tree-sitter query drives structural multi-selection" \
    '(2 ((4 5) (11 12)))' \
    "$(run 'int a; int b;' \
        '(list (ts-select "c" "(identifier) @id") (selections))')"

assert_eq "tree-sitter node-at returns the innermost named byte range" \
    '("identifier" 4 8)' \
    "$(run 'int main(void) { return 0; }' '(ts-node-at "c" 5)')"

assert_eq "tree-sitter expand climbs from an exact node to its named parent" \
    '(1 ((4 14)))' \
    "$(run 'int main(void) { return 0; }' \
        '(begin (set-selections (list (list 4 8)))
                (list (ts-expand "c") (selections)))')"

assert_eq "tree-sitter children split a function into named parts" \
    '(3 ((0 3) (4 14) (15 28)))' \
    "$(run 'int main(void) { return 0; }' \
        '(begin (set-selections (list (list 0 28)))
                (list (ts-children "c") (selections)))')"

assert_eq "tree-sitter incrementally replays deltas and matches a fresh full parse" \
    '((("id" "identifier" 4 5) ("id" "identifier" 11 12)) (1 1 1 1 1 1 3 4) #t)' \
    "$(run 'int a;' \
        '(begin (ts-query "c" "(identifier) @id")
                (core-apply-transaction "human" 0 (list (list 6 6 " int b;")))
                (let ((incremental (ts-query "c" "(identifier) @id"))
                      (status (ts-status "c"))
                      (text (core-buffer-text)))
                  (core-buffer-create "fresh-syntax" text)
                  (switch-buffer "fresh-syntax")
                  (list incremental status
                        (equal? incremental (ts-query "c" "(identifier) @id")))))')"

assert_eq "tree-sitter rebuilds cached source once for a multi-edit transaction" \
    '((1 1 1 3 1 1 3 9) #t)' \
    "$(run 'int a;
int b;
int c;' \
        '(begin (ts-query "c" "(identifier) @id")
                (core-apply-transaction
                  "human" 0
                  (list (list 4 5 "alpha\n")
                        (list 11 12 "beta")
                        (list 18 19 "gamma")))
                (let ((incremental (ts-query "c" "(identifier) @id"))
                      (status (ts-status "c"))
                      (text (core-buffer-text)))
                  (core-buffer-create "fresh-multi-syntax" text)
                  (switch-buffer "fresh-multi-syntax")
                  (list status
                        (equal? incremental (ts-query "c" "(identifier) @id")))))')"

assert_eq "tree-sitter exposes byte-and-point ranges for the last parse transition" \
    '(0 1 ((6 13 0 6 1 6)))' \
    "$(run 'int a;' \
        '(begin (ts-parse "c")
                (core-apply-transaction "human" 0 (list (list 6 6 "\nint b;")))
                (ts-changed-ranges "c"))')"

assert_eq "tree-sitter changed ranges span every version since the cached tree" \
    '((0 0 ()) (0 2 ((6 20 0 6 0 20))))' \
    "$(run 'int a;' \
        '(begin (ts-parse "c")
                (let ((initial (ts-changed-ranges "c")))
                  (core-apply-transaction "human" 0 (list (list 6 6 " int b;")))
                  (core-apply-transaction "agent" 1 (list (list 13 13 " int c;")))
                  (list initial (ts-changed-ranges "c"))))')"

assert_eq "tree-sitter highlighting is Scheme-configured neutral byte spans" \
    '((0 3 "type" "type") (4 8 "function" "function") (9 13 "type" "type") (17 23 "keyword" "keyword") (24 25 "value" "value"))' \
    "$(run 'int main(void) { return 0; }' \
        '(begin (ts-highlight-enable "c") (ts-current-highlight-spans))')"

assert_eq "stock C highlighting preserves Phase 1 keyword type call and literal coverage" \
    '(#t #t #t 3)' \
    "$(run '#include <stdio.h>
typedef Foo Bar;
int main(void) { puts("x"); char c = '\''y'\''; return 0; }' \
        '(begin
           (ts-highlight-enable "c")
           (let ((faces (map cadddr (ts-current-highlight-spans))))
             (let loop ((rest faces) (strings 0))
               (if (null? rest)
                   (list (if (member "keyword" faces) #t #f)
                         (if (member "type" faces) #t #f)
                         (if (member "function" faces) #t #f)
                         strings)
                   (loop (cdr rest)
                         (+ strings (if (string=? (car rest) "string") 1 0)))))))')"

assert_eq "stock Scheme highlighting includes block comments and characters" \
    '((0 11 "comment" "comment") (13 19 "function" "function") (23 26 "string" "string"))' \
    "$(run '#| block |# (define ch #\a)' \
        '(begin (ts-highlight-enable "scheme")
                (ts-current-highlight-spans))')"

assert_eq "render windows bound source bytes around the primary cursor" \
    '(100000 49984 32 ((16 16)))' \
    "$(run x \
        '(begin
           (core-buffer-create "large-view" (make-string 100000 #\x))
           (switch-buffer "large-view")
           (set-selections (list (list 50000 50000)))
           (let ((model (json-parse (render-view-window 16))))
             (list (core-buffer-length) (jget model "textStart")
                   (string-length (jget model "text"))
                   (map vector->list (vector->list (jget model "selections"))))))')"

assert_eq "render windows never split a UTF-8 codepoint" \
    '(6 "bb" ((0 0)))' \
    "$(run 'aa😀bb' \
        '(begin
           (set-selections (list (list 6 6)))
           (let ((model (json-parse (render-view-window 3))))
             (list (jget model "textStart") (jget model "text")
                   (map vector->list (vector->list (jget model "selections"))))))')"

assert_eq "render windows preserve multibyte UTF-8 inside JSON" \
    '(6 #t 8 ((4 4)))' \
    "$(run 'αβγ😀delta' \
        '(begin
           (set-selections (list (list 10 10)))
           (let ((model (json-parse (render-view-window 4))))
             (list (jget model "textStart")
                   (string=? (jget model "text") "😀delt")
                   (core-byte-length (jget model "text"))
                   (map vector->list (vector->list (jget model "selections"))))))')"

# Folding. The image stores ranges and clips them into the render window; what
# makes a range worth folding is not its business, which is why an outline
# plugin can own the policy without the core learning what a heading is.
assert_eq "folds normalise, merge, and report what is hidden" \
    '(((5 17)) #f #t #f (5 17) #f)' \
    "$(run 'hello
world
deep
tail' \
        '(begin
           (set-folds (list (list 11 17) (list 5 12)))
           (list (buffer-folds) (folded? 5) (folded? 9) (folded? 17)
                 (fold-at 5) (fold-at 17)))')"

# a fold reaching past the end of a shrunken buffer would hide text that is not
# there, so the range is clamped when it is read rather than when it is set
assert_eq "a fold is clamped to the buffer it is read against" '(((2 5)) ())' \
    "$(run 'abcdefgh' \
        '(begin
           (set-folds (list (list 2 400)))
           (set-selections (list (list 5 8)))
           (replace-selections "")
           (let ((clamped (buffer-folds)))
             (set-selections (list (list 0 5)))
             (replace-selections "")
             (list clamped (buffer-folds)))))')"

# a fold reaching outside the slice is clipped to it: the lines it hides still
# vanish, even though its marker then lands on the first painted row
assert_eq "the render window carries folds in local coordinates" '(((5 17)) ((1 8)))' \
    "$(run 'hello
world
deep
tail' \
        '(begin
           (set-folds (list (list 5 17)))
           (set-selections (list (list 8 8)))
           (map (lambda (radius)
                  (map vector->list
                       (vector->list (jget (json-parse (render-view-window radius))
                                           "folds"))))
                (list 16 4)))')"

assert_eq "unfolding removes the one fold under the offset" '((5 17) ((20 24)))' \
    "$(run 'hello
world
deep
tail
more
here' \
        '(begin
           (set-folds (list (list 5 17) (list 20 24)))
           (list (unfold-at 8) (buffer-folds)))')"

assert_eq "render windows execute syntax queries only inside the byte window" \
    '(28 #t)' \
    "$(run x \
        '(begin
           (core-buffer-create "large-syntax-view"
             (apply string-append (repeat "int x;\n" 100)))
           (switch-buffer "large-syntax-view")
           (set-buffer-filetype "c")
           (set-selections (list (list 350 350)))
           (let* ((before (list-ref (ts-status "c") 7))
                  (model (json-parse (render-view-window 14)))
                  (returned (- (list-ref (ts-status "c") 7) before)))
             (list (string-length (jget model "text")) (< returned 10))))')"

assert_eq "tree-sitter highlight spans advance through incremental edits" \
    '((1 4 "type" "type"))' \
    "$(run 'int x;' \
        '(begin (ts-highlight-enable "c")
                (ts-current-highlight-spans)
                (core-apply-transaction "human" 0 (list (list 0 0 " ")))
                (ts-current-highlight-spans))')"

assert_eq "unchanged highlights reuse cached spans and harmless shifts avoid queries" \
    '(2 2 2 #t #t)' \
    "$(run 'int x;' \
        '(begin (ts-highlight-enable "c")
                (let* ((first (ts-current-highlight-spans))
                       (first-count (list-ref (ts-status "c") 6))
                       (second (ts-current-highlight-spans))
                       (second-count (list-ref (ts-status "c") 6)))
                  (core-apply-transaction "human" 0 (list (list 0 0 " ")))
                  (let ((third (ts-current-highlight-spans)))
                    (list first-count second-count (list-ref (ts-status "c") 6)
                          (equal? first second) (not (equal? first third))))))')"

assert_eq "partial highlighting re-queries text damage and equals a full query" \
    '(3 ((0 3 "type" "type") (4 9 "function" "function") (10 14 "type" "type") (18 24 "keyword" "keyword") (25 26 "value" "value")) #t)' \
    "$(run 'int main(void) { return 0; }' \
        '(begin (ts-highlight-enable "c")
                (ts-current-highlight-spans)
                (core-apply-transaction "human" 0 (list (list 4 8 "entry")))
                (let* ((partial (ts-current-highlight-spans))
                       (count (list-ref (ts-status "c") 6))
                       (config (get-entry "c" *ts-highlight-configs*))
                       (full (ts-highlight-captures
                               (ts-query "c" (car config)) (cadr config))))
                  (list count partial (equal? partial full))))')"

assert_eq "partial highlighting matches a full query after structural replacement" \
    '(3 #t)' \
    "$(run 'int a; int b; int c;' \
        '(begin (ts-highlight-enable "c")
                (ts-current-highlight-spans)
                (core-apply-transaction
                  "human" 0
                  (list (list 7 13 "int bee(void) { return 1; }")))
                (let* ((partial (ts-current-highlight-spans))
                       (count (list-ref (ts-status "c") 6))
                       (config (get-entry "c" *ts-highlight-configs*))
                       (full (ts-highlight-captures
                               (ts-query "c" (car config)) (cadr config))))
                  (list count (equal? partial full))))')"

assert_eq "bounded highlight refresh returns only the damaged capture" \
    '(20 21 1 #t)' \
    "$(run 'int a;
int b;
int c;
int d;
int e;
int f;
int g;
int h;
int i;
int j;' \
        '(begin (ts-highlight-enable "c")
                (ts-current-highlight-spans)
                (let ((before (list-ref (ts-status "c") 7)))
                  (core-apply-transaction
                    "human" 0 (list (list 35 38 "char")))
                  (let* ((partial (ts-current-highlight-spans))
                         (after (list-ref (ts-status "c") 7))
                         (config (get-entry "c" *ts-highlight-configs*))
                         (full (ts-highlight-captures
                                 (ts-query "c" (car config)) (cadr config))))
                    (list before after (- after before)
                          (equal? partial full)))))')"

assert_eq "Scheme filetype routing infers grammar, selection, and highlighting" \
    '("c" "c" 2 ((4 5) (11 12)) ((0 3 "type" "type") (7 10 "type" "type")))' \
    "$(run 'int a; int b;' \
        '(begin (set-buffer-filetype "c")
                (list (buffer-filetype) (ts-current-language)
                      (syntax-select "(identifier) @id") (selections)
                      (ts-current-highlight-spans)))')"

assert_eq "syntax-select is an interactive late-bound command" \
    '(2 ((4 5) (11 12)))' \
    "$(run 'int a; int b;' \
        '(begin (set-buffer-filetype "c")
                (list (execute-command "syntax-select" "(identifier) @id")
                      (selections)))')"

assert_eq "buffer filetype routing is independent across named buffers" \
    '("scheme" "c")' \
    "$(run '(define x 1)' \
        '(begin (set-buffer-filetype "scheme")
                (core-buffer-create "other-language" "int x;")
                (switch-buffer "other-language")
                (set-buffer-filetype "c")
                (let ((other (buffer-filetype)))
                  (switch-buffer "*scratch*")
                  (list (buffer-filetype) other)))')"

assert_eq "forked buffers inherit syntax routing and then parse incrementally" \
    '("c" ((1 4 "type" "type")) (1 1 1 1 1 1 1 1))' \
    "$(run 'int x;' \
        '(begin
           (set-buffer-filetype "c")
           (fork-buffer "syntax-fork")
           (ts-current-highlight-spans)
           (core-apply-transaction "fork" 0 (list (list 0 0 " ")))
           (list (buffer-filetype) (ts-current-highlight-spans)
                 (ts-status "c")))')"

assert_eq "proposal branches inherit source syntax and highlighting" \
    '("c" ((0 3 "type" "type")) (1 1 0 0 0 0 1 1))' \
    "$(run 'int x;' \
        '(begin
           (set-buffer-filetype "c")
           (propose-edits "syntax-proposal" "agent" (list (list 4 5 "name")))
           (switch-buffer "syntax-proposal")
           (list (buffer-filetype) (ts-current-highlight-spans)
                 (ts-status "c")))')"

syntax_file_test=$(mktemp /tmp/kmacs-syntax-XXXXXX.C)
printf '%s' 'int main(void) { return 0; }' >"$syntax_file_test"
assert_eq "opening a file infers syntax and enables highlighting" \
    '("c" "c" ((0 3 "type" "type") (4 8 "function" "function") (9 13 "type" "type") (17 23 "keyword" "keyword") (24 25 "value" "value")))' \
    "$(run '' \
        "(begin (open-file \"$syntax_file_test\")
                (list (buffer-filetype) (ts-current-language)
                      (ts-current-highlight-spans)))")"
rm "$syntax_file_test"

# Stock git extension (DESIGN §9.5): git state is read through the native
# core-capture shell mechanism and parsed in Scheme; the status buffer's cursor
# line maps back to a file entry so s/u/g stage, unstage, and refresh. The
# migrated phase-1 invariant is exactly this capture -> parse -> cursor -> action
# loop over a VCS-agnostic core. The batch host is launched inside a throwaway
# repository so core-capture runs git in that working tree.
phase2_dir=$(pwd)
git_repo=$(mktemp -d)
(
    cd "$git_repo"
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'hello\n' > a.txt
    printf 'quoted\n' > "quote's.txt"
    git add a.txt "quote's.txt"
    git commit -qm init
    git branch -M main
    printf 'x\n' >> a.txt
    printf 'n\n' > b.txt
)
blame_commit=$(cd "$git_repo" && git rev-parse HEAD)

assert_eq "git blame safely quotes an apostrophe-bearing filename" \
    "\"$blame_commit 1 1 1\"" \
    "$(cd "$git_repo" && "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        '(git-blame-line "quote'"'"'s.txt" 1)')"

assert_eq "git status is captured, parsed, and staged through the buffer keymap" \
    '("main" ((" M" "a.txt") ("??" "b.txt")) (" M" "a.txt") (("M " "a.txt") ("??" "b.txt")) "git-status")' \
    "$(cd "$git_repo" && "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        '(begin
           (git-status)
           (let ((branch (git-current-branch)) (before (git-status-entries)))
             (handle-key "j") (handle-key "j")
             (let ((under (git--entry-at-cursor)))
               (handle-key "s")
               (list branch before under (git-status-entries) (mode)))))')"

# The confined git surface: a readonly profile reads status (its granted
# procedure runs core-capture as the real rootlet procedure) but can neither
# open the edit-authority status buffer nor reach the raw shell primitive.
git_reset_repo=$(mktemp -d)
(
    cd "$git_reset_repo"
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'hello\n' > a.txt
    git add a.txt
    git commit -qm init
    printf 'x\n' >> a.txt
)
assert_eq "readonly may read git but neither open its buffer nor run shell" \
    '(((" M" "a.txt")) "denied" "denied")' \
    "$(cd "$git_reset_repo" && "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        '(list
           (eval-string "(git-status-entries)" (capability-environment "readonly"))
           (catch #t (lambda () (eval-string "(git-status)" (capability-environment "readonly")) "opened")
                     (lambda error "denied"))
           (catch #t (lambda () (eval-string "(core-capture \"echo x\")" (capability-environment "readonly")) "ran")
                     (lambda error "denied")))')"
rm -rf "$git_repo" "$git_reset_repo"

# The signature layer REPLACES the rootlet binding, so every caller goes
# through its arity check -- including the editor's own Scheme. There was no
# way to declare an optional parameter, so four procedures written with `. rest`
# had their optional argument silently disabled: `investigation-export` could
# not export anything but the ACTIVE investigation despite being written to
# take a root, and `register-typed-entries` documented an omission that could
# not work from anywhere. The signature always won and never said so.
assert_eq "an optional parameter may be omitted or supplied" '(() () 0 #f)' \
    "$(run x '(list (register-typed-entries) (register-typed-entries "mark")
                    (open-register-picker) (workspace-context))')"
assert_eq "an optional parameter still refuses extra and wrong-typed arguments" \
    '("register-typed-entries expected 0 to 1 argument(s), got 2" "register-typed-entries expected string for type, got 42")' \
    "$(run x '(let ((why (lambda (thunk) (catch #t thunk (lambda e (car (cadr e)))))))
                (list (why (lambda () (register-typed-entries "mark" "extra")))
                      (why (lambda () (register-typed-entries 42)))))')"
# ...and an omitted parameter is not advertised as required to an agent
assert_eq "an optional parameter is not required in the tool schema" '(#t #f)' \
    "$(run x '(let* ((all (tool-schemas))
                     (at (string-position "\"register_typed_entries\"" all 0))
                     (chunk (substring all at (min (string-length all) (+ at 400)))))
                (list (if (string-position "\"type\":{" chunk 0) #t #f)
                      (if (string-position "\"required\":[\"type\"]" chunk 0) #t #f)))')"

# Exporting a NAMED investigation, which the arity check had made unreachable:
# the graph must survive the JSON round trip whole -- every node, every
# relation, every label -- because losing it is losing the user's notes.
assert_eq "an investigation survives export and import intact" '(4 4 #t #t #t)' \
    "$(run x '(begin
       (core-buffer-create "inv" "hello\nworld\n") (core-buffer-switch "inv")
       (set-selections (list (list 0 5)))
       (let* ((root (investigation-add-current "root note"))
              (a (investigation-add-child root "finding" "child A" (list (cons "note" "aaa"))))
              (b (investigation-add-child root "question" "child B" (list)))
              (c (investigation-add-child a "finding" "grandchild" (list))))
         (investigation-relate b "supports" c)
         (let* ((exported (investigation-export root))
                (new-root (investigation-import exported))
                (one (json-parse exported))
                (two (json-parse (investigation-export new-root)))
                (field (lambda (doc key which)
                         (sort! (map (lambda (n) (jget n key))
                                     (vector->list (jget doc which))) string<?))))
           (list (length (jget two "nodes")) (length (jget two "relations"))
                 (equal? (field one "label" "nodes") (field two "label" "nodes"))
                 (equal? (field one "kind" "nodes") (field two "kind" "nodes"))
                 (equal? (field one "type" "relations")
                         (field two "type" "relations"))))))')"

# A confined client can only PROPOSE, which is the design -- but "only propose"
# should not mean "propose without end". A fork shares structure with its
# source, so this is not a memory bound: two and a half thousand proposals over
# a 121 KB buffer cost under a megabyte. What they cost is the USER, because
# each one renders into their buffer every frame and stays until a person
# answers it. Counted per client, so one agent cannot fill the table and deny
# the user or another agent the ability to propose at all.
assert_eq "a client has a bounded number of proposals waiting at once" \
    '(64 too-many-proposals 200 65 0 "again")' \
    "$(run x '(begin
       (core-buffer-create "limited" "alpha beta gamma") (core-buffer-switch "limited")
       (let ((stopped (catch #t
                        (lambda ()
                          (do ((i 0 (+ i 1))) ((= i 500))
                            (propose-edits (string-append "p" (number->string i)) "a"
                                           (list (list 0 5 "X"))))
                          (quote never))
                        (lambda e (car e)))))
         (core-buffer-switch "limited")
         (let ((reached (length (proposal-names))))
           (set-option "proposal-limit" 200)
           (propose-edits "extra" "a" (list (list 0 5 "X")))
           (core-buffer-switch "limited")
           (let ((raised (length (proposal-names))))
             (reject-proposals)
             (core-buffer-switch "limited")
             (list reached stopped (option "proposal-limit") raised
                   (length (proposal-names))
                   (propose-edits "again" "a" (list (list 0 5 "X"))))))))')"

# JSON reader/writer (scm/json.scm): object=alist, array=vector, null='null.
# These name the awkward cases a real LSP byte stream hits.
assert_eq "json parses nested objects and arrays" '2' \
    "$(run x '(vector-ref (cdr (assoc "b" (cdr (assoc "a" (json-parse "{\"a\":{\"b\":[1,2,3]}}"))))) 1)')"
assert_eq "json decodes a unicode escape to UTF-8 bytes" '2' \
    "$(run x '(string-length (json-parse "\"\\u00e9\""))')"
assert_eq "json combines a surrogate pair into one codepoint" '4' \
    "$(run x '(string-length (json-parse "\"\\uD83D\\uDE00\""))')"
assert_eq "json round-trips raw multibyte UTF-8 without re-encoding bytes" '#t' \
    "$(run x '(string=? "é😀" (json-parse (json-serialize "é😀")))')"
assert_eq "json round-trips objects, arrays, literals, and escapes" \
    '"{\"a\":1,\"b\":[true,false,null],\"s\":\"x\\ny\"}"' \
    "$(run x '(json-serialize (json-parse "{\"a\":1,\"b\":[true,false,null],\"s\":\"x\\ny\"}"))')"
assert_eq "json distinguishes empty object from empty array both ways" \
    '("{}" "[]" () #())' \
    "$(run x '(list (json-serialize (quote ())) (json-serialize (vector)) (json-parse "{}") (json-parse "[]"))')"

# A surrogate is HALF of a character and is never one on its own. Requiring a
# following \u after a high surrogate was not enough: whatever came next went
# into the pairing arithmetic unchecked, so "\ud800A" produced U+2441 and ate
# the A -- and a LOW surrogate arriving first was not examined at all, so it
# was encoded as three bytes of invalid UTF-8 and written into the buffer.
# Both silent, both the mojibake class: text that is wrong and looks like text.
assert_eq "json refuses a high surrogate followed by an ordinary escape" 'json-parse' \
    "$(run x '(catch #t (lambda () (json-parse "\"\\ud800\\u0041\"")) (lambda e (car e)))')"
assert_eq "json refuses two high surrogates in a row" 'json-parse' \
    "$(run x '(catch #t (lambda () (json-parse "\"\\ud800\\ud800\"")) (lambda e (car e)))')"
assert_eq "json refuses a lone low surrogate" 'json-parse' \
    "$(run x '(catch #t (lambda () (json-parse "\"\\udc00\"")) (lambda e (car e)))')"
assert_eq "json still combines the boundary pair" '4' \
    "$(run x '(string-length (json-parse "\"\\udbff\\udfff\""))')"

# `number->string` writes every number scheme has, and JSON has four of them.
# `1e400` overflowed to +inf.0 on the way IN and came back out as the text
# "+inf.0" -- so one oversized number from a language server made the editor
# write a frame no JSON parser could read, which desynchronises the connection
# rather than failing anything nearby.
assert_eq "json refuses a number that overflows to infinity" 'json-parse' \
    "$(run x '(catch #t (lambda () (json-parse "1e400")) (lambda e (car e)))')"
assert_eq "json still accepts one that underflows to zero" '0.0' \
    "$(run x '(json-parse "1e-400")')"
# The surrogate range has three boundaries and all three matter: the last BMP
# value before it, the first after it, and the two ends of a real pair.
assert_eq "json accepts the values either side of the surrogate range" '(3 3 4 4)' \
    "$(run x '(map (lambda (t) (string-length (json-parse t)))
                   (list "\"\\ud7ff\"" "\"\\ue000\"" "\"\\ud800\\udc00\"" "\"\\udbff\\udfff\""))')"
assert_eq "json refuses a high surrogate paired with a non-low one" '(json-parse json-parse)' \
    "$(run x '(map (lambda (t) (catch #t (lambda () (json-parse t)) (lambda e (car e))))
                   (list "\"\\ud800\\udbff\"" "\"\\ud800\\ue000\""))')"

# Refusing an out-of-range number is not only about infinity. s7 has no
# bignums, so a value past int64 can only be kept as an imprecise float --
# which is the silent-corruption shape this whole surface keeps producing. The
# property is that everything representable round-trips EXACTLY, including
# 2^53+1 where a double would already have lost, and everything else raises.
assert_eq "every int64 survives the round trip exactly, and nothing beyond it slips through" \
    '("9007199254740991" "9007199254740993" "9223372036854775807" "-9223372036854775808" raised raised raised)' \
    "$(run x '(map (lambda (n)
                     (catch #t (lambda () (json-serialize (json-parse n)))
                              (lambda e (quote raised))))
                   (list "9007199254740991" "9007199254740993"
                         "9223372036854775807" "-9223372036854775808"
                         "9223372036854775808" "-9223372036854775809"
                         "12345678901234567890"))')"

assert_eq "json refuses to write numbers it has no syntax for" \
    '(json-serialize json-serialize json-serialize "1.5" "-42")' \
    "$(run x '(let ((tag (lambda (thunk) (catch #t thunk (lambda e (car e))))))
                (list (tag (lambda () (json-serialize (/ 1 3))))
                      (tag (lambda () (json-serialize (sqrt -1))))
                      (tag (lambda () (json-serialize (expt 10. 400))))
                      (json-serialize 1.5)
                      (json-serialize -42)))')"

assert_eq "lsp answers workspace configuration requests from Scheme policy" \
    '"[{\"enabled\":true},null]"' \
    "$(run x \
        '(let ((sent (list)) (original lsp-send))
           (set! lsp-send (lambda (id payload) (set! sent (cons payload sent))))
           (lsp-set-configuration "demo" (list (cons "enabled" #t)))
           (lsp-on-message 1
             (list (cons "id" 7) (cons "method" "workspace/configuration")
                   (cons "params"
                     (list (cons "items"
                       (vector (list (cons "section" "demo"))
                               (list (cons "section" "missing"))))))))
           (set! lsp-send original)
           (json-serialize (cdr (assoc "result" (car sent)))))')"

assert_eq "lsp exposes workspace folders and rejects unknown requests honestly" \
    '("[{\"uri\":\"file:///work/root\",\"name\":\"root\"}]" -32601 null)' \
    "$(run x \
        '(let ((sent (list)) (original lsp-send))
           (set! lsp-send (lambda (id payload) (set! sent (cons payload sent))))
           (add-workspace-root "/work/root")
           (lsp-on-message 1 (list (cons "id" 8)
                                   (cons "method" "workspace/workspaceFolders")))
           (let ((folders (json-serialize (cdr (assoc "result" (car sent))))))
             (lsp-on-message 1 (list (cons "id" 9) (cons "method" "unknown/request")))
             (let ((code (jref (car sent) "error" "code")))
               (lsp-on-message 1 (list (cons "id" 10)
                 (cons "method" "client/registerCapability")))
               (let ((registered (cdr (assoc "result" (car sent)))))
                 (set! lsp-send original)
                 (list folders code registered)))))')"

# Content-Length framing (scm/lsp-frame.scm): cut complete frames out of the
# byte stream, retaining a partial tail across chunks, ignoring extra headers.
assert_eq "lsp framing cuts one complete Content-Length message" '("{}" "rest")' \
    "$(run x '(let ((r (lsp--extract-frame "Content-Length: 2\r\n\r\n{}rest"))) (list (car r) (cdr r)))')"
assert_eq "lsp framing returns false on an incomplete body" '#f' \
    "$(run x '(lsp--extract-frame "Content-Length: 5\r\n\r\nab")')"
assert_eq "lsp framing reassembles a message split across chunks" '("[1,2,3]" "{}")' \
    "$(run x '(begin (define got (list))
                     (set! *frame-jobs* (put-entry 99 (cons (lambda (m) (set! got (append got (list m)))) "") *frame-jobs*))
                     (dispatch-frames 99 "Content-Length: 7\r\n\r\n[1," #f 0)
                     (dispatch-frames 99 "2,3]Content-Length: 2\r\n\r\n{}" #f 0)
                     got)')"
assert_eq "lsp framing skips extra headers and signals closed at exit" '("{}" closed)' \
    "$(run x '(begin (define got (list))
                     (set! *frame-jobs* (put-entry 5 (cons (lambda (m) (set! got (append got (list m)))) "") *frame-jobs*))
                     (dispatch-frames 5 "Content-Length: 2\r\nContent-Type: x\r\n\r\n{}" #t 0)
                     got)')"

# Position translation (scm/lsp-position.scm): LSP (line,character) <-> flat byte
# offset, with character counted in utf-8 bytes or utf-16 units. The migrated
# phase-1 invariant is that a utf-16 server sees an astral char as two units.
assert_eq "lsp byte offset maps to a 0-based line and column" '(1 1)' \
    "$(run x '(lsp-position-of-byte "abc\ndef" 5 "utf-8")')"
assert_eq "lsp position maps back to the same byte offset" '5' \
    "$(run x '(lsp-byte-of-position "abc\ndef" 1 1 "utf-8")')"
# an astral codepoint (emoji, 4 UTF-8 bytes) is two utf-16 units but one byte-run
assert_eq "lsp utf-16 counts an astral char as two units" '(0 3)' \
    "$(run x '(lsp-position-of-byte (string-append "a" (string (integer->char 240) (integer->char 159) (integer->char 152) (integer->char 128)) "b") 5 "utf-16")')"
assert_eq "lsp utf-8 counts an astral char by its bytes" '(0 5)' \
    "$(run x '(lsp-position-of-byte (string-append "a" (string (integer->char 240) (integer->char 159) (integer->char 152) (integer->char 128)) "b") 5 "utf-8")')"
assert_eq "lsp utf-16 position inverts back to the byte offset" '5' \
    "$(run x '(lsp-byte-of-position (string-append "a" (string (integer->char 240) (integer->char 159) (integer->char 152) (integer->char 128)) "b") 0 3 "utf-16")')"
assert_eq "lsp column past the line end clamps to the line" '2' \
    "$(run x '(lsp-byte-of-position "ab\ncd" 0 99 "utf-8")')"

# An offset in the MIDDLE of a character is not a position any encoding can
# name, and the two encodings used to disagree about where it was: utf-8
# reported the raw byte delta (still mid-character) while utf-16 rounded up
# past the whole character. The same buffer offset addressed two different
# points in the text depending on what the server had negotiated. Both snap to
# the start of the containing character now, which is the rule the rest of the
# editor already follows.
emoji='(string-append (string (integer->char 240) (integer->char 159) (integer->char 142) (integer->char 137)) "z")'
assert_eq "lsp utf-8 snaps a mid-character offset to the character start" '(0 0)' \
    "$(run x "(lsp-position-of-byte $emoji 2 \"utf-8\")")"
assert_eq "lsp utf-16 snaps a mid-character offset to the character start" '(0 0)' \
    "$(run x "(lsp-position-of-byte $emoji 2 \"utf-16\")")"
# A server speaking utf-8 chooses the `character` itself, so one that counts
# codepoints -- or simply has a bug -- hands back an offset inside a character.
# Editing there writes a stray continuation byte to the file, which is the
# selection-boundary defect arriving over the network instead of from undo.
assert_eq "lsp refuses to hand back a byte offset inside a character" '0' \
    "$(run x "(lsp-byte-of-position $emoji 0 2 \"utf-8\")")"
# ...and half of a surrogate pair stops BEFORE the character, snapping the same
# direction as everything else rather than rounding up past it.
assert_eq "lsp utf-16 half of a surrogate pair snaps down" '0' \
    "$(run x "(lsp-byte-of-position $emoji 0 1 \"utf-16\")")"
assert_eq "lsp negative line and character do not escape the text" '0' \
    "$(run x '(lsp-byte-of-position "ab\ncd" -1 -5 "utf-8")')"

# Line starts moved into the core because the diagnostic overlay locates every
# diagnostic in the current text once a frame; the scheme scanner is still the
# definition of the answer, so the two must agree exactly.
assert_eq "the native and scheme line scanners agree" '#t' \
    "$(run x '(let loop ((cases (list "" "\n" "a" "a\n" "\n\n" "a\nb" "a\nb\n" "\na" "x\n\ny\n\n")))
                (cond ((null? cases) #t)
                      ((equal? (core-line-starts (car cases))
                               (lsp--scan-lines-in-scheme (car cases)))
                       (loop (cdr cases)))
                      (else (car cases))))')"

schema_value=$(run '' '(tool-schemas)')
python3 - "$schema_value" <<'PY'
import ast
import ast
import json
import sys

schemas = json.loads(ast.literal_eval(sys.argv[1]))
by_name = {schema["name"]: schema for schema in schemas}
assert "core_buffer_text" in by_name
assert "set_selections" in by_name
assert "core_stop" not in by_name
slice_schema = by_name["core_buffer_slice"]["inputSchema"]
assert slice_schema["required"] == ["start", "end"]
assert slice_schema["properties"]["start"]["type"] == "integer"
PY

session_tmp=$(mktemp -d)
session_socket=$session_tmp/kmacs.sock
session_log=$session_tmp/server.log
capability_map=$session_tmp/capabilities
denied_side_effect=$session_tmp/denied
server_pid=
cleanup_session_test() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    [ ! -e "$session_socket" ] || rm "$session_socket"
    [ ! -e "$session_log" ] || rm "$session_log"
    [ ! -e "$capability_map" ] || rm "$capability_map"
    [ ! -e "$denied_side_effect" ] || rm "$denied_side_effect"
    rm -f "$session_tmp"/*.kmacs "$session_tmp/ghost.sock"
    rmdir "$session_tmp" 2>/dev/null || true
}
trap cleanup_session_test EXIT HUP INT TERM

printf '%s\n' 'registry trusted' 'helper readonly' 'first editor' 'second editor' 'reader readonly' 'returner editor' \
    >"$capability_map"
bin/kmacs-core --server kmacs.scm abc "$session_socket" "$capability_map" \
    >"$session_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$session_socket" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
if [ ! -S "$session_socket" ]; then
    printf 'FAIL: session socket was not created\n' >&2
    sed -n '1,80p' "$session_log" >&2
    exit 1
fi
test "$(python3 - "$session_socket" <<'PY'
import os
import stat
import sys
print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))
PY
)" = "0o600"

assert_eq "session client helper binds an explicit identity" '"helper"' \
    "$(./kmacs-client.py --client helper "$session_socket" '(core-current-client)')"

assert_eq "workspace context survives a viewer disconnect and restores on reconnect" \
    '("context-buffer" ((2 4)) "review")' \
    "$(./kmacs-client.py --client returner "$session_socket" \
        '(begin
           (core-buffer-create "context-buffer" "abcdef")
           (switch-buffer "context-buffer")
           (set-selections (list (list 2 4)))
           (set-mode "review")
           (list (core-buffer-name) (selections) (mode)))')"
assert_eq "reconnected viewer lands in its saved workspace context" \
    '("context-buffer" ((2 4)) "review")' \
    "$(./kmacs-client.py --client returner "$session_socket" \
        '(list (core-buffer-name) (selections) (mode))')"

assert_eq "workspace registry discovers the live sibling session socket" \
    '(("kmacs.sock" #f))' \
    "$(./kmacs-client.py --client helper "$session_socket" '(workspace-sessions)')"
assert_eq "workspace announcement becomes the switcher's default discovery metadata" \
    '(("kmacs.sock" "project - clean"))' \
    "$(./kmacs-client.py --client registry "$session_socket" \
        '(begin (workspace-announce "project - clean") (workspace-sessions))')"
assert_eq "structured workspace announcement round-trips through the native registry" \
    '("fabric" "kmacs:fabric" "tmux" #t)' \
    "$(./kmacs-client.py --client registry "$session_socket" \
        '(begin
           (set-workspace-id "fabric")
           (workspace-meta-set "host" "tmux")
           (workspace-meta-set "host-target" "kmacs:fabric")
           (workspace-announce-current)
           (let ((info (cadar (workspace-sessions))))
             (list (jget info "workspace") (jget info "hostTarget")
                   (jget info "host")
                   (if (vector? (jget info "agents")) #t #f))))')"

printf stale >"$session_tmp/dead.sock.kmacs"
python3 - "$session_tmp/ghost.sock" <<'PY'
import socket
import sys

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.bind(sys.argv[1])
sock.close()
PY
printf conservative >"$session_tmp/ghost.sock.kmacs"
assert_eq "workspace reaping removes only advertisements with a missing socket" '1' \
    "$(./kmacs-client.py --client registry "$session_socket" '(workspace-reap)')"
test ! -e "$session_tmp/dead.sock.kmacs"
test -e "$session_tmp/ghost.sock.kmacs"
assert_eq "editor clients cannot publish workspace registry metadata" '"rejected"' \
    "$(./kmacs-client.py --client first "$session_socket" \
        '(catch #t (lambda () (workspace-announce "forged") "accepted")
                   (lambda error "rejected"))')"

python3 - "$session_socket" "$denied_side_effect" <<'PY'
import ast
import json
import os
import select
import socket
import sys
import time

path = sys.argv[1]
denied_side_effect = sys.argv[2]

def frame(kind, payload_text):
    payload = payload_text.encode()
    return f"{kind} {len(payload)}\n".encode() + payload

def receive_frame(client):
    header = bytearray()
    while not header.endswith(b"\n"):
        chunk = client.recv(1)
        if not chunk:
            raise AssertionError("server closed before response header")
        header.extend(chunk)
    kind, raw_length = header[:-1].decode().split(" ", 1)
    remaining = int(raw_length)
    payload = bytearray()
    while len(payload) < remaining:
        chunk = client.recv(remaining - len(payload))
        if not chunk:
            raise AssertionError("server closed during response payload")
        payload.extend(chunk)
    return kind, payload.decode()

def receive(client):
    kind, payload = receive_frame(client)
    assert kind == "OK", (kind, payload)
    return payload

first = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
second = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
first.settimeout(3)
second.settimeout(3)
first.connect(path)
second.connect(path)

first.sendall(frame("HELLO", "first"))
second.sendall(frame("HELLO", "second"))
assert receive(first) == '#t'
assert receive(second) == '#t'

# A same-version client-local mode change wakes only its subscribed owner, even
# though both clients view the same buffer. Reconnect afterward to clear WATCH
# state before the rest of the request/response assertions.
first.sendall(frame("WATCH", "version"))
second.sendall(frame("WATCH", "version"))
assert receive(first) == '#t'
assert receive(second) == '#t'
first.sendall(frame("EVAL", '(set-mode "insert")'))
assert receive(first) == '"insert"'
kind, payload = receive_frame(first)
assert kind == "EVENT" and payload == "0", (kind, payload)
readable, _, _ = select.select([second], [], [], 0.15)
assert not readable, "peer received another client's view-only event"

joining = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
joining.settimeout(3)
joining.connect(path)
joining.sendall(frame("HELLO", "reader"))
assert receive(joining) == '#t'
assert receive_frame(first) == ("EVENT", "0")
assert receive_frame(second) == ("EVENT", "0")
joining.close()
assert receive_frame(first) == ("EVENT", "0")
assert receive_frame(second) == ("EVENT", "0")

first.sendall(frame("EVAL", '(announce-presence "status" "testing-events")'))
assert receive(first) == '"testing-events"'
assert receive_frame(first) == ("EVENT", "0")
assert receive_frame(second) == ("EVENT", "0")
first.sendall(frame("EVAL", '(forget-presence)'))
assert receive(first) == '"first"'
assert receive_frame(first) == ("EVENT", "0")
assert receive_frame(second) == ("EVENT", "0")
first.close()
second.close()
time.sleep(0.12)
first = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
second = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
first.settimeout(3)
second.settimeout(3)
first.connect(path)
second.connect(path)
first.sendall(frame("HELLO", "first"))
second.sendall(frame("HELLO", "second"))
assert receive(first) == '#t'
assert receive(second) == '#t'

first.sendall(frame("EVAL", '(begin (set-mode "normal") (handle-key "i") (mode))'))
assert receive(first) == '"insert"'
second.sendall(frame("EVAL", '(mode)'))
assert receive(second) == '"normal"'
first.sendall(frame("EVAL", '(begin (handle-key "escape") (mode))'))
assert receive(first) == '"normal"'

first.sendall(frame("EVAL", '(begin (set-mode "insert") '
                             '(open-completion (list (list "alpha" "A")) 0 0 "") '
                             '(list (completion-open?) (mode)))'))
assert receive(first) == '(#t "insert")'
second.sendall(frame("EVAL", '(list (completion-open?) (mode))'))
assert receive(second) == '(#f "normal")'
first.sendall(frame("EVAL", '(begin (handle-key "escape") '
                             '(list (completion-open?) (mode)))'))
assert receive(first) == '(#f "normal")'

first.sendall(frame("EVAL", '(begin (handle-key "?") (messages))'))
assert receive(first) == '("unbound key: ?")'
second.sendall(frame("EVAL", '(messages)'))
assert receive(second) == '()'

first.sendall(frame("EVAL", '(list (core-current-client) (clients))'))
assert receive(first) == '("first" ("first" "second"))'

first.sendall(frame("EVAL", '(begin (core-buffer-create "notes" "note") '
                             '(switch-buffer "notes") '
                             '(set-selections (list (list 0 1))) '
                             '(list (core-buffer-name) (core-buffer-text) (selections)))'))
assert receive(first) == '("notes" "note" ((0 1)))'
second.sendall(frame("EVAL", '(list (core-buffer-name) (core-buffer-text) (selections))'))
assert receive(second) == '("*scratch*" "abc" ((0 0)))'
second.sendall(frame("EVAL", '(begin (switch-buffer "notes") '
                              '(set-selections (list (list 1 2))) '
                              '(replace-selections "O" "second") '
                              '(list (core-buffer-text) (selections)))'))
assert receive(second) == '("nOte" ((1 2)))'
first.sendall(frame("EVAL", '(list (core-buffer-text) (selections) (core-buffer-version))'))
assert receive(first) == '("nOte" ((0 1)) 1)'
first.sendall(frame("EVAL", '(switch-buffer "*scratch*")'))
second.sendall(frame("EVAL", '(switch-buffer "*scratch*")'))
assert receive(first) == '"*scratch*"'
assert receive(second) == '"*scratch*"'

first.sendall(frame("EVAL", '(propose-edits "held-preview" "first" '
                             '(list (list 0 1 "P")))'))
assert receive(first) == '"held-preview"'
second.sendall(frame("EVAL", '(begin (switch-buffer "held-preview") '
                              '(list (core-buffer-name) (core-buffer-text)))'))
assert receive(second) == '("held-preview" "Pbc")'
first.sendall(frame("EVAL", '(reject-proposal "held-preview")'))
assert receive(first) == '"held-preview"'
second.sendall(frame("EVAL", '(list (core-buffer-name) (core-buffer-text))'))
assert receive(second) == '("held-preview" "Pbc")'
second.sendall(frame("EVAL", '(switch-buffer "*scratch*")'))
assert receive(second) == '"*scratch*"'

unauthenticated = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
unauthenticated.connect(path)
unauthenticated.sendall(frame("EVAL", '(core-buffer-text)'))
assert unauthenticated.recv(1) == b""
unauthenticated.close()

oversized_header = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
oversized_header.connect(path)
oversized_header.sendall(b"X" * 64)
assert oversized_header.recv(1) == b""
oversized_header.close()

# A malformed peer is contained to its connection; the session stays usable.
first.sendall(frame("EVAL", '(core-buffer-text)'))
assert receive(first) == '"abc"'

duplicate = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
duplicate.connect(path)
duplicate.sendall(frame("HELLO", "first"))
assert duplicate.recv(1) == b""
duplicate.close()

unmapped = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
unmapped.connect(path)
unmapped.sendall(frame("HELLO", "stranger"))
assert unmapped.recv(1) == b""
unmapped.close()

reader = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
reader.connect(path)
reader.sendall(frame("HELLO", "reader"))
assert receive(reader) == '#t'
reader.sendall(frame("EVAL", '(list (core-current-client) (core-current-profile) '
                              '(core-buffer-text))'))
assert receive(reader) == '("reader" "readonly" "abc")'
reader.sendall(frame("EVAL", '(invoke-tool "core_buffer_text" (list))'))
assert receive(reader) == '"abc"'
reader.sendall(frame("EVAL", '(invoke-tool "set_selections" '
                              '(list (list (list 0 1))))'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
reader.sendall(frame("EVAL", '(tool-schemas)'))
readonly_schemas = json.loads(ast.literal_eval(receive(reader)))
readonly_names = {schema["name"] for schema in readonly_schemas}
assert "core_buffer_text" in readonly_names
assert "core_changes_since" in readonly_names
assert "author_stats" in readonly_names
assert "client_activity" in readonly_names
assert "set_selections" not in readonly_names
assert "open_file" not in readonly_names
assert "reload_buffer" not in readonly_names
assert "merge_disk_buffer" not in readonly_names
assert "propose_edits" in readonly_names
assert "proposal_overlays" in readonly_names
assert "reject_proposals" in readonly_names
assert "accept_proposal" not in readonly_names
assert "accept_proposals" not in readonly_names
reader.sendall(frame("EVAL", '(invoke-tool "core_changes_since" (list 0))'))
assert receive(reader) == '()'
reader.sendall(frame("EVAL", '(invoke-tool "author_stats" (list))'))
assert receive(reader) == '()'
reader.sendall(frame("EVAL", '(propose-edits "readonly-preview" "reader" '
                              '(list (list 0 1 "R")))'))
assert receive(reader) == '"readonly-preview"'
reader.sendall(frame("EVAL", '(core-buffer-text)'))
assert receive(reader) == '"abc"'
reader.sendall(frame("EVAL", '(length (proposal-overlays))'))
assert receive(reader) == '1'
reader.sendall(frame("EVAL", '(accept-proposal "readonly-preview")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
reader.sendall(frame("EVAL", '(accept-proposals)'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
reader.sendall(frame("EVAL", '(reject-proposals)'))
assert receive(reader) == '("readonly-preview")'
# ...its OWN preview, which is the case this always covered. `readonly` grants
# `reject-proposal` because an agent has to be able to take back what it
# offered -- but nothing checked WHOSE proposal it was, so a confined agent
# could withdraw the user's pending work, or a second agent's, deleting the
# fork buffer with it and raising nothing. Accepting and rejecting are the two
# halves of one decision; a client that cannot make one must not make the
# other.
first.sendall(frame("EVAL", '(propose-edits "human-work" "first" '
                             '(list (list 0 1 "H")))'))
assert receive(first) == '"human-work"'
reader.sendall(frame("EVAL", '(reject-proposal "human-work")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
# and not through the plural either, which must refuse the whole set rather
# than withdraw what it may and fail on the rest
reader.sendall(frame("EVAL", '(propose-edits "readonly-second" "reader" '
                              '(list (list 1 2 "R")))'))
assert receive(reader) == '"readonly-second"'
reader.sendall(frame("EVAL", '(reject-proposals)'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
first.sendall(frame("EVAL", '(proposal-names)'))
assert receive(first) == '("human-work" "readonly-second")', "a partial reject"
# The author string is an ARGUMENT, so authorizing on it authorizes on
# nothing: claiming to be the human does not make the proposal the human's.
reader.sendall(frame("EVAL", '(propose-edits "impostor" "first" '
                              '(list (list 2 3 "I")))'))
assert receive(reader) == '"impostor"'
reader.sendall(frame("EVAL", '(reject-proposal "human-work")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
# The adjudicator can still reject anything, including the agent's.
first.sendall(frame("EVAL", '(reject-proposals)'))
assert receive(first) == '("human-work" "readonly-second" "impostor")'
first.sendall(frame("EVAL", '(proposal-names)'))
assert receive(first) == '()'
reader.sendall(frame("EVAL", '(open-file "/tmp/denied")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
# The confinement, through the REAL request path rather than through a
# constructed environment. Both escapes are here because both worked: the
# registry one reached a hundred and fifty ungranted procedures, and the unlet
# one reached `system` -- a shell command from a readonly profile.
escape_shell = denied_side_effect + "-escape"
reader.sendall(frame("EVAL", '(apply (car (cdr (assoc "delete" *commands*))) (list))'))
kind, error = receive_frame(reader)
assert kind == "ERR", error
reader.sendall(frame("EVAL",
                     '((let-ref (unlet) (string->symbol "system")) '
                     f'"touch {escape_shell}")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
assert not os.path.exists(escape_shell), "unlet reached the shell"
# set! on a name that lives only in the rootlet used to write THROUGH to it,
# so a confined client could approve itself by rewriting the permission rules.
reader.sendall(frame("EVAL", '(set! *permission-rules* (list (cons "pipe" (quote allow))))'))
receive_frame(reader)
first.sendall(frame("EVAL", '(pair? *permission-rules*)'))
assert receive(first) == '#f', "a confined set! wrote through to the global"
reader.sendall(frame("EVAL", '(core-buffer-text)'))
assert receive(reader) == '"abc"'

reader.sendall(frame("EVAL", '(merge-disk-buffer)'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
denied_job_side_effect = denied_side_effect + "-job"
reader.sendall(frame("EVAL", f'(spawn-job "touch {denied_job_side_effect}")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
assert not os.path.exists(denied_job_side_effect)
denied_journal = denied_side_effect + "-journal"
reader.sendall(frame("EVAL", f'(journal-enable "{denied_journal}")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
assert not os.path.exists(denied_journal)
reader.sendall(frame("EVAL", '(reload-buffer)'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
reader.sendall(frame("EVAL", '(core-apply-transaction "reader" 0 '
                              '(list (list 0 1 "X")))'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
reader.sendall(frame("EVAL", f'(system "touch {denied_side_effect}")'))
kind, error = receive_frame(reader)
assert kind == "ERR" and "capability-denied" in error, error
assert not os.path.exists(denied_side_effect)
# a readonly agent is denied every edit above, yet may still announce its own
# presence — the AI-native intent that observers are visible in the roster
reader.sendall(frame("EVAL", '(announce-presence "status" "observing")'))
assert receive(reader) == '"observing"'
reader.close()

first.sendall(frame("EVAL", '(definitely-not-defined)'))
kind, error = receive_frame(first)
assert kind == "ERR", (kind, error)
assert error
first.sendall(frame("EVAL", '(+ 20 22)'))
assert receive(first) == '42'

first.sendall(frame("EVAL", '(define-command "shared" (lambda () "from-first"))'))
assert receive(first) == '"shared"'

request = frame("EVAL", '(execute-command "shared")')
second.sendall(request[:5])
second.sendall(request[5:])
assert receive(second) == '"from-first"'

second.sendall(frame("EVAL", '(begin (set-selections (list (list 1 2))) '
                              '(replace-selections "X" (core-current-client)) '
                              '(core-buffer-text))'))
assert receive(second) == '"aXc"'

first.sendall(frame("EVAL", '(list (core-buffer-text) (core-buffer-version) '
                             '(core-transactions))'))
assert receive(first) == '("aXc" 1 ((1 "second" "edit")))'

first.sendall(frame("EVAL", '(list (author-stats) (client-activity))'))
assert receive(first) == '((("second" 1 1)) (("second" "editor" 1 1) ("first" "editor" 0 #f)))'
first.sendall(frame("EVAL", '(render-view)'))
rendered = json.loads(ast.literal_eval(receive(first)))
assert rendered["activity"] == [
    {"client": "second", "profile": "editor", "edits": 1, "latest": 1},
    {"client": "first", "profile": "editor", "edits": 0, "latest": None},
]

# The roster joins live clients with profile, derived edit activity, and
# announced presence. Edit counts come from transactions, never self-report.
second.sendall(frame("EVAL", '(announce-presence "status" "reviewing")'))
assert receive(second) == '"reviewing"'
first.sendall(frame("EVAL", '(roster)'))
assert receive(first) == (
    '(("second" "editor" 1 1 (("status" . "reviewing"))) '
    '("first" "editor" 0 #f ()))')

# Cross-client steering: first parks on notes and publishes that location, then
# moves a DIFFERENT client (second) to follow. The native core-steer-client
# retargets second's buffer slot and pushes it a view event; the announced
# cursor is seeded so second lands exactly where first was.
first.sendall(frame("EVAL", '(begin (switch-buffer "notes") '
                            '(set-selections (list (list 2 2))) '
                            '(announce-location))'))
assert receive(first) == '"notes"'
second.sendall(frame("WATCH", "version"))
assert receive(second) == '#t'
first.sendall(frame("EVAL", '(steer-to "first" "second")'))
assert receive(first) == '"notes"'
kind, payload = receive_frame(second)
assert kind == "EVENT", (kind, payload)
second.sendall(frame("EVAL", '(list (core-buffer-name) (selections))'))
assert receive(second) == '("notes" ((2 2)))'
# steering a name that is not connected is a soft miss, not an error
first.sendall(frame("EVAL", '(steer-to "first" "ghost")'))
assert receive(first) == '#f'

first.sendall(frame("EVAL", '(core-stop)'))
assert receive(first) == '#t'
first.close()
second.close()
PY

wait "$server_pid"
server_pid=
test ! -e "$session_socket"
cleanup_session_test
trap - EXIT HUP INT TERM


# The shipped configuration in config/ is a real one, loaded the way a user's
# would be, and these are its plugins. They exist partly to be useful and
# partly to keep the plugin mechanism honest: if plugin loading, ordering, or
# any editor procedure they build on regresses, this fails.
plugin_config=$PWD/config/init.scm

assert_eq "the shipped plugins all load" '#t' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm x \
        '(and (member "duplicate-line" (command-names))
              (member "to-snake-case" (command-names))
              (member "sort-lines" (command-names)) #t)')"

assert_eq "duplicate-line copies the line below itself" '(8 ((4 4)))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm 'aa
bb' '(begin (set-selections (list (list 1 1))) (duplicate-line)
             (list (core-buffer-length) (selections)))')"

assert_eq "join-lines collapses the newline and indentation to a space" '"aa bb"' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm 'aa
    bb' '(begin (set-selections (list (list 0 0))) (join-lines) (core-buffer-text))')"

assert_eq "moving a line carries the cursor and stops at the ends" '(#f #f)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm 'aa
bb' '(begin (set-selections (list (list 0 0)))
             (let ((up (move-line-up)))
               (set-selections (list (list 4 4)))
               (list up (move-line-down))))')"

# The acronym rule is the whole difficulty: comparing against the accumulated
# word sees only downcased text, so every capital looks like it follows a
# lowercase and HTTPServer shatters into h_t_t_p_server.
assert_eq "case conversion keeps acronyms together" \
    '("some_variable_name http_server parse_json_reply" "someVariableName httpServer parseJsonReply")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm 'someVariableName HTTPServer parseJSONReply' \
        '(begin
           (set-selections (list (list 0 16) (list 17 27) (list 28 42)))
           (convert-case (quote snake))
           (let ((snake (core-buffer-text)))
             (set-selections (list (list 0 18) (list 19 30) (list 31 47)))
             (convert-case (quote camel))
             (list snake (core-buffer-text))))')"

assert_eq "bulk line operations act on whole lines" '("apple
banana
cherry" "x
y
z")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm 'cherry
apple
banana' '(begin (set-selections (list (list 2 15))) (sort-lines)
                 (let ((sorted (core-buffer-text)))
                   (core-buffer-create "dupes" "x
y
x
z")
                   (switch-buffer "dupes")
                   (set-selections (list (list 0 7))) (deduplicate-lines)
                   (list sorted (core-buffer-text))))')"


# dired is the ibuffer / git-status pattern pointed at a directory: render a
# listing into an ordinary buffer, give the client its own mode, and map the
# cursor line back to the entry it names. Nothing here is a new mechanism.
dired_tmp=$(mktemp -d)
mkdir -p "$dired_tmp/sub"
printf 'deep\n' > "$dired_tmp/sub/deep.txt"
printf 'y\n' > "$dired_tmp/a.txt"

assert_eq "dired lists directories first, with .. leading" '(".." "sub" "a.txt")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin (dired-open-directory \"$dired_tmp\")
                (map car (get-entry \"batch\" *dired-entries*)))")"

assert_eq "the cursor starts on the first entry and j walks down" '(".." "sub" "a.txt")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin (dired-open-directory \"$dired_tmp\")
                (let ((first (car (dired-selected))))
                  (handle-key \"j\")
                  (let ((second (car (dired-selected))))
                    (handle-key \"j\")
                    (list first second (car (dired-selected))))))")"

# entering a directory re-renders in place; opening a file leaves dired, since
# the client is now looking at something else
assert_eq "enter descends into a directory" '(".." "deep.txt")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin (dired-open-directory \"$dired_tmp\")
                (handle-key \"j\") (handle-key \"\r\")
                (map car (get-entry \"batch\" *dired-entries*)))")"

assert_eq "enter opens a file and leaves dired mode" '("normal" "deep
")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin (dired-open-directory \"$dired_tmp/sub\")
                (handle-key \"j\") (handle-key \"\r\")
                (list (mode) (core-buffer-text)))")"

assert_eq "minus goes to the parent" '#t' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin (dired-open-directory \"$dired_tmp/sub\")
                (handle-key \"-\")
                (string=? (dired-directory) \"$dired_tmp\"))")"
rm -rf "$dired_tmp"

# magit: the git surface's missing verbs. A unified diff is parsed into per-file
# headers and hunks, the cursor line maps back to one hunk, and that hunk alone
# is fed to `git apply --cached`. Staging ONE hunk of a two-hunk file is the
# invariant worth holding: it is what separates this from `git add <file>`, and
# nothing but the constructed patch makes it work.
magit_repo=$(mktemp -d)
(
    cd "$magit_repo"
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n' > f.txt
    git add f.txt
    git commit -qm init
    git branch -M main
    printf 'ONE\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n' > f.txt
)

magit_run() {
    (cd "$magit_repo" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' "$1")
}

# two edits ten lines apart become two hunks; the recorded spans are where they
# sit in the rendered buffer, which is the only thing the cursor can be read
# against
assert_eq "a diff parses into hunks with their rendered line spans" '(2 ((4 6) (10 6)))' \
    "$(magit_run '(let ((count (magit-diff-unstaged)))
                    (list count (map (lambda (hunk) (list (car hunk) (cadr hunk)))
                                     (cdr (magit--state)))))')"

# the whole point: the first hunk stays in the working tree
assert_eq "staging the hunk under the cursor stages only that hunk" \
    '(10 "@@ -7,4 +7,4 @@ six" 1)' \
    "$(magit_run '(begin
                    (magit-diff-unstaged)
                    (let ((at (git--line-start-offset 12)))
                      (set-selections (list (list at at))))
                    (let* ((hunk (magit--hunk-at-cursor))
                           (staged (begin (handle-key "s")
                                          (git--split-lines (git-run "diff --cached")))))
                      (list (car hunk) (list-ref staged 4)
                            (length (cdr (magit--state))))))')"

assert_eq "unstaging reverses the same patch against the index" '("" "staged")' \
    "$(magit_run '(begin
                    (magit-diff-unstaged)
                    (let ((at (git--line-start-offset 12)))
                      (set-selections (list (list at at))))
                    (handle-key "s")
                    (magit-diff-staged)
                    (let ((at (git--line-start-offset
                                (+ 2 (car (car (cdr (magit--state))))))))
                      (set-selections (list (list at at))))
                    (handle-key "u")
                    (list (git-run "diff --cached") (car (magit--state))))')"

# `git status --porcelain` runs paths through git's C quoting whenever
# core.quotepath is on, which it is by default. A file with any byte over 0x7f
# arrived as the literal eleven characters "caf\303\251.txt" -- quotes and octal
# escapes included -- and that string was shell-quoted and handed to
# `git add --`, which answered "pathspec did not match any files". Staging a
# file whose name is not pure ASCII did nothing at all and said nothing. A
# rename was the same failure by another route, arriving as the single path
# `old.txt -> new.txt`. `-z` never quotes, and emits a rename as two records,
# new path first.
#
# Its own repository, because these need a rename and an extra commit and the
# hunk tests below read a working tree in a specific state.
paths_repo=$(mktemp -d)
(
    cd "$paths_repo"
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'x\n' > 'café.txt'
    printf 'x\n' > 'two words.txt'
    printf 'x\n' > "quote\"name.txt"
    git add -A >/dev/null 2>&1
    git commit -qm names
    git mv 'two words.txt' 'renamed words.txt'
    printf 'y\n' >> 'café.txt'
)
paths_run() {
    (cd "$paths_repo" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' "$1")
}
assert_eq "git status parses non-ascii, spaced and renamed paths unquoted" \
    '((" M" "café.txt") ("R " "renamed words.txt"))' \
    "$(paths_run '(git-status-entries)')"
# ...and the parsed path is one `git add` accepts, which is the whole point:
# the entry is exactly what the stage action passes through. `git add` is
# silent on success and says "fatal: pathspec ... did not match any files" when
# the path is the quoted or arrow-joined form, so the output IS the assertion.
assert_eq "every parsed path is one git itself accepts" '""' \
    "$(paths_run '(apply string-append
                    (map (lambda (entry)
                           (git-run (string-append "add -- "
                                                   (git--shell-quote (cadr entry)))))
                         (git-status-entries)))')"
rm -rf "$paths_repo"

# X is the index status and Y the worktree one, and git's table allows the
# rename or copy marker in EITHER: "R " is renamed in the index, " R" and "DR"
# are renamed in the work tree. Checking only X left the old-path record
# unconsumed, so it was read as the next entry -- status "ol", path ".txt" --
# and staging that ran `git add -- .txt`. A real repository will not produce
# " R" on demand, so the record stream is supplied directly.
assert_eq "a rename or copy is consumed from either status column" \
    '((("R " "new.txt") (" M" "o.txt")) ((" R" "new.txt") (" M" "o.txt")) (("DR" "new.txt") (" M" "o.txt")) ((" C" "new.txt") (" M" "o.txt")) (("RM" "new.txt") (" M" "o.txt")) (("R " "new.txt")) ((" M" "a.txt") ("??" "b.txt")) ())' \
    "$(run x '(let* ((nul (string (integer->char 0)))
                     (records (lambda parts
                                (apply string-append
                                       (map (lambda (p) (string-append p nul)) parts))))
                     (parse (lambda (text)
                              (set! git-run (lambda (args) text))
                              (git-status-entries))))
                (list (parse (records "R  new.txt" "old.txt" " M o.txt"))
                      (parse (records " R new.txt" "old.txt" " M o.txt"))
                      (parse (records "DR new.txt" "old.txt" " M o.txt"))
                      (parse (records " C new.txt" "old.txt" " M o.txt"))
                      (parse (records "RM new.txt" "old.txt" " M o.txt"))
                      (parse (records "R  new.txt"))
                      (parse (records " M a.txt" "?? b.txt"))
                      (parse "")))')"

assert_eq "n and p walk hunk to hunk" '(4 10 #f 4)' \
    "$(magit_run '(begin
                    (magit-diff-unstaged)
                    (list (magit--move-hunk 1) (magit--move-hunk 1)
                          (magit--move-hunk 1) (magit--move-hunk -1)))')"

# a blank message must not become a commit, and a successful commit must empty
# the buffer -- otherwise the next commit silently reuses the last message
assert_eq "the message buffer commits, refuses blank, and empties on success" \
    '(#f #t "a real message" "" "git-status")' \
    "$(magit_run '(begin
                    (git-run "add -A")
                    (git-status)
                    (magit-commit-start)
                    (let ((blank (magit-commit-finish)))
                      (insert-text "a real message")
                      (let ((done (magit-commit-finish)))
                        (list blank done
                              (git--chomp (git-run "log --format=%s -1"))
                              (begin (switch-buffer "*git-commit*") (core-buffer-text))
                              (begin (switch-buffer "*git-status*") (mode))))))')"

# a cancelled message survives, because changing your mind about what to stage
# must not cost the writing
assert_eq "cancelling keeps the draft and returns to the status buffer" \
    '("kept" ("*git-status*" "git-status"))' \
    "$(magit_run '(begin
                    (git-status)
                    (magit-commit-start)
                    (insert-text "kept")
                    (magit-commit-abort)
                    (magit-commit-start)
                    (let ((draft (core-buffer-text)))
                      (magit-commit-abort)
                      (list draft (list (core-buffer-name) (mode)))))')"

# history is not the index: a diff read out of `git show` has no hunks to stage
assert_eq "a committed diff offers nothing to stage" '("commit" 0 #f)' \
    "$(magit_run '(begin
                    (magit-log)
                    (let ((at (git--line-start-offset 2)))
                      (set-selections (list (list at at))))
                    (handle-key "\r")
                    (list (car (magit--state)) (length (cdr (magit--state)))
                          (magit--stage-hunk #f)))')"
rm -rf "$magit_repo"

# org mode: the plugin folding was built for. Structure is re-derived from the
# text every time rather than indexed, so the tests are over a real buffer.
org_tmp=$(mktemp -d)
cat > "$org_tmp/notes.org" <<'ORG'
* Project alpha
Some text under alpha.
** TODO write the parser :code:urgent:
More detail.
** DONE ship it
* Project beta
** TODO buy milk
ORG

org_run() {
    (cd "$org_tmp" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' "$1")
}

assert_eq "an outline parses into headings with levels and subtree ends" \
    '((1 2 2 1 2) (107 91 107 139 139))' \
    "$(org_run '(begin (open-file "notes.org")
                       (let ((headings (org-headlines)))
                         (list (map cadr headings)
                               (map org-subtree-end headings))))')"

assert_eq "a heading splits into keyword, title, and tags" \
    '((#f "TODO" "DONE" #f "TODO") ("Project alpha" "write the parser") ("code" "urgent"))' \
    "$(org_run '(begin (open-file "notes.org")
                       (let ((headings (org-headlines)))
                         (list (map org-headline-keyword headings)
                               (list (org-headline-title (car headings))
                                     (org-headline-title (cadr headings)))
                               (org-headline-tags (cadr headings)))))')"

# folding a subtree leaves its heading painted, which is why the range starts
# at the heading's newline rather than at its first byte
assert_eq "cycling a heading folds and unfolds its subtree" '(((15 107)) () ((15 107) (121 139)))' \
    "$(org_run '(begin (open-file "notes.org")
                       (set-selections (list (list 0 0)))
                       (org-cycle)
                       (let ((folded (buffer-folds)))
                         (org-cycle)
                         (let ((open (buffer-folds)))
                           (org-overview)
                           (list folded open (buffer-folds)))))')"

# THE staleness case: text inserted above a fold moves every offset below it.
# A stale offset landing on a different heading would fold the wrong subtree
# silently, so the heading line is carried alongside and has to still match.
assert_eq "an edit above a fold drops it rather than folding the wrong subtree" \
    '(((121 139)) ())' \
    "$(org_run '(begin (open-file "notes.org")
                       (set-selections (list (list 107 107)))
                       (org-cycle)
                       (let ((before (buffer-folds)))
                         (set-selections (list (list 0 0)))
                         (insert-text "* New first\n")
                         (list before (buffer-folds))))')"

assert_eq "the TODO keyword cycles round to nothing and back" \
    '("DONE" "" "TODO" "** TODO write the parser :code:urgent:")' \
    "$(org_run '(begin (open-file "notes.org")
                       (set-selections (list (list 39 39)))
                       (let* ((a (org-todo)) (b (org-todo)) (c (org-todo)))
                         (list a b c (core-buffer-slice 39 77))))')"

# the agenda is a list of what is LEFT, so a done item is not on it
assert_eq "the agenda collects unfinished headings across files" \
    '(2 ("write the parser" "buy milk") 3)' \
    "$(org_run '(list (org-agenda)
                      (map (lambda (row) (org-headline-title
                                           (begin (open-file (car row))
                                                  (org--headline-at (cadr row)))))
                           (get-entry "batch" *org-agenda-rows*))
                      (begin (set-option "org-agenda-show-done" #t) (org-agenda)))')"

# arriving at a line that is not painted is the same as not arriving
assert_eq "visiting from the agenda unfolds what hid the heading" \
    '(((15 107) (121 139)) ((122 122)) ((15 107)))' \
    "$(org_run '(begin (open-file "notes.org") (org-overview)
                       (let ((folded (buffer-folds)))
                         (org-agenda) (handle-key "j") (handle-key "\r")
                         (list folded (selections) (buffer-folds))))')"

assert_eq "org commands refuse politely outside an org buffer" '("normal" ("not an org buffer"))' \
    "$(org_run '(begin (handle-key "tab") (list (mode) (messages)))')"
rm -rf "$org_tmp"

# ediff: two buffers side by side and a key that moves a hunk between them.
# Emacs needs a control frame because it has nowhere else to put a keymap that
# belongs to neither buffer; a client's MODE is already that place.
ediff_setup='(core-buffer-create "A" "one\ntwo\nthree\nfour\nfive\n")
  (core-buffer-create "B" "one\nTWO\nthree\nfour\nFIVE\nsix\n")'

# a hunk carries BOTH sides' line ranges; merge.scm's three-way walk only
# needs the base's, which is why the walk is redone rather than reused
assert_eq "a two-sided diff gives both line ranges per hunk" '((1 2 1 2) (4 5 4 6))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(ediff-hunks (merge-lines "one\ntwo\nthree\nfour\nfive\n")
                      (merge-lines "one\nTWO\nthree\nfour\nFIVE\nsix\n"))')"

# a pure insertion is an empty range on the side that lacks it
assert_eq "an insertion is an empty range on one side" '((1 1 1 3))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(ediff-hunks (merge-lines "a\nb\n") (merge-lines "a\nx\ny\nb\n"))')"

assert_eq "starting lays out both buffers side by side and enters ediff mode" \
    '(2 "ediff" ("A" "B") 0)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin $ediff_setup
           (let ((count (ediff-start \"A\" \"B\")))
             (list count (mode) (window-buffers) (cadddr (ediff-session)))))")"

# both windows move, because a side-by-side diff whose halves are looking at
# different parts of their files is not showing a comparison
assert_eq "the cursor moves in both windows" '(("A" (4 4)) ("B" (4 4)))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin $ediff_setup
           (ediff-start \"A\" \"B\")
           (let ((left (list (core-buffer-name) (car (selection-ranges)))))
             (activate-window 1)
             (list left (list (core-buffer-name) (car (selection-ranges))))))")"

# copying is an ordinary transaction, and the hunk list is RECOMPUTED rather
# than patched: a copy can merge two neighbouring hunks into none
assert_eq "copying a hunk rewrites the other buffer and re-diffs" \
    '("one
TWO
three
four
five
" ((1 2 1 2)))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin $ediff_setup
           (ediff-start \"A\" \"B\")
           (handle-key \"n\")
           (handle-key \"a\")
           (list (ediff--with-buffer \"B\" (lambda () (core-buffer-text)))
                 (caddr (ediff-session))))")"

assert_eq "b copies the other way and quitting collapses the split" \
    '("one
TWO
three
four
FIVE
six
" 1 "normal" #f)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        "(begin $ediff_setup
           (ediff-start \"A\" \"B\")
           (handle-key \"b\")
           (handle-key \"n\")
           (handle-key \"b\")
           (let ((text (ediff--with-buffer \"A\" (lambda () (core-buffer-text)))))
             (handle-key \"q\")
             (list text (window-count) (mode) (ediff-session))))")"

assert_eq "the guards refuse rather than lie" \
    '(#f #f #f ("a buffer is not different from itself" "the buffers are identical" "no such buffer"))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin
           (core-buffer-create "S" "same\n")
           (core-buffer-create "T" "same\n")
           (list (ediff-start "S" "S") (ediff-start "S" "T") (ediff-start "S" "gone")
                 (messages)))')"

# diff'"'"'s DEFAULT output is already a two-sided hunk list -- `2c2`, `5c5,6`,
# `1a2,3`, `2,3d1` -- which is what makes an external tool a better fit here
# than unified output, where the ranges are padded with context.
assert_eq "diff's own output format parses straight into hunks" \
    '(((1 2 1 2) (4 5 4 6)) ((1 1 1 3)) ((1 3 1 1)) ())' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(list (ediff-parse-diff "2c2\n< two\n---\n> TWO\n5c5,6\n< five\n---\n> FIVE\n> six\n")
               (ediff-parse-diff "1a2,3\n> x\n> y\n")
               (ediff-parse-diff "2,3d1\n< x\n< y\n")
               (ediff-parse-diff ""))')"

# Differential test: the tool and the built-in walk on the same inputs. This is
# what holds the parser honest -- diff is the reference implementation, and a
# range converted wrongly shows up here rather than as a corrupted copy. It is
# NOT a claim that the two must agree on everything: where several shortest
# edit scripts exist either may pick a different one, so these are the cases
# checked rather than a property asserted.
assert_eq "the external and built-in diffs agree on these" \
    '(#t #t #t #t #t #t #t #t)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(map (lambda (pair)
                (equal? (ediff-external (car pair) (cadr pair))
                        (ediff-hunks (merge-lines (car pair))
                                     (merge-lines (cadr pair)))))
              (list (list "one\ntwo\nthree\nfour\nfive\n"
                          "one\nTWO\nthree\nfour\nFIVE\nsix\n")
                    (list "a\nb\n" "a\nx\ny\nb\n")
                    (list "a\nx\ny\nb\n" "a\nb\n")
                    (list "" "a\nb\n")
                    (list "a\nb\n" "")
                    (list "same\n" "same\n")
                    (list "no trailing" "no trailing\n")
                    (list "1\n2\n3\n4\n5\n6\n" "1\n3\n5\n")))')"

# The line limit belongs to the FALLBACK alone. Applying it when a real diff is
# available would refuse work that would have taken milliseconds.
assert_eq "the built-in path carries the limit and the tool does not" \
    '(((1 2 1 2)) #f ((1 2 1 2)))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin
           (core-buffer-create "A" "one\ntwo\nthree\n")
           (core-buffer-create "B" "one\nTWO\nthree\n")
           (set-option "diff-tool" "none")
           (let ((built-in (ediff-compute "A" "B")))
             (set-option "ediff-line-limit" 2)
             (let ((refused (ediff-compute "A" "B")))
               (set-option "diff-tool" "auto")
               (list built-in refused (ediff-compute "A" "B")))))')"

# Decorations: colouring text no grammar knows about. Until this the only thing
# that could tint a byte was tree-sitter, which blocked search matches, TODO
# keywords and spelling all at once -- none of them syntax, all of them the
# same shape as syntax.
# THE contract: a provider sees the render window, not the buffer. One that
# read the whole buffer would put a scan of it on every keystroke, which is the
# cost the movement rewrite and the highlight cache were built to remove.
assert_eq "a provider is called with the window bounds, not the buffer" '("10 20")' \
    "$(run 'abcdefghijklmnopqrstuvwxyz' \
        '(begin
           (register-decoration "spy"
             (lambda (start end)
               (set-register "seen" (list (string-append (number->string start)
                                                         " " (number->string end))))
               (list)))
           (view-window-highlights 10 20)
           (register "seen"))')"

assert_eq "spans join the syntax channel, and a window bounds them" \
    '(((0 5 "match" "search") (11 16 "match" "search") (23 28 "match" "search")) ((11 16 "match" "search")) ())' \
    "$(run 'alpha beta alpha gamma alpha' \
        '(begin (search-next "alpha")
                (list (search--window-matches 0 28)
                      (search--window-matches 6 20)
                      (begin (handle-key "escape") (search--window-matches 0 28))))')"

# a provider that raises must not cost the frame its syntax colouring, and one
# returning nonsense must not reach the viewer as a malformed span: a render
# that throws is a black screen
assert_eq "a broken provider is contained and a malformed span dropped" \
    '(("search" "todo") ((10 14 "warning" "todo")) ((10 14 "warning" "todo") (1 2 "x" "y")))' \
    "$(run 'int x; // TODO fix' \
        '(begin
           (register-decoration "todo"
             (lambda (start end)
               (let* ((text (core-buffer-slice start end))
                      (at (string-position "TODO" text)))
                 (if at (list (list (+ start at) (+ start at 4) "warning" "todo")) (list)))))
           (let ((named (decoration-names))
                 (clean (decorations 0 (core-buffer-length))))
             (register-decoration "raises" (lambda (start end) (error (quote boom))))
             (register-decoration "junk" (lambda (start end)
                                           (list "nonsense" (list 1 2 "x" "y"))))
             (list named clean (decorations 0 (core-buffer-length)))))')"

assert_eq "removing a decoration stops it" '(1 0)' \
    "$(run abc '(begin
                  (register-decoration "one" (lambda (s e) (list (list 0 1 "match" "x"))))
                  (let ((before (length (decorations 0 3))))
                    (remove-decoration "one")
                    (list before (length (decorations 0 3)))))')"

# which-key. A prefix you have to remember is a prefix you do not use, and the
# keymaps are ordinary data, so the hint is a query answered on the frame the
# mode changes. There is no delay: it is shown only for modes that are declared
# hint modes, which are exactly the ones you are stuck in and want the list for.
assert_eq "hints appear for a prefix mode and nowhere else" '(0 #t 0)' \
    "$(run abc '(list (length (key-hints))
                      (begin (set-mode "extension-leader") (> (length (key-hints)) 10))
                      (begin (set-mode "insert") (length (key-hints))))')"

assert_eq "a hint is the key label and the command, not the prose" '("\"" "copy-register-picker")' \
    "$(run abc '(begin (set-mode "extension-leader") (car (key-hints)))')"

assert_eq "the option turns them off without unbinding anything" '(#t 0 #t)' \
    "$(run abc '(begin
                  (set-mode "extension-leader")
                  (let ((on (> (length (key-hints)) 0)))
                    (set-option "which-key" #f)
                    (let ((off (length (key-hints))))
                      (set-option "which-key" #t)
                      (list on off (if (key-binding "extension-leader" "?") #t #f)))))')"

# a plugin declaring its own leader adds one line, the same shape as anything
# else registered here
assert_eq "plugin leaders declare themselves as hint modes" '(#t #t #t #t #t)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(map (lambda (name) (hint-mode? name))
              (list "git-leader" "agent-leader" "org-leader" "roam-leader"
                    "compile-leader"))')"

# Compile: turning `src/main.c:12:5: error: ...` back into a place. Parsers are
# a REGISTRY rather than one regular expression, because compiler output is not
# one format and the differences are not the sort a single pattern absorbs.
compile_tmp=$(mktemp -d)
printf 'line one\nline two\nline three\nline four\n' > "$compile_tmp/src.c"

assert_eq "the specific parsers are asked before the general one" \
    '("arrow" "python" "gnu")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' '(error-parsers)')"

# The gcc parser VALIDATES rather than matching a pattern, which is what makes
# it reject a make line without a special case: the field where a line number
# belongs is not a number. A regex loose enough to accept every real location
# accepts that one too, and then next-error walks you into a Makefile.
assert_eq "locations parse and non-locations are refused" \
    '(("src/main.c" 12 5 "error" "error: oops") ("a.go" 3 1 "warning" "warning: x") #f #f #f)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(list (parse-error-line "src/main.c:12:5: error: oops")
               (parse-error-line "a.go:3: warning: x")
               (parse-error-line "make: *** [Makefile:5: all] Error 1")
               (parse-error-line "gcc -O2 -c foo.c")
               (parse-error-line ""))')"

# a leading space means a continuation line, not a path -- without that the gnu
# parser swallowed rust locations and produced a path of "  --> src/lib.rs"
assert_eq "a continuation line reaches its own parser" \
    '(("src/lib.rs" 7 9 "error") ("app.py" 42 1 "error"))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(map (lambda (line)
                (let ((parsed (parse-error-line line)))
                  (list (car parsed) (cadr parsed) (caddr parsed) (cadddr parsed))))
              (list "  --> src/lib.rs:7:9" "  File \"app.py\", line 42, in main"))')"

# a location is a byte offset in the end, and a column is 1-based
assert_eq "a location resolves to an offset, and walking clamps at the ends" \
    '(2 (14 14) (29 29) (29 29) (14 14))' \
    "$(cd "$compile_tmp" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        '(begin
           (set! *compile-errors*
                 (list (list "src.c" 2 6 "error" "error: bad")
                       (list "src.c" 4 1 "warning" "warning: meh")))
           (list (compile-error-count)
                 (begin (compile-move 1) (car (selection-ranges)))
                 (begin (compile-move 1) (car (selection-ranges)))
                 (begin (compile-move 1) (car (selection-ranges)))
                 (begin (compile-move -1) (car (selection-ranges)))))')"

# the first use of decorations that is not a search: an error you can SEE in
# the file beats one you have to walk a list to find
assert_eq "the compiler's locations decorate the source buffer" \
    '((9 17 "error" "compile") (29 38 "warning" "compile"))' \
    "$(cd "$compile_tmp" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        '(begin
           (open-file "src.c")
           (set! *compile-errors*
                 (list (list (core-buffer-path) 2 6 "error" "error: bad")
                       (list (core-buffer-path) 4 1 "warning" "warning: meh")))
           (compile--window-spans 0 (core-buffer-length)))')"
rm -rf "$compile_tmp"

# The git gutter. `git diff -U0` prints hunk headers and nothing else, and a
# hunk header already IS the classification: the old side's count says whether
# anything was there, the new side's whether anything is there now.
assert_eq "a hunk header classifies itself" \
    '((1 "modified") (3 "added") (4 "deleted"))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(git-gutter-parse "diff --git a/f b/f\n@@ -2 +2 @@ one\n-two\n+TWO\n@@ -3,0 +4 @@ three\n+NEW\n@@ -5 +5,0 @@ four\n-five\n")')"

assert_eq "a multi-line hunk marks every line it covers" \
    '((9 "modified") (10 "modified") (11 "modified") (12 "modified") (13 "modified"))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(git-gutter-parse "@@ -10,3 +10,5 @@\n")')"

# outside a repository, and with the option off, it is silent rather than noisy
assert_eq "no repository and no option means no marks" '(() ())' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (core-buffer-create "x" "a\n") (switch-buffer "x")
                (list (git-gutter-refresh) (git-gutter--current)))')"

gutter_repo=$(mktemp -d)
(
    cd "$gutter_repo"
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'one\ntwo\nthree\nfour\nfive\n' > f.txt
    git add f.txt
    git commit -qm init
    printf 'one\nTWO\nthree\nNEW\nfour\n' > f.txt
)
# end to end against real git, and into the render model the viewer reads
assert_eq "the marks reach the render model" \
    '(((1 "modified") (3 "added") (4 "deleted")) ((1 "modified") (3 "added") (4 "deleted")))' \
    "$(cd "$gutter_repo" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        '(begin (open-file "f.txt")
                (list (gutter-marks 0 (core-buffer-length))
                      (map vector->list
                           (vector->list (jget (json-parse (render-view-window 64))
                                               "gutter")))))')"
rm -rf "$gutter_repo"

# a provider that raises or answers with rubbish must not cost the frame
assert_eq "a broken gutter provider is contained" '((0 "added"))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm 'a
b' '(begin
       (register-gutter-provider "ok" (lambda () (list (list 0 "added"))))
       (register-gutter-provider "raises" (lambda () (error (quote boom))))
       (register-gutter-provider "junk" (lambda () (list "nonsense" (list -1 "x"))))
       (gutter-marks 0 (core-buffer-length)))')"

# Notifying you when you are not looking at the editor. The prompt is already a
# global overlay and the status line already carries a standing count; what
# neither can do is reach you in a browser. That is `notify-send`'s job, so this
# is a hook and a shipped example rather than a notification subsystem.
assert_eq "a configured notifier wins, and a missing one is reported not raised" \
    '("my-notifier --urgent" #f #f)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (set-option "notify-command" "my-notifier --urgent")
                (let ((configured (notify-command)))
                  (set-option "notify-command" "")
                  (set! *notify-candidates* (list "kmacs-missing-notifier"))
                  (set! *notify-detected* (quote unknown))
                  (list configured (notify-command) (notify "nobody home"))))')"

assert_eq "the agent hooks exist and are attached" '(#t #t #t)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(list (and (member "agent-needs-input" (hook-names)) #t)
               (and (member "agent-turn-ended" (hook-names)) #t)
               (pair? (get-entry "agent-needs-input" *hooks*)))')"

# org-roam: a Zettelkasten with no database. Emacs's version keeps a SQLite
# index and the index is most of the package; here the files ARE the record and
# a per-file mtime cache is the only thing standing in for a database.
roam_tmp=$(mktemp -d)
mkdir -p "$roam_tmp/sub" "$roam_tmp/.git"
cat > "$roam_tmp/20240101120000-alpha.org" <<'ORG'
:PROPERTIES:
:ID:       aaaa-0001
:END:
#+title: Alpha note

Links to [[id:bbbb-0002][Beta note]] and back.

* A heading node
:PROPERTIES:
:ID:       cccc-0003
:END:
This heading points at [[id:bbbb-0002][Beta]] too.
ORG
cat > "$roam_tmp/sub/20240102120000-beta.org" <<'ORG'
:PROPERTIES:
:ID:       bbbb-0002
:END:
#+title: Beta note

Nothing here yet.
ORG
cat > "$roam_tmp/.git/hidden.org" <<'ORG'
:PROPERTIES:
:ID:       dead-9999
:END:
#+title: Should never be indexed
ORG

roam_run() {
    (cd "$roam_tmp" && KMACS_INIT=$plugin_config \
        "$phase2_dir"/bin/kmacs-core "$phase2_dir"/kmacs.scm '' \
        "(begin (set-option \"org-roam-directory\" \"$roam_tmp\") $1)")
}

# a vault written in Emacs has both file nodes and heading nodes, and a reader
# that only understood the first would silently lose half of some graphs
assert_eq "the vault indexes file nodes and heading nodes, and skips dot directories" \
    '(("Alpha note" 0) ("A heading node" 1) ("Beta note" 0))' \
    "$(roam_run '(map (lambda (node) (list (cadr node) (list-ref node 4)))
                      (org-roam-nodes))')"

# a link belongs to the node ENCLOSING it, which is the heading when there is
# one -- otherwise every link in a file would appear to come from the file
assert_eq "links carry the node they sit inside" \
    '(("aaaa-0001" "bbbb-0002") ("cccc-0003" "bbbb-0002"))' \
    "$(roam_run '(map (lambda (link) (list (car link) (cadr link)))
                      (org-roam-links))')"

assert_eq "backlinks are the links pointing here" '(2 0)' \
    "$(roam_run '(list (length (org-roam-backlinks-of "bbbb-0002"))
                       (length (org-roam-backlinks-of "aaaa-0001")))')"

# a link is found within its own LINE: scanning the buffer for the nearest
# bracket would happily match one three paragraphs away
assert_eq "the link under the cursor is the one the cursor is on" \
    '("bbbb-0002" #f #f)' \
    "$(roam_run '(begin
                   (open-file (string-append (org-roam-directory)
                                             "/20240101120000-alpha.org"))
                   (list (begin (set-selections (list (list 70 70)))
                                (org-roam-link-at-cursor))
                         (begin (set-selections (list (list 61 61)))
                                (org-roam-link-at-cursor))
                         (begin (set-selections (list (list 30 30)))
                                (org-roam-link-at-cursor))))')"

assert_eq "following a link opens the note it names" '("Beta note" (0 0))' \
    "$(roam_run '(begin
                   (open-file (string-append (org-roam-directory)
                                             "/20240101120000-alpha.org"))
                   (set-selections (list (list 70 70)))
                   (org-roam-follow)
                   (list (cadr (org-roam-node-at-cursor))
                         (car (selection-ranges))))')"

assert_eq "the node at the cursor is the nearest one above it" '("Alpha note" "A heading node")' \
    "$(roam_run '(begin
                   (open-file (string-append (org-roam-directory)
                                             "/20240101120000-alpha.org"))
                   (list (begin (set-selections (list (list 10 10)))
                                (cadr (org-roam-node-at-cursor)))
                         (begin (set-selections (list (list 120 120)))
                                (cadr (org-roam-node-at-cursor)))))')"

assert_eq "a slug survives punctuation without trailing separators" \
    '("a_new_note_with_punctuation" "note" "hello_world")' \
    "$(roam_run '(list (org-roam-slug "A New Note: with punctuation!")
                       (org-roam-slug "  ")
                       (org-roam-slug "Hello -- World"))')"

# a note made here has to open as a node in Emacs, so it carries org's own
# header rather than a format of this editor's invention
assert_eq "a new note is written with an id drawer and a title" '(#t #t 4)' \
    "$(roam_run '(let ((node (org-roam-create "Fresh thought")))
                   (list (and (string-position ":ID:" (core-buffer-text)) #t)
                         (and (string-position "#+title: Fresh thought"
                                               (core-buffer-text)) #t)
                         (length (org-roam-nodes))))')"

# mtime has one-second granularity, so writing a file and then giving it an id
# lands inside the same second: without explicit invalidation on save the
# index would keep serving the version from before the id existed
assert_eq "giving a file an id makes it a node immediately" '(#t 1 #f)' \
    "$(roam_run '(begin
                   (call-with-output-file (string-append (org-roam-directory) "/plain.org")
                     (lambda (port) (display "#+title: Plain\n\ntext\n" port)))
                   (let ((before (length (org-roam-nodes))))
                     (open-file (string-append (org-roam-directory) "/plain.org"))
                     (let ((id (org-roam-id-create)))
                       (list (string? id) (- (length (org-roam-nodes)) before)
                             (org-roam-id-create)))))')"

# Templates. Emacs's capture templates are a small language of their own; what
# people actually configure is the filename, the header, and where point lands,
# so a template here is two patterns over one field set.
assert_eq "an unknown field expands to nothing rather than raising" \
    '("a T b  c" "books/dune.org")' \
    "$(roam_run '(list (org-roam-expand "a ${title} b ${nope} c"
                                        (list (cons "title" "T")))
                       (org-roam-expand "books/${slug}.org"
                                        (list (cons "slug" "dune"))))')"

# a filename pattern may name a subdirectory, and the directory has to appear
assert_eq "a template writes its own subdirectory" '(#t #t)' \
    "$(roam_run '(begin
                   (org-roam-register-template "book" "books/${slug}.org"
                     ":PROPERTIES:\n:ID:       ${id}\n:END:\n#+title: ${title}\n#+filetags: :book:\n")
                   (let ((node (org-roam-capture-into "book" "Dune")))
                     (list (and (string-position "/books/dune.org" (caddr node)) #t)
                           (and (string-position "#+filetags: :book:"
                                                 (core-buffer-text)) #t))))')"

# THE property that makes a daily note a daily note: capturing onto a path that
# exists opens it, and the note keeps ITS id rather than the one this call
# generated and did not write
assert_eq "capturing onto an existing note opens it and keeps its id" '(#t 1)' \
    "$(roam_run '(let* ((first (org-roam-dailies-today))
                        (again (org-roam-dailies-today)))
                   (list (equal? first again)
                         (length (org-roam-dailies-files))))')"

assert_eq "a daily note is titled and filed by its date" '(#t #t)' \
    "$(roam_run '(let ((node (org-roam-dailies-today)))
                   (list (and (string-position "/daily/" (caddr node)) #t)
                         (and (string-position (string-append "#+title: " (cadr node))
                                               (core-buffer-text)) #t)))')"

# walking is over the notes that EXIST, not over the calendar: browsing a
# journal means going to the previous entry, not to a day that may be empty
assert_eq "stepping walks the dailies that exist and stops at the ends" \
    '("2026-07-15.org" "2026-07-01.org" #f "2026-07-15.org")' \
    "$(roam_run '(begin
                   (org-roam-dailies-today)
                   (for-each (lambda (day)
                               (call-with-output-file
                                 (string-append (org-roam-dailies-directory) "/" day ".org")
                                 (lambda (port) (display (string-append "#+title: " day "\n") port))))
                             (list "2026-07-01" "2026-07-15"))
                   (list (org-roam--basename (org-roam-dailies-step -1))
                         (org-roam--basename (org-roam-dailies-step -1))
                         (org-roam-dailies-step -1)
                         (org-roam--basename (org-roam-dailies-step 1))))')"

# a template whose filename is the date would silently discard a typed title,
# so it is registered without being offered at the capture prompt
assert_eq "the daily template is registered but not offered" '(("default") #t)' \
    "$(roam_run '(list (org-roam-templates)
                       (and (member "daily" (org-roam-template-names)) #t))')"

assert_eq "a heading under the cursor gets its own id" '(("Plain" 0) ("A heading" 1))' \
    "$(roam_run '(begin
                   (call-with-output-file (string-append (org-roam-directory) "/heads.org")
                     (lambda (port)
                       (display "#+title: Plain\n\n* A heading\ntext\n" port)))
                   (open-file (string-append (org-roam-directory) "/heads.org"))
                   (set-selections (list (list 0 0)))
                   (org-roam-id-create)
                   (let ((heading (car (org-headlines))))
                     (set-selections (list (list (car heading) (car heading))))
                     (org-roam-id-create))
                   (map (lambda (node) (list (cadr node) (list-ref node 4)))
                        (org-roam-buffer-nodes)))')"
rm -rf "$roam_tmp"

# The ACP client's whole protocol loop needs a live session and lives in
# acp-test.sh. What can be tested here is the piece with the sharp edge: an
# agent sends a whole new file, and that has to become the smallest correct
# edit. Trimming the common prefix and suffix must never cut a multibyte
# character in half -- an edit whose boundaries fall inside a UTF-8 sequence
# renders as mojibake and corrupts the file when accepted.
assert_eq "a whole-file rewrite reduces to the changed span" '(6 12 "MIDDLE")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(acp-replacement-edit "first
middle
last
" "first
MIDDLE
last
")')"

assert_eq "an unchanged rewrite proposes nothing" '#f' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(acp-replacement-edit "same" "same")')"

# x <2-byte e-acute> y -> x <2-byte e-grave> y: the differing byte is the
# SECOND of the sequence, so a naive prefix stops in the middle of it
assert_eq "the reduction lands on character boundaries" '(1 3 2)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(let ((edit (acp-replacement-edit "xéy" "xèy")))
           (list (car edit) (cadr edit) (core-byte-length (caddr edit))))')"

assert_eq "an append reduces to an insertion at the end" '(4 4 "!")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(acp-replacement-edit "abcd" "abcd!")')"

assert_eq "a deletion reduces to an empty replacement" '(2 5 "")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(acp-replacement-edit "abXYZcd" "abcd")')"

# an agent message arrives as one block or as a vector of them
assert_eq "streamed content joins whatever shape it arrives in" '("hi" "hi there" "")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(list (acp--content-text (list (cons "type" "text") (cons "text" "hi")))
               (acp--content-text (vector (list (cons "text" "hi"))
                                          (list (cons "text" " there"))))
               (acp--content-text (quote null)))')"

# A line from a connection we have already replaced must not touch the live
# one. Detaching and reattaching produced exactly that: %exit and end-of-file
# can arrive in DIFFERENT reads, so %exit closed the connection, the caller saw
# tmux-running? go false and started a new client, and then the old
# connection's end-of-file landed on the NEW client's state and wiped its pane.
# The view stayed blank forever with nothing to read; it reproduced about one
# run in six against a cold tmux server. Driven directly here rather than
# through the race, so it is a test and not a coin toss.
assert_eq "a line from a replaced tmux connection is ignored" '(7 "%0" 7 "%0")' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (set! *tmux-job* 7) (set! *tmux-pane* "%0")
                (tmux--receive 6 (quote closed))
                (tmux--receive 6 "%exit")
                (let ((survived (list *tmux-job* *tmux-pane*)))
                  (tmux--receive 6 "%output %0 x")
                  (append survived (list *tmux-job* *tmux-pane*))))')"

assert_eq "a line from the live connection still closes it" '(#f #f)' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (set! *tmux-job* 7) (set! *tmux-pane* "%0")
                (tmux--receive 7 "%exit")
                (list *tmux-job* *tmux-pane*))')"

# Saving through a SYMLINK must not eat the symlink. The atomic technique --
# write a temporary file, rename it over the target -- replaces whatever the
# name refers to, and for a symlink that is the LINK and not the file it points
# at. A dotfile symlinked into a repository is the ordinary case: you save, the
# link quietly becomes a regular file, the repository stops seeing your edits,
# and nothing says why.
symlink_tmp=$(mktemp -d)
mkdir "$symlink_tmp/repo"
printf 'one\ntwo\n' > "$symlink_tmp/repo/config.txt"
ln -s "$symlink_tmp/repo/config.txt" "$symlink_tmp/link.txt"
assert_eq "saving through a symlink writes the file it points at" \
    '(#t "ONE
two
" ())' \
    "$(run x "(begin (core-buffer-open \"$symlink_tmp/link.txt\")
                     (set-selections (list (list 0 3)))
                     (replace-selections \"ONE\")
                     (save-buffer)
                     (list (= 0 (car (core-capture \"test -L $symlink_tmp/link.txt\")))
                           (cadr (core-capture \"cat $symlink_tmp/repo/config.txt\"))
                           (let ((listing (cadr (core-capture \"ls $symlink_tmp $symlink_tmp/repo\"))))
                             (if (string-position \"kmacs-save\" listing) (quote STRAY-TEMPFILE) (list)))))")"
rm -rf "$symlink_tmp"

# --- three-way merge ------------------------------------------------------------
# A conflict used to take exactly ONE hunk from each side and then jump the
# cursor to the far end of the pair. Anything else starting inside that span
# stayed in its list: its text was never emitted -- a change silently dropped
# from the middle of a conflict -- and the next turn of the loop was handed a
# hunk beginning BEFORE the position it had already reached, which fell through
# to a branch assuming the other side still had hunks and took `cdr` of the
# empty list. `merge-disk-buffer` RAISED instead of merging: a feature failing
# at the one moment it exists for.
#
# Here the buffer deletes line2 and rewrites line4; the disk rewrites line3 and
# line4 and deletes line5. The disk's single hunk spans both of the buffer's,
# so the conflict has to cover all of them.
#
# The blocks are each side's version of the REGION, not just the lines it
# changed: the buffer kept line3 and line5 inside that span, and leaving them
# out offers a choice neither side ever wrote. GNU diff3 produces exactly these
# two blocks, which is what makes this right rather than merely different.
assert_eq "a conflict spanning two hunks on one side merges rather than raising" \
    '("line0
line1
<<<<<<< buffer
line3
LINE4!
line5
=======
LINE3!
LINE4!
>>>>>>> disk
" . 1)' \
    "$(run x '(merge-diff3 "line0\nline1\nline2\nline3\nline4\nline5\n"
                           "line0\nline1\nline3\nLINE4!\nline5\n"
                           "line0\nline1\nLINE3!\nLINE4!\n")')"

# the ordinary single-hunk conflict is unchanged by that
assert_eq "a plain conflict still reads the same" \
    '("a
<<<<<<< buffer
X
=======
Y
>>>>>>> disk
c
" . 1)' \
    "$(run x '(merge-diff3 "a\nb\nc\n" "a\nX\nc\n" "a\nY\nc\n")')"

# --- selections that survived the text moving under them ------------------------
# Nothing recomputed a selection when the buffer changed WITHOUT going through
# the selection operators, and three ordinary paths do exactly that: undo, redo
# and reload. An offset is just a number, so nothing noticed it now pointed at
# the middle of a character -- and the next edit wrote a stray continuation
# byte into the file. Mojibake, saved to disk, with nothing said.
#
# Found by driving random key sequences over deliberately multibyte text and
# asserting after every step that each offset is still a character boundary.

assert_eq "undo does not leave the cursor inside a character" \
    '("éb" ((0 0)) "Xéb")' \
    "$(run "éb" '(begin (set-selections (list (list 0 2)))
                       (replace-selections "a")
                       (undo)
                       (list (core-buffer-text) (selections)
                             (begin (insert-text "X") (core-buffer-text))))')"

# ...and the same offset asked for directly is snapped on the way to an edit,
# so no route reaches a transaction with a half-character in it
assert_eq "an offset inside a character snaps back to its start" \
    '(((0 0) (2 2) (4 4)) "XéXéXé")' \
    "$(run "ééé" '(begin
        (set-raw-selections (list (list 1 1) (list 3 3) (list 5 5)))
        (list (selections) (begin (replace-selections "X") (core-buffer-text))))')"

# An offset past the end is the kinder half of the same defect: the
# transaction is refused, but the refusal lands on whatever the user pressed
# next rather than on the thing that invalidated it.
assert_eq "a selection past the end is brought back in" '(2 ((2 2)) "abX")' \
    "$(run "abc" '(begin (set-raw-selections (list (list 3 3)))
                     (core-apply-transaction "x" (core-buffer-version)
                                             (list (list 2 3 "")))
                     (list (core-buffer-length) (selections)
                           (begin (insert-text "X") (core-buffer-text))))')"

# --- quoting for the shell ------------------------------------------------------
# One rule -- single-quote it, and every apostrophe inside becomes close-escape-
# reopen -- and three modules had independently written it as a fold that
# string-appends per character. That is quadratic, and the sizes are not
# hypothetical: `pipe` quotes the SELECTION, which can be the whole buffer, and
# the magit surface quotes a whole patch. 32 KB took 4.4 seconds against 50 ms
# for 8 KB.
#
# The apostrophes below are built with (string #\\') rather than written, so
# the assertions do not have to survive three levels of quoting to say what
# they mean.

assert_eq "quoting closes, escapes and reopens" "(2 5 6 10)" \
    "$(run x "(map string-length
                   (list (shell-quote \"\")
                         (shell-quote \"abc\")
                         (shell-quote (string #\\'))
                         (shell-quote (string #\\' #\\'))))")"

# the only check that matters in the end: what the shell gives back
assert_eq "what the shell unquotes is what went in" "(0 #t)" \
    "$(run x "(let ((text (apply string (map integer->char
                            (list 97 39 98 34 99 32 36 72 79 77 69 32 92 32 96
                                  105 100 96 32 42 63 91 93 10 9 122)))))
                (let ((result (core-capture (string-append \"printf %s \" (shell-quote text)))))
                  (list (car result) (equal? (cadr result) text))))")"

assert_eq "the three module spellings agree" "(#t #t)" \
    "$(run x "(let ((text (string-append \"x\" (string #\\') \"y\")))
                (list (equal? (pipe--shell-quote text) (git--shell-quote text))
                      (equal? (pipe--shell-quote text) (fuzzy--shell-quote text))))")"

# A size the quadratic version could not have finished inside this suite: it
# would have spent minutes here rather than milliseconds.
assert_eq "quoting a buffer-sized selection is linear" "(200002 800002)" \
    "$(run x "(list (string-length (shell-quote (make-string 200000 #\\a)))
                    (string-length (shell-quote (make-string 200000 #\\'))))")"

# --- faces and themes ---------------------------------------------------------
# What a face looks like used to be eleven ANSI escapes compiled into the
# viewer. It is now editor state, which means it has to behave like the rest of
# it: validated on the way in, overlaid rather than replaced, and carrying a
# serial the viewer can compare instead of re-fetching a table every frame.

assert_eq "a face is attributes, not an escape sequence" \
    '(((fg . "magenta")) ((fg . "blue") (bold . #t)) ())' \
    "$(run hello '(list (face "keyword") (face "function") (face "no-such-face"))')"

# The vocabulary is deliberately wider than the sixteen terminal colours: a
# palette index and a hex triple both survive to the viewer unchanged.
assert_eq "a colour may be a name, an index or a hex triple" '(#t #t #t #t #t)' \
    "$(run hello '(list (face--colour? "bright-cyan") (face--colour? 231)
                        (face--colour? "#7a3fbe") (face--colour? "default")
                        (face--colour? 0))')"

assert_eq "nonsense is refused where it is written" '(#f #f #f #f)' \
    "$(run hello '(list (face--colour? "puce") (face--colour? 256)
                        (face--colour? "#7a3fb") (face--valid? (list (cons (quote glow) #t))))')"

assert_eq "a flag must be a boolean" 'invalid-face' \
    "$(run hello '(catch #t (lambda () (set-face "keyword" (list (cons (quote bold) 1))))
                    (lambda failure (car failure)))')"

# The serial is what keeps the table off the wire: it moves when a face does,
# and the viewer re-fetches only then.
assert_eq "the serial moves with the faces" '(0 1 1 2)' \
    "$(run hello '(let ((before (face-serial)))
                    (set-face "keyword" (list (cons (quote fg) "green")))
                    (let ((after (face-serial)))
                      (list before after (face-serial)
                            (begin (apply-theme "default") (face-serial)))))')"

# A theme says only what it wants to differ; everything else keeps its default.
# That is what lets a theme be fifteen lines, and what stops a face added later
# from rendering as nothing under a theme written before it existed.
assert_eq "a theme is laid over the defaults, not swapped for them" \
    '(((fg . 176)) ((bold . #t)) ((reverse . #t)))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (apply-theme "night")
                (list (face "keyword") (face "prompt-label") (face "selection")))')"

assert_eq "applying a theme discards the previous theme's faces" '((dim . #t))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (apply-theme "night") (apply-theme "mono") (face "comment"))')"

assert_eq "an unknown theme is refused rather than half-applied" '(unknown-theme #f)' \
    "$(run hello '(list (catch #t (lambda () (apply-theme "nope"))
                          (lambda failure (car failure)))
                        (catch #t (lambda () (set-option "theme" "nope"))
                          (lambda failure #f)))')"

# The option is the one place the current theme is read from, so setting it
# applies it -- otherwise an init file and a picker could disagree about what
# is on while both believing they had set it.
assert_eq "setting the option applies the theme" '("mono" ((bold . #t)))' \
    "$(KMACS_INIT=$plugin_config bin/kmacs-core kmacs.scm '' \
        '(begin (set-option "theme" "mono") (list (option "theme") (face "keyword")))')"

assert_eq "a theme entry is checked when the theme is defined" 'invalid-face' \
    "$(run hello '(catch #t
                    (lambda () (define-theme "bad" (list (cons "keyword" (list (cons (quote fg) "puce"))))))
                    (lambda failure (car failure)))')"

# The wire form, and the serial the viewer compares against the frame's.
assert_eq "render-faces carries the serial, the theme and the table" \
    '(0 "default" #t #t)' \
    "$(run hello '(let ((json (render-faces)))
                    (list (face-serial) (option "theme")
                          (and (string-position "\"keyword\":{\"fg\":\"magenta\"}" json) #t)
                          (and (string-position "\"comment\":{\"dim\":true}" json) #t)))')"

assert_eq "a frame carries the face serial and not the faces" '(#t #f)' \
    "$(run hello '(let ((frame (render-view-window 64)))
                    (list (and (string-position "\"faceSerial\":0" frame) #t)
                          (and (string-position "magenta" frame) #t)))')"

# --- what a confined profile can reach -----------------------------------------
# The injected environment is a WHITELIST, and it was not: the sweep shadowed
# only bindings that were procedures or macros, on the reasoning that authority
# is something you call. A free variable that is not injected resolves in the
# rootlet, and the editor's data globals are registries FULL of procedures --
# so every grant list in capabilities.scm was decoration.

assert_eq "a registry is not the registry from a confined profile" '(#f #f #f)' \
    "$(run x '(let ((env (capability-environment "readonly")))
                (eval (quote (list (pair? *commands*) (pair? *hooks*) (pair? *keymaps*))) env))')"

# THE escape: pull a command's procedure out of the registry and apply it. It
# edited the buffer from a readonly profile.
assert_eq "a confined profile cannot apply a procedure out of a registry" \
    '(#t "hello world")' \
    "$(run "hello world" '(begin
        (set-selections (list (list 0 5)))
        (let ((env (capability-environment "readonly")))
          (list (catch #t
                  (lambda () (eval (quote (apply (car (cdr (assoc "delete" *commands*))) (list))) env) #f)
                  (lambda failure #t))
                (core-buffer-text))))')"

# set! on a name that is only in the rootlet used to write THROUGH to it, so a
# confined client could approve itself by rewriting the permission rules.
assert_eq "set! lands on the shadow, not on the global" '(())' \
    "$(run x '(let ((env (capability-environment "readonly")))
                (catch #t (lambda () (eval (quote (set! *permission-rules* (list (cons "pipe" (quote allow))))) env)) (lambda failure #f))
                (list *permission-rules*))')"

assert_eq "the session ports are authority, not constants" '#t' \
    "$(run x '(let ((env (capability-environment "readonly")))
                (catch #t (lambda () (eval (quote (format *stdout* "leak")) env) #f)
                  (lambda failure #t)))')"

# Shadowing has a CEILING: s7 marks some symbols constant and varlet refuses
# them, so no arrangement of injected bindings can hide them. `unlet` is the
# one that matters -- it exists to hand back the original value of every
# built-in that has been shadowed, which is precisely the sandbox undone.
assert_eq "the unshadowable symbols are refused at the source" \
    '(#t #t #t #t)' \
    "$(run x '(map (lambda (text)
                     (catch #t (lambda () (capability-check-expression text) #f)
                       (lambda failure (eq? (car failure) (quote capability-denied)))))
                   (list "((let-ref (unlet) (string->symbol \"system\")) \"echo pwned\")"
                         "(unlet)"
                         "(let-set! x (quote y) 1)"
                         "(*s7* (quote print-length))"))')"

assert_eq "an ordinary expression passes the source check" '#t' \
    "$(run x '(capability-check-expression "(begin (core-buffer-text) (cond ((= 1 2) 1) (else 2)))")')"

# And the list is not a guess that could rot: every symbol s7 refuses to shadow
# is either a known-inert constant or on the refusal list. An s7 that adds a
# constant binding fails this rather than quietly opening a door.
assert_eq "every unshadowable symbol is accounted for" '()' \
    "$(run x '(let ((probe (inlet)) (out (list)))
                (for-each (lambda (binding)
                            (catch #t (lambda () (varlet probe (car binding) 0))
                              (lambda failure
                                (unless (or (memq (car binding) *capability-unshadowable*)
                                            (memq (car binding) *capability-constants*))
                                  (set! out (cons (car binding) out))))))
                          (rootlet))
                out)')"

# ...and the sweep now RAISES on an unshadowable symbol it does not know about,
# rather than swallowing the failure the way it swallowed unlet.
assert_eq "an unknown unshadowable symbol breaks the image loudly" 'capability-broken' \
    "$(run x '(let ((saved *capability-unshadowable*))
                (set! *capability-unshadowable* (list))
                (let ((result (catch #t (lambda () (capability-environment "readonly") (quote no-error))
                                (lambda failure (car failure)))))
                  (set! *capability-unshadowable* saved)
                  result))')"

# A confined profile still gets what it was granted, and the language still
# works: `else` is a constant symbol too, and shadowing it would turn every
# cond fallthrough in confined code into a call to the deny stub.
assert_eq "grants and the language survive the sweep" '("hello world" "a3" "ELSE-OK")' \
    "$(run "hello world" '(let ((env (capability-environment "readonly")))
                            (eval (quote (list (core-buffer-text)
                                               (string-append "a" (number->string (+ 1 2)))
                                               (cond ((= 1 2) 1) (else "ELSE-OK"))))
                                  env))')"

# --- a file the editor cannot finish reading -----------------------------------
# This grew until EOF, which two ordinary paths never reach: opening a FIFO
# blocks until a writer appears, and /dev/zero returns bytes forever. Either
# one wedged the whole session -- one thread, no timeout -- on a path an
# ordinary `:edit` typo produces, and in a server that is every attached client.
device_tmp=$(mktemp -d)
mkfifo "$device_tmp/pipe"
assert_eq "opening what is not a regular file is refused, not waited on" \
    '("not a regular file" "not a regular file" "not a regular file")' \
    "$(run x "(map (lambda (path)
                     (catch #t (lambda () (core-buffer-open path) \"opened\")
                       (lambda failure (car (cadr failure)))))
                   (list \"$device_tmp/pipe\" \"/dev/zero\" \"$device_tmp\"))")"

# A regular file whose size is a lie still reads: /proc entries report zero and
# then hand over kilobytes, so termination cannot rest on st_size being true.
assert_eq "a regular file whose reported size is wrong still reads" '#t' \
    "$(run x '(begin (core-buffer-open "/proc/self/status") (> (core-buffer-length) 100))')"
rm -rf "$device_tmp"

printf 'phase2 scheme editor: ok\n'
