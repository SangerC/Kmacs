;;; Language servers, reachable from the keyboard.
;;;
;;; Everything below this plugin was already built and tested: transport,
;;; framing, JSON, position conversion, lifecycle, incremental sync,
;;; diagnostics, navigation, hover, rename, code actions, formatting,
;;; completion, symbols. Thirty-two signed procedures. And a person could not
;;; press a key to reach any of it -- there were no commands and no bindings,
;;; so the whole subsystem was reachable only by an agent through
;;; `invoke-tool` or by typing an eval expression.
;;;
;;; That is what this file is: the part between a finished subsystem and a
;;; user. It is a plugin rather than image code because WHICH server runs for
;;; which filetype is configuration, not editor policy -- the same reason the
;;; searcher and the fuzzy ranker are pluggable.

;; --- which server for which filetype -----------------------------------------
;; Command lines, not paths: a server that is not installed simply fails to
;; spawn and the buffer stays an ordinary buffer. Add to this list, or call
;; `lsp-register-server` from your own init to override one.
(define *lsp-servers*
  '(("c"          . "clangd --background-index")
    ("cpp"        . "clangd --background-index")
    ("rust"       . "rust-analyzer")
    ("python"     . "pylsp")
    ("go"         . "gopls")
    ("javascript" . "typescript-language-server --stdio")
    ("typescript" . "typescript-language-server --stdio")
    ("scheme"     . "")))          ; no common server; listed so it is explicit

(for-each (lambda (entry)
            (unless (string=? (cdr entry) "")
              (lsp-register-server (car entry) (cdr entry))))
          *lsp-servers*)

