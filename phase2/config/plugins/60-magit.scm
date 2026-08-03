;;; magit: the parts of the git surface the stock module left out — viewing a
;;; diff, staging and unstaging a single HUNK, writing a commit message, and
;;; reading the log.
;;;
;;; The whole thing is text in, text out. `git diff` produces a unified diff;
;;; splitting that into per-file headers and hunks is a dozen lines of string
;;; work, and staging one hunk is `git apply --cached` fed the file header plus
;;; that one hunk on stdin. Unstaging is the same patch applied `--reverse`
;;; against the index. Committing is `git commit -F -` with the message piped
;;; in. Nothing here needs a native primitive, a git library, or a plumbing
;;; command the porcelain does not already expose — the editor's job is to map
;;; a CURSOR LINE back to a hunk, which is the same label->action pattern the
;;; status buffer, ibuffer, and dired all use.
;;;
;;; Pipelines go through `core-capture` and `pipe--shell-quote`, exactly as the
;;; clipboard does: the command string is fixed here and only DATA is quoted
;;; into it, so no path or message a repository contains can become shell.
;;;
;;; State is per client, because two viewers can be looking at different diffs.

(define *magit-diff-buffer* "*git-diff*")
(define *magit-commit-buffer* "*git-commit*")
(define *magit-log-buffer* "*git-log*")

;; Two header lines — a title and a blank — the same offset the status buffer
;; and dired use, so the shared line helpers work without a special case.
(define *magit-header-lines* 2)

