;;; Character, line, and word movement policy.
;;;
;;; Everything here works on SMALL SLICES around the cursor rather than on a
;;; decode of the whole buffer. That is not a micro-optimisation: the earlier
;;; version asked the core for every character in the buffer -- three times per
;;; keystroke, plus list-ref walks over the result -- so one arrow key cost
;;; 340ms on a 100 KB file and 1.3s on a 450 KB one, on the single-threaded
;;; session loop that every client and agent shares.
;;;
;;; None of that needed native code, which is why none was added. UTF-8 is
;;; self-synchronizing: a continuation byte is 10xxxxxx and can never be
;;; mistaken for the start of a character, so the boundary either side of any
;;; offset is at most three bytes away and `core-buffer-slice` is enough to
;;; find it. Character motion is therefore O(1), and line motion costs the
;;; length of the line rather than the length of the buffer.
;;;
;;; Byte offsets, not character indices, are the currency here. Selections are
;;; byte ranges, so converting to character indices and back was pure overhead
;;; on top of being slow; the only place characters are genuinely the unit is
;;; the goal column, which has to count what the user sees.

;; how much to read at a time when scanning for something that may be far away
(define *movement-chunk* 512)

(define (buffer-limit) (core-buffer-length))

(define (byte-value text index) (char->integer (string-ref text index)))

;; 10xxxxxx: a byte in the middle of a character, never the start of one
(define (continuation-byte? value) (and (>= value 128) (< value 192)))

(define (clamp value minimum maximum)
  (max minimum (min maximum value)))

;; --- character boundaries ---------------------------------------------------
;; A character is at most four bytes, so both directions read a fixed window.

(define (forward-character offset limit)
  (if (>= offset limit)
      limit
      (let* ((end (min limit (+ offset 4)))
             (text (core-buffer-slice offset end))
             (span (- end offset)))
        (let loop ((at 1))
          (if (or (>= at span) (not (continuation-byte? (byte-value text at))))
              (+ offset at)
              (loop (+ at 1)))))))

(define (backward-character offset)
  (if (<= offset 0)
      0
      (let* ((start (max 0 (- offset 4)))
             (text (core-buffer-slice start offset))
             (span (- offset start)))
        (let loop ((at (- span 1)))
          (if (or (= at 0) (not (continuation-byte? (byte-value text at))))
              (+ start at)
              (loop (- at 1)))))))

(define (move-byte-offset offset character-delta)
  (let ((limit (buffer-limit)))
    (cond ((> character-delta 0)
           (let loop ((at (clamp offset 0 limit)) (n character-delta))
             (if (or (= n 0) (>= at limit)) at
                 (loop (forward-character at limit) (- n 1)))))
          ((< character-delta 0)
           (let loop ((at (clamp offset 0 limit)) (n (- character-delta)))
             (if (or (= n 0) (<= at 0)) at
                 (loop (backward-character at) (- n 1)))))
          (else (clamp offset 0 limit)))))

;; --- byte scanning ----------------------------------------------------------
;; Scans that may run a long way read the buffer a chunk at a time, so a scan
;; costs the distance travelled rather than the size of the buffer.
;;
;; What is scanned FOR is named by a symbol rather than passed as a predicate,
;; which looks like a step backwards and is not. Calling a procedure held in a
;; parameter from inside these loops trips a bug in the s7 optimizer: the call
;; site is specialised for the first procedure it sees, and a later call with a
;; different one jumps through a null pointer and takes the whole session down
;; with it. Naming the test keeps every call site monomorphic. Any change here
;; that reintroduces a procedure argument needs to scan for two different
;; things in one expression to see the crash -- one alone is always fine.

