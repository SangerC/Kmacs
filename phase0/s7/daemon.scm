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
     (spawn-stream rest))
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
                    (handle-stream-line line))))
            (loop (substring data (+ i 1))))
          (hash-table-set! *line-buffers* id data)))))

(define (dispatch-closed id)
  (hash-table-set! *line-buffers* id #f)
  (log-line "stream: <done>")
  (kak-send "set-option -add global kmacs_stream '<done>'\n"))

;; ---- attach --------------------------------------------------------------

(kak-send (string-replace-all (file->string *template-path*) "@FIFO@" *fifo-path*))
(log-line (string-append "attached to session " *session* ", fifo " *fifo-path*))
