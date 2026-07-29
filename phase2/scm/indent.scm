;;; Indentation. Like every other operator here it works from the selections
;;; rather than a line-range argument: the lines an indent touches are the lines
;;; the selections touch, so `x` (select line) or a vertical extension composes
;;; with `>` without indent knowing about either.
;;;
;;; Each command is ONE transaction — every affected line is edited in a single
;;; multicursor commit — so a block indent is undone by a single `u` and appears
;;; as one entry in the change stream.
;;;
;;; Afterwards the affected lines are left selected, so repeating `>` indents
;;; the same block again rather than drifting.

(define-option "indent-width" 4
  (lambda (value) (and (integer? value) (> value 0))))

;; Spaces by default, which is the majority convention and what the existing
;; `>` operator already did; a tab character when asked for.
(define-option "indent-with-tabs" #f boolean?)

(define (indent-string)
  (if (option "indent-with-tabs")
      "\t"
      (let loop ((remaining (option "indent-width")) (text ""))
        (if (<= remaining 0) text (loop (- remaining 1) (string-append text " "))))))

;; Typing tab moves to the next TAB STOP rather than inserting a fixed run, so
;; a partly-indented line lines up instead of drifting by a whole width.
(define (tab-string)
  (if (option "indent-with-tabs")
      "\t"
      (let* ((width (option "indent-width"))
             (column (column-of (cadr (car *selections*))))
             (needed (- width (modulo column width))))
        (let loop ((remaining needed) (text ""))
          (if (<= remaining 0) text (loop (- remaining 1) (string-append text " ")))))))

(define (insert-indent)
  (let ((text (tab-string)))
    (insert-text text)
    (core-byte-length text)))

;; A new line starts where the last one did. Without this, writing anything
;; nested means retyping the leading whitespace on every line, which is the
;; single most repetitive thing an editor can make someone do.
;;
;; What is copied is the current line's leading whitespace, and nothing
;; cleverer: deciding that a line ending in `{` should indent FURTHER is a
;; per-language judgement, and this layer does not know the language. A mode
;; that does can rebind "insert-newline".
(define-option "auto-indent" #t boolean?)

(define (leading-whitespace-before offset)
  (let* ((start (line-start offset))
         (stop (min offset (line-end offset))))
    (let loop ((at start))
      (if (>= at stop)
          (core-buffer-slice start at)
          (let ((byte (char->integer (string-ref (core-buffer-slice at (+ at 1)) 0))))
            (if (or (= byte 32) (= byte 9))
                (loop (+ at 1))
                (core-buffer-slice start at)))))))

;; Enter copies the whitespace before the CURSOR, so splitting a line part-way
;; through its indentation never invents whitespace that was not already there.
(define (newline-text)
  (if (option "auto-indent")
      (string-append "\n" (leading-whitespace-before (cadr (car *selections*))))
      "\n"))

;; Opening a line wants the whole line's indentation regardless of where the
;; cursor sits, since the cursor is about to be moved to an edge of it.
(define (line-indent offset)
  (if (option "auto-indent")
      (leading-whitespace-before (line-end offset))
      ""))

;; the start offsets of every line the byte range [start end] touches
(define (line-starts-in-range start end)
  (let loop ((at (line-boundary start #f)) (out '()))
    (if (> at end)
        (reverse out)
        (let ((next (next-line-start at)))
          (if next
              (loop next (cons at out))
              (reverse (cons at out)))))))

(define (merge-sorted-offsets offsets addition)
  (cond ((null? offsets) (list addition))
        ((= (car offsets) addition) offsets)
        ((< addition (car offsets)) (cons addition offsets))
        (else (cons (car offsets) (merge-sorted-offsets (cdr offsets) addition)))))

;; every affected line start across all selections, ascending and deduplicated
(define (affected-line-starts)
  (let loop ((ranges (selection-ranges)) (out '()))
    (if (null? ranges)
        out
        (loop (cdr ranges)
              (let inner ((starts (line-starts-in-range (caar ranges) (cadar ranges)))
                          (acc out))
                (if (null? starts)
                    acc
                    (inner (cdr starts) (merge-sorted-offsets acc (car starts)))))))))

;; leave the affected block selected so the operator can be repeated
(define (select-affected-lines starts)
  (unless (null? starts)
    (let ((first (car starts))
          (last (list-ref starts (- (length starts) 1))))
      (set-selections (list (list first (line-boundary last #t)))))))

(define (indent-selections)
  (let ((starts (affected-line-starts)))
    (if (null? starts)
        0
        (let ((width (core-byte-length (indent-string))))
          (set-selections (map (lambda (at) (list at at)) starts))
          (replace-selections (indent-string))
          ;; the inserted text shifts every later line, so recompute from the
          ;; first (unshifted) line start rather than reusing stale offsets
          (select-affected-lines
            (line-starts-from (car starts) (length starts)))
          (length starts)))))

;; `count` consecutive line starts beginning at `from`
(define (line-starts-from from count)
  (let loop ((at from) (remaining count) (out '()))
    (if (or (<= remaining 0) (not at))
        (reverse out)
        (loop (next-line-start at) (- remaining 1) (cons at out)))))

;; how many bytes of leading indentation to remove from the line at `at`:
;; a single leading tab, else up to indent-width spaces
(define (dedent-width-at at)
  (let* ((limit (core-buffer-length))
         (width (option "indent-width")))
    (if (>= at limit)
        0
        (let ((first (core-buffer-slice at (min limit (+ at 1)))))
          (if (string=? first "\t")
              1
              (let loop ((offset at) (removed 0))
                (if (or (>= removed width) (>= offset limit)
                        (not (string=? (core-buffer-slice offset (+ offset 1)) " ")))
                    removed
                    (loop (+ offset 1) (+ removed 1)))))))))

(define (dedent-selections)
  (let* ((starts (affected-line-starts))
         (ranges (let loop ((rest starts) (out '()))
                   (if (null? rest)
                       (reverse out)
                       (let ((width (dedent-width-at (car rest))))
                         (loop (cdr rest)
                               (if (> width 0)
                                   (cons (list (car rest) (+ (car rest) width)) out)
                                   out)))))))
    (if (null? ranges)
        0
        (let ((first (car starts)) (count (length starts)))
          (set-selections ranges)
          (replace-selections "")
          (select-affected-lines (line-starts-from first count))
          (length ranges)))))

(define-command "indent" (lambda () (indent-selections)) "Indent the selected lines.")
(define-command "dedent" (lambda () (dedent-selections)) "Remove one indent level from the selected lines.")

(map-key "normal" ">" "indent")
(map-key "normal" "<" "dedent")
