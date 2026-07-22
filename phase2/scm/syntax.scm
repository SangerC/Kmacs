;;; Structural syntax policy over the in-process tree-sitter library service.
;;; The native first checkpoint owns grammar linking and parsing only.

(define (ts-languages) (core-ts-languages))
(define (ts-parse language) (core-ts-parse language))
(define (ts-query language query) (core-ts-query language query))
(define (ts-query-range language query start end)
  (core-ts-query-range language query start end))

(define (ts-select language query)
  (let ((ranges (map (lambda (capture) (list (caddr capture) (cadddr capture)))
                     (ts-query language query))))
    (set-selections ranges)
    (length ranges)))

(define (ts-node-at language offset) (core-ts-node-at language offset))
(define (ts-status language) (core-ts-status language))
(define (ts-changed-ranges language) (core-ts-changed-ranges language))

(define (ts-expand language)
  (let ((ranges
          (map (lambda (selection)
                 (let ((node (core-ts-expand language
                               (min (car selection) (cadr selection))
                               (max (car selection) (cadr selection)))))
                   (if node (list (cadr node) (caddr node)) selection)))
               (selections))))
    (set-selections ranges)
    (length ranges)))

(define (ts-children language)
  (let ((ranges
          (apply append
            (map (lambda (selection)
                   (map (lambda (node) (list (cadr node) (caddr node)))
                        (core-ts-children language
                          (min (car selection) (cadr selection))
                          (max (car selection) (cadr selection)))))
                 (selections)))))
    (set-selections ranges)
    (length ranges)))

