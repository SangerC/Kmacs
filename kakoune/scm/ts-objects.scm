;; structural text objects: interactive structural editing over the
;; tree-sitter FFI (DESIGN §7.1). Split per §8.4: the per-node work
;; (parse, descend, climb) runs in core primitives; this extension owns
;; policy — which grammar serves which filetype, and what the user-facing
;; commands are. Pure scheme over the FFI, nothing in core.

(define kmacs--ts-filetypes (make-hash-table))

(define (kak-ts-register-filetype filetype lang)
  "(kak-ts-register-filetype filetype lang) route a kakoune filetype to a tree-sitter grammar"
  (hash-table-set! kmacs--ts-filetypes filetype lang)
  #t)

(kak-ts-register-filetype "c" "c")
(kak-ts-register-filetype "scheme" "scheme")

(define (kmacs--ts-lang)
  (let* ((ft (kak-option "filetype"))
         (lang (hash-table-ref kmacs--ts-filetypes ft)))
    (or lang
        (error 'kak-error
               (format #f "no tree-sitter grammar registered for filetype '~A'" ft)))))

;; the interactive commands: grammar inferred from the buffer's filetype,
;; so `:ts-expand` just works in any registered buffer (bind to taste)
(kak-define-command "ts-expand"
  (lambda () (kak-ts-expand (kmacs--ts-lang))))

(kak-define-command "ts-children"
  (lambda () (kak-ts-children (kmacs--ts-lang))))

(kak-define-command "ts-select"
  (lambda (query) (kak-ts-select (kmacs--ts-lang) query)))

(kak-defsig "kak-ts-register-filetype" "route a kakoune filetype to a tree-sitter grammar" 'boolean #f
  '("filetype" string "kakoune filetype option value")
  '("lang" string "tree-sitter grammar name"))
(kmacs--wrap-contract! "kak-ts-register-filetype")
