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

(map-key "extension-leader" "?" "help-keys")
(map-key "extension-leader" "h" "describe-key-prompt")
