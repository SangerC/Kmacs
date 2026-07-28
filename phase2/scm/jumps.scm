;;; The jump list: go back to where you were.
;;;
;;; Three different things can now move you a long way — a grep result, a
;;; definition, a fuzzy-found file — and none of them left a way home. This is
;;; that way home, with browser semantics: going back from a position records
;;; it so you can go forward again, and jumping somewhere new discards the
;;; forward history.
;;;
;;; The design decision worth stating is WHAT COUNTS as a jump. Ordinary motion
;;; must not fill the list or going back becomes going back one character, so
;;; nothing here hooks the movement layer. Instead the small number of
;;; long-distance entry points call `record-jump` themselves, which makes "these
;;; are the motions you can undo" an explicit, readable list rather than an
;;; emergent property.
;;;
;;; Recording happens when the jump is REQUESTED, not when the cursor finally
;;; moves. That matters because some jumps resolve asynchronously — a definition
;;; arrives from a language server with no current client — and the position
;;; being left is only unambiguous in the requesting client's own turn.

(define *jumps* '())                    ; client -> (entries index)

(define-option "jump-list-limit" 100
  (lambda (value) (and (integer? value) (> value 0))))

(define (jump-owner) (or (core-current-client) "batch"))

(define (jump-state)
  (or (get-entry (jump-owner) *jumps*) (list '() 0)))

(define (put-jump-state entries index)
  (set! *jumps* (put-entry (jump-owner) (list entries index) *jumps*)))

(define (current-location)
  (list (core-buffer-name) (car (car (selection-ranges)))))

(define (jump-entries) (car (jump-state)))
(define (jump-index) (cadr (jump-state)))

(define (take-first items count)
  (if (or (<= count 0) (null? items))
      '()
      (cons (car items) (take-first (cdr items) (- count 1)))))

;; keep the newest entries when the list outgrows its limit
(define (trim-jump-entries entries)
  (let* ((limit (option "jump-list-limit"))
         (excess (- (length entries) limit)))
    (if (<= excess 0) entries (list-tail entries excess))))

(define (same-location? a b)
  (and (string=? (car a) (car b)) (= (cadr a) (cadr b))))

;; Record where we are as a place to come back to. Any forward history is
;; discarded, exactly as following a new link does in a browser.
(define (record-jump)
  (let* ((entries (jump-entries))
         (kept (take-first entries (jump-index)))
         (here (current-location)))
    (if (and (pair? kept) (same-location? here (list-ref kept (- (length kept) 1))))
        here                            ; do not stack duplicates of one spot
        (let ((appended (trim-jump-entries (append kept (list here)))))
          (put-jump-state appended (length appended))
          here))))

;; A recorded buffer can be gone, and a recorded offset can be past the end of
;; a buffer that shrank, so both are checked rather than assumed.
(define (restore-jump-location location)
  (let ((name (car location)) (offset (cadr location)))
    (if (not (member name (core-buffer-names)))
        (begin (message (string-append "buffer is gone: " name)) #f)
        (begin
          (switch-buffer name)
          (let ((at (min offset (core-byte-length (core-buffer-text)))))
            (set-selections (list (list at at))))
          name))))

(define (jump-back)
  (let* ((entries (jump-entries))
         (index (jump-index))
         (count (length entries)))
    (cond
      ((= count 0) (message "no jump to go back to") #f)
      ;; at a live position: remember it first so forward can return here
      ((>= index count)
       (let ((appended (append entries (list (current-location)))))
         (put-jump-state appended (- count 1))
         (restore-jump-location (list-ref appended (- count 1)))))
      ((> index 0)
       (put-jump-state entries (- index 1))
       (restore-jump-location (list-ref entries (- index 1))))
      (else (message "no earlier jump") #f))))

(define (jump-forward)
  (let* ((entries (jump-entries))
         (index (jump-index))
         (count (length entries)))
    (if (< index (- count 1))
        (begin
          (put-jump-state entries (+ index 1))
          (restore-jump-location (list-ref entries (+ index 1))))
        (begin (message "no later jump") #f))))

;; the recorded places, oldest first, for a picker or for inspection
(define (jump-list)
  (map (lambda (entry)
         (list (car entry) (cadr entry)))
       (jump-entries)))

(define (jump-picker)
  (let ((client (or (core-current-client) "batch"))
        (entries (jump-entries)))
    (if (null? entries)
        (begin (message "the jump list is empty") 0)
        (begin
          (open-fuzzy-picker-for client
            (map (lambda (entry)
                   (list (string-append (car entry) ":" (number->string (cadr entry)))
                         (lambda () (restore-jump-location entry))))
                 (reverse entries)))       ; most recent first
          (length entries)))))

(define-command "jump-back" (lambda () (jump-back)) "Go back to the previous jump location.")
(define-command "jump-forward" (lambda () (jump-forward)) "Go forward to the next jump location.")
(define-command "jump-picker" (lambda () (set-mode "normal") (jump-picker))
  "Choose a place from the jump list.")

;; ctrl-o and ctrl-i, as in vi; both are free in normal mode, and tab is only
;; bound in insert mode where it drives completion
(map-key "normal" "\x0f;" "jump-back")
(map-key "normal" "\x09;" "jump-forward")
(map-key "extension-leader" "o" "jump-picker")

;; a departed client's history is transient state nothing will read again
(add-hook "client-disconnected"
  (lambda (client)
    (set! *jumps* (remove-key client *jumps*))))
