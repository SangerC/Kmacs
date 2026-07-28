;;; Small text operators over the selections.
;;;
;;; Each is a transformation of the selected text: read the selections, compute
;;; one replacement per selection, commit once. That shape means every one of
;;; them is multicursor-aware without trying to be, and each is a single
;;; transaction undone by one `u`.
;;;
;;; Case conversion is ASCII-only and deliberately so. s7 strings are byte
;;; strings, and case-folding non-ASCII correctly needs Unicode tables that do
;;; not belong in an editor's text operators; a byte-wise "uppercase" of UTF-8
;;; would corrupt multibyte characters, so bytes above 127 are left untouched.

(define (ascii-upper c)
  (if (and (char>=? c #\a) (char<=? c #\z))
      (integer->char (- (char->integer c) 32))
      c))

(define (ascii-lower c)
  (if (and (char>=? c #\A) (char<=? c #\Z))
      (integer->char (+ (char->integer c) 32))
      c))

(define (ascii-swap c)
  (cond ((and (char>=? c #\a) (char<=? c #\z)) (ascii-upper c))
        ((and (char>=? c #\A) (char<=? c #\Z)) (ascii-lower c))
        (else c)))

;; map a per-character function over each selection, in one transaction
(define (map-selection-characters transform)
  (let ((texts (selected-texts)))
    (if (null? texts)
        0
        (begin
          (replace-selections
            (map (lambda (text) (list->string (map transform (string->list text))))
                 texts))
          (length texts)))))

(define (upcase-selections) (map-selection-characters ascii-upper))
(define (downcase-selections) (map-selection-characters ascii-lower))
(define (swap-case-selections) (map-selection-characters ascii-swap))

;; --- surrounding ------------------------------------------------------------
;; the closing partner for an opening delimiter; anything else pairs with itself
(define *surround-pairs*
  (list (cons "(" ")") (cons "[" "]") (cons "{" "}") (cons "<" ">")))

(define (closing-delimiter opening)
  (let ((entry (assoc opening *surround-pairs*)))
    (if entry (cdr entry) opening)))

(define (surround-selections opening)
  (unless (and (string? opening) (> (string-length opening) 0))
    (error 'wrong-type-arg "a surround needs an opening delimiter"))
  (let ((texts (selected-texts))
        (closing (closing-delimiter opening)))
    (if (null? texts)
        0
        (begin
          (replace-selections
            (map (lambda (text) (string-append opening text closing)) texts))
          (length texts)))))

;; Remove one delimiter from each end, but only when both are actually there —
;; otherwise this would eat unrelated characters.
(define (unsurround-selections)
  (let ((texts (selected-texts)))
    (if (null? texts)
        0
        (let ((stripped
                (map (lambda (text)
                       (let ((limit (string-length text)))
                         (if (< limit 2)
                             text
                             (let* ((opening (substring text 0 1))
                                    (closing (substring text (- limit 1) limit)))
                               (if (string=? closing (closing-delimiter opening))
                                   (substring text 1 (- limit 1))
                                   text)))))
                     texts)))
          (replace-selections stripped)
          (length stripped)))))

;; --- whitespace -------------------------------------------------------------
(define (trailing-whitespace-ranges)
  (let* ((text (core-buffer-text))
         (limit (string-length text)))
    (let loop ((at 0) (line-start 0) (out '()))
      (cond
        ((> at limit) (reverse out))
        ((or (= at limit) (char=? (string-ref text at) #\newline))
         (let trim ((end at))
           (if (and (> end line-start)
                    (member (string (string-ref text (- end 1))) '(" " "\t")))
               (trim (- end 1))
               (loop (+ at 1) (+ at 1)
                     (if (< end at) (cons (list end at) out) out)))))
        (else (loop (+ at 1) line-start out))))))

;; Strip trailing spaces and tabs from every line, as one transaction. Nothing
;; is committed when there is nothing to strip, so saving a clean file does not
;; manufacture a version.
(define (trim-trailing-whitespace)
  (let ((ranges (trailing-whitespace-ranges)))
    (if (null? ranges)
        0
        (let ((count (length ranges)))
          (set-raw-selections ranges)
          (replace-selections "")
          (set-selections (list (list 0 0)))
          count))))

(define-command "upcase" (lambda () (upcase-selections)) "Upper-case the selections.")
(define-command "downcase" (lambda () (downcase-selections)) "Lower-case the selections.")
(define-command "swap-case" (lambda () (swap-case-selections)) "Swap the case of the selections.")
(define-command "trim-trailing-whitespace" (lambda () (trim-trailing-whitespace))
  "Remove trailing spaces and tabs from every line.")
(define-command "unsurround" (lambda () (unsurround-selections))
  "Remove one matching delimiter from each end of the selections.")

(define-command "surround-prompt"
  (lambda ()
    (open-prompt "surround"
      (lambda (opening)
        (unless (string=? opening "") (surround-selections opening)))))
  "Prompt for a delimiter and wrap the selections in it.")

(map-key "normal" "~" "swap-case")
(map-key "extension-leader" "u" "upcase")
(map-key "extension-leader" "l" "downcase")
(map-key "extension-leader" "s" "surround-prompt")
(map-key "extension-leader" "S" "unsurround")
(map-key "extension-leader" "w" "trim-trailing-whitespace")
