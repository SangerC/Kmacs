;;; Stock extension: git — the Magit test in Phase 2 (DESIGN §9.5).
;;;
;;; Git state is read through the native core-capture mechanism (blocking, in
;;; the user-action band) and presented in a named buffer with the
;;; label->action model of a real git UI: the cursor line maps back to a file
;;; entry, and s/u/g stage, unstage, and refresh it. The core stays
;;; VCS-agnostic; every git decision — which commands run, how status is parsed,
;;; how it is shown — is Scheme policy over one trusted shell primitive. A
;;; confined client never sees core-capture, only the specific signed git
;;; operations granted to its profile, so it cannot run arbitrary shell.
;;; Mode and selections are client-local, so opening this surface does not
;;; change another viewer's key dispatch.

(define *git-status-buffer* "*git-status*")
(define *git-header-lines* 2)         ; the title line and the blank line
(define *git-shown-entries* '())      ; entries in the current render, top to bottom

;; run git with args in the server's working tree; return merged stdout+stderr.
(define (git-run args)
  (cadr (core-capture (string-append "git " args))))

;; strip a single trailing newline
(define (git--chomp text)
  (let ((n (string-length text)))
    (if (and (> n 0) (char=? (string-ref text (- n 1)) #\newline))
        (substring text 0 (- n 1))
        text)))

(define (git-current-branch)
  "(git-current-branch) the current branch name, or \"HEAD\" when detached"
  (git--chomp (git-run "rev-parse --abbrev-ref HEAD")))

;; split on newlines, dropping trailing empty text (byte-indexed like s7 strings)
(define (git--split-lines text)
  (let ((n (string-length text)))
    (let loop ((i 0) (start 0) (acc '()))
      (cond ((= i n)
             (reverse (if (> i start) (cons (substring text start i) acc) acc)))
            ((char=? (string-ref text i) #\newline)
             (loop (+ i 1) (+ i 1)
                   (if (> i start) (cons (substring text start i) acc) acc)))
            (else (loop (+ i 1) start acc))))))

;; split on NUL, dropping the trailing empty field
(define (git--split-records text)
  (let ((n (string-length text)))
    (let loop ((i 0) (start 0) (acc '()))
      (cond ((= i n)
             (reverse (if (> i start) (cons (substring text start i) acc) acc)))
            ((char=? (string-ref text i) (integer->char 0))
             (loop (+ i 1) (+ i 1)
                   (if (> i start) (cons (substring text start i) acc) acc)))
            (else (loop (+ i 1) start acc))))))

;; Parse `git status --porcelain -z` into (status-code path) entries.
;;
;; The `-z` matters, and not as a refinement. Plain `--porcelain` runs paths
;; through git's C quoting whenever `core.quotepath` is on, which it is by
;; default, so a file with any byte over 0x7f arrives as the eleven characters
;; `"caf\303\251.txt"` -- quotes and octal escapes included. That string was
;; then shell-quoted and handed to `git add --`, which answered "pathspec did
;; not match any files": staging a file whose name is not pure ASCII did
;; nothing at all, and said nothing. A rename was the same story by a different
;; route, arriving as the single path `old.txt -> new.txt`.
;;
;; With `-z` git never quotes, and a rename or copy emits TWO records -- the
;; new path first, then the old one -- so the second is read here and dropped.
;; The new path is the one every action wants.
(define (git-status-entries)
  "(git-status-entries) parsed git status --porcelain (status-code path) entries"
  (let loop ((records (git--split-records (git-run "status --porcelain -z")))
             (acc '()))
    (if (null? records)
        (reverse acc)
        (let ((record (car records)))
          (if (< (string-length record) 4)
              (loop (cdr records) acc)
              (let* ((code (substring record 0 2))
                     ;; BOTH columns: X is the index status and Y the worktree
                     ;; one, and git's table allows the rename or copy marker
                     ;; in either -- "R " is renamed in the index, " R" and
                     ;; "DR" are renamed in the work tree. Checking only X left
                     ;; the old-path record unconsumed, so it was read as the
                     ;; NEXT entry: status "ol", path ".txt", and a stage
                     ;; action that ran `git add -- .txt`.
                     (renamed? (or (char=? (string-ref code 0) #\R)
                                   (char=? (string-ref code 0) #\C)
                                   (char=? (string-ref code 1) #\R)
                                   (char=? (string-ref code 1) #\C)))
                     (rest (if (and renamed? (pair? (cdr records)))
                               (cdr (cdr records))
                               (cdr records))))
                (loop rest (cons (list code (substring record 3)) acc))))))))

(define (git-status-text-from branch entries)
  (string-append
    "git status — branch: " branch "\n\n"
    (if (null? entries)
        "(working tree clean)\n"
        (apply string-append
               (map (lambda (entry)
                      (string-append "  " (car entry) " " (cadr entry) "\n"))
                    entries)))))

(define (git-status-text)
  "(git-status-text) a human-readable git status summary"
  (git-status-text-from (git-current-branch) (git-status-entries)))

;; replace the whole current buffer with text through one atomic transaction
(define (git--set-buffer-text text)
  (replace-selection 0 (core-buffer-length) text "git"))

;; render the status buffer, remember its entries, and enter git-status mode.
;; content flows through a normal transaction, so it participates in history,
;; the change stream, and viewer updates like any other buffer.
(define (git--render-status)
  (let* ((branch (git-current-branch))
         (entries (git-status-entries))
         (text (git-status-text-from branch entries)))
    (set! *git-shown-entries* entries)
    (if (member *git-status-buffer* (core-buffer-names))
        (begin (switch-buffer *git-status-buffer*)
               (git--set-buffer-text text))
        (begin (core-buffer-create *git-status-buffer* text)
               (switch-buffer *git-status-buffer*)))
    (set-selections (list (list 0 0)))
    (set-mode "git-status")
    (length entries)))

(define (git--count-newlines text)
  (let ((n (string-length text)))
    (let loop ((i 0) (count 0))
      (if (= i n)
          count
          (loop (+ i 1)
                (if (char=? (string-ref text i) #\newline) (+ count 1) count))))))

(define (git--total-lines)
  (+ 1 (git--count-newlines (core-buffer-text))))

;; the zero-based line of the cursor (the primary selection's start byte)
(define (git--cursor-line)
  (git--count-newlines (core-buffer-slice 0 (car (car (selection-ranges))))))

;; byte offset of the start of a zero-based line, clamped to the buffer end
(define (git--line-start-offset target)
  (let* ((text (core-buffer-text)) (n (string-length text)))
    (let loop ((i 0) (line 0))
      (cond ((= line target) i)
            ((= i n) i)
            ((char=? (string-ref text i) #\newline) (loop (+ i 1) (+ line 1)))
            (else (loop (+ i 1) line))))))

(define (git--move-line delta)
  (let* ((target (max 0 (min (+ (git--cursor-line) delta) (- (git--total-lines) 1))))
         (offset (git--line-start-offset target)))
    (set-selections (list (list offset offset)))))

;; the (status-code path) entry under the cursor, or #f on a header/blank line
(define (git--entry-at-cursor)
  (let ((index (- (git--cursor-line) *git-header-lines*)))
    (and (>= index 0) (< index (length *git-shown-entries*))
         (list-ref *git-shown-entries* index))))

;; POSIX single-quote, including the close/escaped-quote/reopen sequence needed
;; for apostrophes in filenames. All path-bearing git actions pass through it.
(define (git--shell-quote text) (shell-quote text))

(define (git-blame-line file line)
  "(git-blame-line file line) return the first porcelain blame line"
  (unless (and (string? file) (integer? line) (> line 0))
    (error 'invalid-git-line "git blame needs a path and positive line number"))
  (let ((lines (git--split-lines
                 (git-run (string-append "blame -L " (number->string line) ","
                                         (number->string line) " --porcelain -- "
                                         (git--shell-quote file))))))
    (if (null? lines) "" (car lines))))

(define (git-status)
  "(git-status) open the Magit-style status buffer and return its entry count"
  (git--render-status))

(define-command "git-status" git-status "Open the Magit-style git status buffer.")

(define-command "git-blame-line"
  (lambda ()
    (let ((path (core-buffer-path)))
      (unless path (error 'no-file "current buffer has no backing file"))
      (message (git-blame-line path (+ (git--cursor-line) 1)))))
  "Show porcelain blame identity for the current file line.")

(define-command "git-stage"
  (lambda ()
    (let ((entry (git--entry-at-cursor)))
      (when entry
        (git-run (string-append "add -- " (git--shell-quote (cadr entry))))
        (git--render-status))))
  "Stage the file on the current status line.")

(define-command "git-unstage"
  (lambda ()
    (let ((entry (git--entry-at-cursor)))
      (when entry
        (git-run (string-append "reset -q HEAD -- " (git--shell-quote (cadr entry))))
        (git--render-status))))
  "Unstage the file on the current status line.")

(define-command "git-refresh" (lambda () (git--render-status))
  "Re-read git and repaint the status buffer.")
(define-command "git-next-line" (lambda () (git--move-line 1))
  "Move to the next status line.")
(define-command "git-prev-line" (lambda () (git--move-line -1))
  "Move to the previous status line.")
(define-command "git-quit"
  (lambda () (switch-buffer "*scratch*") (set-mode "normal"))
  "Leave the git status buffer.")

(map-key "git-status" "s" "git-stage")
(map-key "git-status" "u" "git-unstage")
(map-key "git-status" "g" "git-refresh")
(map-key "git-status" "j" "git-next-line")
(map-key "git-status" "k" "git-prev-line")
(map-key "git-status" "q" "git-quit")
