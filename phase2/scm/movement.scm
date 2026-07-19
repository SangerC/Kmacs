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
  (let ((extend? (and (not (null? rest)) (car rest))))
    (set-raw-selections
      (map (lambda (selection)
             (let ((next (line-boundary (cadr selection) end?)))
               (if extend? (list (car selection) next) (list next next))))
           *selections*))))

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
  (set-raw-selections
    (map (lambda (selection) (next-word-range (cadr selection))) *selections*)))