(define (byte-wanted? kind value)
  (cond ((eq? kind 'newline) (= value 10))
        ((eq? kind 'word) (word-byte? value))
        ((eq? kind 'not-word) (not (word-byte? value)))
        (else (error 'unknown-scan "no such byte class"))))

;; First position at or after `offset` whose byte is `kind`, else limit.
(define (scan-forward offset limit kind)
  (let loop ((at offset))
    (if (>= at limit)
        limit
        (let* ((end (min limit (+ at *movement-chunk*)))
               (text (core-buffer-slice at end))
               (span (- end at)))
          (let inner ((i 0))
            (cond ((>= i span) (loop end))
                  ((byte-wanted? kind (byte-value text i)) (+ at i))
                  (else (inner (+ i 1)))))))))

;; Position just after the last byte before `offset` that is `kind`, else 0.
(define (scan-backward offset kind)
  (let loop ((at offset))
    (if (<= at 0)
        0
        (let* ((start (max 0 (- at *movement-chunk*)))
               (text (core-buffer-slice start at))
               (span (- at start)))
          (let inner ((i (- span 1)))
            (cond ((< i 0) (loop start))
                  ((byte-wanted? kind (byte-value text i)) (+ start i 1))
                  (else (inner (- i 1)))))))))

;; --- lines ------------------------------------------------------------------

(define (line-start offset)
  (scan-backward offset 'newline))

(define (line-end offset)
  (scan-forward offset (buffer-limit) 'newline))

(define (line-boundary offset end?)
  (if end? (line-end offset) (line-start offset)))

(define (move-selection-characters selection count extend?)
  (let* ((anchor (car selection))
         (cursor (cadr selection))
         (next (move-byte-offset cursor count)))
    (if extend? (list anchor next) (list next next))))

(define (move-characters count . rest)
  (clear-goal-column)
  (let ((extend? (and (not (null? rest)) (car rest))))
    (set-raw-selections
      (map (lambda (selection)
             (move-selection-characters selection count extend?))
           *selections*))))

(define (move-line-boundary end? . rest)
  (clear-goal-column)
  (let ((extend? (and (not (null? rest)) (car rest))))
    (set-raw-selections
      (map (lambda (selection)
             (let ((next (line-boundary (cadr selection) end?)))
               (if extend? (list (car selection) next) (list next next))))
           *selections*))))

;; --- vertical movement ------------------------------------------------------
;; Moving down through a short line and back up must return to the column you
;; started in, so a "goal column" is remembered per identity rather than
;; recomputed from the (clamped) cursor each time. Any non-vertical motion
;; clears it, which is why the other movement entry points call
;; clear-goal-column. The goal applies to a single cursor; with several
;; selections each uses its own column, since one remembered column cannot
;; describe them all.

(define *goal-columns* '())             ; client name -> column in characters

(define (movement-owner) (or (core-current-client) "batch"))
(define (goal-column) (get-entry (movement-owner) *goal-columns*))
(define (set-goal-column value)
  (set! *goal-columns* (put-entry (movement-owner) value *goal-columns*)))
(define (clear-goal-column)
  (set! *goal-columns* (remove-key (movement-owner) *goal-columns*)))

;; characters, not bytes: a multibyte line has to behave like the character
;; grid the user sees, so continuation bytes are not counted
(define (character-span start end)
  (if (>= start end)
      0
      (let ((text (core-buffer-slice start end)))
        (let loop ((at 0) (count 0))
          (if (>= at (string-length text))
              count
              (loop (+ at 1)
                    (if (continuation-byte? (byte-value text at))
                        count
                        (+ count 1))))))))

(define (column-of offset)
  (character-span (line-start offset) offset))

;; byte offset of the `column`-th character of the line starting at `start`,
;; stopping at the line's end. One slice, then a walk within it.
(define (column-offset start column)
  (let* ((end (line-end start))
         (text (core-buffer-slice start end))
         (span (string-length text)))
    (let loop ((at 0) (seen 0))
      (if (or (>= at span) (>= seen column))
          (+ start at)
          (let step ((next (+ at 1)))
            (if (and (< next span) (continuation-byte? (byte-value text next)))
                (step (+ next 1))
                (loop next (+ seen 1))))))))

(define (previous-line-start start)
  (and (> start 0) (line-start (- start 1))))

(define (next-line-start start)
  (let ((end (line-end start)))
    (and (< end (buffer-limit)) (+ end 1))))

;; the start of the line `count` lines away, stopping at the first/last line
(define (advance-line-start start count)
  (cond ((= count 0) start)
        ((> count 0)
         (let ((next (next-line-start start)))
           (if next (advance-line-start next (- count 1)) start)))
        (else
         (let ((previous (previous-line-start start)))
           (if previous (advance-line-start previous (+ count 1)) start)))))

(define (move-selection-lines selection count extend? goal)
  (let* ((cursor (cadr selection))
         (column (or goal (column-of cursor)))
         (target (advance-line-start (line-start cursor) count))
         (next (column-offset target column)))
    (if extend? (list (car selection) next) (list next next))))

(define (move-lines count . rest)
  (let* ((extend? (and (not (null? rest)) (car rest)))
         (single? (= (length *selections*) 1))
         (goal (and single?
                    (or (goal-column) (column-of (cadr (car *selections*)))))))
    (if single?
        (set-goal-column goal)
        (clear-goal-column))
    (set-raw-selections
      (map (lambda (selection)
             (move-selection-lines selection count extend? goal))
           *selections*))))

(define (goto-first-line)
  (clear-goal-column)
  (set-selections (list (list 0 0))))

;; the start of the final line; with a trailing newline that is the empty line
;; after it, which is where a user expects to land
(define (goto-last-line)
  (clear-goal-column)
  (let ((start (line-start (buffer-limit))))
    (set-selections (list (list start start)))))

;; select the whole line under each cursor, including its newline when present,
;; so the ordinary operators act on complete lines
(define (select-line)
  (clear-goal-column)
  (let ((limit (buffer-limit)))
    (set-selections
      (map (lambda (selection)
             (let* ((cursor (cadr selection))
                    (start (line-start cursor))
                    (end (line-end cursor)))
               (list start (if (< end limit) (+ end 1) end))))
           *selections*))))

;; --- words ------------------------------------------------------------------
;; Word membership is decided per BYTE rather than per character, which is
;; exact rather than an approximation: every byte of a multibyte character is
;; >= 128, and every byte >= 128 already counted as part of a word. So word
;; motion needs no decoding at all.

(define (ascii-between? value low high)
  (and (>= value low) (<= value high)))

(define (word-byte? value)
  (or (ascii-between? value 48 57)
      (ascii-between? value 65 90)
      (ascii-between? value 97 122)
      (= value 95)
      (>= value 128)))

(define (next-word-range offset)
  (let* ((limit (buffer-limit))
         (start (scan-forward (clamp offset 0 limit) limit 'word)))
    (if (>= start limit)
        (list limit limit)
        (list start (scan-forward start limit 'not-word)))))

(define (select-next-word)
  (clear-goal-column)
  (set-raw-selections
    (map (lambda (selection) (next-word-range (cadr selection))) *selections*)))

;; the word ending at or before `offset`, scanning backwards; the counterpart
;; of next-word-range, so `b` selects a word the same way `w` does
(define (previous-word-range offset)
  (let ((end (scan-backward (clamp offset 0 (buffer-limit)) 'word)))
    (if (= end 0)
        (list 0 0)
        (list (scan-backward end 'not-word) end))))

(define (select-previous-word)
  (clear-goal-column)
  (set-raw-selections
    (map (lambda (selection) (previous-word-range (car (selection-range selection))))
         *selections*)))
