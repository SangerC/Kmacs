;;; Themes, as data.
;;;
;;; The image ships one theme, `default`, and it is empty -- an empty theme
;;; means "the built-in faces", which is what makes adding theming change
;;; nothing about how the editor looks until someone asks. Everything else
;;; belongs here, in a plugin, for the same reason dired and magit do: it is a
;;; choice, not a mechanism.
;;;
;;; A theme is a list of (face . attributes) and it only says what it wants to
;;; differ. `apply-theme` lays it over the defaults, so a theme that has an
;;; opinion about comments and nothing else is three lines long, and a face
;;; added by a later version of the editor keeps a sensible look under a theme
;;; written before it existed.
;;;
;;; The colours below are written as PALETTE INDICES rather than names where a
;;; specific shade is meant. A name like "blue" is whatever the terminal's own
;;; scheme says it is -- which is the right answer for a theme meant to sit
;;; inside the user's colours, and the wrong one for a theme that is trying to
;;; be a particular set of colours.

;; Nothing but structure: no colour at all, so the editor reads the same over a
;; serial line, in a recording, or for anyone the colour distinctions are not
;; distinctions for. Everything a colour used to say is said by weight instead.
(define-theme "mono"
  '(("keyword" . ((bold . #t)))
    ("type" . ((underline . #t)))
    ("string" . ((italic . #t)))
    ("value" . ())
    ("comment" . ((dim . #t)))
    ("meta" . ((dim . #t)))
    ("function" . ((bold . #t)))
    ("match" . ((reverse . #t)))
    ("warning" . ((bold . #t)))
    ("error" . ((bold . #t) (underline . #t)))
    ("proposal" . ((dim . #t) (italic . #t)))
    ("conflict" . ((dim . #t) (underline . #t)))
    ("inlay" . ((dim . #t) (italic . #t)))
    ("gutter-added" . ((bold . #t)))
    ("gutter-modified" . ((dim . #t)))
    ("gutter-deleted" . ((bold . #t)))
    ("diagnostic-error" . ((bold . #t)))
    ("diagnostic-warning" . ((dim . #t)))
    ("diagnostic-info" . ((dim . #t)))))

;; A dark theme that names its own shades, so it looks the same in every
;; terminal rather than inheriting sixteen colours from whatever the user's
;; profile happens to set.
(define-theme "night"
  '(("keyword" . ((fg . 176)))
    ("type" . ((fg . 116)))
    ("string" . ((fg . 150)))
    ("value" . ((fg . 179)))
    ("comment" . ((fg . 245)))
    ("meta" . ((fg . 109)))
    ("function" . ((fg . 111) (bold . #t)))
    ("match" . ((fg . 235) (bg . 222)))
    ("warning" . ((fg . 179) (bold . #t)))
    ("error" . ((fg . 174) (bold . #t)))
    ("hint" . ((fg . 108) (underline . #t)))
    ("proposal" . ((fg . 66)))
    ("conflict" . ((fg . 131)))
    ("inlay" . ((fg . 96)))
    ("fold" . ((fg . 240)))
    ("line-number" . ((fg . 240)))
    ("gutter-added" . ((fg . 108)))
    ("gutter-modified" . ((fg . 179)))
    ("gutter-deleted" . ((fg . 174)))
    ("window-inactive" . ((fg . 244)))
    ("status-approvals" . ((fg . 222)))
    ("diagnostic-error" . ((fg . 174)))
    ("diagnostic-warning" . ((fg . 179)))
    ("diagnostic-info" . ((fg . 109)))
    ("completion-item" . ((fg . 245)))
    ("picker-count" . ((fg . 245)))
    ("which-key" . ((fg . 245)))))

;; Light terminals need their own answer: the shades that read as "quiet" on a
;; dark background are the ones that vanish on a white one.
(define-theme "day"
  '(("keyword" . ((fg . 90)))
    ("type" . ((fg . 24)))
    ("string" . ((fg . 28)))
    ("value" . ((fg . 130)))
    ("comment" . ((fg . 102)))
    ("meta" . ((fg . 60)))
    ("function" . ((fg . 26) (bold . #t)))
    ("match" . ((fg . 235) (bg . 220)))
    ("warning" . ((fg . 130) (bold . #t)))
    ("error" . ((fg . 124) (bold . #t)))
    ("hint" . ((fg . 28) (underline . #t)))
    ("proposal" . ((fg . 66)))
    ("conflict" . ((fg . 124)))
    ("inlay" . ((fg . 97)))
    ("fold" . ((fg . 250)))
    ("line-number" . ((fg . 250)))
    ("gutter-added" . ((fg . 28)))
    ("gutter-modified" . ((fg . 130)))
    ("gutter-deleted" . ((fg . 124)))
    ("window-inactive" . ((fg . 102)))
    ("status-approvals" . ((fg . 130)))
    ("diagnostic-error" . ((fg . 124)))
    ("diagnostic-warning" . ((fg . 130)))
    ("diagnostic-info" . ((fg . 24)))
    ("completion-item" . ((fg . 102)))
    ("picker-count" . ((fg . 102)))
    ("which-key" . ((fg . 102)))))

;; Setting the OPTION rather than calling apply-theme directly, so that the
;; current theme has one place to be read from and `space t` and an init file
;; cannot end up disagreeing about what is on.
(define-command "theme"
  (lambda (name) (set-option "theme" name))
  "Apply a theme by name.")

(define-command "theme-picker"
  (lambda ()
    (set-mode "normal")
    (open-picker
      (map (lambda (name)
             (list name (lambda () (set-option "theme" name) (message name))))
           (theme-names))))
  "Choose a theme.")

(map-key "extension-leader" "T" "theme-picker")
