;;; Investigation graph extension. The graph is Scheme policy: buffers remain
;;; flat core objects while typed relations can be rendered as a hierarchy.
;;; Notes are ordinary mutable buffers attached to graph nodes as sidecars.

(define *investigation-node-sequence* 0)
(define *investigation-nodes* '())       ; id -> node alist
(define *investigation-relations* '())   ; relation alists, newest first
(define *investigation-roots* '())       ; client -> active root id
(define *investigation-rows* '())        ; client -> rendered (depth id) rows
(define *investigation-return-buffers* '())
(define *investigation-buffer* "*investigation*")

(define (investigation-owner) (or (core-current-client) "batch"))

(define (investigation-filter predicate values)
  (let loop ((remaining values) (matches '()))
    (cond ((null? remaining) (reverse matches))
          ((predicate (car remaining))
           (loop (cdr remaining) (cons (car remaining) matches)))
          (else (loop (cdr remaining) matches)))))

(define (investigation-next-id prefix)
  (set! *investigation-node-sequence* (+ *investigation-node-sequence* 1))
  (string-append prefix "-" (number->string *investigation-node-sequence*)))

(define (investigation-node id)
  (get-entry (canonical-name id) *investigation-nodes*))

(define (investigation-nodes) (reverse (map cdr *investigation-nodes*)))
(define (investigation-relations) (reverse *investigation-relations*))

(define (investigation-create-node kind label . rest)
  (let* ((id (investigation-next-id (canonical-name kind)))
         (metadata (if (null? rest) '() (car rest)))
         (node (append (list (cons "id" id)
                             (cons "kind" (canonical-name kind))
                             (cons "label" label))
                       metadata)))
    (set! *investigation-nodes* (put-entry id node *investigation-nodes*))
    node))

(define (investigation-relate source type target . rest)
  (unless (investigation-node source) (error 'unknown-node "relation source is unknown"))
  (unless (investigation-node target) (error 'unknown-node "relation target is unknown"))
  (let ((relation (list (cons "source" source)
                        (cons "type" (canonical-name type))
                        (cons "target" target)
                        (cons "metadata" (if (null? rest) '() (car rest))))))
    (unless (let loop ((entries *investigation-relations*))
              (and (not (null? entries))
                   (or (and (string=? source (jget (car entries) "source"))
                            (string=? (canonical-name type) (jget (car entries) "type"))
                            (string=? target (jget (car entries) "target")))
                       (loop (cdr entries)))))
      (set! *investigation-relations* (cons relation *investigation-relations*)))
    relation))

(define (investigation-children id)
  (map (lambda (relation) (jget relation "target"))
       (investigation-filter
         (lambda (relation)
           (and (string=? id (jget relation "source"))
                (string=? "contains" (jget relation "type"))))
         (investigation-relations))))

(define (investigation-create label)
  (let* ((node (investigation-create-node "investigation" label))
         (id (jget node "id")))
    (set! *investigation-roots* (put-entry (investigation-owner) id *investigation-roots*))
    id))

(define (investigation-active-root)
  (get-entry (investigation-owner) *investigation-roots*))

(define (investigation-set-active id)
  (unless (investigation-node id) (error 'unknown-node "investigation root is unknown"))
  (set! *investigation-roots* (put-entry (investigation-owner) id *investigation-roots*))
  id)

(define (investigation-find-buffer-node name)
  (let loop ((nodes (investigation-nodes)))
    (cond ((null? nodes) #f)
          ((and (string=? "buffer" (jget (car nodes) "kind"))
                (string=? name (jget (car nodes) "buffer"))) (car nodes))
          (else (loop (cdr nodes))))))

(define (investigation-ensure-buffer-node name path)
  (or (investigation-find-buffer-node name)
      (investigation-create-node
        "buffer" name
        (list (cons "buffer" name) (cons "path" path) (cons "selections" '())))))

(define (investigation-add-current . rest)
  (let* ((root (or (investigation-active-root) (investigation-create "Workspace investigation")))
         (label (if (null? rest) (core-buffer-name) (car rest)))
         (node (investigation-create-node
                 "location" label
                 (list (cons "buffer" (core-buffer-name))
                       (cons "path" (core-buffer-path))
                       (cons "selections" (selections))))))
    (investigation-relate root "contains" (jget node "id"))
    (jget node "id")))

(define (investigation-add-child parent kind label metadata)
  (let ((node (investigation-create-node kind label metadata)))
    (investigation-relate parent "contains" (jget node "id"))
    (jget node "id")))

(define (investigation-repeat text count)
  (let loop ((remaining count) (out ""))
    (if (= remaining 0) out
        (loop (- remaining 1) (string-append out text)))))

(define (investigation-flatten root)
  (let walk ((id root) (depth 0) (ancestors '()))
    (if (member id ancestors)
        '()
        (let ((children (investigation-children id)))
          (cons (list depth id)
                (if (null? children) '()
                    (apply append
                           (map (lambda (child)
                                  (walk child (+ depth 1) (cons id ancestors)))
                                children))))))))

(define (investigation-render-text rows)
  (apply string-append
    (map (lambda (row)
           (let ((node (investigation-node (cadr row))))
             (string-append (investigation-repeat "  " (car row))
                            (if (= (car row) 0) "◆ " "├─ ")
                            (jget node "label") "  [" (jget node "kind") "]\n")))
         rows)))

(define (investigation-set-buffer-text text)
  (replace-selection 0 (core-byte-length (core-buffer-text)) text "investigation"))

(define (investigation-open . rest)
  (let ((root (if (null? rest) (investigation-active-root) (car rest))))
    (unless root (set! root (investigation-create "Workspace investigation")))
    (investigation-set-active root)
    (let* ((owner (investigation-owner))
           (rows (investigation-flatten root))
           (return-buffer (core-buffer-name)))
      (unless (string=? return-buffer *investigation-buffer*)
        (set! *investigation-return-buffers*
              (put-entry owner return-buffer *investigation-return-buffers*)))
      (set! *investigation-rows* (put-entry owner rows *investigation-rows*))
      (if (member *investigation-buffer* (core-buffer-names))
          (begin (switch-buffer *investigation-buffer*)
                 (investigation-set-buffer-text (investigation-render-text rows)))
          (begin (core-buffer-create *investigation-buffer* (investigation-render-text rows))
                 (switch-buffer *investigation-buffer*)))
      (set-selections (list (list 0 0)))
      (set-mode "investigation")
      (length rows))))

(define (investigation-count-newlines text)
  (let loop ((chars (string->list text)) (count 0))
    (if (null? chars) count
        (loop (cdr chars) (if (char=? (car chars) #\newline) (+ count 1) count)))))

(define (investigation-cursor-line)
  (investigation-count-newlines
    (core-buffer-slice 0 (car (car (selection-ranges))))))

(define (investigation-line-start target)
  (let* ((text (core-buffer-text)) (size (string-length text)))
    (let loop ((at 0) (line 0))
      (cond ((= line target) at)
            ((= at size) at)
            ((char=? (string-ref text at) #\newline) (loop (+ at 1) (+ line 1)))
            (else (loop (+ at 1) line))))))

(define (investigation-move delta)
  (let* ((rows (or (get-entry (investigation-owner) *investigation-rows*) '()))
         (last (max 0 (- (length rows) 1)))
         (line (max 0 (min last (+ (investigation-cursor-line) delta))))
         (at (investigation-line-start line)))
    (set-selections (list (list at at)))
    line))

(define (investigation-selected-id)
  (let* ((rows (or (get-entry (investigation-owner) *investigation-rows*) '()))
         (line (investigation-cursor-line)))
    (and (< line (length rows)) (cadr (list-ref rows line)))))

(define (investigation-visit-node id)
  (let ((node (investigation-node id)))
    (unless node (error 'unknown-node "investigation node is unknown"))
    (let ((buffer (jget node "buffer")) (path (jget node "path")))
      (cond ((and buffer (member buffer (core-buffer-names))) (switch-buffer buffer))
            (path (open-file path))
            (else #f))
      (let ((saved (jget node "selections")))
        (when (and saved (not (null? saved))) (set-raw-selections saved)))
      (set-mode "normal")
      node)))

(define (investigation-visit-selected)
  (let ((id (investigation-selected-id)))
    (and id (investigation-visit-node id))))

(define (investigation-note id)
  (let* ((target (investigation-node id))
         (existing
           (let loop ((relations (investigation-relations)))
             (cond ((null? relations) #f)
                   ((and (string=? id (jget (car relations) "source"))
                         (string=? "annotates" (jget (car relations) "type")))
                    (investigation-node (jget (car relations) "target")))
                   (else (loop (cdr relations)))))))
    (unless target (error 'unknown-node "note target is unknown"))
    (let ((note (or existing
                    (let* ((buffer (string-append "*note:" (jget target "id") "*"))
                           (created (investigation-create-node
                                      "note" (string-append "Notes: " (jget target "label"))
                                      (list (cons "buffer" buffer)
                                            (cons "path" #f)
                                            (cons "selections" '())))))
                      (investigation-relate id "annotates" (jget created "id"))
                      created))))
      (let ((buffer (jget note "buffer")))
        (unless (member buffer (core-buffer-names)) (core-buffer-create buffer ""))
        (switch-buffer buffer)
        (set-mode "normal")
        (jget note "id")))))

(define (investigation-note-selected)
  (let ((id (investigation-selected-id))) (and id (investigation-note id))))

(define (investigation-note-current-buffer)
  (let* ((node (investigation-ensure-buffer-node (core-buffer-name) (core-buffer-path))))
    (investigation-note (jget node "id"))))

(define (investigation-quit)
  (let ((target (get-entry (investigation-owner) *investigation-return-buffers*)))
    (when (and target (member target (core-buffer-names))) (switch-buffer target))
    (set-mode "normal")))

(define-command "investigation-open" investigation-open "Open the active investigation tree.")
(define-command "investigation-add-current" investigation-add-current "Add the current location to the active investigation.")
(define-command "investigation-next" (lambda () (investigation-move 1)) "Move down the investigation tree.")
(define-command "investigation-prev" (lambda () (investigation-move -1)) "Move up the investigation tree.")
(define-command "investigation-visit" investigation-visit-selected "Visit the selected investigation node.")
(define-command "investigation-note" investigation-note-selected "Open a sidecar note for the selected node.")
(define-command "sidecar-note" investigation-note-current-buffer "Open a sidecar note for the current buffer.")
(define-command "investigation-refresh" investigation-open "Refresh the investigation tree.")
(define-command "investigation-quit" investigation-quit "Leave the investigation tree.")

(map-key "extension-leader" "i" "investigation-open")
(map-key "extension-leader" "n" "sidecar-note")
(map-key "investigation" "j" "investigation-next")
(map-key "investigation" "k" "investigation-prev")
(map-key "investigation" "\r" "investigation-visit")
(map-key "investigation" "n" "investigation-note")
(map-key "investigation" "g" "investigation-refresh")
(map-key "investigation" "q" "investigation-quit")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *investigation-roots* (remove-key client *investigation-roots*))
    (set! *investigation-rows* (remove-key client *investigation-rows*))
    (set! *investigation-return-buffers*
          (remove-key client *investigation-return-buffers*))))
