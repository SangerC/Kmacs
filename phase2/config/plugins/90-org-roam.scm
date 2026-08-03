;;; org-roam: a Zettelkasten over the org files, without a database.
;;;
;;; Emacs's org-roam keeps a SQLite index, and the index is most of what the
;;; package is: nodes, links, and the queries over them. There is no SQLite
;;; here and adding one would be the wrong trade — a personal note collection
;;; is a few hundred small files, and reading them all is milliseconds. What a
;;; database buys is not being re-read, so that is what is bought directly: a
;;; per-file cache keyed on MTIME. A scan re-parses only the files that changed
;;; since the last one, which for the common case (you edited one note) is one
;;; file, and there is no schema to migrate and no index to be stale against
;;; the text.
;;;
;;; A node is a file or a HEADING carrying an `:ID:` property. Both, because
;;; org-roam v2 has both and a vault written in Emacs will contain both; a
;;; reader that only understood file nodes would silently lose half of some
;;; people's graphs.
;;;
;;; Reading is done with Scheme's own file ports rather than by opening buffers.
;;; The agent client and the agenda both open files because they want you to be
;;; able to LOOK at what was read; an index wants no such thing, and opening a
;;; thousand buffers to build one would be absurd.
;;;
;;; Interop is the point of using org's own syntax: `[[id:...][title]]` links
;;; and `:PROPERTIES:` drawers are what Emacs writes, so a vault is readable by
;;; both. Nothing here invents a format.

(define-option "org-roam-directory" ""
  (lambda (value) (string? value)))

(define-option "org-roam-file-limit" 5000
  (lambda (value) (and (integer? value) (> value 0))))

