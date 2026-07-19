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
(define-command "enter-normal" (lambda () (set-mode "normal")) "Enter normal mode.")
(define-command "self-insert" (lambda (key) (insert-text key)) "Insert a typed key.")

(map-key "normal" "d" "delete")
(map-key "normal" "y" "yank")
(map-key "normal" "p" "paste")
(map-key "normal" "u" "undo")
(map-key "normal" "i" "enter-insert")
(map-key "insert" "escape" "enter-normal")

