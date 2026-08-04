;;; What a face looks like, decided here rather than in the viewer.
;;;
;;; Everything else about the render model had already moved into Scheme --
;;; which bytes are a keyword, which lines carry a git mark, which spans are a
;;; search match -- and then the viewer turned each of those into a colour from
;;; a dictionary compiled into it. That is the one piece of editor policy that
;;; was still native, and it is the piece a user changes most: eleven ANSI
;;; escapes in a Python file, unreachable from an init file.
;;;
;;; So a face is a NAME and a set of ATTRIBUTES, and the attributes are written
;;; in a vocabulary that is about appearance rather than about terminals:
;;;
;;;   (fg . "magenta")     a named colour, 0-255 palette index, or "#rrggbb"
;;;   (bg . 236)
;;;   (bold . #t) (dim . #t) (italic . #t) (underline . #t) (reverse . #t)
;;;
;;; Not "\x1b[35m". The difference matters for the same reason the render model
;;; carries byte offsets and not screen rows: a viewer that is not a terminal --
;;; a GUI, a web client, a screenshot renderer -- can map `magenta` and
;;; `#7a3fbe` to what it draws with, and cannot do anything sensible with an SGR
;;; sequence but replay it. The terminal viewer's job shrinks to one function
;;; that turns attributes into SGR.
;;;
;;; A THEME is a named set of faces, applied over the built-in defaults rather
;;; than replacing them: a theme that only says what a comment looks like leaves
;;; every other face alone, which is what makes a fifteen-line theme possible.
;;;
;;; The viewer re-fetches faces only when `face-serial` changes, so the table is
;;; not on the wire every frame -- the same trick as `recenterSerial`. A face
;;; table is a kilobyte or two; a frame is sent on every keystroke.

;; --- the vocabulary ---------------------------------------------------------

(define *face-colour-names*
  '("default" "black" "red" "green" "yellow" "blue" "magenta" "cyan" "white"
    "bright-black" "bright-red" "bright-green" "bright-yellow"
    "bright-blue" "bright-magenta" "bright-cyan" "bright-white"))

