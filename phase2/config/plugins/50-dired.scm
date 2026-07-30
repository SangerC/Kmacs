;;; A directory editor, in the shape ibuffer and the git status buffer already
;;; use: render a listing into an ordinary buffer, put the client in its own
;;; mode, and map the CURSOR LINE back to the entry it names. Nothing here is a
;;; new mechanism -- it is that pattern pointed at a directory.
;;;
;;; Listings are per client, because two people (or an agent and a person) can
;;; be looking at different directories in the same session.

(define *dired-buffer* "*dired*")
(define *dired-directories* '())        ; client -> directory being shown
(define *dired-entries* '())            ; client -> (name . directory?) in order

(define (dired-owner) (or (core-current-client) "batch"))

(define (dired--join directory name)
  (cond ((string=? name "..") (dired--parent directory))
        ((string=? directory "/") (string-append "/" name))
        (else (string-append directory "/" name))))

(define (dired--parent directory)
  (let loop ((at (- (string-length directory) 1)))
    (cond ((<= at 0) "/")
          ((char=? (string-ref directory at) #\/) (substring directory 0 at))
          (else (loop (- at 1))))))

;; Directories first, then files, each alphabetical -- the order every file
;; manager uses, and the one that makes ".." reliably the first line.
(define (dired--entries directory)
  (let* ((names (catch #t (lambda () (directory->list directory))
                       (lambda failure '())))
         (visible (let loop ((rest names) (out '()))
                    (cond ((null? rest) out)
                          ((or (string=? (car rest) ".") (string=? (car rest) ".."))
                           (loop (cdr rest) out))
                          (else (loop (cdr rest) (cons (car rest) out))))))
         (sorted (sort! (append visible '()) string<?)))
    (let loop ((rest sorted) (directories '()) (files '()))
      (if (null? rest)
          (append (list (cons ".." #t))
                  (reverse directories) (reverse files))
          (let* ((name (car rest))
                 (full (dired--join directory name)))
            (if (catch #t (lambda () (directory? full)) (lambda failure #f))
                (loop (cdr rest) (cons (cons name #t) directories) files)
                (loop (cdr rest) directories (cons (cons name #f) files))))))))

(define (dired--render directory entries)
  (string-append
    directory "\n\n"
    (join (map (lambda (entry)
                 (if (cdr entry)
                     (string-append "  " (car entry) "/")
                     (string-append "  " (car entry))))
               entries)
          "\n")
    "\n"))

;; Two header lines, so the first entry is line 2 -- the same offset ibuffer
;; and the git status buffer use, kept identical so the shared line helpers
;; work without a special case.
(define *dired-header-lines* 2)

(define (dired-open-directory directory)
  (let ((entries (dired--entries directory)))
    (set! *dired-directories* (put-entry (dired-owner) directory *dired-directories*))
    (set! *dired-entries* (put-entry (dired-owner) entries *dired-entries*))
    (if (member *dired-buffer* (core-buffer-names))
        (begin (switch-buffer *dired-buffer*)
               (set-selections (list (list 0 (core-buffer-length))))
               (replace-selections (dired--render directory entries) "dired"))
        (begin (core-buffer-create *dired-buffer* (dired--render directory entries))
               (switch-buffer *dired-buffer*)))
    (let ((at (investigation-line-start *dired-header-lines*)))
      (set-selections (list (list at at))))
    (set-mode "dired")
    (length entries)))

(define (dired-directory)
  (or (get-entry (dired-owner) *dired-directories*) "."))

(define (dired-selected)
  (let* ((entries (or (get-entry (dired-owner) *dired-entries*) '()))
         (index (- (investigation-cursor-line) *dired-header-lines*)))
    (and (>= index 0) (< index (length entries)) (list-ref entries index))))

(define (dired-move delta)
  (let* ((entries (or (get-entry (dired-owner) *dired-entries*) '()))
         (index (- (investigation-cursor-line) *dired-header-lines*))
         (next (max 0 (min (max 0 (- (length entries) 1)) (+ index delta))))
         (at (investigation-line-start (+ next *dired-header-lines*))))
    (set-selections (list (list at at)))
    next))

;; Enter descends into a directory and opens a file. Opening leaves dired mode,
;; because the client is now looking at something else.
(define (dired-visit)
  (let ((entry (dired-selected)))
    (if (not entry)
        #f
        (let ((full (dired--join (dired-directory) (car entry))))
          (if (cdr entry)
              (dired-open-directory full)
              (begin (set-mode "normal") (open-file full)))))))

(define (dired-up) (dired-open-directory (dired--parent (dired-directory))))

(define (dired-refresh) (dired-open-directory (dired-directory)))

(define (dired-quit) (set-mode "normal") (switch-buffer "*scratch*"))

(define (dired) (dired-open-directory (or (car (workspace-roots)) ".")))

(define-command "dired" (lambda () (dired)) "Browse the workspace root.")
(define-command "dired-visit" (lambda () (dired-visit)) "Open the file or enter the directory.")
(define-command "dired-up" (lambda () (dired-up)) "Go to the parent directory.")
(define-command "dired-refresh" (lambda () (dired-refresh)) "Re-read the directory.")
(define-command "dired-quit" (lambda () (dired-quit)) "Leave the directory listing.")
(define-command "dired-next" (lambda () (dired-move 1)) "Move down the listing.")
(define-command "dired-prev" (lambda () (dired-move -1)) "Move up the listing.")

(map-key "extension-leader" "e" "dired")
(map-key "dired" "ret" "dired-visit")
(map-key "dired" "j" "dired-next")
(map-key "dired" "k" "dired-prev")
(map-key "dired" "down" "dired-next")
(map-key "dired" "up" "dired-prev")
(map-key "dired" "-" "dired-up")
(map-key "dired" "g" "dired-refresh")
(map-key "dired" "q" "dired-quit")
(map-key "dired" "escape" "dired-quit")

;; a departed client's listing is state nothing will ever close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *dired-directories* (remove-key client *dired-directories*))
    (set! *dired-entries* (remove-key client *dired-entries*))))
