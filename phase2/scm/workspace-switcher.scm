;;; Workspace switcher policy (DESIGN §9.6). Discovery and window activation
;;; are providers; this layer only turns discovered sessions into picker
;;; actions. The native same-owner socket registry is the default discovery
;;; provider; tests and alternate hosts may replace either provider.

(define *workspace-session-provider* (list core-workspace-sessions))
(define *workspace-window-provider* (list (lambda (session) #f)))

(define (set-workspace-session-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "workspace session provider must be a procedure"))
  (set-car! *workspace-session-provider* procedure)
  #t)

(define (set-workspace-window-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "workspace window provider must be a procedure"))
  (set-car! *workspace-window-provider* procedure)
  #t)

(define (workspace-sessions)
  (let ((sessions ((car *workspace-session-provider*))))
    (unless (list? sessions)
      (error 'wrong-type-arg "workspace session provider must return a list"))
    sessions))

(define (workspace-announce info)
  ;; Reap only advertisements whose sockets are already absent, then publish
  ;; this session atomically. A stale socket is deliberately still live here.
  (core-workspace-reap)
  (core-workspace-announce (canonical-name info)))

(define (workspace-reap) (core-workspace-reap))

(define (workspace-switch session)
  ((car *workspace-window-provider*) (canonical-name session)))

(define (workspace-switcher-label entry)
  (unless (and (pair? entry) (string? (car entry))
               (pair? (cdr entry))
               (or (not (cadr entry)) (string? (cadr entry))))
    (error 'wrong-type-arg "workspace session must be (name info-or-#f)"))
  (if (cadr entry)
      (string-append (car entry) " - " (cadr entry))
      (car entry)))

(define (workspace-switcher)
  (open-picker
    (map (lambda (entry)
           (let ((session (car entry)))
             (list (workspace-switcher-label entry)
                   (lambda () (workspace-switch session)))))
         (workspace-sessions))))

(define-command "workspace-switcher" workspace-switcher
  "Choose a discovered workspace session through the window provider.")
