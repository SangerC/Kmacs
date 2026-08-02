;;; Window splits, stacked and side by side.
;;;
;;; The core gives each connection ONE current-buffer pointer. Rather than
;;; widening that — the boundary rule says extend native only when a constraint
;;; demands it — windows are Scheme policy: a client holds a layout and an
;;; active window, and the native pointer simply follows whichever window is
;;; active. Nothing in the core learns that splits exist.
;;;
;;; The layout is a TREE, not a list, because that is what mixing the two split
;;; directions requires: splitting a window that is already beside another has
;;; to subdivide that window's space, not the whole screen. A node is either
;;;
;;;   (leaf buffer selections)
;;;   (split axis child child)      axis is 'rows (stacked) or 'columns (beside)
;;;
;;; Leaves in left-to-right, top-to-bottom order are the windows; the active
;;; window is an index into that order, so navigation stays a simple sequence
;;; even though the layout nests.
;;;
;;; Geometry is emitted as FRACTIONS of the client area rather than rows and
;;; columns, because the render model is viewer-neutral: the editor does not
;;; know how large a terminal is, and a viewer that does can map fractions onto
;;; whatever it has. Splits divide their space evenly; resizing is not modelled.
;;;
;;; A window carries its OWN selections rather than deferring to the per-buffer
;;; selection store, so two windows showing the same buffer have independent
;;; cursors — the whole point of splitting a file to compare two places in it.
;;; State is created lazily, so a client that never splits has no layout at all
;;; and behaves exactly as before.

