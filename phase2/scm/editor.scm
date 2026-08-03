;;; Live editor substrate: commands, hooks, options, registers, and keymaps.
;;; All registries are ordinary Scheme data and all dispatch is late-bound.

(define *commands* '())
(define *hooks* '())
(define *options* '())
(define *registers* '())                ; address -> ((type . value) ...)
(define *keymaps* '())
(define *client-modes* '())
(define *message-sequence* 0)
(define *message-log* '())              ; newest first: (sequence owner-or-#f text)
(define *message-cutoffs* '())          ; client/batch -> last cleared sequence
(define *clients* '())
(define *client-profiles* '())

(define (notify-all-views)
  (unless (core-all-views-changed) (core-view-changed)))

(define (notify-view-owner owner)
  (if (and owner (not (string=? owner "batch")))
      (core-client-view-changed owner)
      (notify-all-views)))

(define (message-for owner text)
  (set! *message-sequence* (+ *message-sequence* 1))
  (set! *message-log* (cons (list *message-sequence* owner text) *message-log*))
  (notify-view-owner owner)
  text)

(define (message text) (message-for (core-current-client) text))

(define (messages)
  (let* ((owner (or (core-current-client) "batch"))
         (cutoff (or (get-entry owner *message-cutoffs*) 0)))
    (let loop ((entries (reverse *message-log*)) (result '()))
      (if (null? entries) (reverse result)
          (let ((entry (car entries)))
            (loop (cdr entries)
                  (if (and (> (car entry) cutoff)
                           (or (not (cadr entry)) (equal? owner (cadr entry))))
                      (cons (caddr entry) result) result)))))))

(define (clear-messages)
  (let ((owner (or (core-current-client) "batch")))
    (set! *message-cutoffs*
          (put-entry owner *message-sequence* *message-cutoffs*)))
  '())

(define (clients) (reverse *clients*))

(define (client-name-available? name)
  (if (member name *clients*) #f #t))

(define (client-connected name profile)
  (set! *clients* (cons name (remove-value name *clients*)))
  (set! *client-profiles* (put-entry name profile *client-profiles*))
  (set! *client-modes* (put-entry name "normal" *client-modes*))
  (run-hook "client-connected" name profile)
  (notify-all-views)
  name)

(define (client-disconnected name)
  (set! *clients* (remove-value name *clients*))
  (set! *client-profiles* (remove-key name *client-profiles*))
  (set! *client-modes* (remove-key name *client-modes*))
  (run-hook "client-disconnected" name)
  (notify-all-views)
  name)

(define (client-profile name)
  (get-entry name *client-profiles*))

(define (session-evaluate expression)
  (catch #t
    (lambda () (list #t (eval-string expression)))
    (lambda error (list #f error))))

(define (define-command name procedure . rest)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "command implementation must be a procedure"))
  (let ((key (canonical-name name))
        (documentation (if (null? rest) "" (car rest))))
    (set! *commands* (put-entry key (list procedure documentation) *commands*))
    key))

(define (command? name)
  (if (get-entry (canonical-name name) *commands*) #t #f))

(define (command-documentation name)
  (let ((entry (get-entry (canonical-name name) *commands*)))
    (if entry (cadr entry) #f)))

(define (command-names) (map car *commands*))

(define (execute-command name . arguments)
  (let* ((key (canonical-name name))
         (entry (get-entry key *commands*)))
    (unless entry (error 'unknown-command (string-append "unknown command: " key)))
    (apply (car entry) arguments)))

;; Hooks are DECLARED, so attaching to one that does not exist is an error
;; rather than silence. An extension that registered a plausible-sounding hook
;; used to be accepted and then simply never called, which is the worst way for
;; an extension point to fail: nothing to debug, and no reason to suspect the
;; editor rather than your own code.
(define *hook-names* '())

(define (define-hook name documentation)
  (unless (and (string? name) (string? documentation))
    (error 'wrong-type-arg "a hook needs a name and documentation"))
  (let ((key (canonical-name name)))
    (set! *hook-names* (put-entry key documentation *hook-names*))
    key))

(define (hook-names) (reverse (map car *hook-names*)))

(define (hook-documentation name)
  (let ((entry (get-entry (canonical-name name) *hook-names*)))
    (unless entry (error 'unknown-hook "no such hook"))
    entry))

(define (add-hook event procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "hook must be a procedure"))
  (let* ((key (canonical-name event))
         (current (or (get-entry key *hooks*) '())))
    (unless (get-entry key *hook-names*)
      (error 'unknown-hook
             (string-append "no such hook: " key
                            " -- known hooks are " (join (hook-names) " "))))
    (set! *hooks* (put-entry key (append current (list procedure)) *hooks*))
    key))

;; The hooks the image itself runs. Buffer lifecycle is what an extension most
;; often wants and had nowhere to attach to: formatting on save, per-project
;; setup on open, and reacting to edits were all unreachable.
(define-hook "client-connected" "A client has connected. Receives the client name.")
(define-hook "client-disconnected" "A client has gone. Receives the client name.")
(define-hook "job-output" "A subprocess produced output. Receives the job id and the line.")
(define-hook "mode-set" "A client changed mode. Receives the client, old mode, new mode.")
(define-hook "option-set" "An option changed. Receives the key, old value, new value.")
(define-hook "request-complete" "A client request finished.")
(define-hook "buffer-opened" "A file was read into a buffer. Receives the buffer name and path.")
(define-hook "buffer-saving"
  "A buffer is about to be written. Receives the buffer name and path; a handler may still change the text.")
(define-hook "buffer-saved" "A buffer was written to disk. Receives the buffer name and path.")
(define-hook "buffer-changed" "A buffer's text changed. Receives the buffer name and new version.")
(define-hook "before-quit"
  "The session is about to stop. Any handler returning #f cancels the quit.")

(define (run-hook event . arguments)
  (let loop ((handlers (or (get-entry (canonical-name event) *hooks*) '()))
             (results '()))
    (if (null? handlers)
        (reverse results)
        (let ((result (catch #t
                        (lambda () (apply (car handlers) arguments))
                        (lambda error
                          (message (string-append "hook error: " (canonical-name event)))
                          'hook-error))))
          (loop (cdr handlers) (cons result results))))))

(define (define-option name default . rest)
  (let ((validator (if (null? rest) (lambda (value) #t) (car rest))))
  (unless (procedure? validator)
    (error 'wrong-type-arg "option validator must be a procedure"))
  (let ((key (canonical-name name)))
    (set! *options* (put-entry key (list default validator) *options*))
    key)))

(define (option name)
  (let ((entry (get-entry (canonical-name name) *options*)))
    (if entry (car entry) (error 'unknown-option "unknown option"))))

(define (set-option name value)
  (let* ((key (canonical-name name))
         (entry (get-entry key *options*)))
    (unless entry (error 'unknown-option "unknown option"))
    (unless ((cadr entry) value) (error 'invalid-option "option value rejected"))
    (let ((old (car entry)))
      (set! *options* (put-entry key (list value (cadr entry)) *options*))
      (run-hook "option-set" key old value)
      value)))

(define (set-register-lane name type value)
  (let* ((key (canonical-name name))
         (lane (canonical-name type))
         (lanes (or (get-entry key *registers*) '())))
    (set! *registers* (put-entry key (put-entry lane value lanes) *registers*))
    value))

(define (register-lane name type)
  (let ((lanes (get-entry (canonical-name name) *registers*)))
    (and lanes (get-entry (canonical-name type) lanes))))

(define (register-typed-entries . rest)
  (let ((filter (if (null? rest) #f (canonical-name (car rest)))))
    (let addresses ((remaining (reverse *registers*)) (result '()))
      (if (null? remaining) (reverse result)
          (let lanes ((address (caar remaining))
                      (remaining-lanes (reverse (cdar remaining)))
                      (out result))
            (if (null? remaining-lanes)
                (addresses (cdr remaining) out)
                (let ((type (caar remaining-lanes)))
                  (lanes address (cdr remaining-lanes)
                         (if (or (not filter) (string=? filter type))
                             (cons (list address type (cdar remaining-lanes)) out)
                             out)))))))))

(define (set-register name values)
  (let ((items (if (string? values) (list values) values)))
    (unless (and (list? items) (all? string? items))
      (error 'wrong-type-arg "register value must be a string list"))
    (set-register-lane name "copy" items)))

(define (register name)
  (or (register-lane name "copy") '()))

(define (mode-context-key) (or (core-current-client) "batch"))

(define (mode-for client)
  (or (get-entry client *client-modes*) "normal"))

(define (mode) (mode-for (mode-context-key)))

(define (set-mode-for client value)
  (let ((old (mode-for client)) (next (canonical-name value)))
    (set! *client-modes* (put-entry client next *client-modes*))
    (run-hook "mode-set" old next)
    (notify-view-owner client)
    next))

(define (set-mode value)
  (set-mode-for (mode-context-key) value))

(define (map-key mode key command)
  (let* ((mode-name (canonical-name mode))
         (bindings (or (get-entry mode-name *keymaps*) '())))
    (set! *keymaps*
          (put-entry mode-name
                     (put-entry key (canonical-name command) bindings)
                     *keymaps*))
    command))

(define (key-binding mode key)
  (get-entry key (or (get-entry (canonical-name mode) *keymaps*) '())))

;; A mode may nominate a command to receive any key it has not bound, which is
;; how insert mode consumes typed text. Registering this rather than hardcoding
;; one mode lets a new text-entry mode (the prompt) reuse the same path.
(define *mode-defaults* '())

(define (set-mode-default mode command)
  (let ((key (canonical-name mode)))
    (set! *mode-defaults* (put-entry key (canonical-name command) *mode-defaults*))
    key))

(define (mode-default mode) (get-entry (canonical-name mode) *mode-defaults*))

;; A procedure called with every dispatched key, or #f. This is the hook macro
;; recording hangs off; it is a bare variable rather than a hook list because
;; key dispatch is the hot path and the common case must cost one test.
(define *key-observer* #f)

(define (set-key-observer procedure) (set! *key-observer* procedure))

;; Keys that are not characters need names, because a keymap can only bind what
;; it can spell. Without this vocabulary the only nameable special key was
;; "escape", hardcoded in the viewer, so Enter and Backspace arrived as the raw
;; bytes 13 and 127 and the default insert action wrote them into the buffer --
;; Enter put a CARRIAGE RETURN in the file instead of a newline. Arrow keys had
;; no representation at all.
(define *key-names*
  '("escape" "ret" "tab" "backspace" "delete"
    "up" "down" "left" "right" "home" "end" "pageup" "pagedown"))

(define (key-name? key) (and (member key *key-names*) #t))

;; Control bytes are normalised to those names before dispatch, so a caller
;; sending the raw byte and a viewer sending the name reach the same binding.
;; Terminals send CR for Enter and DEL for Backspace; both spellings of each
;; are folded together. Other control bytes are left alone -- ctrl-w and
;; ctrl-l are distinct keys, not named ones -- except that ctrl-i IS tab and
;; ctrl-m IS return, which is why those two collide here and not by accident.
(define (normalize-key key)
  (if (= (core-byte-length key) 1)
      (let ((code (char->integer (string-ref key 0))))
        (cond ((= code 27) "escape")
              ((or (= code 13) (= code 10)) "ret")
              ((= code 9) "tab")
              ((or (= code 127) (= code 8)) "backspace")
              (else key)))
      key))

;; Whether we are inside key dispatch, as a DEPTH rather than a flag: a macro
;; replaying keys calls handle-key from inside handle-key, and a flag cleared on
;; the inner return would report the outer one as no longer a keystroke. The
;; permission broker reads this to tell a person at a keyboard from a program
;; naming a procedure — see permissions.scm.
(define *key-dispatch-depth* 0)

(define (handle-key raw-key)
  (dynamic-wind
    (lambda () (set! *key-dispatch-depth* (+ *key-dispatch-depth* 1)))
    (lambda ()
      (let ((key (normalize-key raw-key)))
        (when *key-observer* (*key-observer* key))
        (let* ((current-mode (mode))
               (command (key-binding current-mode key)))
          (cond (command (execute-command command))
                ((mode-default current-mode)
                 => (lambda (fallback) (execute-command fallback key)))
                (else (message (string-append "unbound key: " key)))))))
    (lambda () (set! *key-dispatch-depth* (- *key-dispatch-depth* 1)))))
