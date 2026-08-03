;;; org-roam dailies: one note per day, and a way to walk them.
;;;
;;; A daily note is not a new mechanism — it is a capture template whose
;;; filename is the date and whose target is idempotent, so pressing the key
;;; twice on the same day opens the note rather than making a second one. That
;;; property is what `org-roam-capture-into` already guarantees by refusing to
;;; overwrite an existing path, and it is the whole reason dailies are
;;; templates rather than their own code path.
;;;
;;; Walking is deliberately over the notes that EXIST rather than over the
;;; calendar. "Yesterday" as date arithmetic needs a date library or GNU
;;; `date -d`, and neither is worth depending on for a question you never
;;; actually ask: browsing a journal means going to the previous entry, not to
;;; a day that may well be empty.
;;;
;;; Numbered 91 because it extends 90-org-roam.scm — plugins load in name
;;; order, and this one registers a template into that file's registry.

(define-option "org-roam-dailies-directory" "daily"
  (lambda (value) (and (string? value) (> (string-length value) 0))))

(define *org-roam-daily-body*
  ":PROPERTIES:\n:ID:       ${id}\n:END:\n#+title: ${date}\n\n* ${weekday}\n\n")

;; Registered but not OFFERED at the capture prompt: the filename is the date,
;; so a title typed there would go nowhere. `space r d` is how you reach it.
(org-roam-register-template "daily" "${dailies}/${date}.org"
                            *org-roam-daily-body* #f)

;; Relative to the vault unless the option names an absolute path, which is the
;; case for a journal kept outside the notes it links to.
(define (org-roam-dailies-directory)
  (let ((configured (option "org-roam-dailies-directory")))
    (if (char=? (string-ref configured 0) #\/)
        configured
        (string-append (org-roam-directory) "/" configured))))

;; `${dailies}` has to exist as a field for the daily template's filename to
;; mean anything, and it is added for every template so a user's own template
;; can file into the journal too. Redefining a procedure another plugin defined
;; is the ordinary extension mechanism here -- dispatch is late-bound -- and
;; reload re-reads 90 before 91, so the wrap is applied to a fresh base each
;; time rather than stacking on the previous wrap.
(define org-roam--base-fields org-roam-fields)

(define (org-roam-fields title)
  (cons (cons "dailies" (option "org-roam-dailies-directory"))
        (org-roam--base-fields title)))

;; Sorted by name, which for ISO dates is sorted by date -- the one thing
;; YYYY-MM-DD is for.
(define (org-roam-dailies-files)
  (let* ((directory (org-roam-dailies-directory))
         (names (if (file-exists? directory)
                    (catch #t (lambda () (directory->list directory))
                      (lambda failure '()))
                    '())))
    (sort! (let loop ((rest names) (out '()))
             (cond ((null? rest) out)
                   ((org-roam--org-file? (car rest))
                    (loop (cdr rest)
                          (cons (string-append directory "/" (car rest)) out)))
                   (else (loop (cdr rest) out))))
           string<?)))

(define (org-roam-dailies-today)
  (let ((date (get-entry "date" (org-roam-clock))))
    (org-roam-capture-into "daily" date)))

(define (org-roam-dailies-open path)
  (record-jump)
  (open-file path)
  (set-selections (list (list (core-buffer-length) (core-buffer-length))))
  path)

;; Where the walk starts: the daily you are looking at, or -- when you are not
;; looking at one -- today, so that the first press of `[` lands on the most
;; recent entry rather than on the oldest.
(define (org-roam-dailies--here)
  (let ((path (core-buffer-path))
        (files (org-roam-dailies-files)))
    (if (and path (member path files))
        path
        (string-append (org-roam-dailies-directory) "/"
                       (get-entry "date" (org-roam-clock)) ".org"))))

(define (org-roam-dailies-step delta)
  (let ((files (org-roam-dailies-files))
        (here (org-roam-dailies--here)))
    (if (null? files)
        (begin (message "no daily notes yet") #f)
        (let ((found
                (if (> delta 0)
                    (let loop ((rest files))
                      (cond ((null? rest) #f)
                            ((string>? (car rest) here) (car rest))
                            (else (loop (cdr rest)))))
                    (let loop ((rest files) (best #f))
                      (cond ((null? rest) best)
                            ((string<? (car rest) here) (loop (cdr rest) (car rest)))
                            (else best))))))
          (if found
              (org-roam-dailies-open found)
              (begin (message (if (> delta 0) "no later daily note"
                                  "no earlier daily note"))
                     #f))))))

(define (org-roam-dailies-find)
  (let ((files (org-roam-dailies-files)))
    (if (null? files)
        (begin (message "no daily notes yet") #f)
        (open-fuzzy-picker-for (org-roam-owner)
          (map (lambda (path)
                 (list (org-roam--basename path)
                       (lambda () (org-roam-dailies-open path))))
               (reverse files))))))          ; newest first

(define-command "org-roam-dailies-today" (org-roam--leader org-roam-dailies-today)
  "Open today's daily note, creating it if needed.")
(define-command "org-roam-dailies-previous"
  (org-roam--leader (lambda () (org-roam-dailies-step -1)))
  "Open the previous daily note that exists.")
(define-command "org-roam-dailies-next"
  (org-roam--leader (lambda () (org-roam-dailies-step 1)))
  "Open the next daily note that exists.")
(define-command "org-roam-dailies-find" (org-roam--leader org-roam-dailies-find)
  "Choose a daily note, newest first.")

(map-key "roam-leader" "d" "org-roam-dailies-today")
(map-key "roam-leader" "D" "org-roam-dailies-find")
(map-key "roam-leader" "[" "org-roam-dailies-previous")
(map-key "roam-leader" "]" "org-roam-dailies-next")
