;;; Workspace model (DESIGN §9.5): the editor knows the shape — a stable
;;; identity, an ordered set of roots, and opaque metadata — while the meaning
;;; of git, worktrees, and layout stays in providers. The one load-bearing
;;; invariant migrated here is longest-prefix root resolution that respects
;;; path boundaries: "/w/frontends" is not inside root "/w/frontend".

(define *workspace-id* "")
(define *workspace-roots* '())          ; newest first; insertion order on read
(define *workspace-meta* '())

(define (workspace-id) *workspace-id*)

(define (set-workspace-id id)
  (set! *workspace-id* (canonical-name id))
  *workspace-id*)

;; a root is compared without a trailing slash (except "/") so boundary tests
;; are uniform whether or not the caller included one
(define (normalize-root path)
  (let ((p (canonical-name path)))
    (if (and (> (string-length p) 1)
             (char=? (string-ref p (- (string-length p) 1)) #\/))
        (normalize-root (substring p 0 (- (string-length p) 1)))
        p)))

(define (workspace-roots) (reverse *workspace-roots*))

(define (add-workspace-root path)
  (let ((root (normalize-root path)))
    (unless (member root *workspace-roots*)
      (set! *workspace-roots* (cons root *workspace-roots*)))
    root))

(define (workspace-meta-set key value)
  (set! *workspace-meta* (put-entry (canonical-name key) value *workspace-meta*))
  value)

(define (workspace-meta-get key)
  (get-entry (canonical-name key) *workspace-meta*))

(define (workspace-meta-keys) (reverse (map car *workspace-meta*)))

;; a path is inside root only when it equals root or continues past a "/"
;; boundary — never when root is merely a string prefix of the next segment
(define (path-under-root? path root)
  (or (string=? path root)
      (and (> (string-length path) (string-length root))
           (string=? (substring path 0 (string-length root)) root)
           (char=? (string-ref path (string-length root)) #\/))))

(define (root-of path)
  (let ((target (normalize-root path)))
    (let loop ((roots (workspace-roots)) (best #f))
      (cond
        ((null? roots) best)
        ((and (path-under-root? target (car roots))
              (or (not best)
                  (> (string-length (car roots)) (string-length best))))
         (loop (cdr roots) (car roots)))
        (else (loop (cdr roots) best))))))

;;; Resolution provider chain (§9.5): resolution asks registered providers in
;;; priority order; the first to claim a path configures the workspace. The
;;; meaning of git, worktrees, and layout lives in providers, never in core.
;;; A claim is (provider-name id roots meta-alist); #f defers to the next.

(define *workspace-providers* '())      ; (priority . procedure), highest first

(define (register-workspace-provider priority procedure)
  (unless (procedure? procedure)
    (error 'wrong-type-arg "workspace provider must be a procedure"))
  (let loop ((entries *workspace-providers*) (before '()))
    (if (or (null? entries) (> priority (caar entries)))
        (set! *workspace-providers*
              (append (reverse before) (cons (cons priority procedure) entries)))
        (loop (cdr entries) (cons (car entries) before))))
  priority)

(define (path-basename path)
  (let ((p (normalize-root path)))
    (let loop ((i (- (string-length p) 1)))
      (cond ((< i 0) p)
            ((char=? (string-ref p i) #\/) (substring p (+ i 1)))
            (else (loop (- i 1)))))))

(define (path-parent path)
  (let ((p (normalize-root path)))
    (if (string=? p "/")
        #f
        (let loop ((i (- (string-length p) 1)))
          (cond ((< i 0) #f)
                ((char=? (string-ref p i) #\/)
                 (if (= i 0) "/" (substring p 0 i)))
                (else (loop (- i 1))))))))

;; apply the (id roots meta) part of a claim; explicit contributes nothing new
(define (apply-workspace-config id roots meta)
  (unless (string=? id "") (set-workspace-id id))
  (for-each add-workspace-root roots)
  (for-each (lambda (kv) (workspace-meta-set (car kv) (cdr kv))) meta))

(define (resolve-workspace path)
  (let loop ((providers *workspace-providers*))
    (if (null? providers)
        #f
        (let ((claim ((cdar providers) path)))
          (if claim
              (begin (apply-workspace-config (cadr claim) (caddr claim) (cadddr claim))
                     (car claim))
              (loop (cdr providers)))))))

;; explicit: an already-configured workspace is never re-resolved over
(define (explicit-workspace-provider path)
  (if (null? *workspace-roots*) #f (list "explicit" "" '() '())))

;; git: the nearest ancestor directory (inclusive) that contains a .git entry
(define (git-workspace-provider path)
  (let loop ((dir (normalize-root path)))
    (cond ((not dir) #f)
          ((file-exists? (string-append dir "/.git"))
           (list "git" (path-basename dir) (list dir) (list (cons "provider" "git"))))
          (else (loop (path-parent dir))))))

;; bare: the path itself is the single root
(define (bare-workspace-provider path)
  (list "bare" (path-basename path) (list (normalize-root path))
        (list (cons "provider" "bare"))))

(register-workspace-provider 90 explicit-workspace-provider)
(register-workspace-provider 50 git-workspace-provider)
(register-workspace-provider 10 bare-workspace-provider)
