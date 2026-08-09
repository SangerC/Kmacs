;;; Running a build and walking its errors.
;;;
;;; Almost none of this is new machinery. `spawn-line-job` already streams a
;;; command's output a line at a time, `append-job-buffer-line` already writes
;;; those lines into a buffer through an ordinary transaction, the picker
;;; already presents a list, and `decorations.scm` can now mark a byte the
;;; compiler complained about. What was missing is the small thing that joins
;;; them: turning `src/main.c:12:5: error: ...` back into a place.
;;;
;;; PARSERS ARE A REGISTRY, not one regular expression. Compiler output is not
;;; one format, and the differences are not the sort a single pattern absorbs
;;; gracefully -- Rust puts the location on a continuation line beginning with
;;; `-->`, Python writes `File "x", line 7`, and everything gcc-shaped writes
;;; `path:line:col:`. Each of those is five lines of string work and a
;;; predicate; one regular expression covering all three would be unreadable
;;; and would still not cover the fourth.
;;;
;;; The gcc-shaped parser splits on colons and VALIDATES rather than matching a
;;; pattern, which is what makes it reject `make: *** [Makefile:5: all] Error 1`
;;; without a special case: the field where a line number belongs is not a
;;; number, so it is not an error location. A regex loose enough to accept every
;;; real location tends to accept that line too, and then `next-error` walks you
;;; into the middle of a Makefile.

(define-option "compile-command" "make"
  (lambda (value) (string? value)))

(define-option "test-command" "make test"
  (lambda (value) (string? value)))

(define-option "compile-error-limit" 500
  (lambda (value) (and (integer? value) (> value 0))))

