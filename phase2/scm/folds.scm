;;; Folding: byte ranges the viewer paints as a marker instead of as text.
;;;
;;; The render model had no concept of a hidden region — the editor emits a
;;; byte slice and the viewer paints all of it — so outline folding, the thing
;;; org mode is FOR, had nowhere to live. This is the smallest addition that
;;; changes that, and it is deliberately dumb: the image stores ranges and
;;; clips them into the render window, and knows nothing about what makes a
;;; range worth folding. Outline structure is org's business, a function body
;;; is a language server's, and neither belongs here.
;;;
;;; A fold is (start end): `start` is the last byte still painted, so the line
;;; containing it stays visible and carries the marker, and every line starting
;;; strictly inside the range is hidden. For an outline that means `start` is
;;; the newline ending the headline and `end` is where the subtree stops, which
;;; is why folding a subtree leaves its heading on screen.
;;;
;;; Folds are held per BUFFER rather than per client. Two viewers on one buffer
;;; showing different text at the same offsets would make every shared
;;; coordinate in the protocol — selections, proposals, diagnostics, mouse
;;; clicks — mean two different things at once. Per-client folding is a real
;;; feature and this is not it; saying so is better than half-doing it.
;;;
;;; They are also STORED, not derived. Offsets go stale when text before them
;;; moves, so the owner re-derives them: `set-folds` replaces the whole list,
;;; and a `buffer-changed` handler recomputing the outline is the intended
;;; pattern. Anything the owner does not re-assert is dropped, which fails
;;; toward "things unfolded" rather than "the viewer hid the wrong lines".

(define *folds* '())                    ; buffer name -> sorted (start end) list

(define (fold--validate ranges)
  (unless (list? ranges) (error 'invalid-fold "folds must be a list"))
  (for-each
    (lambda (range)
      (unless (and (list? range) (= (length range) 2)
                   (integer? (car range)) (integer? (cadr range))
                   (>= (car range) 0) (> (cadr range) (car range)))
        (error 'invalid-fold "a fold must be two increasing byte offsets")))
    ranges)
  ranges)

(define (fold--insert range ranges)
  (cond ((null? ranges) (list range))
        ((< (car range) (caar ranges)) (cons range ranges))
        (else (cons (car ranges) (fold--insert range (cdr ranges))))))

;; Overlapping folds would let one range's marker land inside another's hidden
;; text, so they are merged into the union — the same normalisation selections
;; get, for the same reason.
(define (fold--merge ranges)
  (if (null? ranges) '()
      (let loop ((current (car ranges)) (rest (cdr ranges)) (out '()))
        (cond ((null? rest) (reverse (cons current out)))
              ((<= (caar rest) (cadr current))
               (loop (list (car current) (max (cadr current) (cadar rest)))
                     (cdr rest) out))
              (else (loop (car rest) (cdr rest) (cons current out)))))))

(define (fold--normalize ranges)
  (fold--merge
    (let loop ((rest (fold--validate ranges)) (out '()))
      (if (null? rest) out (loop (cdr rest) (fold--insert (car rest) out))))))

;; Read-time clamping, because a buffer can shrink under a fold that nothing
;; has re-asserted yet: a range past the end would make the viewer hide text
;; that is not there.
(define (buffer-folds)
  (let ((limit (core-buffer-length)))
    (let loop ((rest (or (get-entry (core-buffer-name) *folds*) '())) (out '()))
      (cond ((null? rest) (reverse out))
            ((>= (caar rest) limit) (loop (cdr rest) out))
            (else (loop (cdr rest)
                        (cons (list (caar rest) (min (cadar rest) limit)) out)))))))

(define (set-folds ranges)
  (set! *folds* (put-entry (core-buffer-name) (fold--normalize ranges) *folds*))
  (core-view-changed)
  (buffer-folds))

(define (clear-folds) (set-folds '()))

(define (add-fold start end)
  (set-folds (cons (list start end) (buffer-folds))))

(define (fold-at offset)
  (let loop ((rest (buffer-folds)))
    (cond ((null? rest) #f)
          ((and (>= offset (caar rest)) (< offset (cadar rest))) (car rest))
          (else (loop (cdr rest))))))

;; Whether a byte is HIDDEN, which is not the same as being in a fold: the
;; fold's own start byte is still painted, and so is the line it sits on. An
;; offset on the heading ABOVE a fold is in neither, which is why an outline
;; keeps its own collapsed set rather than asking these two — the heading is
;; what the user's cursor is on, and it is deliberately still visible.
(define (folded? offset)
  (let ((fold (fold-at offset)))
    (and fold (> offset (car fold)) #t)))

(define (unfold-at offset)
  (let ((fold (fold-at offset)))
    (if (not fold)
        #f
        (begin (set-folds (let loop ((rest (buffer-folds)) (out '()))
                            (cond ((null? rest) (reverse out))
                                  ((equal? (car rest) fold) (loop (cdr rest) out))
                                  (else (loop (cdr rest) (cons (car rest) out))))))
               fold))))

;; Folds intersecting a render window, in window-local coordinates. A fold whose
;; head is off the top of the slice is clipped to the slice start, so the lines
;; it hides still vanish even though its marker lands on the first painted row.
(define (window-folds start end)
  (let loop ((rest (buffer-folds)) (out '()))
    (cond ((null? rest) (reverse out))
          ((or (>= (caar rest) end) (<= (cadar rest) start)) (loop (cdr rest) out))
          (else (loop (cdr rest)
                      (cons (list (- (max (caar rest) start) start)
                                  (- (min (cadar rest) end) start))
                            out))))))

(define (fold-json range)
  (string-append "[" (number->string (car range)) ","
                 (number->string (cadr range)) "]"))
