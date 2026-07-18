;; kmacs stock extension: git — the Magit test, first form.
;;
;; Reads git state via kak-capture (blocking, user-action band) and
;; presents it in scratch buffers, with the label->action model of a real
;; git UI. Pure scheme over the FFI, following the git.kak precedent:
;; ships in the box, not in core; core stays VCS-agnostic (DESIGN §9.5).

(define (git-run args)
  "(git-run args) run git with args in the workspace, return stdout"
  (kak-capture (string-append "git " args " 2>&1")))

(define (git-current-branch)
  "(git-current-branch) current branch name, or \"\" outside a repo"
  (let ((out (git-run "rev-parse --abbrev-ref HEAD")))
    ;; strip trailing newline
    (if (and (> (length out) 0) (char=? (out (- (length out) 1)) #\newline))
        (substring out 0 (- (length out) 1))
        out)))

;; parse `git status --porcelain` into (code . path) entries
(define (git-status-entries)
  "(git-status-entries) list of (status-code path) from git status --porcelain"
  (let ((out (git-run "status --porcelain")))
    (let loop ((lines (kmacs--split-lines out)) (acc ()))
      (if (null? lines)
          (reverse acc)
          (let ((line (car lines)))
            (if (< (length line) 4)
                (loop (cdr lines) acc)
                (loop (cdr lines)
                      (cons (list (substring line 0 2) (substring line 3)) acc))))))))

(define (kmacs--split-lines s)
  (let loop ((i 0) (start 0) (acc ()))
    (cond ((= i (length s))
           (reverse (if (> i start) (cons (substring s start i) acc) acc)))
          ((char=? (s i) #\newline)
           (loop (+ i 1) (+ i 1) (if (> i start) (cons (substring s start i) acc) acc)))
          (else (loop (+ i 1) start acc)))))

;; render a scratch buffer from text via a register (no execute-keys
;; escaping headaches); needs a client context, so it runs for a client
(define (kmacs--show-scratch client name text)
  (kak-set-register "k" (list text))
  (let ((pfx (if (equal? client "") "" (string-append "evaluate-commands -client " client " "))))
    (kak-exec (string-append pfx "%{ edit -scratch " name
                             "; execute-keys %{%\"kR} }"))))

(define (git-status-text)
  "(git-status-text) a human-readable git status summary"
  (let ((branch (git-current-branch))
        (entries (git-status-entries)))
    (string-append
     "git status — branch: " branch "\n\n"
     (if (null? entries)
         "(working tree clean)\n"
         (apply string-append
                (map (lambda (e) (string-append "  " (car e) " " (cadr e) "\n"))
                     entries))))))

;; :git-status — Magit-style status buffer for the current client
(kak-define-command "git-status"
  (lambda ()
    (kmacs--show-scratch (kak-current-client) "*git-status*" (git-status-text))))

;; :git-blame-line <file> <line> — one-line blame, to the status line
(kak-define-command "git-blame-line"
  (lambda (file line)
    (let ((out (git-run (string-append "blame -L " line "," line " --porcelain -- " file))))
      (kak-exec (string-append "echo -- " (kak-quote
                                           (car (kmacs--split-lines out))))))))

(kak-defsig "git-current-branch" "current git branch name" 'string #f)
(kak-defsig "git-status-entries" "parsed git status --porcelain entries as (code path) pairs" 'list #f)
(kak-defsig "git-status-text" "human-readable git status summary" 'string #f)
(for-each kmacs--wrap-contract! '("git-current-branch"))
