;;; ibuffer extension: an interactive projection of live buffers. It consumes
;;; existing buffer primitives and the investigation/sidecar extension; there
;;; is no native buffer hierarchy or manager state.

(define *ibuffer-buffer* "*ibuffer*")
(define *ibuffer-rows* '())             ; client -> buffer metadata rows
(define *ibuffer-return-buffers* '())

(define (ibuffer-owner) (or (core-current-client) "batch"))

(define (ibuffer-collect)
  (let ((origin (core-buffer-name)))
    (let loop ((names (core-buffer-names)) (rows '()))
      (if (null? names)
          (begin (switch-buffer origin) (reverse rows))
          (let ((name (car names)))
            (switch-buffer name)
            (loop (cdr names)
                  (cons (list name (core-buffer-modified?) (core-buffer-path)) rows)))))))

(define (ibuffer-row-text row)
  (string-append (if (cadr row) "* " "  ") (car row)
                 (if (caddr row) (string-append "  " (caddr row)) "") "\n"))

(define (ibuffer-render-text rows)
  (string-append "Buffers\n\n" (apply string-append (map ibuffer-row-text rows))))

(define (ibuffer-set-buffer-text text)
  (replace-selection 0 (core-byte-length (core-buffer-text)) text "ibuffer"))

(define (ibuffer-open)
  (let* ((owner (ibuffer-owner))
         (origin (core-buffer-name))
         (rows (ibuffer-collect)))
    (unless (string=? origin *ibuffer-buffer*)
      (set! *ibuffer-return-buffers* (put-entry owner origin *ibuffer-return-buffers*)))
    (set! *ibuffer-rows* (put-entry owner rows *ibuffer-rows*))
    (if (member *ibuffer-buffer* (core-buffer-names))
        (begin (switch-buffer *ibuffer-buffer*)
               (ibuffer-set-buffer-text (ibuffer-render-text rows)))
        (begin (core-buffer-create *ibuffer-buffer* (ibuffer-render-text rows))
               (switch-buffer *ibuffer-buffer*)))
    (set-selections (list (list (investigation-line-start 2)
                                (investigation-line-start 2))))
    (set-mode "ibuffer")
    (length rows)))

(define (ibuffer-selected-row)
  (let* ((rows (or (get-entry (ibuffer-owner) *ibuffer-rows*) '()))
         (index (- (investigation-cursor-line) 2)))
    (and (>= index 0) (< index (length rows)) (list-ref rows index))))

(define (ibuffer-move delta)
  (let* ((rows (or (get-entry (ibuffer-owner) *ibuffer-rows*) '()))
         (index (- (investigation-cursor-line) 2))
         (next (max 0 (min (max 0 (- (length rows) 1)) (+ index delta))))
         (at (investigation-line-start (+ next 2))))
    (set-selections (list (list at at)))
    next))

(define (ibuffer-visit)
  (let ((row (ibuffer-selected-row)))
    (when row (switch-buffer (car row)) (set-mode "normal") (car row))))

(define (ibuffer-note)
  (let ((row (ibuffer-selected-row)))
    (when row
      (let ((node (investigation-ensure-buffer-node (car row) (caddr row))))
        (investigation-note (jget node "id"))))))

(define (ibuffer-add-to-investigation)
  (let ((row (ibuffer-selected-row)))
    (when row
      (let* ((root (or (investigation-active-root)
                       (investigation-create "Workspace investigation")))
             (node (investigation-ensure-buffer-node (car row) (caddr row))))
        (investigation-relate root "contains" (jget node "id"))
        (message (string-append "added " (car row) " to investigation"))
        (jget node "id")))))

(define (ibuffer-quit)
  (let ((target (get-entry (ibuffer-owner) *ibuffer-return-buffers*)))
    (when (and target (member target (core-buffer-names))) (switch-buffer target))
    (set-mode "normal")))

(define-command "ibuffer" ibuffer-open "Open the interactive buffer list.")
(define-command "ibuffer-next" (lambda () (ibuffer-move 1)) "Move down the buffer list.")
(define-command "ibuffer-prev" (lambda () (ibuffer-move -1)) "Move up the buffer list.")
(define-command "ibuffer-visit" ibuffer-visit "Visit the selected buffer.")
(define-command "ibuffer-note" ibuffer-note "Open the selected buffer's sidecar note.")
(define-command "ibuffer-investigate" ibuffer-add-to-investigation "Add the selected buffer to the active investigation.")
(define-command "ibuffer-refresh" ibuffer-open "Refresh the buffer list.")
(define-command "ibuffer-quit" ibuffer-quit "Leave the buffer list.")

(map-key "extension-leader" "b" "ibuffer")
(map-key "ibuffer" "j" "ibuffer-next")
(map-key "ibuffer" "k" "ibuffer-prev")
(map-key "ibuffer" "\r" "ibuffer-visit")
(map-key "ibuffer" "n" "ibuffer-note")
(map-key "ibuffer" "a" "ibuffer-investigate")
(map-key "ibuffer" "g" "ibuffer-refresh")
(map-key "ibuffer" "q" "ibuffer-quit")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *ibuffer-rows* (remove-key client *ibuffer-rows*))
    (set! *ibuffer-return-buffers* (remove-key client *ibuffer-return-buffers*))))
