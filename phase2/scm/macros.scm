;;; Keyboard macros: record a sequence of keys and replay it.
;;;
;;; What is recorded is the KEY STREAM, not a list of commands. That sounds
;;; like the less structured choice for a Scheme editor, but it is the more
;;; faithful one: keys are what `handle-key` dispatches, so a recording
;;; captures mode changes, text typed in insert mode, and characters entered
;;; into a prompt or a picker filter — none of which are commands. Replaying
;;; feeds the same keys back through the same dispatcher, so a macro can do
;;; exactly what a person could and nothing more.
;;;
;;; A macro is stored in an ordinary register, because a register already holds
;;; a list of strings and a key sequence is exactly that. Macros therefore
;;; inherit the register picker, the typed register lanes, and cross-session
;;; sharing without anything macro-specific.
;;;
;;; Recording is per identity: two clients can record different macros at once
;;; without seeing each other's keys.

(define *macro-recording* '())          ; client -> (register . reversed keys)
(define *macro-replaying* '())          ; client -> #t while replaying

(define (macro-owner) (or (core-current-client) "batch"))

(define (macro-recording?) (if (get-entry (macro-owner) *macro-recording*) #t #f))

(define (macro-recording-register)
  (let ((state (get-entry (macro-owner) *macro-recording*)))
    (and state (car state))))

;; Called for every dispatched key while any client is recording. Replayed keys
;; are not re-recorded, or replaying inside a recording would duplicate them.
(define (observe-macro-key key)
  (let ((state (get-entry (macro-owner) *macro-recording*)))
    (when (and state (not (get-entry (macro-owner) *macro-replaying*)))
      (set! *macro-recording*
            (put-entry (macro-owner) (cons (car state) (cons key (cdr state)))
                       *macro-recording*)))))

;; The observer stays installed only while someone is recording, so the hot
;; path costs one test when no macro is being captured.
(define (refresh-key-observer)
  (set-key-observer (if (pair? *macro-recording*) observe-macro-key #f)))

(define (start-macro-recording name)
  (let ((register-name (canonical-name name)))
    (set! *macro-recording*
          (put-entry (macro-owner) (cons register-name '()) *macro-recording*))
    (refresh-key-observer)
    (message (string-append "recording macro @" register-name))
    register-name))

;; The key that stops recording is dispatched before this runs, so it is the
;; last thing captured; drop it or every macro would end by stopping itself.
(define (stop-macro-recording)
  (let ((state (get-entry (macro-owner) *macro-recording*)))
    (if (not state)
        #f
        (let* ((register-name (car state))
               (captured (reverse (cdr state)))
               (keys (if (pair? captured)
                         (take-first captured (- (length captured) 1))
                         '())))
          (set! *macro-recording* (remove-key (macro-owner) *macro-recording*))
          (refresh-key-observer)
          (set-register register-name keys)
          (message (string-append "recorded " (number->string (length keys))
                                  " keys into @" register-name))
          register-name))))

(define (toggle-macro-recording name)
  (if (macro-recording?) (stop-macro-recording) (start-macro-recording name)))

(define (macro-keys name) (register (canonical-name name)))

;; Replay is ordinary dispatch, so a macro that fails mid-way leaves the edits
;; it already made — exactly as if the keys had been typed. Errors are
;; contained so a bad macro cannot unwind into the key handler.
(define (replay-macro name . rest)
  (let* ((count (if (null? rest) 1 (car rest)))
         (keys (macro-keys name)))
    (cond
      ((null? keys) (message (string-append "no macro in @" (canonical-name name))) 0)
      ((not (and (integer? count) (> count 0)))
       (error 'invalid-count "a repeat count must be a positive integer"))
      (else
       (set! *macro-replaying* (put-entry (macro-owner) #t *macro-replaying*))
       (let ((outcome
               (catch #t
                 (lambda ()
                   (let repeat ((remaining count))
                     (when (> remaining 0)
                       (for-each handle-key keys)
                       (repeat (- remaining 1))))
                   count)
                 (lambda failure
                   (message "macro replay error")
                   'macro-error))))
         (set! *macro-replaying* (remove-key (macro-owner) *macro-replaying*))
         outcome)))))

;; --- key-driven surface -----------------------------------------------------
;; `q` starts recording and reads a register name; `q` again stops. `@` replays.
(define-command "macro-record-prefix"
  (lambda ()
    (if (macro-recording?)
        (stop-macro-recording)
        (set-mode "macro-register")))
  "Start recording a macro, or stop the one in progress.")

(define-command "macro-record-cancel" (lambda () (set-mode "normal"))
  "Leave the macro register prompt.")

(define-command "macro-replay-prefix" (lambda () (set-mode "macro-replay"))
  "Replay a macro from a register.")

(define (macro-register-names)
  (list "a" "b" "c" "d" "e" "f" "g" "h" "i" "j" "k" "l" "m"
        "n" "o" "p" "q" "r" "s" "t" "u" "v" "w" "x" "y" "z"))

;; one command per register letter keeps dispatch a plain keymap lookup
(for-each
  (lambda (name)
    (define-command (string-append "macro-record-into-" name)
      (lambda () (set-mode "normal") (start-macro-recording name))
      (string-append "Record a macro into register " name "."))
    (define-command (string-append "macro-replay-from-" name)
      (lambda () (set-mode "normal") (replay-macro name))
      (string-append "Replay the macro in register " name "."))
    (map-key "macro-register" name (string-append "macro-record-into-" name))
    (map-key "macro-replay" name (string-append "macro-replay-from-" name)))
  (macro-register-names))

(map-key "normal" "q" "macro-record-prefix")
(map-key "normal" "@" "macro-replay-prefix")
(map-key "macro-register" "escape" "macro-record-cancel")
(map-key "macro-replay" "escape" "macro-record-cancel")

;; a departed client cannot finish a recording, and its half-captured keys are
;; of no use to anyone
(add-hook "client-disconnected"
  (lambda (client)
    (set! *macro-recording* (remove-key client *macro-recording*))
    (set! *macro-replaying* (remove-key client *macro-replaying*))
    (refresh-key-observer)))
