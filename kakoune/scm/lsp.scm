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
;; are impossible by construction. Positions: we negotiate utf-8 so byte
;; columns go on the wire directly; a legacy server that falls back to utf-16
;; gets per-line byte<->utf-16 conversion (kak-utf16-column / kak-byte-column)
;; on the functional paths — outgoing cursor requests and incoming edits.
;; Scope, honestly stated: one server per filetype per session; diagnostics
;; stored per uri and surfaced on demand; server->client requests answered
;; empty; jump/diagnostic display columns stay byte-based (cosmetic on utf-16).
;;
;; JSON shape reminder: objects are alists of ("key" . value), arrays are
;; vectors, null is 'null.

(define kmacs--lsp-state (make-hash-table))  ; conn id -> state hash-table
(define kmacs--lsp-by-ft (make-hash-table))  ; filetype -> primary conn id
(define kmacs--lsp-instances (make-hash-table)) ; filetype -> list of conn ids
(define kmacs--lsp-servers (make-hash-table)) ; filetype -> server command

(define (kmacs--lsp-instances-of ft) (or (hash-table-ref kmacs--lsp-instances ft) ()))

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
      ;; server-initiated edit (e.g. after executeCommand) -> apply it as one
      ;; authored changeset and answer {applied}. The same changeset path as
      ;; rename/code-action, so a server-driven refactor is a reviewable,
      ;; revertible transaction like any other.
      ((and (kmacs--lsp-get msg "id")
            (equal? (kmacs--lsp-get msg "method") "workspace/applyEdit"))
       (let ((applied (catch #t
                        (lambda ()
                          (kmacs--lsp-apply-workspace-edit "lsp-server"
                            (kmacs--lsp-workspace-edit
                             (kmacs--lsp-ref msg "params" "edit")
                             (kmacs--lsp-enc-by-id id)))
                          #t)
                        (lambda (t i) #f))))
         (kak-lsp-send id (list (cons "jsonrpc" "2.0")
                                (cons "id" (kmacs--lsp-get msg "id"))
                                (cons "result" (list (cons "applied" applied)))))))
      ;; other server->client request -> answer empty (v1: no capability behind it)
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
    (hash-table-set! st 'root root)
    (hash-table-set! kmacs--lsp-state id st)
    (hash-table-set! kmacs--lsp-by-ft ft id)   ; primary (most recent) for file ops
    (hash-table-set! kmacs--lsp-instances ft   ; all instances, for workspace-wide fan-out
      (cons id (kmacs--lsp-instances-of ft)))
    (kak-lsp-on-message id (lambda (msg) (kmacs--lsp-handle id msg)))
    (kmacs--lsp-request id "initialize"
      (list (cons "processId" 'null)
            (cons "rootUri" (string-append "file://" root))
            ;; positionEncoding negotiation (LSP 3.17): we offer utf-8 first.
            ;; Our columns are byte offsets, so when the server picks utf-8 —
            ;; the modern default (rust-analyzer, clangd, gopls, recent
            ;; pyright) — positions are correct with no conversion. A server
            ;; that falls back to utf-16 is recorded; conversion for that case
            ;; is the documented next layer (non-ASCII lines only).
            (cons "capabilities"
              (list (cons "general"
                      (list (cons "positionEncodings" (vector "utf-8" "utf-16")))))))
      (lambda (result)
        (hash-table-set! st 'caps (kmacs--lsp-get result "capabilities"))
        ;; per spec: absent positionEncoding means utf-16
        (hash-table-set! st 'encoding
          (or (kmacs--lsp-ref result "capabilities" "positionEncoding") "utf-16"))
        (kmacs--lsp-notify id "initialized" ())
        (hash-table-set! st 'ready #t)))
    id))

(define (kak-lsp-encoding ft)
  "(kak-lsp-encoding ft) the negotiated position encoding (utf-8 / utf-16); utf-8 needs no column conversion"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id (let ((st (hash-table-ref kmacs--lsp-state id)))
              (and st (hash-table-ref st 'encoding))))))

(define (kak-lsp-ready ft)
  "(kak-lsp-ready ft) whether the filetype's server finished its handshake"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id (let ((st (hash-table-ref kmacs--lsp-state id)))
              (and st (hash-table-ref st 'ready))))))

(define (kak-lsp-stop ft)
  "(kak-lsp-stop ft) polite shutdown of every instance for a filetype (shutdown, exit, teardown)"
  (let ((ids (kmacs--lsp-instances-of ft)))
    (and (pair? ids)
         (begin
           (for-each (lambda (id)
             (kmacs--lsp-request id "shutdown" 'null
               (lambda (result)
                 (kmacs--lsp-notify id "exit" 'null)
                 (kak-lsp-kill id)))) ids)
           (hash-table-set! kmacs--lsp-by-ft ft #f)
           (hash-table-set! kmacs--lsp-instances ft ())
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
           ;; and lsp completion joins the buffer's completer chain (first)
           (kak-exec "try %{ set-option buffer completers option=lsp_completions %opt{completers} }")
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
(define (kmacs--lsp-uri->path uri)   ; file:///a -> /a ; other uris pass through
  (if (and (string? uri) (> (length uri) 7) (string=? (substring uri 0 7) "file://"))
      (substring uri 7)
      uri))

(define (kmacs--lsp-location->list loc)   ; -> (path line col), 0-based
  (let ((uri (kmacs--lsp-get loc "uri")))
    (and uri
         (list (kmacs--lsp-uri->path uri)
               (kmacs--lsp-ref loc "range" "start" "line")
               (kmacs--lsp-ref loc "range" "start" "character")))))

;; ---- position encoding (§6): byte columns <-> the negotiated wire encoding.
;; utf-8 (the modern default we negotiate) means no conversion; a legacy
;; server that fell back to utf-16 needs per-line conversion, done in core
;; (kak-utf16-column / kak-byte-column). Line text comes from the buffer for
;; outgoing (cursor) positions and from the target file for incoming edits.
(define (kmacs--lsp-enc-of ft)
  (or (kak-lsp-encoding ft) "utf-16"))
(define (kmacs--lsp-enc-by-id id)
  (let ((st (hash-table-ref kmacs--lsp-state id)))
    (or (and st (hash-table-ref st 'encoding)) "utf-16")))

(define (kmacs--lsp-line-of text n)   ; 0-based line n of a full text, "" if past end
  (let loop ((i 0) (start 0) (pos 0))
    (cond ((> i (length text)) "")
          ((= pos n)
           (let ((eol (char-position #\newline text start)))
             (substring text start (or eol (length text)))))
          ((>= start (length text)) "")
          (else (let ((eol (char-position #\newline text start)))
                  (if eol (loop (+ i 1) (+ eol 1) (+ pos 1)) ""))))))

(define (kmacs--col->wire enc line-text bytecol)   ; byte -> wire column
  (if (equal? enc "utf-16") (kak-utf16-column line-text bytecol) bytecol))
(define (kmacs--col->byte enc line-text col)        ; wire -> byte column
  (if (equal? enc "utf-16") (kak-byte-column line-text col) col))

(define (kmacs--lsp-cursor-params ft)   ; textDocument + position at the cursor
  (let* ((pos (car (kak-selection-ranges)))
         (line (caddr pos)) (bc (cadddr pos))
         (col (kmacs--col->wire (kmacs--lsp-enc-of ft)
                                (kmacs--lsp-line-of (kak-buffer-text) line) bc)))
    (list (cons "textDocument" (list (cons "uri" (kmacs--lsp-uri))))
          (cons "position" (list (cons "line" line) (cons "character" col))))))

(define (kak-lsp-definition ft k)
  "(kak-lsp-definition ft k) request the definition at the cursor; k gets (path line col) 0-based, or #f"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (begin
           (kmacs--lsp-request id "textDocument/definition"
             (kmacs--lsp-cursor-params ft)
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
             (append (kmacs--lsp-cursor-params ft)
                     (list (cons "context" (list (cons "includeDeclaration" #t)))))
             (lambda (result) (k (kmacs--lsp-locations->list result))))
           #t))))

;; ---- workspace symbols -----------------------------------------------------
;; project-wide symbol search: workspace/symbol <query> -> SymbolInformation[]
;; (or WorkspaceSymbol[]), each with a name and a location. Normalized to
;; (name path line col) and surfaced in the picker — "jump to any symbol in
;; the project," the query agents reach for constantly.
(define (kmacs--lsp-symbol->list s)
  (let ((loc (kmacs--lsp-get s "location")))
    (and loc
         (let ((pl (kmacs--lsp-location->list loc)))
           (and pl (cons (or (kmacs--lsp-get s "name") "?") pl))))) )

;; fan-out (§6.4): no server answers across another server's repo, so a
;; workspace-wide query is a session-level scatter-gather — send to every
;; instance of the filetype, collect each response, and call k ONCE with the
;; merged, de-duplicated result. Works for one instance (degenerate) and N.
(define (kmacs--lsp-fanout ids method params extract k)
  (if (null? ids)
      (k ())
      (let ((pending (length ids)) (acc ()))
        (for-each
          (lambda (id)
            (kmacs--lsp-request id method params
              (lambda (result)
                (set! acc (append acc (extract result)))
                (set! pending (- pending 1))
                (when (= pending 0) (k (kmacs--lsp-dedup acc))))))
          ids))))

(define (kmacs--lsp-dedup lst)   ; stable de-dup by equal?
  (let loop ((in lst) (seen ()) (out ()))
    (cond ((null? in) (reverse out))
          ((member (car in) seen) (loop (cdr in) seen out))
          (else (loop (cdr in) (cons (car in) seen) (cons (car in) out))))))

(define (kmacs--lsp-symbols-of result)   ; result -> list of (name path line col)
  (if (vector? result)
      (let loop ((in (vector->list result)) (out ()))
        (if (null? in) (reverse out)
            (let ((s (kmacs--lsp-symbol->list (car in))))
              (loop (cdr in) (if s (cons s out) out)))))
      ()))

(define (kak-lsp-workspace-symbols ft query k)
  "(kak-lsp-workspace-symbols ft query k) project-wide symbol search, fanned out across every instance of the filetype and merged; k gets a list of (name path line col)"
  (let ((ids (kmacs--lsp-instances-of ft)))
    (and (pair? ids)
         (begin
           (kmacs--lsp-fanout ids "workspace/symbol" (list (cons "query" query))
             kmacs--lsp-symbols-of k)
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
             (kmacs--lsp-cursor-params ft)
             (lambda (result)
               (k (and (pair? result)
                       (let ((text (kmacs--lsp-hover-text (kmacs--lsp-get result "contents"))))
                         (and (> (length text) 0) text))))))
           #t))))

;; ---- rename: a WorkspaceEdit landing as one atomic changeset ---------------
;; The convergence capstone (§6.3.4 / §9.2): textDocument/rename returns a
;; WorkspaceEdit — edits across many files — and it applies through the SAME
;; kak-apply-changeset an agent uses: all-or-nothing across buffers, authored
;; "lsp-rename", reviewable and revertible like any transaction. LSP TextEdit
;; ranges are 0-based end-exclusive — exactly the transaction edit shape — so
;; no coordinate translation. WorkspaceEdit has two encodings; documentChanges
;; (newer, ordered, versioned) is preferred, `changes` (uri->edits alist) is
;; the fallback.
;; incoming edit -> (sl sc el ec text); columns converted from the wire
;; encoding to bytes using the target file's line text (nil for utf-8, where
;; no conversion happens and the text is never read)
(define (kmacs--lsp-textedit->tx e enc flines)
  (let ((sl (kmacs--lsp-ref e "range" "start" "line"))
        (sc (kmacs--lsp-ref e "range" "start" "character"))
        (el (kmacs--lsp-ref e "range" "end" "line"))
        (ec (kmacs--lsp-ref e "range" "end" "character")))
    (list sl (kmacs--col->byte enc (kmacs--lsp-vline flines sl) sc)
          el (kmacs--col->byte enc (kmacs--lsp-vline flines el) ec)
          (or (kmacs--lsp-get e "newText") ""))))

(define (kmacs--lsp-vline flines n)  ; flines is #f (utf-8) or a vector of lines
  (if (and (vector? flines) (< n (vector-length flines))) (vector-ref flines n) ""))

;; result -> list of (path (tx-edit...)); enc selects column conversion. For
;; utf-16 each file's text is read once to convert its edits' columns.
(define (kmacs--lsp-workspace-edit result enc)
  (define (file-lines path)
    (if (equal? enc "utf-16")
        (list->vector (kmacs--lsp-split-lines (kak-read-file path))) #f))
  (define (entry path edits-vec)
    (let ((flines (file-lines path)))
      (list path (map (lambda (e) (kmacs--lsp-textedit->tx e enc flines))
                      (vector->list edits-vec)))))
  (let ((dc (and (pair? result) (kmacs--lsp-get result "documentChanges")))
        (ch (and (pair? result) (kmacs--lsp-get result "changes"))))
    (cond
      ((vector? dc)
       (map (lambda (e)
              (entry (kmacs--lsp-uri->path (kmacs--lsp-ref e "textDocument" "uri"))
                     (kmacs--lsp-get e "edits")))
            (vector->list dc)))
      ((pair? ch)   ; alist: ("file://..." . TextEdit[])
       (map (lambda (kv) (entry (kmacs--lsp-uri->path (car kv)) (cdr kv))) ch))
      (else ()))))

;; split full text into a list of lines (matches kak-line-diff's split)
(define (kmacs--lsp-split-lines text)
  (let loop ((start 0) (acc ()))
    (let ((eol (char-position #\newline text start)))
      (if eol (loop (+ eol 1) (cons (substring text start eol) acc))
          (reverse (if (< start (length text))
                       (cons (substring text start (length text)) acc)
                       acc))))))

(define (kak-lsp-rename ft new-name k)
  "(kak-lsp-rename ft new-name k) rename the symbol at the cursor; k gets a list of (path edits), edits as (sl sc el ec text)"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (begin
           (kmacs--lsp-request id "textDocument/rename"
             (append (kmacs--lsp-cursor-params ft) (list (cons "newName" new-name)))
             (lambda (result) (k (kmacs--lsp-workspace-edit result (kmacs--lsp-enc-of ft)))))
           #t))))

;; apply a WorkspaceEdit (from rename, code action, …) as one atomic
;; changeset authored `author`: open every target, then kak-apply-changeset.
(define (kmacs--lsp-apply-workspace-edit author files)
  (when (pair? files)
    (for-each (lambda (f) (kak-exec (string-append "edit " (kak-quote (car f))))) files)
    (kak-apply-changeset author (map (lambda (f) (list (car f) #f (cadr f))) files))))

;; ---- code actions ----------------------------------------------------------
;; textDocument/codeAction over the cursor range, with the buffer's stored
;; diagnostics as context. Results (CodeAction | Command) go in the picker;
;; selecting one applies its WorkspaceEdit through the shared changeset path
;; (§4.3) — quickfixes and refactors land as authored, revertible edits.
(define (kmacs--lsp-raw-diags id uri)
  (let* ((st (hash-table-ref kmacs--lsp-state id))
         (d (and st (hash-table-ref (hash-table-ref st 'diags) uri))))
    (if (vector? d) d (vector))))

(define (kak-lsp-code-actions ft k)
  "(kak-lsp-code-actions ft k) code actions over the cursor range; k gets a list of (title . action)"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (let* ((pos (car (kak-selection-ranges)))
                (uri (kmacs--lsp-uri))
                (here (list (cons "line" (caddr pos)) (cons "character" (cadddr pos)))))
           (kmacs--lsp-request id "textDocument/codeAction"
             (list (cons "textDocument" (list (cons "uri" uri)))
                   (cons "range" (list (cons "start" here) (cons "end" here)))
                   (cons "context" (list (cons "diagnostics" (kmacs--lsp-raw-diags id uri)))))
             (lambda (result)
               (k (if (vector? result)
                      (map (lambda (a) (cons (or (kmacs--lsp-get a "title") "action") a))
                           (vector->list result))
                      ()))))
           #t))))

;; apply a selected action: an `edit` (WorkspaceEdit) lands as a changeset; a
;; `command` is sent as workspace/executeCommand (the server does the work and
;; may send workspace/applyEdit back, which the handler applies). An action
;; may carry both — edit first, then command, per spec.
(define (kmacs--lsp-run-command id cmd)
  (kmacs--lsp-request id "workspace/executeCommand"
    (list (cons "command" (kmacs--lsp-get cmd "command"))
          (cons "arguments" (or (kmacs--lsp-get cmd "arguments") (vector))))
    (lambda (result) #t)))

(define (kak-lsp-apply-action ft a)
  "(kak-lsp-apply-action ft a) apply a code action: its WorkspaceEdit as a changeset and/or its command via executeCommand"
  ;; ft is passed explicitly: this runs in the async callback's empty context,
  ;; where (kak-option \"filetype\") would not see the originating buffer
  (let ((edit (kmacs--lsp-get a "edit"))
        (cmd (kmacs--lsp-get a "command")))
    (when edit
      (kmacs--lsp-apply-workspace-edit "code-action"
        (kmacs--lsp-workspace-edit edit (kmacs--lsp-enc-of ft))))
    (when cmd
      ;; `command` may be a Command object, or (in a Command action) the action
      ;; itself carries command/arguments at top level
      (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
        (when id
          (kmacs--lsp-run-command id (if (string? cmd) a cmd)))))
    #t))

;; ---- completion -------------------------------------------------------------
;; Kakoune's own insert-completion machinery does the heavy lifting: we
;; declare a `completions` option, add it to the buffer's completers, and
;; paint it when the server answers — kakoune filters, ranks, and shows the
;; menu. The option header is `line.col@timestamp`, and kakoune validates
;; that timestamp against the buffer's change stream before showing anything
;; — our version stamps are those timestamps, so a stale reply is dropped by
;; kakoune itself, and typing ahead of a pending reply narrows rather than
;; corrupts. An InsertIdle hook triggers a request whenever the buffer's
;; filetype has a live server.
(kak-exec "try %{ declare-option -hidden completions lsp_completions }")

(define (kmacs--lsp-esc s chars) ; backslash-escape the given chars (and \)
  (list->string
   (apply append (map (lambda (c)
                        (if (or (char=? c #\\) (memv c chars)) (list #\\ c) (list c)))
                      (string->list s)))))

(define (kmacs--lsp-nth-line text n)
  (let loop ((start 0) (line 0))
    (let ((i (char-position #\newline text start)))
      (cond ((= line n) (substring text start (or i (length text))))
            ((not i) "")
            (else (loop (+ i 1) (+ line 1)))))))

(define (kmacs--lsp-word-char? c)
  (or (char-alphabetic? c) (char-numeric? c) (char=? c #\_)))

(define (kmacs--lsp-word-start line-text col) ; 0-based col of the word start
  (let loop ((i (min col (length line-text))))
    (if (and (> i 0) (kmacs--lsp-word-char? (string-ref line-text (- i 1))))
        (loop (- i 1))
        i)))

;; CompletionItem -> "text|on-select|menu": text is insertText or label;
;; menu shows the label with the detail in the MenuInfo face
(define (kmacs--lsp-completion-item it)
  (let* ((label (or (kmacs--lsp-get it "label") ""))
         (text (or (kmacs--lsp-get it "insertText") label))
         (detail (kmacs--lsp-get it "detail"))
         (menu (kmacs--lsp-esc label (list #\| #\{))))
    (string-append (kmacs--lsp-esc text (list #\|)) "||"
                   (if detail
                       (string-append menu " {MenuInfo}" (kmacs--lsp-esc detail (list #\| #\{)))
                       menu))))

(define (kmacs--lsp-set-completions buf line start version items)
  (kak-exec (string-append
             "try %{ evaluate-commands -buffer " buf
             " %{ set-option buffer lsp_completions "
             (number->string (+ 1 line)) "." (number->string (+ 1 start))
             "@" (number->string version)
             (apply string-append
                    (map (lambda (it)
                           (string-append " " (kak-quote (kmacs--lsp-completion-item it))))
                         (vector->list items)))
             " } }")))

(define (kak-lsp-complete ft)
  "(kak-lsp-complete ft) request completion at the cursor; kakoune's menu shows the result when it arrives"
  (let ((id (hash-table-ref kmacs--lsp-by-ft ft)))
    (and id
         (let* ((pos (car (kak-selection-ranges)))
                (line (caddr pos))
                (col (cadddr pos))
                (start (kmacs--lsp-word-start
                        (kmacs--lsp-nth-line (kak-buffer-text) line) col))
                (buf (kak-buffer-name))
                (v (kak-buffer-version)))
           (kmacs--lsp-request id "textDocument/completion"
             (kmacs--lsp-cursor-params ft)
             (lambda (result)
               (let ((items (cond ((vector? result) result)         ; CompletionItem[]
                                  ((pair? result) (kmacs--lsp-get result "items"))
                                  (else #f))))                      ; CompletionList
                 (when (and (vector? items) (> (vector-length items) 0))
                   (kmacs--lsp-set-completions buf line start v items)))))
           #t))))

;; the trigger: request on insert-mode idle whenever this filetype has a
;; live server (kakoune re-filters the previous result as the user types;
;; each idle refreshes it)
(kak-on-hook "InsertIdle" ".*"
  (lambda (param)
    (let ((ft (kak-option "filetype")))
      (when (hash-table-ref kmacs--lsp-by-ft ft)
        (kak-lsp-complete ft)))))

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
(kak-defsig "kak-lsp-encoding" "the negotiated position encoding (utf-8/utf-16); utf-8 needs no column conversion" 'string #f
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
(kak-defsig "kak-lsp-workspace-symbols" "project-wide symbol search; the callback receives a list of (name path line col)" 'boolean #t
  '("ft" string "kakoune filetype")
  '("query" string "the symbol query")
  '("k" procedure "(k symbols)"))
(kak-defsig "kak-lsp-rename" "rename the symbol at the cursor; the callback receives a list of (path edits) to apply as one changeset" 'boolean #t
  '("ft" string "kakoune filetype")
  '("new-name" string "the new symbol name")
  '("k" procedure "(k files)"))
(kak-defsig "kak-lsp-code-actions" "code actions over the cursor range; the callback receives a list of (title . action)" 'boolean #t
  '("ft" string "kakoune filetype")
  '("k" procedure "(k actions)"))
(kak-defsig "kak-lsp-apply-action" "apply a code action: its WorkspaceEdit as a changeset and/or its command via executeCommand" 'boolean #t
  '("ft" string "kakoune filetype")
  '("a" list "a code action object"))
(kak-defsig "kak-lsp-complete" "request completion at the cursor; kakoune's insert menu shows the result when it arrives" 'boolean #f
  '("ft" string "kakoune filetype"))
(for-each kmacs--wrap-contract!
          '("kak-lsp-register-filetype" "kak-lsp-ready" "kak-lsp-stop"
            "kak-lsp-open" "kak-lsp-sync" "kak-lsp-diagnostics"
            "kak-lsp-line-diags" "kak-lsp-complete" "kak-lsp-encoding"))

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

;; :lsp-symbol <query> — project-wide symbol search in the picker
(kak-define-command "lsp-symbol"
  (lambda (query)
    (let ((client (kak-current-client)))
      (kak-lsp-workspace-symbols (kak-option "filetype") query
        (lambda (syms)
          (cond
            ((equal? client "") #f)
            ((null? syms) (kak-exec "echo no symbols match"))
            (else
             (kak-picker client
               (map (lambda (s)  ; s = (name path line col)
                      (list (string-append (car s) "  " (cadr s) ":"
                                           (number->string (+ 1 (caddr s))))
                            (let ((x s) (c client))
                              (lambda () (kak-show-location c (cadr x) (+ 1 (caddr x)))))))
                    syms)))))))))

;; :lsp-rename <new-name> — rename the symbol everywhere as ONE atomic
;; changeset. Every affected file is opened, then kak-apply-changeset lands
;; the whole WorkspaceEdit all-or-nothing (a stale part rejects the lot);
;; authored "lsp-rename", so it is one reviewable, revertible unit in the
;; transaction log — the §9.2 cross-repo-rename payoff, driven by LSP.
(kak-define-command "lsp-rename"
  (lambda (new-name)
    (kak-lsp-rename (kak-option "filetype") new-name
      (lambda (files)
        ;; base-version #f: apply unchecked (v1) — atomicity/rollback still
        ;; hold; per-file staleness checking waits on documentChanges versions
        (kmacs--lsp-apply-workspace-edit "lsp-rename" files)))))

;; :lsp-code-action — offer the server's actions over the cursor range in the
;; picker; selecting one applies its edit as an authored changeset
(kak-define-command "lsp-code-action"
  (lambda ()
    (let ((client (kak-current-client))
          (ft (kak-option "filetype")))
      (kak-lsp-code-actions ft
        (lambda (actions)
          (cond
            ((equal? client "") #f)
            ((null? actions) (kak-exec "echo no code actions here"))
            (else
             (kak-picker client
               (map (lambda (entry)
                      (list (car entry)
                            (let ((a (cdr entry)) (f ft)) (lambda () (kak-lsp-apply-action f a)))))
                    actions)))))))))

;; :lsp-hover — the server's hover text in an info box
(kak-define-command "lsp-hover"
  (lambda ()
    (let ((client (kak-current-client)))
      (kak-lsp-hover (kak-option "filetype")
        (lambda (text)
          (when (and text (not (equal? client "")))
            (kak-exec (string-append "evaluate-commands -client " client
                                     " %{ info " (kak-quote text) " }"))))))))
