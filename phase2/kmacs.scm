;;; Kmacs's editor image. Native code provides versioned storage and atomic
;;; transactions; selections and editing policy live here.

(define *selections* '((0 0)))

(define (normalize-range range)
  (unless (and (list? range) (= (length range) 2)
               (integer? (car range)) (integer? (cadr range))
               (>= (car range) 0) (>= (cadr range) 0))
    (error 'invalid-selection "a selection must be two non-negative byte offsets"))
  (if (<= (car range) (cadr range))
      range
      (list (cadr range) (car range))))

(define (insert-range range ranges)
  (cond ((null? ranges) (list range))
        ((<= (car range) (caar ranges)) (cons range ranges))
        (else (cons (car ranges) (insert-range range (cdr ranges))))))

(define (sort-ranges ranges)
  (if (null? ranges)
      '()
      (insert-range (normalize-range (car ranges))
                    (sort-ranges (cdr ranges)))))

(define (merge-ranges ranges)
  (if (null? ranges)
      '()
      (let loop ((current (car ranges)) (rest (cdr ranges)) (result '()))
        (cond ((null? rest) (reverse (cons current result)))
              ((<= (caar rest) (cadr current))
               (loop (list (car current) (max (cadr current) (cadar rest)))
                     (cdr rest) result))
              (else (loop (car rest) (cdr rest) (cons current result)))))))

(define (set-selections ranges)
  (unless (and (list? ranges) (not (null? ranges)))
    (error 'invalid-selection "the selection list must not be empty"))
  (set! *selections* (merge-ranges (sort-ranges ranges)))
  *selections*)

(define (selections) *selections*)

(define (repeat value count)
  (if (= count 0) '() (cons value (repeat value (- count 1)))))

(define (all-strings? values)
  (or (null? values)
      (and (string? (car values)) (all-strings? (cdr values)))))

(define (replacement-list replacements)
  (let ((values (if (string? replacements)
                    (repeat replacements (length *selections*))
                    replacements)))
    (unless (and (list? values)
                 (= (length values) (length *selections*))
                 (all-strings? values))
      (error 'invalid-replacements
             "replacements must be one string or one string per selection"))
    values))

(define (selection-edits selections replacements)
  (if (null? selections)
      '()
      (cons (list (caar selections) (cadar selections) (car replacements))
            (selection-edits (cdr selections) (cdr replacements)))))

(define (selections-after-replace selections replacements)
  (let loop ((ranges selections) (values replacements) (delta 0) (result '()))
    (if (null? ranges)
        (reverse result)
        (let* ((range (car ranges))
               (value (car values))
               (start (+ (car range) delta))
               (replacement-length (core-byte-length value))
               (removed (- (cadr range) (car range)))
               (end (+ start replacement-length)))
          (loop (cdr ranges) (cdr values)
                (+ delta (- replacement-length removed))
                (cons (list start end) result))))))

(define (replace-selections replacements . rest)
  (let* ((author (if (null? rest) "interactive" (car rest)))
         (values (replacement-list replacements))
         (ranges *selections*)
         (base (core-buffer-version))
         (new-ranges (selections-after-replace ranges values)))
    (core-apply-transaction author base (selection-edits ranges values))
    (set! *selections* new-ranges)
    *selections*))

(define (replace-selection start end replacement . rest)
  (let ((author (if (null? rest) "interactive" (car rest))))
  (set-selections (list (list start end)))
  (replace-selections replacement author)
  (core-buffer-version)))

(define (undo . rest) (core-undo (if (null? rest) "interactive" (car rest))))
(define (redo . rest) (core-redo (if (null? rest) "interactive" (car rest))))
