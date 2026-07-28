;;; Fuzzy matching, with external finders as a pluggable ranker.
;;;
;;; Architecture note, because it drives the whole design: fzf and friends are
;;; interactive terminal programs, but this editor is a headless server whose
;;; viewers are separate client processes — there is no terminal for a finder to
;;; take over, and a session may have several viewers at once. Every such tool
;;; also has a NON-interactive filter mode (`fzf --filter`, `sk --filter`,
;;; `fzy -e`) that reads candidates on stdin and writes ranked matches to
;;; stdout. That is the integration point: the external tool RANKS, and the
;;; editor's own picker renders and selects. One mechanism then works for every
;;; picker in the editor rather than for a bespoke file-finding widget.
;;;
;;; A built-in matcher is the default so fuzzy finding works with no external
;;; dependency at all; a registered provider is an upgrade, and if the tool
;;; turns out not to be installed the filter silently falls back rather than
;;; failing the picker.

;; --- built-in matcher -------------------------------------------------------
(define (fuzzy--lower c)
  (if (and (char>=? c #\A) (char<=? c #\Z))
      (integer->char (+ 32 (char->integer c)))
      c))

;; a match right after one of these reads as the start of a word, which is what
;; makes "fb" rank foo/bar.c above fooberry.c
(define (fuzzy--separator? c)
  (or (char=? c #\/) (char=? c #\_) (char=? c #\-)
      (char=? c #\.) (char=? c #\space)))

;; Score `candidate` against `query`, or #f when the query is not a subsequence.
;; Matching is greedy — the first position that fits wins — so it is linear and
;; predictable rather than optimal; "ab" against "axxab" scores the split match,
;; not the adjacent one. Better ranking is exactly what plugging in an external
;; finder buys, which is the point of the provider below.
(define (fuzzy-score query candidate)
  (let ((query-length (string-length query))
        (candidate-length (string-length candidate)))
    (if (= query-length 0)
        0
        (let loop ((at 0) (want 0) (score 0) (previous-matched #f))
          (cond
            ((= want query-length) (- score candidate-length))
            ((= at candidate-length) #f)
            (else
             (if (char=? (fuzzy--lower (string-ref candidate at))
                         (fuzzy--lower (string-ref query want)))
                 (loop (+ at 1) (+ want 1)
                       (+ score 16
                          (if previous-matched 16 0)
                          (if (or (= at 0)
                                  (fuzzy--separator? (string-ref candidate (- at 1))))
                              12 0))
                       #t)
                 (loop (+ at 1) want (- score 1) #f))))))))

(define (fuzzy-match? query candidate)
  (if (fuzzy-score query candidate) #t #f))

;; Rank by score, descending, breaking ties by original position so the order is
;; deterministic regardless of how the underlying sort handles equal keys.
(define (fuzzy-rank query candidates)
  (if (string=? query "")
      candidates
      (let ((scored
              (let loop ((rest candidates) (index 0) (out '()))
                (if (null? rest)
                    (reverse out)
                    (let ((score (fuzzy-score query (car rest))))
                      (loop (cdr rest) (+ index 1)
                            (if score (cons (list score index (car rest)) out) out)))))))
        (map caddr
             (sort! scored
                    (lambda (a b)
                      (if (= (car a) (car b))
                          (< (cadr a) (cadr b))
                          (> (car a) (car b)))))))))

;; --- external providers -----------------------------------------------------
;; A provider is a command run as `COMMAND <quoted-query>` with the candidates
;; on stdin, one per line, printing the ranked matches. Registration is trusted
;; because it names a program to run; USING the registered provider is not,
;; since the command is fixed by that trusted registration and the query and
;; candidates are shell-quoted — the same reasoning that lets the git surface be
;; edit authority while `pipe-selections` is trusted-only.

(define *fuzzy-provider* #f)

(define (register-fuzzy-provider command)
  (unless (or (not command) (string? command))
    (error 'wrong-type-arg "a fuzzy provider is a command string or #f"))
  (set! *fuzzy-provider* command)
  command)

(define (fuzzy-provider) *fuzzy-provider*)

(define *fuzzy--quoted-apostrophe* (list->string (list #\' #\\ #\' #\')))

(define (fuzzy--shell-quote text)
  (let loop ((characters (string->list text)) (quoted "'"))
    (if (null? characters)
        (string-append quoted "'")
        (loop (cdr characters)
              (string-append quoted
                (if (char=? (car characters) #\')
                    *fuzzy--quoted-apostrophe*
                    (string (car characters))))))))

(define (fuzzy--split-lines text)
  (let ((limit (string-length text)))
    (let loop ((at 0) (start 0) (out '()))
      (cond ((= at limit)
             (reverse (if (> at start) (cons (substring text start at) out) out)))
            ((char=? (string-ref text at) #\newline)
             (loop (+ at 1) (+ at 1)
                   (if (> at start) (cons (substring text start at) out) out)))
            (else (loop (+ at 1) start out))))))

;; the newline separates candidates on the wire, so a label containing one
;; cannot be sent through an external filter
(define (fuzzy--newline-free? candidates)
  (let loop ((rest candidates))
    (cond ((null? rest) #t)
          ((pair? (regex-matches "\n" (car rest))) #f)
          (else (loop (cdr rest))))))

;; Returns the ranked candidates, or #f when the provider could not run at all
;; (exit 127 is the shell's "command not found"), so the caller can fall back.
;; An ordinary non-zero exit with no output means "no matches", which is a real
;; answer and not a failure — fzf --filter exits 1 in exactly that case.
(define (fuzzy--external command query candidates)
  (let* ((input (let loop ((rest candidates) (text ""))
                  (if (null? rest)
                      text
                      (loop (cdr rest) (string-append text (car rest) "\n")))))
         (result (core-capture
                   (string-append "printf '%s' " (fuzzy--shell-quote input)
                                  " | " command " " (fuzzy--shell-quote query))))
         (status (car result))
         (output (cadr result)))
    (if (= status 127)
        #f
        (let ((ranked (fuzzy--split-lines output)))
          ;; keep only lines that were actually offered, preserving the
          ;; provider's ordering — that ordering is the ranking we asked for
          (let loop ((rest ranked) (out '()))
            (cond ((null? rest) (reverse out))
                  ((member (car rest) candidates) (loop (cdr rest) (cons (car rest) out)))
                  (else (loop (cdr rest) out))))))))

;; The one entry point every picker uses. An empty query keeps the list intact
;; and, importantly, does not shell out.
(define (fuzzy-filter query candidates)
  (cond ((string=? query "") candidates)
        ((null? candidates) '())
        ((and *fuzzy-provider* (fuzzy--newline-free? candidates))
         (or (fuzzy--external *fuzzy-provider* query candidates)
             (fuzzy-rank query candidates)))
        (else (fuzzy-rank query candidates))))
