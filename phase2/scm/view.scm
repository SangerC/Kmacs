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

;; Syntax and decorations reach the viewer through one channel, because they are
;; the same thing to it: a byte range and a face. The whole-buffer view has no
;; window to bound a provider with, so it passes the buffer -- that path is for
;; tests and MCP, never for a keystroke.
(define (highlights-view-json)
  (string-append "["
    (join (map highlight-json
               (append (ts-current-highlight-spans)
                       (decorations 0 (core-buffer-length)))) ",") "]"))

;; a picker is null when none is open for the requesting client, else its
;; labels and highlighted index — the viewer paints the menu from this alone
(define (picker-view-json)
  (if (picker-open?)
      (string-append
        "{\"items\":[" (join (map (lambda (label)
                                    (string-append "\"" (json-escape label) "\""))
                                  (picker-items)) ",")
        "],\"index\":" (number->string (picker-index))
        ",\"query\":\"" (json-escape (picker-query)) "\"}")
      "null"))

;; a prompt is null unless one is open for the requesting client, else its
;; label and the text entered so far — the viewer paints the input line alone
(define (prompt-view-json)
  (if (prompt-open?)
      (string-append
        "{\"label\":\"" (json-escape (prompt-label)) "\","
        "\"text\":\"" (json-escape (prompt-text)) "\"}")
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
    "\"prompt\":" (prompt-view-json) ","
    "\"completion\":" (completion-view-json) ","
    "\"diagnostics\":" (diagnostics-view-json) ","
    "\"inlayHints\":" (inlay-hints-view-json) ","
    "\"highlights\":" (highlights-view-json) ","
    "\"folds\":[" (join (map fold-json (buffer-folds)) ",") "],"
    "\"approvals\":" (number->string (permission-pending-count)) ","
    "\"activity\":[" (join (map activity-json (client-activity)) ",") "],"
    "\"messages\":["
    (join (map (lambda (item) (string-append "\"" (json-escape item) "\""))
               (messages)) ",")
    "]}"))

(define (view-continuation-byte? offset limit)
  (and (< offset limit)
       (let ((byte (char->integer (string-ref (core-buffer-slice offset (+ offset 1)) 0))))
         (and (>= byte 128) (< byte 192)))))

(define (view-safe-start offset limit)
  (let loop ((at offset))
    (if (view-continuation-byte? at limit) (loop (+ at 1)) at)))

(define (view-safe-end offset limit)
  (let loop ((at offset))
    (if (and (> at 0) (view-continuation-byte? at limit))
        (loop (- at 1)) at)))