(define *face-flags* '(bold dim italic underline reverse))

(define (face--hex-digit? character)
  (or (char-numeric? character)
      (memv (char-downcase character) '(#\a #\b #\c #\d #\e #\f))))

(define (face--hex-colour? value)
  (and (string? value)
       (= (string-length value) 7)
       (char=? (string-ref value 0) #\#)
       (let loop ((at 1))
         (or (= at 7)
             (and (face--hex-digit? (string-ref value at)) (loop (+ at 1)))))))

(define (face--colour? value)
  (or (and (string? value) (member value *face-colour-names*) #t)
      (face--hex-colour? value)
      (and (integer? value) (>= value 0) (< value 256))))

;; A face is validated on the way IN, once, rather than on the way out on every
;; frame. A malformed attribute reaching the viewer would be painted as a
;; literal escape or dropped silently; rejecting it at `set-face` puts the error
;; where the mistake is, in the init file being loaded.
(define (face--valid? attributes)
  (and (list? attributes)
       (let loop ((rest attributes))
         (cond ((null? rest) #t)
               ((not (pair? (car rest))) #f)
               (else
                 (let ((key (caar rest)) (value (cdar rest)))
                   (cond ((memq key '(fg bg)) (and (face--colour? value) (loop (cdr rest))))
                         ((memq key *face-flags*) (and (boolean? value) (loop (cdr rest))))
                         (else #f))))))))

;; --- the built-in faces -----------------------------------------------------
;; These are exactly what the viewer used to hardcode, which is deliberate:
;; adding theming should change nothing about how the editor looks until a theme
;; is asked for. They are also the fallback a viewer compiles in, so an older
;; viewer against a newer image, or a face a theme forgot, still renders.
;;
;; The set is every distinguishable thing the viewer paints, not only syntax:
;; the status line, the gutter, the completion menu and the which-key column
;; were as hardcoded as the keywords were.

(define *face-defaults*
  (list
    ;; syntax, as tree-sitter's captures map to them
    (cons "keyword" '((fg . "magenta")))
    (cons "type" '((fg . "cyan")))
    (cons "string" '((fg . "green")))
    (cons "value" '((fg . "yellow")))
    (cons "comment" '((dim . #t)))
    (cons "meta" '((fg . "blue")))
    (cons "function" '((fg . "blue") (bold . #t)))
    ;; decorations: what the editor wants to point at, which a grammar has no
    ;; word for
    (cons "match" '((fg . "black") (bg . "yellow")))
    (cons "warning" '((fg . "yellow") (bold . #t)))
    (cons "error" '((fg . "red") (bold . #t)))
    (cons "hint" '((underline . #t)))
    ;; the text, and things drawn over it
    (cons "selection" '((reverse . #t)))
    (cons "proposal" '((fg . "cyan") (dim . #t)))
    (cons "conflict" '((fg . "red") (dim . #t)))
    (cons "inlay" '((fg . "magenta") (dim . #t)))
    (cons "fold" '((dim . #t)))
    (cons "caret" '((reverse . #t)))
    ;; the margins
    (cons "line-number" '((dim . #t)))
    (cons "gutter-added" '((fg . "green")))
    (cons "gutter-modified" '((fg . "yellow")))
    (cons "gutter-deleted" '((fg . "red")))
    ;; the chrome
    (cons "window-active" '((reverse . #t)))
    (cons "window-inactive" '((dim . #t)))
    (cons "status" '((reverse . #t)))
    (cons "status-approvals" '((fg . "yellow")))
    (cons "diagnostic-error" '((fg . "red")))
    (cons "diagnostic-warning" '((fg . "yellow")))
    (cons "diagnostic-info" '((fg . "cyan")))
    (cons "completion-selected" '((reverse . #t)))
    (cons "completion-item" '((dim . #t)))
    (cons "picker-selected" '((reverse . #t)))
    (cons "picker-query" '((bold . #t)))
    (cons "picker-count" '((dim . #t)))
    (cons "prompt-label" '((bold . #t)))
    (cons "which-key" '((dim . #t)))))

(define *faces* *face-defaults*)

;; Bumped on every change, and only read by the viewer, which re-fetches the
;; table when it moves. A serial rather than a hash because the comparison
;; happens once per frame and has to be free.
(define *face-serial* 0)

(define (face-serial) *face-serial*)

(define (face--touch)
  (set! *face-serial* (+ *face-serial* 1)))

(define (face-names) (map car *faces*))

;; An unknown face is not an error: a plugin may emit a face this image has no
;; opinion about, and the viewer's answer to an empty attribute set is to paint
;; the text plainly. That is the right failure -- readable, and obviously
;; unstyled.
(define (face name)
  (or (get-entry name *faces*) '()))

(define (set-face name attributes)
  (unless (string? name)
    (error 'wrong-type-arg "a face needs a name"))
  (unless (face--valid? attributes)
    (error 'invalid-face "a face attribute must be fg/bg with a colour, or a flag with a boolean"))
  (set! *faces* (put-entry name attributes *faces*))
  (face--touch)
  name)

(define (faces)
  (map (lambda (entry) (list (car entry) (cdr entry))) *faces*))

;; --- themes -----------------------------------------------------------------
;; A theme is stored as its OVERRIDES, not as a whole table, and applied over
;; the defaults. Two things follow, both wanted: a theme can be short, and a
;; face added by a later version of the editor gets its default appearance under
;; an old theme rather than nothing at all.

(define *themes* '())

(define (define-theme name entries)
  (unless (string? name)
    (error 'wrong-type-arg "a theme needs a name"))
  (unless (list? entries)
    (error 'wrong-type-arg "a theme needs a list of faces"))
  (for-each
    (lambda (entry)
      (unless (and (pair? entry) (string? (car entry)) (face--valid? (cdr entry)))
        (error 'invalid-face "a theme entry is a face name and its attributes")))
    entries)
  (set! *themes* (put-entry name entries *themes*))
  name)

(define (theme-names) (map car *themes*))

(define (theme name) (get-entry name *themes*))

(define (apply-theme name)
  (let ((entries (get-entry name *themes*)))
    (unless entries (error 'unknown-theme "unknown theme"))
    (set! *faces*
          (let loop ((rest entries) (table *face-defaults*))
            (if (null? rest)
                table
                (loop (cdr rest) (put-entry (caar rest) (cdar rest) table)))))
    (face--touch)
    name))

(define-theme "default" '())

;; The option exists so a theme is set the way everything else is -- one line in
;; an init file, and one place to read the current value from. Applying it from
;; the setter rather than from a hook keeps `(set-option "theme" ...)` and
;; `(apply-theme ...)` from being able to disagree.
(define-option "theme" "default"
  (lambda (value) (and (string? value) (get-entry value *themes*) #t)))

(add-hook "option-set"
  (lambda (key old new)
    (when (string=? key "theme") (apply-theme new))))

;; --- on the wire ------------------------------------------------------------

(define (face--attribute-json attribute)
  (let ((key (symbol->string (car attribute)))
        (value (cdr attribute)))
    (string-append "\"" key "\":"
                   (cond ((string? value) (string-append "\"" (json-escape value) "\""))
                         ((integer? value) (number->string value))
                         (value "true")
                         (else "false")))))

(define (face-json name attributes)
  (string-append "\"" (json-escape name) "\":{"
                 (join (map face--attribute-json attributes) ",") "}"))

(define (render-faces)
  (string-append
    "{\"serial\":" (number->string *face-serial*) ","
    "\"theme\":\"" (json-escape (option "theme")) "\","
    "\"faces\":{"
    (join (map (lambda (entry) (face-json (car entry) (cdr entry))) *faces*) ",")
    "}}"))
