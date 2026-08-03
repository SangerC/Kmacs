;;; What you have changed, in the margin.
;;;
;;; `git diff -U0` prints hunk headers and nothing else, and a hunk header is
;;; already the answer:
;;;
;;;   @@ -2 +2 @@        line 2 replaced        -> modified
;;;   @@ -3,0 +4 @@      nothing became a line  -> added
;;;   @@ -5 +5,0 @@      a line became nothing  -> deleted
;;;
;;; The old side's count says whether anything was there and the new side's
;;; says whether anything is there now, which is the whole classification. No
;;; diff library, no line-by-line comparison, and no state: `git diff` was
;;; going to be right about this before we were.
;;;
;;; WHEN IT RECOMPUTES is the only real design question. Running git on every
;;; keystroke is out -- a subprocess costs milliseconds and the render budget
;;; is four of them -- and there is no idle timer in the event loop to debounce
;;; against. So it recomputes when a buffer is opened, when it is saved, and
;;; when asked. That makes the marks describe the file on DISK, which is not a
;;; compromise so much as a definition: `git diff` compares HEAD to the working
;;; tree, and at exactly those two moments the buffer and the working tree are
;;; the same thing. Unsaved edits are already marked, by the `[+]` in the
;;; status line.

(define-option "git-gutter" #t boolean?)

(define *git-gutter-marks* '())         ; buffer name -> ((line kind) ...)

(define (git-gutter-marks-of name) (or (get-entry name *git-gutter-marks*) '()))

;; The provider the render model asks. It is per FRAME, so it does no work
;; beyond an alist lookup -- everything expensive happened when the file was
;; last read or written.
(define (git-gutter--current)
  (if (option "git-gutter")
      (git-gutter-marks-of (core-buffer-name))
      '()))

(register-gutter-provider "git" git-gutter--current)

;; --- reading the hunk headers ------------------------------------------------

(define (git-gutter--words text)
  (let loop ((chars (string->list text)) (current '()) (out '()))
    (cond ((null? chars)
           (reverse (if (null? current) out
                        (cons (list->string (reverse current)) out))))
          ((char=? (car chars) #\space)
           (loop (cdr chars) '()
                 (if (null? current) out
                     (cons (list->string (reverse current)) out))))
          (else (loop (cdr chars) (cons (car chars) current) out)))))

(define (git-gutter--field text)
  (let* ((comma (string-position "," text))
         (start (string->number (if comma (substring text 0 comma) text)))
         (count (if comma (string->number (substring text (+ comma 1))) 1)))
    (and (integer? start) (integer? count) (list start count))))

;; `@@ -old +new @@ context` -> (first-line kind ...) for the NEW side, 0-based.
;; A deletion has no line of its own, so it is marked on the line that now sits
;; where the removed text used to be -- which is what every gutter does, and
;; the reason `+new,0` still produces a mark.
(define (git-gutter--hunk header)
  (and (>= (string-length header) 4)
       (string=? (substring header 0 3) "@@ ")
       (let* ((body (substring header 3))
              (close (string-position " @@" body)))
         (and close
              (let* ((fields (git-gutter--words (substring body 0 close)))
                     (old (and (>= (length fields) 1)
                               (git-gutter--field (substring (car fields) 1))))
                     (new (and (>= (length fields) 2)
                               (git-gutter--field (substring (cadr fields) 1)))))
                (and old new
                     (let ((line (max 0 (- (car new) 1)))
                           (added (cadr new))
                           (removed (cadr old)))
                       (cond ((= added 0) (list (list (max 0 (- (car new) 1)) "deleted")))
                             ((= removed 0)
                              (git-gutter--span line added "added"))
                             (else (git-gutter--span line added "modified"))))))))))

(define (git-gutter--span line count kind)
  (let loop ((at 0) (out '()))
    (if (>= at count)
        (reverse out)
        (loop (+ at 1) (cons (list (+ line at) kind) out)))))

(define (git-gutter-parse text)
  (let loop ((rest (git--split-lines text)) (out '()))
    (if (null? rest)
        (apply append (reverse out))
        (let ((hunk (git-gutter--hunk (car rest))))
          (loop (cdr rest) (if hunk (cons hunk out) out))))))

;; --- recomputing --------------------------------------------------------------

(define (git-gutter-refresh)
  (let ((path (core-buffer-path))
        (name (core-buffer-name)))
    (if (not (and path (option "git-gutter")))
        '()
        (let ((result (core-capture
                        (string-append "git diff -U0 --no-color HEAD -- "
                                       (pipe--shell-quote path)
                                       " 2>/dev/null"))))
          (let ((marks (if (= 0 (car result)) (git-gutter-parse (cadr result)) '())))
            (set! *git-gutter-marks* (put-entry name marks *git-gutter-marks*))
            (notify-all-views)
            marks)))))

(add-hook "buffer-opened" (lambda (name path) (git-gutter-refresh)))
(add-hook "buffer-saved" (lambda (name path) (git-gutter-refresh)))

(define (git-gutter-forget name)
  (set! *git-gutter-marks* (remove-key name *git-gutter-marks*))
  name)

(define-command "git-gutter-refresh" (lambda () (set-mode "normal") (git-gutter-refresh))
  "Re-read which lines have changed since HEAD.")

(map-key "git-leader" "g" "git-gutter-refresh")
