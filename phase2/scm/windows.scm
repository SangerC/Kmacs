;;; Window splits.
;;;
;;; The core gives each connection ONE current-buffer pointer. Rather than
;;; widening that — the boundary rule says extend native only when a constraint
;;; demands it — windows are Scheme policy: a client holds a list of windows and
;;; an active index, and the native pointer simply follows whichever window is
;;; active. Nothing in the core learns that splits exist.
;;;
;;; A window carries its OWN selections rather than deferring to the per-buffer
;;; selection store, so two windows showing the same buffer have independent
;;; cursors — the whole point of splitting a file to compare two places in it.
;;;
;;; State is created lazily: a client that never splits has no window list, and
;;; every accessor falls back to "one window on the current buffer". So the
;;; single-window path costs nothing and behaves exactly as before.

(define *windows* '())                  ; client -> (windows . active index)

(define (window-owner) (or (core-current-client) "batch"))

;; a window is (buffer-name selections)
(define (make-window name selections) (list name selections))
(define (window-buffer window) (car window))
(define (window-selections window) (cadr window))

(define (window-state)
  (or (get-entry (window-owner) *windows*)
      (cons (list (make-window (core-buffer-name) (selections))) 0)))

(define (put-window-state windows active)
  (set! *windows* (put-entry (window-owner) (cons windows active) *windows*)))

(define (window-list) (car (window-state)))
(define (window-count) (length (window-list)))
(define (active-window-index) (cdr (window-state)))

;; Folds the live buffer in before reading: switching buffers does not go
;; through the window layer, so the stored record for the active window is
;; stale until something syncs it, and a reader that reported the stale name
;; would be quietly wrong.
(define (window-buffers)
  (sync-active-window)
  (map window-buffer (window-list)))

;; Fold the live buffer and cursor back into the active window record, so the
;; stored list is never stale when something reads or switches.
(define (sync-active-window)
  (let* ((state (window-state))
         (windows (car state))
         (active (cdr state)))
    (put-window-state
      (let loop ((rest windows) (at 0) (out '()))
        (if (null? rest)
            (reverse out)
            (loop (cdr rest) (+ at 1)
                  (cons (if (= at active)
                            (make-window (core-buffer-name) (selections))
                            (car rest))
                        out))))
      active)
    active))

;; Point the core at `index`'s buffer and restore the cursor that window was
;; left at, clamped in case the buffer shrank meanwhile. This does NOT fold the
;; live state back first: callers that have just rearranged the list must not
;; have the departing buffer written into whichever slot now holds that index.
(define (select-window-at index)
  (let* ((state (window-state))
         (windows (car state))
         (count (length windows)))
    (if (or (< index 0) (>= index count))
        #f
        (let ((target (list-ref windows index)))
          (put-window-state windows index)
          (switch-buffer (window-buffer target))
          (let ((limit (core-byte-length (core-buffer-text))))
            (set-raw-selections
              (map (lambda (range)
                     (list (min (car range) limit) (min (cadr range) limit)))
                   (window-selections target))))
          (notify-view-owner (window-owner))
          index))))

;; The user-facing switch: fold the live buffer and cursor into the window we
;; are leaving, then select the new one.
(define (activate-window index)
  (sync-active-window)
  (select-window-at index))

;; Split the active window in two, the new one showing the same place — so a
;; split is a starting point you then navigate away from, not a jump.
(define (split-window)
  (sync-active-window)
  (let* ((state (window-state))
         (windows (car state))
         (active (cdr state))
         (copy (make-window (core-buffer-name) (selections))))
    (put-window-state
      (let loop ((rest windows) (at 0) (out '()))
        (cond ((null? rest) (reverse out))
              ((= at active) (loop (cdr rest) (+ at 1) (cons copy (cons (car rest) out))))
              (else (loop (cdr rest) (+ at 1) (cons (car rest) out)))))
      (+ active 1))
    (notify-view-owner (window-owner))
    (window-count)))

;; Closing the last window would leave a client with nothing to look at, which
;; is not a representable state.
(define (close-window)
  (sync-active-window)
  (let* ((state (window-state))
         (windows (car state))
         (active (cdr state)))
    (if (<= (length windows) 1)
        (begin (message "cannot close the only window") #f)
        (let* ((remaining (let loop ((rest windows) (at 0) (out '()))
                            (cond ((null? rest) (reverse out))
                                  ((= at active) (loop (cdr rest) (+ at 1) out))
                                  (else (loop (cdr rest) (+ at 1) (cons (car rest) out))))))
               (next (min active (- (length remaining) 1))))
          (put-window-state remaining next)
          (select-window-at next)
          (length remaining)))))

(define (only-window)
  (sync-active-window)
  (let* ((state (window-state))
         (windows (car state))
         (active (cdr state)))
    (put-window-state (list (list-ref windows active)) 0)
    (notify-view-owner (window-owner))
    1))

(define (next-window)
  (let ((count (window-count)))
    (if (<= count 1)
        #f
        (activate-window (modulo (+ (active-window-index) 1) count)))))

(define (previous-window)
  (let ((count (window-count)))
    (if (<= count 1)
        #f
        (activate-window (modulo (- (active-window-index) 1) count)))))

;; --- rendering --------------------------------------------------------------
;; Each window is rendered by making it active in turn, because the core can
;; only present one buffer at a time. The client's live state is restored
;; afterwards, and restoration runs even when a window fails to render — a
;; buffer can be deleted out from under a window.
(define (window-model-json radius)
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
      "\"selections\":[" (join (map selection-json
                                     (view-window-selections start end)) ",") "],"
      "\"highlights\":[" (join (map highlight-json
                                    (view-window-highlights start end)) ",") "]}")))

(define (render-windows radius)
  (let* ((restore-index (sync-active-window))
         (windows (window-list))
         (rendered
           (catch #t
             (lambda ()
               (let loop ((at 0) (out '()))
                 (if (>= at (length windows))
                     (reverse out)
                     (begin
                       (select-window-at at)
                       (loop (+ at 1) (cons (window-model-json radius) out))))))
             (lambda failure '()))))
    (select-window-at restore-index)
    (string-append
      "{\"active\":" (number->string restore-index) ","
      "\"windows\":[" (join rendered ",") "]}")))

(define-command "split-window" (lambda () (split-window)) "Split the active window.")
(define-command "close-window" (lambda () (close-window)) "Close the active window.")
(define-command "only-window" (lambda () (only-window)) "Close every window but the active one.")
(define-command "next-window" (lambda () (next-window)) "Move to the next window.")
(define-command "previous-window" (lambda () (previous-window)) "Move to the previous window.")

;; a window leader, so splits do not consume scarce normal-mode keys
(define-command "window-prefix" (lambda () (set-mode "window")) "Read a window command.")
(define-command "window-cancel" (lambda () (set-mode "normal")) "Leave window mode.")

(define (window-command name)
  (lambda () (set-mode "normal") (execute-command name)))

(define-command "window-split" (window-command "split-window") "Split the active window.")
(define-command "window-close" (window-command "close-window") "Close the active window.")
(define-command "window-only" (window-command "only-window") "Keep only the active window.")
(define-command "window-next" (window-command "next-window") "Move to the next window.")
(define-command "window-previous" (window-command "previous-window") "Move to the previous window.")

(map-key "normal" "\x17;" "window-prefix")      ; ctrl-w, as in vi
(map-key "window" "s" "window-split")
(map-key "window" "c" "window-close")
(map-key "window" "o" "window-only")
(map-key "window" "w" "window-next")
(map-key "window" "n" "window-next")
(map-key "window" "p" "window-previous")
(map-key "window" "escape" "window-cancel")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *windows* (remove-key client *windows*))))
