;;; Asynchronous process policy over the native event-loop pipe mechanism.

(define *jobs* '())

(define (spawn-job command)
  (let ((id (core-spawn-job command)))
    (set! *jobs* (put-entry id (list "" #f #f) *jobs*))
    id))

(define (job-state id)
  (or (get-entry id *jobs*) (error 'unknown-job "unknown asynchronous job")))

(define (job-output id chunk done status)
  (let* ((state (or (get-entry id *jobs*) (list "" #f #f)))
         (next (list (string-append (car state) chunk) done status)))
    (set! *jobs* (put-entry id next *jobs*))
    (run-hook "job-output" id chunk done status)
    next))
