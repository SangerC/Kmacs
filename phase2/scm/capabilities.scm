;;; Capability profiles are injected worlds: confined code sees a pure base
;;; plus explicitly granted editor procedures. Everything else in the root
;;; image is shadowed, closing confused-deputy paths through extensions.
;;;
;;; EVERYTHING, and the word is load-bearing. This swept only the bindings that
;;; were procedures or macros, on the reasoning that authority is something you
;;; call. It is not: a free variable that is not in the injected environment
;;; resolves in the rootlet, so every data global was readable AND writable
;;; from a confined client -- and the editor's data globals are registries
;;; full of procedures. `*commands*` alone is a hundred and fifty of them, so
;;;
;;;   (apply (car (cdr (assoc "delete" *commands*))) (list))
;;;
;;; edited the buffer from a `readonly` profile: every grant list in this file
;;; was decoration. `*hooks*`, `*keymaps*`, `*decorations*`, `*pickers*` and
;;; every `*...-provider*` were the same door. `set!` on one of those names
;;; wrote through to the rootlet, so a confined client could also rewrite
;;; `*permission-rules*` to approve itself, and `*stdout*` plus the granted
;;; `format` reached the session's own output.
;;;
;;; The rule is now the one the design always claimed: an injected environment
;;; is a WHITELIST. A binding is either granted or shadowed, whatever its type,
;;; and `set!` lands on the shadow rather than on the global.

(define *capability-profiles* '())

(define (define-capability-profile name grants)
  (set! *capability-profiles*
        (put-entry (canonical-name name) grants *capability-profiles*))
  name)

(define (capability-profile? name)
  (if (get-entry (canonical-name name) *capability-profiles*) #t #f))

;; Whether a profile grants a name. Confined code never calls this -- it is for
;; the few places that have to tell one caller's authority from another's
;; INSIDE an operation both are allowed to reach, where a single grant is too
;; blunt an answer. `#f` and "trusted" are the unconfined session, which
;; `session-evaluate` never wraps in an environment at all.
(define (capability-grants? profile symbol)
  (or (not profile) (string=? profile "trusted")
      (let ((grants (get-entry (canonical-name profile) *capability-profiles*)))
        (and grants (memq symbol grants) #t))))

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

;; Symbols s7 will not let anything shadow, because it marks them CONSTANT:
;; `varlet` refuses them in any environment, so no arrangement of injected
;; bindings can hide them. That is not a detail, it is the ceiling on what
;; shadowing can do, and `unlet` is the proof -- it exists to hand back the
;; original value of every built-in that has been shadowed, which is exactly
;; the sandbox undone:
;;
;;   ((let-ref (unlet) (string->symbol "system")) "...")
;;
;; ran a shell command from a `readonly` profile. So these are refused at the
;; SOURCE instead, before the expression is evaluated. That is sound rather
;; than a patch over a symptom: naming a binding is the only way to reach one
;; once the data globals are shadowed, since every primitive that turns a
;; symbol back into a value -- `symbol->value`, `eval`, `let-ref` on a let you
;; obtained some other way -- is either shadowed here or on this list.
;;
;; A quoted occurrence is refused too. Rejecting `(assoc 'let-ref table)` is a
;; false positive, and the alternative is a scanner that has to know which
;; positions evaluate, which is how this kind of check usually ends up wrong.
(define *capability-unshadowable*
  '(unlet let-ref let-set! *s7*
    *unbound-variable-hook* *missing-close-paren-hook* *load-hook*
    *autoload-hook* *error-hook* *read-error-hook* *rootlet-redefinition-hook*))

(define (capability--forbidden form)
  (cond ((symbol? form) (and (memq form *capability-unshadowable*) form))
        ((pair? form) (or (capability--forbidden (car form))
                          (capability--forbidden (cdr form))))
        ((vector? form) (capability--forbidden (vector->list form)))
        (else #f)))

;; Reads the request's text and refuses it whole if any form mentions one of
;; them. Reading twice -- once to check, once to evaluate -- costs a parse per
;; confined request and keeps evaluation semantics exactly as they were.
(define (capability-check-expression expression)
  (let ((port (open-input-string expression)))
    (let loop ()
      (let ((form (read port)))
        (cond ((eof-object? form) #t)
              ((capability--forbidden form)
               => (lambda (symbol)
                    (error 'capability-denied
                           (format #f "~A is not granted" symbol))))
              (else (loop)))))))

;; The exceptions to "shadow everything", and the list is short on purpose.
;; `else` is not a value a caller uses, it is the symbol `cond` looks for, and
;; shadowing it turns every `cond` fallthrough in confined code into a call to
;; the deny stub. `pi` is a number. Nothing else in the rootlet is inert enough
;; to be worth an exception -- the ports are authority, `*s7*` is settable, and
;; every `*name*` the image defines is an editor registry.
(define *capability-constants* '(else pi))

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
    ;; A shadow that could not be installed used to be swallowed, which is how
    ;; `unlet` sat open: the sweep looked like it covered everything and was
    ;; quietly failing on the twelve symbols s7 marks constant. It now raises
    ;; unless the symbol is a KNOWN unshadowable one, so an s7 that adds a
    ;; constant binding breaks the image loudly instead of opening a door.
    (let ((allowed (make-hash-table))
          (deny (lambda (symbol)
                  (catch #t
                    (lambda ()
                      (varlet environment symbol
                              (lambda arguments
                                (error 'capability-denied
                                       (format #f "~A is not granted" symbol)))))
                    (lambda ignored
                      (unless (memq symbol *capability-unshadowable*)
                        (error 'capability-broken
                               (format #f "~A cannot be shadowed" symbol)))
                      #f)))))
      (for-each (lambda (symbol) (hash-table-set! allowed symbol #t))
                *capability-safe-base*)
      (for-each (lambda (symbol) (hash-table-set! allowed symbol #t)) grants)
      (for-each
        (lambda (binding)
          (let ((symbol (car binding)))
            (unless (or (hash-table-ref allowed symbol)
                        (memq symbol *capability-constants*))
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
    workspace-dashboard-current-status workspace-dashboard-summaries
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
    workspace-switch workspace-follow workspace-switcher workspace-dashboard
    workspace-dashboard-current-status workspace-dashboard-summaries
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
                    (begin
                      (capability-check-expression expression)
                      (eval-string expression (capability-environment profile))))))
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
