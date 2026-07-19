;;; A viewer-neutral rendered state. Scheme decides what editor state means;
;;; terminal clients only paint this JSON model and return keys.

(define (selection-json selection)
  (string-append "[" (number->string (car selection)) ","
                 (number->string (cadr selection)) "]"))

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
    "\"messages\":["
    (join (map (lambda (item) (string-append "\"" (json-escape item) "\""))
               (messages)) ",")
    "]}"))

(define-signature "render-view" "Return viewer-neutral editor state as JSON." 'string #f 'read)