(define (view-window-bounds radius)
  (unless (and (integer? radius) (> radius 0))
    (error 'invalid-range "view radius must be a positive integer"))
  (let* ((limit (core-buffer-length))
         (cursor (car (car (selection-ranges))))
         (raw-start (max 0 (- cursor radius)))
         (raw-end (min limit (+ cursor radius))))
    (list (view-safe-start raw-start limit) (view-safe-end raw-end limit))))

(define (view-local-range range start end)
  (let ((a (min (car range) (cadr range)))
        (b (max (car range) (cadr range))))
    (cond ((= a b) (and (>= a start) (<= a end)
                         (list (- a start) (- a start))))
          ((and (< a end) (> b start))
           (list (- (max a start) start) (- (min b end) start)))
          (else #f))))

(define (view-window-selections start end)
  (let loop ((rest (selections)) (out '()))
    (if (null? rest) (reverse out)
        (let ((local (view-local-range (car rest) start end)))
          (loop (cdr rest) (if local (cons local out) out))))))

(define (view-window-highlights start end)
  (let loop ((rest (append (ts-highlight-spans-range start end)
                           (decorations start end)))
             (out '()))
    (if (null? rest) (reverse out)
        (let ((local (view-local-range (car rest) start end)))
          (loop (cdr rest)
                (if local
                    (cons (list (car local) (cadr local)
                                (caddr (car rest)) (cadddr (car rest))) out)
                    out))))))

(define (view-window-proposals start end)
  (let loop ((rest (proposal-overlays)) (out '()))
    (if (null? rest) (reverse out)
        (let ((item (car rest)))
          (loop (cdr rest)
            (if (and (>= (caddr item) start) (<= (cadddr item) end))
                (cons (list (car item) (cadr item)
                            (- (caddr item) start) (- (cadddr item) start)
                            (list-ref item 4) (list-ref item 5)) out)
                out))))))

(define (view-window-inlay-hints start end)
  (let loop ((rest (lsp-current-inlay-hints)) (out '()))
    (if (null? rest) (reverse out)
        (let ((item (car rest)))
          (loop (cdr rest)
            (if (and (>= (car item) start) (<= (car item) end))
                (cons (list (- (car item) start) (cadr item) (caddr item)) out)
                out))))))

;; Line numbers are off by default, as they are in the editors this one takes
;; after; a user turns them on from their init file.
(define-option "line-numbers" #f boolean?)

;; On by default: a line wider than the terminal has to go somewhere, and
;; truncating it hides text that is really there. Turning this off truncates
;; instead, which is the right choice for wide tabular data.
(define-option "wrap" #t boolean?)

;; The 0-based line containing `offset`. The viewer cannot work this out for
;; itself: it is given a cursor-centred byte slice, so it knows how many lines
;; are IN the slice but not how many came before it. Counting here costs one
;; scan of the prefix per frame, which is well inside what movement already
;; spends walking the buffer's codepoints.
(define (line-index-at offset)
  (let ((prefix (core-buffer-slice 0 offset)))
    (let loop ((at 0) (count 0))
      (let ((next (string-position "\n" prefix at)))
        (if next (loop (+ next 1) (+ count 1)) count)))))

(define (render-view-window radius)
  (let* ((bounds (view-window-bounds radius))
         (start (car bounds)) (end (cadr bounds)))
    (string-append
      "{\"text\":\"" (json-escape (core-buffer-slice start end)) "\","
      "\"textStart\":" (number->string start) ","
      "\"textLine\":" (number->string (line-index-at start)) ","
      "\"lineNumbers\":" (if (option "line-numbers") "true" "false") ","
      "\"wrap\":" (if (option "wrap") "true" "false") ","
      "\"recenterSerial\":" (number->string (recenter-serial)) ","
      ;; not the faces themselves: the viewer re-fetches those with
      ;; `render-faces` when this moves, so a table that changes once a session
      ;; is not on the wire once a keystroke
      "\"faceSerial\":" (number->string (face-serial)) ","
      "\"buffer\":\"" (json-escape (core-buffer-name)) "\","
      "\"path\":" (if (core-buffer-path)
                         (string-append "\"" (json-escape (core-buffer-path)) "\"") "null") ","
      "\"modified\":" (if (core-buffer-modified?) "true" "false") ","
      "\"version\":" (number->string (core-buffer-version)) ","
      "\"mode\":\"" (json-escape (mode)) "\","
      "\"client\":\"" (json-escape (or (core-current-client) "")) "\","
      "\"profile\":\"" (json-escape (or (core-current-profile) "")) "\","
      "\"selections\":[" (join (map selection-json
                                     (view-window-selections start end)) ",") "],"
      "\"proposals\":[" (join (map proposal-overlay-json
                                    (view-window-proposals start end)) ",") "],"
      "\"picker\":" (picker-view-json) ","
    "\"prompt\":" (prompt-view-json) ","
      "\"completion\":" (completion-view-json) ","
      "\"diagnostics\":" (diagnostics-view-json) ","
      "\"inlayHints\":[" (join (map inlay-hint-json
                                    (view-window-inlay-hints start end)) ",") "],"
      "\"highlights\":[" (join (map highlight-json
                                    (view-window-highlights start end)) ",") "],"
      "\"folds\":[" (join (map fold-json (window-folds start end)) ",") "],"
      "\"approvals\":" (number->string (permission-pending-count)) ","
      "\"gutter\":[" (join (map (lambda (mark)
                                 (string-append "[" (number->string (car mark))
                                                ",\"" (json-escape (cadr mark)) "\"]"))
                               (gutter-marks start end)) ",") "],"
      "\"hints\":[" (join (map (lambda (hint)
                                (string-append "[\"" (json-escape (car hint))
                                               "\",\"" (json-escape (cadr hint)) "\"]"))
                              (key-hints)) ",") "],"
      "\"windowCount\":" (number->string (window-count)) ","
      "\"activity\":[" (join (map activity-json (client-activity)) ",") "],"
      "\"messages\":["
      (join (map (lambda (item) (string-append "\"" (json-escape item) "\""))
                 (messages)) ",")
      "]}")))

;; signed here rather than in signatures.scm, which loads before this module:
;; signing a name the image has not defined yet aborts the load
(define-signature "line-index-at" "Return the 0-based line containing a byte offset." 'integer #f 'read
  '(offset integer "Byte offset into the current buffer."))

(define-signature "face-serial" "Return the serial that changes when any face does." 'integer #f 'read)
(define-signature "face-names" "Return the names of every defined face." 'list-of-string #f 'read)
(define-signature "theme-names" "Return the names of every defined theme." 'list-of-string #f 'read)
(define-signature "render-faces" "Return the face table and current theme as JSON." 'string #f 'read)

(define-signature "render-view" "Return viewer-neutral editor state as JSON." 'string #f 'read)
(define-signature "render-view-window" "Return a cursor-centered, byte-bounded viewer-neutral state window." 'string #f 'read
  '(radius integer "Maximum source bytes retained before and after the cursor."))
