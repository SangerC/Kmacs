;;; Typed global marks. An address can simultaneously hold copy text, a macro,
;;; and a mark; commands select the lane while the register picker sees all of
;;; them. Marks retain full oriented selection sets and map them through edits.

(define *unnamed-mark-sequence* 0)

(define (mark-address value)
  (let ((name (canonical-name value)))
    (unless (and (= (string-length name) 1)
                 (char-alphabetic? (string-ref name 0)))
      (error 'invalid-mark "named marks use one alphabetic address"))
    (string (char-downcase (string-ref name 0)))))

(define (mark-newline-count text)
  (let loop ((at 0) (count 0))
    (if (= at (string-length text)) count
        (loop (+ at 1)
              (if (char=? (string-ref text at) #\newline) (+ count 1) count)))))

(define (mark-current-line)
  (+ 1 (mark-newline-count
         (core-buffer-slice 0 (min (car (car (selection-ranges)))
                                   (cadr (car (selection-ranges))))))))

(define (make-mark id)
  (list (cons "id" id)
        (cons "buffer" (core-buffer-name))
        (cons "path" (core-buffer-path))
        (cons "version" (core-buffer-version))
        (cons "selections" (selections))
        (cons "line" (mark-current-line))
        (cons "author" (or (core-current-client) "batch"))))

(define (set-mark address)
  (let* ((key (mark-address address)) (value (make-mark key)))
    (set-register-lane key "mark" value)
    (message (string-append "set mark " key " at "
                            (jget value "buffer") ":"
                            (number->string (jget value "line"))))
    value))

(define (set-default-mark)
  (let ((value (make-mark "^")))
    (set-register-lane "^" "mark" value)
    (message (string-append "set default mark at " (jget value "buffer") ":"
                            (number->string (jget value "line"))))
    value))

(define (set-unnamed-mark)
  (set! *unnamed-mark-sequence* (+ *unnamed-mark-sequence* 1))
  (let* ((key (string-append "@" (number->string *unnamed-mark-sequence*)))
         (value (make-mark key)))
    (set-register-lane key "mark" value)
    (message (string-append "added mark at " (jget value "buffer") ":"
                            (number->string (jget value "line"))))
    value))

(define (mark address)
  (register-lane (if (and (string? address)
                          (or (string=? address "^")
                              (> (string-length address) 1)))
                     address
                     (mark-address address))
                 "mark"))

(define (mark-forward-point point after-insert deltas)
  (let loop ((rest deltas) (shift 0))
    (if (null? rest) (+ point shift)
        (let* ((delta (car rest)) (start (car delta)) (end (cadr delta))
               (old-length (- end start))
               (new-length (core-byte-length (caddr delta))))
          (cond ((< point start) (+ point shift))
                ;; A saved endpoint inside replaced text follows Kakoune's
                ;; tolerant selection tracking and collapses to the beginning
                ;; of the replacement.
                ((and (> old-length 0) (< point end)) (+ start shift))
                (else
                 (loop (cdr rest)
                       (if (or (and (= old-length 0)
                                    (or (> point start)
                                        (and (= point start) after-insert)))
                               (and (> old-length 0) (>= point end)))
                           (+ shift (- new-length old-length))
                           shift))))))))

(define (mark-map-range range changes)
  (let ((forward? (<= (car range) (cadr range))))
    (let loop ((start (min (car range) (cadr range)))
               (end (max (car range) (cadr range)))
               (remaining changes))
      (if (null? remaining)
          (if forward? (list start end) (list end start))
          (let ((deltas (cadddr (car remaining))))
            (loop (mark-forward-point start #t deltas)
                  (mark-forward-point end (= start end) deltas)
                  (cdr remaining)))))))

(define (jump-mark address)
  (let ((value (mark address)))
    (unless value (error 'unknown-mark "mark address is empty"))
    (let ((buffer (jget value "buffer")) (path (jget value "path")))
      (cond ((member buffer (core-buffer-names)) (switch-buffer buffer))
            (path (open-file path))
            (else (error 'unknown-buffer "marked buffer is no longer open"))))
    (let ((base (jget value "version")))
      (when (> base (core-buffer-version))
        (error 'stale-mark "marked buffer history is no longer available"))
      (let ((changes (core-changes-since base)))
        (set-raw-selections
          (map (lambda (range) (mark-map-range range changes))
               (jget value "selections")))))
    value))

(define (mark-entries)
  (register-typed-entries "mark"))

(define (mark-buffer-order entries)
  (let loop ((rest entries) (buffers '()))
    (if (null? rest) (reverse buffers)
        (let ((buffer (jget (caddr (car rest)) "buffer")))
          (loop (cdr rest) (if (member buffer buffers) buffers
                               (cons buffer buffers)))))))

(define (marks-grouped-by-buffer)
  (let* ((entries (mark-entries)) (buffers (mark-buffer-order entries)))
    (apply append
      (map (lambda (buffer)
             (let loop ((rest entries) (matches '()))
               (cond ((null? rest) (reverse matches))
                     ((string=? buffer (jget (caddr (car rest)) "buffer"))
                      (loop (cdr rest) (cons (car rest) matches)))
                     (else (loop (cdr rest) matches)))))
           buffers))))

(define (mark-picker-label entry)
  (let* ((address (car entry)) (value (caddr entry))
         (name (if (char=? (string-ref address 0) #\@) "·" address)))
    (string-append "[mark] " (jget value "buffer") ":"
                   (number->string (jget value "line")) "  " name
                   "  " (number->string (length (jget value "selections")))
                   (if (= (length (jget value "selections")) 1)
                       " selection" " selections"))))

(define (copy-picker-label entry)
  (string-append "[copy] " (car entry) "  "
                 (number->string (length (caddr entry))) " value(s)"))

(define (mark-picker-items)
  (map (lambda (entry)
         (let ((address (car entry)))
           (list (mark-picker-label entry) (lambda () (jump-mark address)))))
       (marks-grouped-by-buffer)))

(define (copy-picker-items)
  (map (lambda (entry)
         (let ((address (car entry)))
           (list (copy-picker-label entry) (lambda () (paste-register address)))))
       (register-typed-entries "copy")))

(define (open-register-picker . rest)
  (let ((filter (if (null? rest) "all" (canonical-name (car rest)))))
    (cond ((string=? filter "mark") (open-picker (mark-picker-items)))
          ((string=? filter "copy") (open-picker (copy-picker-items)))
          ((string=? filter "all")
           (open-picker (append (mark-picker-items) (copy-picker-items))))
          (else (error 'invalid-filter "register filter must be all, mark, or copy")))))

(define (open-mark-picker) (open-register-picker "mark"))
(define (open-copy-picker) (open-register-picker "copy"))

(define (enter-mark-register-mode) (set-mode "mark-register"))
(define (enter-extension-leader-mode) (set-mode "extension-leader"))
(define (cancel-mark-mode) (set-mode "normal"))
(define (set-addressed-mark address)
  (set-mode "normal")
  (set-mark address))
(define (jump-addressed-mark address)
  (set-mode "normal")
  (jump-mark address))
(define (set-quick-unnamed-mark)
  (set-mode "normal")
  (set-unnamed-mark))
(define (set-quick-default-mark)
  (set-mode "normal")
  (set-default-mark))
(define (jump-quick-default-mark)
  (set-mode "normal")
  (jump-mark "^"))
(define (open-quick-mark-picker)
  (set-mode "normal")
  (open-mark-picker))
(define (open-quick-copy-picker)
  (set-mode "normal")
  (open-copy-picker))

(define-command "mark-register-prefix" enter-mark-register-mode "Read a mark register address.")
(define-command "extension-leader-prefix" enter-extension-leader-mode "Read an extension command.")
(define-command "mark-set-default" set-quick-default-mark "Set the default global mark.")
(define-command "mark-jump-default" jump-quick-default-mark "Jump to the default global mark.")
(define-command "mark-add-unnamed" set-quick-unnamed-mark "Add an unnamed global mark.")
(define-command "mark-picker" open-quick-mark-picker "Open global marks grouped by buffer.")
(define-command "copy-register-picker" open-quick-copy-picker "Open copy registers.")
(define-command "register-picker" open-register-picker "Open typed register entries.")
(define-command "mark-prefix-cancel" cancel-mark-mode "Cancel mark address input.")

(map-key "normal" "Z" "mark-set-default")
(map-key "normal" "z" "mark-jump-default")
(map-key "normal" "\"" "mark-register-prefix")
(map-key "normal" " " "extension-leader-prefix")
(map-key "mark-register" "escape" "mark-prefix-cancel")
(map-key "extension-leader" "escape" "mark-prefix-cancel")
(map-key "extension-leader" "Z" "mark-add-unnamed")
(map-key "extension-leader" "z" "mark-picker")
(map-key "extension-leader" "\"" "copy-register-picker")

(for-each
  (lambda (character)
    (let* ((address (string character))
           (address-mode (string-append "mark-register-" address))
           (address-command (string-append "mark-register-address-" address))
           (set-command (string-append "mark-set-" address))
           (jump-command (string-append "mark-jump-" address)))
      (define-command address-command (lambda () (set-mode address-mode))
        (string-append "Select mark register " address "."))
      (define-command set-command (lambda () (set-addressed-mark address))
        (string-append "Set global mark " address "."))
      (define-command jump-command (lambda () (jump-addressed-mark address))
        (string-append "Jump to global mark " address "."))
      (map-key "mark-register" address address-command)
      (map-key address-mode "Z" set-command)
      (map-key address-mode "z" jump-command)
      (map-key address-mode "escape" "mark-prefix-cancel")))
  (string->list "abcdefghijklmnopqrstuvwxyz"))
