;;; Cleanups that run as the file is written.
;;;
;;; These hang off `buffer-saving`, which fires BEFORE the write, so what the
;;; handler changes is what lands on disk. The `buffer-saved` hook cannot do
;;; this: by the time it runs the file is already written, and a handler would
;;; have to save a second time.
;;;
;;; Everything here is opt-in per behaviour rather than one blunt switch,
;;; because reformatting someone's file on save is the kind of help that is
;;; unwelcome until asked for.

(define-option "trim-on-save" #t boolean?)
(define-option "format-on-save" #f boolean?)

;; Filetypes to leave alone. Trailing whitespace is significant in Markdown
;; (two spaces is a hard line break) and in diffs, so trimming them silently
;; corrupts the document.
(define-option "trim-on-save-except" "md markdown diff patch" string?)

;; Matched on the file's EXTENSION rather than its filetype. Filetypes only
;; exist where a tree-sitter grammar is registered, so a .md file reports "" and
;; an exemption keyed on the filetype silently never fires -- which is how the
;; first version of this quietly ate Markdown hard breaks anyway.
(define (on-save--extension path)
  (if (not (string? path))
      ""
      (let loop ((at (- (string-length path) 1)))
        (cond ((< at 0) "")
              ((char=? (string-ref path at) #\/) "")
              ((char=? (string-ref path at) #\.) (substring path (+ at 1)))
              (else (loop (- at 1)))))))

(define (on-save--exempt? path)
  (and (member (on-save--extension path)
               (string-split-on-spaces (option "trim-on-save-except")))
       #t))

(define (string-split-on-spaces text)
  (let ((limit (string-length text)))
    (let loop ((at 0) (current "") (out '()))
      (cond ((>= at limit)
             (reverse (if (string=? current "") out (cons current out))))
            ((char=? (string-ref text at) #\space)
             (loop (+ at 1) "" (if (string=? current "") out (cons current out))))
            (else (loop (+ at 1)
                        (string-append current (string (string-ref text at)))
                        out))))))

;; A save is not an edit the user made, so the cursor is put back rather than
;; left wherever the cleanup finished. It is CLAMPED to the shortened buffer,
;; not remapped through the edit -- so a cursor sitting after trimmed
;; whitespace shifts by however much vanished before it. Remapping would need
;; the edit ranges threaded back out of the operator; clamping is what keeps
;; the selection valid, which is the part that would otherwise raise.
(define (on-save--preserving-selections thunk)
  (let ((held (selections)))
    (thunk)
    (catch #t
      (lambda ()
        (let ((limit (core-buffer-length)))
          (set-raw-selections
            (map (lambda (range)
                   (list (min (car range) limit) (min (cadr range) limit)))
                 held))))
      (lambda failure (set-selections (list (list 0 0)))))))

(add-hook "buffer-saving"
  (lambda (name path)
    (when (and (option "trim-on-save") (not (on-save--exempt? path)))
      (on-save--preserving-selections (lambda () (trim-trailing-whitespace))))
    (when (and (option "format-on-save") (lsp-ready?))
      (on-save--preserving-selections (lambda () (lsp-format))))))
