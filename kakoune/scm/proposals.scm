;; kmacs stock extension: proposal states (DESIGN §4.4, first form)
;;
;; "Agent proposes, human accepts." A proposal is a NOT-YET-APPLIED authored
;; edit: it renders as ghost text in the display pipeline (kakoune's stock
;; replace-ranges highlighter — virtual text, the buffer untouched) and
;; becomes real only through the §4.3 transaction layer. That reuse is the
;; point: accepting carries the proposal's author and base version, so a
;; proposal against a buffer that has since moved REBASES through the
;; intervening edits, and one whose target text changed underneath it is
;; REJECTED rather than mis-applied — the ghost stays for the human to
;; reconsider. Rejecting just clears the ghost; nothing ever touched the
;; buffer.
;;
;; Multiple proposals can be pending in one buffer at once — the agent
;; proposes several edits, each a separate ghost, accepted/rejected
;; individually (by id) or together. They share one range-specs option
;; stamped at their common base version, so kakoune forward-maps every ghost
;; through subsequent edits uniformly (including an accepted sibling's edit).
;; v1 scope: simultaneous proposals assume a shared buffer version (a batch —
;; no intervening keystrokes); multi-line text renders as its first line + …
;; while the FULL text applies on accept; §4.4's cheap buffer forking
;; (persistent rope) remains the v2 substrate for whole-buffer proposals.
;;
;; Trust model (audited for the readonly grant): proposing never mutates the
;; buffer, so kak-propose / kak-proposal / kak-proposal-reject are granted
;; to the READONLY profile — an observation-only agent can still suggest and
;; withdraw; only kak-proposal-accept (which edits) requires the editor
;; profile. The audit obligation that grant creates: every value a confined
;; caller controls that reaches kak-exec on this path must be inert —
;; coordinates are contract-checked integers, the proposal text is
;; spec-escaped then kak-quoted (kakoune single-quoted strings neither
;; %-expand nor nest), the buffer name is kak-quoted, and the author string
;; is stored but never interpolated into a command.

(kak-exec "try %{ declare-option -hidden range-specs kmacs_proposals }")
(kak-exec "try %{ set-face global KmacsGhost rgb:888888+i }")

(define kmacs--proposals (make-hash-table))  ; buffer name -> list of records
(define kmacs--proposal-counter 0)           ; each record: alist id/author/base/edits

(define (kmacs--buf-props buf) (or (hash-table-ref kmacs--proposals buf) ()))
(define (kmacs--rec-field r k) (cdr (assoc k r)))
(define (kmacs--filter pred lst)   ; s7 here has no filter
  (cond ((null? lst) ())
        ((pred (car lst)) (cons (car lst) (kmacs--filter pred (cdr lst))))
        (else (kmacs--filter pred (cdr lst)))))

;; ghost display text: first line only (+ ellipsis), spec chars escaped
(define (kmacs--prop-esc s)
  (let* ((nl (char-position #\newline s))
         (line (if nl (string-append (substring s 0 nl) "…") s)))
    (list->string
     (apply append (map (lambda (c)
                          (if (memv c (list #\\ #\| #\{)) (list #\\ c) (list c)))
                        (string->list line))))))

;; 0-based end-exclusive range -> kakoune range-spec; an empty range is a
;; pure insertion point (line.col+0)
(define (kmacs--prop-spec sl sc el ec text)
  (string-append
   (if (and (= sl el) (= sc ec))
       (string-append (number->string (+ 1 sl)) "." (number->string (+ 1 sc)) "+0")
       (string-append (number->string (+ 1 sl)) "." (number->string (+ 1 sc)) ","
                      (number->string (+ 1 el)) "." (number->string (max ec 1))))
   "|{KmacsGhost}" (kmacs--prop-esc text)))

;; repaint all of a buffer's ghosts as one range-specs option, stamped at the
;; shared (oldest) base so kakoune forward-maps every ghost through later
;; edits — buf is kak-quoted (a name is a file path; the readonly-grant audit
;; requires every interpolation on this path be inert)
(define (kmacs--prop-repaint buf)
  (let ((recs (kmacs--buf-props buf)))
    (if (null? recs)
        (kak-exec (string-append
                   "try %{ evaluate-commands -buffer " (kak-quote buf)
                   " %{ set-option buffer kmacs_proposals %val{timestamp} } }"))
        (let ((base (apply min (map (lambda (r) (kmacs--rec-field r "base")) recs)))
              (specs (apply string-append
                       (map (lambda (r)
                              (string-append " " (kak-quote
                                (apply kmacs--prop-spec (car (kmacs--rec-field r "edits"))))))
                            recs))))
          (kak-exec (string-append
                     "try %{ evaluate-commands -buffer " (kak-quote buf) " %{ "
                     "add-highlighter -override buffer/kmacs-proposals replace-ranges kmacs_proposals ; "
                     "set-option buffer kmacs_proposals " (number->string base) specs " } }"))))))

(define (kak-propose author sl sc el ec text)
  "(kak-propose author sl sc el ec text) propose replacing the 0-based end-exclusive range with text; ghost-rendered, applied only on accept; returns the proposal id"
  (set! kmacs--proposal-counter (+ 1 kmacs--proposal-counter))
  (let ((buf (kak-buffer-name))
        (id kmacs--proposal-counter))
    (hash-table-set! kmacs--proposals buf
      (cons (list (cons "id" id) (cons "author" author) (cons "base" (kak-buffer-version))
                  (cons "edits" (list (list sl sc el ec text))))
            (kmacs--buf-props buf)))            ; most-recent first
    (kmacs--prop-repaint buf)
    id))

(define (kmacs--rec->list r)   ; record -> (id author base edits)
  (list (kmacs--rec-field r "id") (kmacs--rec-field r "author")
        (kmacs--rec-field r "base") (kmacs--rec-field r "edits")))

(define (kak-proposals)
  "(kak-proposals) all pending proposals in the current buffer: list of (id author base edits), most recent first"
  (map kmacs--rec->list (kmacs--buf-props (kak-buffer-name))))

(define (kak-proposal)
  "(kak-proposal) the current buffer's most-recent pending proposal: (id author base edits) or #f"
  (let ((recs (kmacs--buf-props (kak-buffer-name))))
    (and (pair? recs) (kmacs--rec->list (car recs)))))

;; apply one record through the transaction layer (rebasing if the buffer
;; moved past its base; a real conflict throws and is caught by the caller)
(define (kmacs--prop-apply r)
  (let ((author (kmacs--rec-field r "author"))
        (base (kmacs--rec-field r "base"))
        (edits (kmacs--rec-field r "edits")))
    (if (= base (kak-buffer-version))
        (kak-apply-transaction author base edits)
        (kak-rebase-transaction author base edits))))

(define (kak-proposal-reject . id)
  "(kak-proposal-reject [id]) drop one pending proposal (or all in the buffer if no id); the buffer was never touched"
  (let* ((buf (kak-buffer-name))
         (recs (kmacs--buf-props buf))
         (keep (if (pair? id)
                   (kmacs--filter (lambda (r) (not (equal? (kmacs--rec-field r "id") (car id)))) recs)
                   ())))
    (hash-table-set! kmacs--proposals buf keep)
    (kmacs--prop-repaint buf)
    (pair? recs)))

(define (kak-proposal-accept . id)
  "(kak-proposal-accept [id]) apply one pending proposal (or all if no id) through the transaction layer, rebasing if the buffer moved; returns the last new version"
  (let* ((buf (kak-buffer-name))
         (recs (kmacs--buf-props buf))
         (targets (if (pair? id)
                      (kmacs--filter (lambda (r) (equal? (kmacs--rec-field r "id") (car id))) recs)
                      recs)))
    (when (null? targets) (error 'kak-error "no such pending proposal"))
    ;; apply bottom-up (highest start line first) so earlier edits never shift
    ;; a later one; each rebases through the buffer moves the prior ones caused
    (let ((ordered (sort! (copy targets) (lambda (a b)
                     (> (car (car (kmacs--rec-field a "edits")))
                        (car (car (kmacs--rec-field b "edits"))))))))
      (let loop ((rs ordered) (v (kak-buffer-version)))
        (if (null? rs)
            (begin
              (hash-table-set! kmacs--proposals buf
                (kmacs--filter (lambda (r)
                  (not (memq r targets))) recs))
              (kmacs--prop-repaint buf)
              v)
            (loop (cdr rs) (kmacs--prop-apply (car rs))))))))

(kak-defsig "kak-propose" "propose an authored edit: ghost-rendered virtual text, applied to the buffer only on accept (via the transaction layer)" 'integer #f
  '("author" string "who proposes (this agent)")
  '("sl" integer "start line, 0-based")
  '("sc" integer "start column, 0-based byte")
  '("el" integer "end line, 0-based")
  '("ec" integer "end column, 0-based byte, exclusive")
  '("text" string "the proposed replacement text"))
(kak-defsig "kak-proposal" "the current buffer's most-recent pending proposal: (id author base edits), or #f" 'list #f)
(kak-defsig "kak-proposals" "all pending proposals in the current buffer: list of (id author base edits), most recent first" 'list #f)
(kak-defsig "kak-proposal-accept" "apply a pending proposal (optional id arg; all if omitted) through the transaction layer; stale proposals rebase; returns the new version" 'integer #f)
(kak-defsig "kak-proposal-reject" "drop a pending proposal (optional id arg; all if omitted); the buffer was never touched" 'boolean #f)
(for-each kmacs--wrap-contract!
          '("kak-propose" "kak-proposal" "kak-proposals"
            "kak-proposal-accept" "kak-proposal-reject"))

;; the human surface
(kak-define-command "proposal-show"
  (lambda ()
    (let ((p (kak-proposal)))
      (kak-exec (string-append "echo " (kak-quote
        (if p
            (string-append "proposal #" (number->string (car p))
                           " by " (cadr p) ": "
                           (kmacs--prop-esc (list-ref (car (list-ref p 3)) 4)))
            "no pending proposal")))))))

(kak-define-command "proposal-accept"
  (lambda () (kak-proposal-accept)))

(kak-define-command "proposal-reject"
  (lambda () (kak-proposal-reject)))
