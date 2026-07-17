;; kmacs stock extension: menu pickers.
;;
;; A picker maps human-readable labels to scheme thunks and presents them
;; via kakoune's `menu` command. The label->action binding lives in scheme;
;; kak's menu just reports which index was chosen back through a dispatcher
;; command. Pure scheme over kak-exec — a building block for the workspace
;; switcher, git UIs, and anything else menu-shaped (the §5 picker story,
;; in-editor variant; external fzf/rofi pickers are a separate provider).

(define kmacs--picker-table (make-hash-table))
(define kmacs--picker-counter 0)

;; kakoune single-quoted quoting is defined in shared bootstrap? define local
(define (kmacs--picker-quote s)
  (let loop ((i 0) (acc "'"))
    (if (= i (length s))
        (string-append acc "'")
        (loop (+ i 1)
              (string-append acc (if (char=? (s i) #\') "''" (string (s i))))))))

(define (kak-picker client items)
  "(kak-picker client items) show a menu for client; items = list of (label thunk)"
  (set! kmacs--picker-counter (+ kmacs--picker-counter 1))
  (let ((id kmacs--picker-counter)
        (thunks (make-vector (length items))))
    (let build ((its items) (i 0) (menu ""))
      (if (null? its)
          (begin
            (hash-table-set! kmacs--picker-table id thunks)
            (kak-exec (string-append
                       (if (equal? client "") "" (string-append "evaluate-commands -client " client " "))
                       "%{ menu " menu " }")))
          (begin
            (vector-set! thunks i (cadr (car its)))
            (build (cdr its) (+ i 1)
                   (string-append menu
                                  (kmacs--picker-quote (car (car its))) " "
                                  (kmacs--picker-quote (string-append "kmacs-picker-run "
                                                                      (number->string id) " "
                                                                      (number->string i)))
                                  " ")))))
    id))

;; internal dispatcher: run the chosen thunk
(kak-define-command "kmacs-picker-run"
  (lambda (id-str index-str)
    (let* ((id (string->number id-str))
           (index (string->number index-str))
           (thunks (hash-table-ref kmacs--picker-table id)))
      (when (and thunks (< index (length thunks)))
        ((vector-ref thunks index))))))

;; test/introspection helper: run item N of the most recent picker directly,
;; without going through the menu UI (which needs a terminal)
(define (kmacs--picker-invoke id index)
  (let ((thunks (hash-table-ref kmacs--picker-table id)))
    (when (and thunks (< index (length thunks)))
      ((vector-ref thunks index)))))
