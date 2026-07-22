;;; Tmux host adapter for the workspace fabric. Workspace identity and host
;;; target come from the registry; tmux placement is never editor identity.

(define *tmux-command-provider* (list core-capture))
(define *tmux-create-provider* (list (lambda (session info target) #f)))
(define *tmux-follow-provider*
  (list (lambda (session agent info target)
          (tmux-workspace-activate session))))

(define (set-tmux-command-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "tmux command provider must be a procedure"))
  (set-car! *tmux-command-provider* procedure)
  #t)

(define (set-tmux-create-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "tmux create provider must be a procedure"))
  (set-car! *tmux-create-provider* procedure)
  #t)

(define (set-tmux-follow-action-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "tmux follow provider must be a procedure"))
  (set-car! *tmux-follow-provider* procedure)
  #t)

(define (tmux-workspace-entry session)
  (let loop ((entries (workspace-sessions)))
    (cond ((null? entries) #f)
          ((string=? session (caar entries)) (car entries))
          (else (loop (cdr entries))))))

(define (tmux-workspace-target session info)
  (let ((configured (and (pair? info) (jget info "hostTarget")))
        (workspace (and (pair? info) (jget info "workspace"))))
    (cond ((and (string? configured) (not (string=? configured ""))) configured)
          ((and (string? workspace) (not (string=? workspace ""))) workspace)
          (else session))))

(define (tmux-run command)
  ((car *tmux-command-provider*) command))

(define (tmux-result-success? result)
  (and (pair? result) (integer? (car result)) (= 0 (car result))))

(define (tmux-workspace-activate session)
  (let* ((entry (tmux-workspace-entry session))
         (info (and entry (cadr entry)))
         (target (tmux-workspace-target session info))
         (selected (tmux-run
                     (string-append "tmux select-window -t "
                                    (git--shell-quote target)))))
    (if (tmux-result-success? selected)
        target
        ((car *tmux-create-provider*) session info target))))

(define (tmux-workspace-follow session agent)
  (let* ((entry (tmux-workspace-entry session))
         (info (and entry (cadr entry)))
         (target (tmux-workspace-target session info)))
    ((car *tmux-follow-provider*) session agent info target)))

(define (install-tmux-workspace-provider)
  (set-workspace-window-provider tmux-workspace-activate)
  (set-workspace-follow-provider tmux-workspace-follow)
  #t)

(define-command "workspace-use-tmux" install-tmux-workspace-provider
  "Use tmux as the workspace-fabric host adapter.")
