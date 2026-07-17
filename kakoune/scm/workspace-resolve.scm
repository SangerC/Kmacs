;; kmacs stock extension: the workspace resolution provider chain
;; (DESIGN §9.5). Providers are asked in priority order when the editor
;; resolves a path; the first claimant configures the workspace. Meaning
;; lives here and in future provider extensions — core only holds the
;; shape (roots + metadata + identity).
;;
;; Stock chain: explicit (10, an already-configured workspace wins) ->
;; [workspace managers plug in between] -> git fallback (50, walk up to
;; .git; handles worktrees, whose .git is a file) -> bare directory (100).

(define kmacs--ws-providers ())   ; sorted list of (priority name fn)

(define (kak-workspace-register-provider name priority fn)
  "(kak-workspace-register-provider name priority fn) add a workspace provider; fn: path -> #f | (id roots meta-pairs)"
  (set! kmacs--ws-providers
        (sort! (cons (list priority name fn) kmacs--ws-providers)
               (lambda (a b) (< (car a) (car b)))))
  #t)

(define (kmacs--ws-apply ws)
  (kak-workspace-set-id (car ws))
  (for-each kak-workspace-add-root (cadr ws))
  (for-each (lambda (kv) (kak-workspace-meta-set (car kv) (cadr kv)))
            (caddr ws)))

(define (kak-workspace-resolve path)
  "(kak-workspace-resolve path) run the provider chain for path; returns the winning provider name or #f"
  (let loop ((providers kmacs--ws-providers))
    (if (null? providers)
        #f
        (let ((claim ((caddr (car providers)) path)))
          (if claim
              (begin (kmacs--ws-apply claim)
                     (cadr (car providers)))
              (loop (cdr providers)))))))

(define (kmacs--dirname path)
  (let loop ((i (- (length path) 1)))
    (cond ((< i 0) #f)
          ((char=? (path i) #\/) (if (= i 0) "/" (substring path 0 i)))
          (else (loop (- i 1))))))

;; explicit: an already-configured workspace is never re-resolved over
(kak-workspace-register-provider "explicit" 10
  (lambda (path)
    (and (not (null? (kak-workspace-roots)))
         (list (kak-workspace-id) () ()))))

;; git fallback: nearest ancestor with .git (dir, or file for worktrees)
(kak-workspace-register-provider "git" 50
  (lambda (path)
    (let loop ((dir path))
      (cond ((not dir) #f)
            ((kak-file-exists (string-append dir "/.git"))
             (list dir (list dir) (list (list "provider" "git"))))
            ((string=? dir "/") #f)
            (else (loop (kmacs--dirname dir)))))))

;; bare directory: the degenerate one-root workspace
(kak-workspace-register-provider "bare" 100
  (lambda (path)
    (list path (list path) (list (list "provider" "bare")))))

(kak-defsig "kak-workspace-resolve" "run the workspace provider chain for a path" 'string #f
  '("path" string "directory to resolve"))
(for-each kmacs--wrap-contract! '("kak-workspace-resolve"))

(kak-define-command "kmacs-workspace-resolve"
  (lambda (path) (kak-workspace-resolve path)))

;; auto-resolve the server's working directory once the session is up
(kak-exec "hook -group kmacs global KakBegin .* %{ try %{ kmacs-workspace-resolve %sh{pwd} } }")
