;;; Filtering selections through external commands — Kakoune's `|`. Each
;;; selection is fed to a command on stdin and replaced by that command's
;;; stdout, so `sort`, `tr`, `jq`, or any script becomes an editor operation
;;; without the editor knowing anything about it. Every selection is filtered
;;; and the results are committed as ONE transaction, so a multicursor pipe is
;;; undone by a single `u`.
;;;
;;; Authority: this runs an ARBITRARY shell command, so unlike the git surface
;;; — which only ever runs specific git subcommands — it cannot be granted to a
;;; confined profile without handing that profile a shell. It is therefore
;;; trusted-only, and the allowlist-complement sweep keeps it out of the
;;; readonly and editor worlds. The signed entry point is Tier A, so it is
;;; absent from MCP tool schemas as well.

;; POSIX single-quoting: close the quote, emit an escaped apostrophe, reopen.
;; Selection text is arbitrary buffer content, so this has to be exact.
(define *pipe--quoted-apostrophe* (list->string (list #\' #\\ #\' #\')))

(define (pipe--shell-quote text)
  (let loop ((characters (string->list text)) (quoted "'"))
    (if (null? characters)
        (string-append quoted "'")
        (loop (cdr characters)
              (string-append quoted
                (if (char=? (car characters) #\')
                    *pipe--quoted-apostrophe*
                    (string (car characters))))))))

(define (pipe--ends-with-newline? text)
  (let ((n (string-length text)))
    (and (> n 0) (char=? (string-ref text (- n 1)) #\newline))))

(define (pipe--drop-final-newline text)
  (let ((n (string-length text)))
    (if (and (> n 0) (char=? (string-ref text (- n 1)) #\newline))
        (substring text 0 (- n 1))
        text)))

;; Run one selection through the command. Many filters (sort, sed) terminate
;; their output with a newline whether or not the input had one; adding it back
;; would silently grow the buffer on every pipe, so a trailing newline the input
;; did not have is dropped.
(define (pipe--filter command text)
  (let* ((result (core-capture
                   (string-append "printf '%s' " (pipe--shell-quote text)
                                  " | " command)))
         (output (cadr result)))
    (if (pipe--ends-with-newline? text)
        output
        (pipe--drop-final-newline output))))

;; Replace every selection with the command's output for that selection.
;; A failing command still returns its stderr on the merged stream, so the
;; exit status is reported rather than silently substituting an error message.
(define (pipe-selections command)
  (unless (string? command) (error 'wrong-type-arg "a pipe needs a command string"))
  (require-permission "pipe" command)
  (let* ((texts (selected-texts))
         (outputs (map (lambda (text) (pipe--filter command text)) texts)))
    (replace-selections outputs)
    (length outputs)))

;; Pipe TO a command: send the selections and keep them, discarding whatever the
;; command prints. Kakoune spells this `<a-|>` and it is not a convenience --
;; without it, sending text somewhere means running it through `|`, and a
;; command that writes nothing to stdout (`xclip -in`, `wl-copy`, `notify-send`)
;; therefore REPLACES the selection with nothing. Copying to the clipboard would
;; delete what you copied. That is the shape of bug this exists to remove.
;;
;; The alt modifier is unspellable here: the viewer decodes an escape followed
;; by a key as two keys, so `<a-|>` has no name. `!` is free and is the shell
;; convention for "run a command", and `|` already covers the case Kakoune gives
;; `!` to -- a command ignoring stdin replaces the selection with its output,
;; which is insert-output by another route.
;;
;; The selections are joined and the command runs ONCE, which is where this
;; diverges from Kakoune's per-selection pipe. The purpose of piping to a
;; command is its side effect, and a sink run N times keeps only the last --
;; multicursor copy would silently lose everything but one selection. Joining
;; with newlines is also what makes a multicursor copy paste back as lines.
(define (pipe-to-selections command)
  (unless (string? command) (error 'wrong-type-arg "a pipe needs a command string"))
  (require-permission "pipe" command)
  (let* ((text (join (selected-texts) "\n"))
         (result (core-capture (string-append "printf '%s' " (pipe--shell-quote text)
                                              " | " command))))
    (unless (= 0 (car result))
      (message (string-append "pipe failed: " (pipe--drop-final-newline (cadr result)))))
    (core-byte-length text)))

(define-command "pipe" (lambda (command) (pipe-selections command))
  "Filter each selection through a shell command.")

(define-command "pipe-to" (lambda (command) (pipe-to-selections command))
  "Send the selections to a shell command and keep them.")

(define-command "pipe-prompt"
  (lambda ()
    (open-prompt "|"
      (lambda (command) (unless (string=? command "") (pipe-selections command)))))
  "Prompt for a command and filter the selections through it.")

(define-command "pipe-to-prompt"
  (lambda ()
    (open-prompt "!"
      (lambda (command) (unless (string=? command "") (pipe-to-selections command)))))
  "Prompt for a command to send the selections to.")

(map-key "normal" "|" "pipe-prompt")
(map-key "normal" "!" "pipe-to-prompt")
