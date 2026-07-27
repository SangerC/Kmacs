;;; Line commenting. The comment token is a per-filetype registration rather
;;; than something derived from the syntax tree: a parser can tell you where a
;;; comment IS, but not which token to write to create one, and the buffer being
;;; commented is frequently not parseable mid-edit anyway.
;;;
;;; Like indent, this works from the selections — the lines it touches are the
;;; lines the selections touch — and commits ONE transaction, so a block comment
;;; is undone by a single `u`.
;;;
;;; Toggling is decided for the block as a whole: if every affected non-blank
;;; line is already commented the block is uncommented, otherwise all of it is
;;; commented. Deciding per line instead would make a mixed block flip-flop and
;;; never converge.

(define *comment-tokens* '())           ; filetype -> line comment token

(define (register-comment-token filetype token)
  (set! *comment-tokens* (put-entry (canonical-name filetype) token *comment-tokens*))
  filetype)

;; the token for this buffer, or #f when the filetype has none registered
(define (comment-token)
  (let ((filetype (buffer-filetype)))
    (and (string? filetype) (not (string=? filetype ""))
         (get-entry filetype *comment-tokens*))))

;; byte offset of the first non-whitespace character on the line at `start`,
;; and the line's end
(define (line-content-start start)
  (let ((end (line-boundary start #t)))
    (let loop ((at start))
      (if (or (>= at end)
              (not (member (core-buffer-slice at (+ at 1)) '(" " "\t"))))
          at
          (loop (+ at 1))))))

(define (blank-line? start)
  (= (line-content-start start) (line-boundary start #t)))

(define (line-commented? start token)
  (let ((content (line-content-start start))
        (end (line-boundary start #t))
        (width (core-byte-length token)))
    (and (<= (+ content width) end)
         (string=? (core-buffer-slice content (+ content width)) token))))

;; a block counts as commented only when every non-blank line in it is
(define (block-commented? starts token)
  (let loop ((rest starts) (saw-content #f))
    (cond ((null? rest) saw-content)
          ((blank-line? (car rest)) (loop (cdr rest) saw-content))
          ((line-commented? (car rest) token) (loop (cdr rest) #t))
          (else #f))))

(define (comment-lines starts token)
  ;; insert at each line's first non-blank character, so the comment aligns
  ;; with the existing indentation instead of jumping to column zero
  (let ((points (let loop ((rest starts) (out '()))
                  (cond ((null? rest) (reverse out))
                        ((blank-line? (car rest)) (loop (cdr rest) out))
                        (else (let ((at (line-content-start (car rest))))
                                (loop (cdr rest) (cons (list at at) out))))))))
    (if (null? points)
        0
        (begin
          (set-selections points)
          (replace-selections (string-append token " "))
          (length points)))))

(define (uncomment-lines starts token)
  (let* ((width (core-byte-length token))
         (ranges (let loop ((rest starts) (out '()))
                   (cond ((null? rest) (reverse out))
                         ((or (blank-line? (car rest))
                              (not (line-commented? (car rest) token)))
                          (loop (cdr rest) out))
                         (else
                          (let* ((at (line-content-start (car rest)))
                                 (end (line-boundary (car rest) #t))
                                 ;; also take the single space a comment adds,
                                 ;; so commenting and uncommenting round-trip
                                 (tail (+ at width))
                                 (stop (if (and (< tail end)
                                                (string=? (core-buffer-slice tail (+ tail 1)) " "))
                                           (+ tail 1) tail)))
                            (loop (cdr rest) (cons (list at stop) out))))))))
    (if (null? ranges)
        0
        (begin
          (set-selections ranges)
          (replace-selections "")
          (length ranges)))))

(define (toggle-comment)
  (let ((token (comment-token)))
    (if (not token)
        (begin (message "no comment token for this filetype") 0)
        (let ((starts (affected-line-starts)))
          (if (null? starts)
              0
              (let ((count (length starts))
                    (first (car starts))
                    (commented (block-commented? starts token)))
                (let ((changed (if commented
                                   (uncomment-lines starts token)
                                   (comment-lines starts token))))
                  (select-affected-lines (line-starts-from first count))
                  changed)))))))

(define-command "toggle-comment" toggle-comment "Comment or uncomment the selected lines.")

(register-comment-token "c" "//")
(register-comment-token "scheme" ";;")

(map-key "normal" "#" "toggle-comment")
