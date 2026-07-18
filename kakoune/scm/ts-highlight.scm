;; syntax highlighting from the syntax tree (DESIGN §7.1, §8.4): this
;; extension CONFIGURES the hot path — the highlights query and the
;; capture->face mapping — and the render pass executes entirely in core.
;; No scheme runs while drawing. Replacing the registration below at the
;; REPL restyles the next draw: the live/late-bound bar applies to the
;; render pipeline too.
;;
;; Note: definitions from ts-objects.scm (the filetype registry) are
;; referenced only inside closures, which s7 resolves at call time, so
;; load order between the ts-*.scm files does not matter.

(kak-ts-set-highlighting "c"
  "[\"return\" \"if\" \"else\" \"while\" \"for\" \"do\" \"break\" \"continue\"
    \"switch\" \"case\" \"default\" \"goto\" \"struct\" \"enum\" \"union\"
    \"typedef\" \"static\" \"extern\" \"inline\" \"const\" \"sizeof\"] @keyword
   (primitive_type) @type
   (type_identifier) @type
   (string_literal) @string
   (system_lib_string) @string
   (char_literal) @string
   (number_literal) @value
   (comment) @comment
   (preproc_directive) @meta
   (call_expression function: (identifier) @function)
   (function_declarator declarator: (identifier) @function)"
  (list "keyword=keyword" "type=type" "string=string" "value=value"
        "comment=comment" "meta=meta" "function=function"))

;; the dogfood grammar: the editor's own extension language, so these very
;; files highlight and structurally edit through the machinery they define
(kak-ts-set-highlighting "scheme"
  "(comment) @comment
   (block_comment) @comment
   (string) @string
   (character) @string
   (number) @value
   (boolean) @value
   (keyword) @keyword
   (list . (symbol) @function)"
  (list "comment=comment" "string=string" "value=value"
        "keyword=keyword" "function=function"))

;; enable on the current window; grammar inferred from the buffer's filetype
(kak-define-command "ts-highlight-enable"
  (lambda ()
    (kak-exec (string-append "try %{ add-highlighter window/kmacs-ts tree-sitter "
                             (kmacs--ts-lang) " }"))))

;; auto-enable: any window whose buffer gains a registered filetype
(kak-on-hook "WinSetOption" "filetype=.*"
  (lambda (param)
    (let* ((eq (char-position #\= param))
           (ft (substring param (+ eq 1)))
           (lang (hash-table-ref kmacs--ts-filetypes ft)))
      (when lang
        (kak-exec (string-append "try %{ add-highlighter window/kmacs-ts tree-sitter "
                                 lang " }"))))))
