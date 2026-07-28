;;; Fuzzy file finding: the canonical reason to want an external finder.
;;;
;;; The candidate SOURCE and the RANKER are separate concerns, and both are
;;; external tools. Listing is a command that prints paths (`git ls-files`,
;;; `rg --files`, `fd`, `find`), ranking is the fuzzy provider (fzf --filter and
;;; friends, see fuzzy.scm). Neither is required: the source falls back through
;;; a list of candidates until one works, and ranking falls back to the built-in
;;; matcher, so the finder works in a bare container and improves when better
;;; tools are present.
;;;
;;; Listing runs through core-capture, which blocks the event loop, so the
;;; source commands are chosen to be the fast ones and the result is capped.

(define *file-source-commands*
  (list "git ls-files --cached --others --exclude-standard"
        "rg --files"
        "fd --type f"
        "find . -type f -not -path '*/.git/*'"))

(define-option "file-listing-limit" 20000
  (lambda (value) (and (integer? value) (> value 0))))

(define (register-file-source command)
  (set! *file-source-commands* (cons command *file-source-commands*))
  command)

(define (find-file--strip-prefix path)
  (if (and (> (string-length path) 2)
           (string=? (substring path 0 2) "./"))
      (substring path 2)
      path))

;; Try each source until one exits cleanly with output; a missing tool exits
;; 127 and a source outside a git repository exits non-zero, and both simply
;; mean "try the next one" rather than "fail".
(define (list-workspace-files)
  (let loop ((sources *file-source-commands*))
    (if (null? sources)
        '()
        (let* ((result (core-capture (car sources)))
               (status (car result))
               (paths (fuzzy--split-lines (cadr result))))
          (if (and (= status 0) (pair? paths))
              (let ((limit (option "file-listing-limit")))
                (let take ((rest paths) (count 0) (out '()))
                  (if (or (null? rest) (>= count limit))
                      (reverse out)
                      (take (cdr rest) (+ count 1)
                            (cons (find-file--strip-prefix (car rest)) out)))))
              (loop (cdr sources)))))))

;; Open the workspace's files in a filter-first picker, so typing narrows
;; immediately the way an external finder would.
(define (find-file)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (paths (list-workspace-files)))
    (if (null? paths)
        (begin (message "no files found") 0)
        (open-fuzzy-picker-for client
          (map (lambda (path)
                 (list path (lambda () (open-file path))))
               paths)))))

;; The open buffers, same widget — switching buffers is the other listing a
;; fuzzy finder is constantly used for.
(define (find-buffer)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (names (core-buffer-names)))
    (open-fuzzy-picker-for client
      (map (lambda (name)
             (list name (lambda () (switch-buffer name))))
           names))))

(define-command "find-file" (lambda () (find-file))
  "Fuzzy-find a file in the workspace and open it.")
(define-command "find-buffer" (lambda () (find-buffer))
  "Fuzzy-find an open buffer and switch to it.")

(map-key "extension-leader" "f" "find-file")
(map-key "extension-leader" "," "find-buffer")
