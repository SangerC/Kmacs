;;; Project-wide search, presented as a results picker.
;;;
;;; The searcher is external and interchangeable, exactly like the fuzzy
;;; ranker and the file lister: ripgrep if it is installed, plain grep
;;; otherwise, and the parser accepts either output shape. Results land in the
;;; ordinary picker, so they are fuzzy-narrowable for free and choosing one
;;; jumps there through the same machinery a definition jump uses.
;;;
;;; Searching runs through core-capture, which blocks the event loop, so the
;;; result count is capped rather than letting a broad pattern stall a session.

;; Each entry is (prefix . columns) -- the shell-quoted pattern is appended to
;; the prefix, and `columns` says whether that searcher's output carries a
;; column field.
;;
;; It has to be declared rather than inferred. `path:line:column:text` and
;; `path:line:text` are not distinguishable when the TEXT begins with digits
;; and a colon: `grep` reporting `f.c:5:42: warning` looks exactly like `rg`
;; reporting a match at column 42, so guessing put the cursor 41 columns along
;; and cut "42: " off the front of the preview. The loop below already knows
;; which searcher it ran; it just was not telling anyone.
;;
;; `guess` stays available for a searcher registered by someone else, and is
;; what every such template got before -- but the built-ins are not guesses.
(define *grep-command-templates*
  (list (cons "rg --vimgrep --no-heading --color never --" #t)
        (cons "grep -rnI --" #f)))

(define-option "grep-result-limit" 2000
  (lambda (value) (and (integer? value) (> value 0))))

(define (register-grep-command template . rest)
  (let ((columns (if (null? rest) 'guess (car rest))))
    (set! *grep-command-templates*
          (cons (cons template columns) *grep-command-templates*))
    template))

;; a template may be a bare string, which means `guess`
(define (grep--prefix entry) (if (pair? entry) (car entry) entry))
(define (grep--columns entry) (if (pair? entry) (cdr entry) 'guess))

;; Both `rg --vimgrep` (path:line:column:text) and `grep -rn`
;; (path:line:text) are accepted. A path may itself contain a colon, so the
;; fields are taken from the LEFT and validated: the shape is decided by
;; whether the third field is numeric, not by counting separators.
(define (grep--parse-line line . rest)
  (let ((limit (string-length line))
        (columns (if (null? rest) 'guess (car rest))))
    (define (colon-at from)
      (let loop ((at from))
        (cond ((>= at limit) #f)
              ((char=? (string-ref line at) #\:) at)
              (else (loop (+ at 1))))))
    ;; Try each colon as the path/line boundary and take the first that yields
    ;; a line NUMBER, so a path that itself contains a colon still parses
    ;; ("od:d/x.c:3:9:hit" is path "od:d/x.c", not path "od").
    (let try ((first (colon-at 0)))
      (and first
           (let ((second (colon-at (+ first 1))))
             (and second
                  (let ((line-number (string->number (substring line (+ first 1) second))))
                    (if (and line-number (> line-number 0))
                        (let* ((path (grep--strip-prefix (substring line 0 first)))
                               (third (and (not (eq? columns #f))
                                           (colon-at (+ second 1))))
                               (column (and third
                                            (string->number
                                              (substring line (+ second 1) third)))))
                          (if (and column (> column 0))
                              (list path line-number column
                                    (substring line (+ third 1) limit))
                              (list path line-number 1
                                    (substring line (+ second 1) limit))))
                        (try second)))))))))

;; searchers invoked with an explicit "." report "./path"; carry the path the
;; user would recognise
(define (grep--strip-prefix path)
  (if (and (> (string-length path) 2) (string=? (substring path 0 2) "./"))
      (substring path 2)
      path))

(define (grep--trim text)
  (let ((limit (string-length text)))
    (let loop ((at 0))
      (cond ((>= at limit) "")
            ((member (string (string-ref text at)) '(" " "\t")) (loop (+ at 1)))
            (else (substring text at limit))))))

;; Try each searcher until one runs. Exit 1 from rg or grep means "no matches",
;; which is an answer; 127 means the tool is absent, so move on to the next.
(define (grep-project pattern)
  (unless (and (string? pattern) (not (string=? pattern "")))
    (error 'empty-pattern "the search pattern must not be empty"))
  (let loop ((templates *grep-command-templates*))
    (if (null? templates)
        '()
        (let* ((entry (car templates))
               (result (core-capture
                         ;; the explicit "." makes the searcher walk the tree
                         ;; rather than depending on how it treats stdin
                         (string-append (grep--prefix entry) " "
                                        (fuzzy--shell-quote pattern) " .")))
               (status (car result)))
          (if (= status 127)
              (loop (cdr templates))
              (let ((limit (option "grep-result-limit")))
                (let parse ((lines (fuzzy--split-lines (cadr result)))
                            (count 0) (out '()))
                  (if (or (null? lines) (>= count limit))
                      ;; ripgrep walks files in parallel, so its output order
                      ;; varies between runs; order by path then line so the
                      ;; list reads like a file listing and is reproducible
                      (sort! (reverse out) grep--before?)
                      (let ((parsed (grep--parse-line (car lines)
                                                       (grep--columns entry))))
                        (parse (cdr lines)
                               (if parsed (+ count 1) count)
                               (if parsed (cons parsed out) out)))))))))))

(define (grep--before? a b)
  (cond ((string<? (car a) (car b)) #t)
        ((string<? (car b) (car a)) #f)
        ((< (cadr a) (cadr b)) #t)
        ((> (cadr a) (cadr b)) #f)
        (else (< (caddr a) (caddr b)))))

;; Open `path` and put the cursor at a 1-based line and column, the coordinate
;; system every command-line searcher reports. Generic on purpose: it is not
;; LSP-specific, so any producer of file positions can reuse it.
(define (visit-location client path line column)
  (let ((name (open-file path)))
    (let ((offset (lsp-byte-of-position (core-buffer-text)
                                        (max 0 (- line 1))
                                        (max 0 (- column 1))
                                        "utf-8")))
      ;; Steering a client from inside its own request would have its seeded
      ;; cursor overwritten by the request's context save, so move the live
      ;; selection in that case and the stored one otherwise. Self-visits need
      ;; no steering at all — open-file already moved this connection — which
      ;; is also why this works in the batch host, where there is no session
      ;; event loop for core-steer-client to reach.
      (if (equal? client (core-current-client))
          (set-selections (list (list offset offset)))
          (begin
            (set-client-selection client name (list (list offset offset)))
            (core-steer-client client name)))
      name)))

(define (grep--label entry)
  (string-append (car entry) ":" (number->string (cadr entry))
                 "  " (grep--trim (cadddr entry))))

(define (grep-picker pattern)
  (record-jump)
  (let* ((client (or (core-current-client) "batch"))
         (results (grep-project pattern)))
    (if (null? results)
        (begin (message (string-append "no matches: " pattern)) 0)
        (begin
          (open-fuzzy-picker-for client
            (map (lambda (entry)
                   (list (grep--label entry)
                         (lambda ()
                           (visit-location client (car entry) (cadr entry) (caddr entry)))))
                 results))
          (length results)))))

(define-command "grep" (lambda (pattern) (grep-picker pattern))
  "Search the project and show the results in a picker.")

(define-command "grep-prompt"
  (lambda ()
    (set-mode "normal")
    (open-prompt "grep"
      (lambda (pattern) (unless (string=? pattern "") (grep-picker pattern)))))
  "Prompt for a pattern and search the project.")

;; search the word under the cursor without typing it again
(define-command "grep-selection"
  (lambda ()
    (set-mode "normal")
    (let ((texts (selected-texts)))
      (if (or (null? texts) (string=? (car texts) ""))
          (message "nothing selected to search for")
          (grep-picker (car texts)))))
  "Search the project for the current selection.")

(map-key "extension-leader" "/" "grep-prompt")
(map-key "extension-leader" "*" "grep-selection")
