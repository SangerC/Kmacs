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