(define *org-roam-cache* '())           ; path -> (mtime nodes links)
(define *org-roam-sequence* 0)
(define *org-roam-backlink-buffer* "*org-roam-backlinks*")
(define *org-roam-backlink-header-lines* 2)
(define *org-roam-backlink-rows* '())   ; client -> (path offset) per row

(define (org-roam-owner) (or (core-current-client) "batch"))

(define (org-roam-directory)
  (let ((configured (option "org-roam-directory"))
        (roots (workspace-roots)))
    (cond ((not (string=? configured "")) configured)
          ((pair? roots) (car roots))
          (else "."))))

;; --- walking the vault --------------------------------------------------------

(define (org-roam--org-file? name)
  (let ((size (string-length name)))
    (and (> size 4) (string=? (substring name (- size 4)) ".org"))))

;; Dot directories are skipped: a vault inside a repository would otherwise
;; index .git, and a stray .org in there is not a note.
(define (org-roam--hidden? name)
  (and (> (string-length name) 0) (char=? (string-ref name 0) #\.)))

(define (org-roam-files)
  (let ((limit (option "org-roam-file-limit")))
    (let walk ((pending (list (org-roam-directory))) (out '()) (count 0))
      (if (or (null? pending) (>= count limit))
          (sort! out string<?)
          (let* ((directory (car pending))
                 (names (catch #t (lambda () (directory->list directory))
                          (lambda failure '()))))
            (let scan ((rest names) (queue (cdr pending)) (found out) (n count))
              (if (or (null? rest) (>= n limit))
                  (walk queue found n)
                  (let* ((name (car rest))
                         (full (string-append directory "/" name)))
                    (cond ((org-roam--hidden? name) (scan (cdr rest) queue found n))
                          ((catch #t (lambda () (directory? full))
                             (lambda failure #f))
                           (scan (cdr rest) (cons full queue) found n))
                          ((org-roam--org-file? name)
                           (scan (cdr rest) queue (cons full found) (+ n 1)))
                          (else (scan (cdr rest) queue found n)))))))))))

(define (org-roam--read path)
  (catch #t
    (lambda ()
      (call-with-input-file path
        (lambda (port)
          (let loop ((chunks '()))
            (let ((chunk (read-string 65536 port)))
              (if (eof-object? chunk)
                  (apply string-append (reverse chunks))
                  (loop (cons chunk chunks))))))))
    (lambda failure "")))

;; --- parsing ------------------------------------------------------------------
;; One pass. A node is (id title path offset level): level 0 is the file itself.
;; A link is (source-id target-id path offset), where the source is whichever
;; node encloses it — the heading it is under, or the file.

(define (org-roam--prefix? line prefix)
  (let ((size (string-length prefix)))
    (and (>= (string-length line) size)
         (string=? (substring line 0 size) prefix))))

(define (org-roam--downcase text)
  (list->string (map char-downcase (string->list text))))

(define (org-roam--trim text)
  (let* ((size (string-length text))
         (start (let loop ((at 0))
                  (if (and (< at size) (char-whitespace? (string-ref text at)))
                      (loop (+ at 1)) at)))
         (end (let loop ((at size))
                (if (and (> at start) (char-whitespace? (string-ref text (- at 1))))
                    (loop (- at 1)) at))))
    (substring text start end)))

;; The value after a `:KEY:` or `#+key:` marker, or #f when the line is not one.
(define (org-roam--keyword-value line marker)
  (and (org-roam--prefix? (org-roam--downcase line) marker)
       (org-roam--trim (substring line (string-length marker)))))

(define (org-roam--heading-level line)
  (let ((size (string-length line)))
    (let loop ((at 0))
      (cond ((and (< at size) (char=? (string-ref line at) #\*)) (loop (+ at 1)))
            ((= at 0) #f)
            ((and (< at size) (char=? (string-ref line at) #\space)) at)
            (else #f)))))

;; Every `[[id:TARGET]...]` in a line, as target ids. org writes the optional
;; description after a second bracket pair; both forms end at the first `]`.
(define (org-roam--line-links line)
  (let loop ((at 0) (out '()))
    (let ((found (string-position "[[id:" line at)))
      (if (not found)
          (reverse out)
          (let* ((start (+ found 5))
                 (stop (or (string-position "]" line start) (string-length line))))
            (loop stop (cons (substring line start stop) out)))))))

;; Links accumulate REVERSED and are reversed once at the end. Appending to the
;; accumulator per line would copy every link found so far on every line of
;; every file, which is quadratic in exactly the place a vault gets large.
(define (org-roam--push-links links source targets path offset)
  (let loop ((rest targets) (out links))
    (if (null? rest)
        out
        (loop (cdr rest) (cons (list source (car rest) path offset) out)))))

(define (org-roam--parse path text)
  (let ((size (string-length text)))
    (let loop ((at 0) (offset 0)
               (file-title #f) (file-id #f)
               (heading #f)           ; (offset level title) awaiting an id
               (in-drawer #f)
               (current #f)           ; the enclosing node's id
               (nodes '()) (links '()))
      (if (>= at size)
          (let ((all (if file-id
                         (cons (list file-id (or file-title
                                                 (org-roam--basename path))
                                     path 0 0)
                               (reverse nodes))
                         (reverse nodes))))
            (list all (reverse links)))
          (let* ((eol (or (string-position "\n" text at) size))
                 (line (substring text at eol))
                 (level (org-roam--heading-level line))
                 (line-links (org-roam--line-links line)))
            (cond
              ;; a heading closes any drawer and becomes the pending node
              (level
               (loop (+ eol 1) (+ eol 1) file-title file-id
                     (list at level (org-roam--trim (substring line (+ level 1))))
                     #f current nodes
                     (org-roam--push-links links current line-links path at)))
              ((string=? (org-roam--downcase (org-roam--trim line)) ":properties:")
               (loop (+ eol 1) (+ eol 1) file-title file-id heading #t current
                     nodes links))
              ((string=? (org-roam--downcase (org-roam--trim line)) ":end:")
               (loop (+ eol 1) (+ eol 1) file-title file-id heading #f current
                     nodes links))
              ((and in-drawer (org-roam--keyword-value line ":id:"))
               => (lambda (id)
                    (if heading
                        (loop (+ eol 1) (+ eol 1) file-title file-id #f in-drawer id
                              (cons (list id (caddr heading) path (car heading)
                                          (cadr heading))
                                    nodes)
                              links)
                        (loop (+ eol 1) (+ eol 1) file-title id heading in-drawer id
                              nodes links))))
              ((org-roam--keyword-value line "#+title:")
               => (lambda (title)
                    (loop (+ eol 1) (+ eol 1) title file-id heading in-drawer
                          current nodes links)))
              (else
               (loop (+ eol 1) (+ eol 1) file-title file-id heading in-drawer
                     current nodes
                     (org-roam--push-links links current line-links path at)))))))))

(define (org-roam--basename path)
  (let loop ((at (- (string-length path) 1)))
    (cond ((< at 0) path)
          ((char=? (string-ref path at) #\/) (substring path (+ at 1)))
          (else (loop (- at 1))))))

;; --- the index ----------------------------------------------------------------
;; The cache is what a database would have been. Keying on mtime means a scan
;; re-reads only what changed, and means nothing can be stale against the text:
;; the file IS the record, and the cache is only an optimisation over reading it.

(define (org-roam--mtime path)
  (catch #t (lambda () (file-mtime path)) (lambda failure 0)))

(define (org-roam--entry path)
  (let ((cached (get-entry path *org-roam-cache*))
        (mtime (org-roam--mtime path)))
    (if (and cached (= (car cached) mtime))
        cached
        (let* ((parsed (org-roam--parse path (org-roam--read path)))
               (entry (cons mtime parsed)))
          (set! *org-roam-cache* (put-entry path entry *org-roam-cache*))
          entry))))

;; mtime has one-second granularity, so a file written twice within a second
;; can carry a timestamp the cache already knows. The editor's own writes are
;; therefore invalidated EXPLICITLY -- that is the case that actually happens,
;; because creating a note and giving it an id are one keystroke apart.
(define (org-roam-forget path)
  (set! *org-roam-cache* (remove-key path *org-roam-cache*))
  path)

(add-hook "buffer-saved"
  (lambda (name path) (when (string? path) (org-roam-forget path))))

;; A full re-read, and the escape hatch for the remaining case: someone else
;; changed a file within the same second as the last scan.
(define (org-roam-sync)
  (set! *org-roam-cache* '())
  (let ((paths (org-roam-files)))
    (for-each org-roam--entry paths)
    (length paths)))

;; Collected as a list of lists and flattened ONCE. Appending onto an
;; accumulator per file copies everything gathered so far on every step, which
;; is invisible on ten notes and quadratic on a real vault.
(define (org-roam--collect select)
  (apply append
         (let loop ((rest (org-roam-files)) (out '()))
           (if (null? rest)
               (reverse out)
               (loop (cdr rest) (cons (select (org-roam--entry (car rest))) out))))))

(define (org-roam-nodes) (org-roam--collect cadr))
(define (org-roam-links) (org-roam--collect caddr))

(define (org-roam-node id)
  (let loop ((rest (org-roam-nodes)))
    (cond ((null? rest) #f)
          ((string=? (car (car rest)) id) (car rest))
          (else (loop (cdr rest))))))

;; --- ids, slugs, and new notes -------------------------------------------------
;; The clock is the one thing this image's Scheme cannot read, so it comes from
;; `date` — once per note CREATED, never on a read path. A vault whose
;; filenames sort chronologically is worth one subprocess a note; the fallback
;; is a counter, which keeps names unique without keeping them ordered.

;; One `date` call yields every field a template can want, because three calls
;; for one note could also straddle a second boundary and disagree with each
;; other about what day it is.
(define (org-roam-clock)
  (let ((result (core-capture "date -u +%Y%m%d%H%M%S,%Y-%m-%d,%H:%M,%A")))
    (set! *org-roam-sequence* (+ *org-roam-sequence* 1))
    (let ((fields (and (= 0 (car result))
                       (org-roam--split (org-roam--trim (cadr result)) #\,))))
      (if (and fields (= (length fields) 4) (> (string-length (car fields)) 8))
          (list (cons "timestamp" (car fields))
                (cons "date" (cadr fields))
                (cons "time" (caddr fields))
                (cons "weekday" (cadddr fields)))
          (let ((fallback (string-append "note"
                                         (number->string *org-roam-sequence*))))
            (list (cons "timestamp" fallback) (cons "date" fallback)
                  (cons "time" "") (cons "weekday" "")))))))

(define (org-roam--split text separator)
  (let loop ((chars (string->list text)) (current '()) (out '()))
    (cond ((null? chars)
           (reverse (cons (list->string (reverse current)) out)))
          ((char=? (car chars) separator)
           (loop (cdr chars) '() (cons (list->string (reverse current)) out)))
          (else (loop (cdr chars) (cons (car chars) current) out)))))

(define (org-roam--timestamp) (get-entry "timestamp" (org-roam-clock)))

(define (org-roam--hex digits)
  (let loop ((left digits) (out ""))
    (if (= left 0)
        out
        (loop (- left 1)
              (string-append out
                (string (string-ref "0123456789abcdef" (random 16))))))))

;; UUID-LIKE rather than a real UUID: an org id is just a string, and what
;; matters is that Emacs and this editor agree on it and that it does not
;; collide. The trailing group is the timestamp rather than twelve hex digits,
;; which does the collision job and makes an id legible; the random prefix
;; covers two notes made in the same second.
(define (org-roam-new-id stamp)
  (string-append (org-roam--hex 8) "-" (org-roam--hex 4) "-" (org-roam--hex 4)
                 "-" (org-roam--hex 4) "-" stamp))

(define (org-roam-slug title)
  (let loop ((chars (string->list (org-roam--downcase title))) (out '()) (gap #f))
    (cond ((null? chars)
           ;; a title ending in punctuation would otherwise leave a trailing
           ;; separator, which is the sort of thing you notice in `ls` forever
           (let trim ((rest out))
             (cond ((null? rest) "note")
                   ((char=? (car rest) #\_) (trim (cdr rest)))
                   (else (list->string (reverse rest))))))
          ((or (char-alphabetic? (car chars)) (char-numeric? (car chars)))
           (loop (cdr chars) (cons (car chars) out) #f))
          ((or gap (null? out)) (loop (cdr chars) out gap))
          (else (loop (cdr chars) (cons #\_ out) #t)))))

(define (org-roam--write path text)
  (catch #t
    (lambda ()
      (call-with-output-file path (lambda (port) (display text port)))
      path)
    (lambda failure #f)))

;; --- templates ------------------------------------------------------------------
;; A template is a filename pattern and a body pattern over the same field set,
;; substituted with `${name}`. Emacs's templates are a small language of their
;; own -- `%<%Y>` time formats, `%?` for where the cursor lands, capture into an
;; existing heading -- and most of that exists because Emacs capture predates
;; org-roam and had to be general. What people actually configure is the
;; filename, the header, and where the point ends up, so that is what this is.
;;
;; Fields: title, slug, id, timestamp, date, time, weekday. A filename pattern
;; may contain slashes; the directories are created.
;;
;; Registering one is TRUSTED, like registering a clipboard provider or a
;; language server: it is a config-file operation, and a template writes files.

(define *org-roam-templates* '())       ; name -> (filename body)
(define *org-roam-template-order* '())

;; A template may be registered without being OFFERED. The daily template is
;; the case: its filename is the date, so a title typed at the capture prompt
;; would be silently discarded, and a prompt whose answer goes nowhere is worse
;; than one key fewer. It is reachable by its own command instead.
(define (org-roam-register-template name filename body . rest)
  (unless (and (string? name) (string? filename) (string? body))
    (error 'wrong-type-arg "a template needs a name, a filename, and a body"))
  (let ((offered (if (null? rest) #t (car rest))))
    (set! *org-roam-templates*
          (put-entry name (list filename body) *org-roam-templates*))
    (if offered
        (unless (member name *org-roam-template-order*)
          (set! *org-roam-template-order*
                (append *org-roam-template-order* (list name))))
        (set! *org-roam-template-order*
              (remove-value name *org-roam-template-order*)))
    name))

;; The templates capture offers, in registration order.
(define (org-roam-templates) *org-roam-template-order*)

(define (org-roam-template-names) (reverse (map car *org-roam-templates*)))

(define (org-roam-template name) (get-entry name *org-roam-templates*))

;; `${name}` and nothing else. An unknown field expands to nothing rather than
;; raising: a typo in a config file should give you a note with a gap in it,
;; not an editor that refuses to capture.
(define (org-roam-expand pattern fields)
  (let ((size (string-length pattern)))
    (let loop ((at 0) (pieces '()))
      (let ((found (string-position "${" pattern at)))
        (if (not found)
            (apply string-append
                   (reverse (cons (substring pattern at size) pieces)))
            (let ((stop (string-position "}" pattern found)))
              (if (not stop)
                  (apply string-append
                         (reverse (cons (substring pattern at size) pieces)))
                  (loop (+ stop 1)
                        (cons (or (get-entry (substring pattern (+ found 2) stop)
                                             fields)
                                  "")
                              (cons (substring pattern at found) pieces))))))))))

;; The header Emacs writes, so a note made here opens as a node there.
(define *org-roam-default-body*
  ":PROPERTIES:\n:ID:       ${id}\n:END:\n#+title: ${title}\n\n")

(org-roam-register-template "default" "${timestamp}-${slug}.org"
                            *org-roam-default-body*)

(define (org-roam--parent path)
  (let loop ((at (- (string-length path) 1)))
    (cond ((< at 0) #f)
          ((char=? (string-ref path at) #\/) (substring path 0 at))
          (else (loop (- at 1))))))

;; A filename pattern may name a subdirectory, so it may need one. There is no
;; mkdir in the image's Scheme and inventing a primitive for a once-per-note
;; action would be the wrong trade.
(define (org-roam--ensure-directory path)
  (let ((parent (org-roam--parent path)))
    (when (and parent (not (file-exists? parent)))
      (core-capture (string-append "mkdir -p " (pipe--shell-quote parent))))
    parent))

(define (org-roam-fields title)
  (let* ((clock (org-roam-clock))
         (id (org-roam-new-id (get-entry "timestamp" clock))))
    (append (list (cons "title" title)
                  (cons "slug" (org-roam-slug title))
                  (cons "id" id))
            clock)))

;; Capturing onto a path that already exists OPENS it rather than overwriting:
;; that is what makes a daily note idempotent, and overwriting a note because
;; its name collided would be the worst bug this file could have.
(define (org-roam-capture-into template title)
  (let ((entry (org-roam-template template))
        (clean (org-roam--trim title)))
    (cond ((not entry)
           (message (string-append "no such template: " template)) #f)
          ((string=? clean "") (message "a note needs a title") #f)
          (else
           (let* ((fields (org-roam-fields clean))
                  (path (string-append (org-roam-directory) "/"
                                       (org-roam-expand (car entry) fields))))
             (org-roam--ensure-directory path)
             (let ((existed (file-exists? path)))
               (if (and (not existed)
                        (not (org-roam--write
                               path (org-roam-expand (cadr entry) fields))))
                   (begin (message (string-append "could not write " path)) #f)
                   (begin
                     (org-roam-forget path)
                     (open-file path)
                     (set-selections (list (list (core-buffer-length)
                                                 (core-buffer-length))))
                     (message (string-append "note: " (org-roam--basename path)))
                     ;; An existing note keeps ITS id. Returning the freshly
                     ;; generated one would be a lie about a file this call did
                     ;; not write, and the id is what a caller links to.
                     (if existed
                         (let ((nodes (or (org-roam-buffer-nodes) '())))
                           (if (pair? nodes) (car nodes)
                               (list (get-entry "id" fields) clean path 0 0)))
                         (list (get-entry "id" fields) clean path 0 0))))))))))

(define (org-roam-create title) (org-roam-capture-into "default" title))

;; --- finding, inserting, following ---------------------------------------------

(define (org-roam--stars count)
  (if (<= count 0) "" (string-append "*" (org-roam--stars (- count 1)))))

(define (org-roam--label node)
  (let ((level (list-ref node 4)))
    (string-append (if (= level 0) ""
                       (string-append (org-roam--stars level) " "))
                   (cadr node)
                   "  (" (org-roam--basename (caddr node)) ")")))

(define (org-roam-visit node)
  (record-jump)
  (open-file (caddr node))
  (set-selections (list (list (cadddr node) (cadddr node))))
  (cadddr node))

(define (org-roam-find)
  (let ((nodes (org-roam-nodes))
        (client (org-roam-owner)))
    (if (null? nodes)
        (begin (message "no notes found; space r c makes one") #f)
        (open-fuzzy-picker-for client
          (map (lambda (node)
                 (list (org-roam--label node) (lambda () (org-roam-visit node))))
               nodes)))))

(define (org-roam-insert)
  (let ((nodes (org-roam-nodes))
        (client (org-roam-owner)))
    (if (null? nodes)
        (begin (message "no notes to link to") #f)
        (open-fuzzy-picker-for client
          (map (lambda (node)
                 (list (org-roam--label node)
                       (lambda ()
                         (insert-text (string-append "[[id:" (car node) "]["
                                                     (cadr node) "]]")))))
               nodes)))))

;; The template is chosen BEFORE the title, as it is in Emacs, and the choice
;; is skipped entirely when there is only the default -- a picker with one item
;; is a keystroke that teaches nothing.
(define (org-roam-capture-template template)
  (open-prompt (string-append template " title")
               (lambda (title) (org-roam-capture-into template title))))

(define (org-roam-capture)
  (let ((names (org-roam-templates)))
    (if (null? (cdr names))
        (org-roam-capture-template (car names))
        (open-picker-for (org-roam-owner)
          (map (lambda (name)
                 (list name (lambda () (org-roam-capture-template name))))
               names)))))

;; The link under the cursor, found within its own line: a link cannot span
;; one, and scanning the buffer for the nearest bracket would happily match a
;; link three paragraphs away.
(define (org-roam--line-around offset)
  (let* ((text (core-buffer-text))
         (size (string-length text))
         (start (let loop ((at (min offset size)))
                  (cond ((<= at 0) 0)
                        ((char=? (string-ref text (- at 1)) #\newline) at)
                        (else (loop (- at 1))))))
         (stop (or (string-position "\n" text (min offset size)) size)))
    (list start (substring text start stop))))

(define (org-roam-link-at-cursor)
  (let* ((offset (car (car (selection-ranges))))
         (around (org-roam--line-around offset))
         (start (car around))
         (line (cadr around))
         (column (- offset start)))
    (let loop ((at 0))
      (let ((found (string-position "[[id:" line at)))
        (and found
             (let* ((id-start (+ found 5))
                    (id-stop (or (string-position "]" line id-start)
                                 (string-length line)))
                    (close (or (string-position "]]" line id-stop)
                               (string-length line))))
               (if (and (>= column found) (<= column (+ close 2)))
                   (substring line id-start id-stop)
                   (loop (+ id-stop 1)))))))))

(define (org-roam-follow)
  (let ((id (org-roam-link-at-cursor)))
    (cond ((not id) (message "no roam link under the cursor") #f)
          ((org-roam-node id) => org-roam-visit)
          (else (message (string-append "no note with id " id)) #f))))

;; --- backlinks ------------------------------------------------------------------
;; The half of a Zettelkasten a plain file tree cannot give you: what points
;; HERE. It is the listing pattern the agenda, dired and the status buffer all
;; use, over the link index instead of over one file.

;; Parsed from the BUFFER rather than looked up in the index, so it reflects
;; edits you have not saved -- the same reason the agent client serves reads
;; from buffers. It also makes this correct at exactly the moment the index is
;; not: right after adding an id, before anything has been written.
(define (org-roam-buffer-nodes)
  (let ((path (core-buffer-path)))
    (and path (car (org-roam--parse path (core-buffer-text))))))

(define (org-roam-node-at-cursor)
  (let ((nodes (org-roam-buffer-nodes))
        (offset (car (car (selection-ranges)))))
    (and nodes
         (let loop ((rest nodes) (best #f))
           (cond ((null? rest) best)
                 ((and (<= (cadddr (car rest)) offset)
                       (or (not best) (>= (cadddr (car rest)) (cadddr best))))
                  (loop (cdr rest) (car rest)))
                 (else (loop (cdr rest) best)))))))

(define (org-roam-backlinks-of id)
  (let loop ((rest (org-roam-links)) (out '()))
    (cond ((null? rest) (reverse out))
          ((string=? (cadr (car rest)) id) (loop (cdr rest) (cons (car rest) out)))
          (else (loop (cdr rest) out)))))

(define (org-roam--source-label link)
  (let ((source (and (car link) (org-roam-node (car link)))))
    (string-append "  " (if source (cadr source) "(no node)")
                   "  (" (org-roam--basename (caddr link)) ")")))

(define (org-roam-backlinks)
  (let ((node (org-roam-node-at-cursor)))
    (if (not node)
        (begin (message "this buffer is not a roam node") #f)
        (let* ((links (org-roam-backlinks-of (car node)))
               (body (if (null? links)
                         "(nothing links here)"
                         (join (map org-roam--source-label links) "\n"))))
          (set! *org-roam-backlink-rows*
                (put-entry (org-roam-owner)
                           (map (lambda (link) (list (caddr link) (cadddr link)))
                                links)
                           *org-roam-backlink-rows*))
          (let ((rendered (string-append "backlinks: " (cadr node) "\n\n" body "\n")))
            (if (member *org-roam-backlink-buffer* (core-buffer-names))
                (begin (switch-buffer *org-roam-backlink-buffer*)
                       (set-selections (list (list 0 (core-buffer-length))))
                       (replace-selections rendered "org-roam"))
                (begin (core-buffer-create *org-roam-backlink-buffer* rendered)
                       (switch-buffer *org-roam-backlink-buffer*))))
          (let ((at (investigation-line-start *org-roam-backlink-header-lines*)))
            (set-selections (list (list at at))))
          (set-mode "org-roam-backlinks")
          (length links)))))

(define (org-roam-backlink-selected)
  (let* ((rows (or (get-entry (org-roam-owner) *org-roam-backlink-rows*) '()))
         (index (- (investigation-cursor-line) *org-roam-backlink-header-lines*)))
    (and (>= index 0) (< index (length rows)) (list-ref rows index))))

(define (org-roam-backlink-move delta)
  (let* ((rows (or (get-entry (org-roam-owner) *org-roam-backlink-rows*) '()))
         (index (- (investigation-cursor-line) *org-roam-backlink-header-lines*))
         (next (max 0 (min (max 0 (- (length rows) 1)) (+ index delta))))
         (at (investigation-line-start (+ next *org-roam-backlink-header-lines*))))
    (set-selections (list (list at at)))
    next))

(define (org-roam-backlink-visit)
  (let ((row (org-roam-backlink-selected)))
    (if (not row)
        #f
        (begin (set-mode "normal")
               (record-jump)
               (open-file (car row))
               (set-selections (list (list (cadr row) (cadr row))))
               (cadr row)))))

(define (org-roam-backlink-quit) (set-mode "normal") (switch-buffer "*scratch*"))

;; --- giving the current file an id ----------------------------------------------
;; A note written by hand, or one that predates the vault, is not a node until
;; it has an id. Adding one is the smallest possible edit: a drawer at the top.

;; A heading under the cursor gets its OWN id, which is what org does and what
;; makes heading nodes reachable at all; otherwise the id goes on the file.
;; `org-headline-at-cursor` comes from 80-org.scm -- plugins load in name order,
;; so 90 may build on 80, and this is the reason the numbers exist.
(define (org-roam--id-target)
  (let* ((heading (and (org-buffer?) (org-headline-at-cursor)))
         (nodes (or (org-roam-buffer-nodes) '()))
         (node-at (lambda (offset)
                    (let loop ((rest nodes))
                      (cond ((null? rest) #f)
                            ((= (cadddr (car rest)) offset) (car rest))
                            (else (loop (cdr rest))))))))
    (cond ((and heading (not (node-at (car heading))))
           (list (+ (caddr heading) 1) "heading"))
          ((not (node-at 0)) (list 0 "file"))
          (else #f))))

(define (org-roam-id-create)
  (if (not (core-buffer-path))
      (begin (message "this buffer is not a file") #f)
      (let ((target (org-roam--id-target)))
        (if (not target)
            (begin (message "already a node") #f)
            (let ((id (org-roam-new-id (org-roam--timestamp))))
              (set-selections (list (list (car target) (car target))))
              (insert-text (string-append ":PROPERTIES:\n:ID:       " id "\n:END:\n"))
              (save-buffer)
              (message (string-append (cadr target) " id: " id))
              id)))))

;; --- commands and keys ------------------------------------------------------------

(define (org-roam--leader thunk)
  (lambda () (set-mode "normal") (thunk)))

(define-command "org-roam-find" (org-roam--leader org-roam-find)
  "Find a note by title.")
(define-command "org-roam-insert" (org-roam--leader org-roam-insert)
  "Insert a link to a note at the cursor.")
(define-command "org-roam-capture" (org-roam--leader org-roam-capture)
  "Create a note with a title.")
(define-command "org-roam-follow" (org-roam--leader org-roam-follow)
  "Open the note the link under the cursor names.")
(define-command "org-roam-backlinks" (org-roam--leader org-roam-backlinks)
  "List the notes linking to this one.")
(define-command "org-roam-id-create" (org-roam--leader org-roam-id-create)
  "Give this file an org id, making it a node.")
(define-command "org-roam-sync" (org-roam--leader (lambda () (org-roam-sync)))
  "Re-read every note that changed since the last scan.")

(define-command "org-roam-backlink-visit" (lambda () (org-roam-backlink-visit))
  "Open the note on this line.")
(define-command "org-roam-backlink-next" (lambda () (org-roam-backlink-move 1))
  "Move down the backlinks.")
(define-command "org-roam-backlink-prev" (lambda () (org-roam-backlink-move -1))
  "Move up the backlinks.")
(define-command "org-roam-backlink-quit" (lambda () (org-roam-backlink-quit))
  "Leave the backlinks.")

(define-command "roam-leader-prefix" (lambda () (set-mode "roam-leader"))
  "Read a roam command.")
(define-command "roam-leader-cancel" (lambda () (set-mode "normal"))
  "Cancel the roam leader.")

(map-key "extension-leader" "r" "roam-leader-prefix")

(add-hint-mode "roam-leader")

(map-key "roam-leader" "f" "org-roam-find")
(map-key "roam-leader" "i" "org-roam-insert")
(map-key "roam-leader" "c" "org-roam-capture")
(map-key "roam-leader" "ret" "org-roam-follow")
(map-key "roam-leader" "o" "org-roam-follow")
(map-key "roam-leader" "b" "org-roam-backlinks")
(map-key "roam-leader" "I" "org-roam-id-create")
(map-key "roam-leader" "s" "org-roam-sync")
(map-key "roam-leader" "escape" "roam-leader-cancel")

(map-key "org-roam-backlinks" "ret" "org-roam-backlink-visit")
(map-key "org-roam-backlinks" "j" "org-roam-backlink-next")
(map-key "org-roam-backlinks" "k" "org-roam-backlink-prev")
(map-key "org-roam-backlinks" "down" "org-roam-backlink-next")
(map-key "org-roam-backlinks" "up" "org-roam-backlink-prev")
(map-key "org-roam-backlinks" "g" "org-roam-backlinks")
(map-key "org-roam-backlinks" "q" "org-roam-backlink-quit")
(map-key "org-roam-backlinks" "escape" "org-roam-backlink-quit")

;; a departed client's backlink rows are state nothing will ever close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *org-roam-backlink-rows* (remove-key client *org-roam-backlink-rows*))))
