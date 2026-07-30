;;; Renaming across conventions: snake_case, camelCase, kebab-case, PascalCase.
;;;
;;; Every selection converts independently, so a multicursor rename across a
;;; file is one keystroke and one undo. The pivot is a WORD LIST: each style
;;; parses into words and each renders from them, so adding a style is one
;;; renderer rather than a conversion for every existing pair.

(define (case--upper? code) (and (>= code 65) (<= code 90)))
(define (case--lower? code) (and (>= code 97) (<= code 122)))
(define (case--separator? code) (or (= code 95) (= code 45) (= code 32)))

;; A capital begins a new word when the character BEFORE it is not a capital,
;; or when it is but the character AFTER is lowercase. That second clause is
;; what splits HTTPServer into http + server rather than h/t/t/p/server: inside
;; a run of capitals you are still in one word until the run ends in a name.
;;
;; The comparison has to be against the SOURCE characters. Comparing against
;; the accumulated word instead sees only downcased text, so every capital
;; looks like it follows a lowercase and every acronym shatters.
(define (case--split text)
  (let ((limit (string-length text)))
    (let loop ((at 0) (current "") (words '()))
      (if (>= at limit)
          (reverse (if (string=? current "") words (cons current words)))
          (let* ((character (string-ref text at))
                 (code (char->integer character))
                 (previous (and (> at 0) (char->integer (string-ref text (- at 1)))))
                 (next (and (< (+ at 1) limit)
                            (char->integer (string-ref text (+ at 1))))))
            (cond
              ((case--separator? code)
               (loop (+ at 1) "" (if (string=? current "") words (cons current words))))
              ((and (case--upper? code)
                    (not (string=? current ""))
                    (or (not (case--upper? previous))
                        (and next (case--lower? next))))
               (loop (+ at 1) (string (char-downcase character)) (cons current words)))
              (else
               (loop (+ at 1)
                     (string-append current (string (char-downcase character)))
                     words))))))))

(define (case--capitalise word)
  (if (string=? word "")
      word
      (string-append (string (char-upcase (string-ref word 0))) (substring word 1))))

(define (case--snake words) (join words "_"))
(define (case--kebab words) (join words "-"))

(define (case--camel words)
  (if (null? words)
      ""
      (apply string-append (car words) (map case--capitalise (cdr words)))))

(define (case--pascal words)
  (apply string-append (map case--capitalise words)))

;; Named rather than passed as procedures: calling a procedure held in a
;; variable from a hot loop trips the s7 optimizer bug documented in
;; movement.scm, and naming the style keeps the call site monomorphic.
(define (case--render style words)
  (cond ((eq? style 'snake) (case--snake words))
        ((eq? style 'kebab) (case--kebab words))
        ((eq? style 'camel) (case--camel words))
        ((eq? style 'pascal) (case--pascal words))
        (else (error 'unknown-case-style "no such case style"))))

(define (convert-case style)
  (let ((texts (selected-texts)))
    (replace-selections
      (map (lambda (text) (case--render style (case--split text))) texts))
    (length texts)))

(define (to-snake-case) (convert-case 'snake))
(define (to-kebab-case) (convert-case 'kebab))
(define (to-camel-case) (convert-case 'camel))
(define (to-pascal-case) (convert-case 'pascal))

(define-command "to-snake-case" (lambda () (to-snake-case)) "Convert selections to snake_case.")
(define-command "to-kebab-case" (lambda () (to-kebab-case)) "Convert selections to kebab-case.")
(define-command "to-camel-case" (lambda () (to-camel-case)) "Convert selections to camelCase.")
(define-command "to-pascal-case" (lambda () (to-pascal-case)) "Convert selections to PascalCase.")

;; under the case leader already used by upcase/downcase
(map-key "extension-leader" "_" "to-snake-case")
(map-key "extension-leader" "-" "to-kebab-case")
(map-key "extension-leader" "c" "to-camel-case")
(map-key "extension-leader" "C" "to-pascal-case")
