;;; Mouse input, split the same way every other display concern is.
;;;
;;; A click arrives as a screen CELL, and turning a cell into a buffer offset
;;; needs the layout: which window was clicked, how wide its gutter is, where
;;; its viewport had scrolled to, and how long lines wrapped. All of that lives
;;; in the viewer, which is the only side that knows how large it is — the
;;; editor deliberately renders a byte slice rather than a screenful. So the
;;; viewer resolves the cell and reports a byte offset, and this module decides
;;; what happens to it.
;;;
;;; That is the same division as recentring: geometry to the viewer, policy to
;;; the editor. What a click DOES is a binding like any other, so it can be
;;; rebound from a user's init file rather than being wired into the terminal
;;; client.

(define *mouse-actions* '())            ; event name -> procedure of one offset

(define (map-mouse event command)
  (unless (and (string? event) (string? command))
    (error 'wrong-type-arg "a mouse binding needs an event and a command name"))
  (set! *mouse-actions* (put-entry event command *mouse-actions*))
  event)

(define (mouse-binding event) (get-entry event *mouse-actions*))

;; Offsets come from the viewer, so they are clamped rather than trusted: a
;; stale frame can name a byte the buffer no longer has.
(define (mouse-offset offset)
  (clamp offset 0 (core-buffer-length)))

(define (handle-mouse event offset)
  (unless (string? event) (error 'wrong-type-arg "a mouse event is a string"))
  (unless (integer? offset) (error 'wrong-type-arg "a mouse offset is an integer"))
  (let ((command (mouse-binding event)))
    (if command
        (execute-command command (mouse-offset offset))
        #f)))

;; Clicking puts the cursor where you clicked, which also means leaving any
;; transient mode: a click during a prompt is a change of mind about the prompt.
(define (mouse-place offset)
  (when (memq (string->symbol (mode)) '(picker picker-filter prompt goto window))
    (set-mode "normal"))
  (clear-goal-column)
  (record-jump)
  (set-selections (list (list offset offset)))
  offset)

;; Dragging extends from wherever the selection was anchored, so press-then-drag
;; selects the range the pointer swept.
(define (mouse-extend offset)
  (let ((anchor (car (car *selections*))))
    (set-raw-selections (list (list anchor offset)))
    offset))

(define-command "mouse-place" (lambda (offset) (mouse-place offset))
  "Put the cursor where the pointer is.")
(define-command "mouse-extend" (lambda (offset) (mouse-extend offset))
  "Extend the selection to the pointer.")

;; The wheel moves the CURSOR rather than the view, because a viewport here
;; follows the cursor and cannot be scrolled away from it: the frame is a slice
;; centred on the cursor, so a view detached from it is not a representable
;; state. Moving by three lines is the usual notch.
(define-option "mouse-wheel-lines" 3
  (lambda (value) (and (integer? value) (> value 0))))

(define (mouse-scroll direction)
  (lambda (offset)
    (clear-goal-column)
    (move-lines (* direction (option "mouse-wheel-lines")))
    (car (car *selections*))))

(define-command "mouse-scroll-up" (mouse-scroll -1) "Move up a wheel notch.")
(define-command "mouse-scroll-down" (mouse-scroll 1) "Move down a wheel notch.")

(map-mouse "press" "mouse-place")
(map-mouse "drag" "mouse-extend")
(map-mouse "wheel-up" "mouse-scroll-up")
(map-mouse "wheel-down" "mouse-scroll-down")
