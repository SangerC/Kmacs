;;; Colouring text that no grammar knows about.
;;;
;;; Until this, the only thing that could tint a byte was tree-sitter: the
;;; render model's `highlights` came from `ts-current-highlight-spans` and from
;;; nowhere else. That one restriction blocked four unrelated things at once —
;;; search matches, TODO keywords, spelling, matching-bracket emphasis — none
;;; of which are syntax and all of which are the same shape as syntax.
;;;
;;; A decoration is therefore a PROVIDER, not a stored span list: a procedure
;;; called with the render window's byte bounds, returning spans inside them.
;;; Storing spans instead would need invalidating on every edit, which is the
;;; trap `folds.scm` had to make the owner solve by re-asserting. Computing on
;;; demand has no such problem, and it is affordable for exactly one reason:
;;; the window is small and bounded, so a provider scans a few kilobytes rather
;;; than a buffer.
;;;
;;; That reason is also the rule. A provider runs on EVERY FRAME, so it must be
;;; window-bounded and cheap. A provider that reads `core-buffer-text` has
;;; reintroduced the cost the movement rewrite and the highlight window cache
;;; were built to remove, and will be felt as latency on every keystroke.
;;;
;;; A span is (start end face capture), the shape tree-sitter already produces,
;;; so the viewer needs no new concept — only the faces themselves, and the
;;; rule that where several spans cover a byte the NARROWEST one wins. That is
;;; what makes a TODO inside a comment render as a TODO rather than as comment.

(define *decorations* '())              ; name -> provider
(define *decoration-order* '())

;; Registering is trusted: a provider runs on every frame in the editor's own
;; authority, so it is host policy in the same way a language server or a diff
;; tool is.
(define (register-decoration name provider)
  (unless (and (string? name) (procedure? provider))
    (error 'wrong-type-arg "a decoration needs a name and a procedure"))
  (set! *decorations* (put-entry name provider *decorations*))
  (unless (member name *decoration-order*)
    (set! *decoration-order* (append *decoration-order* (list name))))
  name)

(define (remove-decoration name)
  (set! *decorations* (remove-key name *decorations*))
  (set! *decoration-order* (remove-value name *decoration-order*))
  name)

(define (decoration-names) *decoration-order*)

(define (decoration--valid? span)
  (and (list? span) (= (length span) 4)
       (integer? (car span)) (integer? (cadr span))
       (<= (car span) (cadr span))
       (string? (caddr span)) (string? (cadddr span))))

;; One provider raising must not cost the frame its syntax colouring, and a
;; provider returning nonsense must not reach the viewer as a malformed span --
;; a render that throws is a black screen, which is the worst possible way to
;; find out a plugin is wrong.
(define (decoration--spans-of provider start end)
  (let ((produced (catch #t
                    (lambda () (provider start end))
                    (lambda failure
                      (message "decoration error")
                      '()))))
    (if (not (list? produced))
        '()
        (let loop ((rest produced) (out '()))
          (cond ((null? rest) (reverse out))
                ((decoration--valid? (car rest))
                 (loop (cdr rest) (cons (car rest) out)))
                (else (loop (cdr rest) out)))))))

(define (decorations start end)
  (let loop ((rest *decoration-order*) (out '()))
    (if (null? rest)
        (apply append (reverse out))
        (let ((provider (get-entry (car rest) *decorations*)))
          (loop (cdr rest)
                (if provider
                    (cons (decoration--spans-of provider start end) out)
                    out))))))

;; --- the gutter ------------------------------------------------------------
;; The other way something that is not the text gets drawn: a mark beside a
;; LINE rather than a colour on a byte. Git's changed-line bars are the reason
;; it exists, and breakpoints or coverage would use the same channel.
;;
;; A gutter provider takes no arguments and returns (line kind) pairs for the
;; whole buffer, 0-based and absolute. That differs from a decoration provider
;; on purpose: marks are a handful of lines, not a span per token, so returning
;; them all and letting the window filter is cheaper than making every provider
;; do line arithmetic it would have to redo per frame.

(define *gutter-providers* '())
(define *gutter-order* '())

(define (register-gutter-provider name provider)
  (unless (and (string? name) (procedure? provider))
    (error 'wrong-type-arg "a gutter provider needs a name and a procedure"))
  (set! *gutter-providers* (put-entry name provider *gutter-providers*))
  (unless (member name *gutter-order*)
    (set! *gutter-order* (append *gutter-order* (list name))))
  name)

(define (remove-gutter-provider name)
  (set! *gutter-providers* (remove-key name *gutter-providers*))
  (set! *gutter-order* (remove-value name *gutter-order*))
  name)

(define (gutter-providers) *gutter-order*)

(define (gutter--valid? mark)
  (and (list? mark) (= (length mark) 2)
       (integer? (car mark)) (>= (car mark) 0) (string? (cadr mark))))

(define (gutter--marks-of provider)
  (let ((produced (catch #t (lambda () (provider))
                    (lambda failure (message "gutter provider error") '()))))
    (if (not (list? produced))
        '()
        (let loop ((rest produced) (out '()))
          (cond ((null? rest) (reverse out))
                ((gutter--valid? (car rest)) (loop (cdr rest) (cons (car rest) out)))
                (else (loop (cdr rest) out)))))))

;; Only the marks whose line falls inside the rendered slice, because the
;; viewer can only paint the rows it was given.
(define (gutter-marks start end)
  (if (null? *gutter-order*)
      '()
      (let* ((first-line (line-index-at start))
             (last-line (+ first-line (gutter--newlines (core-buffer-slice start end))))
             (all (apply append
                         (map (lambda (name)
                                (let ((provider (get-entry name *gutter-providers*)))
                                  (if provider (gutter--marks-of provider) '())))
                              *gutter-order*))))
        (let loop ((rest all) (out '()))
          (cond ((null? rest) (reverse out))
                ((and (>= (caar rest) first-line) (<= (caar rest) last-line))
                 (loop (cdr rest) (cons (car rest) out)))
                (else (loop (cdr rest) out)))))))

(define (gutter--newlines text)
  (let loop ((at 0) (count 0))
    (let ((next (string-position "\n" text at)))
      (if next (loop (+ next 1) (+ count 1)) count))))
