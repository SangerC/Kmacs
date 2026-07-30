;;; Bulk operations on the lines a selection covers: sort, reverse, deduplicate.
;;;
;;; These act on the LINES the selection touches rather than on the selected
;;; bytes, because "sort these" always means whole lines -- a selection that
;;; starts mid-word still means the line it started in.

(define (bulk--selected-line-range)
  (let* ((range (car (selection-ranges)))
         (start (line-start (car range)))
         (end (line-end (cadr range))))
    (list start end)))

(define (bulk--lines text)
  (let ((limit (string-length text)))
    (let loop ((at 0) (current "") (out '()))
      (cond ((>= at limit) (reverse (cons current out)))
            ((char=? (string-ref text at) #\newline)
             (loop (+ at 1) "" (cons current out)))
            (else (loop (+ at 1)
                        (string-append current (string (string-ref text at)))
                        out))))))

;; Rewrite the covered lines from a transformed list, leaving the selection on
;; the result so the operation can be chained or undone as one thing.
(define (bulk--rewrite transform)
  (let* ((bounds (bulk--selected-line-range))
         (start (car bounds))
         (end (cadr bounds))
         (lines (bulk--lines (core-buffer-slice start end)))
         (result (join (transform lines) "\n")))
    (set-selections (list (list start end)))
    (replace-selections result)
    (set-selections (list (list start (+ start (core-byte-length result)))))
    (length lines)))

;; sort! is not documented as stable, so a copy is sorted rather than the list
;; the caller still holds.
(define (bulk--sorted lines) (sort! (append lines '()) string<?))

(define (bulk--deduplicated lines)
  (let loop ((rest lines) (seen '()) (out '()))
    (cond ((null? rest) (reverse out))
          ((member (car rest) seen) (loop (cdr rest) seen out))
          (else (loop (cdr rest) (cons (car rest) seen) (cons (car rest) out))))))

(define (sort-lines) (bulk--rewrite bulk--sorted))
(define (reverse-lines) (bulk--rewrite reverse))
(define (deduplicate-lines) (bulk--rewrite bulk--deduplicated))

(define-command "sort-lines" (lambda () (sort-lines)) "Sort the selected lines.")
(define-command "reverse-lines" (lambda () (reverse-lines)) "Reverse the selected lines.")
(define-command "deduplicate-lines" (lambda () (deduplicate-lines))
  "Drop repeated lines from the selection, keeping the first of each.")