(define *magit-diffs* '())              ; client -> (kind hunk ...)
(define *magit-commit-return* '())      ; client -> buffer to go back to

(define (magit-owner) (or (core-current-client) "batch"))

(define (magit--prefix? line prefix)
  (let ((size (string-length prefix)))
    (and (>= (string-length line) size)
         (string=? (substring line 0 size) prefix))))

;; --- parsing -----------------------------------------------------------------
;; A hunk is recorded as (first-line line-count patch): where it sits in the
;; rendered diff, so the cursor can be mapped back to it, and the self-contained
;; patch that stages it. The patch is the file's header lines followed by this
;; hunk alone, which is precisely what `git apply` wants.

(define (magit--patch header hunk)
  (string-append (join header "\n") "\n" (join hunk "\n") "\n"))

(define (magit--flush header hunk start collected)
  (if (null? hunk)
      collected
      (cons (list start (length hunk)
                  (magit--patch (reverse header) (reverse hunk)))
            collected)))

;; Everything between `diff --git` and the first `@@` is the file header —
;; index lines, mode changes, rename markers, `---`/`+++` — and is carried into
;; every hunk of that file. Taking the whole run rather than naming the lines
;; means a header shape this parser has never seen still applies cleanly.
(define (magit--parse lines)
  (let loop ((rest lines) (index 0) (header '()) (hunk '()) (start 0) (out '()))
    (cond ((null? rest)
           (reverse (magit--flush header hunk start out)))
          ((magit--prefix? (car rest) "diff --git ")
           (loop (cdr rest) (+ index 1) (list (car rest)) '() 0
                 (magit--flush header hunk start out)))
          ((magit--prefix? (car rest) "@@")
           (loop (cdr rest) (+ index 1) header (list (car rest)) index
                 (magit--flush header hunk start out)))
          ((null? hunk)
           (loop (cdr rest) (+ index 1) (cons (car rest) header) '() 0 out))
          (else
           (loop (cdr rest) (+ index 1) header (cons (car rest) hunk) start out)))))

;; --- the diff buffer ---------------------------------------------------------

(define (magit--render buffer text)
  (if (member buffer (core-buffer-names))
      (begin (switch-buffer buffer)
             (set-selections (list (list 0 (core-buffer-length))))
             (replace-selections text "magit"))
      (begin (core-buffer-create buffer text)
             (switch-buffer buffer)))
  (set-selections (list (list 0 0)))
  buffer)

;; `kind` says what the diff IS, and therefore what may be done to it:
;; "unstaged" stages, "staged" unstages, "commit" is history and does neither.
(define (magit--show kind title text)
  (let* ((lines (git--split-lines text))
         (hunks (if (string=? kind "commit") '() (magit--parse lines)))
         (body (if (null? lines) "(no changes)\n"
                   (string-append (join lines "\n") "\n"))))
    (set! *magit-diffs* (put-entry (magit-owner) (cons kind hunks) *magit-diffs*))
    (magit--render *magit-diff-buffer*
                   (string-append title "\n\n" body))
    (set-mode "git-diff")
    (length hunks)))

(define (magit--state) (or (get-entry (magit-owner) *magit-diffs*) (list "commit")))

(define (magit-diff-unstaged)
  (magit--show "unstaged"
               (string-append "git diff — unstaged — branch: " (git-current-branch))
               (git-run "diff")))

(define (magit-diff-staged)
  (magit--show "staged"
               (string-append "git diff — staged — branch: " (git-current-branch))
               (git-run "diff --cached")))

;; The hunk containing the cursor line, or #f between files and in the header.
(define (magit--hunk-at-cursor)
  (let ((line (- (git--cursor-line) *magit-header-lines*)))
    (let loop ((rest (cdr (magit--state))))
      (cond ((null? rest) #f)
            ((and (>= line (caar rest))
                  (< line (+ (caar rest) (cadar rest))))
             (car rest))
            (else (loop (cdr rest)))))))

(define (magit--move-hunk delta)
  (let* ((hunks (cdr (magit--state)))
         (ordered (if (> delta 0) hunks (reverse hunks)))
         (line (- (git--cursor-line) *magit-header-lines*)))
    (let loop ((rest ordered))
      (cond ((null? rest) #f)
            ((if (> delta 0) (> (caar rest) line) (< (caar rest) line))
             (let ((at (git--line-start-offset (+ (caar rest) *magit-header-lines*))))
               (set-selections (list (list at at)))
               (caar rest)))
            (else (loop (cdr rest)))))))

;; Staging is `git apply --cached` fed one hunk; unstaging is the same patch
;; reversed. git does the three-way reasoning, so a hunk that no longer applies
;; is refused with git's own message rather than silently corrupting the index.
(define (magit--apply patch reverse?)
  (core-capture (string-append "printf '%s' " (pipe--shell-quote patch)
                               " | git apply --cached"
                               (if reverse? " --reverse" "") " -")))

(define (magit--stage-hunk reverse?)
  (let ((kind (car (magit--state)))
        (hunk (magit--hunk-at-cursor)))
    (cond ((string=? kind "commit")
           (message "this is a committed diff; nothing to stage") #f)
          ((not hunk) (message "no hunk under the cursor") #f)
          (else
           (let ((result (magit--apply (caddr hunk) reverse?)))
             (if (= 0 (car result))
                 (begin
                   (if (string=? kind "staged") (magit-diff-staged) (magit-diff-unstaged))
                   (message (if reverse? "hunk unstaged" "hunk staged"))
                   #t)
                 (begin (message (string-append "git apply failed: "
                                                (git--chomp (cadr result))))
                        #f)))))))

(define (magit-diff-refresh)
  (if (string=? (car (magit--state)) "staged")
      (magit-diff-staged)
      (magit-diff-unstaged)))

(define (magit-diff-quit)
  (set! *magit-diffs* (remove-key (magit-owner) *magit-diffs*))
  (git--render-status))

;; --- committing --------------------------------------------------------------
;; The message is an ORDINARY BUFFER in insert mode rather than a prompt, so it
;; is multi-line, editable, undoable, and yankable-into like any other text.
;; That costs one thing a prompt gives for free — a submit key — so committing
;; and cancelling are reached through the git leader (SPC g RET, SPC g k),
;; which works from the message buffer without stealing a printable key from it.

;; The buffer is REUSED rather than reset, so a cancelled message is still
;; there when the commit is started again — the draft survives changing your
;; mind about what to stage. A successful commit is what empties it.
(define (magit-commit-start)
  (set! *magit-commit-return*
        (put-entry (magit-owner) (core-buffer-name) *magit-commit-return*))
  (if (member *magit-commit-buffer* (core-buffer-names))
      (switch-buffer *magit-commit-buffer*)
      (begin (core-buffer-create *magit-commit-buffer* "")
             (switch-buffer *magit-commit-buffer*)))
  (let ((end (core-buffer-length)))
    (set-selections (list (list end end))))
  (set-mode "insert")
  (message "commit message — SPC g RET to commit, SPC g k to cancel")
  *magit-commit-buffer*)

(define (magit--blank? text)
  (let ((size (string-length text)))
    (let loop ((at 0))
      (cond ((= at size) #t)
            ((char-whitespace? (string-ref text at)) (loop (+ at 1)))
            (else #f)))))

(define (magit--clear-commit-buffer)
  (switch-buffer *magit-commit-buffer*)
  (unless (= 0 (core-buffer-length))
    (set-selections (list (list 0 (core-buffer-length))))
    (replace-selections "" "magit"))
  (set-selections (list (list 0 0))))

(define (magit-commit-finish)
  (if (not (member *magit-commit-buffer* (core-buffer-names)))
      (begin (message "no commit message buffer") #f)
      (begin
        (switch-buffer *magit-commit-buffer*)
        (let ((text (core-buffer-text)))
          (if (magit--blank? text)
              (begin (message "empty commit message; nothing committed") #f)
              (let ((result (core-capture
                              (string-append "printf '%s' " (pipe--shell-quote text)
                                             " | git commit -q -F -"))))
                (if (= 0 (car result))
                    (begin (magit--clear-commit-buffer)
                           (set-mode "normal")
                           (git--render-status)
                           (message (string-append "committed on "
                                                   (git-current-branch)))
                           #t)
                    (begin (set-mode "normal")
                           (message (string-append "commit failed: "
                                                   (git--chomp (cadr result))))
                           #f))))))))

;; Where a commit was started from. Returning to a git surface means returning
;; to the STATUS buffer, freshly read: the diff the commit was started from is
;; stale the moment the commit lands, and switching to it without re-entering
;; its mode would leave j and k typing letters into a buffer that cannot take
;; them. An ordinary file buffer is returned to as-is, in normal mode.
(define (magit--surface? name)
  (and (member name (list *git-status-buffer* *magit-diff-buffer*
                          *magit-log-buffer* *magit-commit-buffer*))
       #t))

(define (magit--return-from-commit)
  (let ((back (get-entry (magit-owner) *magit-commit-return*)))
    (if (and back (member back (core-buffer-names)) (not (magit--surface? back)))
        (begin (switch-buffer back) (set-mode "normal"))
        (git--render-status))))

;; Cancelling keeps the message: a mistyped SPC g k must not throw away five
;; minutes of writing. The buffer is reused and cleared only on a real commit.
(define (magit-commit-abort)
  (set-mode "normal")
  (magit--return-from-commit)
  (message "commit cancelled; the message is kept in *git-commit*")
  #t)

;; --- the log -----------------------------------------------------------------

(define-option "git-log-count" 50
  (lambda (value) (and (integer? value) (> value 0))))

(define (magit-log)
  (let ((text (git-run (string-append "log --oneline --decorate --max-count="
                                      (number->string (option "git-log-count"))))))
    (magit--render *magit-log-buffer*
      (string-append "git log — branch: " (git-current-branch) "\n\n"
                     (if (string=? text "") "(no commits)\n" text)))
    (set-mode "git-log")
    (git--total-lines)))

;; The short hash is the first field of an --oneline row, so the cursor line is
;; all the identity a commit needs.
(define (magit--commit-at-cursor)
  (let* ((line (git--cursor-line))
         (start (git--line-start-offset line))
         (text (core-buffer-slice start (git--line-start-offset (+ line 1))))
         (space (string-position " " text)))
    (and (>= (- line *magit-header-lines*) 0) space (> space 0)
         (substring text 0 space))))

(define (magit-log-show)
  (let ((commit (magit--commit-at-cursor)))
    (if (not commit)
        (begin (message "no commit on this line") #f)
        (magit--show "commit" (string-append "git show — " commit)
                     (git-run (string-append "show --format=fuller "
                                             (git--shell-quote commit)))))))

(define (magit-log-quit) (git--render-status))

;; --- commands and keys -------------------------------------------------------

(define-command "git-diff-unstaged" (lambda () (magit-diff-unstaged))
  "Show the unstaged diff with hunk staging.")
(define-command "git-diff-staged" (lambda () (magit-diff-staged))
  "Show the staged diff with hunk unstaging.")
(define-command "git-diff-refresh" (lambda () (magit-diff-refresh))
  "Re-read and repaint the diff.")
(define-command "git-diff-quit" (lambda () (magit-diff-quit))
  "Leave the diff and return to the status buffer.")
(define-command "git-stage-hunk" (lambda () (magit--stage-hunk #f))
  "Stage the hunk under the cursor.")
(define-command "git-unstage-hunk" (lambda () (magit--stage-hunk #t))
  "Unstage the hunk under the cursor.")
(define-command "git-next-hunk" (lambda () (magit--move-hunk 1))
  "Move to the next hunk.")
(define-command "git-prev-hunk" (lambda () (magit--move-hunk -1))
  "Move to the previous hunk.")
(define-command "git-commit" (lambda () (magit-commit-start))
  "Open a buffer for a commit message.")
(define-command "git-commit-finish" (lambda () (magit-commit-finish))
  "Commit the staged changes with the message buffer's text.")
(define-command "git-commit-abort" (lambda () (magit-commit-abort))
  "Leave the commit message buffer without committing.")
(define-command "git-log" (lambda () (magit-log))
  "Show the recent commit log.")
(define-command "git-log-show" (lambda () (magit-log-show))
  "Show the commit on the current log line.")
(define-command "git-log-quit" (lambda () (magit-log-quit))
  "Leave the log and return to the status buffer.")

;; A leader of its own, because git has more entry points than the extension
;; leader has spare keys — and because the commit buffer is in insert mode,
;; where the only keys that can mean anything are ones a prefix leads to.
(define-command "git-leader-prefix" (lambda () (set-mode "git-leader"))
  "Read a git command.")
(define-command "git-leader-cancel" (lambda () (set-mode "normal"))
  "Cancel the git leader.")

(map-key "extension-leader" "g" "git-leader-prefix")
(map-key "insert" "\x07" "git-leader-prefix")   ; ctrl-g, for the commit buffer

(add-hint-mode "git-leader")

(map-key "git-leader" "s" "git-status")
(map-key "git-leader" "d" "git-diff-unstaged")
(map-key "git-leader" "D" "git-diff-staged")
(map-key "git-leader" "l" "git-log")
(map-key "git-leader" "c" "git-commit")
(map-key "git-leader" "ret" "git-commit-finish")
(map-key "git-leader" "k" "git-commit-abort")
(map-key "git-leader" "escape" "git-leader-cancel")

;; The status buffer gains the verbs it was missing.
(map-key "git-status" "d" "git-diff-unstaged")
(map-key "git-status" "D" "git-diff-staged")
(map-key "git-status" "c" "git-commit")
(map-key "git-status" "l" "git-log")

(map-key "git-diff" "s" "git-stage-hunk")
(map-key "git-diff" "u" "git-unstage-hunk")
(map-key "git-diff" "j" "git-next-line")
(map-key "git-diff" "k" "git-prev-line")
(map-key "git-diff" "down" "git-next-line")
(map-key "git-diff" "up" "git-prev-line")
(map-key "git-diff" "n" "git-next-hunk")
(map-key "git-diff" "p" "git-prev-hunk")
(map-key "git-diff" "g" "git-diff-refresh")
(map-key "git-diff" "c" "git-commit")
(map-key "git-diff" "q" "git-diff-quit")
(map-key "git-diff" "escape" "git-diff-quit")

(map-key "git-log" "j" "git-next-line")
(map-key "git-log" "k" "git-prev-line")
(map-key "git-log" "down" "git-next-line")
(map-key "git-log" "up" "git-prev-line")
(map-key "git-log" "ret" "git-log-show")
(map-key "git-log" "q" "git-log-quit")
(map-key "git-log" "escape" "git-log-quit")

;; a departed client's diff state is state nothing will ever close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *magit-diffs* (remove-key client *magit-diffs*))
    (set! *magit-commit-return* (remove-key client *magit-commit-return*))))
