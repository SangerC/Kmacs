;;; Small, pure helpers shared by the editor image.

(define (remove-key key entries)
  (cond ((null? entries) '())
        ((equal? key (caar entries)) (remove-key key (cdr entries)))
        (else (cons (car entries) (remove-key key (cdr entries))))))

(define (put-entry key value entries)
  (cons (cons key value) (remove-key key entries)))

(define (get-entry key entries)
  (let ((entry (assoc key entries)))
    (and entry (cdr entry))))

(define (canonical-name value)
  (cond ((string? value) value)
        ((symbol? value) (symbol->string value))
        (else (error 'wrong-type-arg "name must be a string or symbol"))))

(define (all? predicate values)
  (or (null? values)
      (and (predicate (car values)) (all? predicate (cdr values)))))

(define (repeat value count)
  (if (= count 0) '() (cons value (repeat value (- count 1)))))

(define (remove-value value values)
  (cond ((null? values) '())
        ((equal? value (car values)) (remove-value value (cdr values)))
        (else (cons (car values) (remove-value value (cdr values))))))

;; Wrapping text for `sh -c`, which is one rule: single-quote it, and every
;; apostrophe inside becomes '\'' -- close, escaped quote, reopen.
;;
;; The obvious way to write that is a fold building the answer with
;; string-append per character, and three modules had written it that way
;; independently. It is QUADRATIC: each append copies everything accumulated so
;; far, so quoting 32 KB took 4.4 seconds while 8 KB took 50 milliseconds. That
;; is not a pathological size here -- `pipe` quotes the SELECTION, which can be
;; the whole buffer, and the magit surface quotes a whole patch. So the pieces
;; are collected and joined once, and only at an apostrophe is a piece cut.
(define *shell-quoted-apostrophe* (list->string (list #\' #\\ #\' #\')))

(define (shell-quote text)
  (let ((limit (string-length text)))
    (let loop ((at 0) (start 0) (pieces (list "'")))
      (cond ((= at limit)
             (join (reverse (cons "'" (cons (substring text start at) pieces))) ""))
            ((char=? (string-ref text at) #\')
             (loop (+ at 1) (+ at 1)
                   (cons *shell-quoted-apostrophe*
                         (cons (substring text start at) pieces))))
            (else (loop (+ at 1) start pieces))))))
