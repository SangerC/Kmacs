;;; Generic completion menu. Completion producers supply labeled replacements;
;;; this module owns filtering, ranking, per-client UI state, navigation, and
;;; version-stamped application. LSP is only one future producer.

(define *completions* '())              ; client -> state

(define (completion-owner) (or (core-current-client) "batch"))

;; state = (buffer version start end items index query), item = (label text)
(define (normalize-completion-item item)
  (unless (and (list? item) (= (length item) 2)
               (string? (car item)) (string? (cadr item)))
    (error 'wrong-type-arg "completion item must be (label replacement)"))
  item)

(define (completion-prefix? query text)
  (and (<= (string-length query) (string-length text))
       (string=? query (substring text 0 (string-length query)))))

(define (completion-contains? query text)
  (let ((qn (string-length query)) (tn (string-length text)))
    (let loop ((i 0))
      (and (<= (+ i qn) tn)
           (or (string=? query (substring text i (+ i qn)))
               (loop (+ i 1)))))))

;; Stable two-tier ranking: prefix matches first, then other substring matches.
(define (completion-filter query items)
  (let loop ((rest (map normalize-completion-item items))
             (prefix '()) (contains '()))
    (if (null? rest)
        (append (reverse prefix) (reverse contains))
        (let ((item (car rest)))
          (cond ((completion-prefix? query (car item))
                 (loop (cdr rest) (cons item prefix) contains))
                ((completion-contains? query (car item))
                 (loop (cdr rest) prefix (cons item contains)))
                (else (loop (cdr rest) prefix contains)))))))

(define (open-completion items start end query)
  (open-completion-for (completion-owner) (core-buffer-name)
                       (core-buffer-version) items start end query
                       (core-buffer-length)))

;; Async producers capture identity and source context before their response
;; callback runs. `limit` is the byte length of that captured source snapshot.
(define (open-completion-for client buffer version items start end query limit)
  (let ((limit limit))
    (unless (and (integer? start) (integer? end) (<= 0 start end limit))
      (error 'invalid-range "invalid completion replacement range")))
  (let ((ranked (completion-filter query items)))
    (set! *completions*
          (put-entry client
                     (list buffer version start end ranked 0 query)
                     *completions*))
    (notify-view-owner client)
    (length ranked)))

(define (completion-state) (get-entry (completion-owner) *completions*))
(define (completion-open?) (if (completion-state) #t #f))
(define (completion-items)
  (let ((state (completion-state)))
    (if state (map car (list-ref state 4)) '())))
(define (completion-index)
  (let ((state (completion-state))) (if state (list-ref state 5) 0)))
(define (completion-query)
  (let ((state (completion-state))) (if state (list-ref state 6) "")))

(define (completion-move delta)
  (let ((state (completion-state)))
    (when state
      (let ((count (length (list-ref state 4))))
        (when (> count 0)
          (let ((next (modulo (+ (list-ref state 5) delta) count)))
            (set-car! (cdr (cddddr state)) next)
            (notify-view-owner (completion-owner)))))))
  (completion-index))

(define (close-completion)
  (set! *completions* (remove-key (completion-owner) *completions*))
  (notify-view-owner (completion-owner))
  #t)

(define (completion-choose)
  (let ((state (completion-state)))
    (if (not state) #f
        (let ((buffer (car state)) (version (cadr state))
              (start (caddr state)) (end (cadddr state))
              (items (list-ref state 4)) (index (list-ref state 5)))
          (cond ((or (not (string=? buffer (core-buffer-name)))
                     (not (= version (core-buffer-version))))
                 (close-completion)
                 (message "completion result is stale")
                 #f)
                ((or (null? items) (< index 0) (>= index (length items)))
                 (close-completion) #f)
                (else
                 (let ((replacement (cadr (list-ref items index))))
                   (close-completion)
                   (replace-selection start end replacement "completion")
                   replacement)))))))

(define-command "completion-next" (lambda () (completion-move 1))
  "Highlight the next completion candidate.")
(define-command "completion-prev" (lambda () (completion-move -1))
  "Highlight the previous completion candidate.")
(define-command "completion-choose" completion-choose
  "Apply the highlighted completion if its source version is current.")
(define-command "indent-or-complete"
  (lambda () (if (completion-open?) (completion-choose) (insert-indent)))
  "Choose the highlighted completion, or indent when no menu is open.")

;; Tab only ever meant "take this completion", so there was no way to type
;; indentation at all. It now does that only when a menu is actually open.
(map-key "insert" "tab" "indent-or-complete")
(map-key "insert" "\x0e" "completion-next")
(map-key "insert" "\x10" "completion-prev")

(add-hook "client-disconnected"
  (lambda (client)
    (set! *completions* (remove-key client *completions*))))
