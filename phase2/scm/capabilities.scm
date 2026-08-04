;;; Capability profiles are injected worlds: confined code sees a pure base
;;; plus explicitly granted editor procedures. Everything else callable in the
;;; root image is shadowed, closing confused-deputy paths through extensions.

(define *capability-profiles* '())

(define (define-capability-profile name grants)
  (set! *capability-profiles*
        (put-entry (canonical-name name) grants *capability-profiles*))
  name)

(define (capability-profile? name)
  (if (get-entry (canonical-name name) *capability-profiles*) #t #f))

(define *capability-safe-base*
  '(+ - * / = < > <= >= abs min max modulo quotient remainder
    car cdr cons list append reverse length map for-each member assoc
    null? pair? list? string-append substring string=? string?
    string->symbol symbol->string string->number number->string
    object->string string->list list->string string-ref
    eq? eqv? equal? not boolean? integer? number? procedure? symbol?
    apply values error catch format char=? char? vector? vector->list))

(define *capability-denied*
  '(rootlet curlet outlet funclet unlet varlet cutlet sublet owlet
    symbol->value symbol-table *s7* symbol-access setter
    eval eval-string load autoload require *load-path* c-load
    open-output-file open-input-file call-with-output-file call-with-input-file
    with-output-to-file with-input-from-file delete-file directory->list
    file-exists? file-mtime getenv setenv system directory? open-output-string
    exit emergency-exit abort))

(define (capability-environment profile)
  (let ((grants (get-entry profile *capability-profiles*))
        (environment (inlet)))
    (unless grants (error 'capability-denied "unknown capability profile"))
    (for-each (lambda (symbol)
                (varlet environment symbol (symbol->value symbol (rootlet))))
              *capability-safe-base*)
    (for-each (lambda (symbol)
                (varlet environment symbol (symbol->value symbol (rootlet))))
              grants)
    (let ((allowed (make-hash-table))
          (deny (lambda (symbol)
                  (catch #t
                    (lambda ()
                      (varlet environment symbol
                              (lambda arguments
                                (error 'capability-denied
                                       (format #f "~A is not granted" symbol)))))
                    (lambda ignored #f)))))
      (for-each (lambda (symbol) (hash-table-set! allowed symbol #t))
                *capability-safe-base*)
      (for-each (lambda (symbol) (hash-table-set! allowed symbol #t)) grants)
      (for-each
        (lambda (binding)
          (let ((symbol (car binding)) (value (cdr binding)))
            (when (and (not (hash-table-ref allowed symbol))
                       (or (procedure? value) (macro? value)))
              (deny symbol))))
        (rootlet))
      (for-each deny *capability-denied*))
    environment))

(define-capability-profile
  "readonly"
  '(core-buffer-text core-buffer-version core-buffer-length core-buffer-slice
    core-buffer-codepoints core-buffer-name core-buffer-names
    core-buffer-path core-buffer-modified?
    core-current-client core-current-profile
    core-storage-stats
    core-changes-since
    clients client-profile author-stats client-activity
    selections selection-ranges selected-texts
    search-buffer prompt-open? prompt-text prompt-label
    fuzzy-score fuzzy-match? fuzzy-filter picker-query jump-list
    macro-keys macro-recording?
    window-count active-window-index window-buffers render-windows
    recenter recenter-serial line-index-at
    buffer-folds folded? fold-at
    modified-buffers
    hook-names hook-documentation
    key-bindings all-key-bindings describe-key
    regex-matches regex-captures
    proposal-names proposal proposal-overlays propose-edits reject-proposal reject-proposals
    mode option register register-typed-entries mark mark-entries messages command-names command-documentation
    shared-register-get
    workspace-id workspace-roots workspace-meta-get workspace-meta-keys root-of
    workspace-sessions workspace-current-advertisement workspace-context
    announce-presence presence forget-presence roster announce-location
    picker-items picker-index picker-open?
    completion-items completion-index completion-open? completion-query
    git-current-branch git-status-entries git-status-text git-blame-line
    lsp-ready? lsp-encoding lsp-configuration lsp-format-options
    lsp-diagnostics lsp-hover-message lsp-inlay-hints
    ts-languages ts-parse ts-query ts-query-range ts-node-at ts-status ts-changed-ranges ts-current-highlight-spans
    buffer-filetype ts-current-language syntax-node-at
    signature-names signature-documentation tool-schemas invoke-tool
    face face-names faces face-serial theme theme-names render-faces
    render-view render-view-window))

(define-capability-profile
  "editor"
  '(core-buffer-text core-buffer-version core-buffer-length core-buffer-slice
    core-buffer-codepoints core-buffer-name core-buffer-names core-buffer-create
    core-buffer-path core-buffer-modified?
    core-current-client core-current-profile
    core-storage-stats
    core-changes-since
    core-apply-transaction core-rebase-transaction
    core-undo core-redo core-transactions core-stop
    clients client-profile author-stats client-activity
    selections selection-ranges selected-texts
    proposal-names proposal proposal-overlays propose-edits reject-proposal reject-proposals
    accept-proposal accept-proposals
    set-selections replace-selections insert-text replace-selection apply-changeset switch-buffer
    open-file save-buffer reload-buffer merge-disk-buffer fork-buffer
    yank-selections delete-selections paste-register undo redo
    move-characters move-line-boundary select-next-word select-previous-word
    move-lines select-line
    search-buffer select-matches select-all-matches select-matches-within
    replace-all replace-within indent-selections dedent-selections toggle-comment
    regex-matches regex-captures select-regex-matches select-regex-within regex-replace-all
    split-selections keep-selections remove-selections
    prompt-open? prompt-text prompt-label key-bindings all-key-bindings describe-key
    fuzzy-score fuzzy-match? fuzzy-filter picker-query
    record-jump jump-back jump-forward jump-list
    macro-keys macro-recording?
    window-count active-window-index window-buffers render-windows
    recenter recenter-serial line-index-at
    buffer-folds folded? fold-at set-folds add-fold unfold-at clear-folds
    handle-mouse activate-window
    pipe-selections pipe-to-selections
    modified-buffers write-all hook-names hook-documentation
    split-window split-window-beside close-window only-window next-window previous-window
    upcase-selections downcase-selections swap-case-selections
    surround-selections unsurround-selections trim-trailing-whitespace
    search-next search-previous
    workspace-id set-workspace-id workspace-roots add-workspace-root
    workspace-meta-set workspace-meta-get workspace-meta-keys root-of
    resolve-workspace register-workspace-provider workspace-sessions workspace-current-advertisement
    workspace-switch workspace-follow workspace-switcher
    announce-presence presence forget-presence roster announce-location steer-to
    open-picker picker-items picker-index picker-open?
    open-completion completion-items completion-index completion-open?
    completion-query completion-move completion-choose
    git-current-branch git-status-entries git-status-text git-blame-line git-status
    lsp-ready? lsp-encoding lsp-configuration lsp-diagnostics lsp-open lsp-sync
    lsp-definition-jump lsp-reference-picker lsp-symbol-picker
    lsp-document-symbols lsp-document-symbol-picker
    lsp-diagnostic-picker lsp-hover-message lsp-inlay-hints
    lsp-completion
    lsp-rename lsp-format lsp-format-options lsp-set-format-options lsp-range-format
    lsp-code-action-picker
    ts-languages ts-parse ts-query ts-query-range ts-node-at ts-status ts-changed-ranges ts-select ts-expand ts-children
    ts-set-highlighting ts-highlight-enable ts-highlight-disable ts-current-highlight-spans
    ts-register-filetype ts-register-extension set-buffer-filetype infer-buffer-filetype
    buffer-filetype ts-current-language
    syntax-select syntax-expand syntax-children syntax-node-at
    mode set-mode option set-option register set-register register-typed-entries
    mark mark-entries set-mark set-unnamed-mark jump-mark open-mark-picker open-register-picker messages
    shared-register-set shared-register-get shared-register-push shared-register-pull
    command-names command-documentation define-command execute-command
    map-key key-binding handle-key add-hook run-hook
    signature-names signature-documentation tool-schemas invoke-tool
    face face-names faces face-serial theme theme-names render-faces
    render-view render-view-window))

(define (session-evaluate expression)
  (catch #t
    (lambda ()
      (restore-selection-context)
      (let ((profile (core-current-profile)))
        (let ((result
                (if (or (not profile) (string=? profile "trusted"))
                    (eval-string expression)
                    (eval-string expression (capability-environment profile)))))
          (save-selection-context)
          ;; the catch-all: whatever route a request took to change the buffer,
          ;; the change is announced before the request is called finished
          (note-buffer-change)
          (run-hook "request-complete")
          (list #t result))))
    (lambda error
      (save-selection-context)
      (note-buffer-change)
      (run-hook "request-complete")
      (list #f error))))
