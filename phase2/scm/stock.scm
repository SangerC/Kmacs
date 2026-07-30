;;; Stock editor behavior, defined entirely through the live Scheme substrate.

(define-command "select-all"
  (lambda () (set-selections (list (list 0 (core-buffer-length)))))
  "Select the whole buffer.")
(define-command "yank" yank-selections "Copy selections to the unnamed register.")
(define-command "delete" delete-selections "Delete selections and save them.")
(define-command "paste" paste-register "Replace selections from the unnamed register.")
(define-command "undo" undo "Restore the previous buffer snapshot.")
(define-command "redo" redo "Restore the next buffer snapshot.")
(define-command "enter-insert" (lambda () (set-mode "insert")) "Enter insert mode.")
(define-command "enter-normal"
  (lambda ()
    (when (completion-open?) (close-completion))
    (set-mode "normal"))
  "Enter normal mode and dismiss the current client's completion menu.")
;; Only text goes into the buffer. A key that is not exactly ONE character is a
;; name -- "up", "pageup", something a future viewer invents -- and inserting
;; it would write that name into the file; a control byte would write the byte.
;; Testing the shape rather than consulting the list of known names is what
;; makes this hold for names nobody has thought of yet, so an unrecognised
;; escape sequence degrades to nothing rather than to corruption.
(define (utf8-lead-length code)
  (cond ((< code 128) 1)
        ((>= code 240) 4)
        ((>= code 224) 3)
        ((>= code 192) 2)
        (else 0)))                      ; a stray continuation byte

(define (typed-text? key)
  (let ((length (core-byte-length key)))
    (and (> length 0)
         (let ((code (char->integer (string-ref key 0))))
           (and (= length (utf8-lead-length code))
                (>= code 32)
                (not (= code 127)))))))

;; The looser rule, for input lines rather than the buffer. A prompt or a
;; filter is transient, visible, and cancellable, so it accepts a run of text
;; -- a paste, or a caller sending a whole word at once -- and only refuses
;; control bytes and keys that are NAMES. The buffer gets the strict rule
;; because what lands there is durable and reaches the disk.
(define (typed-key? key)
  (and (> (core-byte-length key) 0)
       (not (key-name? key))
       (let ((code (char->integer (string-ref key 0))))
         (and (>= code 32) (not (= code 127))))))

(define-command "self-insert"
  (lambda (key) (when (typed-text? key) (insert-text key)))
  "Insert a typed key.")
(define-command "insert-newline" (lambda () (insert-text (newline-text)))
  "Insert a line break, carrying the current line's indentation.")
(define-command "delete-backward"
  (lambda ()
    ;; an empty selection is a caret, so there is nothing to delete until it
    ;; covers the character behind it
    (set-raw-selections
      (map (lambda (selection)
             (let ((cursor (cadr selection)))
               (if (= (car selection) cursor)
                   (list (move-byte-offset cursor -1) cursor)
                   selection)))
           *selections*))
    (delete-selections))
  "Delete the character before the cursor, or the selection.")
(define-command "delete-forward"
  (lambda ()
    (set-raw-selections
      (map (lambda (selection)
             (let ((cursor (cadr selection)))
               (if (= (car selection) cursor)
                   (list cursor (move-byte-offset cursor 1))
                   selection)))
           *selections*))
    (delete-selections))
  "Delete the character after the cursor, or the selection.")
