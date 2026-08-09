;;; Cross-workspace attention dashboard. Advertisements remain snapshots;
;;; choosing a row delegates to the normal context-preserving workspace path.

(define *workspace-dashboard-status-provider*
  (list (lambda ()
          (list (cons "buildStatus" "unknown")
                (cons "testStatus" "unknown")
                (cons "attention" (vector))))))

(define (set-workspace-dashboard-status-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "dashboard status provider must be a procedure"))
  (set-car! *workspace-dashboard-status-provider* procedure)
  #t)

(define (workspace-dashboard-current-status)
  (let ((status ((car *workspace-dashboard-status-provider*))))
    (unless (list? status)
      (error 'wrong-type-arg "dashboard status provider must return an object"))
    (let ((build (jget status "buildStatus"))
          (test (jget status "testStatus"))
          (attention (jget status "attention")))
      (list (cons "buildStatus" (if (string? build) build "unknown"))
            (cons "testStatus" (if (string? test) test "unknown"))
            (cons "attention"
                  (cond ((and (vector? attention)
                              (all? string? (vector->list attention))) attention)
                        ((and (list? attention) (all? string? attention))
                         (list->vector attention))
                        (else (vector))))))))

(define (workspace-dashboard--number value)
  (if (and (integer? value) (>= value 0)) value 0))

(define (workspace-dashboard-summary entry)
  (let* ((session (car entry))
         (info (and (pair? (cdr entry)) (cadr entry)))
         (structured (if (pair? info) info '()))
         (agents (jget structured "agents"))
         (attention (jget structured "attention")))
    (list (cons "session" session)
          (cons "workspace" (let ((value (jget structured "workspace")))
                               (if (string? value) value session)))
          (cons "branch" (let ((value (jget structured "branch")))
                            (if (string? value) value "")))
          (cons "agents" (if (vector? agents) (vector-length agents) 0))
          (cons "modified"
                (workspace-dashboard--number (jget structured "modifiedBuffers")))
          (cons "proposals"
                (workspace-dashboard--number (jget structured "pendingProposals")))
          (cons "build" (let ((value (jget structured "buildStatus")))
                           (if (string? value) value "unknown")))
          (cons "test" (let ((value (jget structured "testStatus")))
                          (if (string? value) value "unknown")))
          (cons "attention"
                (if (and (vector? attention)
                         (all? string? (vector->list attention)))
                    attention (vector))))))

(define (workspace-dashboard-needs-attention? summary)
  (or (> (jget summary "proposals") 0)
      (> (vector-length (jget summary "attention")) 0)
      (member (jget summary "build") '("failed" "failing" "error"))
      (member (jget summary "test") '("failed" "failing" "error"))))

(define (workspace-dashboard-summaries)
  (let ((summaries (map workspace-dashboard-summary (workspace-sessions))))
    (append (investigation-filter workspace-dashboard-needs-attention? summaries)
            (investigation-filter
              (lambda (summary) (not (workspace-dashboard-needs-attention? summary)))
              summaries))))

(define (workspace-dashboard-label summary)
  (let ((branch (jget summary "branch"))
        (attention (jget summary "attention")))
    (string-append
      (if (workspace-dashboard-needs-attention? summary) "! " "  ")
      (jget summary "workspace")
      (if (string=? branch "") "" (string-append " · " branch))
      " · " (number->string (jget summary "agents")) " agents"
      " · " (number->string (jget summary "modified")) " modified"
      " · " (number->string (jget summary "proposals")) " proposals"
      " · build:" (jget summary "build")
      " · test:" (jget summary "test")
      (if (> (vector-length attention) 0)
          (string-append " · " (number->string (vector-length attention)) " attention") ""))))

(define (workspace-dashboard)
  (let ((summaries (workspace-dashboard-summaries)))
    (open-picker
      (if (null? summaries) '()
          (apply append
            (map (lambda (summary)
                   (let ((session (jget summary "session")))
                     (cons
                       (list (workspace-dashboard-label summary)
                             (lambda () (workspace-switch session)))
                       (map (lambda (message)
                              (list (string-append "    ! " message)
                                    (lambda () (workspace-switch session))))
                            (vector->list (jget summary "attention"))))))
                 summaries))))))

(define-command "workspace-dashboard" workspace-dashboard
  "Show cross-workspace agents, changes, proposals, builds, tests, and attention.")
