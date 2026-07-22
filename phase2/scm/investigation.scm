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
(define *sidecar-note-scopes* '())
(define *sidecar-note-read-provider*
  (list (lambda (key)
          (catch #t
            (lambda ()
              (let ((values (shared-register-get key)))
                (and (pair? values) (car values))))
            (lambda ignored #f)))))
(define *sidecar-note-write-provider*
  (list (lambda (key payload) (shared-register-set key (list payload)))))

(define (investigation-owner) (or (core-current-client) "batch"))

(define (sidecar-note-configure directory)
  (shared-register-configure directory))

(define (set-sidecar-note-storage-providers reader writer)
  (unless (and (procedure? reader) (procedure? writer))
    (error 'wrong-type-arg "sidecar storage providers must be procedures"))
  (set-car! *sidecar-note-read-provider* reader)
  (set-car! *sidecar-note-write-provider* writer)
  #t)

(define (sidecar-note-scope . rest)
  (let ((owner (investigation-owner)))
    (if (null? rest)
        (or (get-entry owner *sidecar-note-scopes*) "workspace")
        (let ((scope (canonical-name (car rest))))
          (unless (member scope '("workspace" "repository" "global"))
            (error 'invalid-note-scope "scope must be workspace, repository, or global"))
          (set! *sidecar-note-scopes* (put-entry owner scope *sidecar-note-scopes*))
          scope))))

(define (set-sidecar-note-scope scope) (sidecar-note-scope scope))

(define (sidecar-note--prefix? prefix text)
  (and (string? prefix) (string? text)
       (<= (string-length prefix) (string-length text))
       (string=? prefix (substring text 0 (string-length prefix)))))

(define (sidecar-note-anchor target)
  (let* ((path (jget target "path"))
         (directory (and (string? path) (path-parent path)))
         (top (and directory (workspace--git directory "rev-parse --show-toplevel")))
         (common (and directory
                      (workspace--git directory
                        "rev-parse --path-format=absolute --git-common-dir")))
         (relative (and top path (sidecar-note--prefix? (string-append top "/") path)
                        (substring path (+ (string-length top) 1)))))
    (list (cons "repository" (or common ""))
          (cons "relativePath" (or relative ""))
          (cons "path" (if relative "" (or path "")))
          (cons "buffer" (or (jget target "buffer") ""))
          (cons "selections"
                (list->vector
                  (map list->vector (or (jget target "selections") '())))))))

(define (sidecar-note-identity target scope)
  (let ((anchor (sidecar-note-anchor target)))
    (when (and (string=? scope "repository")
               (string=? (jget anchor "repository") ""))
      (error 'no-repository "repository-scoped note needs a Git-backed target"))
    (list (cons "scope" scope)
          (cons "owner"
                (cond ((string=? scope "workspace") (workspace-id))
                      ((string=? scope "repository") (jget anchor "repository"))
                      (else "global")))
          (cons "anchor" anchor))))

(define (sidecar-note--hash text)
  (let loop ((bytes (string->list text)) (value 2166136261))
    (if (null? bytes) value
        (loop (cdr bytes)
              (modulo (* (logxor value (char->integer (car bytes))) 16777619)
                      4294967296)))))

(define (sidecar-note-storage-key identity)
  (string-append "kmacs-note-"
                 (number->string (sidecar-note--hash (json-serialize identity)) 16)))

(define (sidecar-note-load identity)
  (let* ((payload ((car *sidecar-note-read-provider*)
                    (sidecar-note-storage-key identity)))
         (record (and (string? payload)
                      (catch #t (lambda () (json-parse payload))
                        (lambda ignored #f)))))
    (if (and (pair? record)
             (equal? identity (jget record "identity"))
             (string? (jget record "text")))
        (jget record "text") "")))

(define (sidecar-note-save-node note)
  (let ((identity (jget note "storageIdentity"))
        (buffer (jget note "buffer")))
    (when (and identity buffer (member buffer (core-buffer-names)))
      (let ((original (core-buffer-name)))
        (switch-buffer buffer)
        ((car *sidecar-note-write-provider*)
          (sidecar-note-storage-key identity)
          (json-serialize (list (cons "identity" identity)
                                (cons "text" (core-buffer-text)))))
        (switch-buffer original)
        #t))))

(define (sidecar-note-save-current)
  (let ((name (core-buffer-name)))
    (let loop ((nodes (investigation-nodes)))
      (cond ((null? nodes) #f)
            ((and (string=? "note" (jget (car nodes) "kind"))
                  (string=? name (jget (car nodes) "buffer")))
             (sidecar-note-save-node (car nodes)))
            (else (loop (cdr nodes)))))))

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

(define (investigation-note id . rest)
  (let* ((target (investigation-node id))
         (scope (if (null? rest) (sidecar-note-scope) (canonical-name (car rest))))
         (existing
           (let loop ((relations (investigation-relations)))
             (cond ((null? relations) #f)
                   ((and (string=? id (jget (car relations) "source"))
                         (string=? "annotates" (jget (car relations) "type"))
                         (let ((note (investigation-node
                                      (jget (car relations) "target"))))
                           (and note (string=? scope (or (jget note "scope") "workspace")))))
                    (investigation-node (jget (car relations) "target")))
                   (else (loop (cdr relations)))))))
    (unless target (error 'unknown-node "note target is unknown"))
    (unless (member scope '("workspace" "repository" "global"))
      (error 'invalid-note-scope "scope must be workspace, repository, or global"))
    (let* ((identity (sidecar-note-identity target scope))
           (note (or existing
                    (let* ((buffer
                             (string-append "*note:" (jget target "id")
                               (if (string=? scope "workspace") "" (string-append ":" scope))
                               "*"))
                           (created (investigation-create-node
                                      "note" (string-append "Notes: " (jget target "label"))
                                      (list (cons "buffer" buffer)
                                            (cons "path" #f)
                                            (cons "selections" '())
                                            (cons "scope" scope)
                                            (cons "storageIdentity" identity)))))
                      (investigation-relate id "annotates" (jget created "id"))
                      created))))
      (let ((buffer (jget note "buffer")))
        (unless (member buffer (core-buffer-names))
          (core-buffer-create buffer (sidecar-note-load (jget note "storageIdentity"))))
        (switch-buffer buffer)
        (set-mode "normal")
        (jget note "id")))))

(define (investigation-note-selected)
  (let ((id (investigation-selected-id))) (and id (investigation-note id))))

(define (investigation-note-current-buffer)
  (let* ((node (investigation-ensure-buffer-node (core-buffer-name) (core-buffer-path))))
    (investigation-note (jget node "id"))))

(define (investigation-note-current-buffer-scoped scope)
  (let* ((node (investigation-ensure-buffer-node (core-buffer-name) (core-buffer-path))))
    (investigation-note (jget node "id") scope)))

(define (sidecar-note-open scope)
  (unless (member scope '("workspace" "repository" "global"))
    (error 'invalid-note-scope "scope must be workspace, repository, or global"))
  (investigation-note-current-buffer-scoped scope))

(define (investigation--json-value value)
  (cond ((or (string? value) (number? value) (boolean? value)
             (eq? value 'null)) value)
        ((vector? value)
         (list->vector (map investigation--json-value (vector->list value))))
        ((null? value) (vector))
        ((and (list? value)
              (all? (lambda (entry)
                      (and (pair? entry) (string? (car entry)))) value))
         (map (lambda (entry)
                (cons (car entry) (investigation--json-value (cdr entry)))) value))
        ((list? value) (list->vector (map investigation--json-value value)))
        (else (canonical-name value))))

(define (investigation-export-node node)
  (let ((anchor (and (jget node "path") (sidecar-note-anchor node))))
    (investigation--json-value
      (if anchor (append node (list (cons "anchor" anchor))) node))))

(define (investigation-export . rest)
  (let ((root (if (null? rest) (investigation-active-root) (car rest))))
    (unless (and root (investigation-node root))
      (error 'unknown-node "investigation root is unknown"))
    (let ((reachable (map cadr (investigation-flatten root))))
      (json-serialize
        (list (cons "version" 1)
              (cons "root" root)
              (cons "nodes"
                    (list->vector
                      (map (lambda (id) (investigation-export-node
                                          (investigation-node id))) reachable)))
              (cons "relations"
                    (list->vector
                      (map investigation--json-value
                        (investigation-filter
                          (lambda (relation)
                            (and (member (jget relation "source") reachable)
                                 (member (jget relation "target") reachable)))
                          (investigation-relations))))))))))

(define (investigation--drop-fields object fields)
  (investigation-filter
    (lambda (entry) (not (member (car entry) fields))) object))

(define (investigation--runtime-value key value)
  (if (and (string=? key "selections") (vector? value))
      (map (lambda (selection)
             (if (vector? selection) (vector->list selection) selection))
           (vector->list value))
      value))

(define (investigation--recover-path anchor fallback)
  (let ((repository (and (pair? anchor) (jget anchor "repository")))
        (relative (and (pair? anchor) (jget anchor "relativePath")))
        (root (workspace-primary-root)))
    (if (and (string? repository) (not (string=? repository ""))
             (string? relative) (not (string=? relative "")) root
             (string=? repository
               (or (workspace--git root
                     "rev-parse --path-format=absolute --git-common-dir") "")))
        (let ((top (workspace--git root "rev-parse --show-toplevel")))
          (if top (string-append top "/" relative) fallback))
        fallback)))

(define (investigation-import payload)
  (let* ((document (if (string? payload) (json-parse payload) payload))
         (nodes (jget document "nodes"))
         (relations (jget document "relations"))
         (old-root (jget document "root")))
    (unless (and (= 1 (jget document "version"))
                 (vector? nodes) (vector? relations) (string? old-root))
      (error 'invalid-investigation "unsupported investigation document"))
    (let ((mapping '()))
      (for-each
        (lambda (saved)
          (let* ((old-id (jget saved "id"))
                 (kind (jget saved "kind"))
                 (label (jget saved "label"))
                 (anchor (jget saved "anchor"))
                 (metadata
                   (map (lambda (entry)
                          (cons (car entry)
                            (if (string=? (car entry) "path")
                                (investigation--recover-path anchor (cdr entry))
                                (investigation--runtime-value (car entry) (cdr entry)))))
                        (investigation--drop-fields saved '("id" "kind" "label" "anchor"))))
                 (created (investigation-create-node kind label metadata)))
            (set! mapping (put-entry old-id (jget created "id") mapping))))
        (vector->list nodes))
      (for-each
        (lambda (relation)
          (let ((source (get-entry (jget relation "source") mapping))
                (target (get-entry (jget relation "target") mapping)))
            (when (and source target)
              (investigation-relate source (jget relation "type") target
                                    (or (jget relation "metadata") '())))))
        (vector->list relations))
      (let ((root (get-entry old-root mapping)))
        (unless root (error 'invalid-investigation "root was not imported"))
        (investigation-set-active root)
        root))))

(define (investigation-storage-identity label scope)
  (let* ((advertisement (workspace-current-advertisement))
         (repository (or (jget advertisement "repository") "")))
    (when (and (string=? scope "repository") (string=? repository ""))
      (error 'no-repository "repository-scoped investigation needs a Git workspace"))
    (list (cons "scope" scope)
          (cons "owner" (cond ((string=? scope "workspace") (workspace-id))
                              ((string=? scope "repository") repository)
                              (else "global")))
          (cons "label" label))))

(define (investigation-storage-key identity)
  (string-append "kmacs-investigation-"
    (number->string (sidecar-note--hash (json-serialize identity)) 16)))

(define (investigation-save scope)
  (unless (member scope '("workspace" "repository" "global"))
    (error 'invalid-investigation-scope scope))
  (let* ((root (investigation-active-root))
         (node (and root (investigation-node root))))
    (unless node (error 'unknown-node "no active investigation"))
    (let* ((identity (investigation-storage-identity (jget node "label") scope))
           (payload (json-serialize
                      (list (cons "identity" identity)
                            (cons "investigation" (json-parse
                                                    (investigation-export)))))))
      ((car *sidecar-note-write-provider*)
        (investigation-storage-key identity) payload)
      identity)))

(define (investigation-load label scope)
  (unless (member scope '("workspace" "repository" "global"))
    (error 'invalid-investigation-scope scope))
  (let* ((identity (investigation-storage-identity label scope))
         (payload ((car *sidecar-note-read-provider*)
                   (investigation-storage-key identity)))
         (record (and (string? payload) (json-parse payload))))
    (unless (and (pair? record) (equal? identity (jget record "identity")))
      (error 'investigation-not-found label))
    (investigation-import (json-serialize (jget record "investigation")))))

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
(define-command "sidecar-note-scoped" sidecar-note-open
  "Open a workspace, repository, or global sidecar note for the current buffer.")
(define-command "sidecar-note-save" sidecar-note-save-current "Persist the current sidecar note.")
(define-command "investigation-refresh" investigation-open "Refresh the investigation tree.")
(define-command "investigation-save" investigation-save
  "Persist the active investigation in workspace, repository, or global scope.")
(define-command "investigation-load" investigation-load
  "Load a named persistent investigation from an explicit scope.")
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
    (set! *sidecar-note-scopes* (remove-key client *sidecar-note-scopes*))
    (set! *investigation-return-buffers*
          (remove-key client *investigation-return-buffers*))))

(add-hook "request-complete" sidecar-note-save-current)
