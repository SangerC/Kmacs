;;; Git worktree navigation for the workspace fabric. Git discovers repository
;;; structure; the workspace registry says which worktrees already have a
;;; server; trusted host policy decides how a missing surface is launched.

(define *git-worktree-command-provider* (list git-run))
(define *git-worktree-open-provider* (list (lambda (entry) #f)))

(define (set-git-worktree-command-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "git worktree command provider must be a procedure"))
  (set-car! *git-worktree-command-provider* procedure)
  #t)

(define (set-git-worktree-open-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "git worktree open provider must be a procedure"))
  (set-car! *git-worktree-open-provider* procedure)
  #t)

(define (git-worktree--field line)
  (let ((space (let loop ((index 0))
                 (cond ((= index (string-length line)) #f)
                       ((char=? (string-ref line index) #\space) index)
                       (else (loop (+ index 1)))))))
    (if space
        (cons (substring line 0 space)
              (substring line (+ space 1)))
        (cons line #t))))

(define (git-worktree--lines text)
  (let ((size (string-length text)))
    (let loop ((index 0) (start 0) (lines '()))
      (cond ((= index size)
             (reverse (cons (substring text start index) lines)))
            ((char=? (string-ref text index) #\newline)
             (loop (+ index 1) (+ index 1)
                   (cons (substring text start index) lines)))
            (else (loop (+ index 1) start lines))))))

(define (git-worktree-parse text)
  "Parse git worktree list --porcelain into metadata alists."
  (let loop ((lines (append (git-worktree--lines text) (list "")))
             (entry '()) (entries '()))
    (if (null? lines)
        (reverse entries)
        (let ((line (car lines)))
          (if (string=? line "")
              (loop (cdr lines) '()
                    (if (null? entry) entries (cons (reverse entry) entries)))
              (loop (cdr lines) (cons (git-worktree--field line) entry) entries))))))

(define (git-worktrees)
  (git-worktree-parse
    ((car *git-worktree-command-provider*) "worktree list --porcelain")))

(define (git-worktree--branch entry)
  (let ((branch (jget entry "branch")))
    (if (and (string? branch)
             (>= (string-length branch) 11)
             (string=? (substring branch 0 11) "refs/heads/"))
        (substring branch 11)
        (if (jget entry "detached") "detached" (or branch "")))))

(define (git-worktree-session entry)
  (let ((path (jget entry "worktree")))
    (let loop ((sessions (workspace-sessions)))
      (if (null? sessions) #f
          (let ((info (cadar sessions)))
            (if (and (pair? info) (string? (jget info "worktree"))
                     (string=? path (jget info "worktree")))
                (caar sessions)
                (loop (cdr sessions))))))))

(define (git-worktree-label entry)
  (let ((path (or (jget entry "worktree") ""))
        (branch (git-worktree--branch entry))
        (session (git-worktree-session entry)))
    (string-append branch " · " path (if session " · running" ""))))

(define (git-worktree-activate path)
  (unless (string? path)
    (error 'wrong-type-arg "git worktree path must be a string"))
  (let loop ((entries (git-worktrees)))
    (if (null? entries)
        (error 'unknown-worktree path)
        (let ((entry (car entries)))
          (if (and (string? (jget entry "worktree"))
                   (string=? path (jget entry "worktree")))
              (let ((session (git-worktree-session entry)))
                (if session
                    (workspace-switch session)
                    ((car *git-worktree-open-provider*) entry)))
              (loop (cdr entries)))))))

(define (git-worktree-picker)
  (open-picker
    (map (lambda (entry)
           (let ((path (jget entry "worktree")))
             (list (git-worktree-label entry)
                   (lambda () (git-worktree-activate path)))))
         (git-worktrees))))

(define (git-worktree-create path branch)
  (unless (and (string? path) (not (string=? path ""))
               (string? branch) (not (string=? branch "")))
    (error 'invalid-worktree "worktree path and branch must be non-empty"))
  ((car *git-worktree-command-provider*)
    (string-append "worktree add -- " (git--shell-quote path) " "
                   (git--shell-quote branch)))
  (let ((entry (list (cons "worktree" path)
                     (cons "branch" (string-append "refs/heads/" branch)))))
    ((car *git-worktree-open-provider*) entry)))

(define-command "git-worktrees" git-worktree-picker
  "Choose a Git worktree and activate its workspace surface.")

(map-key "git-status" "w" "git-worktrees")
