;; kmacs phase-0 daemon, s7 edition.
;;
;; Round 2: the host owns a poll() event loop and scheme is a callback
;; target -- (dispatch-chunk id str) and (dispatch-closed id) are called by C.
;; This mirrors the phase-1 shape, where the editor core owns the loop.
;;
;; Host provides: (kak-send cmds) (log-line s) (spawn-stream cmd) (host-stop)
;;                *session* *fifo-path* *template-path* *fifo-id*

;; ---- small string library (s7 ships few batteries) ----------------------

(define (file->string path)
  (call-with-input-file path
    (lambda (p)
      (let loop ((chunks ()) (line (read-line p)))
        (if (eof-object? line)
            (apply string-append (reverse chunks))
            (loop (cons (string-append line "\n") chunks) (read-line p)))))))

(define (string-replace-all s from to)
  (let loop ((acc "") (rest s))
    (let ((i (string-position from rest)))
      (if i
          (loop (string-append acc (substring rest 0 i) to)
                (substring rest (+ i (string-length from))))
          (string-append acc rest)))))

;; kakoune single-quoted strings escape ' by doubling it
(define (kak-quote s)
  (string-append "'" (string-replace-all s "'" "''") "'"))

;; split "type|field|rest" at the first two pipes only
(define (split-event line)
  (let ((i (char-position #\| line)))
    (if (not i)
        (list line "" "")
        (let* ((type (substring line 0 i))
               (rest1 (substring line (+ i 1)))
               (j (char-position #\| rest1)))
          (if (not j)
              (list type rest1 "")
              (list type (substring rest1 0 j) (substring rest1 (+ j 1))))))))

(define (word-count s)
  (let loop ((i 0) (in-word #f) (n 0))
    (if (= i (length s))
        (if in-word (+ n 1) n)
        (let ((ws (char-whitespace? (s i))))
          (loop (+ i 1) (not ws) (if (and in-word ws) (+ n 1) n))))))

;; ---- cooperative tasks over host callbacks (round 3) --------------------
;;
;; Janet gets sequential-looking stream code from fibers; s7 gets the same
;; from first-class continuations, with the C poll loop as the only
;; scheduler. A task calls (await-line id), which captures a continuation
;; and jumps back to the host; dispatch-chunk resumes it when a line is
;; ready. Tasks always exit by jumping to the live scheduler continuation,
;; never by returning into a host callback frame that already ended.

(define *scheduler-k* #f)              ; live exit back to the current host callback
(define *waiters* (make-hash-table))   ; source id -> suspended continuation
(define *queues*  (make-hash-table))   ; source id -> list of pending lines
(define *closed*  (make-hash-table))   ; source id -> #t after EOF

(define (resume-with thunk)
  ;; run task code with a scheduler exit on offer; restore the previous one
  ;; whether the code completes or jumps out
  (let ((prev *scheduler-k*))
    (call/cc
     (lambda (return)
       (set! *scheduler-k* return)
       (thunk)))
    (set! *scheduler-k* prev)))

(define (spawn-task thunk)
  (resume-with (lambda () (thunk) (*scheduler-k* #t))))

(define (enqueue-line! id line)
  (hash-table-set! *queues* id
                   (append (or (hash-table-ref *queues* id) ()) (list line))))

(define (pop-line! id)
  (let ((q (or (hash-table-ref *queues* id) ())))
    (and (pair? q)
         (begin (hash-table-set! *queues* id (cdr q))
                (car q)))))

(define (await-line id)
  ;; next line from source id; suspends the task while none is ready;
  ;; #f once the source is closed and drained
  (let poll ()
    (or (pop-line! id)
        (if (hash-table-ref *closed* id)
            #f
            (begin
              (call/cc
               (lambda (k)
                 (hash-table-set! *waiters* id k)
                 (*scheduler-k* #t)))
              (poll))))))

(define (pump! id)
  ;; resume the waiting task as long as it has lines (or EOF) to see
  (let loop ()
    (let ((k (hash-table-ref *waiters* id)))
      (when (and k
                 (or (pair? (or (hash-table-ref *queues* id) ()))
                     (hash-table-ref *closed* id)))
        (hash-table-set! *waiters* id #f)
        (resume-with (lambda () (k #t)))
        (loop)))))

;; ---- event handlers ------------------------------------------------------

;; eval in (rootlet) so definitions persist across events -- eval-string's
;; default environment is the caller's transient closure scope
(define (safe-eval-str expr)
  (catch #t
    (lambda () (object->string (eval-string expr (rootlet))))
    (lambda (type info)
      (string-append "error " (object->string type) ": "
                     (catch #t
                       (lambda () (apply format #f info))
                       (lambda a (object->string info)))))))

(define (handle-event type field rest)
  (case (string->symbol (if (equal? type "") "empty" type))
    ((eval)                                 ; field=client, rest=expr
     (let ((result (safe-eval-str rest)))
       (log-line (string-append "eval: " rest " => " result))
       (unless (equal? field "")
         (kak-send (string-append "evaluate-commands -client " field
                                  " %{ info -title kmacs -- " (kak-quote result) " }\n")))))
    ((evalf)                                ; field=outfile, rest=expr
     (let ((result (safe-eval-str rest)))
       (log-line (string-append "evalf: " rest " => " result))
       (kak-send (string-append "echo -to-file " (kak-quote field) " -- "
                                (kak-quote result) "\n"))))
    ((write)                                ; field=path
     (let ((n (word-count (file->string field))))
       (log-line (string-append "write: " field " wc=" (object->string n)))
       (kak-send (string-append "set-option global kmacs_last_wc "
                                (object->string n) "\n"))))
    ((run)                                  ; rest=shell command
     (kak-send "set-option global kmacs_stream\n")
     (let ((sid (spawn-stream rest)))
       (spawn-task
        (lambda ()
          (let loop ((line (await-line sid)))
            (when line
              (handle-stream-line line)
              (loop (await-line sid))))
          (log-line "stream: <done>")
          (kak-send "set-option -add global kmacs_stream '<done>'\n")))))
    ((quit)
     (log-line "detaching")
     (host-stop))
    (else
     (log-line (string-append "unknown event: " type)))))

(define (handle-stream-line line)
  (log-line (string-append "stream: " line))
  (kak-send (string-append "set-option -add global kmacs_stream "
                           (kak-quote line) "\n")))

;; ---- host callbacks: line-buffer each source, dispatch ------------------

(define *line-buffers* (make-hash-table))

(define (dispatch-chunk id chunk)
  (let loop ((data (string-append (or (hash-table-ref *line-buffers* id) "") chunk)))
    (let ((i (char-position #\newline data)))
      (if i
          (begin
            (let ((line (substring data 0 i)))
              (unless (equal? line "")
                (if (equal? id *fifo-id*)
                    (apply handle-event (split-event line))
                    (enqueue-line! id line))))
            (loop (substring data (+ i 1))))
          (hash-table-set! *line-buffers* id data))))
  (unless (equal? id *fifo-id*)
    (pump! id)))

(define (dispatch-closed id)
  (hash-table-set! *line-buffers* id #f)
  (hash-table-set! *closed* id #t)
  (pump! id))

;; ---- attach --------------------------------------------------------------

(kak-send (string-replace-all (file->string *template-path*) "@FIFO@" *fifo-path*))
(log-line (string-append "attached to session " *session* ", fifo " *fifo-path*))
