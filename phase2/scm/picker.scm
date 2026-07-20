;;; Menu picker (DESIGN §5): a client is shown a list of labels, navigates,
;;; and selects one to run its action. The label->action binding lives here in
;;; Scheme; the viewer only paints the labels and the selected index. Picker
;;; state and mode are per identity so several clients hold independent pickers.

(define *pickers* '())                  ; client name -> (items . index)

(define (picker-owner) (or (core-current-client) "batch"))

;; items is a list of (label thunk) or (label . thunk); normalize to pairs
(define (normalize-picker-item item)
  (cond ((and (pair? item) (pair? (cdr item)) (procedure? (cadr item)))
         (cons (car item) (cadr item)))
        ((and (pair? item) (procedure? (cdr item))) item)
        (else (error 'wrong-type-arg "picker item must be (label thunk)"))))

(define (open-picker items)
  (open-picker-for (picker-owner) items))

;; Async policy (notably LSP responses) runs from the job-output hook without a
;; current request identity.  Capture the client when the request is made and
;; use this explicit form when the response arrives.
(define (open-picker-for client items)
  (let ((normalized (map normalize-picker-item items)))
    (set! *pickers* (put-entry client (cons normalized 0) *pickers*))
    (set-mode-for client "picker")
    (core-view-changed)
    (length normalized)))

(define (picker-state) (get-entry (picker-owner) *pickers*))

(define (picker-open?) (if (picker-state) #t #f))

(define (picker-items)
  (let ((state (picker-state)))
    (if state (map car (car state)) '())))

(define (picker-index)
  (let ((state (picker-state))) (if state (cdr state) 0)))

(define (picker-move delta)
  (let ((state (picker-state)))
    (when state
      (let ((count (length (car state))))
        (when (> count 0)
          (set! *pickers*
                (put-entry (picker-owner)
                           (cons (car state) (modulo (+ (cdr state) delta) count))
                           *pickers*))
          (core-view-changed)))))
  (picker-index))

(define (close-picker)
  (set! *pickers* (remove-key (picker-owner) *pickers*))
  (set-mode "normal")
  (core-view-changed)
  #t)

(define (picker-choose)
  (let ((state (picker-state)))
    (if (not state)
        #f
        (let ((items (car state)) (index (cdr state)))
          (close-picker)
          (if (and (>= index 0) (< index (length items)))
              ((cdr (list-ref items index)))
              #f)))))

(define-command "picker-next" (lambda () (picker-move 1)) "Highlight the next picker item.")
(define-command "picker-prev" (lambda () (picker-move -1)) "Highlight the previous picker item.")
(define-command "picker-choose" (lambda () (picker-choose)) "Run the highlighted picker item.")
(define-command "picker-cancel" (lambda () (close-picker)) "Close the picker without choosing.")

(map-key "picker" "j" "picker-next")
(map-key "picker" "n" "picker-next")
(map-key "picker" "k" "picker-prev")
(map-key "picker" "p" "picker-prev")
(map-key "picker" "\r" "picker-choose")
(map-key "picker" "escape" "picker-cancel")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *pickers* (remove-key client *pickers*))))
