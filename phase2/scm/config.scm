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
;;; A `plugins/` directory beside the init file is loaded after it, in name
;;; order, so a plugin can rely on the init file's options and numeric prefixes
;;; order plugins against each other. `reload-config` re-reads both without
;;; restarting, which matters for a persistent server with clients attached.
;;;
;;; A plugin is EITHER a `.scm` file or a DIRECTORY containing `init.scm`. The
;;; second form is what makes a plugin from somewhere else work without a
;;; package manager: clone it into `plugins/` and it loads, whole, with its own
;;; files beside it. Both forms sort together by name, so `30-foo.scm` and
;;; `30-foo/` order identically and moving between them changes nothing.
;;;
;;; During a load, `*plugin-directory*` is the directory of the file being
;;; loaded and `load-beside` resolves against it. Without that a plugin cannot
;;; be more than one file: plain `load` resolves against the editor's working
;;; directory, which is wherever the user happened to start it, so a plugin
;;; loading its own helper found it only by accident. This is the same trick
;;; the image already plays on itself with `*kmacs-runtime*` and `kmacs-load`.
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

;; A name in the plugins directory is a plugin if it is a .scm file, or a
;; directory with an init.scm in it. Anything else -- a README, a queries/
;; directory, an editor's backup file -- is skipped rather than guessed at.
(define (config--plugin-entry directory name)
  (let ((path (string-append directory "/" name)))
    (cond ((config--scheme-file? name) path)
          ((and (directory? path) (file-exists? (string-append path "/init.scm")))
           (string-append path "/init.scm"))
          (else #f))))

;; Sorted by the NAME as it appears in the directory rather than by the path
;; loaded, so that `30-foo.scm` and `30-foo/init.scm` sort where the user sees
;; them and converting one form to the other does not silently reorder loading.
(define (user-plugin-files)
  (let ((directory (user-plugin-directory)))
    (if (not (and directory (file-exists? directory)))
        '()
        (let* ((names (catch #t
                        (lambda () (directory->list directory))
                        (lambda failure '())))
               (sorted (sort! (let loop ((rest names) (out '()))
                                (cond ((null? rest) out)
                                      ((or (string=? (car rest) ".")
                                           (string=? (car rest) ".."))
                                       (loop (cdr rest) out))
                                      (else (loop (cdr rest) (cons (car rest) out)))))
                              string<?)))
          (let loop ((rest sorted) (out '()))
            (if (null? rest)
                (reverse out)
                (let ((path (config--plugin-entry directory (car rest))))
                  (loop (cdr rest) (if path (cons path out) out)))))))))

;; --- where a file being loaded is -------------------------------------------
;; Bound only for the duration of a load, and unwound even when the load raises
;; -- a plugin that fails half way must not leave the next one resolving
;; `load-beside` against its directory.

(define *plugin-directory* #f)
(define *loading-files* '())            ; innermost last, for the cycle check

(define (plugin-directory) *plugin-directory*)

;; A file that loads itself, directly or around a ring, never finishes: `load`
;; has no idea it has seen the file before. The editor then HANGS AT STARTUP
;; with nothing printed, which is the worst shape a failure can take -- the
;; editor never comes up, so there is nowhere for a message to appear and
;; nothing to read.
;;
;; Two guards, because they catch different things. The exact-path one gives
;; the message a plugin author actually needs; the depth one catches a ring
;; spelled with `..` that the path comparison would miss, and any accidental
;; recursion that is not a ring at all. Neither is a plausible legitimate
;; shape: a plugin nested thirty-two loads deep has a different problem.
(define *maximum-load-depth* 32)

(define (config--check-load-cycle path)
  (when (member path *loading-files*)
    (error 'load-cycle (string-append "already loading: " path)))
  (when (>= (length *loading-files*) *maximum-load-depth*)
    (error 'load-cycle (string-append "loads nested too deeply at: " path))))

(define (config--directory-of path)
  (let ((cut (config--last-separator path)))
    (if cut (substring path 0 cut) ".")))

;; Load a file beside the one currently loading. This is the only way a plugin
;; can be more than one file: `load` alone resolves against the editor's working
;; directory, which has nothing to do with where the plugin lives.
(define (load-beside name)
  (unless (string? name)
    (error 'wrong-type-arg "load-beside needs a path"))
  (unless *plugin-directory*
    (error 'not-loading "load-beside is only meaningful while a file is loading"))
  (let ((path (string-append *plugin-directory* "/" name)))
    (config--check-load-cycle path)
    (config--with-loading path (lambda () (load path)))
    path))

;; The bookkeeping both entry points share: while `path` is loading it is the
;; directory `load-beside` resolves against and a member of the in-flight set,
;; and both are unwound even when the load raises -- a plugin that failed half
;; way must not leave the next one resolving against its directory, nor leave
;; its own path looking permanently in flight.
;; Saved and restored by hand rather than with `dynamic-wind`, which does not
;; survive this particular nesting: a `dynamic-wind` inside a file being
;; `load`ed left the OUTER one's after-thunk unrun, so a plugin that called
;; `load-beside` leaked its directory to whatever loaded next. Explicit
;; save/catch/restore has no such subtlety, and the failure is re-raised with
;; its own type and detail so the caller sees what actually went wrong.
(define (config--with-loading path thunk)
  (let ((previous-directory *plugin-directory*)
        (previous-files *loading-files*))
    (set! *plugin-directory* (config--directory-of path))
    (set! *loading-files* (append *loading-files* (list path)))
    (let ((outcome (catch #t
                     (lambda () (cons 'value (thunk)))
                     (lambda failure (cons 'raised failure)))))
      (set! *plugin-directory* previous-directory)
      (set! *loading-files* previous-files)
      (if (eq? (car outcome) 'value)
          (cdr outcome)
          (apply error (cdr outcome))))))

;; One plugin's failure must not stop the others, and must not stop the editor.
(define (config--load-contained path label)
  (catch #t
    (lambda () (config--with-loading path (lambda () (load path))) path)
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
