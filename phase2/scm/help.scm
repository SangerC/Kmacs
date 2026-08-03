;;; Discoverability. The command registry and the keymaps are ordinary Scheme
;;; data, so "what does this key do" is a query rather than documentation that
;;; can drift: everything here is derived from the live tables, which means an
;;; extension's or a user init file's bindings show up without registering
;;; anything.
;;;
;;; This is read authority and signed, so an agent can introspect the editor's
;;; own surface the same way a human browses it — the API projection already
;;; describes the callable procedures, and this describes the key dispatch.

;; control characters have no useful printed form, so give them names
(define (key-label key)
  (cond ((string=? key " ") "<space>")
        ((string=? key "\r") "<ret>")
        ((string=? key "\n") "<lf>")
        ((string=? key "\t") "<tab>")
        ((string=? key (string (integer->char 127))) "<del>")
        ((string=? key (string (integer->char 8))) "<backspace>")
        ((and (= (string-length key) 1)
              (< (char->integer (string-ref key 0)) 32))
         (string-append "<ctrl-"
                        (string (integer->char (+ 96 (char->integer (string-ref key 0)))))
                        ">"))
        (else key)))

(define (key-label<? a b) (string<? (key-label (car a)) (key-label (car b))))

;; (key command documentation) for one mode, ordered by displayed key
(define (key-bindings mode)
  (let ((bindings (or (get-entry (canonical-name mode) *keymaps*) '())))
    (map (lambda (binding)
           (list (car binding) (cdr binding)
                 (or (command-documentation (cdr binding)) "")))
         (sort! (copy bindings) key-label<?))))

;; every binding in every mode, so a whole-editor listing needs no mode argument
(define (all-key-bindings)
  (let loop ((modes (sort! (map car *keymaps*) string<?)) (out '()))
    (if (null? modes)
        (reverse out)
        (loop (cdr modes)
              (let inner ((bindings (key-bindings (car modes))) (acc out))
                (if (null? bindings)
                    acc
                    (inner (cdr bindings)
                           (cons (cons (car modes) (car bindings)) acc))))))))

;; what a key does in the requesting client's current mode, or #f
(define (describe-key key)
  (let ((command (key-binding (mode) key)))
    (and command
         (list command (or (command-documentation command) "")))))

;; ASCII only: labels are painted straight into a terminal row, and a byte
;; string carrying a multibyte dash just makes the listing harder to read
(define (binding-label binding)
  (string-append (key-label (car binding)) "  " (cadr binding)
                 (if (string=? (caddr binding) "")
                     ""
                     (string-append "  - " (caddr binding)))))

;; Browse the current mode's bindings and run one. The picker is opened for the
;; requesting client, and the mode is captured BEFORE opening because opening a
;; picker changes that client's mode.
(define (help-keys)
  (let* ((client (or (core-current-client) "batch"))
         (current (mode))
         (bindings (key-bindings current)))
    (if (null? bindings)
        (begin (message (string-append "no bindings in mode: " current)) 0)
        (begin
          (open-picker-for client
            (map (lambda (binding)
                   (list (binding-label binding)
                         (lambda () (execute-command (cadr binding)))))
                 bindings))
          (length bindings)))))

;; Reached through the extension leader, so the leader mode is already active
;; when these run; leave it first or they would describe the leader's own
;; bindings rather than the ones the user was just using.
(define-command "help-keys" (lambda () (set-mode "normal") (help-keys))
  "Browse the current mode's key bindings and run one.")

(define-command "describe-key-prompt"
  (lambda ()
    (set-mode "normal")
    (let ((current (mode)))
      (open-prompt "describe key"
        (lambda (key)
          (unless (string=? key "")
            (let ((command (key-binding current key)))
              (message
                (if command
                    (string-append (key-label key) " -> " command
                                   (let ((documentation (command-documentation command)))
                                     (if (and documentation (not (string=? documentation "")))
                                         (string-append ": " documentation) "")))
                    (string-append (key-label key) " is unbound in " current)))))))))
  "Prompt for a key and report what it does.")

;; --- which-key ----------------------------------------------------------------
;; A prefix you have to remember is a prefix you do not use. Doom's which-key is
;; the single largest reason its leader is usable at all, and it costs almost
;; nothing here: the keymaps are ordinary data and `key-bindings` already reads
;; them, so the hint is a query answered on the frame the mode changes.
;;
;; There is no DELAY, which is a deliberate difference. Emacs waits half a
;; second because the popup is also shown for prefixes you know by heart and it
;; would flicker; here it is shown only for modes that are explicitly hint
;; modes, which are exactly the ones you are stuck in and want the list for.
;; A delay would also want a timer in an event loop that has none, and adding
;; one to avoid an answer arriving too fast is a poor trade.

(define-option "which-key" #t boolean?)

(define *hint-modes* '())

(define (add-hint-mode name)
  (let ((key (canonical-name name)))
    (unless (member key *hint-modes*)
      (set! *hint-modes* (append *hint-modes* (list key))))
    key))

(define (hint-modes) *hint-modes*)

(define (hint-mode? name) (and (member (canonical-name name) *hint-modes*) #t))

;; (key command) for the mode the requesting client is in, or '() when it is not
;; a hint mode. The documentation is left out on purpose: a leader has twenty
;; bindings and the screen has room for the keys, not the prose. `space ?`
;; is still there for the prose.
(define (key-hints)
  (if (and (option "which-key") (hint-mode? (mode)))
      (map (lambda (binding) (list (key-label (car binding)) (cadr binding)))
           (key-bindings (mode)))
      '()))

;; The stock prefixes. A plugin defining its own leader adds one line, which is
;; the same shape as registering anything else here.
(for-each add-hint-mode
          '("extension-leader" "mark-register" "macro-register" "goto" "window"))

(map-key "extension-leader" "?" "help-keys")
(map-key "extension-leader" "h" "describe-key-prompt")
