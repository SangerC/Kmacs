;;; Refining selections with regular expressions. The selection list is the
;;; editor's working set, so the operations that MANIPULATE that list — split
;;; one selection into many, and filter which ones survive — are what make
;;; multiple cursors a way of working rather than a novelty.
;;;
;;; All three are pure selection policy: they produce a new selection list from
;;; the old one and the buffer text, commit no transaction, and therefore
;;; compose with every operator that follows them.

;; the sub-ranges of [start end) separated by matches of `pattern`; empty
;; pieces are dropped, so "a,,b" split on "," yields two selections, not three
(define (split-range-by-pattern text pattern start end)
  (let ((separators (let loop ((all (regex-matches pattern (substring text start end)))
                               (out '()))
                      (if (null? all)
                          (reverse out)
                          (loop (cdr all)
                                (cons (list (+ start (caar all)) (+ start (cadar all)))
                                      out))))))
    (let loop ((at start) (rest separators) (pieces '()))
      (if (null? rest)
          (reverse (if (> end at) (cons (list at end) pieces) pieces))
          (let ((separator (car rest)))
            (loop (cadr separator) (cdr rest)
                  (if (> (car separator) at)
                      (cons (list at (car separator)) pieces)
                      pieces)))))))

;; Kakoune's `S`: split every selection on a separator pattern. A separator
;; that never matches leaves its selection whole rather than dropping it.
(define (split-selections pattern)
  (let ((text (core-buffer-text)))
    (let loop ((ranges (selection-ranges)) (out '()))
      (if (null? ranges)
          (if (null? out)
              (begin (message "nothing to split") #f)
              (set-raw-selections (reverse out)))
          (loop (cdr ranges)
                (let inner ((pieces (split-range-by-pattern
                                      text pattern (caar ranges) (cadar ranges)))
                            (acc out))
                  (if (null? pieces) acc (inner (cdr pieces) (cons (car pieces) acc)))))))))

(define (selection-matches-pattern? text pattern range)
  (pair? (regex-matches pattern (substring text (car range) (cadr range)))))

;; Kakoune's `K` and its inverse: narrow the working set to the selections that
;; do (or do not) contain a match. Refusing to leave zero selections keeps the
;; editor in a valid state — an empty selection list is not representable.
(define (filter-selections pattern keep?)
  (let* ((text (core-buffer-text))
         (kept (let loop ((ranges (selection-ranges)) (out '()))
                 (cond ((null? ranges) (reverse out))
                       ((eq? keep? (selection-matches-pattern? text pattern (car ranges)))
                        (loop (cdr ranges) (cons (car ranges) out)))
                       (else (loop (cdr ranges) out))))))
    (if (null? kept)
        (begin (message (string-append "no selection would remain: " pattern)) #f)
        (set-raw-selections kept))))

(define (keep-selections pattern) (filter-selections pattern #t))
(define (remove-selections pattern) (filter-selections pattern #f))

(define-command "split-selections" (lambda (pattern) (split-selections pattern))
  "Split every selection on a separator pattern.")
(define-command "keep-selections" (lambda (pattern) (keep-selections pattern))
  "Keep only the selections containing a match.")
(define-command "remove-selections" (lambda (pattern) (remove-selections pattern))
  "Drop the selections containing a match.")

(define-command "split-selections-prompt"
  (lambda ()
    (open-prompt "split"
      (lambda (pattern) (unless (string=? pattern "") (split-selections pattern)))))
  "Prompt for a separator and split the selections on it.")

(define-command "keep-selections-prompt"
  (lambda ()
    (open-prompt "keep"
      (lambda (pattern) (unless (string=? pattern "") (keep-selections pattern)))))
  "Prompt for a pattern and keep the selections matching it.")

(define-command "remove-selections-prompt"
  (lambda ()
    (open-prompt "remove"
      (lambda (pattern) (unless (string=? pattern "") (remove-selections pattern)))))
  "Prompt for a pattern and drop the selections matching it.")

;; `S` splits. Keep/remove live under the extension leader rather than on `K`,
;; which normal mode already uses to extend a selection upward.
(map-key "normal" "S" "split-selections-prompt")
(map-key "extension-leader" "k" "keep-selections-prompt")
(map-key "extension-leader" "K" "remove-selections-prompt")
