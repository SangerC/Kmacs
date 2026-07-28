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
  (let* ((texts (selected-texts))
         (outputs (map (lambda (text) (pipe--filter command text)) texts)))
    (replace-selections outputs)
    (length outputs)))

(define-command "pipe" (lambda (command) (pipe-selections command))
  "Filter each selection through a shell command.")

(define-command "pipe-prompt"
  (lambda ()
    (open-prompt "|"
      (lambda (command) (unless (string=? command "") (pipe-selections command)))))
  "Prompt for a command and filter the selections through it.")

(map-key "normal" "|" "pipe-prompt")
