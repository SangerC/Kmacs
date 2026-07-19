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
