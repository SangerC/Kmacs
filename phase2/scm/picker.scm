;;; Menu picker (DESIGN §5): a client is shown a list of labels, navigates,
;;; and selects one to run its action. The label->action binding lives here in
;;; Scheme; the viewer only paints the labels and the selected index. Picker
;;; state and mode are per identity so several clients hold independent pickers.
;;;
;;; Every picker can be narrowed by a fuzzy query, which is what makes external
;;; finders usable throughout the editor rather than in one bespoke widget: the
;;; commands, references, symbols, marks, buffers and help listings all run
;;; through this one filter (see fuzzy.scm).
;;;
;;; Two entry modes over the same state, because both are wanted:
;;;   open-picker-for       navigate first — j/k move, `/` starts filtering
;;;   open-fuzzy-picker-for filter first  — typing narrows immediately, as an
;;;                         external finder would, with ctrl-n/ctrl-p to move
;;; Filtering lives in its own mode so that typing `j` narrows instead of
;;; moving: key BINDINGS are consulted before a mode's default, so the two
;;; behaviours cannot share one mode.

(define *pickers* '())      ; client -> (all-items filtered-items index query)

(define (picker-owner) (or (core-current-client) "batch"))

;; items is a list of (label thunk) or (label . thunk); normalize to pairs
(define (normalize-picker-item item)
  (cond ((and (pair? item) (pair? (cdr item)) (procedure? (cadr item)))
         (cons (car item) (cadr item)))
        ((and (pair? item) (procedure? (cdr item))) item)
        (else (error 'wrong-type-arg "picker item must be (label thunk)"))))

(define (picker-state) (get-entry (picker-owner) *pickers*))

(define (picker-open?) (if (picker-state) #t #f))

(define (picker-all-items)
  (let ((state (picker-state))) (if state (car state) '())))

(define (picker-visible-items)
  (let ((state (picker-state))) (if state (cadr state) '())))

(define (picker-items) (map car (picker-visible-items)))

(define (picker-index)
  (let ((state (picker-state))) (if state (caddr state) 0)))

(define (picker-query)
  (let ((state (picker-state))) (if state (cadddr state) "")))

(define (put-picker-state client all filtered index query)
  (set! *pickers* (put-entry client (list all filtered index query) *pickers*)))

;; Async policy (notably LSP responses) runs from the job-output hook without a
;; current request identity.  Capture the client when the request is made and
;; use this explicit form when the response arrives.
(define (open-picker-for client items)
  (let ((normalized (map normalize-picker-item items)))
    (put-picker-state client normalized normalized 0 "")
    (set-mode-for client "picker")
    (length normalized)))

(define (open-picker items) (open-picker-for (picker-owner) items))

;; Filter-first: the query is empty, so the whole list shows, but typing
;; narrows it immediately instead of moving the highlight.
(define (open-fuzzy-picker-for client items)
  (let ((normalized (map normalize-picker-item items)))
    (put-picker-state client normalized normalized 0 "")
    (set-mode-for client "picker-filter")
    (length normalized)))

(define (open-fuzzy-picker items) (open-fuzzy-picker-for (picker-owner) items))

;; Re-rank the full list against `query`. The highlight is clamped rather than
;; reset, so narrowing a list does not jump the selection to the top when the
;; item under it survives at a lower position.
(define (apply-picker-query query)
  (let ((state (picker-state)))
    (when state
      (let* ((all (car state))
             (labels (fuzzy-filter query (map car all)))
             (filtered (let loop ((rest labels) (out '()))
                         (if (null? rest)
                             (reverse out)
                             (let ((entry (assoc (car rest) all)))
                               (loop (cdr rest) (if entry (cons entry out) out))))))
             (count (length filtered))
             (index (if (= count 0) 0 (min (caddr state) (- count 1)))))
        (put-picker-state (picker-owner) all filtered index query)
        (notify-view-owner (picker-owner)))))
  (picker-query))

;; as elsewhere, a named key the keymap did not claim must not type its name
(define (picker-filter-insert key)
  (if (typed-key? key)
      (apply-picker-query (string-append (picker-query) key))
      (picker-query)))

(define (picker-filter-backspace)
  (let ((query (picker-query)))
    (if (string=? query "")
        query
        (apply-picker-query (substring query 0 (- (string-length query) 1))))))

(define (picker-start-filter)
  (set-mode "picker-filter")
  (picker-query))

;; Leaving the filter restores the whole list, so escape is an undo of the
;; narrowing rather than a way to lose the picker.
(define (picker-end-filter)
  (apply-picker-query "")
  (set-mode "picker")
  #t)

(define (picker-move delta)
  (let ((state (picker-state)))
    (when state
      (let ((count (length (cadr state))))
        (when (> count 0)
          (put-picker-state (picker-owner) (car state) (cadr state)
                            (modulo (+ (caddr state) delta) count)
                            (cadddr state))
          (notify-view-owner (picker-owner))))))
  (picker-index))

(define (close-picker)
  (set! *pickers* (remove-key (picker-owner) *pickers*))
  (set-mode "normal")
  #t)

(define (picker-choose)
  (let ((state (picker-state)))
    (if (not state)
        #f
        (let ((items (cadr state)) (index (caddr state)))
          (close-picker)
          (if (and (>= index 0) (< index (length items)))
              ((cdr (list-ref items index)))
              #f)))))

(define-command "picker-next" (lambda () (picker-move 1)) "Highlight the next picker item.")
(define-command "picker-prev" (lambda () (picker-move -1)) "Highlight the previous picker item.")
(define-command "picker-choose" (lambda () (picker-choose)) "Run the highlighted picker item.")
(define-command "picker-cancel" (lambda () (close-picker)) "Close the picker without choosing.")
(define-command "picker-filter" (lambda () (picker-start-filter)) "Narrow the picker by a fuzzy query.")
(define-command "picker-filter-end" (lambda () (picker-end-filter)) "Clear the picker filter.")
(define-command "picker-filter-backspace" (lambda () (picker-filter-backspace))
  "Delete the last character of the picker filter.")
(define-command "picker-filter-insert" (lambda (key) (picker-filter-insert key))
  "Append a typed key to the picker filter.")

;; a departed client's picker is transient state that nothing will ever close,
;; so drop it rather than leak it
(add-hook "client-disconnected"
  (lambda (client)
    (set! *pickers* (remove-key client *pickers*))))

(map-key "picker" "j" "picker-next")
(map-key "picker" "n" "picker-next")
(map-key "picker" "k" "picker-prev")
(map-key "picker" "p" "picker-prev")
(map-key "picker" "ret" "picker-choose")
(map-key "picker" "escape" "picker-cancel")
(map-key "picker" "/" "picker-filter")

;; ctrl-n / ctrl-p move while typing, the bindings an external finder uses
(map-key "picker-filter" "\x0e;" "picker-next")
(map-key "picker-filter" "\x10;" "picker-prev")
(map-key "picker-filter" "ret" "picker-choose")
(map-key "picker-filter" "escape" "picker-filter-end")
(map-key "picker-filter" "backspace" "picker-filter-backspace")
(set-mode-default "picker-filter" "picker-filter-insert")
