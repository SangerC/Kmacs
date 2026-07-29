;;; The system clipboard, as a pipe rather than a feature.
;;;
;;; Kakoune's answer to the clipboard is that there isn't one: you pipe a
;;; selection to `xclip` and read it back with `!`. That is exactly right for
;;; this editor's boundary — a clipboard is a shell command that consumes text
;;; on stdin and one that produces it on stdout, so it needs no native code, no
;;; new primitive, and nothing in the core. This module is the small amount of
;;; policy that makes the idiom convenient: which command, chosen per platform,
;;; and two bindings.
;;;
;;; AUTHORITY is what makes this more than a two-line wrapper. `pipe-selections`
;;; runs an arbitrary command and is therefore trusted-only: granting it to a
;;; confined profile would hand that profile a shell. The clipboard has to be
;;; usable by an ordinary `editor` client — a human at a terminal is one — so it
;;; cannot be built on that.
;;;
;;; It follows the git surface's shape instead: a confined client may invoke a
;;; specific, already-chosen command, never one it supplies. Providers are
;;; REGISTERED, and the option selects one BY NAME, validated against the
;;; registry. That distinction matters because `set-option` is granted to the
;;; editor profile: if the option held a command string, an editor-profile agent
;;; could set it to anything and then ask the editor to run it — a confused
;;; deputy handing out the shell that `pipe-selections` was careful to withhold.
;;; Registering a new provider is a trusted operation, so a user's init file can
;;; add one and a confined agent cannot.

;; name -> (copy-command paste-command). Both are fixed strings; nothing a
;; client says is ever interpolated into either.
(define *clipboard-providers* '())
(define *clipboard-order* '())          ; probe order, which the registry alone
(define *clipboard-detected* #f)        ; does not preserve; cached probe result

(define (register-clipboard-provider name copy-command paste-command)
  (unless (and (string? name) (string? copy-command) (string? paste-command))
    (error 'wrong-type-arg "a clipboard provider needs three strings"))
  (set! *clipboard-providers*
        (put-entry name (list copy-command paste-command) *clipboard-providers*))
  (unless (member name *clipboard-order*)
    (set! *clipboard-order* (append *clipboard-order* (list name))))
  (set! *clipboard-detected* #f)
  name)

(define (clipboard-providers) *clipboard-order*)

;; The tools people actually have, in the order worth preferring: a Wayland
;; session may still carry a working X11 tool, so ask Wayland first.
(register-clipboard-provider "wayland" "wl-copy" "wl-paste --no-newline")
(register-clipboard-provider "xclip"
  "xclip -selection clipboard -in" "xclip -selection clipboard -out")
(register-clipboard-provider "xsel"
  "xsel --clipboard --input" "xsel --clipboard --output")
(register-clipboard-provider "macos" "pbcopy" "pbpaste")
(register-clipboard-provider "wsl"
  "clip.exe" "powershell.exe -NoProfile -Command Get-Clipboard")

;; "auto" probes for an installed tool; any other value names a provider.
(define-option "clipboard" "auto"
  (lambda (value)
    (and (string? value)
         (or (string=? value "auto") (member value (clipboard-providers)) #f)
         #t)))

(define (clipboard--program command)
  (let ((space (string-position " " command)))
    (if space (substring command 0 space) command)))

;; `command -v` is the POSIX way to ask whether a program exists, and costs one
;; capture per candidate only until something answers.
(define (clipboard--available? command)
  (= 0 (car (core-capture
              (string-append "command -v " (clipboard--program command)
                             " >/dev/null 2>&1")))))

(define (clipboard--detect)
  (let loop ((rest *clipboard-order*))
    (cond ((null? rest) #f)
          ((clipboard--available?
             (car (get-entry (car rest) *clipboard-providers*)))
           (car rest))
          (else (loop (cdr rest))))))

;; Which provider to use, or #f when nothing is installed. The probe result is
;; remembered: a clipboard tool does not appear and disappear mid-session, and
;; paying two subprocesses per copy would be silly.
(define (clipboard-provider)
  (let ((chosen (option "clipboard")))
    (if (string=? chosen "auto")
        (or *clipboard-detected*
            (let ((found (clipboard--detect)))
              (set! *clipboard-detected* found)
              found))
        chosen)))

(define (clipboard--commands)
  (let ((provider (clipboard-provider)))
    (and provider (get-entry provider *clipboard-providers*))))

;; Several selections join with newlines, which is what every other editor does
;; and what makes a multicursor yank paste back as lines.
(define (clipboard-copy)
  (let ((commands (clipboard--commands)))
    (if (not commands)
        (begin (message "no clipboard tool found; set the clipboard option") #f)
        (let* ((text (join (selected-texts) "\n"))
               (result (core-capture
                         (string-append "printf '%s' " (pipe--shell-quote text)
                                        " | " (car commands)))))
          (if (= 0 (car result))
              (core-byte-length text)
              (begin (message (string-append "clipboard copy failed: " (cadr result)))
                     #f))))))

(define (clipboard-text)
  (let ((commands (clipboard--commands)))
    (if (not commands)
        #f
        (let ((result (core-capture (cadr commands))))
          (and (= 0 (car result)) (cadr result))))))

(define (clipboard-paste)
  (let ((text (clipboard-text)))
    (if (not text)
        (begin (message "no clipboard tool found; set the clipboard option") #f)
        (begin (replace-selections text) (core-byte-length text)))))

(define-command "clipboard-copy" (lambda () (clipboard-copy))
  "Copy the selections to the system clipboard.")
(define-command "clipboard-paste" (lambda () (clipboard-paste))
  "Replace the selections with the system clipboard.")

(map-key "extension-leader" "y" "clipboard-copy")
(map-key "extension-leader" "p" "clipboard-paste")
