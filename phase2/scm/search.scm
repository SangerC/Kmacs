;;; Text search. In the Kakoune model search is not a cursor motion — it is a
;;; way to CREATE SELECTIONS, so every entry point here produces selections and
;;; the ordinary operators (d, y, c) then act on them. Matching is over byte
;;; offsets, like every other coordinate in the image, and matches never
;;; overlap: each scan resumes at the end of the previous hit.
;;;
;;; First form: literal (non-regex) matching. A regular-expression engine is a
;;; subsystem of its own; the entry points here take a pattern string and would
;;; keep their shapes if that engine replaced `search-matches` underneath.
;;;
;;; The last pattern is remembered per identity, so `n`/`N` repeat a client's
;;; own search without retyping it and two clients never clobber each other.

(define *search-patterns* '())          ; client name -> last pattern

(define (search-owner) (or (core-current-client) "batch"))

(define (last-search-pattern)
  (get-entry (search-owner) *search-patterns*))

(define (remember-search-pattern pattern)
  (set! *search-patterns* (put-entry (search-owner) pattern *search-patterns*))
  pattern)

;; the pattern to use: an explicit one (remembered), else this client's last
(define (search-pattern-argument rest)
  (let ((pattern (if (null? rest) (last-search-pattern) (car rest))))
    (unless (string? pattern)
      (error 'no-search-pattern "no search pattern for this client"))
    (when (string=? pattern "")
      (error 'empty-search-pattern "the search pattern must not be empty"))
    (if (null? rest) pattern (remember-search-pattern pattern))))

;; byte offset of the first occurrence of `pattern` in `text` at or after
;; `from`, or #f. s7 strings are byte-indexed, so this is a byte scan and
;; multibyte UTF-8 patterns match their exact bytes.
(define (search-match-at text pattern from)
  (let ((limit (- (string-length text) (string-length pattern)))
        (width (string-length pattern)))
    (let loop ((i (max from 0)))
      (cond ((> i limit) #f)
            ((string=? (substring text i (+ i width)) pattern) i)
            (else (loop (+ i 1)))))))

;; every non-overlapping match of `pattern` in `text` as (start end) ranges
(define (search-matches text pattern)
  (if (string=? pattern "") '()
      (let ((width (string-length pattern)))
        (let loop ((from 0) (found '()))
          (let ((start (search-match-at text pattern from)))
            (if (not start)
                (reverse found)
                (loop (+ start width)
                      (cons (list start (+ start width)) found))))))))

(define (buffer-search-matches pattern)
  (search-matches (core-buffer-text) pattern))

;; --- selecting matches ------------------------------------------------------
;; select every match in the buffer; the whole point of a selection-centric
;; search, since one command then feeds every multicursor operator
(define (select-all-matches . rest)
  (let* ((pattern (search-pattern-argument rest))
         (matches (buffer-search-matches pattern)))
    (if (null? matches)
        (begin (message (string-append "no matches: " pattern)) #f)
        (set-raw-selections matches))))

;; keep only the matches that fall inside the current selections (Kakoune's
;; `s`): search is thereby scoped, and composes with any prior selection
(define (select-matches-within . rest)
  (let* ((pattern (search-pattern-argument rest))
         (ranges (selection-ranges))
         (matches
           (let loop ((remaining (buffer-search-matches pattern)) (kept '()))
             (cond ((null? remaining) (reverse kept))
                   ((any-range-contains? ranges (car remaining))
                    (loop (cdr remaining) (cons (car remaining) kept)))
                   (else (loop (cdr remaining) kept))))))
    (if (null? matches)
        (begin (message (string-append "no matches in selection: " pattern)) #f)
        (set-raw-selections matches))))

(define (any-range-contains? ranges match)
  (cond ((null? ranges) #f)
        ((and (>= (car match) (caar ranges)) (<= (cadr match) (cadar ranges))) #t)
        (else (any-range-contains? (cdr ranges) match))))

;; --- stepping through matches ----------------------------------------------
;; The scan resumes at the end of the primary range, so repeating `n` walks
;; forward one match at a time; both directions wrap around the buffer.
(define (primary-range)
  (let ((ranges (selection-ranges)))
    (if (null? ranges) (list 0 0) (car ranges))))

(define (first-match-from matches offset)
  (cond ((null? matches) #f)
        ((>= (caar matches) offset) (car matches))
        (else (first-match-from (cdr matches) offset))))

(define (last-match-before matches offset)
  (let loop ((remaining matches) (best #f))
    (cond ((null? remaining) best)
          ((< (caar remaining) offset) (loop (cdr remaining) (car remaining)))
          (else best))))

(define (search-next . rest)
  (let* ((pattern (search-pattern-argument rest))
         (matches (buffer-search-matches pattern)))
    (if (null? matches)
        (begin (message (string-append "no matches: " pattern)) #f)
        (let ((match (or (first-match-from matches (cadr (primary-range)))
                         (car matches))))          ; wrap to the first match
          (set-selections (list match))
          match))))

(define (search-previous . rest)
  (let* ((pattern (search-pattern-argument rest))
         (matches (buffer-search-matches pattern)))
    (if (null? matches)
        (begin (message (string-append "no matches: " pattern)) #f)
        (let ((match (or (last-match-before matches (car (primary-range)))
                         (list-ref matches (- (length matches) 1)))))  ; wrap to last
          (set-selections (list match))
          match))))

;; --- replace ----------------------------------------------------------------
;; Replacement is search composed with the ordinary multicursor replace: select
;; every match, then replace each selection. It is therefore ONE transaction,
;; undone by a single `u`, and it inherits authorship and the change stream
;; without a replace-specific edit path.
(define (replace-all pattern replacement)
  (unless (string? replacement)
    (error 'wrong-type-arg "the replacement must be a string"))
  (let* ((matches (buffer-search-matches (search-pattern-argument (list pattern))))
         (count (length matches)))
    (if (= count 0)
        (begin (message (string-append "no matches: " pattern)) 0)
        (begin
          (set-raw-selections matches)
          (replace-selections replacement)
          count))))

;; replace only inside what is currently selected, so a scoped selection bounds
;; the rewrite exactly as it bounds a search
(define (replace-within pattern replacement)
  (unless (string? replacement)
    (error 'wrong-type-arg "the replacement must be a string"))
  (if (select-matches-within pattern)
      (let ((count (length (selections))))
        (replace-selections replacement)
        count)
      0))

;; --- regular expressions ----------------------------------------------------
;; Literal search stays the default `/` because it is predictable and needs no
;; escaping; regex is a separate, explicit surface. Both produce selections, so
;; everything downstream — operators, replace, multicursor — is unchanged.

(define (regex-buffer-matches pattern)
  (regex-matches pattern (core-buffer-text)))

(define (select-regex-matches pattern)
  (let ((matches (regex-buffer-matches pattern)))
    (if (null? matches)
        (begin (message (string-append "no matches: " pattern)) #f)
        (set-raw-selections matches))))

;; Kakoune's `s`: keep only the regex matches inside the current selections, so
;; a selection bounds the pattern exactly as it bounds a literal search.
(define (select-regex-within pattern)
  (let* ((ranges (selection-ranges))
         (matches (let loop ((remaining (regex-buffer-matches pattern)) (kept '()))
                    (cond ((null? remaining) (reverse kept))
                          ((any-range-contains? ranges (car remaining))
                           (loop (cdr remaining) (cons (car remaining) kept)))
                          (else (loop (cdr remaining) kept))))))
    (if (null? matches)
        (begin (message (string-append "no matches in selection: " pattern)) #f)
        (set-raw-selections matches))))

;; \0..\9 in a replacement expand to that match's capture groups, \\ is a
;; literal backslash. Each match therefore gets its OWN replacement text, which
;; the multicursor replace already supports by taking one string per selection.
(define (expand-replacement template captures)
  (let ((limit (string-length template)))
    (let loop ((at 0) (out ""))
      (if (>= at limit)
          out
          (let ((c (string-ref template at)))
            (if (and (char=? c #\\) (< (+ at 1) limit))
                (let ((next (string-ref template (+ at 1))))
                  (cond ((char=? next #\\) (loop (+ at 2) (string-append out "\\")))
                        ((and (char>=? next #\0) (char<=? next #\9))
                         (let* ((index (- (char->integer next) 48))
                                (text (if (< index (length captures))
                                          (or (list-ref captures index) "") "")))
                           (loop (+ at 2) (string-append out text))))
                        (else (loop (+ at 2) (string-append out (string next))))))
                (loop (+ at 1) (string-append out (string c)))))))))

(define (regex-replace-all pattern template)
  (unless (string? template)
    (error 'wrong-type-arg "the replacement must be a string"))
  (let ((matches (regex-match-all pattern (core-buffer-text))))
    (if (null? matches)
        (begin (message (string-append "no matches: " pattern)) 0)
        (begin
          (set-raw-selections (map (lambda (match) (list (car match) (cadr match))) matches))
          (replace-selections
            (map (lambda (match) (expand-replacement template (caddr match))) matches))
          (length matches)))))

(define-command "select-regex" (lambda (pattern) (select-regex-matches pattern))
  "Select every regular-expression match in the buffer.")
(define-command "select-regex-within" (lambda (pattern) (select-regex-within pattern))
  "Keep only the regular-expression matches inside the current selections.")
(define-command "regex-replace" (lambda (pattern template) (regex-replace-all pattern template))
  "Replace every regular-expression match, expanding \\1 capture references.")

;; `s` narrows the current selections by a pattern, as in Kakoune
(define-command "select-regex-prompt"
  (lambda ()
    (open-prompt "select"
      (lambda (pattern)
        (unless (string=? pattern "") (select-regex-within pattern)))))
  "Prompt for a pattern and keep its matches inside the selections.")

(map-key "normal" "s" "select-regex-prompt")

;; --- signed, fixed-arity surface --------------------------------------------
;; The interactive entry points above are variadic (an omitted pattern means
;; "this client's last one"), which the exact-arity contract system cannot
;; describe. These two fixed-arity forms are the projected agent surface:
;; one reads where the matches are, the other turns them into selections.
(define (search-buffer pattern)
  (unless (and (string? pattern) (not (string=? pattern "")))
    (error 'empty-search-pattern "the search pattern must not be empty"))
  (buffer-search-matches pattern))

(define (select-matches pattern) (select-all-matches pattern))

;; --- commands ---------------------------------------------------------------
(define-command "search" (lambda (pattern) (search-next pattern))
  "Search for a literal pattern and select the next match.")
(define-command "search-all" (lambda (pattern) (select-all-matches pattern))
  "Select every match of a literal pattern in the buffer.")
(define-command "search-within" (lambda (pattern) (select-matches-within pattern))
  "Keep only the matches of a pattern inside the current selections.")
(define-command "replace" (lambda (pattern replacement) (replace-all pattern replacement))
  "Replace every match of a literal pattern.")
(define-command "replace-within" (lambda (pattern replacement) (replace-within pattern replacement))
  "Replace matches of a pattern inside the current selections.")
(define-command "search-next" (lambda () (search-next))
  "Select the next match of this client's last pattern.")
(define-command "search-previous" (lambda () (search-previous))
  "Select the previous match of this client's last pattern.")

;; `/` is the interactive entry point: without a prompt a user could press `n`
;; but never set a pattern, so search would be unreachable from the keyboard.
(define-command "search-prompt"
  (lambda ()
    (open-prompt "search"
      (lambda (pattern)
        (if (string=? pattern "")
            (message "search cancelled")
            (search-next pattern)))))
  "Prompt for a pattern and select the next match.")

;; --- showing the matches -------------------------------------------------------
;; Searching without seeing where the other matches are is the single most
;; missed thing about a search: `n` walks a list you cannot see. This is the
;; first consumer of `decorations.scm` and the reason it exists -- a match is
;; not syntax, so tree-sitter could never have coloured it, and until there was
;; a second source of spans there was nowhere for this to live.
;;
;; The provider is bounded by the WINDOW, so it scans a few kilobytes per frame
;; rather than the buffer. That is not an optimisation, it is the contract: a
;; provider that read the whole buffer would put a scan of it on every
;; keystroke.

(define-option "search-highlight" #t boolean?)

(define (search--window-matches start end)
  (let ((pattern (last-search-pattern)))
    (if (or (not pattern) (string=? pattern "")
            (not (option "search-highlight")))
        '()
        (map (lambda (range)
               (list (+ start (car range)) (+ start (cadr range))
                     "match" "search"))
             (search-matches (core-buffer-slice start end) pattern)))))

(register-decoration "search" search--window-matches)

;; Leaving the pattern set forever would leave the buffer stippled long after
;; you stopped caring, so escape in normal mode clears it as well as doing
;; whatever else it did.
(define (search-clear-highlight)
  (set! *search-patterns* (remove-key (search-owner) *search-patterns*))
  #t)

(define-command "search-clear" (lambda () (search-clear-highlight))
  "Stop highlighting the last search pattern.")

(map-key "normal" "escape" "search-clear")
(map-key "normal" "n" "search-next")
(map-key "normal" "N" "search-previous")
(map-key "normal" "/" "search-prompt")
