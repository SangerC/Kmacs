;;; Content-Length framing over the raw stdout chunk stream, the analogue of
;;; spawn-line-job for a length-prefixed protocol (LSP). A frame is
;;;   Content-Length: N<CR><LF>[other headers...]<CR><LF><CR><LF><N bytes>
;;; The layer accumulates chunks, cuts complete frames, and hands each payload
;;; string to a handler; on process exit it delivers the symbol 'closed. JSON is
;;; a separate concern — the handler parses payloads (see lsp.scm). Framing is
;;; format-agnostic and lives in Scheme; the core only moves bytes.

(define *frame-jobs* '())               ; job id -> (handler . pending-buffer)

;; index of the first occurrence of needle in text at or after `from`, or #f
(define (lsp--find text needle from)
  (let ((tn (string-length text)) (nn (string-length needle)))
    (let loop ((i from))
      (cond ((> (+ i nn) tn) #f)
            ((string=? (substring text i (+ i nn)) needle) i)
            (else (loop (+ i 1)))))))

(define (lsp--downcase text)
  (list->string (map char-downcase (string->list text))))

;; parse a base-10 integer in text starting at `from`, skipping leading spaces;
;; #f if no digits are present
(define (lsp--int-at text from)
  (let ((n (string-length text)))
    (let skip ((i from))
      (if (and (< i n) (char=? (string-ref text i) #\space))
          (skip (+ i 1))
          (let read ((j i) (acc 0) (any #f))
            (if (and (< j n) (char-numeric? (string-ref text j)))
                (read (+ j 1) (+ (* acc 10) (- (char->integer (string-ref text j)) 48)) #t)
                (and any acc)))))))

;; if `buffer` begins with a complete frame, return (payload . remainder),
;; else #f. Header names are matched case-insensitively per the LSP spec.
(define (lsp--extract-frame buffer)
  (let ((separator (lsp--find buffer "\r\n\r\n" 0)))
    (and separator
         (let* ((header (substring buffer 0 separator))
                (at (lsp--find (lsp--downcase header) "content-length:" 0)))
           (and at
                (let ((length (lsp--int-at header (+ at (string-length "content-length:")))))
                  (and length
                       (let ((body-start (+ separator 4)))
                         (and (>= (- (string-length buffer) body-start) length)
                              (cons (substring buffer body-start (+ body-start length))
                                    (substring buffer (+ body-start length))))))))))))

(define (deliver-frame handler payload)
  (catch #t
    (lambda () (handler payload))
    (lambda failure (message "lsp frame handler error") 'frame-handler-error)))

;; job-output hook: cut every complete frame out of the running buffer, then
;; either retain the tail or, at process exit, drop the job and signal 'closed
(define (dispatch-frames id chunk done status)
  (let ((state (get-entry id *frame-jobs*)))
    (when state
      (let ((handler (car state)))
        (let loop ((buffer (string-append (cdr state) chunk)))
          (let ((frame (lsp--extract-frame buffer)))
            (cond (frame (deliver-frame handler (car frame)) (loop (cdr frame)))
                  (done (set! *frame-jobs* (remove-key id *frame-jobs*))
                        (deliver-frame handler 'closed))
                  (else (set! *frame-jobs*
                              (put-entry id (cons handler buffer) *frame-jobs*))))))))))

;; spawn a process and frame its stdout. `handler` receives each payload string
;; and the symbol 'closed at exit. Uses core-spawn-process directly so the raw
;; bytes are not also accumulated in *jobs* — a long-lived server would leak.
(define (spawn-frame-job command handler)
  (unless (procedure? handler) (error 'wrong-type-arg "frame handler must be a procedure"))
  (let ((id (core-spawn-process command)))
    (set! *frame-jobs* (put-entry id (cons handler "") *frame-jobs*))
    id))

(add-hook "job-output" dispatch-frames)
