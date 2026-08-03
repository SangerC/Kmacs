;;; ediff: two buffers side by side, and a key that moves a hunk between them.
;;;
;;; Emacs's ediff is a control frame driving two or three windows. The control
;;; frame exists because Emacs needs somewhere to put a keymap that is not any
;;; of the buffers being compared; here a client's MODE is already that place,
;;; so the whole apparatus reduces to: a per-client session record, the split
;;; the editor already has, and single keys that act on the current hunk rather
;;; than on the cursor. As in ediff, the cursor follows the hunk rather than
;;; choosing it — which is what makes `n a n a` a sensible way to work through
;;; a file.
;;;
;;; The diff is the LCS in `merge.scm`, which already existed for three-way
;;; disk reloads and produces exactly the hunks a two-way comparison wants.
;;; What it does not produce is BOTH sides' line ranges — a three-way merge
;;; only needs the base's — so the walk is redone here over the same matrix.
;;;
;;; That matrix is O(n·m), in time and in memory. Measured on this machine:
;;; 500 lines a side is imperceptible, 2000 is 200ms, 4000 is a second, and it
;;; keeps squaring. So there is a limit and it REFUSES rather than hanging;
;;; a wedged editor with no explanation is a worse answer than "too big".
;;; Fixing that properly means a real diff algorithm (Myers), which is a
;;; worthwhile thing to want and not a thing to smuggle in under a plugin.
;;;
;;; Copying a hunk is an ordinary transaction, so it participates in undo, the
;;; change stream, and every other client's view — an ediff session is not a
;;; mode the rest of the editor has to know about.

(define-option "ediff-line-limit" 4000
  (lambda (value) (and (integer? value) (> value 0))))