;;; Highlight policy: query and capture->face maps are live Scheme data. The
;;; native query service returns neutral byte ranges; render-view carries them
;;; to viewers without teaching either core or terminal about language syntax.
(define *ts-highlight-configs* '())      ; grammar -> (query mappings generation)
(define *ts-highlight-buffers* '())      ; buffer -> grammar
(define *ts-highlight-cache* '())        ; buffer -> (version grammar generation spans)
(define *ts-highlight-generation* 0)

(define (ts-set-highlighting language query mappings)
  (unless (and (string? language) (string? query) (list? mappings))
    (error 'wrong-type-arg "highlight config must be language, query, mapping list"))
  (for-each
    (lambda (mapping)
      (unless (and (list? mapping) (= (length mapping) 2)
                   (string? (car mapping)) (string? (cadr mapping)))
        (error 'wrong-type-arg "highlight mapping must be (capture face)")))
    mappings)
  ;; Compile once now so an invalid live configuration fails at registration,
  ;; not later while a viewer is rendering.
  (ts-query language query)
  (set! *ts-highlight-generation* (+ *ts-highlight-generation* 1))
  (set! *ts-highlight-configs*
        (put-entry language
                   (list query
                         (map (lambda (mapping) (list (car mapping) (cadr mapping)))
                              mappings)
                         *ts-highlight-generation*)
                   *ts-highlight-configs*))
  ;; A grammar configuration may serve several buffers. Configuration changes
  ;; are rare, so invalidating the small policy cache is simpler and exact.
  (set! *ts-highlight-cache* '())
  (core-view-changed)
  (length mappings))

(define (ts-highlight-enable language)
  (unless (get-entry language *ts-highlight-configs*)
    (error 'unknown-highlight-config "no highlighting query for grammar"))
  (set! *ts-highlight-buffers*
        (put-entry (core-buffer-name) language *ts-highlight-buffers*))
  (set! *ts-highlight-cache*
        (remove-key (core-buffer-name) *ts-highlight-cache*))
  (core-view-changed)
  language)

(define (ts-highlight-disable)
  (set! *ts-highlight-buffers*
        (remove-key (core-buffer-name) *ts-highlight-buffers*))
  (set! *ts-highlight-cache*
        (remove-key (core-buffer-name) *ts-highlight-cache*))
  (core-view-changed)
  #t)

(define (ts-current-highlight-spans)
  (let* ((buffer (core-buffer-name))
         (version (core-buffer-version))
         (language (get-entry buffer *ts-highlight-buffers*))
         (config (and language (get-entry language *ts-highlight-configs*))))
    (if (not config) '()
        (let ((cached (get-entry buffer *ts-highlight-cache*)))
          (if (and cached (= version (car cached))
                   (string=? language (cadr cached))
                   (= (caddr config) (caddr cached)))
              (cadddr cached)
              (let ((mappings (cadr config)))
                (let loop ((captures (ts-query language (car config))) (out '()))
                  (if (null? captures)
                      (let ((spans (reverse out)))
                        (set! *ts-highlight-cache*
                              (put-entry buffer
                                         (list version language (caddr config) spans)
                                         *ts-highlight-cache*))
                        spans)
                      (let* ((mapping (assoc (car (car captures)) mappings))
                             (face (and mapping (cadr mapping))))
                        (loop (cdr captures)
                              (if face
                                  (cons (list (caddr (car captures))
                                              (cadddr (car captures)) face
                                              (car (car captures))) out)
                                  out)))))))))))

(ts-set-highlighting "c"
  "\"return\" @keyword
   (primitive_type) @type
   (number_literal) @value
   (string_literal) @string
   (comment) @comment
   (function_declarator declarator: (identifier) @function)"
  (list (list "keyword" "keyword") (list "type" "type")
        (list "value" "value") (list "string" "string")
        (list "comment" "comment") (list "function" "function")))

(ts-set-highlighting "scheme"
  "(comment) @comment (string) @string (number) @value
   (boolean) @value (keyword) @keyword (list . (symbol) @function)"
  (list (list "comment" "comment") (list "string" "string")
        (list "value" "value") (list "keyword" "keyword")
        (list "function" "function")))

;;; Filetype routing is Scheme policy and buffer-local. User-facing structural
;;; commands infer their grammar instead of requiring language arguments.
(define *ts-filetypes* '())             ; filetype -> grammar
(define *ts-buffer-filetypes* '())      ; buffer -> filetype
(define *ts-extensions* '())            ; lowercase extension -> filetype

(define (ts-register-filetype filetype language)
  (unless (member language (ts-languages))
    (error 'unknown-grammar "cannot route to an unregistered grammar"))
  (set! *ts-filetypes* (put-entry filetype language *ts-filetypes*))
  language)

(define (ts-register-extension extension filetype)
  (unless (get-entry filetype *ts-filetypes*)
    (error 'unknown-filetype "cannot route extension to an unknown filetype"))
  (let ((key (list->string (map char-downcase (string->list extension)))))
    (set! *ts-extensions* (put-entry key filetype *ts-extensions*))
    filetype))

(define (path-extension path)
  (let loop ((i (- (string-length path) 1)))
    (cond ((< i 0) "")
          ((char=? (string-ref path i) #\/) "")
          ((char=? (string-ref path i) #\.)
           (list->string
             (map char-downcase
                  (string->list (substring path (+ i 1) (string-length path))))))
          (else (loop (- i 1))))))

(define (infer-buffer-filetype)
  (let* ((path (core-buffer-path))
         (filetype (and path (get-entry (path-extension path) *ts-extensions*))))
    (if filetype (set-buffer-filetype filetype) "")))

(define (forget-buffer-syntax name)
  (set! *ts-buffer-filetypes* (remove-key name *ts-buffer-filetypes*))
  (set! *ts-highlight-buffers* (remove-key name *ts-highlight-buffers*))
  (set! *ts-highlight-cache* (remove-key name *ts-highlight-cache*))
  name)

(define (set-buffer-filetype filetype)
  (let ((language (get-entry filetype *ts-filetypes*)))
    (unless language (error 'unknown-filetype "no tree-sitter grammar for filetype"))
    (set! *ts-buffer-filetypes*
          (put-entry (core-buffer-name) filetype *ts-buffer-filetypes*))
    (ts-highlight-enable language)
    filetype))

(define (buffer-filetype)
  (or (get-entry (core-buffer-name) *ts-buffer-filetypes*) ""))

(define (ts-current-language)
  (let ((language (get-entry (buffer-filetype) *ts-filetypes*)))
    (or language (error 'unknown-filetype "current buffer has no syntax grammar"))))

(define (syntax-select query) (ts-select (ts-current-language) query))
(define (syntax-expand) (ts-expand (ts-current-language)))
(define (syntax-children) (ts-children (ts-current-language)))
(define (syntax-node-at offset) (ts-node-at (ts-current-language) offset))

(define-command "syntax-expand" syntax-expand
  "Expand selections to their next containing named syntax nodes.")
(define-command "syntax-children" syntax-children
  "Replace selections with named children of their syntax nodes.")

(ts-register-filetype "c" "c")
(ts-register-filetype "scheme" "scheme")
(ts-register-extension "c" "c")
(ts-register-extension "h" "c")
(ts-register-extension "scm" "scheme")
(ts-register-extension "ss" "scheme")
