;;; LSP positions are (line, character), 0-based, with `character` counted in
;;; either utf-8 code units (bytes) or utf-16 code units per the negotiated
;;; positionEncoding. Phase-2 coordinates are flat byte offsets. These pure
;;; functions translate between the two over any text string, so they serve the
;;; live buffer and workspace-edit target files alike. s7 strings are
;;; byte-indexed, so a UTF-8 lead byte's high bits give the sequence length, and
;;; a 4-byte sequence is exactly the astral case — two utf-16 units — so no full
;;; codepoint decode is needed.

;; number of bytes in the UTF-8 sequence introduced by lead byte b
(define (lsp--utf8-length b)
  (cond ((< b #x80) 1)
        ((< b #xE0) 2)
        ((< b #xF0) 3)
        (else 4)))

;; Start of the character containing `offset`. A continuation byte is 10xxxxxx
;; and can never begin a sequence, so landing on one IS the test; a sequence is
;; at most 4 bytes, so the walk is bounded and a run longer than that means the
;; text is not UTF-8 and there is no better answer than the offset itself.
(define (lsp--character-start text offset)
  (let ((length (string-length text)))
    (let loop ((i (max 0 (min offset length))) (steps 0))
      (cond ((or (<= i 0) (>= i length) (>= steps 3)) i)
            ((let ((b (char->integer (string-ref text i))))
               (and (>= b #x80) (< b #xC0)))
             (loop (- i 1) (+ steps 1)))
            (else i)))))

;; utf-16 code units spanned by the text bytes [start, end)
(define (lsp--utf16-span text start end)
  (let loop ((i start) (units 0))
    (if (>= i end)
        units
        (let ((len (lsp--utf8-length (char->integer (string-ref text i)))))
          (loop (+ i len) (+ units (if (= len 4) 2 1)))))))

;; byte offset reached by advancing `units` utf-16 units from `start`, clamped
;; to `limit`. A `units` landing inside a surrogate pair stops BEFORE the
;; character rather than after it, so it snaps the same direction everything
;; else does.
(define (lsp--utf16-advance text start units limit)
  (let loop ((i start) (seen 0))
    (if (>= i limit)
        limit
        (let* ((len (lsp--utf8-length (char->integer (string-ref text i))))
               (next (+ seen (if (= len 4) 2 1))))
          (if (> next units) i (loop (+ i len) next))))))

;; --- where the lines begin ---------------------------------------------------
;; Both directions need this, and both used to rediscover it by scanning from
;; byte zero on every call. That is O(file) per conversion, and
;; `lsp-forward-diagnostic` -- which the view calls once a frame while the
;; buffer is ahead of the server, i.e. the whole time you are typing -- does
;; two conversions per diagnostic. On a 200 KB file with 150 diagnostics it
;; cost 1.2 SECONDS a frame. Not slow: hung.
;;
;; So the line starts are computed once per text and cached, keyed on the
;; string's identity: these are snapshots, `core-buffer-text` and
;; `string-append` hand back a fresh object per distinct value, and nothing
;; mutates one after passing it here. TWO entries, because
;; `lsp-forward-diagnostic` alternates between the pre-edit text and the
;; current one on every iteration -- a single entry would miss every time. The
;; cost is that two texts stay reachable until displaced, which is the same
;; order as the per-URI snapshot the sync path already retains.
;;
;; Keying on identity silently adds a precondition -- "and do not mutate it" --
;; that is invisible at the call site. Nothing in the image mutates a string,
;; and `string-set!` is granted to no capability profile, so it holds today;
;; the LENGTH is stored beside the index anyway, because a precondition nobody
;; can see is one a later change breaks without noticing. That catches every
;; mutation that inserts or deletes, which is every one a text buffer makes.
;; An in-place overwrite of the same length would still slip past, and no code
;; here does that.
;; entries are (text length . index)
(define *lsp--line-cache* '())

(define (lsp--scan-lines text)
  (if (defined? 'core-line-starts)
      (core-line-starts text)
      (lsp--scan-lines-in-scheme text)))

(define (lsp--scan-lines-in-scheme text)
  (let ((length (string-length text)))
    (let loop ((i 0) (starts '(0)) (count 1))
      (cond ((>= i length)
             (let ((index (make-vector count)))
               (let fill ((rest starts) (k (- count 1)))
                 (if (null? rest)
                     index
                     (begin (vector-set! index k (car rest))
                            (fill (cdr rest) (- k 1)))))))
            ((char=? (string-ref text i) #\newline)
             (loop (+ i 1) (cons (+ i 1) starts) (+ count 1)))
            (else (loop (+ i 1) starts count))))))

(define (lsp--line-index text)
  (let* ((hit (assq text *lsp--line-cache*))
         (fresh (and hit (= (cadr hit) (string-length text)))))
    (if fresh
        (begin
          (unless (eq? hit (car *lsp--line-cache*))
            (set! *lsp--line-cache* (cons hit (list (car *lsp--line-cache*)))))
          (cddr hit))
        (let ((index (lsp--scan-lines text))
              (stale (and hit (car *lsp--line-cache*))))
          (set! *lsp--line-cache*
                (cons (cons text (cons (string-length text) index))
                      (if (and (pair? *lsp--line-cache*)
                               (not (eq? (car *lsp--line-cache*) hit)))
                          (list (car *lsp--line-cache*))
                          '())))
          index))))

;; 0-based line containing `offset`, by binary search over the index
(define (lsp--line-of text offset)
  (let ((index (lsp--line-index text)))
    (let loop ((low 0) (high (- (vector-length index) 1)))
      (if (>= low high)
          low
          (let ((mid (quotient (+ low high 1) 2)))
            (if (<= (vector-ref index mid) offset)
                (loop mid high)
                (loop low (- mid 1))))))))

;; byte offset of the start of 0-based line n; text length if n is past the end
(define (lsp--line-start text n)
  (let ((index (lsp--line-index text)))
    (cond ((< n 0) 0)
          ((< n (vector-length index)) (vector-ref index n))
          (else (string-length text)))))

;; byte offset of the end of the line beginning at `start` (next newline or end)
(define (lsp--line-end text start)
  (let ((length (string-length text)))
    (let loop ((i start))
      (cond ((>= i length) length)
            ((char=? (string-ref text i) #\newline) i)
            (else (loop (+ i 1)))))))

(define (lsp--column text line-start offset encoding)
  (if (string=? encoding "utf-16")
      (lsp--utf16-span text line-start offset)
      (- offset line-start)))

;; byte offset -> LSP (line character) under the given encoding. An offset in
;; the middle of a character is not a position any encoding can name, so it
;; snaps to the character's start -- without that the two encodings disagree
;; about where the same offset is: utf-8 would report the byte delta (still
;; mid-character) while utf-16 rounded up past the whole character.
(define (lsp-position-of-byte text offset encoding)
  (let* ((target (lsp--character-start text offset))
         (line (lsp--line-of text target)))
    (list line
          (lsp--column text (vector-ref (lsp--line-index text) line)
                       target encoding))))

;; LSP (line character) -> byte offset under the given encoding, clamped to the
;; end of the addressed line and snapped to a character boundary. The snap is
;; not paranoia about our own arithmetic: under utf-8 the `character` is a byte
;; count chosen by the server, and a server that counts codepoints or that
;; simply has a bug hands back an offset inside a character -- which is then
;; edited, and writes a stray continuation byte to the file.
(define (lsp-byte-of-position text line character encoding)
  (let* ((start (lsp--line-start text line))
         (end (lsp--line-end text start)))
    (lsp--character-start
      text
      (if (string=? encoding "utf-16")
          (lsp--utf16-advance text start character end)
          (min (+ start (max 0 character)) end)))))
