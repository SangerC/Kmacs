;;; Matching brackets — `m`, the motion both this editor's ancestors have.
;;;
;;; Scanning counts nesting depth over BYTES, which is language-agnostic and
;;; costs the distance travelled rather than the size of the buffer. Bracket
;;; characters are ASCII, so a byte scan cannot mistake part of a multibyte
;;; character for one: every byte of those is >= 128.
;;;
;;; The classic failure of a byte scan is matching a brace that is inside a
;;; string or a comment. This editor already knows where those are — tree-sitter
;;; highlight spans carry "string" and "comment" faces — so brackets in them are
;;; skipped when a grammar is active, and the scan degrades to plain counting
;;; when one is not. A cursor that starts inside a string matches within it,
;;; since refusing to match there would be worse than matching naively.

;; Pairs as alternating open/close characters, so a user can add <> or others.
(define-option "matching-pairs" "()[]{}"
  (lambda (value) (and (string? value) (even? (string-length value)))))

(define (bracket-partner-of byte)
  (let* ((pairs (option "matching-pairs"))
         (limit (string-length pairs)))
    (let loop ((at 0))
      (cond ((>= at limit) #f)
            ((= byte (char->integer (string-ref pairs at)))
             (cons (if (even? at) 'open 'close)
                   (char->integer (string-ref pairs (if (even? at) (+ at 1) (- at 1))))))
            (else (loop (+ at 1)))))))

(define (byte-at offset)
  (if (>= offset (core-buffer-length))
      #f
      (char->integer (string-ref (core-buffer-slice offset (+ offset 1)) 0))))

;; --- skipping strings and comments ------------------------------------------
;; Only consulted when a grammar is active; without one this is always false and
;; the scan is a plain depth count.

(define (bracket-quoted-spans start end)
  (let loop ((rest (ts-highlight-spans-range start end)) (out '()))
    (if (null? rest)
        (reverse out)
        (let ((span (car rest)))
          (loop (cdr rest)
                (if (member (caddr span) '("string" "comment"))
                    (cons span out)
                    out))))))

(define (offset-within-spans? offset spans)
  (let loop ((rest spans))
    (cond ((null? rest) #f)
          ((and (>= offset (car (car rest))) (< offset (cadr (car rest)))) #t)
          (else (loop (cdr rest))))))

;; --- scanning ---------------------------------------------------------------

;; Read a big block at a time: the scan now only stops at brackets, so a larger
;; block means fewer slices and fewer syntax queries rather than more work.
(define *bracket-block* 16384)

;; Syntax awareness costs a highlight query per block, which is ~60x the cost
;; of counting alone. That is nothing over the distance a bracket pair usually
;; spans, and unbounded over a pair that spans a whole large file -- 61ms
;; across 200 KB, seconds across megabytes, on the loop every client shares. So
;; it applies within this distance and the remainder is counted plainly. A pair
;; that far apart is matched the way a plain scanner would match it, which is
;; the behaviour being degraded to, not a wrong answer invented for speed.
(define *bracket-syntax-limit* 131072)

;; Where the brackets are in `text`, found with string-position so the byte
;; walking happens in C. Examining every byte from Scheme instead cost 595ms to
;; match across a 200 KB file -- the scan, not the syntax lookup, was the whole
;; expense. Brackets are rare, so visiting only them is the difference between
;; two hundred thousand interpreted steps and a few thousand.
(define (bracket-positions text open close)
  (let ((first (string (integer->char open)))
        (second (string (integer->char close))))
    (let loop ((from 0) (out '()))
      (let* ((a (string-position first text from))
             (b (string-position second text from))
             (at (cond ((and a b) (min a b)) (a a) (b b) (else #f))))
        (if (not at)
            (reverse out)
            (loop (+ at 1) (cons at out)))))))

(define (bracket-scan-forward offset limit open close aware?)
  (let loop ((at offset) (depth 0))
    (if (>= at limit)
        #f
        (let* ((end (min limit (+ at *bracket-block*)))
               (text (core-buffer-slice at end))
               (spans (if (and aware? (< (- at offset) *bracket-syntax-limit*))
                          (bracket-quoted-spans at end)
                          '())))
          (let inner ((rest (bracket-positions text open close)) (depth depth))
            (if (null? rest)
                (loop end depth)
                (let* ((i (car rest))
                       (byte (char->integer (string-ref text i))))
                  (cond ((offset-within-spans? (+ at i) spans) (inner (cdr rest) depth))
                        ((= byte open) (inner (cdr rest) (+ depth 1)))
                        ((= depth 1) (+ at i))
                        (else (inner (cdr rest) (- depth 1)))))))))))

(define (bracket-scan-backward offset open close aware?)
  (let loop ((at (+ offset 1)) (depth 0))
    (if (<= at 0)
        #f
        (let* ((start (max 0 (- at *bracket-block*)))
               (text (core-buffer-slice start at))
               (spans (if (and aware? (< (- offset start) *bracket-syntax-limit*))
                          (bracket-quoted-spans start at)
                          '())))
          ;; positions come out ascending; a backward scan wants them reversed
          (let inner ((rest (reverse (bracket-positions text open close)))
                      (depth depth))
            (if (null? rest)
                (loop start depth)
                (let* ((i (car rest))
                       (byte (char->integer (string-ref text i))))
                  (cond ((offset-within-spans? (+ start i) spans) (inner (cdr rest) depth))
                        ((= byte close) (inner (cdr rest) (+ depth 1)))
                        ((= depth 1) (+ start i))
                        (else (inner (cdr rest) (- depth 1)))))))))))

;; The bracket to match from `offset`: the one under the cursor, else the first
;; on the rest of the line. Looking down the line is what makes the motion
;; usable without first landing exactly on a delimiter.
(define (bracket-at-or-after offset)
  (let ((limit (line-end offset)))
    (let loop ((at offset))
      (cond ((>= at limit) #f)
            ((bracket-partner-of (byte-at at)) at)
            (else (loop (+ at 1)))))))

(define (matching-bracket offset)
  (let ((at (bracket-at-or-after offset)))
    (and at
         (let* ((entry (bracket-partner-of (byte-at at)))
                (side (car entry))
                (partner (cdr entry))
                (here (byte-at at))
                (limit (core-buffer-length))
                ;; A cursor already inside a string or comment matches WITHIN
                ;; it, so awareness is switched off in that case -- refusing to
                ;; match there would be worse than matching naively. Spans are
                ;; then fetched per block during the scan rather than for the
                ;; whole buffer, so the cost follows the distance travelled.
                ;; With no grammar there is nothing to be aware OF, and an
                ;; empty span list must not be read as "outside a string" --
                ;; that had every scan paying for a syntax query per block to
                ;; learn nothing.
                (highlighted? (and (catch #t (lambda () (ts-current-language))
                                          (lambda failure #f))
                                   #t))
                (aware? (and highlighted?
                             (not (offset-within-spans?
                                    at (catch #t
                                         (lambda () (bracket-quoted-spans at (+ at 1)))
                                         (lambda failure '())))))))
           (if (eq? side 'open)
               (bracket-scan-forward at limit here partner aware?)
               (bracket-scan-backward at partner here aware?))))))

;; --- commands ---------------------------------------------------------------
;; `m` selects from the bracket to its partner, which is the selection-first
;; reading of the motion: having matched a pair you usually want to act on it.
;; `M` extends instead, and `%` just moves, for the vi reflex.

(define (bracket-range offset)
  (let ((at (bracket-at-or-after offset)))
    (and at (let ((partner (matching-bracket offset)))
              (and partner
                   (if (< at partner) (list at (+ partner 1)) (list partner (+ at 1))))))))

(define (select-matching-bracket)
  (clear-goal-column)
  (let ((ranges (map (lambda (selection)
                       (or (bracket-range (cadr selection)) selection))
                     *selections*)))
    (set-raw-selections ranges)
    (car ranges)))

(define (goto-matching-bracket)
  (clear-goal-column)
  (let ((partner (matching-bracket (cadr (car *selections*)))))
    (if (not partner)
        (begin (message "no matching bracket") #f)
        (begin (set-selections (list (list partner partner))) partner))))

(define (extend-to-matching-bracket)
  (clear-goal-column)
  (let* ((selection (car *selections*))
         (partner (matching-bracket (cadr selection))))
    (if (not partner)
        (begin (message "no matching bracket") #f)
        (begin (set-raw-selections (list (list (car selection) partner))) partner))))

(define-command "select-matching-bracket" (lambda () (select-matching-bracket))
  "Select from the bracket at or after the cursor to its partner.")
(define-command "goto-matching-bracket" (lambda () (goto-matching-bracket))
  "Move to the matching bracket.")
(define-command "extend-to-matching-bracket" (lambda () (extend-to-matching-bracket))
  "Extend the selection to the matching bracket.")

(map-key "normal" "m" "select-matching-bracket")
(map-key "normal" "M" "extend-to-matching-bracket")
(map-key "normal" "%" "goto-matching-bracket")      ; the vi reflex
