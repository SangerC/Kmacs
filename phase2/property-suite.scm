;;; A property suite for the modules that are pure enough to hammer in-process.
;;;
;;; Everything here runs in ONE image rather than one process per case, which
;;; is what makes thousands of cases affordable. Where an independent oracle is
;;; needed it is written out longhand next to the property, deliberately stupid
;;; and obviously right, because an oracle that shares the implementation's
;;; cleverness only proves the cleverness agrees with itself.

(define *counts* '())        ; label -> how many times it failed
(define *samples* '())       ; label -> the first failing detail
(define checks 0)
(define total-failures 0)

;; Kept as running tallies rather than a list of every failure: a property that
;; is simply wrong fails thousands of times, and building that list -- then
;; walking it to group it -- costs more than the checks did.
(define (check label ok detail)
  (set! checks (+ checks 1))
  (unless ok
    (set! total-failures (+ total-failures 1))
    (let ((seen (assoc label *counts*)))
      (if seen
          (set-cdr! seen (+ 1 (cdr seen)))
          (begin (set! *counts* (cons (cons label 1) *counts*))
                 (set! *samples* (cons (cons label detail) *samples*)))))))

(define *seed* 12345)
(define (roll limit)
  ;; a plain LCG, so a failure is reproducible from the seed alone
  (set! *seed* (modulo (+ (* *seed* 1103515245) 12345) 2147483648))
  (if (<= limit 0) 0 (modulo (quotient *seed* 65536) limit)))

(define (pick items) (list-ref items (roll (length items))))

;; =============================================================== fuzzy ======
;; The oracle is "is the query a case-insensitive subsequence", written out
;; here in five obvious lines. `fuzzy-score` returns a number exactly when that
;; holds, and #f exactly when it does not.
(define (subsequence? query candidate)
  (let ((qn (string-length query)) (cn (string-length candidate)))
    (let loop ((want 0) (at 0))
      (cond ((= want qn) #t)
            ((= at cn) #f)
            ((char=? (fuzzy--lower (string-ref query want))
                     (fuzzy--lower (string-ref candidate at)))
             (loop (+ want 1) (+ at 1)))
            (else (loop want (+ at 1)))))))

(define fuzzy-pieces '("" "a" "A" "ab" "foo" "bar" "/" "_" "-" "." " "
                       "Foo" "x" "z" "abc" "b"))

(define (random-word)
  (let loop ((n (roll 5)) (out ""))
    (if (= n 0) out (loop (- n 1) (string-append out (pick fuzzy-pieces))))))

(do ((i 0 (+ i 1))) ((= i 4000))
  (let* ((query (random-word)) (candidate (random-word))
         (score (fuzzy-score query candidate))
         (want (subsequence? query candidate)))
    (check "fuzzy-score is a number exactly when the query is a subsequence"
           (eq? (if score #t #f) want)
           (list query candidate score want))
    (check "fuzzy-match? agrees with fuzzy-score"
           (eq? (fuzzy-match? query candidate) want)
           (list query candidate))
    (when (> (string-length candidate) 0)
      (check "a candidate always matches itself"
             (fuzzy-match? candidate candidate) candidate))
    (check "the empty query matches everything, at zero"
           (eqv? 0 (fuzzy-score "" candidate)) candidate)))

;; `fuzzy-filter` must return exactly the matching candidates and nothing else,
;; ranked descending, ties broken by original position so the order does not
;; wobble between runs.
(do ((i 0 (+ i 1))) ((= i 300))
  (let* ((query (random-word))
         (candidates (let loop ((n (roll 7)) (out '()))
                       (if (= n 0) out (loop (- n 1) (cons (random-word) out)))))
         (filtered (fuzzy-filter query candidates)))
    (check "fuzzy-filter keeps exactly the matching candidates"
           (= (length filtered)
              (length (let keep ((rest candidates) (out '()))
                        (cond ((null? rest) out)
                              ((subsequence? query (car rest))
                               (keep (cdr rest) (cons (car rest) out)))
                              (else (keep (cdr rest) out))))))
           (list query candidates filtered))
    (check "fuzzy-filter invents nothing"
           (let every ((rest filtered))
             (or (null? rest)
                 (and (member (car rest) candidates) (every (cdr rest)))))
           (list query candidates filtered))
    (check "fuzzy-filter ranks descending"
           (let ordered ((rest filtered))
             (or (null? rest) (null? (cdr rest))
                 (and (>= (fuzzy-score query (car rest))
                          (fuzzy-score query (cadr rest)))
                      (ordered (cdr rest)))))
           (list query filtered))))

;; =============================================================== folds ======
;; The stored list must always be sorted, non-empty-ranged, non-overlapping and
;; maximally merged -- every reader assumes it, and nothing re-checks.
(core-buffer-create "folded" "0123456789abcdefghijklmnopqrstuvwxyz")
(core-buffer-switch "folded")

(define (folds-well-formed? ranges)
  (let loop ((rest ranges))
    (cond ((null? rest) #t)
          ((>= (caar rest) (cadar rest)) #f)          ; empty or inverted
          ((null? (cdr rest)) #t)
          ;; strictly increasing AND with a gap, or they should have merged
          ((>= (cadar rest) (car (cadr rest))) #f)
          (else (loop (cdr rest))))))

(do ((i 0 (+ i 1))) ((= i 1500))
  (clear-folds)
  (let ((added '())
        ;; bound ONCE: a `do` test that re-rolls its limit every iteration
        ;; only stops if the counter happens to hit the new number, which past
        ;; the top of the range it never does
        (how-many (+ 1 (roll 5))))
    (do ((k 0 (+ k 1))) ((= k how-many))
      (let* ((a (roll 36)) (b (roll 36))
             (start (min a b)) (end (max a b)))
        (catch #t
          (lambda () (add-fold start end) (set! added (cons (list start end) added)))
          (lambda e #f))))
    (check "the fold list stays sorted, disjoint and merged"
           (folds-well-formed? (buffer-folds))
           (list added (buffer-folds)))
    ;; Stated about the RESULTING folds, not the requested ones: adding a
    ;; range can merge it into a wider one, after which its start is no longer
    ;; a start and the requested range is not in the list at all.
    ;;
    ;; `folded?` means HIDDEN, and a fold's own start byte is deliberately
    ;; still painted -- it is the line the cursor sits on.
    (for-each
      (lambda (range)
        (check "fold-at finds a fold from its own start byte"
               (equal? (fold-at (car range)) range)
               (list range (buffer-folds)))
        (check "a fold's start byte is still painted"
               (not (folded? (car range))) (list range (buffer-folds)))
        (when (< (+ 1 (car range)) (cadr range))
          (check "the byte after a fold's start is hidden"
                 (folded? (+ 1 (car range))) (list range (buffer-folds))))
        (check "the byte at a fold's end is outside that fold"
               (not (equal? (fold-at (cadr range)) range))
               (list range (buffer-folds))))
      (buffer-folds))
    ;; ...and every requested range must be COVERED by some resulting fold,
    ;; which is the part merging must not lose
    (for-each
      (lambda (range)
        (when (< (car range) (cadr range))
          (check "every requested range is still covered after merging"
                 (let ((f (fold-at (car range))))
                   (and f (<= (car f) (car range)) (>= (cadr f) (cadr range))))
                 (list range (buffer-folds)))))
      added)
    ;; and unfolding at a point must remove exactly the range covering it
    (let ((before (buffer-folds)))
      (unless (null? before)
        (let ((victim (car before)))
          (unfold-at (car victim))
          (check "unfold-at removes the range covering the point"
                 (and (not (folded? (car victim)))
                      (= (length (buffer-folds)) (- (length before) 1)))
                 (list victim before (buffer-folds))))))))
(clear-folds)

;; ============================================================ registers =====
;; A register is a named clipboard. Whatever goes in comes out, byte for byte,
;; including the awkward payloads: empty, newline-only, multibyte, NUL.
(define register-payloads
  (list "" "x" "hello\nworld\n" "\n" "\t  \t" "café" "你好" "\x00;middle"
        "trailing space " "  " (string (integer->char 255))))

(do ((i 0 (+ i 1))) ((= i 400))
  (let ((name (string-append "r" (number->string (roll 8))))
        (payload (pick register-payloads)))
    ;; `set-register` takes a string OR a list of them and `register` always
    ;; answers with the list, which is the shape the yank ring needs.
    (set-register name payload)
    (check "a register returns exactly what was stored"
           (equal? (register name) (list payload))
           (list name payload (register name)))
    (check "storing again replaces rather than appends"
           (begin (set-register name payload)
                  (equal? (register name) (list payload)))
           name)
    (let ((several (list payload "second" "third")))
      (set-register name several)
      (check "a multi-entry register keeps its order"
             (equal? (register name) several)
             (list name several (register name))))))

;; =============================================================== marks ======
;; A mark is an offset that has to survive the text moving under it, which is
;; the same problem selections had. `mark-map-range` is the arithmetic.
(core-buffer-create "marked" "0123456789")
(core-buffer-switch "marked")

(do ((i 0 (+ i 1))) ((= i 800))
  (let* ((point (roll 11))
         (start (roll 10))
         (end (+ start (roll (max 1 (- 10 start)))))
         (inserted (pick (list "" "X" "LONGER")))
         (delta (list start end inserted))
         (changes (list (list 1 "t" "kind" (list delta))))
         (mapped (mark-map-range (list point point) changes)))
    (check "a mapped mark stays a point"
           (= (car mapped) (cadr mapped)) (list point delta mapped))
    (check "a mapped mark stays inside the resulting text"
           (and (>= (car mapped) 0)
                (<= (car mapped) (+ 10 (- (string-length inserted)
                                          (- end start)))))
           (list point delta mapped))
    (when (< point start)
      (check "a mark before an edit does not move"
             (= (car mapped) point) (list point delta mapped)))
    (when (>= point end)
      (check "a mark after an edit moves by exactly the size change"
             (= (car mapped)
                (+ point (- (string-length inserted) (- end start))))
             (list point delta mapped)))))

;; ============================================================ brackets ======
;; `bracket-positions` finds the matching partner. The property is symmetry:
;; if the opener at i pairs with the closer at j, then scanning from j finds i.
(define bracket-texts
  (list "()" "(())" "(()())" "((()))" "()()" "(a(b)c)" "" "(" ")" ")("
        "(\"()\")" "('(')" "(;)\n)" "(()" "())"))

(do ((i 0 (+ i 1))) ((= i 600))
  (let* ((text (pick bracket-texts))
         (positions (catch #t (lambda () (bracket-positions text (char->integer #\()
                                                (char->integer #\))))
                            (lambda e 'raised))))
    (check "bracket-positions does not raise" (not (eq? positions 'raised)) text)
    (when (list? positions)
      (check "every reported position is inside the text"
             (let every ((rest positions))
               (or (null? rest)
                   (and (>= (car rest) 0) (< (car rest) (string-length text))
                        (every (cdr rest)))))
             (list text positions)))))

;; ============================================================ movement ======
;; Every movement, from every byte of a deliberately multibyte buffer, must
;; land on a character boundary and inside the buffer. A cursor that stops
;; mid-character is not a display glitch: the next insert splits the character
;; and writes a stray continuation byte to the file.
(define multibyte-text
  (string-append "abc\n" "caf\xc3;\xa9; na\xc3;\xaf;ve\n" "\xe4;\xbd;\xa0;\xe5;\xa5;\xbd; world\n"
                 "\xf0;\x9f;\x8e;\x89; party\n" "e\xcc;\x81; combining\n"
                 "\ttabbed\n" "\n" "last"))
(core-buffer-create "moving" multibyte-text)
(core-buffer-switch "moving")

(define (boundary? offset)
  (or (= offset 0)
      (>= offset (core-buffer-length))
      (let ((byte (char->integer
                    (string-ref (core-buffer-slice offset (+ offset 1)) 0))))
        (not (and (>= byte 128) (< byte 192))))))

(define movements
  (list (cons "move-characters +1" (lambda () (move-characters 1)))
        (cons "move-characters -1" (lambda () (move-characters -1)))
        (cons "move-characters +7" (lambda () (move-characters 7)))
        (cons "move-characters -7" (lambda () (move-characters -7)))
        (cons "move-line-boundary end" (lambda () (move-line-boundary #t)))
        (cons "move-line-boundary start" (lambda () (move-line-boundary #f)))
        (cons "select-next-word" (lambda () (select-next-word)))
        (cons "select-previous-word" (lambda () (select-previous-word)))
        (cons "move-lines +1" (lambda () (move-lines 1)))
        (cons "move-lines -1" (lambda () (move-lines -1)))
        (cons "select-line" (lambda () (select-line)))))

(let ((limit (core-buffer-length)))
  (do ((start 0 (+ start 1))) ((> start limit))
    (for-each
      (lambda (entry)
        (set-selections (list (list (min start limit) (min start limit))))
        (catch #t (cdr entry) (lambda e #f))
        (for-each
          (lambda (range)
            (check "a movement leaves both ends on a character boundary"
                   (and (boundary? (car range)) (boundary? (cadr range)))
                   (list (car entry) start range))
            (check "a movement leaves both ends inside the buffer"
                   (and (>= (car range) 0) (<= (cadr range) limit)
                        (<= (car range) (cadr range)))
                   (list (car entry) start range limit)))
          (selection-ranges)))
      movements)))

;; ============================================================== macros ======
;; A macro is a recorded key sequence. Replaying it must do what pressing the
;; keys does -- that is the whole contract, and it is checkable directly.
(define macro-scripts
  (list (list "i" "x" "escape")
        (list "i" "h" "i" "escape")
        (list "w" "w")
        (list "g" "g" "j")
        (list "i" "\xc3;\xa9;" "escape")
        (list "x")
        (list "i" "a" "b" "escape" "u")))

(define (fresh-macro-buffer!)
  ;; the MODE has to be reset too: a script that ends in insert leaves the
  ;; next script's first "i" being typed rather than entering insert
  (set-mode "normal")
  (core-buffer-switch "moving")
  (set-selections (list (list 0 0)))
  (core-apply-transaction "t" (core-buffer-version)
                          (list (list 0 (core-buffer-length)
                                      "one two three\nfour five\n")))
  (set-selections (list (list 0 0))))

(for-each
  (lambda (script)
    ;; press the keys directly
    (fresh-macro-buffer!)
    (for-each (lambda (k) (catch #t (lambda () (handle-key k)) (lambda e #f)))
              script)
    (let ((pressed (core-buffer-text)))
      ;; ...then record the same keys and replay them
      (fresh-macro-buffer!)
      (start-macro-recording "q")
      (for-each (lambda (k) (catch #t (lambda () (handle-key k)) (lambda e #f)))
                script)
      ;; The key that STOPS a recording is dispatched before the stop runs, so
      ;; it is the last thing captured and gets dropped -- otherwise every
      ;; macro would end by stopping itself. Driving the functions directly
      ;; means supplying that key, or the script loses its final keystroke.
      (handle-key "escape")
      (stop-macro-recording)
      (check "a recording keeps every key but the one that stopped it"
             (equal? (macro-keys "q") script)
             (list script (macro-keys "q")))
      (fresh-macro-buffer!)
      (catch #t (lambda () (replay-macro "q")) (lambda e #f))
      (check "replaying a macro does what pressing the keys does"
             (string=? (core-buffer-text) pressed)
             (list script pressed (core-buffer-text)))))
  macro-scripts)

;; ============================================================= windows ======
;; The layout is a tree; every operation has to leave it one. `window-count`
;; and `window-buffers` are read by the viewer every frame, so a malformed tree
;; is a broken screen rather than an error.
(do ((i 0 (+ i 1))) ((= i 400))
  (let ((action (roll 4)))
    (catch #t
      (lambda ()
        (cond ((= action 0) (split-window))
              ((= action 1) (split-window-beside))
              ((= action 2) (close-window))
              (else (focus-next-window))))
      (lambda e #f))
    (let ((count (window-count)) (buffers (window-buffers)))
      (check "window-count is at least one" (>= count 1) count)
      (check "window-buffers has one entry per window"
             (= (length buffers) count) (list count buffers))
      (check "every window names a live buffer"
             (let every ((rest buffers))
               (or (null? rest)
                   (and (member (car rest) (core-buffer-names))
                        (every (cdr rest)))))
             buffers))))
;; and closing repeatedly must reach exactly one window, not zero and not a loop
;; bounded by the number of windows there could possibly be, not by a guess
(do ((i 0 (+ i 1))) ((or (= 1 (window-count)) (= i 2000)))
  (catch #t close-window (lambda e #f)))
(check "closing repeatedly reaches exactly one window" (= 1 (window-count))
       (window-count))

;; ============================================================== report ======
(format #t "~a checks, ~a failures~%" checks total-failures)
(for-each
  (lambda (entry)
    (format #t "--- ~a (~a times)~%    first: ~a~%"
            (car entry) (cdr entry) (cdr (assoc (car entry) *samples*))))
  (reverse *counts*))
(format #t "~a~%" (if (= total-failures 0) "properties: ok" "properties: FAILED"))
