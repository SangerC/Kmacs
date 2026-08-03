;;; org mode: an outline, TODO keywords, and an agenda.
;;;
;;; This is the plugin folding was built for. Everything else here is string
;;; work over lines — org's file format is deliberately the kind of thing you
;;; can parse in an afternoon — but collapsing a subtree needs the viewer to
;;; paint less than it was given, and until `scm/folds.scm` existed there was
;;; no way to say that at all.
;;;
;;; Structure is re-derived from the text every time it is needed rather than
;;; maintained incrementally. An outline parse is one pass over the lines, org
;;; files are small, and an incremental index would be a cache to invalidate in
;;; exchange for nothing measurable. What IS kept is the set of collapsed
;;; headings, as byte offsets, and even that is re-checked against the text: an
;;; offset that is no longer a heading is dropped rather than trusted, so an
;;; edit above a fold unfolds it instead of hiding the wrong lines.
;;;
;;; A `.org` buffer is detected by its FILE EXTENSION, not by its filetype.
;;; Filetypes exist only where a tree-sitter grammar is registered, so a `.org`
;;; file reports `""` — the same trap that once made trim-on-save eat Markdown
;;; hard breaks.

(define *org-collapsed* '())            ; buffer -> heading offsets, collapsed

(define-option "org-todo-keywords" (list "TODO" "DONE")
  (lambda (value) (and (list? value) (all? string? value))))

;; Which files the agenda reads. Empty means every .org file the workspace
;; lists, which is the right default for a repository of notes and the wrong
;; one for a home directory, hence the escape hatch.
(define-option "org-agenda-files" '()
  (lambda (value) (and (list? value) (all? string? value))))

;; Which keywords mean finished. org models "done" as a property of the
;; keyword rather than a separate flag, and the agenda is a list of what is
;; LEFT -- a completed item on it is noise you have to read past every time.
(define-option "org-done-keywords" (list "DONE")
  (lambda (value) (and (list? value) (all? string? value))))

(define-option "org-agenda-show-done" #f boolean?)

(define-option "org-agenda-limit" 200
  (lambda (value) (and (integer? value) (> value 0))))

(define *org-agenda-buffer* "*org-agenda*")
(define *org-agenda-header-lines* 2)
(define *org-agenda-rows* '())          ; client -> (path offset) per row

(define (org-owner) (or (core-current-client) "batch"))

(define (org--extension path)
  (let loop ((at (- (string-length path) 1)))
    (cond ((< at 0) "")
          ((char=? (string-ref path at) #\/) "")
          ((char=? (string-ref path at) #\.)
           (list->string (map char-downcase
                              (string->list (substring path (+ at 1))))))
          (else (loop (- at 1))))))

(define (org-file? path) (and (string? path) (string=? (org--extension path) "org")))

(define (org-buffer?) (org-file? (core-buffer-path)))

;; --- the outline -------------------------------------------------------------
;; A heading is (offset level end-of-line): where the stars begin, how many
;; there are, and where the line stops. Everything else -- the keyword, the
;; title, the tags -- is read out of that line on demand, because the agenda is
;; the only thing that wants them and it is not on any hot path.

(define (org--stars text at limit)
  (let loop ((cursor at))
    (cond ((and (< cursor limit) (char=? (string-ref text cursor) #\*))
           (loop (+ cursor 1)))
          ((= cursor at) #f)
          ((and (< cursor limit) (char=? (string-ref text cursor) #\space))
           (- cursor at))
          (else #f))))

(define (org-headlines)
  (let* ((text (core-buffer-text)) (size (string-length text)))
    (let loop ((at 0) (out '()))
      (if (>= at size)
          (reverse out)
          (let* ((eol (or (string-position "\n" text at) size))
                 (level (org--stars text at eol)))
            (loop (+ eol 1)
                  (if level (cons (list at level eol) out) out)))))))

(define (org--headline-at offset)
  (let loop ((rest (org-headlines)) (found #f))
    (cond ((null? rest) found)
          ((> (caar rest) offset) found)
          (else (loop (cdr rest) (car rest))))))

(define (org-headline-at-cursor)
  (org--headline-at (car (car (selection-ranges)))))

;; Where a heading's subtree stops: the next heading at the same level or
;; shallower, or the end of the buffer.
(define (org-subtree-end headline)
  (let ((level (cadr headline)))
    (let loop ((rest (org-headlines)) (past #f))
      (cond ((null? rest) (core-buffer-length))
            (past (if (<= (cadar rest) level) (caar rest) (loop (cdr rest) #t)))
            ((equal? (car rest) headline) (loop (cdr rest) #t))
            (else (loop (cdr rest) #f))))))

;; --- folding -----------------------------------------------------------------

;; A collapsed heading is remembered as (offset text): the offset alone is not
;; enough. Text inserted above a fold moves every offset below it, and a stale
;; offset that happens to land on a DIFFERENT heading would fold the wrong
;; subtree -- silently, which is the worst kind. Carrying the heading line and
;; requiring it to still match turns that case into "the fold vanished", which
;; is a thing you can see and undo with one key.
(define (org--collapsed) (or (get-entry (core-buffer-name) *org-collapsed*) '()))

(define (org--set-collapsed entries)
  (set! *org-collapsed* (put-entry (core-buffer-name) entries *org-collapsed*))
  entries)

(define (org--collapsed-entry offset)
  (let loop ((rest (org--collapsed)))
    (cond ((null? rest) #f)
          ((= (caar rest) offset) (car rest))
          (else (loop (cdr rest))))))

(define (org-collapsed? offset) (and (org--collapsed-entry offset) #t))

(define (org--mark headline) (list (car headline) (org-headline-text headline)))

;; Folds are recomputed from the collapsed set and the CURRENT text, and an
;; entry survives only if the heading it named is still there, unchanged.
(define (org-refold)
  (let loop ((rest (org-headlines)) (kept '()) (ranges '()))
    (if (null? rest)
        (begin (org--set-collapsed (reverse kept))
               (set-folds (reverse ranges))
               (length ranges))
        (let* ((headline (car rest))
               (entry (org--collapsed-entry (car headline))))
          (if (not (and entry (string=? (cadr entry) (org-headline-text headline))))
              (loop (cdr rest) kept ranges)
              (let ((stop (org-subtree-end headline))
                    (eol (caddr headline)))
                ;; nothing to hide is not a fold; it would put a marker on a
                ;; heading that is concealing nothing
                (if (<= stop (+ eol 1))
                    (loop (cdr rest) (cons entry kept) ranges)
                    (loop (cdr rest) (cons entry kept)
                          (cons (list eol stop) ranges)))))))))

(define (org-cycle)
  (let ((headline (org-headline-at-cursor)))
    (if (not headline)
        (begin (message "not on a heading") #f)
        (let ((offset (car headline)))
          (org--set-collapsed
            (if (org-collapsed? offset)
                (let drop ((rest (org--collapsed)) (out '()))
                  (cond ((null? rest) (reverse out))
                        ((= (caar rest) offset) (drop (cdr rest) out))
                        (else (drop (cdr rest) (cons (car rest) out)))))
                (cons (org--mark headline) (org--collapsed))))
          (org-refold)
          ;; the cursor must not be left inside what just closed
          (set-selections (list (list offset offset)))
          (org-collapsed? offset)))))

(define (org-overview)
  (org--set-collapsed (map org--mark (org-headlines)))
  (org-refold))

(define (org-show-all)
  (org--set-collapsed '())
  (org-refold))

;; Two states rather than Emacs's three-way TAB. Overview and show-all are the
;; two a person actually reaches for; "contents" -- top level expanded, bodies
;; hidden -- is the third, and it is a filter over the same machinery.
(define (org-contents)
  (org--set-collapsed
    (let loop ((rest (org-headlines)) (out '()))
      (cond ((null? rest) (reverse out))
            ((> (cadar rest) 1) (loop (cdr rest) out))
            (else (loop (cdr rest) (cons (org--mark (car rest)) out))))))
  (org-refold))

;; Recomputing on every keystroke would cost an outline parse per key in a
;; large file, which is the cost the movement rewrite existed to remove. When
;; nothing is folded there is nothing to recompute, so the common case -- an
;; org file being typed into, fully expanded -- pays one alist lookup.
(add-hook "buffer-changed"
  (lambda (name version)
    (when (and (org-buffer?) (pair? (org--collapsed)))
      (org-refold))))

;; --- headings: keywords, titles, tags ----------------------------------------

(define (org-headline-text headline)
  (core-buffer-slice (car headline) (caddr headline)))

;; The text after the stars and the single space that closes them.
(define (org--body headline)
  (let ((text (org-headline-text headline)))
    (substring text (min (string-length text) (+ (cadr headline) 1)))))

(define (org--leading-keyword body)
  (let ((cut (or (string-position " " body) (string-length body))))
    (let ((word (substring body 0 cut)))
      (and (member word (option "org-todo-keywords")) word))))

(define (org-headline-keyword headline)
  (org--leading-keyword (org--body headline)))

(define (org-headline-title headline)
  (let* ((body (org--body headline))
         (keyword (org--leading-keyword body))
         (rest (if keyword
                   (substring body (min (string-length body)
                                        (+ (string-length keyword) 1)))
                   body)))
    (org--strip-tags rest)))

;; Tags are :like:this: at the end of the line, so they are found from the
;; right; a colon in the middle of a title is just a colon.
(define (org--tag-start text)
  (let ((size (string-length text)))
    (if (or (= size 0) (not (char=? (string-ref text (- size 1)) #\:)))
        #f
        (let loop ((at (- size 2)) (seen 0))
          (cond ((< at 0) #f)
                ((char=? (string-ref text at) #\:) (loop (- at 1) (+ seen 1)))
                ((char=? (string-ref text at) #\space)
                 (and (> seen 0) (+ at 1)))
                ((or (char-alphabetic? (string-ref text at))
                     (char-numeric? (string-ref text at))
                     (char=? (string-ref text at) #\_)
                     (char=? (string-ref text at) #\-))
                 (loop (- at 1) seen))
                (else #f))))))

(define (org--strip-tags text)
  (let ((cut (org--tag-start text)))
    (org--trim (if cut (substring text 0 cut) text))))

(define (org-headline-tags headline)
  (let* ((body (org--body headline))
         (cut (org--tag-start body)))
    (if (not cut)
        '()
        (let loop ((parts (org--split (substring body cut) #\:)) (out '()))
          (cond ((null? parts) (reverse out))
                ((string=? (car parts) "") (loop (cdr parts) out))
                (else (loop (cdr parts) (cons (car parts) out))))))))

(define (org--split text separator)
  (let loop ((chars (string->list text)) (current '()) (out '()))
    (cond ((null? chars)
           (reverse (cons (list->string (reverse current)) out)))
          ((char=? (car chars) separator)
           (loop (cdr chars) '() (cons (list->string (reverse current)) out)))
          (else (loop (cdr chars) (cons (car chars) current) out)))))

(define (org--trim text)
  (let* ((size (string-length text))
         (start (let loop ((at 0))
                  (if (and (< at size) (char-whitespace? (string-ref text at)))
                      (loop (+ at 1)) at)))
         (end (let loop ((at size))
                (if (and (> at start) (char-whitespace? (string-ref text (- at 1))))
                    (loop (- at 1)) at))))
    (substring text start end)))

;; Cycling writes the keyword back into the line: none -> the first keyword ->
;; the next -> ... -> none, which is the loop org itself uses.
(define (org--next-keyword current)
  (let ((keywords (option "org-todo-keywords")))
    (cond ((null? keywords) #f)
          ((not current) (car keywords))
          (else (let loop ((rest keywords))
                  (cond ((null? rest) #f)
                        ((not (string=? (car rest) current)) (loop (cdr rest)))
                        ((null? (cdr rest)) #f)
                        (else (cadr rest))))))))

(define (org-todo)
  (let ((headline (org-headline-at-cursor)))
    (if (not headline)
        (begin (message "not on a heading") #f)
        (let* ((offset (car headline))
               (level (cadr headline))
               (body (org--body headline))
               (current (org--leading-keyword body))
               (next (org--next-keyword current))
               (rest (if current
                         (substring body (min (string-length body)
                                              (+ (string-length current) 1)))
                         body))
               (start (+ offset level 1)))
          (set-selections (list (list start (caddr headline))))
          (replace-selections (if next (string-append next " " rest) rest) "org")
          (set-selections (list (list offset offset)))
          (when (pair? (org--collapsed)) (org-refold))
          (or next "")))))

;; --- moving around the outline ------------------------------------------------

(define (org--goto offset)
  (set-selections (list (list offset offset)))
  offset)

(define (org-next-heading)
  (let ((here (car (car (selection-ranges)))))
    (let loop ((rest (org-headlines)))
      (cond ((null? rest) (begin (message "no further heading") #f))
            ((> (caar rest) here) (org--goto (caar rest)))
            (else (loop (cdr rest)))))))

(define (org-previous-heading)
  (let ((here (car (car (selection-ranges)))))
    (let loop ((rest (org-headlines)) (found #f))
      (cond ((null? rest)
             (if found (org--goto found) (begin (message "no earlier heading") #f)))
            ((>= (caar rest) here) (if found (org--goto found)
                                       (begin (message "no earlier heading") #f)))
            (else (loop (cdr rest) (caar rest)))))))

(define (org-up-heading)
  (let ((headline (org-headline-at-cursor)))
    (if (or (not headline) (= (cadr headline) 1))
        (begin (message "already at the top level") #f)
        (let ((level (cadr headline)) (offset (car headline)))
          (let loop ((rest (org-headlines)) (found #f))
            (cond ((null? rest) (if found (org--goto found) #f))
                  ((>= (caar rest) offset) (if found (org--goto found) #f))
                  ((< (cadar rest) level) (loop (cdr rest) (caar rest)))
                  (else (loop (cdr rest) found))))))))

;; --- the agenda ---------------------------------------------------------------
;; The listing pattern the status buffer, ibuffer, and dired already use: render
;; rows into a buffer, give the client its own mode, and map the cursor line
;; back to the thing it names. What is new is only that the rows come from
;; several files.

(define (org-agenda-files)
  (let ((configured (option "org-agenda-files")))
    (if (pair? configured)
        configured
        (let loop ((rest (list-workspace-files)) (out '()))
          (cond ((null? rest) (reverse out))
                ((org-file? (car rest)) (loop (cdr rest) (cons (car rest) out)))
                (else (loop (cdr rest) out)))))))

;; Reading a file means opening it, because the core has no read primitive
;; separate from a buffer -- the same conclusion the agent client reached. The
;; current buffer is restored, so collecting an agenda does not move you.
(define (org--with-file path thunk)
  (let ((previous (core-buffer-name)))
    (let ((result (catch #t
                    (lambda () (open-file path) (thunk))
                    (lambda failure '()))))
      (when (member previous (core-buffer-names)) (switch-buffer previous))
      result)))

(define (org--file-entries path)
  (org--with-file path
    (lambda ()
      (let loop ((rest (org-headlines)) (out '()))
        (if (null? rest)
            (reverse out)
            (let* ((headline (car rest))
                   (keyword (org-headline-keyword headline)))
              (loop (cdr rest)
                    (if (and keyword
                             (or (option "org-agenda-show-done")
                                 (not (member keyword (option "org-done-keywords")))))
                        (cons (list path (car headline) keyword
                                    (org-headline-title headline)
                                    (org-headline-tags headline))
                              out)
                        out))))))))

(define (org-agenda-entries)
  (let ((limit (option "org-agenda-limit")))
    (let loop ((rest (org-agenda-files)) (out '()) (count 0))
      (if (or (null? rest) (>= count limit))
          (reverse out)
          (let inner ((entries (org--file-entries (car rest)))
                      (acc out) (n count))
            (if (or (null? entries) (>= n limit))
                (loop (cdr rest) acc n)
                (inner (cdr entries) (cons (car entries) acc) (+ n 1))))))))

(define (org--basename path)
  (let loop ((at (- (string-length path) 1)))
    (cond ((< at 0) path)
          ((char=? (string-ref path at) #\/) (substring path (+ at 1)))
          (else (loop (- at 1))))))

(define (org--render-entry entry)
  (string-append "  " (caddr entry) "  " (cadddr entry)
                 (let ((tags (list-ref entry 4)))
                   (if (null? tags) "" (string-append "  :" (join tags ":") ":")))
                 "  (" (org--basename (car entry)) ")"))

(define (org-agenda)
  (let* ((entries (org-agenda-entries))
         (body (if (null? entries)
                   "(nothing to do)"
                   (join (map org--render-entry entries) "\n"))))
    (set! *org-agenda-rows*
          (put-entry (org-owner) (map (lambda (entry) (list (car entry) (cadr entry)))
                                      entries)
                     *org-agenda-rows*))
    (if (member *org-agenda-buffer* (core-buffer-names))
        (begin (switch-buffer *org-agenda-buffer*)
               (set-selections (list (list 0 (core-buffer-length))))
               (replace-selections (string-append "org agenda\n\n" body "\n") "org"))
        (begin (core-buffer-create *org-agenda-buffer*
                                   (string-append "org agenda\n\n" body "\n"))
               (switch-buffer *org-agenda-buffer*)))
    (let ((at (investigation-line-start *org-agenda-header-lines*)))
      (set-selections (list (list at at))))
    (set-mode "org-agenda")
    (length entries)))

(define (org-agenda-selected)
  (let* ((rows (or (get-entry (org-owner) *org-agenda-rows*) '()))
         (index (- (investigation-cursor-line) *org-agenda-header-lines*)))
    (and (>= index 0) (< index (length rows)) (list-ref rows index))))

(define (org-agenda-move delta)
  (let* ((rows (or (get-entry (org-owner) *org-agenda-rows*) '()))
         (index (- (investigation-cursor-line) *org-agenda-header-lines*))
         (next (max 0 (min (max 0 (- (length rows) 1)) (+ index delta))))
         (at (investigation-line-start (+ next *org-agenda-header-lines*))))
    (set-selections (list (list at at)))
    next))

;; Visiting unfolds whatever hid the heading, because arriving at a line that
;; is not painted is the same as not arriving.
(define (org-agenda-visit)
  (let ((row (org-agenda-selected)))
    (if (not row)
        #f
        (begin
          (set-mode "normal")
          (record-jump)
          (open-file (car row))
          (org--set-collapsed
            (let loop ((rest (org--collapsed)) (out '()))
              (cond ((null? rest) (reverse out))
                    ((and (< (caar rest) (cadr row))
                          (org--headline-at (caar rest))
                          (> (org-subtree-end (org--headline-at (caar rest)))
                             (cadr row)))
                     (loop (cdr rest) out))
                    (else (loop (cdr rest) (cons (car rest) out))))))
          (org-refold)
          (org--goto (cadr row))))))

(define (org-agenda-quit) (set-mode "normal") (switch-buffer "*scratch*"))

;; --- commands and keys ---------------------------------------------------------

(define (org--require-org thunk)
  (lambda ()
    (set-mode "normal")
    (if (org-buffer?)
        (thunk)
        (begin (message "not an org buffer") #f))))

(define-command "org-cycle" (org--require-org org-cycle)
  "Fold or unfold the subtree under the cursor.")
(define-command "org-overview" (org--require-org org-overview)
  "Collapse every subtree.")
(define-command "org-contents" (org--require-org org-contents)
  "Collapse everything below the top level.")
(define-command "org-show-all" (org--require-org org-show-all)
  "Unfold everything.")
(define-command "org-todo" (org--require-org org-todo)
  "Cycle the TODO keyword on this heading.")
(define-command "org-next-heading" (org--require-org org-next-heading)
  "Move to the next heading.")
(define-command "org-previous-heading" (org--require-org org-previous-heading)
  "Move to the previous heading.")
(define-command "org-up-heading" (org--require-org org-up-heading)
  "Move to the parent heading.")

;; The agenda reads files rather than the current buffer, so it is the one org
;; command that is useful from anywhere.
(define-command "org-agenda" (lambda () (set-mode "normal") (org-agenda))
  "Collect every TODO heading in the workspace's org files.")
(define-command "org-agenda-visit" (lambda () (org-agenda-visit))
  "Open the heading on this line.")
(define-command "org-agenda-next" (lambda () (org-agenda-move 1))
  "Move down the agenda.")
(define-command "org-agenda-prev" (lambda () (org-agenda-move -1))
  "Move up the agenda.")
(define-command "org-agenda-quit" (lambda () (org-agenda-quit))
  "Leave the agenda.")

(define-command "org-leader-prefix" (lambda () (set-mode "org-leader"))
  "Read an org command.")
(define-command "org-leader-cancel" (lambda () (set-mode "normal"))
  "Cancel the org leader.")

;; `m` rather than the obvious `o`, which the stock image already gives to the
;; jump picker. A plugin's map-key silently replaces whatever was there, which
;; is exactly what a config should be able to do and exactly what you do not
;; want to do by accident.
(map-key "extension-leader" "m" "org-leader-prefix")

(add-hint-mode "org-leader")

(map-key "org-leader" "tab" "org-cycle")
(map-key "org-leader" "c" "org-cycle")
(map-key "org-leader" "o" "org-overview")
(map-key "org-leader" "i" "org-contents")
(map-key "org-leader" "s" "org-show-all")
(map-key "org-leader" "t" "org-todo")
(map-key "org-leader" "n" "org-next-heading")
(map-key "org-leader" "p" "org-previous-heading")
(map-key "org-leader" "u" "org-up-heading")
(map-key "org-leader" "a" "org-agenda")
(map-key "org-leader" "escape" "org-leader-cancel")

;; tab is unbound in normal mode, and cycling is what tab MEANS in an outline.
;; The command refuses politely outside an org buffer rather than being bound
;; conditionally, because a keymap that changes under you is worse than a
;; message.
(map-key "normal" "tab" "org-cycle")

(map-key "org-agenda" "ret" "org-agenda-visit")
(map-key "org-agenda" "j" "org-agenda-next")
(map-key "org-agenda" "k" "org-agenda-prev")
(map-key "org-agenda" "down" "org-agenda-next")
(map-key "org-agenda" "up" "org-agenda-prev")
(map-key "org-agenda" "g" "org-agenda")
(map-key "org-agenda" "q" "org-agenda-quit")
(map-key "org-agenda" "escape" "org-agenda-quit")

;; a departed client's agenda rows are state nothing will ever close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *org-agenda-rows* (remove-key client *org-agenda-rows*))))
