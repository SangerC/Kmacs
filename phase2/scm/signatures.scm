;;; One declaration projects to runtime contracts, live documentation, and
;;; agent-facing JSON tool schemas.

(define *signatures* '())

(define (signature-type-valid? type value)
  (case type
    ((string) (string? value))
    ((integer) (integer? value))
    ((boolean) (boolean? value))
    ((list) (list? value))
    ((list-of-string) (and (list? value) (all? string? value)))
    (else #t)))

;; A parameter marked `optional` may be omitted, and only trailing ones may be.
;;
;; The concept was missing entirely, which mattered because the wrapper
;; REPLACES the rootlet binding: every caller goes through it, including the
;; editor's own Scheme. So four procedures written with `. rest` had their
;; optional argument silently disabled -- `investigation-export` could not
;; export anything but the active investigation despite being written to take a
;; root, and `register-typed-entries` documented an omission that could not
;; work from anywhere. The signature always won, and never said so.
(define (signature-optional? parameter)
  (and (pair? (cdddr parameter)) (eq? (cadddr parameter) 'optional)))

(define (signature-required parameters)
  (let loop ((rest parameters) (count 0))
    (cond ((null? rest) count)
          ((signature-optional? (car rest)) count)
          (else (loop (cdr rest) (+ count 1))))))

;; Only TRAILING parameters may be optional, and a declaration that says
;; otherwise means something other than what it reads as: `signature-required`
;; stops at the first optional, so a required parameter after one is quietly
;; treated as optional and omitting it surfaces as s7's own
;; wrong-number-of-args from inside the wrapper. Refused where it is written
;; instead, which is load time.
(define (check-signature-parameters name parameters)
  (let loop ((rest parameters) (seen-optional #f))
    (unless (null? rest)
      (let ((optional (signature-optional? (car rest))))
        (when (and seen-optional (not optional))
          (error 'signature-error
                 (format #f "~A declares a required parameter after an optional one"
                         name)))
        (loop (cdr rest) (or seen-optional optional))))))

(define (check-signature-arguments name parameters arguments)
  (let ((given (length arguments))
        (required (signature-required parameters))
        (most (length parameters)))
    (unless (and (>= given required) (<= given most))
      (error 'contract-violation
             (format #f "~A expected ~A argument(s), got ~D"
                     name (if (= required most)
                              (number->string required)
                              (format #f "~D to ~D" required most))
                     given))))
  (let loop ((remaining-parameters parameters) (remaining-arguments arguments))
    (unless (or (null? remaining-parameters) (null? remaining-arguments))
      (let ((parameter (car remaining-parameters))
            (argument (car remaining-arguments)))
        (unless (signature-type-valid? (cadr parameter) argument)
          (error 'contract-violation
                 (format #f "~A expected ~A for ~A, got ~A"
                         name (cadr parameter) (car parameter)
                         (object->string argument))))
        (loop (cdr remaining-parameters) (cdr remaining-arguments))))))

(define (define-signature name documentation return-type tier-a-only authority . parameters)
  (let* ((canonical (canonical-name name))
         (symbol (string->symbol canonical))
         (implementation (symbol->value symbol (rootlet)))
         (entry (list documentation return-type tier-a-only parameters implementation authority)))
    (unless (procedure? implementation)
      (error 'signature-error (string-append canonical " is not callable")))
    (check-signature-parameters canonical parameters)
    (set! *signatures* (put-entry canonical entry *signatures*))
    (let ((wrapper (lambda arguments
                     (check-signature-arguments canonical parameters arguments)
                     (apply implementation arguments))))
      (eval (list 'set! symbol wrapper) (rootlet)))
    canonical))

(define (signature name)
  (get-entry (canonical-name name) *signatures*))

(define (signature-names) (reverse (map car *signatures*)))

(define (signature-documentation name)
  (let* ((canonical (canonical-name name))
         (entry (signature canonical)))
    (unless entry (error 'unknown-signature "unknown signed procedure"))
    (let ((documentation (car entry))
          (return-type (cadr entry))
          (parameters (cadddr entry)))
      (string-append
        "(" canonical
        (apply string-append
               (map (lambda (parameter)
                      (string-append " " (canonical-name (car parameter))))
                    parameters))
        ") -> " (symbol->string return-type) "\n  " documentation
        (apply string-append
               (map (lambda (parameter)
                      (string-append "\n  " (canonical-name (car parameter)) ": "
                                     (symbol->string (cadr parameter)) " -- "
                                     (caddr parameter)))
                    parameters))))))

;; Collect the pieces and concatenate ONCE. Appending onto an accumulator in a
;; loop copies everything appended so far on every step, so joining N pieces
;; costs O(N^2) -- which is invisible on a handful of items and ruinous on the
;; render path, where a syntax-highlighted window can produce thousands.
(define (join strings separator)
  (if (null? strings)
      ""
      (apply string-append
             (car strings)
             (let loop ((remaining (cdr strings)) (pieces '()))
               (if (null? remaining)
                   (reverse pieces)
                   (loop (cdr remaining)
                         (cons (car remaining) (cons separator pieces))))))))

;; Escaping copies RUNS of ordinary bytes rather than one piece per byte.
;; Almost no text needs escaping at all, and a substring per byte turned a
;; 64 KB render slice into 65536 allocations -- 24ms of every frame.
(define (json-escape string-value)
  (let ((digits "0123456789abcdef") (limit (string-length string-value)))
    (let loop ((at 0) (run 0) (pieces '()))
      (if (= at limit)
          (apply string-append
                 (reverse (if (< run limit)
                              (cons (substring string-value run limit) pieces)
                              pieces)))
          (let* ((code (char->integer (string-ref string-value at)))
                 (escaped
                   (cond ((= code 34) "\\\"")
                         ((= code 92) "\\\\")
                         ((= code 8) "\\b")
                         ((= code 12) "\\f")
                         ((= code 10) "\\n")
                         ((= code 13) "\\r")
                         ((= code 9) "\\t")
                         ((< code 32)
                          (string-append
                            "\\u00"
                            (string (string-ref digits (quotient code 16))
                                    (string-ref digits (modulo code 16)))))
                         ;; s7 strings are byte strings, so a non-ASCII byte is
                         ;; carried through as a byte rather than re-encoded as
                         ;; a Unicode character
                         (else #f))))
            (if escaped
                (loop (+ at 1) (+ at 1)
                      (cons escaped
                            (if (< run at)
                                (cons (substring string-value run at) pieces)
                                pieces)))
                (loop (+ at 1) run pieces)))))))

(define (tool-name name)
  (list->string
    (map (lambda (character) (if (char=? character #\-) #\_ character))
         (string->list name))))

(define (json-parameter-type type)
  (case type
    ((string) "\"type\":\"string\"")
    ((integer) "\"type\":\"integer\"")
    ((boolean) "\"type\":\"boolean\"")
    ((list-of-string) "\"type\":\"array\",\"items\":{\"type\":\"string\"}")
    ((list) "\"type\":\"array\"")
    (else "\"type\":\"string\"")))

(define (signature-tool-json name entry)
  (let ((documentation (car entry)) (parameters (cadddr entry)))
    (string-append
      "{\"name\":\"" (tool-name name) "\",\"description\":\""
      (json-escape documentation)
      "\",\"inputSchema\":{\"type\":\"object\",\"properties\":{"
      (join
        (map (lambda (parameter)
               (string-append "\"" (canonical-name (car parameter)) "\":{" 
                              (json-parameter-type (cadr parameter))
                              ",\"description\":\"" (json-escape (caddr parameter)) "\"}"))
             parameters)
        ",")
      "},\"required\":["
      (join (map (lambda (parameter) (string-append "\"" (canonical-name (car parameter)) "\""))
                 (let keep ((rest parameters) (out '()))
                   (cond ((null? rest) (reverse out))
                         ((signature-optional? (car rest)) (reverse out))
                         (else (keep (cdr rest) (cons (car rest) out))))))
           ",")
      "]}}")))

(define (signature-authorized? entry)
  (let ((required (list-ref entry 5))
        (profile (or (core-current-profile) "trusted")))
    (or (string=? profile "trusted")
        (and (string=? profile "editor") (member required '(read edit)))
        (and (string=? profile "readonly") (eq? required 'read)))))

(define (tool-schemas)
  (string-append
    "["
    (join
      (let loop ((entries (reverse *signatures*)) (result '()))
        (if (null? entries) (reverse result)
            (let ((name (caar entries)) (entry (cdar entries)))
              (loop (cdr entries)
                    (if (or (caddr entry) (not (signature-authorized? entry))) result
                        (cons (signature-tool-json name entry) result))))))
      ",")
    "]"))

(define (find-signature-by-tool-name requested)
  (let loop ((entries *signatures*))
    (cond ((null? entries) #f)
          ((string=? requested (tool-name (caar entries))) (car entries))
          (else (loop (cdr entries))))))

(define (invoke-tool requested arguments)
  (let ((binding (find-signature-by-tool-name requested)))
    (unless binding (error 'unknown-tool "unknown tool"))
    (let* ((name (car binding)) (entry (cdr binding))
           (parameters (cadddr entry)) (implementation (list-ref entry 4)))
      (unless (signature-authorized? entry)
        (error 'capability-denied "tool is not granted to this profile"))
      (check-signature-arguments name parameters arguments)
      (apply implementation arguments))))

(define-signature "core-buffer-text" "Return the current buffer text." 'string #f 'read)
(define-signature "core-buffer-version" "Return the current monotonic version." 'integer #f 'read)
(define-signature "core-buffer-length" "Return the current buffer length in bytes without materializing its text." 'integer #f 'read)
(define-signature "core-buffer-name" "Return the requesting client's buffer name." 'string #f 'read)
(define-signature "core-buffer-names" "Return all named buffers." 'list-of-string #f 'read)
(define-signature "core-buffer-path" "Return the current buffer backing path, or false." 'any #f 'read)
(define-signature "core-buffer-modified?" "Report whether the current buffer has unsaved edits." 'boolean #f 'read)
(define-signature "core-buffer-create" "Create a named buffer without switching clients." 'string #f 'edit
  '(name string "Unique buffer name.") '(text string "Initial buffer contents."))
(define-signature "switch-buffer" "Switch the requesting client to a named buffer." 'string #f 'edit
  '(name string "Existing buffer name."))
(define-signature "open-file" "Open a file as a named buffer and switch to it." 'string #f 'edit
  '(path string "File path to open."))
(define-signature "save-buffer" "Atomically save the current file-backed buffer." 'string #f 'edit)
(define-signature "reload-buffer" "Reload a clean file buffer as a disk-authored transaction." 'integer #f 'edit)
(define-signature "merge-disk-buffer"
  "Three-way merge the current file buffer with its saved baseline and disk." 'any #f 'edit)
(define-signature "fork-buffer" "Fork the current snapshot without copying text and switch to it." 'string #f 'edit
  '(name string "Unique name for the independent fork."))
(define-signature "core-storage-stats"
  "Return live rope nodes, leaves, leaf bytes, and retained snapshots." 'list #f 'read)
(define-signature "core-changes-since"
  "Return (version author kind edits) transactions after a buffer version." 'list #f 'read
  '(version integer "Exclusive starting buffer version."))
(define-signature "apply-changeset"
  "Atomically apply (buffer base-version edits) entries across named buffers." 'list #f 'edit
  '(author string "Authorship recorded on every buffer part.")
  '(entries list "List of (buffer-name exact-base-version edits)."))
(define-signature "core-buffer-slice" "Return a half-open byte range." 'string #f 'read
  '(start integer "Start byte offset.") '(end integer "Exclusive end byte offset."))
(define-signature "core-current-client" "Return the bound request identity." 'string #f 'read)
(define-signature "core-current-profile" "Return the bound capability profile." 'string #f 'read)
(define-signature "shared-register-configure" "Configure the owner-only cross-session register directory." 'string #t 'trusted
  '(directory string "Owner-only register bank directory."))
(define-signature "shared-register-set" "Atomically store string values in the cross-session register bank." 'list-of-string #f 'edit
  '(name string "Path-safe shared register name.") '(values list-of-string "String values."))
(define-signature "shared-register-get" "Read string values from the cross-session register bank." 'list-of-string #f 'read
  '(name string "Path-safe shared register name."))
(define-signature "shared-register-push" "Copy a session register into the cross-session bank." 'list-of-string #f 'edit
  '(shared-name string "Shared register name.") '(register-name string "Session register name."))
(define-signature "shared-register-pull" "Copy a shared register into this session." 'list-of-string #f 'edit
  '(shared-name string "Shared register name.") '(register-name string "Session register name."))
(define-signature "register-typed-entries"
  "List addressed register lanes as (address type value), optionally filtered by type." 'list #f 'read
  '(type string "Lane type such as mark or copy; omit for every lane." optional))
(define-signature "mark" "Return a named or internal unnamed mark record, or false." 'any #f 'read
  '(address string "Alphabetic address or internal unnamed mark id."))
(define-signature "mark-entries" "Return all global marks as typed register entries." 'list #f 'read)
(define-signature "set-mark" "Save the current oriented selection set at a named mark address." 'any #f 'edit
  '(address string "Single alphabetic global mark address."))
(define-signature "set-unnamed-mark" "Append the current selection set to the unnamed global mark list." 'any #f 'edit)
(define-signature "jump-mark" "Jump to a global mark and restore its forward-mapped selections." 'any #f 'edit
  '(address string "Named address or internal unnamed mark id."))
(define-signature "open-mark-picker" "Open the current client's buffer-grouped global mark picker." 'integer #f 'edit)
(define-signature "open-register-picker" "Open typed register entries filtered by all, mark, or copy." 'integer #f 'edit
  '(type string "all, mark, or copy; omit for all." optional))
(define-signature "sidecar-note-configure"
  "Configure the owner-only atomic store used for durable sidecar notes." 'string #t 'trusted
  '(directory string "Owner-only durable note directory."))
(define-signature "set-sidecar-note-storage-providers"
  "Install trusted sidecar note read and write providers." 'boolean #t 'trusted
  '(reader any "Procedure accepting a storage key.")
  '(writer any "Procedure accepting a storage key and JSON payload."))
(define-signature "set-sidecar-note-scope"
  "Set the requesting identity's default sidecar scope." 'string #f 'edit
  '(scope string "workspace, repository, or global."))
(define-signature "sidecar-note-open"
  "Open the current buffer's durable sidecar note in an explicit scope." 'any #f 'edit
  '(scope string "workspace, repository, or global."))
(define-signature "sidecar-note-save-current"
  "Persist the current sidecar note when one is active." 'any #f 'edit)
(define-signature "investigation-export"
  "Export an investigation as versioned portable JSON." 'string #f 'read
  '(root string "Root node id; omit for the active investigation." optional))
(define-signature "investigation-import"
  "Import versioned investigation JSON with fresh graph identities." 'string #f 'edit
  '(payload string "Portable investigation JSON."))
(define-signature "investigation-save"
  "Persist the active investigation in an explicit scope." 'object #f 'edit
  '(scope string "workspace, repository, or global."))
(define-signature "investigation-load"
  "Load a named persistent investigation from an explicit scope." 'string #f 'edit
  '(label string "Investigation label.")
  '(scope string "workspace, repository, or global."))
(define-signature "clients" "Return identities currently attached to the session." 'list-of-string #f 'read)
(define-signature "author-stats" "Return per-buffer (author edit-count latest-version) activity." 'list #f 'read)
(define-signature "client-activity" "Return live clients joined with profile and current-buffer activity." 'list #f 'read)
(define-signature "selections" "Return the current oriented byte selections." 'list #f 'read)
(define-signature "selected-texts" "Return one string per selection." 'list-of-string #f 'read)
(define-signature "set-selections" "Replace the selection list." 'list #f 'edit
  '(ranges list "List of (anchor cursor) byte offsets."))
(define-signature "core-rebase-transaction"
  "Forward-map non-conflicting stale byte edits and commit atomically." 'integer #f 'edit
  '(author string "Authorship identity.") '(base integer "Version the edits were computed from.")
  '(edits list "List of (start end replacement) edits."))
(define-signature "select-next-word" "Select the next word at every cursor." 'list #f 'edit)
(define-signature "select-previous-word" "Select the previous word at every cursor." 'list #f 'edit)
(define-signature "select-line" "Select the whole line under each cursor." 'list #f 'edit)
(define-signature "user-config-path" "Return the resolved user init file path, or false when configuration is disabled." 'any #t 'trusted)
(define-signature "load-user-config" "Load the user init file; returns the path, false, or the symbol error." 'any #t 'trusted)
(define-signature "load-user-plugins" "Load every plugin beside the init file, in name order." 'any #t 'trusted)
(define-signature "plugin-directory" "Return the directory of the file currently loading, or false." 'any #t 'trusted)
(define-signature "load-beside" "Load a file beside the one currently loading." 'any #t 'trusted
  '(name string "Path relative to the loading file's directory."))
(define-signature "reload-config" "Re-read the user init file and plugins." 'any #t 'trusted)
(define-signature "user-plugin-files" "Return the plugin entry points that would be loaded, in order." 'list-of-string #t 'trusted)
(define-signature "prompt-open?" "Report whether the requesting client has an open prompt." 'boolean #f 'read)
(define-signature "prompt-text" "Return the text entered in the requesting client's prompt." 'string #f 'read)
(define-signature "prompt-label" "Return the requesting client's prompt label." 'string #f 'read)
(define-signature "open-prompt-for" "Open a text prompt for a named client; the callback receives the entered text." 'any #t 'trusted
  '(client string "Client whose prompt opens.") '(label string "Prompt label.") '(callback any "Procedure run with the entered text."))
(define-signature "indent-selections" "Indent every line the selections touch; returns the line count." 'integer #f 'edit)
(define-signature "dedent-selections" "Remove one indent level from every line the selections touch; returns the line count." 'integer #f 'edit)
(define-signature "toggle-comment" "Comment or uncomment every line the selections touch; returns the line count." 'integer #f 'edit)
(define-signature "regex-matches" "Return every non-overlapping regex match in a text as (start end) ranges." 'list #f 'read
  '(pattern string "Regular expression.") '(text string "Text to search."))
(define-signature "regex-captures" "Return the whole match and each capture group of the first match, or false." 'any #f 'read
  '(pattern string "Regular expression.") '(text string "Text to search.") '(from integer "Byte offset to search from."))
(define-signature "select-regex-matches" "Select every regular-expression match in the buffer." 'any #f 'edit
  '(pattern string "Regular expression."))
(define-signature "select-regex-within" "Keep only the regular-expression matches inside the current selections." 'any #f 'edit
  '(pattern string "Regular expression."))
(define-signature "regex-replace-all" "Replace every regular-expression match, expanding capture references; returns the count." 'integer #f 'edit
  '(pattern string "Regular expression.") '(template string "Replacement, with \\1 style capture references."))
(define-signature "split-selections" "Split every selection on a separator pattern." 'any #f 'edit
  '(pattern string "Separator regular expression."))
(define-signature "keep-selections" "Keep only the selections containing a match." 'any #f 'edit
  '(pattern string "Regular expression."))
(define-signature "remove-selections" "Drop the selections containing a match." 'any #f 'edit
  '(pattern string "Regular expression."))
(define-signature "pipe-to-selections" "Send the selections to a shell command and keep them; returns the bytes sent." 'integer #t 'edit
  '(command string "Shell command receiving the selections on stdin."))
(define-signature "pipe-selections" "Filter each selection through a shell command; returns the count." 'integer #t 'edit
  '(command string "Shell command receiving each selection on stdin."))
(define-signature "key-bindings" "Return a mode's (key command documentation) bindings, ordered by key." 'list #f 'read
  '(mode string "Mode name."))
(define-signature "all-key-bindings" "Return every binding in every mode as (mode key command documentation)." 'list #f 'read)
(define-signature "describe-key" "Return the (command documentation) a key runs in the current mode, or false." 'any #f 'read
  '(key string "Key to describe."))
(define-signature "fuzzy-score" "Score a candidate against a fuzzy query, or false when it does not match." 'any #f 'read
  '(query string "Fuzzy query.") '(candidate string "Candidate text."))
(define-signature "fuzzy-filter" "Rank candidates against a fuzzy query, using the registered external finder when one is set." 'list-of-string #f 'read
  '(query string "Fuzzy query.") '(candidates list "Candidate strings."))
(define-signature "register-fuzzy-provider" "Set the external finder command used to rank candidates, or false for the built-in matcher." 'any #t 'trusted
  '(command any "Filter-mode command, or #f."))
(define-signature "picker-query" "Return the requesting client's picker filter query." 'string #f 'read)
(define-signature "open-fuzzy-picker-for" "Open a filter-first menu for a named client; each item is (label thunk)." 'integer #t 'trusted
  '(client string "Client whose picker opens.") '(items list "List of (label thunk) menu entries."))
(define-signature "list-workspace-files" "List the workspace's files through the first working external source." 'list-of-string #t 'trusted)
(define-signature "grep-project" "Search the project and return (path line column text) results." 'list #t 'trusted
  '(pattern string "Search pattern."))
(define-signature "visit-location" "Open a file and place a client's cursor at a 1-based line and column." 'any #t 'trusted
  '(client string "Client to move.") '(path string "File path.")
  '(line integer "1-based line.") '(column integer "1-based column."))
(define-signature "record-jump" "Record the current location as a place to return to." 'any #f 'edit)
(define-signature "jump-back" "Return to the previous jump location." 'any #f 'edit)
(define-signature "jump-forward" "Go forward to the next jump location." 'any #f 'edit)
(define-signature "jump-list" "Return the recorded jump locations as (buffer offset), oldest first." 'list #f 'read)
(define-signature "macro-keys" "Return the keys recorded in a macro register." 'list-of-string #f 'read
  '(name string "Register holding the macro."))
(define-signature "macro-recording?" "Report whether the requesting client is recording a macro." 'boolean #f 'read)
(define-signature "upcase-selections" "Upper-case every selection." 'integer #f 'edit)
(define-signature "downcase-selections" "Lower-case every selection." 'integer #f 'edit)
(define-signature "swap-case-selections" "Swap the case of every selection." 'integer #f 'edit)
(define-signature "surround-selections" "Wrap every selection in a delimiter pair." 'integer #f 'edit
  '(opening string "Opening delimiter."))
(define-signature "unsurround-selections" "Remove one matching delimiter from each end of every selection." 'integer #f 'edit)
(define-signature "trim-trailing-whitespace" "Strip trailing spaces and tabs from every line." 'integer #f 'edit)
(define-signature "window-count" "Return how many windows the requesting client has." 'integer #f 'read)
(define-signature "active-window-index" "Return the requesting client's active window index." 'integer #f 'read)
(define-signature "window-buffers" "Return the buffer shown in each of the client's windows." 'list-of-string #f 'read)
(define-signature "render-windows" "Return every window's rendered slice as JSON." 'string #f 'read
  '(radius integer "Bytes of buffer to include around each window's cursor."))
;; Copy and paste are granted to confined profiles because they can only ever
;; run an already-registered command. Registering one takes an arbitrary
;; command string, so it is Tier A and projects nothing.
(define-signature "hook-names" "Return the hooks an extension may attach to." 'list-of-string #f 'read)
(define-signature "hook-documentation" "Describe what a hook is called for." 'string #f 'read
  '(name string "Hook name."))
(define-signature "modified-buffers" "Return the file-backed buffers with unsaved edits." 'list-of-string #f 'read)
(define-signature "write-all" "Save every modified file-backed buffer; returns how many." 'integer #f 'edit)
(define-signature "handle-mouse" "Dispatch a pointer event resolved to a byte offset." 'any #f 'edit
  '(event string "Pointer event name: press, drag, release, wheel-up, wheel-down.")
  '(offset integer "Buffer byte offset the pointer resolved to."))
(define-signature "activate-window" "Make a window active by index." 'any #f 'edit
  '(index integer "Window index in display order."))
(define-signature "recenter" "Ask the viewer to put the cursor back in the middle of the window." 'integer #f 'read)
(define-signature "recenter-serial" "Return the requesting client's recentre serial." 'integer #f 'read)
(define-signature "split-window" "Split the active window in two, stacked." 'integer #f 'edit)
(define-signature "split-window-beside" "Split the active window in two, side by side." 'integer #f 'edit)
(define-signature "close-window" "Close the active window." 'any #f 'edit)
(define-signature "only-window" "Close every window but the active one." 'integer #f 'edit)
(define-signature "next-window" "Move to the next window." 'any #f 'edit)
(define-signature "previous-window" "Move to the previous window." 'any #f 'edit)
(define-signature "buffer-folds" "Return the current buffer's folded byte ranges." 'list #f 'read)
(define-signature "folded?" "Report whether a byte offset is hidden inside a fold." 'boolean #f 'read
  '(offset integer "Byte offset into the current buffer."))
(define-signature "fold-at" "Return the fold containing a byte offset, or #f." 'any #f 'read
  '(offset integer "Byte offset into the current buffer."))
(define-signature "set-folds" "Replace the current buffer's fold list." 'list #f 'edit
  '(ranges list "Folds as (start end) byte ranges; overlapping ranges are merged."))
(define-signature "add-fold" "Fold a byte range; the line holding `start` stays visible." 'list #f 'edit
  '(start integer "Last byte still painted.") '(end integer "First byte painted again."))
(define-signature "unfold-at" "Remove the fold containing a byte offset." 'any #f 'edit
  '(offset integer "Byte offset into the current buffer."))
(define-signature "clear-folds" "Unfold everything in the current buffer." 'list #f 'edit)
(define-signature "search-buffer" "Return every non-overlapping literal match in the current buffer as (start end) byte ranges." 'list #f 'read
  '(pattern string "Literal text to find."))
(define-signature "replace-all" "Replace every literal match in the buffer; returns the number replaced." 'integer #f 'edit
  '(pattern string "Literal text to find.") '(replacement string "Text to substitute."))
(define-signature "replace-within" "Replace literal matches inside the current selections; returns the number replaced." 'integer #f 'edit
  '(pattern string "Literal text to find.") '(replacement string "Text to substitute."))
(define-signature "select-matches" "Select every literal match of a pattern in the current buffer." 'list #f 'edit
  '(pattern string "Literal text to find."))
(define-signature "core-stop" "Stop the session event loop." 'boolean #t 'trusted)
(define-signature "spawn-job" "Spawn a shell command on the native event loop." 'integer #t 'trusted
  '(command string "Shell command to run asynchronously."))
(define-signature "job-state" "Return accumulated output, completion, and exit status." 'list #t 'trusted
  '(id integer "Asynchronous job identifier."))
(define-signature "spawn-line-job" "Stream complete output lines to a Scheme procedure." 'integer #t 'trusted
  '(command string "Shell command to run asynchronously.")
  '(handler any "Procedure called once per complete or final partial line."))
(define-signature "spawn-buffer-job" "Stream process output into a new append-only buffer." 'integer #t 'trusted
  '(name string "Unique name for the output buffer.")
  '(command string "Shell command to run asynchronously."))
(define-signature "spawn-process" "Spawn a long-lived process with writable stdin for a request/response protocol." 'integer #t 'trusted
  '(command string "Shell command to run asynchronously."))
(define-signature "job-write" "Queue bytes for ordered nonblocking delivery to a spawned process's stdin." 'integer #t 'trusted
  '(id integer "Asynchronous job identifier.")
  '(data string "Bytes to write to the process stdin."))
(define-signature "job-kill" "Terminate a spawned job." 'boolean #t 'trusted
  '(id integer "Asynchronous job identifier."))
(define-signature "journal-enable" "Start a flushed write-ahead journal for the current buffer." 'string #t 'trusted
  '(path string "Journal file to create or replace."))
(define-signature "journal-disable" "Flush and close the current buffer journal." 'boolean #t 'trusted)
(define-signature "journal-recover" "Replay a journal into a new named recovery buffer." 'string #t 'trusted
  '(path string "Journal file to replay.") '(name string "Unique recovery buffer name."))
(define-signature "journal-ledger-enable" "Create the durable session commit ledger used by journaled changesets." 'string #t 'trusted
  '(path string "New session ledger path."))
(define-signature "proposal-names" "Return pending proposal branch names." 'list-of-string #f 'read)
(define-signature "proposal" "Return source, base version, author, and edits for a proposal." 'any #f 'read
  '(name string "Proposal branch name."))
(define-signature "proposal-overlays"
  "Return current-buffer proposal ghosts rebased through intervening edits." 'list #f 'read)
(define-signature "propose-edits" "Create an inert copy-on-write proposal branch." 'string #f 'read
  '(name string "Unique proposal branch name.") '(author string "Proposed edit author.")
  '(edits list "List of source-version (start end replacement) edits."))
(define-signature "reject-proposal" "Withdraw a proposal without editing its source." 'string #f 'read
  '(name string "Pending proposal branch name."))
(define-signature "reject-proposals"
  "Withdraw every proposal for the current buffer without editing it." 'list-of-string #f 'read)
(define-signature "accept-proposal" "Conflict-check and apply a proposal to its source." 'string #f 'edit
  '(name string "Pending proposal branch name."))
(define-signature "accept-proposals"
  "Preflight and apply every non-overlapping proposal for the current buffer." 'list-of-string #f 'edit)
(define-signature "workspace-id" "Return the workspace identity." 'string #f 'read)
(define-signature "set-workspace-id" "Set the workspace identity." 'string #f 'edit
  '(id string "Workspace identity."))
(define-signature "workspace-roots" "Return the ordered workspace roots." 'list-of-string #f 'read)
(define-signature "add-workspace-root" "Add an absolute workspace root." 'string #f 'edit
  '(path string "Absolute root path."))
(define-signature "workspace-meta-set" "Set an opaque workspace metadata value." 'any #f 'edit
  '(key string "Metadata key.") '(value any "Opaque metadata value."))
(define-signature "workspace-meta-get" "Return an opaque workspace metadata value, or false." 'any #f 'read
  '(key string "Metadata key."))
(define-signature "workspace-meta-keys" "Return every workspace metadata key." 'list-of-string #f 'read)
(define-signature "root-of" "Return the longest workspace root containing a path, or false." 'any #f 'read
  '(path string "Absolute path to resolve."))
(define-signature "resolve-workspace"
  "Resolve a path through the provider chain and configure the workspace; return the claiming provider name or false." 'any #f 'edit
  '(path string "Absolute path to resolve."))
(define-signature "register-workspace-provider"
  "Register a resolution provider at a priority; higher priority is asked first." 'integer #f 'edit
  '(priority integer "Provider priority; higher runs first.")
  '(procedure any "Provider returning a (name id roots meta) claim or false."))
(define-signature "set-workspace-session-provider"
  "Install the trusted provider that discovers cross-session workspaces." 'boolean #t 'trusted
  '(procedure any "Zero-argument procedure returning (session info-or-#f) entries."))
(define-signature "set-workspace-window-provider"
  "Install the trusted host provider that activates a workspace session." 'boolean #t 'trusted
  '(procedure any "Procedure accepting a session name."))
(define-signature "set-workspace-follow-provider"
  "Install the trusted provider that activates a session and follows an agent." 'boolean #t 'trusted
  '(procedure any "Procedure accepting session and agent names."))
(define-signature "set-workspace-buffer-provider"
  "Install trusted policy for activating a buffer in another workspace." 'boolean #t 'trusted
  '(procedure any "Procedure accepting session, buffer name, and path."))
(define-signature "workspace-sessions"
  "Return the workspace sessions reported by the discovery provider." 'list #f 'read)
(define-signature "workspace-announce"
  "Atomically advertise this session's workspace information after conservative reaping." 'boolean #t 'trusted
  '(info string "Opaque display information for this workspace session."))
(define-signature "workspace-current-advertisement"
  "Return structured repository, worktree, agent, activity, proposal, and host metadata." 'object #f 'read)
(define-signature "workspace-announce-current"
  "Atomically publish this session's structured workspace-fabric metadata." 'boolean #t 'trusted)
(define-signature "workspace-reap"
  "Remove stale advertisements only when their corresponding socket is absent." 'integer #t 'trusted)
(define-signature "workspace-switch"
  "Activate a named workspace through the installed window provider." 'any #f 'edit
  '(session string "Session name to activate."))
(define-signature "workspace-follow"
  "Activate a workspace and follow a named agent without replacing saved human context." 'any #f 'edit
  '(session string "Session name to activate.") '(agent string "Agent identity to follow."))
(define-signature "workspace-open-remote-buffer"
  "Activate an advertised buffer in another workspace without losing return context." 'any #f 'edit
  '(session string "Session name to activate.")
  '(buffer string "Buffer name resolved from the session's fresh advertisement."))
(define-signature "workspace-context"
  "Return an identity's saved local workspace context." 'object #f 'read
  '(identity string "Identity to read; omit for the requesting one." optional))
(define-signature "workspace-switcher"
  "Present discovered workspace sessions in the requesting client's picker." 'integer #f 'edit)
(define-signature "set-workspace-dashboard-status-provider"
  "Install trusted local build, test, and attention status policy." 'boolean #t 'trusted
  '(procedure any "Zero-argument procedure returning dashboard status metadata."))
(define-signature "workspace-dashboard-current-status"
  "Return normalized local build, test, and attention status." 'object #f 'read)
(define-signature "workspace-dashboard-summaries"
  "Return attention-first summaries of discovered workspaces." 'list #f 'read)
(define-signature "workspace-dashboard"
  "Open the cross-workspace attention dashboard." 'integer #f 'edit)
(define-signature "set-tmux-command-provider"
  "Install the trusted tmux command runner used by the workspace adapter." 'boolean #t 'trusted
  '(procedure any "Procedure accepting one shell command."))
(define-signature "set-tmux-create-provider"
  "Install trusted policy for creating a missing tmux workspace surface." 'boolean #t 'trusted
  '(procedure any "Procedure accepting session, metadata, and stable target."))
(define-signature "set-tmux-follow-action-provider"
  "Install trusted tmux policy for activating a workspace and following an agent." 'boolean #t 'trusted
  '(procedure any "Procedure accepting session, agent, metadata, and stable target."))
(define-signature "install-tmux-workspace-provider"
  "Install the tmux workspace switch and follow adapters." 'boolean #t 'trusted)
(define-signature "set-git-worktree-command-provider"
  "Install the trusted Git worktree command provider." 'boolean #t 'trusted
  '(procedure any "Procedure accepting Git arguments and returning output."))
(define-signature "set-git-worktree-open-provider"
  "Install trusted host policy for opening a worktree without a running session." 'boolean #t 'trusted
  '(procedure any "Procedure accepting a worktree metadata object."))
(define-signature "git-worktrees"
  "Discover repository worktrees from Git porcelain output." 'list #f 'read)
(define-signature "git-worktree-activate"
  "Activate a worktree through its running session or trusted host policy." 'any #f 'edit
  '(path string "A path present in fresh Git worktree discovery."))
(define-signature "git-worktree-picker"
  "Present repository worktrees in the requesting client's picker." 'integer #f 'edit)
(define-signature "git-worktree-create"
  "Create a Git worktree and delegate opening it to trusted host policy." 'any #t 'trusted
  '(path string "New worktree path.") '(branch string "Branch to check out."))
(define-signature "announce-presence" "Announce a string presence field for the requesting identity." 'string #f 'read
  '(key string "Presence field name.") '(value string "Presence field value."))
(define-signature "presence" "Return a client's announced presence fields (default the requester)." 'list #f 'read
  '(name string "Client identity to inspect."))
(define-signature "forget-presence" "Clear the requesting identity's announced presence." 'string #f 'read)
(define-signature "roster" "Return every live client joined with profile, derived edit activity, and announced presence." 'list #f 'read)
(define-signature "announce-location" "Publish the requester's current buffer and cursor as followable presence." 'string #f 'read)
(define-signature "steer-to" "Move a client's view to where a rostered name announced it is; false if unavailable." 'any #f 'edit
  '(name string "Rostered identity whose announced location to jump to.")
  '(client string "Connected client to steer."))
(define-signature "open-picker" "Present a labeled menu to the requesting client; each item is (label thunk)." 'integer #f 'edit
  '(items list "List of (label thunk) menu entries."))
(define-signature "picker-items" "Return the requesting client's picker labels." 'list-of-string #f 'read)
(define-signature "picker-index" "Return the requesting client's highlighted picker index." 'integer #f 'read)
(define-signature "picker-open?" "Report whether the requesting client has an open picker." 'boolean #f 'read)
(define-signature "open-completion" "Open a version-stamped completion menu over a byte range." 'integer #f 'edit
  '(items list "List of (label replacement) candidates.")
  '(start integer "Replacement start byte.") '(end integer "Replacement end byte.")
  '(query string "Text used for filtering and ranking."))
(define-signature "completion-items" "Return visible completion labels in ranked order." 'list-of-string #f 'read)
(define-signature "completion-index" "Return the highlighted completion index." 'integer #f 'read)
(define-signature "completion-open?" "Report whether a completion menu is open." 'boolean #f 'read)
(define-signature "completion-query" "Return the active completion filter text." 'string #f 'read)
(define-signature "completion-move" "Move the completion highlight with wraparound." 'integer #f 'edit
  '(delta integer "Signed candidate offset."))
(define-signature "completion-choose" "Apply the highlighted candidate if its source version is current." 'any #f 'edit)
(define-signature "git-current-branch" "Return the current git branch name." 'string #f 'read)
(define-signature "git-status-entries" "Return parsed git status --porcelain (status-code path) entries." 'list #f 'read)
(define-signature "git-status-text" "Return a human-readable git status summary." 'string #f 'read)
(define-signature "git-blame-line" "Return the first porcelain blame line for a file and one-based line." 'string #f 'read
  '(file string "Repository-relative file path.") '(line integer "One-based line number."))
(define-signature "git-status" "Open the Magit-style git status buffer; return its entry count." 'integer #f 'edit)
(define-signature "lsp-register-server" "Register the language server command for a filetype." 'string #t 'trusted
  '(ft string "Filetype key.") '(command string "Server command line."))
(define-signature "lsp-set-configuration" "Set a JSON-compatible workspace/configuration section value." 'any #t 'trusted
  '(section string "Configuration section name.") '(value any "JSON-compatible value."))
(define-signature "lsp-configuration" "Return a configured LSP section value or JSON null." 'any #f 'read
  '(section string "Configuration section name."))
(define-signature "lsp-start" "Spawn and initialize a language server for a filetype; return its connection id." 'integer #t 'trusted
  '(ft string "Filetype key.") '(command string "Server command line.") '(root string "Workspace root path."))
(define-signature "lsp-stop" "Shut down and terminate every language server instance for a filetype." 'boolean #t 'trusted
  '(ft string "Filetype key."))
(define-signature "lsp-ready?" "Report whether every server instance for a filetype finished its handshake." 'boolean #f 'read
  '(ft string "Filetype key."))
(define-signature "lsp-encoding" "Return a filetype server's negotiated position encoding." 'any #f 'read
  '(ft string "Filetype key."))
(define-signature "lsp-open" "Send textDocument/didOpen for the current buffer." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-sync" "Send negotiated incremental or full textDocument/didChange for the current buffer." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-diagnostics" "Return the current buffer's diagnostics as (line character severity message)." 'list #f 'read
  '(ft string "Filetype key."))
(define-signature "lsp-definition" "Request the definition at the cursor; the callback receives (path line character) or #f." 'boolean #t 'read
  '(ft string "Filetype key.") '(k any "Continuation receiving the location or #f."))
(define-signature "lsp-definition-jump" "Request a definition and jump the requesting client with stale-position mapping." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-references" "Request references to the symbol at the cursor; the callback receives a list of (path line character)." 'boolean #t 'read
  '(ft string "Filetype key.") '(k any "Continuation receiving the locations."))
(define-signature "lsp-reference-picker" "Request references at the cursor and present them in the requesting client's picker." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-workspace-symbols" "Search every filetype server and return merged (name path line character) entries." 'boolean #t 'read
  '(ft string "Filetype key.") '(query string "Symbol query.")
  '(k any "Continuation receiving normalized symbols."))
(define-signature "lsp-symbol-picker" "Search workspace symbols and present jump targets in the requesting client's picker." 'boolean #f 'edit
  '(ft string "Filetype key.") '(query string "Symbol query."))
(define-signature "lsp-document-symbols" "Return current-document symbols as hierarchical (name path line character) entries." 'boolean #t 'read
  '(ft string "Filetype key.") '(k any "Continuation receiving normalized symbols."))
(define-signature "lsp-document-symbol-picker" "Present current-document symbols as jump targets in the requesting client's picker." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-hover" "Request hover text at the cursor; the callback receives a string or #f." 'boolean #t 'read
  '(ft string "Filetype key.") '(k any "Continuation receiving the hover text or #f."))
(define-signature "lsp-hover-message" "Request hover text at the cursor and post it to the editor message stream." 'boolean #f 'read
  '(ft string "Filetype key."))
(define-signature "lsp-inlay-hints" "Request and display version-stamped inlay hints for the current buffer." 'boolean #f 'read
  '(ft string "Filetype key."))
(define-signature "lsp-completion" "Request completion at the cursor and open the requesting client's version-stamped menu." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-rename" "Rename the symbol at the cursor and atomically apply the returned WorkspaceEdit." 'boolean #f 'edit
  '(ft string "Filetype key.") '(new-name string "Replacement symbol name."))
(define-signature "lsp-format" "Format the current document with exact-version transactional application." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-format-options" "Return the live FormattingOptions object for a filetype." 'any #f 'read
  '(ft string "Filetype key."))
(define-signature "lsp-set-format-options" "Configure tab size and space indentation for a filetype." 'any #f 'edit
  '(ft string "Filetype key.") '(tab-size integer "Positive tab width.")
  '(insert-spaces boolean "Use spaces rather than tabs."))
(define-signature "lsp-range-format" "Format the primary selection with exact-version transactional application." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-code-actions" "Request code actions; callback receives (title . action) entries." 'boolean #t 'read
  '(ft string "Filetype key.") '(k any "Continuation receiving actions."))
(define-signature "lsp-code-action-picker" "Request code actions and open the requesting client's action picker." 'boolean #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-apply-action" "Apply a code action's WorkspaceEdit and/or command." 'boolean #t 'edit
  '(ft string "Filetype key.") '(action any "Raw LSP CodeAction or Command object."))
(define-signature "lsp-diagnostic-picker" "Present current-buffer diagnostics as navigable picker entries." 'integer #f 'edit
  '(ft string "Filetype key."))
(define-signature "lsp-goto" "Steer a client to an LSP location, opening the file if needed." 'any #t 'trusted
  '(client string "Client to move.") '(ft string "Filetype key.") '(location any "A (path line character) location."))
(define-signature "ts-languages" "Return registered in-process tree-sitter grammar names." 'list-of-string #f 'read)
(define-signature "ts-parse" "Parse the current buffer and return its tree-sitter root node type." 'string #f 'read
  '(language string "Registered grammar name."))
(define-signature "ts-query" "Run a tree-sitter query; return (capture node-type start-byte end-byte) entries." 'list #f 'read
  '(language string "Registered grammar name.")
  '(query string "Tree-sitter S-expression query source."))
(define-signature "ts-query-range" "Run a tree-sitter query in a half-open byte range." 'list #f 'read
  '(language string "Registered grammar name.")
  '(query string "Tree-sitter S-expression query source.")
  '(start integer "Inclusive current-buffer byte offset.")
  '(end integer "Exclusive current-buffer byte offset."))
(define-signature "ts-node-at" "Return (node-type start-byte end-byte) for the innermost named node at an offset." 'any #f 'read
  '(language string "Registered grammar name.") '(offset integer "Byte offset."))
(define-signature "ts-status" "Return (cached-version full-parses incremental-parses replayed-edits source-rebuilds point-passes query-executions query-captures)." 'list #f 'read
  '(language string "Registered grammar name."))
(define-signature "ts-changed-ranges"
  "Return (from-version to-version ranges) for the last parse transition; each range is (start-byte end-byte start-row start-column end-row end-column)." 'list #f 'read
  '(language string "Registered grammar name."))
(define-signature "ts-select" "Replace selections with every node captured by a tree-sitter query." 'integer #f 'edit
  '(language string "Registered grammar name.") '(query string "Tree-sitter query source."))
(define-signature "ts-expand" "Expand every selection to its next containing named syntax node." 'integer #f 'edit
  '(language string "Registered grammar name."))
(define-signature "ts-children" "Replace selections with the named children of their spanning syntax nodes." 'integer #f 'edit
  '(language string "Registered grammar name."))
(define-signature "ts-set-highlighting" "Register a grammar query and (capture face) mappings." 'integer #f 'edit
  '(language string "Registered grammar name.") '(query string "Highlight query source.")
  '(mappings list "List of (capture face) string pairs."))
(define-signature "ts-highlight-enable" "Enable configured tree-sitter highlighting for the current buffer." 'string #f 'edit
  '(language string "Configured grammar name."))
(define-signature "ts-highlight-disable" "Disable tree-sitter highlighting for the current buffer." 'boolean #f 'edit)
(define-signature "ts-current-highlight-spans" "Return neutral (start end face capture) highlight spans." 'list #f 'read)
(define-signature "ts-register-filetype" "Route a filetype name to a registered tree-sitter grammar." 'string #f 'edit
  '(filetype string "Editor filetype name.") '(language string "Registered grammar name."))
(define-signature "ts-register-extension" "Route a filename extension to a registered syntax filetype." 'string #f 'edit
  '(extension string "Filename extension without a dot.") '(filetype string "Registered filetype name."))
(define-signature "set-buffer-filetype" "Set the current buffer's filetype and enable its configured highlighting." 'string #f 'edit
  '(filetype string "Registered filetype name."))
(define-signature "infer-buffer-filetype" "Infer syntax from the current buffer path, returning an empty string when unmatched." 'string #f 'edit)
(define-signature "buffer-filetype" "Return the current buffer's filetype or an empty string." 'string #f 'read)
(define-signature "ts-current-language" "Return the grammar routed from the current buffer's filetype." 'string #f 'read)
(define-signature "syntax-select" "Select query captures using the current buffer's inferred grammar." 'integer #f 'edit
  '(query string "Tree-sitter query source."))
(define-signature "syntax-expand" "Expand selections using the inferred current grammar." 'integer #f 'edit)
(define-signature "syntax-children" "Select named children using the inferred current grammar." 'integer #f 'edit)
(define-signature "syntax-node-at" "Return the inferred grammar's innermost node at a byte offset." 'any #f 'read
  '(offset integer "Byte offset."))
