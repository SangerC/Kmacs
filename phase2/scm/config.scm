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
;;; A broken init file must never stop the editor from starting: the load is
;;; error-contained and reports through the ordinary message surface, so the
;;; user gets a working editor plus a visible complaint rather than a dead one.
;;; Loading is trusted host policy — `load` and `getenv` are denied to confined
;;; profiles, so a readonly or editor agent cannot pull code in this way.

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

;; Load the user init file if there is one. Returns the path loaded, #f when
;; there is nothing to load, or 'error when the file existed but raised.
(define (load-user-config)
  (let ((path (user-config-path)))
    (cond ((not path) #f)
          ((not (file-exists? path)) #f)
          (else
           (catch #t
             (lambda () (load path) path)
             (lambda failure
               (message (string-append "user config error: " path))
               'error))))))
