;;; Capture a real session's view models, one per keystroke, so the paint
;;; differential runs against frames the editor actually produces rather than
;;; against shapes guessed from the viewer's reader. Every overlay reached here
;;; is reached the way a user reaches it.

(define (emit) (format #t "~a\x1e;" (render-view-window 400)))

(define (press . keys)
  (for-each (lambda (k) (handle-key k) (emit)) keys))


;; Light up every overlay the window view can carry. Registering providers is
;; how the editor itself gets highlights and gutter marks onto the wire, so
;; these frames exercise the same encoders a real session does.
(set-option "line-numbers" #t)
(register-decoration "qa"
  (lambda (start end)
    (list (list start (min end (+ start 4)) "keyword" "keyword")
          (list (min end (+ start 6)) (min end (+ start 11)) "string" "string"))))
(register-gutter-provider "qa"
  (lambda (start end) (list (list 0 "added") (list 2 "modified")
                            (list 3 "deleted"))))

(core-buffer-create "sample"
  "def compute(index):\n    return index * 2\n\nfor i in range(10):\n    print(compute(i))\n")
(core-buffer-switch "sample")
(emit)

;; ordinary editing, in and out of insert
(press "i" "h" "e" "l" "l" "o" "escape")
(press "w" "w" "x" "u" "U")
(press "g" "g" "G")

;; a long line that has to wrap, and a very short buffer
(set-selections (list (list 0 (core-buffer-length))))
(replace-selections (apply string-append (make-list 6 "a rather long stretch of text ")))
(emit)
(press "escape" "g" "g")

;; the overlays, each opened and then dismissed -- the frame where an overlay
;; CLOSES is the one most likely to leave something on screen
(press ":" "escape")
(press "/" "a" "escape")
(press "space" "escape")
(press "space" "b" "escape")

;; multiple selections and a fold
(set-selections (list (list 0 4) (list 10 14) (list 20 24)))
(emit)
(press "escape")

;; back to a small multi-line buffer with syntax and marks
(set-selections (list (list 0 (core-buffer-length))))
(replace-selections "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n")
(emit)
(press "g" "g" "j" "j" "j" "j" "j" "j" "j" "j" "k" "k")

;; wrap toggled under a long line
(set-selections (list (list 0 3)))
(replace-selections (apply string-append (make-list 4 "wrap me please ")))
(emit)
(press "g" "g" "$" "0")

;; and an empty buffer, the degenerate frame
(set-selections (list (list 0 (core-buffer-length))))
(replace-selections "")
(emit)
(press "i" "x" "escape" "d")

;; folds, and a picker opened over a real command list
(set-selections (list (list 0 (core-buffer-length))))
(replace-selections "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n")
(add-fold 4 14)
(emit)
(press "g" "g" "j" "j")
(open-picker-for (or (core-current-client) "batch")
  (list (list "first choice" (lambda () #f))
        (list "second choice" (lambda () #f))
        (list "third choice" (lambda () #f))))
(emit)
(press "j" "j" "escape")
(set-option "wrap" #f)
(emit)
(press "g" "g" "$")
(set-option "line-numbers" #f)
(emit)