(define-option "lsp-autostart" #t (lambda (value) (boolean? value)))

;; --- starting one ------------------------------------------------------------
;; Servers are started per filetype and shared across the buffers that use it,
;; so this is idempotent: opening the tenth Python file does not spawn a tenth
;; pylsp.
(define *lsp-started* '())

(define (lsp--command-for ft)
  (let ((entry (assoc ft *lsp-servers*)))
    (and entry (not (string=? (cdr entry) "")) (cdr entry))))

(define (lsp--ensure ft)
  (and (string? ft) (not (string=? ft ""))
       (let ((command (lsp--command-for ft)))
         (cond
           ((not command) #f)
           ;; The memo holds the COMMAND, not a flag. A missing server is the
           ;; ordinary case on a fresh machine and not worth interrupting
           ;; anyone over, so a failed spawn is remembered rather than retried
           ;; on every file opened -- but remembering only "tried" meant that
           ;; installing the server, or pointing the registry somewhere else,
           ;; had no effect until the editor restarted. Keyed on the command,
           ;; a changed registration is simply a different memo.
           ((equal? (get-entry ft *lsp-started*) command) #t)
           (else
            (set! *lsp-started* (put-entry ft command *lsp-started*))
            (catch #t
              (lambda ()
                (lsp-start ft command (or (root-of (or (core-buffer-path) ".")) "."))
                #t)
              (lambda failure
                (message (string-append "no language server for " ft
                                        " (" command ")"))
                #f)))))))

(define (lsp-ensure-for-buffer)
  (and (option "lsp-autostart") (lsp--ensure (buffer-filetype))))

;; A spawned server is not a ready one -- the initialize handshake happens on
;; the event loop, so `lsp-open` immediately after `lsp-start` sends didOpen to
;; a server that has not answered yet and the document is never opened at all.
;; That is silent: every later request returns nothing, which reads exactly
;; like a language server with nothing to say.
;;
;; An editor cannot block waiting for the handshake, so the open is LAZY: the
;; buffer is announced the first time the server is ready and something needs
;; it. Tracked per buffer, because didOpen is per document.
(define *lsp-opened* '())

(define (lsp--announce ft)
  (let ((name (core-buffer-name)))
    (or (get-entry name *lsp-opened*)
        (and (lsp-ready? ft)
             (catch #t
               (lambda ()
                 (lsp-open ft)
                 (set! *lsp-opened* (put-entry name #t *lsp-opened*))
                 #t)
               (lambda failure #f))))))

;; Opening a file starts the server for its filetype; the announce is attempted
;; here too, because the second file of a type meets a server that is already
;; up and should not wait for a request to be noticed.
(add-hook "buffer-opened"
          (lambda arguments
            (when (lsp-ensure-for-buffer)
              (catch #t (lambda () (lsp--announce (buffer-filetype)))
                       (lambda failure #f)))))

;; The handshake finishes on the event loop, well after the file was opened, so
;; there is no moment during `open-file` at which the document can be
;; announced. Doing it from the initialize callback does not work either: that
;; runs with no current client, so "the current buffer" means nothing there.
;;
;; `request-complete` runs after every client request, in that client's own
;; context -- which is exactly the context this needs and the only one that has
;; it. The cost is an assoc lookup per request, and the effect is that the
;; first keystroke after a server comes up announces the buffer, rather than
;; the user having to make an LSP request before diagnostics will appear.
(add-hook "request-complete"
          (lambda arguments
            (let ((ft (buffer-filetype)))
              (when (and (string? ft) (not (string=? ft ""))
                         (get-entry ft *lsp-started*)
                         (not (get-entry (core-buffer-name) *lsp-opened*)))
                (catch #t (lambda () (lsp--announce ft)) (lambda failure #f))))))

;; Sync keeps the server's mirror in step, and everything else depends on that
;; being true -- but only for a document it has actually been told about.
(add-hook "buffer-changed"
          (lambda arguments
            (let ((ft (buffer-filetype)))
              (when (get-entry ft *lsp-started*)
                (catch #t
                  (lambda () (when (lsp--announce ft) (lsp-sync ft)))
                  (lambda failure #f))))))

;; --- a request needs a server, and says so plainly ---------------------------
;; Every command below funnels through here, so "nothing happened" is never the
;; answer to a keypress: either the request runs, or the reason it did not is on
;; the status line.
;; The thunk is handed the resolved FILETYPE, because every lsp entry point
;; takes one and re-deriving it at each call site is how the first draft of
;; this file called three of them with no arguments at all.
(define (lsp--with-server thunk)
  (let ((ft (buffer-filetype)))
    (cond
      ((or (not (string? ft)) (string=? ft ""))
       (message "no filetype for this buffer, so no language server"))
      ((not (lsp--command-for ft))
       (message (string-append "no language server registered for " ft)))
      ((not (lsp--ensure ft)) #f)          ; ensure already explained itself
      ;; A command that does not exist still "spawns" -- a shell that exits
      ;; 127 -- so a server that will never answer is indistinguishable from
      ;; one mid-handshake without asking the job table. Say both, rather than
      ;; tell somebody on a fresh machine to keep waiting.
      ((not (lsp-ready? ft))
       (message (string-append (lsp--command-for ft)
                               " is still starting, or is not installed")))
      ((not (lsp--announce ft))
       (message "the language server has not been told about this buffer yet"))
      (else (catch #t (lambda () (lsp-sync ft) (thunk ft))
                   (lambda failure
                     (message (string-append "language server: "
                                             (object->string (car failure))))
                     #f))))))

;; --- the leader --------------------------------------------------------------
;; A leader command must LEAVE the leader, or the next key is read as another
;; one. Dropping to normal first and letting the command set its own mode
;; afterwards is the version of this that cannot be forgotten -- a command that
;; opens a picker still wins, and one that opens nothing still returns you to
;; editing. (The same shape the agent leader uses, for the same reason.)
(define (lsp--leader-command thunk)
  (lambda ()
    (set-mode "normal")
    (lsp--with-server thunk)))

(define-command "lsp-goto-definition"
  (lsp--leader-command (lambda (ft) (lsp-definition-jump ft)))
  "Jump to the definition under the cursor.")
(define-command "lsp-find-references"
  (lsp--leader-command (lambda (ft) (lsp-reference-picker ft)))
  "Pick from the references to the symbol under the cursor.")
(define-command "lsp-show-hover"
  (lsp--leader-command
    (lambda (ft) (let ((text (lsp-hover-message ft)))
                 (message (if (and (string? text) (not (string=? text "")))
                              text "no hover information here")))))
  "Show hover documentation for the symbol under the cursor.")
(define-command "lsp-rename-symbol"
  (lsp--leader-command
    (lambda (ft)
      (open-prompt "rename to: "
                   (lambda (name)
                     (unless (string=? name "")
                       (lsp--with-server (lambda (ft) (lsp-rename ft name))))))))
  "Rename the symbol under the cursor across the workspace.")
(define-command "lsp-format-buffer"
  (lsp--leader-command (lambda (ft) (lsp-format ft)))
  "Format the whole buffer through the language server.")
(define-command "lsp-format-selection"
  (lsp--leader-command (lambda (ft) (lsp-range-format ft)))
  "Format the selected range through the language server.")
(define-command "lsp-code-actions"
  (lsp--leader-command (lambda (ft) (lsp-code-action-picker ft)))
  "Pick a code action for the selection.")
(define-command "lsp-document-symbols"
  (lsp--leader-command (lambda (ft) (lsp-document-symbol-picker ft)))
  "Pick a symbol in this document.")
(define-command "lsp-workspace-symbols"
  (lsp--leader-command
    (lambda (ft)
      (open-prompt "symbol: "
                   (lambda (query)
                     (unless (string=? query "")
                       (lsp--with-server (lambda (ft) (lsp-symbol-picker ft query))))))))
  "Search for a symbol across the workspace.")
(define-command "lsp-diagnostics"
  (lsp--leader-command (lambda (ft) (lsp-diagnostic-picker ft)))
  "Pick from this buffer's diagnostics.")
(define-command "lsp-restart"
  (lsp--leader-command
    (lambda (ft)
        (catch #t (lambda () (lsp-stop ft)) (lambda failure #f))
        (set! *lsp-started* (remove-key ft *lsp-started*))
        (set! *lsp-opened* '())
        (if (lsp--ensure ft)
            (message (string-append "restarted the language server for " ft))
            #f)))
  "Stop and restart the language server for this filetype.")

(define-command "lsp-leader-prefix" (lambda () (set-mode "lsp-leader"))
  "Read a language server command.")
(define-command "lsp-leader-cancel" (lambda () (set-mode "normal"))
  "Cancel the language server leader.")

;; The leader is a literal space bound to `extension-leader`, and every other
;; subsystem already hangs a sub-leader off it -- `a` agent, `g` git, `m` org,
;; `r` roam, `x` compile. `L` rather than `l` because `l` is `downcase`, which
;; is a thing people press far more often than they open a code action.
(add-hint-mode "lsp-leader")          ; or the leader opens onto a blank hint bar
(map-key "extension-leader" "L" "lsp-leader-prefix")
(map-key "lsp-leader" "escape" "lsp-leader-cancel")
(map-key "lsp-leader" "d" "lsp-goto-definition")
(map-key "lsp-leader" "r" "lsp-find-references")
(map-key "lsp-leader" "k" "lsp-show-hover")
(map-key "lsp-leader" "R" "lsp-rename-symbol")
(map-key "lsp-leader" "f" "lsp-format-buffer")
(map-key "lsp-leader" "F" "lsp-format-selection")
(map-key "lsp-leader" "a" "lsp-code-actions")
(map-key "lsp-leader" "s" "lsp-document-symbols")
(map-key "lsp-leader" "S" "lsp-workspace-symbols")
(map-key "lsp-leader" "e" "lsp-diagnostics")
(map-key "lsp-leader" "!" "lsp-restart")

;; The two navigations worth a key of their own, because they are used like
;; movement rather than like a command -- and `g d` is the reflex every editor
;; with a `goto` prefix has trained. Both slots were free.
(map-key "goto" "d" "lsp-goto-definition")
(map-key "goto" "r" "lsp-find-references")
