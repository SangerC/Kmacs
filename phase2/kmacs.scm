;;; The first piece of the editor image: policy over native mechanisms.

(define (replace-selection start end replacement)
  (unless (and (integer? start) (integer? end) (string? replacement))
    (error 'wrong-type-arg "replace-selection expects two byte offsets and a string"))
  (core-replace start end replacement))

