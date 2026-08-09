;;; LSP protocol state machine (DESIGN §6). The transport (spawn-frame-job),
;;; framing (lsp-frame), JSON (json), and coordinates (lsp-position) are each
;;; separate; this module owns the protocol itself: the handshake, request and
;;; response correlation, buffer synchronization, and the diagnostics store. It
;;; is all Scheme policy over the byte transport, so the core stays
;;; language-agnostic. Full-text sync;
;;; diagnostics stored per uri and read on demand; common server->client
;;; configuration, workspace-folder, registration, and progress requests are
;;; answered explicitly. Definition, hover, references, and workspace symbols
;;; (including picker presentation) are present. Multiple roots may each own a
;;; server for one filetype; buffer-local requests choose the longest matching
;;; root and workspace-symbol requests fan out and merge. Incremental sync and
;;; workspace edits are later layers (see lsp-plan.md).
;;;
;;; JSON shape reminder (json.scm): objects are alists of ("key" . value),
;;; arrays are vectors, null is 'null.

(define *lsp-by-ft* '())                ; filetype -> connection ids (newest first)
(define *lsp-servers* '())              ; filetype -> server command
(define *lsp-state* '())                ; connection id -> state alist
(define *lsp-configuration* '())        ; section -> JSON-compatible value
(define *lsp-format-options* '())       ; filetype -> FormattingOptions object

(define (lsp-set-configuration section value)
  (set! *lsp-configuration*
        (put-entry (canonical-name section) value *lsp-configuration*))
  value)

(define (lsp-configuration section)
  (or (get-entry (canonical-name section) *lsp-configuration*) 'null))

(define (lsp-set-format-options ft tab-size insert-spaces)
  (unless (and (string? ft) (integer? tab-size) (> tab-size 0)
               (boolean? insert-spaces))
    (error 'wrong-type-arg
           "format options require filetype, positive tab size, and boolean"))
  (let ((options (list (cons "tabSize" tab-size)
                       (cons "insertSpaces" insert-spaces))))
    (set! *lsp-format-options*
          (put-entry ft options *lsp-format-options*))
    options))

(define (lsp-format-options ft)
  (or (get-entry ft *lsp-format-options*)
      (list (cons "tabSize" 4) (cons "insertSpaces" #t))))

;; --- json navigation --------------------------------------------------------
(define (jget object key)
  (and (pair? object) (let ((entry (assoc key object))) (and entry (cdr entry)))))

(define (jref object . keys)             ; nested lookup: (jref msg "params" "uri")
  (let loop ((current object) (remaining keys))
    (if (or (null? remaining) (not current))
        current
        (loop (jget current (car remaining)) (cdr remaining)))))

;; --- per-connection state (a mutable alist held in *lsp-state*) --------------
(define (lsp-connection id) (get-entry id *lsp-state*))
(define (lsp-get id key)
  (let ((state (lsp-connection id))) (and state (get-entry key state))))
(define (lsp-put! id key value)
  (let ((state (lsp-connection id)))
    (when state (set! *lsp-state* (put-entry id (put-entry key value state) *lsp-state*)))))

(define (lsp-ids-of ft) (or (get-entry ft *lsp-by-ft*) '()))

;; Route a buffer-local request to the server whose root is the longest path
;; prefix. A non-file buffer falls back to the most recently started instance.
(define (lsp-id-of ft)
  (let ((ids (lsp-ids-of ft))
        (path (core-buffer-path)))
    (if (or (null? ids) (not path))
        (and (pair? ids) (car ids))
        (let loop ((rest ids) (best #f) (best-length -1))
          (if (null? rest)
              (or best (car ids))
              (let* ((id (car rest))
                     (root (normalize-root (or (lsp-get id "root") "/"))))
                (if (and (path-under-root? path root)
                         (> (string-length root) best-length))
                    (loop (cdr rest) id (string-length root))
                    (loop (cdr rest) best best-length))))))))

;; --- framed send ------------------------------------------------------------
(define (lsp-send id message)
  (let ((payload (json-serialize message)))
    (job-write id (string-append "Content-Length: " (number->string (string-length payload))
                                 "\r\n\r\n" payload))))

(define (lsp-notify id method params)
  (lsp-send id (list (cons "jsonrpc" "2.0") (cons "method" method) (cons "params" params))))

(define (lsp-request id method params k)
  (let ((rid (or (lsp-get id "next-id") 1)))
    (lsp-put! id "next-id" (+ rid 1))
    (lsp-put! id "pending" (put-entry rid k (or (lsp-get id "pending") '())))
    (lsp-send id (list (cons "jsonrpc" "2.0") (cons "id" rid)
                       (cons "method" method) (cons "params" params)))
    rid))

;; --- incoming dispatch (payload already parsed, or the symbol 'closed) -------
(define (lsp-on-message id message)
  (cond
    ((eq? message 'closed)
     (set! *lsp-state* (remove-key id *lsp-state*)))
    ;; a response to one of our requests -> fire the stored continuation
    ((and (jget message "id") (or (assoc "result" message) (assoc "error" message)))
     (let* ((rid (jget message "id"))
            (pending (or (lsp-get id "pending") '()))
            (k (get-entry rid pending)))
       (when k
         (lsp-put! id "pending" (remove-key rid pending))
         (k (jget message "result")))))
    ;; the server publishes diagnostics -> store them per uri
    ((equal? (jget message "method") "textDocument/publishDiagnostics")
     (let* ((params (jget message "params"))
            (uri (jget params "uri"))
            (diagnostics (jget params "diagnostics"))
            (version (or (jget params "version")
                         (get-entry uri (or (lsp-get id "synced") '()))))
            (text (get-entry uri (or (lsp-get id "synced-text") '()))))
       ;; Retain the text/version coordinate space in which these positions
       ;; were published. Rendering can then forward-map them through the
       ;; buffer's exact content-bearing change stream.
       (lsp-put! id "diags"
                 (put-entry uri (list version text diagnostics)
                            (or (lsp-get id "diags") '())))
       (core-view-changed)))
    ;; Server-driven edits (commonly following executeCommand) use the exact
    ;; same normalization and atomic changeset boundary as rename/actions.
    ((and (jget message "id")
          (equal? (jget message "method") "workspace/applyEdit"))
     (let ((applied
             (catch #t
               (lambda ()
                 (lsp-apply-workspace-edit id "lsp-server"
                                           (jref message "params" "edit"))
                 #t)
               (lambda failure #f))))
       (lsp-send id
         (list (cons "jsonrpc" "2.0") (cons "id" (jget message "id"))
               (cons "result" (list (cons "applied" applied)))))))
    ((and (jget message "id")
          (equal? (jget message "method") "workspace/configuration"))
     (let ((items (or (jref message "params" "items") (vector))))
       (lsp-send id
         (list (cons "jsonrpc" "2.0") (cons "id" (jget message "id"))
               (cons "result"
                     (list->vector
                       (map (lambda (item)
                              (lsp-configuration (or (jget item "section") "")))
                            (vector->list items))))))))
    ((and (jget message "id")
          (equal? (jget message "method") "workspace/workspaceFolders"))
     (let ((roots (let ((root (lsp-get id "root")))
                    (if root (list root) (workspace-roots)))))
       (lsp-send id
         (list (cons "jsonrpc" "2.0") (cons "id" (jget message "id"))
               (cons "result"
                     (list->vector
                       (map (lambda (root)
                              (list (cons "uri" (string-append "file://" root))
                                    (cons "name" (path-basename root))))
                            roots)))))))
    ((and (jget message "id")
          (equal? (jget message "method") "workspace/inlayHint/refresh"))
     (lsp-send id (list (cons "jsonrpc" "2.0") (cons "id" (jget message "id"))
                        (cons "result" 'null)))
     ;; Reply before issuing follow-up requests. A peer may serialize request
     ;; handling and refuse to process our hints until its refresh completes.
     (lsp-refresh-inlay-hints id))
    ((and (jget message "id")
          (member (jget message "method")
                  '("client/registerCapability" "client/unregisterCapability"
                    "window/workDoneProgress/create")))
     (lsp-send id (list (cons "jsonrpc" "2.0") (cons "id" (jget message "id"))
                        (cons "result" 'null))))
    ;; Unknown requests get the JSON-RPC Method not found response instead of a
    ;; successful null, so servers can distinguish unsupported capabilities.
    ((and (jget message "id") (jget message "method"))
     (lsp-send id
       (list (cons "jsonrpc" "2.0") (cons "id" (jget message "id"))
             (cons "error" (list (cons "code" -32601)
                                  (cons "message" "Method not found"))))))
    (else #f)))

;; --- lifecycle --------------------------------------------------------------
(define (lsp-register-server ft command)
  (set! *lsp-servers* (put-entry ft command *lsp-servers*))
  ft)

(define (lsp-uri)
  (string-append "file://" (or (core-buffer-path) (core-buffer-name))))

;; spawn + initialize the server for a filetype; returns the connection id. The
;; command is explicit and this is trusted-only, so a confined client cannot
;; launch an arbitrary binary — the editor starts servers, agents consume them.
;; the frame layer hands us raw payload strings and the symbol 'closed; parse
;; JSON here so lsp-on-message works on scheme data
(define (lsp-receive id payload)
  (lsp-on-message id (if (eq? payload 'closed) 'closed (json-parse payload))))

(define (lsp-start ft command root)
  (let ((id #f))
    (set! id (spawn-frame-job command (lambda (payload) (lsp-receive id payload))))
    (set! *lsp-state*
          (put-entry id
                     (list (cons "next-id" 1) (cons "pending" '())
                           (cons "diags" '()) (cons "hints" '())
                           (cons "hint-generations" '()) (cons "synced" '())
                           (cons "synced-text" '())
                           (cons "ready" #f) (cons "root" root)
                           (cons "encoding" "utf-16"))
                     *lsp-state*))
    (set! *lsp-by-ft* (put-entry ft (cons id (lsp-ids-of ft)) *lsp-by-ft*))
    (lsp-request id "initialize"
      (list (cons "processId" 'null)
            (cons "rootUri" (string-append "file://" root))
            ;; offer utf-8 first (modern default; then byte columns need no
            ;; conversion). A server that falls back to utf-16 is recorded and
            ;; lsp-position converts per line.
            (cons "capabilities"
              (list
                (cons "general"
                  (list (cons "positionEncodings" (vector "utf-8" "utf-16"))))
                (cons "textDocument"
                  (list (cons "inlayHint"
                    (list (cons "dynamicRegistration" #f))))))))
      (lambda (result)
        (lsp-put! id "caps" (jget result "capabilities"))
        (lsp-put! id "encoding" (or (jref result "capabilities" "positionEncoding") "utf-16"))
        (let ((sync (jref result "capabilities" "textDocumentSync")))
          (lsp-put! id "sync-kind"
                    (cond ((number? sync) sync)
                          ((pair? sync) (or (jget sync "change") 1))
                          (else 1))))
        (lsp-notify id "initialized" '())
        (lsp-put! id "ready" #t)))
    id))

;; Whether the instance that would SERVE a request is ready -- not whether
;; every instance is.
;;
;; This asked for all of them, which reads as the stricter and safer answer and
;; is neither: a request routes to one instance through `lsp-id-of`, so the
;; other instances' readiness is not a precondition for anything. What it
;; actually did was let one dead instance poison a filetype permanently. A
;; server that fails to spawn -- the ordinary case on a machine where it is not
;; installed -- leaves an entry that is never ready, so every later instance
;; for that filetype, however healthy, was reported as not ready and every
;; request refused. Installing the server and restarting did not help; only
;; restarting the editor did.
(define (lsp-ready? ft)
  (let ((id (lsp-id-of ft)))
    (and id (lsp-get id "ready") #t)))

(define (lsp-encoding ft)
  (let ((id (lsp-id-of ft))) (and id (lsp-get id "encoding"))))

;; Shutting down is a courtesy to a server that is listening, and must not be a
;; precondition for forgetting one that is not. Asking a dead job to shut down
;; raises, and the raise used to escape before the mapping was cleared -- so
;; the instance that could not be stopped was also the one that could never be
;; removed, and `lsp-restart` could not restart anything.
(define (lsp-stop ft)
  (let ((ids (lsp-ids-of ft)))
    (and (pair? ids)
         (begin
           (for-each
             (lambda (id)
               (catch #t
                 (lambda ()
                   (lsp-request id "shutdown" 'null
                     (lambda (result) (lsp-notify id "exit" 'null) (job-kill id))))
                 (lambda failure
                   ;; already gone: make sure the job is too, and carry on
                   (catch #t (lambda () (job-kill id)) (lambda ignored #f)))))
             ids)
           (set! *lsp-by-ft* (remove-key ft *lsp-by-ft*))
           #t))))

;; --- buffer sync ------------------------------------------------------------
(define (lsp-open ft)
  (let ((id (lsp-id-of ft)))
    (and id
         (let ((uri (lsp-uri)) (version (core-buffer-version)))
           (lsp-notify id "textDocument/didOpen"
             (list (cons "textDocument"
               (list (cons "uri" uri) (cons "languageId" ft)
                     (cons "version" version) (cons "text" (core-buffer-text))))))
           (lsp-put! id "synced" (put-entry uri version (or (lsp-get id "synced") '())))
           (lsp-put! id "synced-text"
                     (put-entry uri (core-buffer-text)
                                (or (lsp-get id "synced-text") '())))
           #t))))

(define (lsp-position-json position)
  (list (cons "line" (car position)) (cons "character" (cadr position))))

(define (lsp-replace-bytes text start end replacement)
  (string-append (substring text 0 start) replacement
                 (substring text end (string-length text))))

;; Turn native transactions into sequential LSP edits. Native coordinates in
;; one transaction all address its pre-transaction snapshot, while LSP applies
;; contentChanges in order, so shift later coordinates as earlier replacements
;; are replayed into `text`.
(define (lsp-incremental-changes base-text transactions encoding)
  (let transaction-loop ((rest transactions) (text base-text) (out '()))
    (if (null? rest)
        (list (list->vector (reverse out)) text)
        (let edit-loop ((edits (cadddr (car rest))) (current text)
                        (shift 0) (changes out))
          (if (null? edits)
              (transaction-loop (cdr rest) current changes)
              (let* ((edit (car edits))
                     (start (+ (car edit) shift))
                     (end (+ (cadr edit) shift))
                     (replacement (caddr edit))
                     (start-position (lsp-position-of-byte current start encoding))
                     (end-position (lsp-position-of-byte current end encoding))
                     (next (lsp-replace-bytes current start end replacement)))
                (edit-loop
                  (cdr edits) next
                  (+ shift (- (core-byte-length replacement) (- end start)))
                  (cons (list
                          (cons "range"
                            (list (cons "start" (lsp-position-json start-position))
                                  (cons "end" (lsp-position-json end-position))))
                          (cons "text" replacement))
                        changes))))))))

(define (lsp-contiguous-changes? base-version transactions current-version)
  (let loop ((rest transactions) (expected (+ base-version 1)))
    (if (null? rest)
        (= (- expected 1) current-version)
        (and (= (car (car rest)) expected)
             (loop (cdr rest) (+ expected 1))))))

(define (lsp-sync ft)
  (let ((id (lsp-id-of ft)))
    (and id
         (let* ((uri (lsp-uri)) (version (core-buffer-version))
                (old-version (get-entry uri (or (lsp-get id "synced") '())))
                (old-text (get-entry uri (or (lsp-get id "synced-text") '())))
                (transactions (and old-version (core-changes-since old-version))))
           (if (and old-version (= old-version version))
               #t
               (let* ((incremental?
                        (and (= (or (lsp-get id "sync-kind") 1) 2)
                             old-text
                             (lsp-contiguous-changes? old-version transactions version)))
                      (built (and incremental?
                                  (lsp-incremental-changes
                                    old-text transactions
                                    (or (lsp-get id "encoding") "utf-16"))))
                      (content-changes
                        (if built (car built)
                            (vector (list (cons "text" (core-buffer-text)))))))
                 (lsp-notify id "textDocument/didChange"
                   (list (cons "textDocument"
                           (list (cons "uri" uri) (cons "version" version)))
                         (cons "contentChanges" content-changes)))
                 (lsp-put! id "synced"
                           (put-entry uri version (or (lsp-get id "synced") '())))
                 (lsp-put! id "synced-text"
                           (put-entry uri (core-buffer-text)
                                      (or (lsp-get id "synced-text") '())))
                 ;; An explicit first hint request opts this URI into refresh.
                 ;; didChange and the follow-up request share the ordered
                 ;; process pipe, so the server computes against this version.
                 (when (get-entry uri (or (lsp-get id "hints") '()))
                   (lsp-inlay-hints ft))
                 #t))))))

;; --- cursor position + location parsing -------------------------------------
;; the current cursor as an LSP position, converting the primary selection's
;; start byte to (line character) under the negotiated encoding
(define (lsp-cursor-params ft)
  (let* ((id (lsp-id-of ft))
         (encoding (or (and id (lsp-get id "encoding")) "utf-16"))
         (offset (car (car (selection-ranges))))
         (position (lsp-position-of-byte (core-buffer-text) offset encoding)))
    (list (cons "textDocument" (list (cons "uri" (lsp-uri))))
          (cons "position" (list (cons "line" (car position))
                                 (cons "character" (cadr position)))))))

(define (lsp-uri->path uri)
  (if (and (string? uri) (> (string-length uri) 7)
           (string=? (substring uri 0 7) "file://"))
      (substring uri 7) uri))

;; a Location or LocationLink -> (path line character), 0-based, or #f
(define (lsp-location->list location)
  (let ((uri (or (jget location "uri") (jget location "targetUri"))))
    (and uri
         (let ((range (or (jget location "range") (jget location "targetRange"))))
           (list (lsp-uri->path uri)
                 (jref range "start" "line")
                 (jref range "start" "character"))))))

(define (lsp-locations->list result)
  (cond ((vector? result)
         (let loop ((items (vector->list result)) (out '()))
           (if (null? items) (reverse out)
               (let ((location (lsp-location->list (car items))))
                 (loop (cdr items) (if location (cons location out) out))))))
        ((pair? result) (let ((one (lsp-location->list result))) (if one (list one) '())))
        (else '())))

;; --- requests: definition, references, hover --------------------------------
(define (lsp-definition ft k)
  (let ((id (lsp-id-of ft)))
    (and id
         (begin
           (lsp-request id "textDocument/definition" (lsp-cursor-params ft)
             (lambda (result)
               (k (cond ((and (vector? result) (> (vector-length result) 0))
                         (lsp-location->list (vector-ref result 0)))
                        ((pair? result) (lsp-location->list result))
                        (else #f)))))
           #t))))

(define (lsp-references ft k)
  (let ((id (lsp-id-of ft)))
    (and id
         (begin
           (lsp-request id "textDocument/references"
             (append (lsp-cursor-params ft)
                     (list (cons "context" (list (cons "includeDeclaration" #t)))))
             (lambda (result) (k (lsp-locations->list result))))
           #t))))

(define (lsp-definition-jump ft)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (version (core-buffer-version))
        (text (core-buffer-text))
        (source (or (core-buffer-path) (core-buffer-name))))
    (lsp-definition ft
      (lambda (location)
        (when location
          (lsp-picker-goto client ft location source version text))))))

(define (lsp-hover-text contents)         ; string | {kind,value} | array of those
  (cond ((string? contents) contents)
        ((vector? contents)
         (apply string-append
                (map (lambda (part) (string-append (lsp-hover-text part) "\n"))
                     (vector->list contents))))
        ((pair? contents) (or (jget contents "value") ""))
        (else "")))

(define (lsp-hover ft k)
  (let ((id (lsp-id-of ft)))
    (and id
         (begin
           (lsp-request id "textDocument/hover" (lsp-cursor-params ft)
             (lambda (result)
               (k (and (pair? result)
                       (let ((text (lsp-hover-text (jget result "contents"))))
                         (and (> (string-length text) 0) text))))))
           #t))))

;; High-level hover presentation.  The raw callback form remains useful to
;; extensions and agents; this form feeds the ordinary Scheme-owned message
;; stream that every viewer already renders.
(define (lsp-hover-message ft)
  (let ((client (or (core-current-client) "batch")))
    (lsp-hover ft
      (lambda (text)
        (message-for client (or text "no hover information"))))))

;; --- inlay hints -----------------------------------------------------------
;; Hints are version-stamped virtual text. They never enter the buffer or its
;; history; rendering forward-maps their published positions through ordinary
;; transactions, exactly like diagnostics and proposal anchors.
(define (lsp-inlay-label label)
  (cond ((string? label) label)
        ((vector? label)
         (apply string-append
                (map (lambda (part) (or (jget part "value") ""))
                     (vector->list label))))
        (else "")))

(define (lsp-request-inlay-hints id uri version text)
  (let* ((generation (+ 1 (or (get-entry uri
                                    (or (lsp-get id "hint-generations") '()))
                               0)))
         (encoding (or (lsp-get id "encoding") "utf-16"))
         (end (lsp-position-of-byte text (core-byte-length text) encoding)))
    (lsp-put! id "hint-generations"
      (put-entry uri generation (or (lsp-get id "hint-generations") '())))
    (lsp-request id "textDocument/inlayHint"
      (list (cons "textDocument" (list (cons "uri" uri)))
            (cons "range"
                  (list (cons "start" (list (cons "line" 0)
                                            (cons "character" 0)))
                        (cons "end" (list (cons "line" (car end))
                                          (cons "character" (cadr end)))))))
      (lambda (result)
        (when (= generation
                 (or (get-entry uri
                       (or (lsp-get id "hint-generations") '())) 0))
          (lsp-put! id "hints"
            (put-entry uri (list version text result)
                       (or (lsp-get id "hints") '())))
          (core-view-changed))))
    #t))

(define (lsp-inlay-hints ft)
  (let ((id (lsp-id-of ft)))
    (and id
         (lsp-request-inlay-hints id (lsp-uri) (core-buffer-version)
                                  (core-buffer-text)))))

(define (lsp-refresh-inlay-hints id)
  (for-each
    (lambda (entry)
      (let* ((uri (car entry))
             (version (get-entry uri (or (lsp-get id "synced") '())))
             (text (get-entry uri (or (lsp-get id "synced-text") '()))))
        (when (and version text)
          (lsp-request-inlay-hints id uri version text))))
    (or (lsp-get id "hints") '()))
  #t)

(define (lsp-forward-inlay-hints id record)
  (let ((version (car record)) (text (cadr record)) (hints (caddr record)))
    (if (not (vector? hints)) '()
        (let ((encoding (or (lsp-get id "encoding") "utf-16"))
              (changes (and version (not (= version (core-buffer-version)))
                            (core-changes-since version))))
          (map
            (lambda (hint)
              (let* ((position (jget hint "position"))
                     (old-byte (lsp-byte-of-position
                                 text (jget position "line")
                                 (jget position "character") encoding))
                     (mapped (if changes
                                 (proposal-rebase-overlay
                                   (list old-byte old-byte "") changes)
                                 (list old-byte old-byte "" #f))))
                (list (car mapped) (lsp-inlay-label (jget hint "label"))
                      (or (jget hint "kind") 1))))
            (vector->list hints))))))

(define (lsp-current-inlay-hints)
  (let ((uri (lsp-uri)))
    (let loop ((states *lsp-state*))
      (if (null? states) '()
          (let* ((id (caar states))
                 (record (get-entry uri (or (get-entry "hints" (cdr (car states))) '()))))
            (if record (lsp-forward-inlay-hints id record)
                (loop (cdr states))))))))

;; --- completion ------------------------------------------------------------
(define (lsp-completion-byte? byte)
  (or (and (>= byte 48) (<= byte 57))
      (and (>= byte 65) (<= byte 90))
      (and (>= byte 97) (<= byte 122))
      (= byte 95)))

(define (lsp-completion-start text cursor)
  (let loop ((i cursor))
    (if (and (> i 0) (lsp-completion-byte? (char->integer (string-ref text (- i 1)))))
        (loop (- i 1)) i)))

(define (lsp-completion-items result)
  (let ((items (cond ((vector? result) result)
                     ((pair? result) (jget result "items"))
                     (else #f))))
    (if (not (vector? items)) '()
        (let loop ((rest (vector->list items)) (out '()))
          (if (null? rest) (reverse out)
              (let* ((item (car rest))
                     (label (jget item "label"))
                     (text-edit (jget item "textEdit"))
                     (replacement (or (and text-edit (jget text-edit "newText"))
                                      (jget item "insertText") label)))
                (loop (cdr rest)
                      (if (and (string? label) (string? replacement))
                          (cons (list label replacement) out) out))))))))

;; Capture everything the generic completion menu needs before the asynchronous
;; response: client ownership plus the exact buffer/version/range. A late reply
;; may still display, but completion-choose will reject it as stale.
(define (lsp-completion ft)
  (let ((id (lsp-id-of ft)))
    (and id
         (let* ((client (or (core-current-client) "batch"))
                (buffer (core-buffer-name))
                (version (core-buffer-version))
                (text (core-buffer-text))
                (cursor (car (car (selection-ranges))))
                (start (lsp-completion-start text cursor))
                (query (substring text start cursor))
                (params (lsp-cursor-params ft)))
           (lsp-request id "textDocument/completion" params
             (lambda (result)
               (open-completion-for client buffer version
                                    (lsp-completion-items result)
                                    start cursor query (core-byte-length text))))
           #t))))

;; --- WorkspaceEdit + rename ------------------------------------------------
(define (lsp-text-edits text edits encoding)
  (if (not (vector? edits)) '()
      (map
        (lambda (edit)
          (let ((start (jget (jget edit "range") "start"))
                (end (jget (jget edit "range") "end")))
            (list
              (lsp-byte-of-position text (jget start "line")
                                    (jget start "character") encoding)
              (lsp-byte-of-position text (jget end "line")
                                    (jget end "character") encoding)
              (or (jget edit "newText") ""))))
        (vector->list edits))))

;; Normalize both WorkspaceEdit encodings directly into the native changeset
;; shape. Opening targets is resource policy already provided by open-file; the
;; original active buffer is restored before publishing the atomic changeset.
(define (lsp-workspace-edit-entries id workspace-edit)
  (let ((encoding (or (lsp-get id "encoding") "utf-16"))
        (original (core-buffer-name))
        (document-changes (and (pair? workspace-edit)
                               (jget workspace-edit "documentChanges")))
        (changes (and (pair? workspace-edit) (jget workspace-edit "changes"))))
    (define (entry uri edits requested-version)
      (let* ((path (lsp-uri->path uri))
             (name (open-file path))
             (text (core-buffer-text))
             (synced (get-entry uri (or (lsp-get id "synced") '())))
             (base (if (integer? requested-version) requested-version
                       (or synced (core-buffer-version)))))
        (list name base (lsp-text-edits text edits encoding))))
    (let ((result
            (cond
              ((vector? document-changes)
               (map (lambda (change)
                      (let ((document (jget change "textDocument")))
                        (entry (jget document "uri") (jget change "edits")
                               (jget document "version"))))
                    (vector->list document-changes)))
              ((pair? changes)
               (map (lambda (binding) (entry (car binding) (cdr binding) #f)) changes))
              (else '()))))
      (core-buffer-switch original)
      result)))

(define (lsp-apply-workspace-edit id author workspace-edit)
  (let ((entries (lsp-workspace-edit-entries id workspace-edit)))
    (and (pair? entries) (apply-changeset author entries))))

(define (lsp-apply-document-edits id author buffer version text result)
  (let ((edits (lsp-text-edits text result
                 (or (lsp-get id "encoding") "utf-16"))))
    (and (pair? edits)
         (apply-changeset author (list (list buffer version edits))))))

(define (lsp-format ft)
  (let ((id (lsp-id-of ft)))
    (and id
         (let ((uri (lsp-uri))
               (buffer (core-buffer-name))
               (version (core-buffer-version))
               (text (core-buffer-text)))
           (lsp-request id "textDocument/formatting"
             (list (cons "textDocument" (list (cons "uri" uri)))
                   (cons "options" (lsp-format-options ft)))
             (lambda (result)
               (lsp-apply-document-edits
                 id "lsp-format" buffer version text result)))
           #t))))

(define (lsp-range-format ft)
  (let ((id (lsp-id-of ft)))
    (and id
         (let* ((uri (lsp-uri))
                (buffer (core-buffer-name))
                (version (core-buffer-version))
                (text (core-buffer-text))
                (encoding (or (lsp-get id "encoding") "utf-16"))
                (selection (car (selection-ranges)))
                (start (lsp-position-of-byte text (car selection) encoding))
                (end (lsp-position-of-byte text (cadr selection) encoding)))
           (lsp-request id "textDocument/rangeFormatting"
             (list (cons "textDocument" (list (cons "uri" uri)))
                   (cons "range" (list (cons "start" (lsp-position-json start))
                                       (cons "end" (lsp-position-json end))))
                   (cons "options" (lsp-format-options ft)))
             (lambda (result)
               (lsp-apply-document-edits
                 id "lsp-range-format" buffer version text result)))
           #t))))

(define (lsp-rename ft new-name)
  (let ((id (lsp-id-of ft)))
    (and id
         (begin
           (lsp-request id "textDocument/rename"
             (append (lsp-cursor-params ft) (list (cons "newName" new-name)))
             (lambda (result)
               (lsp-apply-workspace-edit id "lsp-rename" result)))
           #t))))

;; --- code actions ----------------------------------------------------------
(define (lsp-raw-diagnostics id uri)
  (let ((record (get-entry uri (or (lsp-get id "diags") '()))))
    (if (and (pair? record) (vector? (caddr record))) (caddr record) (vector))))

(define (lsp-code-actions ft k)
  (let ((id (lsp-id-of ft)))
    (and id
         (let* ((uri (lsp-uri))
                (encoding (or (lsp-get id "encoding") "utf-16"))
                (range (car (selection-ranges)))
                (text (core-buffer-text))
                (start (lsp-position-of-byte text (car range) encoding))
                (end (lsp-position-of-byte text (cadr range) encoding)))
           (lsp-request id "textDocument/codeAction"
             (list (cons "textDocument" (list (cons "uri" uri)))
                   (cons "range"
                     (list (cons "start" (lsp-position-json start))
                           (cons "end" (lsp-position-json end))))
                   (cons "context"
                     (list (cons "diagnostics" (lsp-raw-diagnostics id uri)))))
             (lambda (result)
               (k (if (vector? result)
                      (map (lambda (action)
                             (cons (or (jget action "title") "action") action))
                           (vector->list result))
                      '()))))
           #t))))

(define (lsp-run-command id command)
  (lsp-request id "workspace/executeCommand"
    (list (cons "command" (jget command "command"))
          (cons "arguments" (or (jget command "arguments") (vector))))
    (lambda result #t)))

(define (lsp-apply-action ft action)
  (let ((id (lsp-id-of ft))
        (edit (jget action "edit"))
        (command (jget action "command")))
    (when (and id edit) (lsp-apply-workspace-edit id "code-action" edit))
    (when (and id command)
      (lsp-run-command id (if (string? command) action command)))
    #t))

(define (lsp-code-action-picker ft)
  (let ((client (or (core-current-client) "batch")))
    (lsp-code-actions ft
      (lambda (actions)
        (open-picker-for
          client
          (map (lambda (entry)
                 (let ((action (cdr entry)))
                   (list (car entry) (lambda () (lsp-apply-action ft action)))))
               actions))))))

;; Present references in the stock picker.  The response callback runs outside
;; a client evaluation, so both picker ownership and jump destination use the
;; identity captured at request time.
(define (lsp-reference-label location)
  (string-append (car location) ":"
                 (number->string (+ 1 (cadr location))) ":"
                 (number->string (+ 1 (caddr location)))))

(define (lsp-reference-picker ft)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (version (core-buffer-version))
        (text (core-buffer-text))
        (source (or (core-buffer-path) (core-buffer-name))))
    (lsp-references ft
      (lambda (locations)
        (open-picker-for
          client
          (map (lambda (location)
                 (list (lsp-reference-label location)
                       (lambda ()
                         (lsp-picker-goto client ft location source version text))))
               locations))))))

;; --- workspace symbols -----------------------------------------------------
;; SymbolInformation and WorkspaceSymbol both carry a name and location in the
;; shapes supported here.  Normalize them to (name path line character), the
;; same stable representation Phase 1 exposed to Scheme and agents.
(define (lsp-symbol->list symbol)
  (let ((location (jget symbol "location")))
    (and location
         (let ((parsed (lsp-location->list location)))
           (and parsed (cons (or (jget symbol "name") "?") parsed))))))

(define (lsp-symbols->list result)
  (if (not (vector? result)) '()
      (let loop ((items (vector->list result)) (out '()))
        (if (null? items) (reverse out)
            (let ((symbol (lsp-symbol->list (car items))))
              (loop (cdr items) (if symbol (cons symbol out) out)))))))

(define (lsp-dedup items)
  (let loop ((rest items) (seen '()) (out '()))
    (cond ((null? rest) (reverse out))
          ((member (car rest) seen) (loop (cdr rest) seen out))
          (else (loop (cdr rest) (cons (car rest) seen) (cons (car rest) out))))))

(define (lsp-workspace-symbols ft query k)
  (let ((ids (lsp-ids-of ft)))
    (and (pair? ids)
         (begin
           (let ((pending (length ids)) (symbols '()))
             (for-each
               (lambda (id)
                 (lsp-request id "workspace/symbol" (list (cons "query" query))
                   (lambda (result)
                     (set! symbols (append symbols (lsp-symbols->list result)))
                     (set! pending (- pending 1))
                     (when (= pending 0) (k (lsp-dedup symbols))))))
               ids))
           #t))))

(define (lsp-symbol-picker ft query)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (version (core-buffer-version))
        (text (core-buffer-text))
        (source (or (core-buffer-path) (core-buffer-name))))
    (lsp-workspace-symbols ft query
      (lambda (symbols)
        (open-picker-for
          client
          (map (lambda (symbol)
                 (let ((location (cdr symbol)))
                   (list (string-append (car symbol) "  "
                                        (lsp-reference-label location))
                         (lambda ()
                           (lsp-picker-goto client ft location source version text)))))
               symbols))))))

;; --- document symbols -----------------------------------------------------
;; Normalize flat SymbolInformation or recursive DocumentSymbol results into
;; the same (name path line character) records used by workspace pickers.
(define (lsp-document-symbol-tree symbol path prefix)
  (let ((location (jget symbol "location")))
    (if location
        (let ((flat (lsp-symbol->list symbol))) (if flat (list flat) '()))
        (let* ((name (or (jget symbol "name") "?"))
               (label (if (string=? prefix "") name
                          (string-append prefix " / " name)))
               (range (or (jget symbol "selectionRange") (jget symbol "range")))
               (position (and range (jget range "start")))
               (current (if position
                            (list (list label path (jget position "line")
                                        (jget position "character"))) '()))
               (children (jget symbol "children")))
          (append current
            (if (vector? children)
                (apply append
                  (map (lambda (child)
                         (lsp-document-symbol-tree child path label))
                       (vector->list children)))
                '()))))))

(define (lsp-document-symbol-list result path)
  (if (not (vector? result)) '()
      (apply append
        (map (lambda (symbol) (lsp-document-symbol-tree symbol path ""))
             (vector->list result)))))

(define (lsp-document-symbols ft k)
  (let ((id (lsp-id-of ft))
        (path (or (core-buffer-path) (core-buffer-name))))
    (and id
         (begin
           (lsp-request id "textDocument/documentSymbol"
             (list (cons "textDocument" (list (cons "uri" (lsp-uri)))))
             (lambda (result) (k (lsp-document-symbol-list result path))))
           #t))))

(define (lsp-document-symbol-picker ft)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (version (core-buffer-version))
        (text (core-buffer-text))
        (source (or (core-buffer-path) (core-buffer-name))))
    (lsp-document-symbols ft
      (lambda (symbols)
        (open-picker-for
          client
          (map (lambda (symbol)
                 (let ((location (cdr symbol)))
                   (list (string-append (car symbol) "  "
                                        (lsp-reference-label location))
                         (lambda ()
                           (lsp-picker-goto client ft location source version text)))))
               symbols))))))

;; --- presentation over async results ----------------------------------------
;; A response arrives during job-output processing, with no current client, so
;; the presentation must name the client captured when the request was made.
;; Definition jumps use the cross-client steering primitive; hover posts a
;; global message.
(define (lsp-goto client ft location)
  (when (and client location (not (string=? client "")))
    (let ((path (car location)) (line (cadr location)) (character (caddr location))
          (encoding (or (lsp-encoding ft) "utf-16")))
      (let ((name (open-file path)))
        (let ((offset (lsp-byte-of-position (core-buffer-text) line character encoding)))
          ;; A picker choice runs inside the target client's evaluation, whose
          ;; normal context save would overwrite an out-of-band store update.
          ;; Async definition callbacks have no current client and use the
          ;; explicit store instead.
          (if (equal? client (core-current-client))
              (set-selections (list (list offset offset)))
              (set-client-selection client name (list (list offset offset))))
          (core-steer-client client name))))))

(define (lsp-goto-versioned client ft location version old-text)
  (when (and client location (not (string=? client "")))
    (let ((path (car location))
          (encoding (or (lsp-encoding ft) "utf-16")))
      (let* ((name (open-file path))
             (old-byte (lsp-byte-of-position old-text (cadr location)
                                              (caddr location) encoding))
             (changes (and (not (= version (core-buffer-version)))
                           (core-changes-since version)))
             (mapped (if changes
                         (proposal-rebase-overlay
                           (list old-byte old-byte "") changes)
                         (list old-byte old-byte "" #f)))
             (offset (car mapped)))
        (if (equal? client (core-current-client))
            (set-selections (list (list offset offset)))
            (set-client-selection client name (list (list offset offset))))
        (core-steer-client client name)))))

(define (lsp-picker-goto client ft location source version old-text)
  (if (string=? (car location) source)
      (lsp-goto-versioned client ft location version old-text)
      (lsp-goto client ft location)))

;; --- diagnostics ------------------------------------------------------------
;; stored diagnostics for the current buffer as (line character severity
;; message), 0-based — the read surface agents and the viewer consume
(define (lsp-diagnostic-list diagnostics)
  (if (not (vector? diagnostics)) '()
      (map (lambda (d)
             (list (jref d "range" "start" "line")
                   (jref d "range" "start" "character")
                   (jget d "severity")
                   (jget d "message")))
           (vector->list diagnostics))))

(define (lsp-forward-diagnostic id record)
  (let ((version (car record)) (text (cadr record)) (diagnostics (caddr record)))
    (if (or (not version) (not text) (= version (core-buffer-version)))
        (lsp-diagnostic-list diagnostics)
        (let ((encoding (or (lsp-get id "encoding") "utf-16"))
              (changes (core-changes-since version))
              (current (core-buffer-text)))
          (map
            (lambda (diagnostic)
              (let* ((old-byte (lsp-byte-of-position
                                 text (car diagnostic) (cadr diagnostic) encoding))
                     (mapped (proposal-rebase-overlay
                               (list old-byte old-byte "") changes))
                     (position (lsp-position-of-byte current (car mapped) encoding)))
                (list (car position) (cadr position)
                      (caddr diagnostic) (cadddr diagnostic))))
            (lsp-diagnostic-list diagnostics))))))

(define (lsp-diagnostics ft)
  (let ((id (lsp-id-of ft)))
    (if (not id) '()
        (let ((record (get-entry (lsp-uri) (or (lsp-get id "diags") '()))))
          (if record (lsp-forward-diagnostic id record) '())))))

(define (lsp-diagnostic-severity severity)
  (let ((value (or severity 1)))
    (cond ((= value 1) "error")
          ((= value 2) "warning")
          ((= value 3) "info")
          (else "hint"))))

;; A navigable diagnostics view over the stock picker. Diagnostics belong to
;; the current URI, so every action targets the captured path and converts the
;; published protocol coordinate only when it is chosen.
(define (lsp-diagnostic-picker ft)
  (record-jump)
  (let ((client (or (core-current-client) "batch"))
        (path (or (core-buffer-path) (core-buffer-name)))
        (diagnostics (lsp-diagnostics ft)))
    (open-picker-for
      client
      (map (lambda (diagnostic)
             (let ((location (list path (car diagnostic) (cadr diagnostic))))
               (list
                 (string-append (lsp-diagnostic-severity (caddr diagnostic)) " "
                                (number->string (+ 1 (car diagnostic))) ":"
                                (number->string (+ 1 (cadr diagnostic))) "  "
                                (cadddr diagnostic))
                 (lambda () (lsp-goto client ft location)))))
           diagnostics))))

;; the current buffer's diagnostics regardless of filetype, for the view: scan
;; every live server for one holding diagnostics under this buffer's uri
(define (lsp-current-diagnostics)
  (let ((uri (lsp-uri)))
    (let loop ((states *lsp-state*))
      (if (null? states) '()
          (let* ((id (caar states))
                 (record (get-entry uri (or (get-entry "diags" (cdr (car states))) '()))))
            (if record
                (lsp-forward-diagnostic id record)
                (loop (cdr states))))))))