(define *ediff-sessions* '())           ; client -> (left right hunks index)

(define (ediff-owner) (or (core-current-client) "batch"))

(define (ediff-session) (get-entry (ediff-owner) *ediff-sessions*))

(define (ediff--put session)
  (set! *ediff-sessions* (put-entry (ediff-owner) session *ediff-sessions*))
  session)

(define (ediff--with-buffer name thunk)
  (let ((previous (core-buffer-name)))
    (core-buffer-switch name)
    (let ((result (catch #t thunk (lambda failure #f))))
      (core-buffer-switch previous)
      result)))

(define (ediff-buffer-lines name)
  (or (ediff--with-buffer name (lambda () (merge-lines (core-buffer-text)))) '()))

;; Byte offset of each line start, plus the end of the buffer, so a hunk's
;; half-open line range converts to a half-open byte range by two lookups.
(define (ediff-line-offsets lines)
  (let* ((count (length lines))
         (offsets (make-vector (+ count 1) 0)))
    (let loop ((rest lines) (index 0) (at 0))
      (if (null? rest)
          (begin (vector-set! offsets index at) offsets)
          (begin (vector-set! offsets index at)
                 (loop (cdr rest) (+ index 1)
                       (+ at (core-byte-length (car rest)))))))))

;; --- the two-sided diff --------------------------------------------------------
;; The same LCS walk `merge-hunks` does, keeping both indices. A hunk is
;; (left-start left-end right-start right-end), all half-open line ranges; a
;; pure insertion on one side is an empty range on the other.

(define (ediff-hunks left right)
  (let* ((a (list->vector left)) (b (list->vector right))
         (n (vector-length a)) (m (vector-length b))
         (matrix (merge-lcs-matrix a b)))
    (let loop ((i 0) (j 0) (open #f) (out '()))
      (cond
        ((and (= i n) (= j m))
         (reverse (if open (cons (list (car open) i (cadr open) j) out) out)))
        ((and (< i n) (< j m) (string=? (vector-ref a i) (vector-ref b j)))
         (loop (+ i 1) (+ j 1) #f
               (if open (cons (list (car open) i (cadr open) j) out) out)))
        ((and (< j m)
              (or (= i n)
                  (> (vector-ref (vector-ref matrix i) (+ j 1))
                     (vector-ref (vector-ref matrix (+ i 1)) j))))
         (loop i (+ j 1) (or open (list i j)) out))     ; only in right
        (else
         (loop (+ i 1) j (or open (list i j)) out))))))  ; only in left

(define (ediff-compute left right)
  (let ((left-lines (ediff-buffer-lines left))
        (right-lines (ediff-buffer-lines right))
        (limit (option "ediff-line-limit")))
    (if (or (> (length left-lines) limit) (> (length right-lines) limit))
        (begin (message (string-append "too large to diff: over "
                                       (number->string limit) " lines"))
               #f)
        (ediff-hunks left-lines right-lines))))

;; --- the side-by-side layout ----------------------------------------------------

(define (ediff--window-of name)
  (let loop ((rest (window-buffers)) (index 0))
    (cond ((null? rest) #f)
          ((string=? (car rest) name) index)
          (else (loop (cdr rest) (+ index 1))))))

(define (ediff--lay-out left right)
  (only-window)
  (switch-buffer left)
  (split-window-beside)
  (switch-buffer right)
  (activate-window 0)
  (window-count))

;; The cursor is moved in BOTH windows, because a side-by-side diff whose two
;; halves are looking at different parts of their files is not showing you a
;; comparison. The user is left on the left window, where `a` and `b` read the
;; same way round as the two panes do.
(define (ediff--show index)
  (let ((session (ediff-session)))
    (when session
      (let* ((hunks (caddr session))
             (hunk (and (>= index 0) (< index (length hunks))
                        (list-ref hunks index))))
        (when hunk
          (for-each
            (lambda (side)
              (let* ((name (if (eq? side 'left) (car session) (cadr session)))
                     (line (if (eq? side 'left) (car hunk) (caddr hunk)))
                     (window (ediff--window-of name)))
                (when window
                  (activate-window window)
                  (let* ((offsets (ediff-line-offsets (merge-lines (core-buffer-text))))
                         (at (vector-ref offsets
                                         (min line (- (vector-length offsets) 1)))))
                    (set-selections (list (list at at)))))))
            '(left right))
          (let ((home (ediff--window-of (car session))))
            (when home (activate-window home)))
          (message (string-append "hunk " (number->string (+ index 1)) " of "
                                  (number->string (length hunks)))))))))

;; --- driving --------------------------------------------------------------------

(define (ediff-start left right)
  (cond ((string=? left right)
         (message "a buffer is not different from itself") #f)
        ((not (and (member left (core-buffer-names))
                   (member right (core-buffer-names))))
         (message "no such buffer") #f)
        (else
         (let ((hunks (ediff-compute left right)))
           (cond ((not hunks) #f)
                 ((null? hunks)
                  (message "the buffers are identical") #f)
                 (else
                  (ediff--put (list left right hunks 0))
                  (ediff--lay-out left right)
                  (set-mode "ediff")
                  (ediff--show 0)
                  (length hunks)))))))

(define (ediff-refresh)
  (let ((session (ediff-session)))
    (if (not session)
        #f
        (let ((hunks (ediff-compute (car session) (cadr session))))
          (cond ((not hunks) #f)
                ((null? hunks)
                 (message "the buffers are now identical")
                 (ediff--put (list (car session) (cadr session) '() 0))
                 0)
                (else
                 (let ((index (max 0 (min (cadddr session) (- (length hunks) 1)))))
                   (ediff--put (list (car session) (cadr session) hunks index))
                   (ediff--show index)
                   (length hunks))))))))

(define (ediff-move delta)
  (let ((session (ediff-session)))
    (if (not session)
        #f
        (let* ((hunks (caddr session))
               (count (length hunks)))
          (if (= count 0)
              (begin (message "no differences") #f)
              (let ((index (max 0 (min (- count 1) (+ (cadddr session) delta)))))
                (ediff--put (list (car session) (cadr session) hunks index))
                (ediff--show index)
                index))))))

;; Copying replaces the target's line range with the source's, as one ordinary
;; transaction: undo, the change stream, and every other client's view all work
;; without this knowing they exist. The hunk list is then recomputed rather than
;; patched, because a copy can merge two neighbouring hunks into none and
;; guessing at that is how a diff view starts lying.
(define (ediff-copy direction)
  (let ((session (ediff-session)))
    (if (not session)
        #f
        (let* ((hunks (caddr session))
               (index (cadddr session)))
          (if (or (= (length hunks) 0) (>= index (length hunks)))
              (begin (message "no hunk to copy") #f)
              (let* ((hunk (list-ref hunks index))
                     (to-right (eq? direction 'right))
                     (source (if to-right (car session) (cadr session)))
                     (target (if to-right (cadr session) (car session)))
                     (source-range (if to-right (list (car hunk) (cadr hunk))
                                       (list (caddr hunk) (cadddr hunk))))
                     (target-range (if to-right (list (caddr hunk) (cadddr hunk))
                                       (list (car hunk) (cadr hunk))))
                     (source-lines (ediff-buffer-lines source))
                     (source-offsets (ediff-line-offsets source-lines))
                     (text (ediff--with-buffer source
                             (lambda ()
                               (core-buffer-slice
                                 (vector-ref source-offsets (car source-range))
                                 (vector-ref source-offsets (cadr source-range))))))
                     (window (ediff--window-of target)))
                (if (not window)
                    (begin (message "the compared window is gone") #f)
                    (begin
                      (activate-window window)
                      (let* ((offsets (ediff-line-offsets
                                        (merge-lines (core-buffer-text))))
                             (start (vector-ref offsets (car target-range)))
                             (end (vector-ref offsets (cadr target-range))))
                        (set-selections (list (list start end)))
                        (replace-selections (or text "") "ediff"))
                      (ediff-refresh)
                      #t))))))))

(define (ediff-quit)
  (set! *ediff-sessions* (remove-key (ediff-owner) *ediff-sessions*))
  (set-mode "normal")
  (only-window)
  #t)

;; The common comparison is "this buffer against that one", so the picker lists
;; the others rather than asking twice.
(define (ediff-pick)
  (let* ((here (core-buffer-name))
         (others (let loop ((rest (core-buffer-names)) (out '()))
                   (cond ((null? rest) (reverse out))
                         ((string=? (car rest) here) (loop (cdr rest) out))
                         (else (loop (cdr rest) (cons (car rest) out)))))))
    (if (null? others)
        (begin (message "nothing else is open to compare against") #f)
        (open-fuzzy-picker-for (ediff-owner)
          (map (lambda (name)
                 (list name (lambda () (ediff-start here name))))
               others)))))

(define (ediff-files left right)
  (let ((a (open-file left)) (b (open-file right)))
    (ediff-start a b)))

;; --- commands and keys ------------------------------------------------------------

(define-command "ediff" (lambda () (set-mode "normal") (ediff-pick))
  "Compare this buffer with another, side by side.")
(define-command "ediff-files" (lambda (left right) (ediff-files left right))
  "Compare two files side by side.")
(define-command "ediff-next" (lambda () (ediff-move 1)) "Go to the next difference.")
(define-command "ediff-prev" (lambda () (ediff-move -1)) "Go to the previous difference.")
(define-command "ediff-copy-to-right" (lambda () (ediff-copy 'right))
  "Replace the right hunk with the left one.")
(define-command "ediff-copy-to-left" (lambda () (ediff-copy 'left))
  "Replace the left hunk with the right one.")
(define-command "ediff-refresh" (lambda () (ediff-refresh))
  "Re-diff the two buffers.")
(define-command "ediff-quit" (lambda () (ediff-quit)) "End the comparison.")

(map-key "extension-leader" "=" "ediff")

;; `a` and `b` name the PANES, not directions, which is how ediff reads them:
;; `a` puts A's version everywhere, so from the left pane it copies rightwards.
(map-key "ediff" "n" "ediff-next")
(map-key "ediff" "p" "ediff-prev")
(map-key "ediff" "j" "ediff-next")
(map-key "ediff" "k" "ediff-prev")
(map-key "ediff" "a" "ediff-copy-to-right")
(map-key "ediff" "b" "ediff-copy-to-left")
(map-key "ediff" "g" "ediff-refresh")
(map-key "ediff" "q" "ediff-quit")
(map-key "ediff" "escape" "ediff-quit")

;; a departed client's session is state nothing will ever close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *ediff-sessions* (remove-key client *ediff-sessions*))))
