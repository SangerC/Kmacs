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

;; utf-16 code units spanned by the text bytes [start, end)
(define (lsp--utf16-span text start end)
  (let loop ((i start) (units 0))
    (if (>= i end)
        units
        (let ((len (lsp--utf8-length (char->integer (string-ref text i)))))
          (loop (+ i len) (+ units (if (= len 4) 2 1)))))))

;; byte offset of the start of the line starting at `start` after advancing
;; `units` utf-16 units, clamped to `limit`
(define (lsp--utf16-advance text start units limit)
  (let loop ((i start) (seen 0))
    (if (or (>= seen units) (>= i limit))
        i
        (let ((len (lsp--utf8-length (char->integer (string-ref text i)))))
          (loop (+ i len) (+ seen (if (= len 4) 2 1)))))))

;; byte offset of the start of 0-based line n; text length if n is past the end
(define (lsp--line-start text n)
  (let ((length (string-length text)))
    (let loop ((i 0) (line 0))
      (cond ((= line n) i)
            ((>= i length) length)
            ((char=? (string-ref text i) #\newline) (loop (+ i 1) (+ line 1)))
            (else (loop (+ i 1) line))))))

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

;; byte offset -> LSP (line character) under the given encoding
(define (lsp-position-of-byte text offset encoding)
  (let ((target (min offset (string-length text))))
    (let loop ((i 0) (line 0) (line-start 0))
      (if (>= i target)
          (list line (lsp--column text line-start target encoding))
          (if (char=? (string-ref text i) #\newline)
              (loop (+ i 1) (+ line 1) (+ i 1))
              (loop (+ i 1) line line-start))))))

;; LSP (line character) -> byte offset under the given encoding, clamped to the
;; end of the addressed line
(define (lsp-byte-of-position text line character encoding)
  (let* ((start (lsp--line-start text line))
         (end (lsp--line-end text start)))
    (if (string=? encoding "utf-16")
        (lsp--utf16-advance text start character end)
        (min (+ start character) end))))
