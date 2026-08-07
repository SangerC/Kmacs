;;; A JSON reader and writer, kept in Scheme so the native boundary learns
;;; nothing about the wire format (see lsp-plan.md). Data convention, preserved
;;; from Phase 1's LSP client: a JSON object is an alist of ("key" . value), a
;;; JSON array is a vector, null is the symbol 'null, booleans are #t/#f,
;;; strings are strings, numbers are numbers. s7 strings are byte-indexed, so
;;; multibyte UTF-8 passes through verbatim and \uXXXX escapes are decoded to
;;; UTF-8 bytes (surrogate pairs combined).

(define (json--join strings separator)
  (if (null? strings) ""
      (let loop ((acc (car strings)) (rest (cdr strings)))
        (if (null? rest) acc
            (loop (string-append acc separator (car rest)) (cdr rest))))))

;; codepoint -> list of UTF-8 byte values
(define (json--utf8-bytes cp)
  (cond ((< cp #x80) (list cp))
        ((< cp #x800)
         (list (+ #xC0 (quotient cp #x40))
               (+ #x80 (modulo cp #x40))))
        ((< cp #x10000)
         (list (+ #xE0 (quotient cp #x1000))
               (+ #x80 (modulo (quotient cp #x40) #x40))
               (+ #x80 (modulo cp #x40))))
        (else
         (list (+ #xF0 (quotient cp #x40000))
               (+ #x80 (modulo (quotient cp #x1000) #x40))
               (+ #x80 (modulo (quotient cp #x40) #x40))
               (+ #x80 (modulo cp #x40))))))

;; ---- reader ---------------------------------------------------------------
(define (json-parse text)
  (let ((n (string-length text))
        (pos 0))
    (define (skip-ws)
      (let loop ()
        (when (< pos n)
          (let ((c (string-ref text pos)))
            (when (or (char=? c #\space) (char=? c #\tab)
                      (char=? c #\newline) (char=? c #\return))
              (set! pos (+ pos 1))
              (loop))))))
    (define (at ch) (and (< pos n) (char=? (string-ref text pos) ch)))
    (define (expect ch)
      (if (at ch) (set! pos (+ pos 1))
          (error 'json-parse (string-append "expected " (string ch)))))
    (define (literal? word)
      (let ((len (string-length word)))
        (and (<= (+ pos len) n)
             (string=? (substring text pos (+ pos len)) word)
             (begin (set! pos (+ pos len)) #t))))
    (define (read-hex4)
      (when (> (+ pos 4) n) (error 'json-parse "truncated \\u escape"))
      (let ((value (string->number (substring text pos (+ pos 4)) 16)))
        (unless value (error 'json-parse "bad \\u escape"))
        (set! pos (+ pos 4))
        value))
    (define (jstring)
      (set! pos (+ pos 1))                  ; opening quote
      (let loop ((out '()))
        (when (>= pos n) (error 'json-parse "unterminated string"))
        (let ((c (string-ref text pos)))
          (cond
            ((char=? c #\") (set! pos (+ pos 1)) (list->string (reverse out)))
            ((char=? c #\\)
             (set! pos (+ pos 1))
             (when (>= pos n) (error 'json-parse "bad escape"))
             (let ((e (string-ref text pos)))
               (set! pos (+ pos 1))
               (cond
                 ((char=? e #\") (loop (cons #\" out)))
                 ((char=? e #\\) (loop (cons #\\ out)))
                 ((char=? e #\/) (loop (cons #\/ out)))
                 ((char=? e #\b) (loop (cons (integer->char 8) out)))
                 ((char=? e #\f) (loop (cons (integer->char 12) out)))
                 ((char=? e #\n) (loop (cons #\newline out)))
                 ((char=? e #\r) (loop (cons #\return out)))
                 ((char=? e #\t) (loop (cons #\tab out)))
                 ;; A surrogate is half of a character and is never one on its
                 ;; own. Requiring a following `\u` was not enough: whatever
                 ;; came next was fed to the pairing arithmetic unchecked, so
                 ;; "\ud800A" produced U+2441 and ate the A, and a LOW
                 ;; surrogate arriving first was not examined at all -- it was
                 ;; encoded as three bytes of invalid UTF-8 and written into
                 ;; the buffer. Both were silent, and both are the mojibake
                 ;; class: text that is wrong and looks like text.
                 ((char=? e #\u)
                  (let* ((hi (read-hex4))
                         (cp (cond
                               ((and (>= hi #xDC00) (<= hi #xDFFF))
                                (error 'json-parse
                                       "a low surrogate cannot begin a pair"))
                               ((and (>= hi #xD800) (<= hi #xDBFF))
                                (unless (and (< (+ pos 1) n)
                                             (char=? (string-ref text pos) #\\)
                                             (char=? (string-ref text (+ pos 1)) #\u))
                                  (error 'json-parse "unpaired surrogate"))
                                (set! pos (+ pos 2))
                                (let ((lo (read-hex4)))
                                  (unless (and (>= lo #xDC00) (<= lo #xDFFF))
                                    (error 'json-parse
                                           "high surrogate not followed by a low one"))
                                  (+ #x10000 (* (- hi #xD800) #x400)
                                     (- lo #xDC00))))
                               (else hi))))
                    (loop (append (reverse (map integer->char (json--utf8-bytes cp)))
                                  out))))
                 (else (error 'json-parse "bad escape")))))
            (else (set! pos (+ pos 1)) (loop (cons c out)))))))
    (define (number)
      (let ((start pos))
        (when (at #\-) (set! pos (+ pos 1)))
        (let loop ()
          (when (< pos n)
            (let ((c (string-ref text pos)))
              (when (or (char-numeric? c) (char=? c #\.) (char=? c #\e)
                        (char=? c #\E) (char=? c #\+) (char=? c #\-))
                (set! pos (+ pos 1))
                (loop)))))
        (let ((value (string->number (substring text start pos))))
          (cond ((not value) (error 'json-parse "bad number"))
                ;; JSON has no syntax for infinity, so a literal that overflows
                ;; to one is not a number this document can contain. Letting it
                ;; through is worse than refusing it: `1e400` read back out as
                ;; `+inf.0`, which is a scheme number and not a JSON one, so a
                ;; server sending one oversized value made the editor write a
                ;; frame no parser could read.
                ((or (nan? value) (infinite? value))
                 (error 'json-parse "number out of range"))
                (else value)))))
    (define (array)
      (set! pos (+ pos 1))                  ; [
      (skip-ws)
      (if (at #\]) (begin (set! pos (+ pos 1)) #())
          (let loop ((items '()))
            (let ((v (value)))
              (skip-ws)
              (cond ((at #\,) (set! pos (+ pos 1)) (loop (cons v items)))
                    ((at #\]) (set! pos (+ pos 1)) (list->vector (reverse (cons v items))))
                    (else (error 'json-parse "expected , or ]")))))))
    (define (object)
      (set! pos (+ pos 1))                  ; {
      (skip-ws)
      (if (at #\}) (begin (set! pos (+ pos 1)) '())
          (let loop ((pairs '()))
            (skip-ws)
            (unless (at #\") (error 'json-parse "expected string key"))
            (let ((key (jstring)))
              (skip-ws)
              (expect #\:)
              (let ((v (value)))
                (skip-ws)
                (cond ((at #\,) (set! pos (+ pos 1)) (loop (cons (cons key v) pairs)))
                      ((at #\}) (set! pos (+ pos 1)) (reverse (cons (cons key v) pairs)))
                      (else (error 'json-parse "expected , or }"))))))))
    (define (value)
      (skip-ws)
      (when (>= pos n) (error 'json-parse "unexpected end of input"))
      (let ((c (string-ref text pos)))
        (cond ((char=? c #\{) (object))
              ((char=? c #\[) (array))
              ((char=? c #\") (jstring))
              ((literal? "true") #t)
              ((literal? "false") #f)
              ((literal? "null") 'null)
              ((or (char=? c #\-) (char-numeric? c)) (number))
              (else (error 'json-parse "unexpected character")))))
    (let ((result (value)))
      (skip-ws)
      (if (= pos n) result (error 'json-parse "trailing data after value")))))

;; ---- writer ---------------------------------------------------------------
(define (json--quote text)
  (string-append "\"" (json-escape text) "\""))

;; `number->string` writes every number scheme has, and JSON has four of them.
;; The rest come out as text that looks like a number and is not one -- `1/3`,
;; `+inf.0`, `0.0+1.0i` -- which does not fail here, it fails in whatever reads
;; the frame, as a parse error with no indication of where it came from.
(define (json--number value)
  (cond ((not (real? value))
         (error 'json-serialize "JSON has no syntax for a complex number"))
        ((and (rational? value) (not (integer? value)))
         (error 'json-serialize "JSON has no syntax for an exact ratio"))
        ((or (nan? value) (infinite? value))
         (error 'json-serialize "JSON has no syntax for infinity or NaN"))
        (else (number->string value))))

(define (json-serialize value)
  (cond ((eq? value 'null) "null")
        ((eq? value #t) "true")
        ((eq? value #f) "false")
        ((string? value) (json--quote value))
        ((number? value) (json--number value))
        ((vector? value)
         (string-append "["
           (json--join (map json-serialize (vector->list value)) ",") "]"))
        ((null? value) "{}")                ; empty object; empty array is #()
        ((pair? value)
         (string-append "{"
           (json--join
             (map (lambda (entry)
                    (unless (and (pair? entry) (string? (car entry)))
                      (error 'json-serialize "object entries must be (string . value)"))
                    (string-append (json--quote (car entry)) ":"
                                   (json-serialize (cdr entry))))
                  value)
             ",")
           "}"))
        (else (error 'json-serialize "cannot serialize value"))))
