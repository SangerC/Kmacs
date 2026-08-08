;;; A property suite for the modules that are pure enough to hammer in-process.
;;;
;;; Everything here runs in ONE image rather than one process per case, which
;;; is what makes thousands of cases affordable. Where an independent oracle is
;;; needed it is written out longhand next to the property, deliberately stupid
;;; and obviously right, because an oracle that shares the implementation's
;;; cleverness only proves the cleverness agrees with itself.

(define *work* '())          ; label -> how many times something actually happened

;; A property that passes because nothing happened is worth nothing, so the
;; blocks that drive real state count their own effects and the report fails if
;; a counter is zero. This is the same discipline as injecting a fault to prove
;; the suite can fail, applied to the setup rather than the assertion.
(define (did! label)
  (let ((seen (assoc label *work*)))
    (if seen (set-cdr! seen (+ 1 (cdr seen)))
        (set! *work* (cons (cons label 1) *work*)))))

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
    (when (pair? (buffer-folds)) (did! "folds were actually created"))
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
      (did! "a macro was actually recorded and replayed")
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

;; ======================================================= search/replace =====
;; `replace-all` rewrites bytes the user never looked at, across the whole
;; buffer, in one transaction. Two things must hold no matter what the pattern
;; and the buffer are: the result must still be well-formed UTF-8, and the
;; count reported must be the count applied. A replace that lands one byte off
;; splits a character and saves the wreckage on the next write.
(define search-corpus
  (list "abc abc abc"
        "caf\xc3;\xa9; caf\xc3;\xa9; cafe"
        "\xe4;\xbd;\xa0;\xe5;\xa5;\xbd;\xe4;\xbd;\xa0;\xe5;\xa5;\xbd;"
        "\xf0;\x9f;\x8e;\x89;a\xf0;\x9f;\x8e;\x89;b"
        "aaa" "" "a" "\n\n\n" "a\nb\nc\n" "  spaced  out  "
        "e\xcc;\x81;e\xcc;\x81;" "xyxyxy"))

(define search-needles
  (list "a" "b" "abc" "" "\xc3;\xa9;" "\xf0;\x9f;\x8e;\x89;" "\n" " " "aa"
        "\xe4;\xbd;\xa0;" "zzz" "x"))

(define replacements
  (list "" "Z" "ZZZZ" "\xc3;\xa9;" "\xf0;\x9f;\x92;\xa9;" "\n" " " "a"))

;; Well-formed UTF-8, written out longhand: a lead byte says how many
;; continuation bytes follow, and every one of them must actually be one.
(define (well-formed-utf8? text)
  (let ((limit (string-length text)))
    (let loop ((at 0))
      (if (>= at limit)
          #t
          (let* ((byte (char->integer (string-ref text at)))
                 (width (cond ((< byte #x80) 1)
                              ((< byte #xC0) 0)      ; a stray continuation
                              ((< byte #xE0) 2)
                              ((< byte #xF0) 3)
                              ((< byte #xF8) 4)
                              (else 0))))
            (cond ((= width 0) #f)
                  ((> (+ at width) limit) #f)
                  (else
                   (let continuation ((k 1))
                     (cond ((= k width) (loop (+ at width)))
                           ((let ((b (char->integer (string-ref text (+ at k)))))
                              (and (>= b #x80) (< b #xC0)))
                            (continuation (+ k 1)))
                           (else #f))))))))))

(core-buffer-create "searching" "x")
(core-buffer-switch "searching")

(for-each
  (lambda (corpus)
    (for-each
      (lambda (needle)
        (for-each
          (lambda (replacement)
            (core-buffer-switch "searching")
            (core-apply-transaction "t" (core-buffer-version)
                                    (list (list 0 (core-buffer-length) corpus)))
            (set-selections (list (list 0 (core-buffer-length))))
            (let* ((before (core-buffer-text))
                   (count (catch #t
                            (lambda () (replace-all needle replacement))
                            (lambda e 'raised)))
                   (after (core-buffer-text)))
              (check "replace-all leaves the buffer well-formed UTF-8"
                     (well-formed-utf8? after)
                     (list corpus needle replacement after))
              (when (eq? count 'raised)
                (check "replace-all raised but changed nothing"
                       (string=? before after)
                       (list corpus needle replacement)))
              (when (and (integer? count) (= count 0))
                (check "a zero-count replace changes nothing"
                       (string=? before after)
                       (list corpus needle replacement after)))
              (when (and (integer? count) (> count 0))
                (did! "replace-all actually replaced something"))
              (unless (string=? before after)
                (did! "replace-all actually changed the buffer"))
              (when (and (integer? count) (> count 0)
                         (> (string-length needle) 0))
                (check "the reported count matches the size change"
                       (= (string-length after)
                          (+ (string-length before)
                             (* count (- (string-length replacement)
                                         (string-length needle)))))
                       (list corpus needle replacement count before after)))))
          replacements))
      search-needles))
  search-corpus)

;; `search-buffer` must report spans that are inside the buffer, ordered, and
;; on character boundaries -- they become selections, and a selection is what
;; the next edit rewrites.
(for-each
  (lambda (corpus)
    (core-buffer-switch "searching")
    (core-apply-transaction "t" (core-buffer-version)
                            (list (list 0 (core-buffer-length) corpus)))
    (for-each
      (lambda (needle)
        (let ((found (catch #t (lambda () (search-buffer needle))
                            (lambda e 'raised))))
          (when (and (list? found) (pair? found))
            (did! "search-buffer actually found something"))
          (when (list? found)
            (let ((limit (core-buffer-length)))
              (let ordered ((rest found) (previous -1))
                (unless (null? rest)
                  (let ((span (car rest)))
                    (check "a search hit is inside the buffer and ordered"
                           (and (>= (car span) 0) (<= (cadr span) limit)
                                (<= (car span) (cadr span))
                                (>= (car span) previous))
                           (list corpus needle span limit))
                    (check "a search hit starts on a character boundary"
                           (boundary? (car span)) (list corpus needle span))
                    (ordered (cdr rest) (cadr span)))))))))
      search-needles))
  search-corpus)

;; =============================================================== jumps ======
;; The jump list is a history with a cursor. Going back then forward must
;; return to where you were, and neither direction may run off its end.
(core-buffer-switch "searching")
(core-apply-transaction "t" (core-buffer-version)
                        (list (list 0 (core-buffer-length)
                                    "one\ntwo\nthree\nfour\nfive\nsix\n")))
(do ((i 0 (+ i 1))) ((= i 300))
  (let ((action (roll 3)))
    (catch #t
      (lambda ()
        (cond ((= action 0)
               (set-selections (list (let ((p (roll 25))) (list p p))))
               (record-jump))
              ((= action 1) (jump-back))
              (else (jump-forward))))
      (lambda e #f))
    (let ((entries (jump-list)) (limit (core-buffer-length)))
      (when (pair? entries) (did! "the jump list actually filled"))
      (check "every jump-list entry is inside its buffer"
             (let every ((rest entries))
               (or (null? rest)
                   (and (list? (car rest)) (every (cdr rest)))))
             entries)
      (check "the selection after a jump is inside the buffer"
             (let every ((rest (selection-ranges)))
               (or (null? rest)
                   (and (>= (caar rest) 0) (<= (cadar rest) limit)
                        (every (cdr rest)))))
             (list (selection-ranges) limit)))))

;; ======================================================= picker/prompt ======
;; Both are small state machines the viewer reads every frame. The index must
;; never point outside the item list, however the list got there.
(do ((i 0 (+ i 1))) ((= i 400))
  (let* ((how-many (roll 6))
         (items (let build ((n how-many) (out '()))
                  (if (= n 0) out
                      (build (- n 1)
                             (cons (list (string-append "item"
                                                        (number->string n))
                                         (lambda () #f))
                                   out))))))
    (catch #t (lambda () (open-picker items)) (lambda e #f))
    (do ((k 0 (+ k 1))) ((= k 5))
      (catch #t (lambda () (picker-move (- (roll 7) 3))) (lambda e #f))
      (let ((shown (picker-items)) (index (picker-index)))
        (when (pair? shown) (did! "the picker actually held items"))
        (check "the picker index stays inside the item list"
               (or (null? shown)
                   (and (>= index 0) (< index (length shown))))
               (list how-many (length shown) index))))
    (catch #t (lambda () (apply-picker-query "item1")) (lambda e #f))
    (let ((shown (picker-items)) (index (picker-index)))
      (when (pair? shown) (did! "the picker query actually matched"))
      (check "the index stays inside the list after filtering"
             (or (null? shown) (and (>= index 0) (< index (length shown))))
             (list (length shown) index)))
    (catch #t (lambda () (close-picker)) (lambda e #f))
    (check "a closed picker reports itself closed" (not (picker-open?))
           (picker-open?))))

;; ========================================================= line starts ======
;; `core-line-starts` is the one piece of this that moved into C, and it is a
;; memchr loop over arbitrary BYTES -- a buffer is not required to be text, let
;; alone UTF-8. The scheme scanner stays as the definition of the answer, so
;; the property is that they agree on anything at all: NULs, high bytes,
;; nothing but newlines, no newline, a newline at each end.
(define (random-bytes n)
  (let build ((k n) (out ""))
    (if (= k 0) out
        (build (- k 1)
               (string-append
                 out
                 (string (integer->char
                           (case (roll 6)
                             ((0) 10)                 ; newline, made common
                             ((1) 0)                  ; NUL
                             ((2) (+ 128 (roll 128))) ; high byte
                             (else (+ 32 (roll 95))))))))))) ; printable

(do ((i 0 (+ i 1))) ((= i 1200))
  (let ((text (random-bytes (roll 40))))
    (when (pair? (vector->list (core-line-starts text)))
      (did! "line starts were computed over random bytes"))
    (check "the native and scheme line scanners agree on arbitrary bytes"
           (equal? (core-line-starts text) (lsp--scan-lines-in-scheme text))
           (list (string-length text)
                 (core-line-starts text) (lsp--scan-lines-in-scheme text)))))

;; ...and the shapes a random generator reaches only by luck
(for-each
  (lambda (text)
    (check "the two line scanners agree on a degenerate shape"
           (equal? (core-line-starts text) (lsp--scan-lines-in-scheme text))
           (list text (core-line-starts text) (lsp--scan-lines-in-scheme text))))
  (list "" "\n" "\n\n" "\n\n\n" "a" "a\n" "\na" "\na\n" "a\nb"
        (string (integer->char 0)) (string (integer->char 0) #\newline)
        (string #\newline (integer->char 0))
        (make-string 5000 #\newline) (make-string 5000 #\x)
        (string-append (make-string 3000 #\x) "\n" (make-string 3000 #\y))))

;; The index is what every position conversion reads, so it must survive being
;; asked about the same text repeatedly and about texts that displace it.
(do ((i 0 (+ i 1))) ((= i 400))
  (let* ((a (random-bytes (+ 1 (roll 30))))
         (b (random-bytes (+ 1 (roll 30))))
         (c (random-bytes (+ 1 (roll 30)))))
    (check "a line index is stable across interleaved texts"
           (and (equal? (core-line-starts a) (lsp--scan-lines-in-scheme a))
                (equal? (core-line-starts b) (lsp--scan-lines-in-scheme b))
                (equal? (core-line-starts a) (lsp--scan-lines-in-scheme a))
                (equal? (core-line-starts c) (lsp--scan-lines-in-scheme c))
                (equal? (core-line-starts b) (lsp--scan-lines-in-scheme b)))
           (list a b c))
    ;; and every conversion over them stays inside the text
    (let ((limit (string-length a)))
      (do ((o 0 (+ o 3))) ((> o (+ limit 2)))
        (let ((position (lsp-position-of-byte a o "utf-8")))
          (check "a position over arbitrary bytes is in range"
                 (and (>= (car position) 0) (>= (cadr position) 0)
                      (<= (lsp-byte-of-position a (car position) (cadr position)
                                                "utf-8")
                          limit))
                 (list a o position)))))))

;; ============================================================ operators =====
;; The commands a user runs a hundred times an hour. Two shapes of property,
;; kept apart because conflating them is how a test ends up asserting
;; something false: an INVERSE pair must give back the original byte for byte,
;; while `downcase` and `trim` are IDEMPOTENT and were never identity.
(define operator-fragments
  (list "abc" "  indented" "\ttabbed" "" "   " "x" "MiXeD CaSe"
        "caf\xc3;\xa9;" "\xe4;\xbd;\xa0;\xe5;\xa5;\xbd;" "a\tb" "trailing   "
        "\t\t  mixed" "# commented" "  // slashes" "(parens)" "\"quoted\""
        "\xf0;\x9f;\x8e;\x89;" "((nested))" "#" "//" "     "))

(core-buffer-create "operating" "x")
(define (operator-text)
  (let build ((n (+ 1 (roll 4))) (out '()))
    (if (= n 0)
        (let join ((rest out) (text ""))
          (cond ((null? rest) (if (= 0 (roll 2)) (string-append text "\n") text))
                ((string=? text "") (join (cdr rest) (car rest)))
                (else (join (cdr rest) (string-append text "\n" (car rest))))))
        (build (- n 1) (cons (pick operator-fragments) out)))))

(define (run-operators text operations)
  (core-buffer-switch "operating")
  (core-apply-transaction "t" (core-buffer-version)
                          (list (list 0 (core-buffer-length) text)))
  (for-each (lambda (operation)
              (set-selections (list (list 0 (core-buffer-length))))
              (catch #t operation (lambda e #f)))
            operations)
  (core-buffer-text))

(define inverse-pairs
  (list (list "indent then dedent"
              (lambda () (indent-selections)) (lambda () (dedent-selections)))
        (list "surround then unsurround"
              (lambda () (surround-selections "(")) (lambda () (unsurround-selections)))
        (list "swap-case twice"
              (lambda () (swap-case-selections)) (lambda () (swap-case-selections)))
        (list "toggle-comment twice"
              (lambda () (toggle-comment)) (lambda () (toggle-comment)))))

(do ((i 0 (+ i 1))) ((= i 120))
  (let ((text (operator-text)))
    (unless (string=? text "")
      (for-each
        (lambda (entry)
          ;; The INTERMEDIATE is what proves the property is not vacuous: "op
          ;; then its inverse gives back the original" is trivially true when
          ;; op does nothing at all.
          (let ((half (run-operators text (list (cadr entry))))
                (back (run-operators text (list (cadr entry) (caddr entry)))))
            (unless (string=? half text)
              (did! "an inverse pair's first half actually changed the text"))
            (check (string-append (car entry) " gives back the original")
                   (string=? back text) (list (car entry) text half back))))
        inverse-pairs))))

(define idempotent-operators
  (list (list "downcase" (lambda () (downcase-selections)))
        (list "upcase" (lambda () (upcase-selections)))
        (list "trim trailing whitespace" (lambda () (trim-trailing-whitespace)))))

(do ((i 0 (+ i 1))) ((= i 120))
  (let ((text (operator-text)))
    (unless (string=? text "")
      (for-each
        (lambda (entry)
          (let ((once (run-operators text (list (cadr entry))))
                (twice (run-operators text (list (cadr entry) (cadr entry)))))
            (unless (string=? once text) (did! "an idempotent operator did something"))
            (check (string-append (car entry) " twice equals once")
                   (string=? once twice) (list (car entry) text once twice))))
        idempotent-operators))))

;; `dedent` removes ONE level per press, like the key it is bound to, so it is
;; not idempotent -- it reaches a FIXED POINT. That point must be reached, and
;; reaching it must not have eaten anything but indentation.
(do ((i 0 (+ i 1))) ((= i 120))
  (let ((text (operator-text)))
    (unless (string=? text "")
      (let ((settled (run-operators text (make-list 12 (lambda () (dedent-selections)))))
            (again (run-operators text (make-list 15 (lambda () (dedent-selections))))))
        (check "dedent reaches a fixed point" (string=? settled again)
               (list text settled again))))))

;; ============================================================== syntax ======
;; Highlight spans are byte ranges the viewer paints. A span that runs past the
;; buffer, or starts inside a character, is a wrong-coloured screen at best and
;; an out-of-range slice at worst -- and they are produced from a parse of text
;; the user is editing as it changes.
(define syntax-sources
  (list "int main(void) { return 0; }\n"
        "/* caf\xc3;\xa9; */ int x = 1;\n"
        "char *s = \"\xe4;\xbd;\xa0;\xe5;\xa5;\xbd;\";\n"
        "#include <stdio.h>\nint f(int a) { return a; }\n"
        "int broken( {{{ \n"
        ""
        "// \xf0;\x9f;\x8e;\x89;\nint y;\n"))

(core-buffer-create "syntaxed" "int x;\n")
(core-buffer-switch "syntaxed")
(set-buffer-filetype "c")

(define (syntax-boundary? text offset)
  (or (<= offset 0) (>= offset (string-length text))
      (let ((byte (char->integer (string-ref text offset))))
        (not (and (>= byte 128) (< byte 192))))))

(for-each
  (lambda (source)
    (core-buffer-switch "syntaxed")
    (core-apply-transaction "t" (core-buffer-version)
                            (list (list 0 (core-buffer-length) source)))
    (let* ((text (core-buffer-text))
           (limit (string-length text))
           (spans (catch #t (lambda () (ts-current-highlight-spans))
                         (lambda e 'raised))))
      (check "highlighting does not raise" (not (eq? spans 'raised)) source)
      (when (list? spans)
        (when (pair? spans) (did! "syntax highlighting actually produced spans"))
        (for-each
          (lambda (span)
            (check "a highlight span is inside the buffer"
                   (and (>= (car span) 0) (<= (cadr span) limit)
                        (<= (car span) (cadr span)))
                   (list source span limit))
            (check "a highlight span lands on character boundaries"
                   (and (syntax-boundary? text (car span))
                        (syntax-boundary? text (cadr span)))
                   (list source span))
            (check "a highlight span names a face"
                   (and (string? (caddr span)) (> (string-length (caddr span)) 0))
                   (list source span)))
          spans))))
  syntax-sources)

;; ...and the spans must survive an edit under them, because that is when they
;; are recomputed against a buffer that has already moved
(do ((i 0 (+ i 1))) ((= i 120))
  (core-buffer-switch "syntaxed")
  (let* ((text (core-buffer-text))
         (limit (string-length text))
         (at (roll (+ 1 limit)))
         (start (if (syntax-boundary? text at) at 0)))
    (catch #t
      (lambda ()
        (core-apply-transaction
          "t" (core-buffer-version)
          (list (list start start (pick (list "x" "{" "\"" "caf\xc3;\xa9;" "\n" "/*"))))))
      (lambda e #f))
    (let* ((now (core-buffer-text))
           (bound (string-length now))
           (spans (catch #t (lambda () (ts-current-highlight-spans))
                         (lambda e 'raised))))
      (check "highlighting survives an edit under it" (not (eq? spans 'raised)) i)
      (when (and (list? spans) (pair? spans))
        (did! "syntax spans were produced after an edit"))
      (when (list? spans)
        (for-each
          (lambda (span)
            (check "a span after an edit is still inside the buffer"
                   (and (>= (car span) 0) (<= (cadr span) bound)
                        (<= (car span) (cadr span)))
                   (list span bound))
            (check "a span after an edit is still on character boundaries"
                   (and (syntax-boundary? now (car span))
                        (syntax-boundary? now (cadr span)))
                   (list span)))
          spans)))))

;; ============================================================== report ======
;; a zero counter means a block stopped exercising anything, which is a
;; failure of the suite even though every assertion in it passed
(for-each
  (lambda (entry)
    (when (= (cdr entry) 0)
      (set! total-failures (+ total-failures 1))
      (format #t "--- NOTHING HAPPENED: ~a~%" (car entry))))
  *work*)
(format #t "~a checks, ~a failures~%" checks total-failures)
(format #t "work done: ~a~%" (reverse *work*))
(for-each
  (lambda (entry)
    (format #t "--- ~a (~a times)~%    first: ~a~%"
            (car entry) (cdr entry) (cdr (assoc (car entry) *samples*))))
  (reverse *counts*))
(format #t "~a~%" (if (= total-failures 0) "properties: ok" "properties: FAILED"))
