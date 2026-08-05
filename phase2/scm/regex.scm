;;; A regular-expression engine, in Scheme. Search was literal-only; this is the
;;; matcher the search entry points were written to accept underneath them.
;;; Keeping it here rather than in the core follows the boundary rule: it is
;;; pure data transformation with no resource authority, and it is not on the
;;; per-keystroke hot path.
;;;
;;; Supported syntax:
;;;   literals, `.` (any byte but newline), `\` escapes
;;;   classes [abc] [^abc] [a-z], and \d \w \s with negated \D \W \S
;;;   anchors ^ $, alternation |, groups (...) with captures
;;;   quantifiers * + ? and their lazy forms *? +? ??, plus {n} {n,} {n,m}
;;;
;;; Strings are byte-indexed in s7, so the engine matches BYTES. That keeps
;;; offsets consistent with every other coordinate in the image; a multibyte
;;; character is matched by its byte sequence, and a class like [a-z] is a byte
;;; range. Matching is backtracking, so a pathological pattern can be slow —
;;; acceptable for interactive search, and the reason the API takes a compiled
;;; pattern so a caller can reuse it across a buffer scan.

;; ---- parsing ---------------------------------------------------------------
;; The AST is plain lists:
;;   (char c) (any) (class negated items) (bol) (eol)
;;   (seq node ...) (alt node ...) (group index node)
;;   (repeat node minimum maximum greedy?)   maximum #f means unbounded

(define (rx--digit? c) (and (char>=? c #\0) (char<=? c #\9)))

(define (rx--class-escape c)
  (case c
    ((#\d) (list 'class #f (list (cons #\0 #\9))))
    ((#\D) (list 'class #t (list (cons #\0 #\9))))
    ((#\w) (list 'class #f (list (cons #\a #\z) (cons #\A #\Z) (cons #\0 #\9) #\_)))
    ((#\W) (list 'class #t (list (cons #\a #\z) (cons #\A #\Z) (cons #\0 #\9) #\_)))
    ((#\s) (list 'class #f (list #\space #\tab #\newline #\return)))
    ((#\S) (list 'class #t (list #\space #\tab #\newline #\return)))
    (else #f)))

(define (rx--literal-escape c)
  (case c
    ((#\n) #\newline)
    ((#\t) #\tab)
    ((#\r) #\return)
    (else c)))

;; parse-state is a pair of the pattern and a mutable position box
(define (regex-compile pattern)
  (unless (string? pattern) (error 'wrong-type-arg "a regex pattern must be a string"))
  (let ((limit (string-length pattern))
        (at 0)
        (groups 0))
    (define (peek) (and (< at limit) (string-ref pattern at)))
    (define (next!) (let ((c (peek))) (set! at (+ at 1)) c))
    (define (eat? c) (and (eqv? (peek) c) (begin (set! at (+ at 1)) #t)))

    ;; [ ... ] — a leading ^ negates, a leading ] is a literal
    (define (parse-class)
      (let ((negated (eat? #\^)))
        (let loop ((items '()) (first #t))
          (let ((c (peek)))
            (cond
              ((not c) (error 'regex-parse "unterminated character class"))
              ((and (char=? c #\]) (not first))
               (next!)
               (list 'class negated (reverse items)))
              (else
               (next!)
               (let ((item
                       (if (char=? c #\\)
                           (let ((escaped (next!)))
                             (unless escaped (error 'regex-parse "trailing backslash"))
                             (or (rx--class-escape escaped)
                                 (rx--literal-escape escaped)))
                           c)))
                 ;; a range only when a plain '-' is followed by a real member
                 (if (and (char? item) (eqv? (peek) #\-)
                          (< (+ at 1) limit)
                          (not (char=? (string-ref pattern (+ at 1)) #\])))
                     (begin
                       (next!)
                       (let ((high (let ((h (next!)))
                                     (if (char=? h #\\) (rx--literal-escape (next!)) h))))
                         (loop (cons (cons item high) items) #f)))
                     (loop (cons item items) #f)))))))))

    (define (parse-atom)
      (let ((c (peek)))
        (cond
          ((not c) #f)
          ((char=? c #\() (next!)
           (set! groups (+ groups 1))
           (let ((index groups))
             (let ((inner (parse-alt)))
               (unless (eat? #\)) (error 'regex-parse "unclosed group"))
               (list 'group index inner))))
          ((char=? c #\[) (next!) (parse-class))
          ((char=? c #\.) (next!) (list 'any))
          ((char=? c #\^) (next!) (list 'bol))
          ((char=? c #\$) (next!) (list 'eol))
          ((char=? c #\\) (next!)
           (let ((escaped (next!)))
             (unless escaped (error 'regex-parse "trailing backslash"))
             (or (rx--class-escape escaped)
                 (list 'char (rx--literal-escape escaped)))))
          ((or (char=? c #\)) (char=? c #\|)) #f)
          (else (next!) (list 'char c)))))

    ;; {n} {n,} {n,m}; anything else after { is a literal brace
    (define (parse-braces)
      (let ((save at))
        (next!)                                  ; consume {
        (let loop ((digits '()))
          (let ((c (peek)))
            (cond
              ((and c (rx--digit? c)) (next!) (loop (cons c digits)))
              ((null? digits) (set! at save) #f)
              ((eqv? c #\}) (next!)
               (let ((n (string->number (list->string (reverse digits)))))
                 (cons n n)))
              ((eqv? c #\,)
               (next!)
               (let ((minimum (string->number (list->string (reverse digits)))))
                 (let inner ((high '()))
                   (let ((d (peek)))
                     (cond
                       ((and d (rx--digit? d)) (next!) (inner (cons d high)))
                       ((eqv? d #\}) (next!)
                        (cons minimum (if (null? high) #f
                                          (string->number (list->string (reverse high))))))
                       (else (set! at save) #f))))))
              (else (set! at save) #f))))))

    (define (parse-quantified)
      (let ((atom (parse-atom)))
        (and atom
             (let loop ((node atom))
               (let ((c (peek)))
                 (cond
                   ((eqv? c #\*) (next!) (loop (list 'repeat node 0 #f (not (eat? #\?)))))
                   ((eqv? c #\+) (next!) (loop (list 'repeat node 1 #f (not (eat? #\?)))))
                   ((eqv? c #\?) (next!) (loop (list 'repeat node 0 1 (not (eat? #\?)))))
                   ((eqv? c #\{)
                    (let ((bounds (parse-braces)))
                      (if bounds
                          (loop (list 'repeat node (car bounds) (cdr bounds) (not (eat? #\?))))
                          node)))
                   (else node)))))))

    (define (parse-seq)
      (let loop ((nodes '()))
        (let ((node (parse-quantified)))
          (if node
              (loop (cons node nodes))
              (cons 'seq (reverse nodes))))))

    (define (parse-alt)
      (let loop ((branches (list (parse-seq))))
        (if (eat? #\|)
            (loop (cons (parse-seq) branches))
            (if (= (length branches) 1)
                (car branches)
                (cons 'alt (reverse branches))))))

    (let ((ast (parse-alt)))
      (unless (= at limit) (error 'regex-parse "unexpected character in pattern"))
      (list ast groups))))

;; ---- matching --------------------------------------------------------------
(define (rx--class-member? items c)
  (let loop ((rest items))
    (cond ((null? rest) #f)
          ((char? (car rest)) (if (char=? (car rest) c) #t (loop (cdr rest))))
          ;; a nested class escape inside [...]
          ((and (pair? (car rest)) (eq? (caar rest) 'class))
           (if (rx--class-match? (car rest) c) #t (loop (cdr rest))))
          ((and (char>=? c (caar rest)) (char<=? c (cdar rest))) #t)
          (else (loop (cdr rest))))))

(define (rx--class-match? node c)
  (let ((negated (cadr node)) (items (caddr node)))
    (if negated
        (not (rx--class-member? items c))
        (rx--class-member? items c))))

;; Backtracking has an exponential worst case — `(a+)+b` against a long run of
;; `a` never finishing is the classic example. Matching runs on the request
;; path, so an unbounded search would freeze the event loop for EVERY client of
;; a session, and an editor-profile agent could trigger it through the signed
;; surface. A step budget makes the worst case bounded: the attempt raises
;; instead of hanging, and because the error propagates out of the scan, one
;; pathological position ends the whole call rather than repeating per position.
;; Ordinary patterns use orders of magnitude fewer steps than this.
(define *regex-step-limit* 200000)
(define *regex-steps* 0)

(define (rx--step!)
  (set! *regex-steps* (+ *regex-steps* 1))
  (when (> *regex-steps* *regex-step-limit*)
    (error 'regex-too-complex
           "regular expression exceeded its matching budget")))

;; k receives the position after this node; returning #f from k backtracks
(define (rx--match node text position captures k)
  (rx--step!)
  (let ((limit (string-length text)))
    (case (car node)
      ((char)
       (and (< position limit)
            (char=? (string-ref text position) (cadr node))
            (k (+ position 1))))
      ((any)
       (and (< position limit)
            (not (char=? (string-ref text position) #\newline))
            (k (+ position 1))))
      ((class)
       (and (< position limit)
            (rx--class-match? node (string-ref text position))
            (k (+ position 1))))
      ((bol)
       (and (or (= position 0)
                (char=? (string-ref text (- position 1)) #\newline))
            (k position)))
      ((eol)
       (and (or (= position limit)
                (char=? (string-ref text position) #\newline))
            (k position)))
      ((seq)
       (let loop ((nodes (cdr node)) (at position))
         (if (null? nodes)
             (k at)
             (rx--match (car nodes) text at captures
                        (lambda (next) (loop (cdr nodes) next))))))
      ((alt)
       (let loop ((branches (cdr node)))
         (and (pair? branches)
              (or (rx--match (car branches) text position captures k)
                  (loop (cdr branches))))))
      ((group)
       (let* ((index (cadr node))
              (start-slot (* 2 index))
              (end-slot (+ start-slot 1))
              (saved-start (vector-ref captures start-slot))
              (saved-end (vector-ref captures end-slot)))
         (or (rx--match (caddr node) text position captures
               (lambda (next)
                 (vector-set! captures start-slot position)
                 (vector-set! captures end-slot next)
                 (k next)))
             (begin (vector-set! captures start-slot saved-start)
                    (vector-set! captures end-slot saved-end)
                    #f))))
      ((repeat)
       (let ((sub (cadr node)) (minimum (caddr node))
             (maximum (cadddr node)) (greedy (list-ref node 4)))
         ;; consume the required copies, then optional ones in the chosen order
         (let required ((count 0) (at position))
           (if (< count minimum)
               (rx--match sub text at captures
                          (lambda (next) (required (+ count 1) next)))
               (let optional ((seen count) (at at))
                 (let ((more
                         (lambda ()
                           (and (or (not maximum) (< seen maximum))
                                (rx--match sub text at captures
                                  (lambda (next)
                                    ;; An iteration that consumed nothing ENDS
                                    ;; the loop. Rejecting it instead -- which
                                    ;; is the obvious way to stop a zero-width
                                    ;; repeat spinning -- terminates just as
                                    ;; well but quietly changes what the
                                    ;; pattern means: it sends the matcher back
                                    ;; to look for a non-empty way through the
                                    ;; body, so `(x{0,3}|a)*` against "aaa"
                                    ;; matched all three rather than matching
                                    ;; empty. Every Perl-family engine -- which
                                    ;; is every engine a user has met -- stops
                                    ;; here, and a search that finds a
                                    ;; different span than the user's mental
                                    ;; model is a search that edits the wrong
                                    ;; bytes under `replace-all`.
                                    (if (> next at)
                                        (optional (+ seen 1) next)
                                        (k next))))))) 
                       (stop (lambda () (k at))))
                   (if greedy
                       (or (more) (stop))
                       (or (stop) (more)))))))))
      (else (error 'regex-match "unknown regex node")))))

;; Match `compiled` anchored at `position`; returns (end capture-vector) or #f.
(define (regex-match-at compiled text position)
  (set! *regex-steps* 0)                  ; budget is per anchored attempt
  (let* ((ast (car compiled))
         (groups (cadr compiled))
         (captures (make-vector (* 2 (+ groups 1)) #f))
         (end (rx--match ast text position captures (lambda (at) at))))
    (and end
         (begin (vector-set! captures 0 position)
                (vector-set! captures 1 end)
                (list end captures)))))

;; First match at or after `from`; returns (start end capture-vector) or #f.
(define (regex-search compiled text from)
  (let ((limit (string-length text)))
    (let loop ((position (max 0 from)))
      (and (<= position limit)
           (let ((found (regex-match-at compiled text position)))
             (if found
                 (list position (car found) (cadr found))
                 (loop (+ position 1))))))))

;; Every non-overlapping match as (start end) ranges. A zero-width match still
;; advances, so an empty-matching pattern terminates instead of spinning.
(define (regex-matches pattern text)
  (let ((compiled (regex-compile pattern))
        (limit (string-length text)))
    (let loop ((from 0) (found '()))
      (if (> from limit)
          (reverse found)
          (let ((match (regex-search compiled text from)))
            (if (not match)
                (reverse found)
                (let ((start (car match)) (end (cadr match)))
                  (loop (if (= end start) (+ end 1) end)
                        (cons (list start end) found)))))))))

(define (rx--capture-texts text captures)
  (let ((count (quotient (vector-length captures) 2)))
    (let loop ((index 0) (out '()))
      (if (= index count)
          (reverse out)
          (let ((start (vector-ref captures (* 2 index)))
                (end (vector-ref captures (+ 1 (* 2 index)))))
            (loop (+ index 1)
                  (cons (and start end (substring text start end)) out)))))))

;; Every non-overlapping match as (start end capture-texts), so a caller can
;; compute a different replacement per match from its own groups.
(define (regex-match-all pattern text)
  (let ((compiled (regex-compile pattern))
        (limit (string-length text)))
    (let loop ((from 0) (found '()))
      (if (> from limit)
          (reverse found)
          (let ((match (regex-search compiled text from)))
            (if (not match)
                (reverse found)
                (let ((start (car match)) (end (cadr match)))
                  (loop (if (= end start) (+ end 1) end)
                        (cons (list start end (rx--capture-texts text (caddr match)))
                              found)))))))))

;; The capture texts of the first match at or after `from`, index 0 being the
;; whole match, or #f when the pattern does not match.
(define (regex-captures pattern text from)
  (let* ((compiled (regex-compile pattern))
         (match (regex-search compiled text from)))
    (and match
         (let* ((captures (caddr match))
                (count (quotient (vector-length captures) 2)))
           (let loop ((index 0) (out '()))
             (if (= index count)
                 (reverse out)
                 (let ((start (vector-ref captures (* 2 index)))
                       (end (vector-ref captures (+ 1 (* 2 index)))))
                   (loop (+ index 1)
                         (cons (and start end (substring text start end)) out)))))))))
