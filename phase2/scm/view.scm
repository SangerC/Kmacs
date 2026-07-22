;;; A viewer-neutral rendered state. Scheme decides what editor state means;
;;; terminal clients only paint this JSON model and return keys.

(define (selection-json selection)
  (string-append "[" (number->string (car selection)) ","
                 (number->string (cadr selection)) "]"))

(define (activity-json activity)
  (string-append
    "{\"client\":\"" (json-escape (car activity)) "\","
    "\"profile\":\"" (json-escape (cadr activity)) "\","
    "\"edits\":" (number->string (caddr activity)) ","
    "\"latest\":" (if (cadddr activity)
                         (number->string (cadddr activity)) "null") "}"))

(define (proposal-overlay-json overlay)
  (string-append
    "{\"name\":\"" (json-escape (car overlay)) "\","
    "\"author\":\"" (json-escape (cadr overlay)) "\","
    "\"start\":" (number->string (caddr overlay)) ","
    "\"end\":" (number->string (cadddr overlay)) ","
    "\"text\":\"" (json-escape (list-ref overlay 4)) "\","
    "\"conflict\":" (if (list-ref overlay 5) "true" "false") "}"))

;; the current buffer's LSP diagnostics as painted markers: 0-based line and
;; character, severity (1 error, 2 warning, else info), and the message
(define (diagnostic-json diagnostic)
  (string-append
    "{\"line\":" (number->string (car diagnostic)) ","
    "\"character\":" (number->string (cadr diagnostic)) ","
    "\"severity\":" (number->string (or (caddr diagnostic) 1)) ","
    "\"message\":\"" (json-escape (cadddr diagnostic)) "\"}"))

(define (diagnostics-view-json)
  (string-append "[" (join (map diagnostic-json (lsp-current-diagnostics)) ",") "]"))

(define (inlay-hint-json hint)
  (string-append
    "{\"offset\":" (number->string (car hint)) ","
    "\"label\":\"" (json-escape (cadr hint)) "\","
    "\"kind\":" (number->string (caddr hint)) "}"))

(define (inlay-hints-view-json)
  (string-append "[" (join (map inlay-hint-json (lsp-current-inlay-hints)) ",") "]"))

(define (highlight-json highlight)
  (string-append
    "{\"start\":" (number->string (car highlight)) ","
    "\"end\":" (number->string (cadr highlight)) ","
    "\"face\":\"" (json-escape (caddr highlight)) "\","
    "\"capture\":\"" (json-escape (cadddr highlight)) "\"}"))

(define (highlights-view-json)
  (string-append "[" (join (map highlight-json (ts-current-highlight-spans)) ",") "]"))

;; a picker is null when none is open for the requesting client, else its
;; labels and highlighted index — the viewer paints the menu from this alone
(define (picker-view-json)
  (if (picker-open?)
      (string-append
        "{\"items\":[" (join (map (lambda (label)
                                    (string-append "\"" (json-escape label) "\""))
                                  (picker-items)) ",")
        "],\"index\":" (number->string (picker-index)) "}")
      "null"))

(define (completion-view-json)
  (if (completion-open?)
      (string-append
        "{\"items\":[" (join (map (lambda (label)
                                    (string-append "\"" (json-escape label) "\""))
                                  (completion-items)) ",")
        "],\"index\":" (number->string (completion-index))
        ",\"query\":\"" (json-escape (completion-query)) "\"}")
      "null"))

(define (render-view)
  (string-append
    "{\"text\":\"" (json-escape (core-buffer-text)) "\","
    "\"buffer\":\"" (json-escape (core-buffer-name)) "\","
    "\"path\":" (if (core-buffer-path)
                       (string-append "\"" (json-escape (core-buffer-path)) "\"") "null") ","
    "\"modified\":" (if (core-buffer-modified?) "true" "false") ","
    "\"version\":" (number->string (core-buffer-version)) ","
    "\"mode\":\"" (json-escape (mode)) "\","
    "\"client\":\"" (json-escape (or (core-current-client) "")) "\","
    "\"profile\":\"" (json-escape (or (core-current-profile) "")) "\","
    "\"selections\":[" (join (map selection-json (selections)) ",") "],"
    "\"proposals\":[" (join (map proposal-overlay-json (proposal-overlays)) ",") "],"
    "\"picker\":" (picker-view-json) ","
    "\"completion\":" (completion-view-json) ","
    "\"diagnostics\":" (diagnostics-view-json) ","
    "\"inlayHints\":" (inlay-hints-view-json) ","
    "\"highlights\":" (highlights-view-json) ","
    "\"activity\":[" (join (map activity-json (client-activity)) ",") "],"
    "\"messages\":["
    (join (map (lambda (item) (string-append "\"" (json-escape item) "\""))
               (messages)) ",")
    "]}"))

(define-signature "render-view" "Return viewer-neutral editor state as JSON." 'string #f 'read)
