;;; Line surgery: the operations you reach for without thinking.
;;;
;;; All of these are compositions over existing pieces -- select-line, the
;;; registers, transactions -- rather than new operations, so they inherit
;;; multicursor behaviour and undo grouping for free.

;; The whole line under the cursor, including its newline when there is one, as
;; a (start end text) triple. Every command here starts from this.
(define (line-under-cursor)
  (let* ((cursor (cadr (car *selections*)))
         (start (line-start cursor))
         (end (line-end cursor))
         (limit (core-buffer-length))
         (stop (if (< end limit) (+ end 1) end)))
    (list start stop (core-buffer-slice start stop))))

(define (duplicate-line)
  (let* ((line (line-under-cursor))
         (start (car line))
         (stop (cadr line))
         (text (caddr line))
         (cursor (cadr (car *selections*)))
         ;; a final line with no newline needs one inserted, or the copy would
         ;; run onto the end of the original
         (copy (if (string-position "\n" text) text (string-append "\n" text))))
    (set-selections (list (list stop stop)))
    (insert-text copy)
    (set-selections (list (list (+ cursor (core-byte-length copy))
                                (+ cursor (core-byte-length copy)))))
    (core-buffer-version)))

;; Join pulls the next line up, collapsing the newline and any indentation into
;; a single space -- which is what makes it useful on wrapped prose and on code
;; split across lines.
(define (join-lines)
  (let* ((cursor (cadr (car *selections*)))
         (end (line-end cursor))
         (limit (core-buffer-length)))
    (if (>= end limit)
        #f
        (let ((next (let scan ((at (+ end 1)))
                      (if (or (>= at limit)
                              (let ((byte (char->integer
                                            (string-ref (core-buffer-slice at (+ at 1)) 0))))
                                (not (or (= byte 32) (= byte 9)))))
                          at
                          (scan (+ at 1))))))
          (set-selections (list (list end next)))
          (replace-selections " ")
          (set-selections (list (list end end)))
          (core-buffer-version)))))

;; Moving a line is a delete and an insert, so it is one transaction and one
;; undo rather than two half-states.
(define (move-line direction)
  (let* ((line (line-under-cursor))
         (start (car line))
         (stop (cadr line))
         (text (caddr line))
         (column (- (cadr (car *selections*)) start))
         (limit (core-buffer-length))
         (body (if (string-position "\n" text) text (string-append text "\n")))
         (target (if (< direction 0)
                     (and (> start 0) (line-start (- start 1)))
                     (and (< stop limit) (+ (line-end stop) 1)))))
    (if (not target)
        #f
        (let ((landing (if (< direction 0) target (- target (core-byte-length body)))))
          (set-selections (list (list start stop)))
          (delete-selections)
          (set-selections (list (list landing landing)))
          (insert-text body)
          (set-selections (list (list (+ landing column) (+ landing column))))
          (core-buffer-version)))))

(define-command "duplicate-line" (lambda () (duplicate-line))
  "Copy the current line below itself.")
(define-command "join-lines" (lambda () (join-lines))
  "Pull the next line onto this one, separated by a space.")
(define (move-line-up) (move-line -1))
(define (move-line-down) (move-line 1))

(define-command "move-line-up" (lambda () (move-line-up)) "Swap this line with the one above.")
(define-command "move-line-down" (lambda () (move-line-down)) "Swap this line with the one below.")

(map-key "extension-leader" "d" "duplicate-line")
(map-key "extension-leader" "j" "join-lines")
