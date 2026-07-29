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
(define *ts-highlight-window-cache* '()) ; buffer -> (version start end grammar generation spans)
(define *ts-highlight-generation* 0)

(define (ts-highlight-captures captures mappings)
  (let loop ((rest captures) (out '()))
    (if (null? rest) (reverse out)
        (let* ((capture (car rest))
               (mapping (assoc (car capture) mappings))
               (face (and mapping (cadr mapping))))
          (loop (cdr rest)
                (if face
                    (cons (list (caddr capture) (cadddr capture) face
                                (car capture)) out)
                    out))))))

(define (ts-highlight-insert span spans)
  (cond ((null? spans) (list span))
        ((equal? span (car spans)) spans)
        ((or (< (car span) (caar spans))
             (and (= (car span) (caar spans))
                  (< (cadr span) (cadar spans))))
         (cons span spans))
        (else (cons (car spans) (ts-highlight-insert span (cdr spans))))))

(define (ts-highlight-sort-unique spans)
  (let loop ((rest spans) (out '()))
    (if (null? rest) out
        (loop (cdr rest) (ts-highlight-insert (car rest) out)))))

(define (ts-highlight-damage-range start end limit)
  ;; A text-only edit can leave tree-sitter's structural changed ranges empty.
  ;; Give its conflict anchor one byte so an intersecting query match is still
  ;; reconsidered; at EOF, use the preceding byte.
  (cond ((< start end) (list start end))
        ((< start limit) (list start (+ start 1)))
        ((> start 0) (list (- start 1) start))
        (else (list 0 0))))

(define (ts-highlight-span-damaged? span ranges)
  (and (not (null? ranges))
       (or (and (< (car span) (cadar ranges))
                (< (caar ranges) (cadr span)))
           (ts-highlight-span-damaged? span (cdr ranges)))))

(define (ts-highlight-keep-undamaged spans ranges)
  (cond ((null? spans) '())
        ((ts-highlight-span-damaged? (car spans) ranges)
         (ts-highlight-keep-undamaged (cdr spans) ranges))
        (else (cons (car spans)
                    (ts-highlight-keep-undamaged (cdr spans) ranges)))))

(define (ts-highlight-partial cached version language config)
  (let* ((old-version (car cached))
         (changes (core-changes-since old-version))
         ;; Updating the syntax tree also stamps the exact structural damage.
         (changed (ts-changed-ranges language))
         (limit (core-buffer-length)))
    (and (list? changes) (list? changed)
         (= (car changed) old-version) (= (cadr changed) version)
         (let map-old ((rest (cadddr cached)) (kept '()) (damage '()))
           (if (null? rest)
               (let* ((syntax-damage
                        (map (lambda (range) (list (car range) (cadr range)))
                             (caddr changed)))
                      (ranges (merge-ranges
                                (sort-ranges (append syntax-damage damage))))
                      (fresh
                        (apply append
                          (map (lambda (range)
                                 (ts-highlight-captures
                                   (ts-query-range language (car config)
                                                   (car range) (cadr range))
                                   (cadr config)))
                               ranges))))
                 (ts-highlight-sort-unique
                   (append (ts-highlight-keep-undamaged kept ranges) fresh)))
               (let* ((span (car rest))
                      (mapped (proposal-rebase-overlay
                                (list (car span) (cadr span) "") changes)))
                 (if (cadddr mapped)
                     (map-old (cdr rest) kept
                       (cons (ts-highlight-damage-range
                               (car mapped) (cadr mapped) limit) damage))
                     (map-old (cdr rest)
                       (cons (list (car mapped) (cadr mapped)
                                   (caddr span) (cadddr span)) kept)
                       damage))))))))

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
  (set! *ts-highlight-window-cache* '())
  (core-view-changed)
  (length mappings))

(define (ts-highlight-enable language)
  (unless (get-entry language *ts-highlight-configs*)
    (error 'unknown-highlight-config "no highlighting query for grammar"))
  (set! *ts-highlight-buffers*
        (put-entry (core-buffer-name) language *ts-highlight-buffers*))
  (set! *ts-highlight-cache*
        (remove-key (core-buffer-name) *ts-highlight-cache*))
  (set! *ts-highlight-window-cache*
        (remove-key (core-buffer-name) *ts-highlight-window-cache*))
  (core-view-changed)
  language)

(define (ts-highlight-disable)
  (set! *ts-highlight-buffers*
        (remove-key (core-buffer-name) *ts-highlight-buffers*))
  (set! *ts-highlight-cache*
        (remove-key (core-buffer-name) *ts-highlight-cache*))
  (set! *ts-highlight-window-cache*
        (remove-key (core-buffer-name) *ts-highlight-window-cache*))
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
              (let ((spans
                      (or (and cached
                               (string=? language (cadr cached))
                               (= (caddr config) (caddr cached))
                               (ts-highlight-partial cached version language config))
                          (ts-highlight-captures
                            (ts-query language (car config)) (cadr config)))))
                (set! *ts-highlight-cache*
                      (put-entry buffer
                                 (list version language (caddr config) spans)
                                 *ts-highlight-cache*))
                spans))))))

;; The rendered window is centred on the cursor, so it slides by a few bytes on
;; every keystroke. Caching on the EXACT range therefore never hit while moving
;; or typing, and every frame re-ran the tree-sitter query over the whole
;; window -- which was most of what a frame cost. Spans are cached for a BLOCK
;; containing the window instead, and filtered on the way out: running the query
;; is the expensive part, walking a list of spans is not. Cursor movement within
;; a block now reuses the query entirely.
;;
;; A block is only used for a window at least as wide as the quantum. Rounding
;; a SMALL window out to a large block would query far more than was asked for,
;; and "a render queries only inside its byte window" is a property this editor
;; states and tests -- it is what stops a huge buffer costing a full-buffer
;; query per frame. Small windows are cheap to query exactly, so there is
;; nothing to buy there anyway.
(define *ts-highlight-block* 65536)

(define (ts-block-floor offset)
  (* *ts-highlight-block* (quotient offset *ts-highlight-block*)))

(define (ts-block-ceiling offset)
  (let ((floored (ts-block-floor offset)))
    (if (= floored offset) offset (+ floored *ts-highlight-block*))))

(define (ts-spans-overlapping spans start end)
  (let loop ((rest spans) (kept '()))
    (if (null? rest)
        (reverse kept)
        (let ((span (car rest)))
          (loop (cdr rest)
                (if (and (< (car span) end) (> (cadr span) start))
                    (cons span kept)
                    kept))))))

(define (ts-highlight-spans-range start end)
  (let* ((buffer (core-buffer-name))
         (version (core-buffer-version))
         (language (get-entry buffer *ts-highlight-buffers*))
         (config (and language (get-entry language *ts-highlight-configs*))))
    (if (not config) '()
        (let* ((limit (core-buffer-length))
               (blocked? (>= (- end start) *ts-highlight-block*))
               (block-start (if blocked? (ts-block-floor start) start))
               (block-end (if blocked?
                              (min limit (max (ts-block-ceiling end) block-start))
                              end))
               (cached (get-entry buffer *ts-highlight-window-cache*)))
          (if (and cached (= version (car cached)) (= block-start (cadr cached))
                   (= block-end (caddr cached)) (string=? language (cadddr cached))
                   (= (caddr config) (list-ref cached 4)))
              (ts-spans-overlapping (list-ref cached 5) start end)
              (let ((spans (ts-highlight-captures
                             (ts-query-range language (car config)
                                             block-start block-end)
                             (cadr config))))
                (set! *ts-highlight-window-cache*
                      (put-entry buffer
                        (list version block-start block-end language
                              (caddr config) spans)
                        *ts-highlight-window-cache*))
                (ts-spans-overlapping spans start end)))))))

(ts-set-highlighting "c"
  "[\"return\" \"if\" \"else\" \"while\" \"for\" \"do\" \"break\" \"continue\"
    \"switch\" \"case\" \"default\" \"goto\" \"struct\" \"enum\" \"union\"
    \"typedef\" \"static\" \"extern\" \"inline\" \"const\" \"sizeof\"] @keyword
   (primitive_type) @type
   (type_identifier) @type
   (number_literal) @value
   (string_literal) @string
   (system_lib_string) @string
   (char_literal) @string
   (comment) @comment
   (preproc_directive) @meta
   (call_expression function: (identifier) @function)
   (function_declarator declarator: (identifier) @function)"
  (list (list "keyword" "keyword") (list "type" "type")
        (list "value" "value") (list "string" "string")
        (list "comment" "comment") (list "meta" "meta")
        (list "function" "function")))

(ts-set-highlighting "scheme"
  "(comment) @comment (block_comment) @comment
   (string) @string (character) @string (number) @value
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
  (set! *ts-highlight-window-cache* (remove-key name *ts-highlight-window-cache*))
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
(define-command "syntax-select" syntax-select
  "Replace selections with captures from a tree-sitter query.")

(ts-register-filetype "c" "c")
(ts-register-filetype "scheme" "scheme")
(ts-register-extension "c" "c")
(ts-register-extension "h" "c")
(ts-register-extension "scm" "scheme")
(ts-register-extension "ss" "scheme")