(define-command "forward-char" (lambda () (move-characters 1)) "Move one character forward.")
(define-command "backward-char" (lambda () (move-characters -1)) "Move one character backward.")
(define-command "extend-forward-char" (lambda () (move-characters 1 #t)) "Extend forward.")
(define-command "extend-backward-char" (lambda () (move-characters -1 #t)) "Extend backward.")
(define-command "line-start" (lambda () (move-line-boundary #f)) "Move to line start.")
(define-command "line-end" (lambda () (move-line-boundary #t)) "Move to line end.")
(define-command "select-next-word" select-next-word "Select the next word.")
(define-command "select-previous-word" select-previous-word "Select the previous word.")
(define-command "next-line" (lambda () (move-lines 1)) "Move one line down.")
(define-command "previous-line" (lambda () (move-lines -1)) "Move one line up.")
(define-command "extend-next-line" (lambda () (move-lines 1 #t)) "Extend one line down.")
(define-command "extend-previous-line" (lambda () (move-lines -1 #t)) "Extend one line up.")
(define-command "select-line" select-line "Select the whole line under each cursor.")

;; Change is delete composed with insert rather than its own operation, so it
;; inherits the yank, transaction, and multicursor behavior of both.
(define (change-selections)
  (delete-selections)
  (set-mode "insert"))

;; Append collapses each selection to its end before inserting, so `a` extends
;; what is selected instead of replacing it.
(define (append-at-end)
  (set-raw-selections
    (map (lambda (selection)
           (let ((end (cadr (selection-range selection)))) (list end end)))
         *selections*))
  (set-mode "insert"))

;; Opening a line below leaves the cursor on the new empty line; opening above
;; must step back over the inserted newline to land there rather than on the
;; text it pushed down.
(define (open-line-below)
  (move-line-boundary #t)
  (insert-text (string-append "\n" (line-indent (cadr (car *selections*)))))
  (set-mode "insert"))

;; The indent is read before moving, because moving to the line start would
;; leave nothing before the cursor to read it from. Inserting indent-then-
;; newline puts the indentation on the NEW line, and stepping back one
;; character lands the cursor at its end rather than on the text pushed down.
(define (open-line-above)
  (let ((indent (line-indent (cadr (car *selections*)))))
    (move-line-boundary #f)
    (insert-text (string-append indent "\n"))
    (move-characters -1)
    (set-mode "insert")))

(define-command "change" change-selections "Delete the selections and enter insert mode.")
(define-command "append" append-at-end "Insert at the end of each selection.")
(define-command "open-below" open-line-below "Open a line below and enter insert mode.")
(define-command "open-above" open-line-above "Open a line above and enter insert mode.")
;; Every goto target leaves the prefix mode, so the prefix cannot be left
;; hanging after it resolves.
(define (goto-target thunk)
  (lambda () (set-mode "normal") (thunk)))

(define-command "goto-first-line" (goto-target goto-first-line) "Move to the first line.")
(define-command "goto-last-line" (goto-target goto-last-line) "Move to the last line.")
(define-command "goto-line-start" (goto-target (lambda () (move-line-boundary #f)))
  "Move to the line start and leave goto mode.")
(define-command "goto-line-end" (goto-target (lambda () (move-line-boundary #t)))
  "Move to the line end and leave goto mode.")
(define-command "goto-prefix" (lambda () (set-mode "goto")) "Read a goto target.")
(define-command "goto-cancel" (lambda () (set-mode "normal")) "Leave goto mode.")

(map-key "normal" "d" "delete")
(map-key "normal" "y" "yank")
(map-key "normal" "p" "paste")
(map-key "normal" "u" "undo")
(map-key "normal" "i" "enter-insert")
(map-key "normal" "h" "backward-char")
(map-key "normal" "l" "forward-char")
(map-key "normal" "H" "extend-backward-char")
(map-key "normal" "L" "extend-forward-char")
(map-key "normal" "0" "line-start")
(map-key "normal" "$" "line-end")
(map-key "normal" "w" "select-next-word")
(map-key "normal" "b" "select-previous-word")
(map-key "normal" "j" "next-line")
(map-key "normal" "k" "previous-line")
(map-key "normal" "J" "extend-next-line")
(map-key "normal" "K" "extend-previous-line")
(map-key "normal" "x" "select-line")
(map-key "normal" "c" "change")
(map-key "normal" "a" "append")
(map-key "normal" "o" "open-below")
(map-key "normal" "O" "open-above")
(map-key "normal" "U" "redo")
(map-key "normal" "g" "goto-prefix")

;; The named keys. A terminal user reaches for these before learning hjkl, and
;; until they were nameable they could not be bound at all.
(map-key "normal" "left" "backward-char")
(map-key "normal" "right" "forward-char")
(map-key "normal" "up" "previous-line")
(map-key "normal" "down" "next-line")
(map-key "normal" "home" "line-start")
(map-key "normal" "end" "line-end")
(map-key "normal" "backspace" "backward-char")
(map-key "normal" "delete" "delete-forward")

;; `g` is a prefix: gg to the first line, ge to the last, gh/gl to line bounds.
(map-key "goto" "g" "goto-first-line")
(map-key "goto" "e" "goto-last-line")
(map-key "goto" "h" "goto-line-start")
(map-key "goto" "l" "goto-line-end")
(map-key "goto" "escape" "goto-cancel")
(map-key "insert" "escape" "enter-normal")
(map-key "insert" "ret" "insert-newline")
(map-key "insert" "backspace" "delete-backward")
(map-key "insert" "delete" "delete-forward")
(map-key "insert" "left" "backward-char")
(map-key "insert" "right" "forward-char")
(map-key "insert" "up" "previous-line")
(map-key "insert" "down" "next-line")
(map-key "insert" "home" "line-start")
(map-key "insert" "end" "line-end")

;; insert mode consumes every key it has not bound as typed text
(set-mode-default "insert" "self-insert")

;; --- the command prompt -----------------------------------------------------
;; `:` makes every command reachable without a binding, which matters because
;; the command registry is open: an extension or a user's init file adds
;; commands that no keymap knows about. Arguments are split on spaces, so
;; `:edit /tmp/x` and `:search cat` work like any other command call.

(define (split-on-spaces text)
  (let ((limit (string-length text)))
    (let loop ((at 0) (start 0) (fields '()))
      (cond ((= at limit)
             (reverse (if (> at start) (cons (substring text start at) fields) fields)))
            ((char=? (string-ref text at) #\space)
             (loop (+ at 1) (+ at 1)
                   (if (> at start) (cons (substring text start at) fields) fields)))
            (else (loop (+ at 1) start fields))))))

;; A mistyped command must report, not raise into the key dispatcher; the
;; prompt contains the error, and this turns it into a useful message.
(define (run-command-line line)
  (let ((fields (split-on-spaces line)))
    (if (null? fields)
        #f
        (let ((name (car fields)))
          (if (command? name)
              (apply execute-command name (cdr fields))
              (message (string-append "no such command: " name)))))))

(define-command "command-prompt"
  (lambda () (open-prompt ":" run-command-line))
  "Prompt for a command name and arguments.")

;; Discovery, not just execution: the picker lists every registered command, so
;; what an extension added is findable without reading its source.
(define-command "command-picker"
  (lambda ()
    (let ((client (or (core-current-client) "batch")))
      (open-picker-for client
        (map (lambda (name)
               (list (string-append name "  " (or (command-documentation name) ""))
                     (lambda () (execute-command name))))
             (sort! (command-names) string<?)))))
  "Choose from every registered command.")

(map-key "normal" ":" "command-prompt")
(map-key "extension-leader" ":" "command-picker")

;; --- files ------------------------------------------------------------------
(define-command "edit" (lambda (path) (open-file path)) "Open a file into a buffer.")
(define-command "write" (lambda () (save-buffer)) "Save the current buffer.")
(define-command "buffer" (lambda (name) (switch-buffer name)) "Switch to a named buffer.")
;; Quitting used to be `(core-stop)` and nothing else, so `:quit` with unsaved
;; work discarded it without a word. Journals are opt-in per buffer, so by
;; default those edits were simply gone. Refusing by default and requiring an
;; explicit `quit!` is the vi convention and, more to the point, means the
;; editor cannot silently lose what someone typed.

;; Surveying buffers means making each one current in turn, so the caller's
;; buffer is restored afterwards -- and restored even if a switch raises, since
;; leaving a client pointed at someone else's buffer would be worse than the
;; original problem.
(define (modified-buffers)
  (let ((origin (core-buffer-name)))
    (let ((found (catch #t
                   (lambda ()
                     (let loop ((names (core-buffer-names)) (out '()))
                       (if (null? names)
                           (reverse out)
                           (begin
                             (switch-buffer (car names))
                             (loop (cdr names)
                                   (if (and (core-buffer-modified?) (core-buffer-path))
                                       (cons (car names) out)
                                       out))))))
                   (lambda failure '()))))
      (switch-buffer origin)
      found)))

;; Only file-backed buffers can be written; a scratch buffer has nowhere to go
;; and must not block quitting.
(define (write-all)
  (let ((origin (core-buffer-name))
        (names (modified-buffers)))
    (catch #t
      (lambda ()
        (for-each (lambda (name) (switch-buffer name) (save-buffer)) names))
      (lambda failure #f))
    (switch-buffer origin)
    (length names)))

;; A handler returning #f cancels the quit, which is what makes the hook worth
;; having: an extension holding unflushed state needs a way to say "not yet",
;; not merely to be told afterwards. `quit!` skips this deliberately -- it is
;; the escape hatch, and an escape hatch a plugin can veto is not one.
(define (quit-vetoed?)
  (member #f (run-hook "before-quit")))

(define (quit-safely)
  (let ((pending (modified-buffers)))
    (cond ((not (null? pending))
           (message (string-append "unsaved: " (join pending " ")
                                   " -- write, or quit! to discard"))
           #f)
          ((quit-vetoed?)
           (message "quit cancelled by a before-quit hook")
           #f)
          (else (core-stop)))))

(define-command "quit" (lambda () (quit-safely))
  "Stop the session, refusing while any file-backed buffer is unsaved.")
(define-command "quit!" (lambda () (core-stop))
  "Stop the session, discarding unsaved changes.")
(define-command "write-all" (lambda () (write-all))
  "Save every modified file-backed buffer.")
(define-command "write-quit"
  (lambda ()
    (write-all)
    (if (quit-vetoed?)
        (begin (message "quit cancelled by a before-quit hook") #f)
        (core-stop)))
  "Save every modified file-backed buffer, then stop.")
