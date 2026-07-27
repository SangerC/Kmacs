;;; Character, line, and word movement policy. The native storage layer only
;;; decodes UTF-8 into (codepoint start-byte end-byte) records; Scheme owns all
;;; decisions about what those characters mean to the editor.

(define (buffer-codepoints) (core-buffer-codepoints))

(define (byte-offset->character-index offset)
  (let ((characters (buffer-codepoints))
        (buffer-length (core-byte-length (core-buffer-text))))
    (let loop ((remaining characters) (index 0))
      (cond ((and (null? remaining) (= offset buffer-length)) index)
            ((null? remaining)
             (error 'invalid-coordinate "byte offset is not a character boundary"))
            ((= offset (cadar remaining)) index)
            ((< offset (cadar remaining))
             (error 'invalid-coordinate "byte offset is not a character boundary"))
            (else (loop (cdr remaining) (+ index 1)))))))

(define (character-index->byte-offset index)
  (let ((characters (buffer-codepoints)))
    (if (= index (length characters))
        (core-byte-length (core-buffer-text))
        (cadr (list-ref characters index)))))

(define (clamp value minimum maximum)
  (max minimum (min maximum value)))

(define (move-byte-offset offset character-delta)
  (let* ((characters (buffer-codepoints))
         (index (byte-offset->character-index offset))
         (next (clamp (+ index character-delta) 0 (length characters))))
    (character-index->byte-offset next)))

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

(define (line-boundary offset end?)
  (let* ((characters (buffer-codepoints))
         (cursor (byte-offset->character-index offset)))
    (if end?
        (let loop ((index cursor))
          (if (or (= index (length characters))
                  (= (car (list-ref characters index)) 10))
              (character-index->byte-offset index)
              (loop (+ index 1))))
        (let loop ((index cursor))
          (if (or (= index 0)
                  (= (car (list-ref characters (- index 1))) 10))
              (character-index->byte-offset index)
              (loop (- index 1)))))))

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

;; column of `offset` within its line, counted in characters (not bytes) so a
;; multibyte line behaves like the character grid the user sees
(define (column-of offset)
  (- (byte-offset->character-index offset)
     (byte-offset->character-index (line-boundary offset #f))))

(define (previous-line-start start)
  (and (> start 0) (line-boundary (- start 1) #f)))

(define (next-line-start start)
  (let ((end (line-boundary start #t)))
    (and (< end (core-byte-length (core-buffer-text))) (+ end 1))))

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
         (target (advance-line-start (line-boundary cursor #f) count))
         (width (- (byte-offset->character-index (line-boundary target #t))
                   (byte-offset->character-index target)))
         (next (character-index->byte-offset
                 (+ (byte-offset->character-index target) (min column width)))))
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
  (let ((start (line-boundary (core-byte-length (core-buffer-text)) #f)))
    (set-selections (list (list start start)))))

;; select the whole line under each cursor, including its newline when present,
;; so the ordinary operators act on complete lines
(define (select-line)
  (clear-goal-column)
  (set-selections
    (map (lambda (selection)
           (let* ((cursor (cadr selection))
                  (start (line-boundary cursor #f))
                  (end (line-boundary cursor #t))
                  (limit (core-byte-length (core-buffer-text))))
             (list start (if (< end limit) (+ end 1) end))))
         *selections*)))

(define (ascii-between? codepoint low high)
  (and (>= codepoint low) (<= codepoint high)))

(define (word-codepoint? codepoint)
  (or (ascii-between? codepoint 48 57)
      (ascii-between? codepoint 65 90)
      (ascii-between? codepoint 97 122)
      (= codepoint 95)
      (>= codepoint 128)))

(define (next-word-range offset)
  (let* ((characters (buffer-codepoints))
         (count (length characters))
         (cursor (byte-offset->character-index offset)))
    (let skip ((index cursor))
      (cond ((= index count)
             (let ((end (character-index->byte-offset index))) (list end end)))
            ((word-codepoint? (car (list-ref characters index)))
             (let scan ((end (+ index 1)))
               (if (and (< end count)
                        (word-codepoint? (car (list-ref characters end))))
                   (scan (+ end 1))
                   (list (character-index->byte-offset index)
                         (character-index->byte-offset end)))))
            (else (skip (+ index 1)))))))

(define (select-next-word)
  (clear-goal-column)
  (set-raw-selections
    (map (lambda (selection) (next-word-range (cadr selection))) *selections*)))

;; the word ending at or before `offset`, scanning backwards; the counterpart
;; of next-word-range, so `b` selects a word the same way `w` does
(define (previous-word-range offset)
  (let* ((characters (buffer-codepoints))
         (cursor (byte-offset->character-index offset)))
    (let skip ((index (- cursor 1)))
      (cond ((< index 0) (list 0 0))
            ((word-codepoint? (car (list-ref characters index)))
             (let scan ((start index))
               (if (and (> start 0)
                        (word-codepoint? (car (list-ref characters (- start 1)))))
                   (scan (- start 1))
                   (list (character-index->byte-offset start)
                         (character-index->byte-offset (+ index 1))))))
            (else (skip (- index 1)))))))

(define (select-previous-word)
  (clear-goal-column)
  (set-raw-selections
    (map (lambda (selection) (previous-word-range (car (selection-range selection))))
         *selections*)))
