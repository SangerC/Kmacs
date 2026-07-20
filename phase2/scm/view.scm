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
    "\"activity\":[" (join (map activity-json (client-activity)) ",") "],"
    "\"messages\":["
    (join (map (lambda (item) (string-append "\"" (json-escape item) "\""))
               (messages)) ",")
    "]}"))

(define-signature "render-view" "Return viewer-neutral editor state as JSON." 'string #f 'read)
