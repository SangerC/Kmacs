;;; Proposal branches: cheap buffer forks whose edits are inert until accepted.

(define *proposals* '())

(define (proposal-names) (reverse (map car *proposals*)))

(define (proposal name)
  (get-entry (canonical-name name) *proposals*))

;; Withdrawing your own proposal is not adjudication; rejecting someone else's
;; is. Accepting and rejecting are the two halves of one decision, so a client
;; that cannot make one must not be able to make the other -- and `readonly`
;; grants `reject-proposal` because an agent needs to be able to take back its
;; own preview. Nothing checked WHOSE preview, so a confined agent could
;; silently destroy the user's pending work, or a second agent's, fork buffer
;; and all, with nothing raised and nothing recorded.
;;
;; The creating client is recorded rather than the `author` string, because
;; `author` is an argument: a confined caller picks it, so authorizing on it
;; authorizes on nothing.
(define (proposal-creator state)
  (if (> (length state) 4) (list-ref state 4) ""))

;; How many proposals one client may have waiting at once.
;;
;; Not a memory bound -- a fork shares structure with its source, so two and a
;; half thousand of them over a 121 KB buffer cost less than a megabyte. The
;; reason to bound it is that a pending proposal is a claim on the USER'S
;; attention: it renders into their buffer every frame and stays until a person
;; answers it. A confined client can only propose, which is the design, but
;; "only propose" should not mean "propose without end" -- unanswered, they
;; slow every frame and bury whatever the user was actually being asked.
;;
;; Counted PER CLIENT rather than globally, because a global cap would let one
;; agent fill the table and deny the user, or another agent, the ability to
;; propose at all -- a worse hole than the one it closes.
(define-option "proposal-limit" 64
  (lambda (value) (and (integer? value) (> value 0))))

(define (proposal-count-for client)
  (let loop ((rest *proposals*) (count 0))
    (cond ((null? rest) count)
          ((string=? (proposal-creator (cdr (car rest))) client)
           (loop (cdr rest) (+ count 1)))
          (else (loop (cdr rest) count)))))

(define (proposal--may-reject? state)
  (or (string=? (or (core-current-client) "") (proposal-creator state))
      (capability-grants? (core-current-profile) 'accept-proposal)))

(define (proposal--check-reject state)
  (unless (proposal--may-reject? state)
    (error 'capability-denied
           "rejecting a proposal this client did not create needs the authority to accept it")))

(define (proposal-delta-conflicts? delta start end)
  (let ((delta-start (car delta)) (delta-end (cadr delta)))
    (if (= start end)
        (and (< delta-start start) (< start delta-end))
        (if (= delta-start delta-end)
            (and (< start delta-start) (< delta-start end))
            (and (< start delta-end) (< delta-start end))))))

(define (proposal-first-conflict deltas start end)
  (cond ((null? deltas) #f)
        ((proposal-delta-conflicts? (car deltas) start end) (car deltas))
        (else (proposal-first-conflict (cdr deltas) start end))))

(define (proposal-forward-point point after-insert deltas)
  (let loop ((rest deltas) (shift 0))
    (if (null? rest) (+ point shift)
        (let* ((delta (car rest)) (start (car delta)) (end (cadr delta))
               (old-length (- end start))
               (new-length (core-byte-length (caddr delta))))
          (if (< point start) (+ point shift)
              (loop (cdr rest)
                    (if (or (and (= old-length 0)
                                 (or (> point start)
                                     (and (= point start) after-insert)))
                            (and (not (= old-length 0)) (>= point end)))
                        (+ shift (- new-length old-length))
                        shift)))))))

(define (proposal-rebase-overlay edit changes)
  (let loop ((start (car edit)) (end (cadr edit))
             (rest changes) (conflict #f))
    (if (null? rest) (list start end (caddr edit) conflict)
        (let* ((deltas (cadddr (car rest)))
               (overlap (let scan ((items deltas))
                          (and (not (null? items))
                               (or (proposal-delta-conflicts? (car items) start end)
                                   (scan (cdr items)))))))
          (if overlap
              ;; A conflicted ghost becomes an insertion before the changed
              ;; source span, so it remains visible without hiding live text.
              (let ((anchor (proposal-forward-point
                              (car (proposal-first-conflict deltas start end))
                              #f deltas)))
                (loop anchor anchor (cdr rest) #t))
              (let ((point-edit (= start end)))
                (loop (proposal-forward-point start #t deltas)
                      (proposal-forward-point end point-edit deltas)
                      (cdr rest) conflict)))))))

(define (current-proposal-entries)
  (let ((source (core-buffer-name)))
    (let loop ((entries (reverse *proposals*)) (result '()))
      (cond ((null? entries) (reverse result))
            ((string=? source (cadr (car entries)))
             (loop (cdr entries) (cons (car entries) result)))
            (else (loop (cdr entries) result))))))

(define (proposal-entry-overlays entry)
  (let* ((name (car entry)) (state (cdr entry))
         (changes (core-changes-since (cadr state))))
    (map (lambda (edit)
           (cons name (cons (caddr state)
             (proposal-rebase-overlay edit changes))))
         (cadddr state))))

(define (proposal-overlays)
  (apply append (map proposal-entry-overlays (current-proposal-entries))))

(define (insert-proposal-edit edit edits)
  (cond ((null? edits) (list edit))
        ((or (< (car edit) (caar edits))
             (and (= (car edit) (caar edits)) (< (cadr edit) (cadar edits))))
         (cons edit edits))
        (else (cons (car edits) (insert-proposal-edit edit (cdr edits))))))

(define (validate-proposal-edits edits)
  (unless (list? edits) (error 'invalid-edit "proposal edits must be a list"))
  (let ((limit (core-buffer-length)))
    (for-each
      (lambda (edit)
        (unless (and (list? edit) (= (length edit) 3)
                     (integer? (car edit)) (integer? (cadr edit))
                     (string? (caddr edit)) (>= (car edit) 0)
                     (>= (cadr edit) (car edit)) (<= (cadr edit) limit))
          (error 'invalid-edit "invalid proposal edit")))
      edits))
  (let ((sorted (let loop ((rest edits) (result '()))
                  (if (null? rest) result
                      (loop (cdr rest) (insert-proposal-edit (car rest) result))))))
    (let loop ((rest sorted))
      (unless (or (null? rest) (null? (cdr rest)))
        (let ((left (car rest)) (right (cadr rest)))
          (when (or (< (car right) (cadr left))
                    (and (= (car left) (cadr left))
                         (= (car right) (cadr right))
                         (= (car left) (car right))))
            (error 'overlapping-edits "proposal edits must not overlap")))
        (loop (cdr rest))))
    sorted))

(define (propose-edits name author edits)
  (let ((key (canonical-name name))
        (source (core-buffer-name))
        (base (core-buffer-version))
        (filetype (buffer-filetype))
        (validated (validate-proposal-edits edits)))
    (when (proposal key) (error 'proposal-exists "proposal name already exists"))
    (let ((client (or (core-current-client) "")))
      (when (>= (proposal-count-for client) (option "proposal-limit"))
        (error 'too-many-proposals
               "this client already has the maximum pending proposals")))
    (save-selection-context)
    (core-buffer-fork key)
    (unless (string=? filetype "") (set-buffer-filetype filetype))
    (restore-selection-context)
    (core-apply-transaction author 0 validated)
    (save-selection-context)
    (core-buffer-switch source)
    (restore-selection-context)
    (set! *proposals*
          (put-entry key (list source base author validated
                               (or (core-current-client) ""))
                     *proposals*))
    (core-view-changed)
    key))

(define (reject-proposal name)
  (let* ((key (canonical-name name))
         (state (proposal key)))
    (unless state (error 'unknown-proposal "unknown proposal"))
    (proposal--check-reject state)
    (let* ((source (car state))
           (return-buffer (if (string=? (core-buffer-name) key)
                              source (core-buffer-name))))
      (save-selection-context)
      (unless (string=? (core-buffer-name) source)
        (core-buffer-switch source))
      (restore-selection-context)
      (set! *proposals* (remove-key key *proposals*))
      (forget-buffer-syntax key)
      (catch #t (lambda () (core-buffer-delete key)) (lambda ignored #f))
      (core-view-changed)
      (unless (string=? return-buffer source)
        (switch-buffer return-buffer))
      key)))

(define (accept-proposal name)
  (let* ((key (canonical-name name))
         (state (proposal key)))
    (unless state (error 'unknown-proposal "unknown proposal"))
    (let ((return-buffer (core-buffer-name)))
      (save-selection-context)
      (core-buffer-switch (car state))
      (restore-selection-context)
      (let ((outcome
              (catch #t
                (lambda ()
                  (core-rebase-transaction (caddr state) (cadr state) (cadddr state))
                  (list #t key))
                (lambda failure (list #f failure)))))
        (when (not (string=? return-buffer (car state)))
          (switch-buffer return-buffer))
        (if (car outcome)
            (begin
              (set! *proposals* (remove-key key *proposals*))
              (forget-buffer-syntax key)
              (catch #t (lambda () (core-buffer-delete key)) (lambda ignored #f))
              key)
            (apply error (cadr outcome)))))))

(define (proposal-batch-position item)
  (let loop ((overlays (cadr item)) (position -1))
    (if (null? overlays) position
        (loop (cdr overlays) (max position (caddr (car overlays)))))))

(define (insert-proposal-batch item items)
  (cond ((null? items) (list item))
        ((> (proposal-batch-position item) (proposal-batch-position (car items)))
         (cons item items))
        (else (cons (car items) (insert-proposal-batch item (cdr items))))))

(define (accept-proposals)
  (let* ((entries (current-proposal-entries))
         (batches (map (lambda (entry)
                         (list entry (proposal-entry-overlays entry)))
                       entries))
         (overlays (apply append (map cadr batches))))
    (when (let conflict? ((rest overlays))
            (and (not (null? rest))
                 (or (list-ref (car rest) 5) (conflict? (cdr rest)))))
      (error 'conflict "a pending proposal overlaps an intervening edit"))
    ;; Reuse proposal validation to reject overlaps between separate branches
    ;; before the first source transaction is allowed to commit.
    (validate-proposal-edits
      (map (lambda (overlay)
             (list (caddr overlay) (cadddr overlay) (list-ref overlay 4)))
           overlays))
    (let order ((rest batches) (sorted '()))
      (if (null? rest)
          (begin
            (for-each (lambda (item) (accept-proposal (caar item))) sorted)
            (map car entries))
          (order (cdr rest) (insert-proposal-batch (car rest) sorted))))))

(define (reject-proposals)
  (let ((names (map car (current-proposal-entries))))
    ;; the whole set is checked before any of it is withdrawn: rejecting three
    ;; and then refusing on the fourth is the worst of both answers
    (for-each (lambda (name) (proposal--check-reject (proposal name))) names)
    (for-each reject-proposal names)
    names))
