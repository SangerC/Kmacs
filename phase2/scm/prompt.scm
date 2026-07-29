;;; A prompt: the one interactive primitive for entering TEXT, as the picker is
;;; for choosing among known options. Without it a terminal user can bind a key
;;; to a no-argument command but can never supply an argument — no search
;;; pattern, no file name, no rename target — because `handle-key` dispatches
;;; only nullary commands.
;;;
;;; The mechanism is deliberately the same shape as the picker: state is per
;;; identity, mode is per identity, the viewer paints from the render model,
;;; and the label->action binding is a Scheme closure held here. Text entry
;;; reuses the mode-default key path that insert mode uses, so no new dispatch
;;; rule is introduced.
;;;
;;; The callback runs when the user submits, with the entered text. It is
;;; error-contained: a failing prompt action reports through the message
;;; surface rather than unwinding into the key dispatcher.

(define *prompts* '())                  ; client name -> (label text . callback)

(define (prompt-owner) (or (core-current-client) "batch"))

;; Async producers have no current identity, so the explicit form names the
;; client whose prompt opens, exactly as open-picker-for does.
(define (open-prompt-for client label callback)
  (unless (procedure? callback)
    (error 'wrong-type-arg "a prompt needs a procedure to run on submit"))
  (set! *prompts* (put-entry client (cons (canonical-name label) (cons "" callback))
                             *prompts*))
  (set-mode-for client "prompt")
  label)

(define (open-prompt label callback)
  (open-prompt-for (prompt-owner) label callback))

(define (prompt-state) (get-entry (prompt-owner) *prompts*))

(define (prompt-open?) (if (prompt-state) #t #f))

(define (prompt-label)
  (let ((state (prompt-state))) (if state (car state) "")))

(define (prompt-text)
  (let ((state (prompt-state))) (if state (cadr state) "")))

(define (set-prompt-text text)
  (let ((state (prompt-state)))
    (when state
      (set! *prompts*
            (put-entry (prompt-owner) (cons (car state) (cons text (cddr state)))
                       *prompts*))
      (notify-view-owner (prompt-owner))))
  text)

;; every key the prompt has not bound becomes literal text, so a pattern
;; containing j, n, or escape-adjacent characters types normally
;; Same rule as the buffer: a named key the prompt keymap did not claim must
;; not have its name typed into the prompt.
(define (prompt-insert key)
  (if (typed-key? key)
      (set-prompt-text (string-append (prompt-text) key))
      (prompt-text)))

(define (prompt-backspace)
  (let ((text (prompt-text)))
    (if (string=? text "")
        text
        (set-prompt-text (substring text 0 (- (string-length text) 1))))))

(define (close-prompt)
  (set! *prompts* (remove-key (prompt-owner) *prompts*))
  (set-mode "normal")
  #t)

;; Submit closes the prompt BEFORE running the action, so the action is free to
;; open another prompt or picker without the closing clobbering it.
(define (prompt-submit)
  (let ((state (prompt-state)))
    (if (not state)
        #f
        (let ((text (cadr state)) (callback (cddr state)))
          (close-prompt)
          (catch #t
            (lambda () (callback text))
            (lambda failure
              (message "prompt action error")
              'prompt-error))))))

(define-command "prompt-submit" prompt-submit "Run the prompt action with the entered text.")
(define-command "prompt-cancel" (lambda () (close-prompt)) "Close the prompt without running it.")
(define-command "prompt-backspace" (lambda () (prompt-backspace)) "Delete the last prompt character.")
(define-command "prompt-insert" (lambda (key) (prompt-insert key)) "Append a typed key to the prompt.")

(map-key "prompt" "ret" "prompt-submit")
(map-key "prompt" "escape" "prompt-cancel")
(map-key "prompt" "backspace" "prompt-backspace")
(set-mode-default "prompt" "prompt-insert")