(define *compile-buffer* "*compile*")
(define *compile-errors* '())           ; (path line column severity message)
(define *compile-index* '())            ; client -> position in the list
(define *compile-job* #f)
(define *compile-last* #f)
(define *compile-status* "unknown")
(define *test-buffer* "*test*")
(define *test-job* #f)
(define *test-last* #f)
(define *test-status* "unknown")

(define (compile-owner) (or (core-current-client) "batch"))

(define (compile-errors) *compile-errors*)

(define (compile-error-count) (length *compile-errors*))

(define (compile-dashboard-status)
  (list (cons "buildStatus" *compile-status*)
        (cons "testStatus" *test-status*)
        (cons "attention"
          (list->vector
            (append
              (if (string=? *compile-status* "failed")
                  (list (string-append "build failed · "
                          (number->string (compile-error-count)) " locations"))
                  '())
              (if (string=? *test-status* "failed")
                  (list "tests failed") '()))))))

(define (compile--publish-dashboard)
  (catch #t (lambda () (workspace-announce-current))
    (lambda ignored #f)))

(set-workspace-dashboard-status-provider compile-dashboard-status)

;; --- parsing --------------------------------------------------------------------

(define *compile-parsers* '())
(define *compile-parser-order* '())

(define (register-error-parser name parser)
  (unless (and (string? name) (procedure? parser))
    (error 'wrong-type-arg "an error parser needs a name and a procedure"))
  (set! *compile-parsers* (put-entry name parser *compile-parsers*))
  (unless (member name *compile-parser-order*)
    (set! *compile-parser-order* (append *compile-parser-order* (list name))))
  name)

(define (error-parsers) *compile-parser-order*)

(define (compile--split text separator)
  (let loop ((chars (string->list text)) (current '()) (out '()))
    (cond ((null? chars)
           (reverse (cons (list->string (reverse current)) out)))
          ((char=? (car chars) separator)
           (loop (cdr chars) '() (cons (list->string (reverse current)) out)))
          (else (loop (cdr chars) (cons (car chars) current) out)))))

(define (compile--trim text)
  (let* ((size (string-length text))
         (start (let loop ((at 0))
                  (if (and (< at size) (char-whitespace? (string-ref text at)))
                      (loop (+ at 1)) at)))
         (end (let loop ((at size))
                (if (and (> at start) (char-whitespace? (string-ref text (- at 1))))
                    (loop (- at 1)) at))))
    (substring text start end)))

(define (compile--number text)
  (let ((value (string->number (compile--trim text))))
    (and (integer? value) (> value 0) value)))

(define (compile--contains? text needle)
  (and (string-position needle text) #t))

;; error, warning, or note: what the compiler called it, so the decoration and
;; the picker can say the same thing it did.
(define (compile--severity text)
  (let ((lowered (list->string (map char-downcase (string->list text)))))
    (cond ((compile--contains? lowered "error") "error")
          ((compile--contains? lowered "warning") "warning")
          (else "note"))))

;; `path:line:col: message` and `path:line: message`, which is gcc, clang, go,
;; tsc, eslint's default, and most things that grew up around them.
;; A path with LEADING WHITESPACE is a continuation line, not a location --
;; which is how `  --> src/lib.rs:7:9` used to be swallowed here, producing a
;; path of "  --> src/lib.rs" that opens nothing. Specific parsers are also
;; registered ahead of this one, because the general case should be asked last.
(define (compile--parse-gnu line)
  (let ((fields (compile--split line #\:)))
    (and (>= (length fields) 3)
         (> (string-length (car fields)) 0)
         (string=? (car fields) (compile--trim (car fields)))
         (let ((path (car fields))
               (row (compile--number (cadr fields))))
           (and row
                (let* ((column (and (>= (length fields) 4)
                                    (compile--number (caddr fields))))
                       (rest (join (list-tail fields (if column 3 2)) ":")))
                  (list path row (or column 1)
                        (compile--severity rest) (compile--trim rest))))))))

;; Rust and friends put the location on its own continuation line, so the
;; message belongs to the line before it. Carrying that forward would need
;; state; naming the location alone is enough to jump to, which is what
;; next-error is for.
(define (compile--parse-arrow line)
  (let ((trimmed (compile--trim line)))
    (and (>= (string-length trimmed) 4)
         (string=? (substring trimmed 0 4) "--> ")
         (let ((fields (compile--split (compile--trim (substring trimmed 4)) #\:)))
           (and (>= (length fields) 2)
                (> (string-length (car fields)) 0)
                (let ((row (compile--number (cadr fields))))
                  (and row
                       (list (car fields) row
                             (or (and (>= (length fields) 3)
                                      (compile--number (caddr fields)))
                                 1)
                             "error" trimmed))))))))

(define (compile--parse-python line)
  (let ((trimmed (compile--trim line)))
    (and (>= (string-length trimmed) 6)
         (string=? (substring trimmed 0 6) "File \"")
         (let ((close (string-position "\"" trimmed 6)))
           (and close
                (let* ((path (substring trimmed 6 close))
                       (rest (substring trimmed close))
                       (at (string-position "line " rest)))
                  (and at
                       (let ((row (compile--number
                                    (car (compile--split
                                           (substring rest (+ at 5)) #\,)))))
                         (and row (list path row 1 "error" trimmed))))))))))

(register-error-parser "arrow" compile--parse-arrow)
(register-error-parser "python" compile--parse-python)
(register-error-parser "gnu" compile--parse-gnu)

;; The first parser that recognises the line wins, so order is precedence and
;; registration order is what a user adjusts.
(define (parse-error-line line)
  (let loop ((rest *compile-parser-order*))
    (cond ((null? rest) #f)
          ((let ((parser (get-entry (car rest) *compile-parsers*)))
             (and parser (catch #t (lambda () (parser line))
                           (lambda failure #f)))))
          (else (loop (cdr rest))))))

;; --- running ----------------------------------------------------------------------

(define (compile--reset)
  (set! *compile-errors* '())
  (set! *compile-index* '())
  (if (member *compile-buffer* (core-buffer-names))
      (let ((previous (core-buffer-name)))
        (core-buffer-switch *compile-buffer*)
        (unless (= 0 (core-buffer-length))
          (set-selections (list (list 0 (core-buffer-length))))
          (replace-selections "" "compile"))
        (core-buffer-switch previous))
      (core-buffer-create *compile-buffer* "")))

(define (compile--record line)
  (let ((parsed (parse-error-line line)))
    (when (and parsed (< (length *compile-errors*)
                         (option "compile-error-limit")))
      (set! *compile-errors* (append *compile-errors* (list parsed))))))

(define (test--reset)
  (if (member *test-buffer* (core-buffer-names))
      (let ((previous (core-buffer-name)))
        (core-buffer-switch *test-buffer*)
        (unless (= 0 (core-buffer-length))
          (set-selections (list (list 0 (core-buffer-length))))
          (replace-selections "" "test"))
        (core-buffer-switch previous))
      (core-buffer-create *test-buffer* "")))

(define (compile-run command)
  (when *compile-job* (catch #t (lambda () (core-job-kill *compile-job*))
                        (lambda failure #f)))
  (compile--reset)
  (set! *compile-status* "running")
  (set! *compile-last* command)
  (append-job-buffer-line *compile-buffer* (string-append "$ " command))
  (set! *compile-job*
        (spawn-line-job command
          (lambda (line)
            (append-job-buffer-line *compile-buffer* line)
            (compile--record line))))
  (message (string-append "compiling: " command))
  (compile--publish-dashboard)
  *compile-job*)

(define (test-run command)
  (when *test-job* (catch #t (lambda () (core-job-kill *test-job*))
                     (lambda failure #f)))
  (test--reset)
  (set! *test-status* "running")
  (set! *test-last* command)
  (append-job-buffer-line *test-buffer* (string-append "$ " command))
  (set! *test-job*
        (spawn-line-job command
          (lambda (line) (append-job-buffer-line *test-buffer* line))))
  (message (string-append "testing: " command))
  (compile--publish-dashboard)
  *test-job*)

;; The summary is the thing you look up for, so it arrives as a message rather
;; than as one more line in a buffer you may not be looking at.
(add-hook "job-output"
  (lambda (id chunk done status)
    (when (and done (equal? id *compile-job*))
      (set! *compile-job* #f)
      (set! *compile-status* (if (= status 0) "passing" "failed"))
      (compile--publish-dashboard)
      (notify-all-views)
      (message (string-append
                 (if (= status 0) "compile finished" "compile failed")
                 ": " (number->string (compile-error-count)) " location(s)")))
    (when (and done (equal? id *test-job*))
      (set! *test-job* #f)
      (set! *test-status* (if (= status 0) "passing" "failed"))
      (compile--publish-dashboard)
      (notify-all-views)
      (message (if (= status 0) "tests passed" "tests failed")))))

(define (compile-prompt)
  (open-prompt "compile" (lambda (command)
                           (unless (string=? command "")
                             (set-option "compile-command" command)
                             (compile-run command)))))

(define (compile-again)
  (compile-run (or *compile-last* (option "compile-command"))))

(define (compile-stop)
  (if (not *compile-job*)
      (begin (message "nothing is compiling") #f)
      (begin (core-job-kill *compile-job*) (message "compile stopped") #t)))

(define (test-project)
  (test-run (option "test-command")))

(define (test-again)
  (test-run (or *test-last* (option "test-command"))))

(define (test-stop)
  (if (not *test-job*)
      (begin (message "no tests are running") #f)
      (begin (core-job-kill *test-job*) (message "tests stopped") #t)))

(define (test-show)
  (if (member *test-buffer* (core-buffer-names))
      (switch-buffer *test-buffer*)
      (begin (message "no tests have run") #f)))

;; --- walking the errors -------------------------------------------------------------

(define (compile--offset-of row column)
  (let* ((start (investigation-line-start (max 0 (- row 1))))
         (text (core-buffer-text))
         (size (string-length text))
         (stop (or (string-position "\n" text start) size)))
    (min stop (+ start (max 0 (- column 1))))))

(define (compile-visit entry)
  (record-jump)
  (open-file (car entry))
  (let ((at (compile--offset-of (cadr entry) (caddr entry))))
    (set-selections (list (list at at)))
    (message (list-ref entry 4))
    at))

(define (compile--index)
  (or (get-entry (compile-owner) *compile-index*) -1))

(define (compile-move delta)
  (let ((count (compile-error-count)))
    (if (= count 0)
        (begin (message "no compiler locations") #f)
        (let ((next (max 0 (min (- count 1) (+ (compile--index) delta)))))
          (set! *compile-index* (put-entry (compile-owner) next *compile-index*))
          (compile-visit (list-ref *compile-errors* next))))))

(define (compile-error-picker)
  (if (= 0 (compile-error-count))
      (begin (message "no compiler locations") #f)
      (open-fuzzy-picker-for (compile-owner)
        (map (lambda (entry)
               (list (string-append (car entry) ":" (number->string (cadr entry))
                                    "  " (list-ref entry 4))
                     (lambda () (compile-visit entry))))
             *compile-errors*))))

(define (compile-show)
  (if (member *compile-buffer* (core-buffer-names))
      (switch-buffer *compile-buffer*)
      (begin (message "nothing has been compiled") #f)))

;; --- marking the lines the compiler complained about -----------------------------
;; The first thing decorations were for that is not a search: an error you can
;; see in the file beats one you have to walk a list to find. Window-bounded
;; like every provider -- it converts only the locations whose line falls
;; inside the slice, and the whole list is capped anyway.

(define-option "compile-highlight" #t boolean?)

(define (compile--window-spans start end)
  (let ((path (core-buffer-path)))
    (if (or (not path) (not (option "compile-highlight"))
            (= 0 (compile-error-count)))
        '()
        (let* ((text (core-buffer-slice start end))
               (first-line (line-index-at start)))
          (let loop ((rest *compile-errors*) (out '()))
            (if (null? rest)
                (reverse out)
                (let ((entry (car rest)))
                  (if (not (string=? (car entry) path))
                      (loop (cdr rest) out)
                      (let ((local (- (cadr entry) 1 first-line)))
                        (if (< local 0)
                            (loop (cdr rest) out)
                            (let ((at (compile--slice-line-start text local)))
                              (if (not at)
                                  (loop (cdr rest) out)
                                  (let ((stop (or (string-position "\n" text at)
                                                  (string-length text))))
                                    (loop (cdr rest)
                                          (cons (list (+ start at) (+ start stop)
                                                      (cadddr entry) "compile")
                                                out)))))))))))))))

(define (compile--slice-line-start text target)
  (let ((size (string-length text)))
    (let loop ((at 0) (line 0))
      (cond ((= line target) at)
            ((>= at size) #f)
            ((char=? (string-ref text at) #\newline) (loop (+ at 1) (+ line 1)))
            (else (loop (+ at 1) line))))))

(register-decoration "compile" compile--window-spans)

;; --- commands and keys --------------------------------------------------------------

(define (compile--leader thunk) (lambda () (set-mode "normal") (thunk)))

(define-command "compile" (compile--leader compile-prompt)
  "Run a build command and collect its error locations.")
(define-command "recompile" (compile--leader compile-again)
  "Run the last build command again.")
(define-command "compile-stop" (compile--leader compile-stop)
  "Stop the running build.")
(define-command "compile-show" (compile--leader compile-show)
  "Show the build output.")
(define-command "next-error" (compile--leader (lambda () (compile-move 1)))
  "Go to the next compiler location.")
(define-command "previous-error" (compile--leader (lambda () (compile-move -1)))
  "Go to the previous compiler location.")
(define-command "error-picker" (compile--leader compile-error-picker)
  "Choose a compiler location.")
(define-command "test-project" (compile--leader test-project)
  "Run the configured project test command.")
(define-command "test-again" (compile--leader test-again)
  "Run the last project test command again.")
(define-command "test-stop" (compile--leader test-stop)
  "Stop the running project tests.")
(define-command "test-show" (compile--leader test-show)
  "Show project test output.")

(define-command "compile-leader-prefix" (lambda () (set-mode "compile-leader"))
  "Read a build command.")
(define-command "compile-leader-cancel" (lambda () (set-mode "normal"))
  "Cancel the build leader.")

(map-key "extension-leader" "x" "compile-leader-prefix")
(add-hint-mode "compile-leader")

(map-key "compile-leader" "x" "compile")
(map-key "compile-leader" "r" "recompile")
(map-key "compile-leader" "n" "next-error")
(map-key "compile-leader" "p" "previous-error")
(map-key "compile-leader" "l" "error-picker")
(map-key "compile-leader" "b" "compile-show")
(map-key "compile-leader" "k" "compile-stop")
(map-key "compile-leader" "t" "test-project")
(map-key "compile-leader" "T" "test-again")
(map-key "compile-leader" "v" "test-show")
(map-key "compile-leader" "K" "test-stop")
(map-key "compile-leader" "escape" "compile-leader-cancel")

;; a departed client's position in the error list is state nothing will close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *compile-index* (remove-key client *compile-index*))))