(define *windows* '())                  ; client -> (layout . active leaf index)

(define (window-owner) (or (core-current-client) "batch"))

(define (make-leaf name selections) (list 'leaf name selections))
(define (leaf? node) (eq? (car node) 'leaf))
(define (leaf-buffer node) (cadr node))
(define (leaf-selections node) (caddr node))

(define (make-split axis first second) (list 'split axis first second))
(define (split-axis node) (cadr node))
(define (split-first node) (caddr node))
(define (split-second node) (cadddr node))

(define (window-state)
  (or (get-entry (window-owner) *windows*)
      (cons (make-leaf (core-buffer-name) (selections)) 0)))

(define (put-window-state layout active)
  (set! *windows* (put-entry (window-owner) (cons layout active) *windows*)))

(define (window-layout) (car (window-state)))
(define (active-window-index) (cdr (window-state)))

;; leaves in display order, which is also navigation order
(define (layout-leaves node)
  (if (leaf? node)
      (list node)
      (append (layout-leaves (split-first node))
              (layout-leaves (split-second node)))))

(define (window-count) (length (layout-leaves (window-layout))))

;; --- tree surgery -----------------------------------------------------------
;; Replace the index-th leaf, counting in display order. The counter is carried
;; through the walk so the tree is rebuilt in one pass.
(define (replace-leaf node index replacement)
  (car (let walk ((node node) (at 0))
         (if (leaf? node)
             (cons (if (= at index) replacement node) (+ at 1))
             (let* ((left (walk (split-first node) at))
                    (right (walk (split-second node) (cdr left))))
               (cons (make-split (split-axis node) (car left) (car right))
                     (cdr right)))))))

(define (leaf-at node index) (list-ref (layout-leaves node) index))

;; Drop the index-th leaf and collapse the split that held it, since a split
;; with one child is just that child.
(define (remove-leaf node index)
  (car (let walk ((node node) (at 0))
         (if (leaf? node)
             (cons (if (= at index) #f node) (+ at 1))
             (let* ((left (walk (split-first node) at))
                    (right (walk (split-second node) (cdr left)))
                    (a (car left)) (b (car right)))
               (cons (cond ((not a) b)
                           ((not b) a)
                           (else (make-split (split-axis node) a b)))
                     (cdr right)))))))

;; --- live state <-> layout --------------------------------------------------
;; Fold the live buffer and cursor back into the active leaf, so the stored
;; layout is never stale when something reads or switches.
(define (sync-active-window)
  (let* ((state (window-state))
         (active (cdr state)))
    (put-window-state
      (replace-leaf (car state) active (make-leaf (core-buffer-name) (selections)))
      active)
    active))

;; Point the core at `index`'s buffer and restore the cursor that window was
;; left at, clamped in case the buffer shrank meanwhile. This does NOT fold the
;; live state back first: a caller that has just rearranged the tree must not
;; have the departing buffer written into whichever leaf that index now names.
(define (select-window-at index)
  (let* ((state (window-state))
         (layout (car state))
         (leaves (layout-leaves layout)))
    (if (or (< index 0) (>= index (length leaves)))
        #f
        (let ((target (list-ref leaves index)))
          (put-window-state layout index)
          (switch-buffer (leaf-buffer target))
          (let ((limit (core-buffer-length)))
            (set-raw-selections
              (map (lambda (range)
                     (list (min (car range) limit) (min (cadr range) limit)))
                   (leaf-selections target))))
          (notify-view-owner (window-owner))
          index))))

;; The user-facing switch: fold the live state into the window we are leaving,
;; then select the new one.
(define (activate-window index)
  (sync-active-window)
  (select-window-at index))

;; Folds live state in before reading: switching buffers does not go through
;; the window layer, so the active leaf is stale until something syncs it and a
;; reader reporting the stale name would be quietly wrong.
(define (window-buffers)
  (sync-active-window)
  (map leaf-buffer (layout-leaves (window-layout))))

;; --- splitting --------------------------------------------------------------
;; Split the active window along `axis`, the new window showing the same place
;; — so a split is a starting point you then navigate away from, not a jump.
;; The new window takes the slot after the old one, which keeps navigation
;; order matching what the eye sees.
(define (split-window-along axis)
  (unless (memq axis '(rows columns))
    (error 'invalid-axis "a split axis is rows or columns"))
  (sync-active-window)
  (let* ((state (window-state))
         (active (cdr state))
         (current (leaf-at (car state) active))
         (copy (make-leaf (leaf-buffer current) (leaf-selections current))))
    (put-window-state
      (replace-leaf (car state) active (make-split axis current copy))
      (+ active 1))
    (notify-view-owner (window-owner))
    (window-count)))

(define (split-window) (split-window-along 'rows))
(define (split-window-beside) (split-window-along 'columns))

;; Closing the last window would leave a client with nothing to look at, which
;; is not a representable state.
(define (close-window)
  (sync-active-window)
  (let* ((state (window-state))
         (active (cdr state))
         (count (window-count)))
    (if (<= count 1)
        (begin (message "cannot close the only window") #f)
        (let* ((remaining (remove-leaf (car state) active))
               (next (min active (- count 2))))
          (put-window-state remaining next)
          (select-window-at next)
          (- count 1)))))

(define (only-window)
  (sync-active-window)
  (let ((state (window-state)))
    (put-window-state (leaf-at (car state) (cdr state)) 0)
    (notify-view-owner (window-owner))
    1))

(define (next-window)
  (let ((count (window-count)))
    (if (<= count 1) #f
        (activate-window (modulo (+ (active-window-index) 1) count)))))

(define (previous-window)
  (let ((count (window-count)))
    (if (<= count 1) #f
        (activate-window (modulo (- (active-window-index) 1) count)))))

;; --- recentring -------------------------------------------------------------
;; Where a window has scrolled to is the VIEWER's state: only the viewer knows
;; how tall it is, and the editor deliberately renders a byte slice rather than
;; a screenful. But which key means "recentre" is editor policy, like every
;; other binding. So the two split the job: the command bumps a per-client
;; serial, the render model carries it, and a viewer recentres when the serial
;; it sees differs from the one it last acted on. A serial rather than a flag,
;; because a flag would have to be cleared by the reader and would fire again
;; on any client that rendered the same frame twice.

(define *recenters* '())                ; client -> serial

(define (recenter-serial) (or (get-entry (window-owner) *recenters*) 0))

(define (recenter)
  (let ((next (+ (recenter-serial) 1)))
    (set! *recenters* (put-entry (window-owner) next *recenters*))
    (notify-view-owner (window-owner))
    next))

(define-command "recenter" (lambda () (recenter))
  "Put the cursor back in the middle of the window.")
(map-key "normal" "\x0c;" "recenter")   ; ctrl-l, as in emacs

;; --- geometry ---------------------------------------------------------------
;; Rectangles as fractions of the client area, in leaf order. A split divides
;; its own space evenly along its axis, so nesting subdivides correctly: a
;; window split beside another, then split again, gets a quarter of the width
;; rather than half the screen.
(define (layout-rectangles node x y width height)
  (if (leaf? node)
      (list (list x y width height))
      (let ((axis (split-axis node)))
        (if (eq? axis 'rows)
            (let ((half (/ height 2)))
              (append (layout-rectangles (split-first node) x y width half)
                      (layout-rectangles (split-second node) x (+ y half) width half)))
            (let ((half (/ width 2)))
              (append (layout-rectangles (split-first node) x y half height)
                      (layout-rectangles (split-second node) (+ x half) y half height)))))))

;; s7 keeps exact rationals, and 1/2 is not JSON; emit decimals
(define (fraction->json value) (number->string (exact->inexact value)))

(define (window-model-json radius rectangle)
  (let* ((bounds (view-window-bounds radius))
         (start (car bounds)) (end (cadr bounds)))
    (string-append
      "{\"buffer\":\"" (json-escape (core-buffer-name)) "\","
      "\"path\":" (if (core-buffer-path)
                         (string-append "\"" (json-escape (core-buffer-path)) "\"") "null") ","
      "\"modified\":" (if (core-buffer-modified?) "true" "false") ","
      "\"version\":" (number->string (core-buffer-version)) ","
      "\"text\":\"" (json-escape (core-buffer-slice start end)) "\","
      "\"textStart\":" (number->string start) ","
      "\"textLine\":" (number->string (line-index-at start)) ","
      "\"x\":" (fraction->json (car rectangle)) ","
      "\"y\":" (fraction->json (cadr rectangle)) ","
      "\"width\":" (fraction->json (caddr rectangle)) ","
      "\"height\":" (fraction->json (cadddr rectangle)) ","
      "\"selections\":[" (join (map selection-json
                                     (view-window-selections start end)) ",") "],"
      "\"highlights\":[" (join (map highlight-json
                                    (view-window-highlights start end)) ",") "],"
      "\"folds\":[" (join (map fold-json (window-folds start end)) ",") "]}")))

;; Each window is rendered by making it active in turn, because the core can
;; only present one buffer at a time. The client's live state is restored
;; afterwards, and restoration runs even when a window fails to render — a
;; buffer can be deleted out from under a window.
(define (render-windows radius)
  (let* ((restore-index (sync-active-window))
         (layout (window-layout))
         (rectangles (layout-rectangles layout 0 0 1 1))
         (count (length rectangles))
         (rendered
           (catch #t
             (lambda ()
               (let loop ((at 0) (out '()))
                 (if (>= at count)
                     (reverse out)
                     (begin
                       (select-window-at at)
                       (loop (+ at 1)
                             (cons (window-model-json radius (list-ref rectangles at))
                                   out))))))
             (lambda failure '()))))
    (select-window-at restore-index)
    (string-append
      "{\"active\":" (number->string restore-index) ","
      "\"lineNumbers\":" (if (option "line-numbers") "true" "false") ","
      "\"wrap\":" (if (option "wrap") "true" "false") ","
      "\"recenterSerial\":" (number->string (recenter-serial)) ","
      "\"windows\":[" (join rendered ",") "]}")))

(define-command "split-window" (lambda () (split-window)) "Split the active window, stacked.")
(define-command "split-window-beside" (lambda () (split-window-beside))
  "Split the active window side by side.")
(define-command "close-window" (lambda () (close-window)) "Close the active window.")
(define-command "only-window" (lambda () (only-window)) "Close every window but the active one.")
(define-command "next-window" (lambda () (next-window)) "Move to the next window.")
(define-command "previous-window" (lambda () (previous-window)) "Move to the previous window.")

;; a window leader, so splits do not consume scarce normal-mode keys
(define-command "window-prefix" (lambda () (set-mode "window")) "Read a window command.")
(define-command "window-cancel" (lambda () (set-mode "normal")) "Leave window mode.")

(define (window-command name)
  (lambda () (set-mode "normal") (execute-command name)))

(define-command "window-split" (window-command "split-window") "Split stacked.")
(define-command "window-split-beside" (window-command "split-window-beside")
  "Split side by side.")
(define-command "window-close" (window-command "close-window") "Close the active window.")
(define-command "window-only" (window-command "only-window") "Keep only the active window.")
(define-command "window-next" (window-command "next-window") "Move to the next window.")
(define-command "window-previous" (window-command "previous-window") "Move to the previous window.")

(map-key "normal" "\x17;" "window-prefix")      ; ctrl-w, as in vi
(map-key "window" "s" "window-split")           ; stacked, as :split
(map-key "window" "v" "window-split-beside")    ; beside, as :vsplit
(map-key "window" "c" "window-close")
(map-key "window" "o" "window-only")
(map-key "window" "w" "window-next")
(map-key "window" "n" "window-next")
(map-key "window" "p" "window-previous")
(map-key "window" "escape" "window-cancel")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *windows* (remove-key client *windows*))
    (set! *recenters* (remove-key client *recenters*))))
