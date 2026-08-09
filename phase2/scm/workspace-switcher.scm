;;; Workspace switcher policy (DESIGN §9.6). Discovery and window activation
;;; are providers; this layer only turns discovered sessions into picker
;;; actions. The native same-owner socket registry is the default discovery
;;; provider; tests and alternate hosts may replace either provider.

(define *workspace-session-provider* (list core-workspace-sessions))
(define *workspace-window-provider* (list (lambda (session) #f)))
(define *workspace-follow-provider*
  (list (lambda (session agent) ((car *workspace-window-provider*) session))))
(define *workspace-buffer-provider*
  (list (lambda (session buffer path) ((car *workspace-window-provider*) session))))
(define *workspace-contexts* '())       ; identity -> last local workspace context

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

(define (set-workspace-follow-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "workspace follow provider must be a procedure"))
  (set-car! *workspace-follow-provider* procedure)
  #t)

(define (set-workspace-buffer-provider procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "workspace buffer provider must be a procedure"))
  (set-car! *workspace-buffer-provider* procedure)
  #t)

(define (workspace-capture-context)
  (let ((client (core-current-client)))
    (when client
      (set! *workspace-contexts*
            (put-entry
              client
              (list (cons "buffer" (core-buffer-name))
                    (cons "selections" (selections))
                    (cons "mode" (mode))
                    (cons "investigation" (investigation-active-root))
                    (cons "ibufferGrouping" (ibuffer-grouping)))
              *workspace-contexts*)))
    (and client (get-entry client *workspace-contexts*))))

(define (workspace-context . rest)
  (get-entry (if (null? rest) (or (core-current-client) "batch")
                 (canonical-name (car rest)))
             *workspace-contexts*))

(define (workspace-restore-context client)
  (let ((context (get-entry (canonical-name client) *workspace-contexts*)))
    (when context
      (let ((buffer (jget context "buffer"))
            (saved (jget context "selections"))
            (saved-mode (jget context "mode"))
            (root (jget context "investigation"))
            (grouping (jget context "ibufferGrouping")))
        (when (and buffer (member buffer (core-buffer-names)))
          (when saved (set-client-selection client buffer saved))
          (core-steer-client client buffer))
        (when saved-mode (set-mode-for client saved-mode))
        (when root
          (set! *investigation-roots* (put-entry client root *investigation-roots*)))
        (when grouping
          (set! *ibuffer-grouping* (put-entry client grouping *ibuffer-grouping*))))
      context)))

(define (workspace-sessions)
  (let ((sessions ((car *workspace-session-provider*))))
    (unless (list? sessions)
      (error 'wrong-type-arg "workspace session provider must return a list"))
    (map (lambda (entry)
           (if (and (pair? entry) (pair? (cdr entry))
                    (string? (cadr entry)) (> (string-length (cadr entry)) 0)
                    (char=? (string-ref (cadr entry) 0) #\{))
               (list (car entry)
                     (catch #t (lambda () (json-parse (cadr entry)))
                       (lambda ignored (cadr entry))))
               entry))
         sessions)))

(define (workspace--chomp text)
  (let ((size (string-length text)))
    (if (and (> size 0) (char=? (string-ref text (- size 1)) #\newline))
        (substring text 0 (- size 1)) text)))

(define (workspace--git root arguments)
  (if (not root) #f
      (catch #t
        (lambda ()
          (let ((result (core-capture
                          (string-append "git -C " (git--shell-quote root) " " arguments))))
            (and (= 0 (car result)) (workspace--chomp (cadr result)))))
        (lambda ignored #f))))

(define (workspace-primary-root)
  (and (pair? (workspace-roots)) (car (workspace-roots))))

(define (workspace-modified-buffer-count)
  (let ((original (core-buffer-name)))
    (let loop ((names (core-buffer-names)) (count 0))
      (if (null? names)
          (begin (switch-buffer original) count)
          (begin
            (switch-buffer (car names))
            (loop (cdr names) (+ count (if (core-buffer-modified?) 1 0))))))))

(define (workspace-client-advertisements)
  (list->vector
    (map (lambda (entry)
           (let ((fields (list-ref entry 4)))
             (list (cons "name" (car entry))
                   (cons "profile" (cadr entry))
                   (cons "edits" (caddr entry))
                   (cons "lastVersion" (or (cadddr entry) 'null))
                   (cons "status" (or (get-entry "status" fields) ""))
                   (cons "buffer" (or (get-entry "buffer" fields) ""))
                   (cons "offset" (or (get-entry "offset" fields) "")))))
         (roster))))

(define (workspace-agent-advertisements)
  (let loop ((entries (roster)) (agents '()))
    (if (null? entries) (list->vector (reverse agents))
        (let* ((entry (car entries)) (fields (list-ref entry 4)))
          (if (string=? "agent" (or (get-entry "role" fields) ""))
              (loop (cdr entries)
                    (cons (list (cons "name" (car entry))
                                (cons "profile" (cadr entry))
                                (cons "edits" (caddr entry))
                                (cons "lastVersion" (or (cadddr entry) 'null))
                                (cons "status" (or (get-entry "status" fields) ""))
                                (cons "buffer" (or (get-entry "buffer" fields) ""))
                                (cons "offset" (or (get-entry "offset" fields) "")))
                          agents))
              (loop (cdr entries) agents))))))

(define (workspace-buffer-advertisements)
  (let ((original (core-buffer-name)))
    (let loop ((names (core-buffer-names)) (buffers '()))
      (if (null? names)
          (begin (switch-buffer original) (list->vector (reverse buffers)))
          (begin
            (switch-buffer (car names))
            (let ((entry (list (cons "name" (core-buffer-name))
                               (cons "path" (or (core-buffer-path) ""))
                               (cons "modified" (core-buffer-modified?)))))
              (loop (cdr names) (cons entry buffers))))))))

(define (workspace-current-advertisement)
  (let* ((root (workspace-primary-root))
         (worktree (or (workspace--git root "rev-parse --show-toplevel") root ""))
         (common-git (or (workspace--git root "rev-parse --git-common-dir") ""))
         (branch (or (workspace--git root "rev-parse --abbrev-ref HEAD") ""))
         (dashboard (workspace-dashboard-current-status)))
    (list (cons "version" 1)
          (cons "workspace" (workspace-id))
          (cons "roots" (list->vector (workspace-roots)))
          (cons "repository" common-git)
          (cons "worktree" worktree)
          (cons "branch" branch)
          (cons "clients" (workspace-client-advertisements))
          (cons "agents" (workspace-agent-advertisements))
          (cons "buffers" (workspace-buffer-advertisements))
          (cons "modifiedBuffers" (workspace-modified-buffer-count))
          (cons "pendingProposals" (length (proposal-names)))
          (cons "buildStatus" (jget dashboard "buildStatus"))
          (cons "testStatus" (jget dashboard "testStatus"))
          (cons "attention" (jget dashboard "attention"))
          (cons "host" (or (workspace-meta-get "host") ""))
          (cons "hostTarget" (or (workspace-meta-get "host-target") "")))))

(define (workspace-announce-current)
  (workspace-announce (json-serialize (workspace-current-advertisement))))

(define (workspace-announce info)
  ;; Reap only advertisements whose sockets are already absent, then publish
  ;; this session atomically. A stale socket is deliberately still live here.
  (core-workspace-reap)
  (core-workspace-announce (canonical-name info)))

(define (workspace-reap) (core-workspace-reap))

(define (workspace-switch session)
  (workspace-capture-context)
  ((car *workspace-window-provider*) (canonical-name session)))

(define (workspace-follow session agent)
  (workspace-capture-context)
  ((car *workspace-follow-provider*) (canonical-name session) (canonical-name agent)))

(define (workspace-open-remote-buffer session buffer)
  (let ((wanted-session (canonical-name session))
        (wanted-buffer (canonical-name buffer)))
    (let session-loop ((sessions (workspace-sessions)))
      (if (null? sessions)
          (error 'unknown-workspace-session wanted-session)
          (if (not (string=? wanted-session (caar sessions)))
              (session-loop (cdr sessions))
              (let* ((info (cadar sessions))
                     (buffers (and (pair? info) (jget info "buffers"))))
                (unless (vector? buffers)
                  (error 'unknown-remote-buffer wanted-buffer))
                (let buffer-loop ((entries (vector->list buffers)))
                  (if (null? entries)
                      (error 'unknown-remote-buffer wanted-buffer)
                      (let* ((entry (car entries)) (name (jget entry "name")))
                        (if (and (string? name) (string=? wanted-buffer name))
                            (begin
                              (workspace-capture-context)
                              ((car *workspace-buffer-provider*)
                                wanted-session wanted-buffer
                                (let ((path (jget entry "path")))
                                  (if (string? path) path ""))))
                            (buffer-loop (cdr entries))))))))))))

(define (workspace-agent-label agent)
  (let ((name (or (jget agent "name") "?"))
        (status (or (jget agent "status") ""))
        (buffer (or (jget agent "buffer") ""))
        (edits (or (jget agent "edits") 0)))
    (string-append "  -> " name
      (if (string=? status "") "" (string-append " · " status))
      (if (string=? buffer "") "" (string-append " · " buffer))
      (if (and (integer? edits) (> edits 0))
          (string-append " · " (number->string edits) " edits") ""))))

(define (workspace-buffer-label buffer)
  (let ((name (or (jget buffer "name") "?"))
        (path (or (jget buffer "path") ""))
        (modified (jget buffer "modified")))
    (string-append "  [buf] " name
      (if modified " · modified" "")
      (if (string=? path "") "" (string-append " · " path)))))

(define (workspace-switcher-label entry)
  (unless (and (pair? entry) (string? (car entry))
               (pair? (cdr entry))
               (or (not (cadr entry)) (string? (cadr entry)) (pair? (cadr entry))))
    (error 'wrong-type-arg "workspace session must be (name info-or-#f)"))
  (let ((info (cadr entry)))
    (cond
      ((pair? info)
       (let* ((workspace (or (jget info "workspace") (car entry)))
              (branch (or (jget info "branch") ""))
              (agents (jget info "agents"))
              (agent-count (if (vector? agents) (vector-length agents) 0))
              (modified (or (jget info "modifiedBuffers") 0))
              (proposals (or (jget info "pendingProposals") 0)))
         (string-append workspace
                        (if (string=? branch "") "" (string-append " · " branch))
                        " · " (number->string agent-count) " agent"
                        (if (= agent-count 1) "" "s")
                        " · " (number->string modified) " modified"
                        (if (> proposals 0)
                            (string-append " · " (number->string proposals) " proposals") ""))))
      ((string? info) (string-append (car entry) " - " info))
      (else (car entry)))))

(define (workspace-switcher)
  (let ((sessions (workspace-sessions)))
    (open-picker
      (if (null? sessions) '()
          (apply append
            (map (lambda (entry)
             (let* ((session (car entry)) (info (cadr entry))
                    (agents (and (pair? info) (jget info "agents")))
                    (buffers (and (pair? info) (jget info "buffers"))))
               (append
                 (list (list (workspace-switcher-label entry)
                             (lambda () (workspace-switch session))))
                 (if (vector? agents)
                     (map (lambda (agent)
                            (let ((name (jget agent "name")))
                              (list (workspace-agent-label agent)
                                    (lambda () (workspace-follow session name)))))
                          (vector->list agents)) '())
                 (if (vector? buffers)
                     (map (lambda (buffer)
                            (let ((name (jget buffer "name")))
                              (list (workspace-buffer-label buffer)
                                    (lambda ()
                                      (workspace-open-remote-buffer
                                        session name)))))
                          (vector->list buffers)) '()))))
                 sessions))))))

(define-command "workspace-switcher" workspace-switcher
  "Choose a discovered workspace session through the window provider.")

(add-hook "request-complete" workspace-capture-context)
(add-hook "client-connected" (lambda (client profile) (workspace-restore-context client)))
