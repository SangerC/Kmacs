;;; Asynchronous process policy over the native event-loop pipe mechanism.

(define *jobs* '())
(define *line-jobs* '())

(define (spawn-job command)
  (let ((id (core-spawn-job command)))
    (set! *jobs* (put-entry id (list "" #f #f) *jobs*))
    id))

(define (job-state id)
  (or (get-entry id *jobs*) (error 'unknown-job "unknown asynchronous job")))

;; A long-lived process with a writable stdin, for request/response protocols
;; (the LSP transport). Output accumulates on the same job-output path as
;; spawn-job, so a framing layer consumes it exactly like spawn-line-job.
(define (spawn-process command)
  (let ((id (core-spawn-process command)))
    (set! *jobs* (put-entry id (list "" #f #f) *jobs*))
    id))

(define (job-write id data) (core-job-write id data))
(define (job-kill id) (core-job-kill id))

(define (split-job-lines text)
  (let loop ((characters (string->list text)) (current '()) (lines '()))
    (cond ((null? characters)
           (list (reverse lines) (list->string (reverse current))))
          ((char=? (car characters) #\newline)
           (loop (cdr characters) '()
                 (cons (list->string (reverse current)) lines)))
          (else (loop (cdr characters) (cons (car characters) current) lines)))))

(define (deliver-job-line handler line)
  (catch #t
    (lambda () (handler line))
    (lambda failure
      (message "job line handler error")
      'job-handler-error)))

(define (dispatch-job-lines id chunk done status)
  (let ((line-state (get-entry id *line-jobs*)))
    (when line-state
      (let* ((handler (car line-state))
             (split (split-job-lines (string-append (cadr line-state) chunk)))
             (lines (car split))
             (pending (cadr split)))
        (for-each (lambda (line) (deliver-job-line handler line)) lines)
        (when (and done (not (string=? pending "")))
          (deliver-job-line handler pending))
        (if done
            (set! *line-jobs* (remove-key id *line-jobs*))
            (set! *line-jobs* (put-entry id (list handler pending) *line-jobs*)))))))

;; A long-lived child whose stdout is delivered LINE BY LINE, for the protocols
;; that are newline-framed rather than length-framed: ACP, tmux control mode.
;; `core-spawn-process` directly rather than `spawn-process`, so the raw bytes
;; are not also accumulated in *jobs* -- these connections run for hours and
;; would grow an unbounded string there. The handler receives each line, and
;; the symbol 'closed when the child exits.
(define *line-processes* '())           ; job id -> (handler . pending bytes)

(define (deliver-process-line handler payload)
  (catch #t
    (lambda () (handler payload))
    (lambda failure (message "line process handler error") 'line-handler-error)))

(define (dispatch-process-lines id chunk done status)
  (let ((state (get-entry id *line-processes*)))
    (when state
      (let ((handler (car state)))
        (let loop ((buffer (string-append (cdr state) chunk)))
          (let ((cut (string-position "\n" buffer)))
            (cond (cut (deliver-process-line handler (substring buffer 0 cut))
                       (loop (substring buffer (+ cut 1))))
                  (done
                   (set! *line-processes* (remove-key id *line-processes*))
                   (unless (string=? buffer "")
                     (deliver-process-line handler buffer))
                   (deliver-process-line handler 'closed))
                  (else
                   (set! *line-processes*
                         (put-entry id (cons handler buffer) *line-processes*))))))))))

(add-hook "job-output" dispatch-process-lines)

;; The handler needs the id the spawn is about to return, so it reads it out of
;; a cell filled in immediately afterwards. Nothing can arrive in between --
;; output is delivered from the event loop, not from inside the spawn.
(define (spawn-line-process command handler)
  (unless (procedure? handler)
    (error 'wrong-type-arg "a line process handler must be a procedure"))
  (let ((slot (list #f)))
    (let ((id (core-spawn-process command)))
      (set! *line-processes*
            (put-entry id (cons (lambda (payload) (handler (car slot) payload)) "")
                       *line-processes*))
      (set-car! slot id)
      id)))

(define (spawn-line-job command handler)
  (unless (procedure? handler) (error 'wrong-type-arg "line handler must be a procedure"))
  (let ((id (spawn-job command)))
    (set! *line-jobs* (put-entry id (list handler "") *line-jobs*))
    id))

(define (append-job-buffer-line name line)
  (let ((previous (core-buffer-name)))
    (core-buffer-switch name)
    (let* ((end (core-buffer-length))
           (outcome
             (catch #t
               (lambda ()
                 (core-apply-transaction "process" (core-buffer-version)
                                         (list (list end end (string-append line "\n"))))
                 (list #t))
               (lambda failure (list #f failure)))))
      (core-buffer-switch previous)
      (unless (car outcome) (apply error (cadr outcome))))))

(define (spawn-buffer-job name command)
  (let ((key (canonical-name name)))
    (core-buffer-create key "")
    (spawn-line-job command (lambda (line) (append-job-buffer-line key line)))))

(define (job-output id chunk done status)
  ;; Only jobs explicitly registered in *jobs* accumulate their raw output;
  ;; framed/streamed jobs (spawn-frame-job) run the hook without buffering, so
  ;; a long-lived server does not grow an unbounded string here.
  (let ((state (get-entry id *jobs*)))
    (when state
      (set! *jobs* (put-entry id (list (string-append (car state) chunk) done status) *jobs*)))
    (run-hook "job-output" id chunk done status)))

(add-hook "job-output" dispatch-job-lines)
