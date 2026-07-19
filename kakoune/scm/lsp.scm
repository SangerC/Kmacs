;; kmacs stock extension: the LSP client (DESIGN §6 — language intelligence)
;;
;; The core owns the transport (kak-lsp-spawn/send: coprocess, framing, JSON
;; <-> scheme); this extension owns the PROTOCOL — §6.2's split. Everything
;; here is ordinary scheme over the signed FFI: the handshake state machine,
;; request/response correlation, buffer sync, diagnostics, definition.
;;
;; Sync is INCREMENTAL when the server supports it (§6.2's promise, kept:
;; didChange falls out of the editor's own change stream — kak-track-edits /
;; kak-edits-since carry each edit with its text, in apply-order coordinates
;; that are exactly LSP's contentChanges semantics, no rediffing). Any break
;; in ring continuity (a reload, an untracked span) answers 'gap and the
;; client falls back to one full-text sync, then re-anchors — wrong deltas
;; are impossible by construction. Scope, honestly stated: one server per
;; filetype per session; positions are byte offsets (correct for ASCII;
;; UTF-16 conversion is the documented next layer); diagnostics stored per
;; uri and surfaced on demand; server->client requests answered empty.
;;
;; JSON shape reminder: objects are alists of ("key" . value), arrays are
;; vectors, null is 'null.

(define kmacs--lsp-state (make-hash-table))  ; conn id -> state hash-table
(define kmacs--lsp-by-ft (make-hash-table))  ; filetype -> conn id
(define kmacs--lsp-servers (make-hash-table)) ; filetype -> server command

;; in-buffer rendering rides kakoune's own machinery: a range-specs option
;; painted per publishDiagnostics + the stock `ranges` highlighter. The
;; option carries a timestamp and kakoune forward-maps the ranges through
;; subsequent edits — and because this client stamps didOpen/didChange with
;; kak-buffer-version (== the buffer timestamp), a server's diagnostics
;; `version` field IS a kakoune timestamp: lagged diagnostics land glued to
;; the text they were computed against, even while the human keeps typing.
(kak-exec "try %{ declare-option -hidden range-specs lsp_diag_ranges }")
(kak-exec "try %{ set-face global LspError red,default+u }")
(kak-exec "try %{ set-face global LspWarning yellow,default+u }")
(kak-exec "try %{ set-face global LspInfo cyan,default+u }")

(define (kak-lsp-register-filetype ft cmd)
  "(kak-lsp-register-filetype ft cmd) declare the language server command for a filetype"
  (hash-table-set! kmacs--lsp-servers ft cmd)
  #t)

;; ---- json object navigation -------------------------------------------
(define (kmacs--lsp-get obj key)
  (and (pair? obj)
       (let ((p (assoc key obj)))
         (and p (cdr p)))))

(define (kmacs--lsp-ref obj . keys)   ; nested lookup: (ref msg "params" "uri")
  (let loop ((o obj) (ks keys))
    (if (or (null? ks) (not o)) o
        (loop (kmacs--lsp-get o (car ks)) (cdr ks)))))

;; ---- connection lifecycle ----------------------------------------------
(define (kmacs--lsp-request id method params k)
  (let* ((st (hash-table-ref kmacs--lsp-state id))
         (rid (hash-table-ref st 'next-id)))
    (hash-table-set! st 'next-id (+ rid 1))
    (hash-table-set! (hash-table-ref st 'pending) rid k)
    (kak-lsp-send id (list (cons "jsonrpc" "2.0") (cons "id" rid)
                           (cons "method" method) (cons "params" params)))))

(define (kmacs--lsp-notify id method params)
  (kak-lsp-send id (list (cons "jsonrpc" "2.0")
                         (cons "method" method) (cons "params" params))))

(define (kmacs--lsp-handle id msg)
  (let ((st (hash-table-ref kmacs--lsp-state id)))
    (cond
      ((not st) #f)
      ((eq? msg 'closed)
       (hash-table-set! st 'ready #f)
       (hash-table-set! kmacs--lsp-state id #f))
      ;; response to one of our requests -> fire the stored continuation
      ((and (kmacs--lsp-get msg "id")
            (or (assoc "result" msg) (assoc "error" msg)))
       (let* ((pending (hash-table-ref st 'pending))
              (k (hash-table-ref pending (kmacs--lsp-get msg "id"))))
         (when k
           (hash-table-set! pending (kmacs--lsp-get msg "id") #f)
           (k (kmacs--lsp-get msg "result")))))
      ;; server pushes diagnostics -> store per uri + paint into the buffer
      ((equal? (kmacs--lsp-get msg "method") "textDocument/publishDiagnostics")
       (let* ((params (kmacs--lsp-get msg "params"))
              (uri (kmacs--lsp-get params "uri"))
              (diags (kmacs--lsp-get params "diagnostics")))
         (hash-table-set! (hash-table-ref st 'diags) uri diags)
         (kmacs--lsp-paint uri diags (kmacs--lsp-get params "version"))))
      ;; server->client request -> answer empty (v1: no capability behind it)
      ((and (kmacs--lsp-get msg "id") (kmacs--lsp-get msg "method"))
       (kak-lsp-send id (list (cons "jsonrpc" "2.0")
                              (cons "id" (kmacs--lsp-get msg "id"))
                              (cons "result" 'null))))
      (else #f))))

(define (kak-lsp-start ft cmd root)
  "(kak-lsp-start ft cmd root) spawn + initialize a server for a filetype; returns the connection id"
  (let ((id (kak-lsp-spawn cmd))
        (st (make-hash-table)))
    (hash-table-set! st 'next-id 1)
    (hash-table-set! st 'pending (make-hash-table))
    (hash-table-set! st 'diags (make-hash-table))
    (hash-table-set! st 'synced (make-hash-table)) ; uri -> last synced version
    (hash-table-set! st 'ready #f)
    (hash-table-set! kmacs--lsp-state id st)
    (hash-table-set! kmacs--lsp-by-ft ft id)
    (kak-lsp-on-message id (lambda (msg) (kmacs--lsp-handle id msg)))
    (kmacs--lsp-request id "initialize"
      (list (cons "processId" 'null)
            (cons "rootUri" (string-append "file://" root))
            (cons "capabilities" ()))
      (lambda (result)
        (hash-table-set! st 'caps (kmacs--lsp-get result "capabilities"))
        (kmacs--lsp-notify id "initialized" ())
        (hash-table-set! st 'ready #t)))
    id))

(define (kak-lsp-ready ft)
  "(kak-lsp-ready ft) whether the filetype's server finished its handshake"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id (let ((st (hash-table-ref kmacs--lsp-state id)))
              (and st (hash-table-ref st 'ready))))))

(define (kak-lsp-stop ft)
  "(kak-lsp-stop ft) polite shutdown: shutdown request, exit notification, transport teardown"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (begin
           (kmacs--lsp-request id "shutdown" 'null
             (lambda (result)
               (kmacs--lsp-notify id "exit" 'null)
               (kak-lsp-kill id)))
           (hash-table-set! kmacs--lsp-by-ft ft #f)
           #t))))

;; ---- buffer sync: incremental from the edit ring, full-text fallback ----
(define (kmacs--lsp-uri) (string-append "file://" (kak-buffer-name)))

(define (kmacs--lsp-sync-kind id)   ; 1 = full, 2 = incremental
  (let* ((st (hash-table-ref kmacs--lsp-state id))
         (ts (and st (kmacs--lsp-get (hash-table-ref st 'caps) "textDocumentSync"))))
    (cond ((integer? ts) ts)
          ((pair? ts) (or (kmacs--lsp-get ts "change") 1))
          (else 1))))

(define (kmacs--lsp-pos line col)
  (list (cons "line" line) (cons "character" col)))

;; one ring record -> one LSP contentChanges event; both sides speak
;; apply-order coordinates, so the mapping is positional, not computed
(define (kmacs--lsp-edit->event e)
  (if (equal? (car e) "insert")
      (list (cons "range" (list (cons "start" (kmacs--lsp-pos (cadr e) (caddr e)))
                                (cons "end" (kmacs--lsp-pos (cadr e) (caddr e)))))
            (cons "text" (cadddr e)))
      (list (cons "range" (list (cons "start" (kmacs--lsp-pos (cadr e) (caddr e)))
                                (cons "end" (kmacs--lsp-pos (cadddr e) (list-ref e 4)))))
            (cons "text" ""))))

(define (kmacs--lsp-full-sync id uri)  ; full text; re-anchor the edit ring
  (let ((v (kak-track-edits)))
    (kmacs--lsp-notify id "textDocument/didChange"
      (list (cons "textDocument"
              (list (cons "uri" uri) (cons "version" v)))
            (cons "contentChanges"
              (vector (list (cons "text" (kak-buffer-text)))))))
    (hash-table-set! (hash-table-ref (hash-table-ref kmacs--lsp-state id) 'synced)
                     uri v)
    #t))

(define (kak-lsp-open ft)
  "(kak-lsp-open ft) didOpen the current buffer; starts the edit ring the incremental sync consumes"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (let ((v (kak-track-edits))) ; ring anchor == didOpen version
           ;; diagnostics render in this buffer from here on
           (kak-exec "try %{ add-highlighter buffer/kmacs-lsp-diags ranges lsp_diag_ranges }")
           (kmacs--lsp-notify id "textDocument/didOpen"
             (list (cons "textDocument"
                     (list (cons "uri" (kmacs--lsp-uri))
                           (cons "languageId" ft)
                           (cons "version" v)
                           (cons "text" (kak-buffer-text))))))
           (hash-table-set! (hash-table-ref (hash-table-ref kmacs--lsp-state id) 'synced)
                            (kmacs--lsp-uri) v)
           #t))))

(define (kak-lsp-sync ft)
  "(kak-lsp-sync ft) didChange the current buffer: incremental events from the edit ring when the server supports it, full text otherwise or on any ring gap"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (let* ((uri (kmacs--lsp-uri))
                (synced (hash-table-ref (hash-table-ref kmacs--lsp-state id) 'synced))
                (last (hash-table-ref synced uri)))
           (if (or (not last) (not (= (kmacs--lsp-sync-kind id) 2)))
               (kmacs--lsp-full-sync id uri)
               (let ((edits (kak-edits-since last)))
                 (cond
                   ((eq? edits 'gap) (kmacs--lsp-full-sync id uri))
                   ((null? edits) #t) ; nothing changed since last sync
                   (else
                    (kmacs--lsp-notify id "textDocument/didChange"
                      (list (cons "textDocument"
                              (list (cons "uri" uri)
                                    (cons "version" (kak-buffer-version))))
                            (cons "contentChanges"
                              (apply vector (map kmacs--lsp-edit->event edits)))))
                    (hash-table-set! synced uri (kak-buffer-version))
                    #t))))))))

;; ---- diagnostics: painting ------------------------------------------------
(define (kmacs--lsp-face severity)
  (cond ((equal? severity 1) "LspError")
        ((equal? severity 2) "LspWarning")
        (else "LspInfo")))

;; LSP range (0-based, end-exclusive) -> kakoune range-spec (1-based,
;; end-inclusive). An empty or zero-width end still highlights one cell.
(define (kmacs--lsp-spec d)
  (let* ((sl (kmacs--lsp-ref d "range" "start" "line"))
         (sc (kmacs--lsp-ref d "range" "start" "character"))
         (el (kmacs--lsp-ref d "range" "end" "line"))
         (ec (kmacs--lsp-ref d "range" "end" "character"))
         (end-col (if (= el sl) (max ec (+ sc 1)) (max ec 1))))
    (string-append (number->string (+ 1 sl)) "." (number->string (+ 1 sc)) ","
                   (number->string (+ 1 el)) "." (number->string end-col)
                   "|" (kmacs--lsp-face (kmacs--lsp-get d "severity")))))

;; paint a uri's diagnostics into its buffer's range-specs option. The spec
;; list is stamped with the server-reported version when present (it is a
;; kakoune timestamp — see the header note), else the buffer's live
;; timestamp; kakoune forward-maps the ranges from there. A missing buffer
;; (diags for an unopened file) is a silent no-op via `try`.
(define (kmacs--lsp-paint uri diags version)
  (when (and (string? uri) (> (length uri) 7))
    (let ((specs (if (vector? diags)
                     (apply string-append
                            (map (lambda (d) (string-append " " (kmacs--lsp-spec d)))
                                 (vector->list diags)))
                     "")))
      (kak-exec (string-append
                 "try %{ evaluate-commands -buffer " (substring uri 7)
                 " %{ set-option buffer lsp_diag_ranges "
                 (if (integer? version) (number->string version) "%val{timestamp}")
                 specs " } }")))))

;; ---- diagnostics ---------------------------------------------------------
(define (kak-lsp-diagnostics ft)
  "(kak-lsp-diagnostics ft) stored diagnostics for the current buffer: list of (line col severity message), 0-based"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (if (not id) ()
        (let* ((st (hash-table-ref kmacs--lsp-state id))
               (diags (and st (hash-table-ref (hash-table-ref st 'diags)
                                              (kmacs--lsp-uri)))))
          (if (not (vector? diags)) ()
              (map (lambda (d)
                     (list (kmacs--lsp-ref d "range" "start" "line")
                           (kmacs--lsp-ref d "range" "start" "character")
                           (kmacs--lsp-get d "severity")
                           (kmacs--lsp-get d "message")))
                   (vector->list diags)))))))

(define (kak-lsp-line-diags ft)
  "(kak-lsp-line-diags ft) diagnostic messages on the cursor's line, for the echo surface"
  (let ((line (caddr (car (kak-selection-ranges)))))
    (let loop ((ds (kak-lsp-diagnostics ft)) (acc ()))
      (cond ((null? ds) (reverse acc))
            ((equal? (caar ds) line) (loop (cdr ds) (cons (cadddr (car ds)) acc)))
            (else (loop (cdr ds) acc))))))

;; ---- definition -----------------------------------------------------------
(define (kmacs--lsp-location->list loc)   ; -> (path line col), 0-based
  (let ((uri (kmacs--lsp-get loc "uri")))
    (and uri
         (list (if (and (> (length uri) 7) (string=? (substring uri 0 7) "file://"))
                   (substring uri 7)
                   uri)
               (kmacs--lsp-ref loc "range" "start" "line")
               (kmacs--lsp-ref loc "range" "start" "character")))))

(define (kmacs--lsp-cursor-params)   ; textDocument + position at the cursor
  (let ((pos (car (kak-selection-ranges))))
    (list (cons "textDocument" (list (cons "uri" (kmacs--lsp-uri))))
          (cons "position" (list (cons "line" (caddr pos))
                                 (cons "character" (cadddr pos)))))))

(define (kak-lsp-definition ft k)
  "(kak-lsp-definition ft k) request the definition at the cursor; k gets (path line col) 0-based, or #f"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (begin
           (kmacs--lsp-request id "textDocument/definition"
             (kmacs--lsp-cursor-params)
             (lambda (result)
               (k (cond ((and (vector? result) (> (vector-length result) 0))
                         (kmacs--lsp-location->list (vector-ref result 0)))
                        ((pair? result) (kmacs--lsp-location->list result))
                        (else #f)))))
           #t))))

;; ---- references -----------------------------------------------------------
(define (kmacs--lsp-locations->list result)
  (cond ((vector? result) (map kmacs--lsp-location->list (vector->list result)))
        ((pair? result) (list (kmacs--lsp-location->list result)))
        (else ())))

(define (kak-lsp-references ft k)
  "(kak-lsp-references ft k) references to the symbol at the cursor; k gets a list of (path line col), 0-based"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (begin
           (kmacs--lsp-request id "textDocument/references"
             (append (kmacs--lsp-cursor-params)
                     (list (cons "context" (list (cons "includeDeclaration" #t)))))
             (lambda (result) (k (kmacs--lsp-locations->list result))))
           #t))))

;; ---- hover ------------------------------------------------------------------
(define (kmacs--lsp-hover-text contents)  ; string | {kind,value} | array of those
  (cond ((string? contents) contents)
        ((vector? contents)
         (apply string-append
                (map (lambda (c) (string-append (kmacs--lsp-hover-text c) "\n"))
                     (vector->list contents))))
        ((pair? contents) (or (kmacs--lsp-get contents "value") ""))
        (else "")))

(define (kak-lsp-hover ft k)
  "(kak-lsp-hover ft k) hover text at the cursor; k gets a string, or #f when the server has nothing"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (begin
           (kmacs--lsp-request id "textDocument/hover"
             (kmacs--lsp-cursor-params)
             (lambda (result)
               (k (and (pair? result)
                       (let ((text (kmacs--lsp-hover-text (kmacs--lsp-get result "contents"))))
                         (and (> (length text) 0) text))))))
           #t))))

;; ---- signatures (contracts + docs; MCP projection for the read surface) --
(kak-defsig "kak-lsp-register-filetype" "declare the language server command for a filetype" 'boolean #t
  '("ft" string "kakoune filetype")
  '("cmd" string "server command"))
(kak-defsig "kak-lsp-start" "spawn + initialize a language server for a filetype" 'integer #t
  '("ft" string "kakoune filetype")
  '("cmd" string "server command")
  '("root" string "workspace root path"))
(kak-defsig "kak-lsp-ready" "whether the filetype's server finished its handshake" 'boolean #f
  '("ft" string "kakoune filetype"))
(kak-defsig "kak-lsp-stop" "polite shutdown of a filetype's server" 'boolean #t
  '("ft" string "kakoune filetype"))
(kak-defsig "kak-lsp-open" "didOpen the current buffer to the filetype's server" 'boolean #f
  '("ft" string "kakoune filetype"))
(kak-defsig "kak-lsp-sync" "didChange the current buffer (full text) to the filetype's server" 'boolean #f
  '("ft" string "kakoune filetype"))
(kak-defsig "kak-lsp-diagnostics" "stored diagnostics for the current buffer: (line col severity message) 0-based" 'list #f
  '("ft" string "kakoune filetype"))
(kak-defsig "kak-lsp-line-diags" "diagnostic messages on the cursor's line" 'list #f
  '("ft" string "kakoune filetype"))
(kak-defsig "kak-lsp-definition" "definition at the cursor; the callback receives (path line col) or #f" 'boolean #t
  '("ft" string "kakoune filetype")
  '("k" procedure "(k location)"))
(kak-defsig "kak-lsp-references" "references to the symbol at the cursor; the callback receives a list of (path line col)" 'boolean #t
  '("ft" string "kakoune filetype")
  '("k" procedure "(k locations)"))
(kak-defsig "kak-lsp-hover" "hover text at the cursor; the callback receives a string or #f" 'boolean #t
  '("ft" string "kakoune filetype")
  '("k" procedure "(k text)"))
(for-each kmacs--wrap-contract!
          '("kak-lsp-register-filetype" "kak-lsp-ready" "kak-lsp-stop"
            "kak-lsp-open" "kak-lsp-sync" "kak-lsp-diagnostics"
            "kak-lsp-line-diags"))

;; ---- commands --------------------------------------------------------------
;; :lsp-start — start the registered server for the current buffer's filetype;
;; the workspace root comes from the §9.5 model (root of the buffer's file).
(kak-define-command "lsp-start"
  (lambda ()
    (let* ((ft (kak-option "filetype"))
           (cmd (hash-table-ref kmacs--lsp-servers ft)))
      (if cmd
          (kak-lsp-start ft cmd (or (kak-root-of (kak-buffer-name)) "/"))
          (kak-exec (string-append "fail no language server registered for filetype " ft))))))

(kak-define-command "lsp-open"
  (lambda () (kak-lsp-open (kak-option "filetype"))))

(kak-define-command "lsp-sync"
  (lambda () (kak-lsp-sync (kak-option "filetype"))))

;; :lsp-diagnostics — list the current buffer's diagnostics in a scratch buffer
(kak-define-command "lsp-diagnostics"
  (lambda ()
    (let* ((ft (kak-option "filetype"))
           (diags (kak-lsp-diagnostics ft))
           (text (if (null? diags)
                     "no diagnostics"
                     (apply string-append
                       (map (lambda (d)
                              (string-append (number->string (+ 1 (car d))) ":"
                                             (number->string (+ 1 (cadr d))) " ["
                                             (number->string (caddr d)) "] "
                                             (cadddr d) "\n"))
                            diags)))))
      (kak-exec "edit -scratch *diagnostics*")
      (kak-replace-selections (list text)))))

;; :lsp-diag-info — echo the diagnostics on the cursor's line
(kak-define-command "lsp-diag-info"
  (lambda ()
    (let ((msgs (kak-lsp-line-diags (kak-option "filetype"))))
      (kak-exec (string-append "echo " (kak-quote
        (if (null? msgs) "no diagnostics on this line"
            (apply string-append (cons (car msgs)
              (map (lambda (m) (string-append " | " m)) (cdr msgs)))))))))))

;; :lsp-definition — jump to the definition of the symbol at the cursor
(kak-define-command "lsp-definition"
  (lambda ()
    (let ((client (kak-current-client)))
      (kak-lsp-definition (kak-option "filetype")
        (lambda (loc)
          (when (and loc (not (equal? client "")))
            (kak-show-location client (car loc) (+ 1 (cadr loc)))))))))

;; :lsp-references — every reference to the symbol at the cursor, in the §5
;; picker; selecting one jumps there. The §6.2 prediction, cashed: references
;; reduce to the same picker primitive Magit-class UIs use.
(kak-define-command "lsp-references"
  (lambda ()
    (let ((client (kak-current-client)))
      (kak-lsp-references (kak-option "filetype")
        (lambda (locs)
          (unless (or (null? locs) (equal? client ""))
            (kak-picker client
              (map (lambda (loc)
                     (list (string-append (car loc) ":" (number->string (+ 1 (cadr loc))))
                           (let ((l loc) (c client))
                             (lambda () (kak-show-location c (car l) (+ 1 (cadr l)))))))
                   locs))))))))

;; :lsp-hover — the server's hover text in an info box
(kak-define-command "lsp-hover"
  (lambda ()
    (let ((client (kak-current-client)))
      (kak-lsp-hover (kak-option "filetype")
        (lambda (text)
          (when (and text (not (equal? client "")))
            (kak-exec (string-append "evaluate-commands -client " client
                                     " %{ info " (kak-quote text) " }"))))))))
