;;; User configuration. An editor whose extension language is the editor is
;;; only extensible in practice if a user can customize it WITHOUT editing the
;;; shipped image, so the bootstrap loads a user init file last — after every
;;; stock module — and that file is ordinary trusted Scheme. It can therefore
;;; define commands, remap keys, set options, register language servers, or
;;; redefine anything the stock modules defined, because dispatch is late-bound.
;;;
;;; Resolution order, first hit wins:
;;;   $KMACS_INIT              explicit path; set but EMPTY disables loading,
;;;                            which is how the test suite stays hermetic
;;;   $XDG_CONFIG_HOME/kmacs/init.scm
;;;   $HOME/.config/kmacs/init.scm
;;;
;;; A `plugins/` directory beside the init file is loaded after it, every .scm
;;; in name order, so a plugin can rely on the init file's options and numeric
;;; prefixes order plugins against each other. `reload-config` re-reads both
;;; without restarting, which matters for a persistent server with clients
;;; attached to it.
;;;
;;; A broken init file or plugin must never stop the editor from starting: each
;;; load is error-contained and reports through the ordinary message surface,
;;; so the user gets a working editor plus a visible complaint rather than a
;;; dead one, and one bad plugin does not take the others with it.
;;;
;;; Extensions run with the FULL authority of the image, deliberately — the
;;; Emacs position. That sits beside a capability system that confines clients
;;; tightly, which is not an inconsistency: an agent arriving over a socket is
;;; not you, while a file in your own config directory is. Loading is still
;;; trusted host policy, so `load` and `getenv` stay denied to confined
;;; profiles and a readonly or editor agent cannot pull code in this way.

(define (config--getenv name)
  (let ((value (getenv name)))
    (and (string? value) (> (string-length value) 0) value)))

;; #f when configuration is explicitly disabled or no candidate exists
(define (user-config-path)
  (let ((explicit (getenv "KMACS_INIT")))
    (cond ((and (string? explicit) (string=? explicit "")) #f)  ; explicitly disabled
          ((string? explicit) explicit)
          (else
           (let ((base (or (config--getenv "XDG_CONFIG_HOME")
                           (let ((home (config--getenv "HOME")))
                             (and home (string-append home "/.config"))))))
             (and base (string-append base "/kmacs/init.scm")))))))

;; The directory beside the init file, every .scm in it loaded in name order
;; after the init file itself. That ordering is the whole mechanism: a plugin
;; can rely on the init file's options being set, and `10-` prefixes order
;; plugins against each other without inventing a dependency system.
(define (user-plugin-directory)
  (let ((path (user-config-path)))
    (and path
         (let ((cut (config--last-separator path)))
           (and cut (string-append (substring path 0 cut) "/plugins"))))))

(define (config--last-separator path)
  (let loop ((at (- (string-length path) 1)))
    (cond ((< at 0) #f)
          ((char=? (string-ref path at) #\/) at)
          (else (loop (- at 1))))))

(define (config--scheme-file? name)
  (let ((length (string-length name)))
    (and (> length 4) (string=? (substring name (- length 4)) ".scm"))))

;; Sorted so load order is the file order a user sees, not the order the
;; filesystem happens to return.
(define (user-plugin-files)
  (let ((directory (user-plugin-directory)))
    (if (not (and directory (file-exists? directory)))
        '()
        (let ((names (catch #t
                       (lambda () (directory->list directory))
                       (lambda failure '()))))
          (map (lambda (name) (string-append directory "/" name))
               (sort! (let loop ((rest names) (out '()))
                        (cond ((null? rest) out)
                              ((config--scheme-file? (car rest))
                               (loop (cdr rest) (cons (car rest) out)))
                              (else (loop (cdr rest) out))))
                      string<?))))))

;; One plugin's failure must not stop the others, and must not stop the editor.
(define (config--load-contained path label)
  (catch #t
    (lambda () (load path) path)
    (lambda failure
      (message (string-append label " error: " path))
      'error)))

;; Load the user init file if there is one. Returns the path loaded, #f when
;; there is nothing to load, or 'error when the file existed but raised.
(define (load-user-config)
  (let ((path (user-config-path)))
    (cond ((not path) #f)
          ((not (file-exists? path)) #f)
          (else (config--load-contained path "user config")))))

(define (load-user-plugins)
  (let loop ((rest (user-plugin-files)) (loaded '()))
    (if (null? rest)
        (reverse loaded)
        (let ((result (config--load-contained (car rest) "plugin")))
          (loop (cdr rest) (if (eq? result 'error) loaded (cons result loaded)))))))

;; --- reloading ---------------------------------------------------------------
;; Reloading has one hazard worth naming: `add-hook` APPENDS, so re-running a
;; config that adds hooks would double them every time, and a handler that ran
;; twice per save is a worse bug than needing a restart. The hook table as it
;; stood when the stock image finished loading is therefore snapshotted, and a
;; reload restores that snapshot before re-reading anything.
;;
;; What reload does NOT do is undo a definition. A command or binding the user
;; has since deleted from their file stays until the session restarts, because
;; nothing records that the config was what created it. Emacs behaves the same
;; way, and pretending otherwise would be worse than saying so.
(define *stock-hooks* '())

(define (remember-stock-hooks)
  (set! *stock-hooks* *hooks*)
  #t)

(define (reload-config)
  (set! *hooks* *stock-hooks*)
  (let* ((config (load-user-config))
         (plugins (load-user-plugins)))
    (message (string-append "reloaded: "
                            (if (string? config) config "no init file")
                            (if (null? plugins)
                                ""
                                (string-append " + " (number->string (length plugins))
                                               " plugin(s)"))))
    (list config plugins)))

(define-command "reload-config" (lambda () (reload-config))
  "Re-read the user init file and plugins.")
