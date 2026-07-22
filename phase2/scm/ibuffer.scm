;;; ibuffer extension: grouped projections of live buffers. Providers return a
;;; neutral tree of group and buffer nodes. Default groups are derived on every
;;; refresh; only explicit custom groups enter the investigation graph.

(define *ibuffer-buffer* "*ibuffer*")
(define *ibuffer-rows* '())              ; client -> raw buffer metadata rows
(define *ibuffer-entries* '())           ; client -> visible (depth node) rows
(define *ibuffer-return-buffers* '())
(define *ibuffer-group-providers* '())   ; name -> rows -> node list
(define *ibuffer-grouping* '())          ; client -> provider name
(define *ibuffer-collapsed* '())         ; client -> group id list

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

;; Neutral provider result: both constructors return alists so future grouping
;; extensions can add metadata without changing ibuffer's renderer.
(define (ibuffer-group id label children)
  (list (cons "kind" "group") (cons "id" id)
        (cons "label" label) (cons "children" children)))

(define (ibuffer-buffer-node row)
  (list (cons "kind" "buffer") (cons "id" (string-append "buffer:" (car row)))
        (cons "label" (car row)) (cons "row" row) (cons "children" '())))

(define (register-ibuffer-group-provider name procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "ibuffer group provider must be a procedure"))
  (set! *ibuffer-group-providers*
        (put-entry (canonical-name name) procedure *ibuffer-group-providers*))
  (canonical-name name))

(define (ibuffer-grouping)
  (or (get-entry (ibuffer-owner) *ibuffer-grouping*) "workspace"))

(define (ibuffer-provider)
  (or (get-entry (ibuffer-grouping) *ibuffer-group-providers*)
      (error 'unknown-provider "ibuffer grouping provider is unknown")))

(define (ibuffer-flat-provider rows) (map ibuffer-buffer-node rows))

(define (ibuffer-git-root path workspace-root)
  (let loop ((directory (path-parent path)))
    (cond ((not directory) #f)
          ((not (path-under-root? directory workspace-root)) #f)
          ((file-exists? (string-append directory "/.git")) directory)
          ((string=? directory workspace-root) #f)
          (else (loop (path-parent directory))))))

(define (ibuffer-bucket-add buckets key row)
  (put-entry key (append (or (get-entry key buckets) '()) (list row)) buckets))

(define (ibuffer-repository-groups buckets)
  (map (lambda (entry)
         (ibuffer-group (string-append "repo:" (car entry))
                        (string-append "Repository: " (path-basename (car entry)))
                        (map ibuffer-buffer-node (cdr entry))))
       (reverse buckets)))

(define (ibuffer-workspace-provider rows)
  (let loop ((remaining rows) (repositories '()) (workspace-files '())
             (external '()) (internal '()))
    (if (null? remaining)
        (let* ((workspace-label (if (string=? (workspace-id) "")
                                    "Workspace" (string-append "Workspace: " (workspace-id))))
               (repository-nodes (ibuffer-repository-groups repositories))
               (workspace-children
                 (append repository-nodes
                         (if (null? workspace-files) '()
                             (list (ibuffer-group "workspace-files" "Workspace files"
                                                  (map ibuffer-buffer-node workspace-files)))))))
          (append
            (if (null? workspace-children) '()
                (list (ibuffer-group "workspace" workspace-label workspace-children)))
            (if (null? external) '()
                (list (ibuffer-group "external" "External"
                                     (map ibuffer-buffer-node external))))
            (if (null? internal) '()
                (list (ibuffer-group "internal" "Internal"
                                     (map ibuffer-buffer-node internal))))))
        (let* ((row (car remaining)) (path (caddr row)))
          (if (not path)
              (loop (cdr remaining) repositories workspace-files external
                    (append internal (list row)))
              (let ((root (root-of path)))
                (if (not root)
                    (loop (cdr remaining) repositories workspace-files
                          (append external (list row)) internal)
                    (let ((repository (ibuffer-git-root path root)))
                      (if repository
                          (loop (cdr remaining)
                                (ibuffer-bucket-add repositories repository row)
                                workspace-files external internal)
                          (loop (cdr remaining) repositories
                                (append workspace-files (list row)) external internal))))))))))

(define (ibuffer-custom-group-create label)
  (jget (investigation-create-node "buffer-group" label) "id"))

(define (ibuffer-custom-group-add group-id buffer-name)
  (let ((row (let loop ((rows (or (get-entry (ibuffer-owner) *ibuffer-rows*)
                                   (ibuffer-collect))))
               (cond ((null? rows) #f)
                     ((string=? buffer-name (caar rows)) (car rows))
                     (else (loop (cdr rows)))))))
    (unless row (error 'unknown-buffer "custom group buffer is not open"))
    (let ((node (investigation-ensure-buffer-node (car row) (caddr row))))
      (investigation-relate group-id "contains" (jget node "id"))
      (jget node "id"))))

(define (ibuffer-row-for-name rows name)
  (let loop ((remaining rows))
    (cond ((null? remaining) #f)
          ((string=? name (caar remaining)) (car remaining))
          (else (loop (cdr remaining))))))

(define (ibuffer-graph-node node rows ancestors)
  (let ((id (jget node "id")))
    (if (member id ancestors) #f
        (let ((row (and (jget node "buffer")
                        (ibuffer-row-for-name rows (jget node "buffer")))))
          (if row
              (ibuffer-buffer-node row)
              (let ((children
                      (let loop ((ids (investigation-children id)) (out '()))
                        (if (null? ids) (reverse out)
                            (let ((child (ibuffer-graph-node
                                           (investigation-node (car ids)) rows
                                           (cons id ancestors))))
                              (loop (cdr ids) (if child (cons child out) out)))))))
                (ibuffer-group (string-append "graph:" id)
                               (jget node "label") children)))))))

(define (ibuffer-custom-provider rows)
  (let loop ((nodes (investigation-nodes)) (groups '()))
    (if (null? nodes) (reverse groups)
        (let ((node (car nodes)))
          (if (string=? "buffer-group" (jget node "kind"))
              (loop (cdr nodes)
                    (cons (ibuffer-graph-node node rows '()) groups))
              (loop (cdr nodes) groups))))))

(register-ibuffer-group-provider "workspace" ibuffer-workspace-provider)
(register-ibuffer-group-provider "flat" ibuffer-flat-provider)
(register-ibuffer-group-provider "custom" ibuffer-custom-provider)

(define (ibuffer-collapsed-groups)
  (or (get-entry (ibuffer-owner) *ibuffer-collapsed*) '()))

;; Separate recursive helper keeps sibling order stable.
(define (ibuffer-flatten-at nodes depth)
  (let loop ((remaining nodes) (out '()))
    (if (null? remaining) (reverse out)
        (let* ((node (car remaining))
               (entry (list depth node))
               (children (if (and (string=? "group" (jget node "kind"))
                                  (not (member (jget node "id")
                                               (ibuffer-collapsed-groups))))
                             (ibuffer-flatten-at (jget node "children") (+ depth 1))
                             '())))
          (loop (cdr remaining) (append (reverse children) (cons entry out)))))))

(define (ibuffer-visible-entries nodes) (ibuffer-flatten-at nodes 0))

(define (ibuffer-entry-text entry)
  (let* ((depth (car entry)) (node (cadr entry))
         (indent (investigation-repeat "  " depth)))
    (if (string=? "group" (jget node "kind"))
        (string-append indent
                       (if (member (jget node "id") (ibuffer-collapsed-groups)) "▸ " "▾ ")
                       (jget node "label") "\n")
        (let ((row (jget node "row")))
          (string-append indent (if (cadr row) "* " "  ") (car row)
                         (if (caddr row) (string-append "  " (caddr row)) "") "\n")))))

(define (ibuffer-render-text entries)
  (string-append "Buffers — " (ibuffer-grouping) "\n\n"
                 (apply string-append (map ibuffer-entry-text entries))))

(define (ibuffer-set-buffer-text text)
  (replace-selection 0 (core-byte-length (core-buffer-text)) text "ibuffer"))

(define (ibuffer-open)
  (let* ((owner (ibuffer-owner)) (origin (core-buffer-name))
         (rows (ibuffer-collect)) (nodes ((ibuffer-provider) rows))
         (entries (ibuffer-visible-entries nodes)))
    (unless (string=? origin *ibuffer-buffer*)
      (set! *ibuffer-return-buffers* (put-entry owner origin *ibuffer-return-buffers*)))
    (set! *ibuffer-rows* (put-entry owner rows *ibuffer-rows*))
    (set! *ibuffer-entries* (put-entry owner entries *ibuffer-entries*))
    (if (member *ibuffer-buffer* (core-buffer-names))
        (begin (switch-buffer *ibuffer-buffer*)
               (ibuffer-set-buffer-text (ibuffer-render-text entries)))
        (begin (core-buffer-create *ibuffer-buffer* (ibuffer-render-text entries))
               (switch-buffer *ibuffer-buffer*)))
    (let ((at (investigation-line-start 2)))
      (set-selections (list (list at at))))
    (set-mode "ibuffer")
    (length rows)))

(define (ibuffer-selected-entry)
  (let* ((entries (or (get-entry (ibuffer-owner) *ibuffer-entries*) '()))
         (index (- (investigation-cursor-line) 2)))
    (and (>= index 0) (< index (length entries)) (list-ref entries index))))

(define (ibuffer-selected-row)
  (let ((entry (ibuffer-selected-entry)))
    (and entry (string=? "buffer" (jget (cadr entry) "kind"))
         (jget (cadr entry) "row"))))

(define (ibuffer-move delta)
  (let* ((entries (or (get-entry (ibuffer-owner) *ibuffer-entries*) '()))
         (index (- (investigation-cursor-line) 2))
         (next (max 0 (min (max 0 (- (length entries) 1)) (+ index delta))))
         (at (investigation-line-start (+ next 2))))
    (set-selections (list (list at at)))
    next))

(define (ibuffer-select-buffer name)
  (let loop ((entries (or (get-entry (ibuffer-owner) *ibuffer-entries*) '()))
             (index 0))
    (cond ((null? entries) #f)
          ((let ((row (and (string=? "buffer" (jget (cadar entries) "kind"))
                           (jget (cadar entries) "row"))))
             (and row (string=? name (car row))))
           (let ((at (investigation-line-start (+ index 2))))
             (set-selections (list (list at at))) index))
          (else (loop (cdr entries) (+ index 1))))))

(define (ibuffer-toggle-group)
  (let ((entry (ibuffer-selected-entry)))
    (when (and entry (string=? "group" (jget (cadr entry) "kind")))
      (let* ((id (jget (cadr entry) "id"))
             (collapsed (ibuffer-collapsed-groups)))
        (set! *ibuffer-collapsed*
              (put-entry (ibuffer-owner)
                         (if (member id collapsed)
                             (let loop ((items collapsed) (out '()))
                               (cond ((null? items) (reverse out))
                                     ((string=? id (car items)) (loop (cdr items) out))
                                     (else (loop (cdr items) (cons (car items) out)))))
                             (cons id collapsed))
                         *ibuffer-collapsed*))
        (ibuffer-open)))))

(define (ibuffer-visit)
  (let ((row (ibuffer-selected-row)))
    (if row (begin (switch-buffer (car row)) (set-mode "normal") (car row))
        (ibuffer-toggle-group))))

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

(define (ibuffer-set-grouping name)
  (let ((key (canonical-name name)))
    (unless (get-entry key *ibuffer-group-providers*)
      (error 'unknown-provider "ibuffer grouping provider is unknown"))
    (set! *ibuffer-grouping* (put-entry (ibuffer-owner) key *ibuffer-grouping*))
    (ibuffer-open)))

(define (ibuffer-enter-grouping-mode) (set-mode "ibuffer-grouping"))
(define (ibuffer-cancel-grouping) (set-mode "ibuffer"))
(define (ibuffer-quit)
  (let ((target (get-entry (ibuffer-owner) *ibuffer-return-buffers*)))
    (when (and target (member target (core-buffer-names))) (switch-buffer target))
    (set-mode "normal")))

(define-command "ibuffer" ibuffer-open "Open the interactive buffer list.")
(define-command "ibuffer-next" (lambda () (ibuffer-move 1)) "Move down the buffer list.")
(define-command "ibuffer-prev" (lambda () (ibuffer-move -1)) "Move up the buffer list.")
(define-command "ibuffer-visit" ibuffer-visit "Visit a buffer or toggle a group.")
(define-command "ibuffer-note" ibuffer-note "Open the selected buffer's sidecar note.")
(define-command "ibuffer-investigate" ibuffer-add-to-investigation "Add the selected buffer to the active investigation.")
(define-command "ibuffer-refresh" ibuffer-open "Refresh the buffer list.")
(define-command "ibuffer-grouping-prefix" ibuffer-enter-grouping-mode "Choose an ibuffer grouping provider.")
(define-command "ibuffer-group-workspace" (lambda () (ibuffer-set-grouping "workspace")) "Group by workspace and repository.")
(define-command "ibuffer-group-flat" (lambda () (ibuffer-set-grouping "flat")) "Show a flat buffer list.")
(define-command "ibuffer-group-custom" (lambda () (ibuffer-set-grouping "custom")) "Show graph-backed custom groups.")
(define-command "ibuffer-grouping-cancel" ibuffer-cancel-grouping "Cancel grouping selection.")
(define-command "ibuffer-quit" ibuffer-quit "Leave the buffer list.")

(map-key "extension-leader" "b" "ibuffer")
(map-key "ibuffer" "j" "ibuffer-next")
(map-key "ibuffer" "k" "ibuffer-prev")
(map-key "ibuffer" "\r" "ibuffer-visit")
(map-key "ibuffer" "n" "ibuffer-note")
(map-key "ibuffer" "a" "ibuffer-investigate")
(map-key "ibuffer" "g" "ibuffer-grouping-prefix")
(map-key "ibuffer" "r" "ibuffer-refresh")
(map-key "ibuffer" "q" "ibuffer-quit")
(map-key "ibuffer-grouping" "w" "ibuffer-group-workspace")
(map-key "ibuffer-grouping" "a" "ibuffer-group-flat")
(map-key "ibuffer-grouping" "c" "ibuffer-group-custom")
(map-key "ibuffer-grouping" "escape" "ibuffer-grouping-cancel")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *ibuffer-rows* (remove-key client *ibuffer-rows*))
    (set! *ibuffer-entries* (remove-key client *ibuffer-entries*))
    (set! *ibuffer-grouping* (remove-key client *ibuffer-grouping*))
    (set! *ibuffer-collapsed* (remove-key client *ibuffer-collapsed*))
    (set! *ibuffer-return-buffers* (remove-key client *ibuffer-return-buffers*))))
