;;; Stock editor behavior, defined entirely through the live Scheme substrate.

(define-command "select-all"
  (lambda () (set-selections (list (list 0 (core-byte-length (core-buffer-text))))))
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
(define-command "self-insert" (lambda (key) (insert-text key)) "Insert a typed key.")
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
  (insert-text "\n")
  (set-mode "insert"))

(define (open-line-above)
  (move-line-boundary #f)
  (insert-text "\n")
  (move-characters -1)
  (set-mode "insert"))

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

;; `g` is a prefix: gg to the first line, ge to the last, gh/gl to line bounds.
(map-key "goto" "g" "goto-first-line")
(map-key "goto" "e" "goto-last-line")
(map-key "goto" "h" "goto-line-start")
(map-key "goto" "l" "goto-line-end")
(map-key "goto" "escape" "goto-cancel")
(map-key "insert" "escape" "enter-normal")

;; insert mode consumes every key it has not bound as typed text
(set-mode-default "insert" "self-insert")
