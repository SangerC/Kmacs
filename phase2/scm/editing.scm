;;; Selection policy and editing operators over native atomic transactions.

(define *selections* '((0 0)))
(define *selection-states* '())

(define (selection-context-key)
  (string-append (or (core-current-client) "batch") "\n" (core-buffer-name)))

(define (save-selection-context)
  (set! *selection-states*
        (put-entry (selection-context-key) *selections* *selection-states*)))

(define (restore-selection-context)
  (set! *selections*
        (or (get-entry (selection-context-key) *selection-states*) '((0 0))))
  ;; These were saved against a buffer another client may have edited since.
  (set! *selection-stamp* #f)
  *selections*)

;; Seed another client's selection for a named buffer, so a subsequent native
;; view move (core-steer-client) lands that client on a chosen cursor. Ranges
;; are not validated against the destination buffer here — that buffer is not
;; the current one — so callers pass offsets they know are in range.
(define (set-client-selection client buffer ranges)
  (unless (and (list? ranges) (not (null? ranges))
               (all? (lambda (range)
                       (and (list? range) (= (length range) 2)
                            (integer? (car range)) (integer? (cadr range))))
                     ranges))
    (error 'invalid-selection "a selection must be a non-empty list of two-integer ranges"))
  (set! *selection-states*
        (put-entry (string-append (canonical-name client) "\n" (canonical-name buffer))
                   ranges *selection-states*))
  ranges)

(define (switch-buffer name)
  (save-selection-context)
  (core-buffer-switch name)
  (restore-selection-context)
  name)

;; Announcing a change is guarded on the VERSION rather than wired into each
;; edit path. There are several ways a buffer's text can move -- transactions,
;; undo, redo, a job appending, a proposal being accepted, a reload -- and a
;; future one would silently miss a hook wired site by site, which is the same
;; class of bug this hook exists to stop. Comparing versions makes calling it
;; twice harmless, so it can be called eagerly where changes are known AND from
;; the end of every request as a catch-all: nothing is missed, and nothing
;; fires twice.
(define *announced-versions* '())       ; buffer -> version already announced

(define (note-buffer-change)
  (let* ((name (core-buffer-name))
         (version (core-buffer-version))
         (seen (or (get-entry name *announced-versions*) 0)))
    (unless (= seen version)
      (set! *announced-versions* (put-entry name version *announced-versions*))
      (run-hook "buffer-changed" name version))
    version))

(define (forget-announced-version name)
  (set! *announced-versions* (put-entry name (core-buffer-version)
                                        *announced-versions*)))

(define (open-file path)
  (save-selection-context)
  (let ((name (core-buffer-open path)))
    (restore-selection-context)
    (infer-buffer-filetype)
    (forget-announced-version name)     ; arriving is not changing
    ;; after the filetype is known, so a handler can act on the language
    (run-hook "buffer-opened" name path)
    name))

(define (fork-buffer name)
  (let ((filetype (buffer-filetype)))
    (save-selection-context)
    (let ((fork (core-buffer-fork name)))
      (unless (string=? filetype "") (set-buffer-filetype filetype))
      (restore-selection-context)
      fork)))

;; buffer-saving runs BEFORE the write, so a handler can still change what
;; gets written -- formatting and whitespace trimming are the reason a save
;; hook exists, and a hook that only fires afterwards cannot do either.
(define (save-buffer)
  (run-hook "buffer-saving" (core-buffer-name) (core-buffer-path))
  (let ((result (core-buffer-save)))
    (run-hook "buffer-saved" (core-buffer-name) (core-buffer-path))
    result))

(define (reload-buffer)
  (core-buffer-reload))

(define (buffer-disk-changed name exists modified)
  (catch #t
    (lambda ()
      (cond ((not exists)
             (message (string-append "file disappeared on disk: " name)))
            (modified
             (if (string=? (option "autoreload") "merge")
                 (let ((result (merge-disk-buffer)))
                   (when (and (pair? result) (eq? (car result) 'conflict))
                     (message (string-append (number->string (cdr result))
                                             " disk merge conflict(s): " name)))
                   result)
                 (message (string-append "file changed on disk with unsaved edits: " name))))
            (else (core-buffer-reload))))
    (lambda failure
      (message (string-append "file reload failed: " name)))))

(define (normalize-range range)
  (unless (and (list? range) (= (length range) 2)
               (integer? (car range)) (integer? (cadr range))
               (>= (car range) 0) (>= (cadr range) 0))
    (error 'invalid-selection "a selection must be two non-negative byte offsets"))
  (let ((limit (core-buffer-length)))
    (when (or (> (car range) limit) (> (cadr range) limit))
      (error 'invalid-selection "selection is outside the buffer")))
  (if (<= (car range) (cadr range)) range (list (cadr range) (car range))))

;; --- selections that survived the text moving under them --------------------
;; Nothing recomputed a selection when the BUFFER changed without going through
;; the selection operators, and three ordinary paths do exactly that: undo,
;; redo, and reload. The offsets simply stayed where they were, and an offset
;; is just a number -- nothing notices it now points at the middle of a
;; character, or past the end.
;;
;; Both outcomes are real. `(0 1)` in a buffer that undo restored to "éb" is
;; mid-`é`, so the next edit writes a stray continuation byte into the file:
;; mojibake, saved to disk, with nothing said. An offset past the end is
;; kinder, because the transaction is refused -- but the refusal lands on
;; whatever the user pressed next.
;;
;; Validated on READ rather than at each of those three sites, because a fourth
;; one is only a matter of time -- and read time is where the two funnels are:
;; every selection-driven edit is built from `selection-ranges`, and everything
;; else asks `selections`.
;;
;; The stamp is what makes that affordable. Checking a boundary costs a
;; one-byte read, which at ten thousand multicursors is milliseconds, so it is
;; done once per (buffer, version) rather than once per call -- and the steady
;; state, where nothing has changed, costs a comparison.

(define *selection-stamp* #f)

(define (selection--boundary offset limit)
  (let ((at (clamp offset 0 limit)))
    (if (or (<= at 0) (>= at limit))
        at
        ;; a continuation byte is 10xxxxxx and never starts a character, so
        ;; landing on one means the offset is inside one
        (if (continuation-byte? (byte-value (core-buffer-slice at (+ at 1)) 0))
            (backward-character at)
            at))))

(define (selection--checked)
  (let ((stamp (cons (core-buffer-name) (core-buffer-version))))
    (unless (equal? stamp *selection-stamp*)
      (let ((limit (core-buffer-length)))
        (set! *selections*
              (map (lambda (range)
                     (list (selection--boundary (car range) limit)
                           (selection--boundary (cadr range) limit)))
                   *selections*)))
      (set! *selection-stamp* stamp))
    *selections*))

(define (selection-range selection)
  (if (<= (car selection) (cadr selection))
      selection
      (list (cadr selection) (car selection))))

(define (selection-ranges)
  (map selection-range (selection--checked)))

(define (insert-range range ranges)
  (cond ((null? ranges) (list range))
        ((<= (car range) (caar ranges)) (cons range ranges))
        (else (cons (car ranges) (insert-range range (cdr ranges))))))

(define (sort-ranges ranges)
  (if (null? ranges) '()
      (insert-range (normalize-range (car ranges)) (sort-ranges (cdr ranges)))))

(define (merge-ranges ranges)
  (if (null? ranges) '()
      (let loop ((current (car ranges)) (rest (cdr ranges)) (result '()))
        (cond ((null? rest) (reverse (cons current result)))
              ((<= (caar rest) (cadr current))
               (loop (list (car current) (max (cadr current) (cadar rest)))
                     (cdr rest) result))
              (else (loop (car rest) (cdr rest) (cons current result)))))))

(define (set-selections ranges)
  (unless (and (list? ranges) (not (null? ranges)))
    (error 'invalid-selection "the selection list must not be empty"))
  (set! *selections* (merge-ranges (sort-ranges ranges)))
  ;; A caller may name any byte it likes; the next read is what decides whether
  ;; that byte is somewhere an edit can happen.
  (set! *selection-stamp* #f)
  *selections*)

(define (selections) (selection--checked))

(define (set-raw-selections selections)
  (unless (and (list? selections) (not (null? selections)))
    (error 'invalid-selection "the selection list must not be empty"))
  (for-each normalize-range selections)
  (set! *selections* selections)
  (set! *selection-stamp* #f)
  *selections*)

(define (replacement-list replacements)
  (let ((values (if (string? replacements)
                    (repeat replacements (length *selections*)) replacements)))
    (unless (and (list? values) (= (length values) (length *selections*))
                 (all? string? values))
      (error 'invalid-replacements "expected one string or one per selection"))
    values))

(define (selection-edits ranges values)
  (if (null? ranges) '()
      (cons (list (caar ranges) (cadar ranges) (car values))
            (selection-edits (cdr ranges) (cdr values)))))

(define (ranges-after-replace ranges values collapse?)
  (let loop ((remaining ranges) (texts values) (delta 0) (result '()))
    (if (null? remaining) (reverse result)
        (let* ((range (car remaining)) (text (car texts))
               (start (+ (car range) delta))
               (size (core-byte-length text))
               (end (+ start size))
               (next (if collapse? (list end end) (list start end))))
          (loop (cdr remaining) (cdr texts)
                (+ delta (- size (- (cadr range) (car range))))
                (cons next result))))))

(define (apply-to-selections replacements author collapse?)
  (let* ((values (replacement-list replacements))
         (ranges (selection-ranges))
         (next (ranges-after-replace ranges values collapse?)))
    (core-apply-transaction author (core-buffer-version)
                            (selection-edits ranges values))
    (set! *selections* next)
    (note-buffer-change)
    *selections*))

(define (replace-selections replacements . rest)
  (apply-to-selections replacements
                       (if (null? rest) "interactive" (car rest)) #f))

(define (insert-text text . rest)
  (apply-to-selections text (if (null? rest) "interactive" (car rest)) #t))

(define (replace-selection start end replacement . rest)
  (set-selections (list (list start end)))
  (replace-selections replacement (if (null? rest) "interactive" (car rest)))
  (core-buffer-version))

(define (apply-changeset author entries)
  (core-apply-changeset author entries))

(define (selected-texts)
  (map (lambda (range) (core-buffer-slice (car range) (cadr range)))
       (selection-ranges)))

(define (yank-selections)
  (set-register "\"" (selected-texts)))

(define (delete-selections)
  (yank-selections)
  (apply-to-selections "" "interactive" #t))

(define (paste-register . rest)
  (let* ((name (if (null? rest) "\"" (car rest)))
         (values (register name)))
    (when (null? values) (error 'empty-register "register is empty"))
    (apply-to-selections (if (= (length values) 1) (car values) values)
                         "interactive" #f)))

(define (undo . rest)
  (let ((version (core-undo (if (null? rest) "interactive" (car rest)))))
    (note-buffer-change)
    version))

(define (redo . rest)
  (let ((version (core-redo (if (null? rest) "interactive" (car rest)))))
    (note-buffer-change)
    version))
