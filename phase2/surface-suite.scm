;;; Every signed procedure, called with type-correct nonsense.
;;;
;;; The signature registry is the editor's whole public surface -- 267 entries
;;; spanning every module -- and it is also a machine-readable description of
;;; how to call each one. That makes a breadth sweep possible that no
;;; hand-written suite would ever cover: walk the registry, build arguments
;;; that satisfy the declared types, and call.
;;;
;;; The bar is deliberately low and deliberately absolute. A procedure handed
;;; an offset past the end of the buffer, an empty string where a name was
;;; wanted, or a negative count may do anything it likes EXCEPT take the
;;; process down or fail to come back. Agents reach this surface through
;;; `invoke-tool`, so "raises cleanly" is a fine answer and "segfault" is the
;;; session's other clients losing their unsaved work.
;;;
;;; What this cannot check is whether the answers are RIGHT -- that is what the
;;; property suite and the differentials are for. This checks that the surface
;;; is total.

(define surface-checks 0)
(define surface-problems '())

;; Procedures whose whole purpose is to end, block, or reach outside the
;; process. Excluded because calling them would test the harness rather than
;; the editor, and each is covered by a suite that can set up for it.
(define surface-skip
  '("core-stop" "core-spawn-job" "core-spawn-process" "core-capture"
    "core-job-kill" "core-job-write" "core-journal-recover"
    "core-workspace-announce" "core-workspace-reap" "core-buffer-save"
    "core-buffer-reload" "core-buffer-delete" "core-shared-register-configure"
    "save-buffer" "reload-buffer" "open-file" "merge-disk-buffer"
    ;; these four take a SHELL COMMAND, which the sweep would then run. Their
    ;; confinement is checked directly instead: `readonly` reaches none of
    ;; them, and spawn-job, spawn-process and core-capture are not in `editor`
    ;; either -- only the two pipes are, which is the point of a pipe.
    "pipe-selections" "pipe-to-selections" "spawn-job" "spawn-process"
    "lsp-start" "lsp-stop" "acp-start" "acp-stop" "acp-prompt"
    "start-tmux" "stop-tmux" "tmux-send" "grep-project" "find-file"
    "sidecar-note-configure" "investigation-save" "investigation-load"
    "workspace-configure" "shared-register-configure"))

;; Values that satisfy each declared type while being exactly the kind of thing
;; a caller gets wrong: empty, absent, out of range, negative, huge.
(define (surface-values type)
  (case type
    ((string) (list "" "x" "does-not-exist" "../../etc/passwd"
                    "\xc3;\xa9;" (make-string 200 #\z) "\n" "0"))
    ((integer) (list 0 1 -1 -99999 999999999))
    ((boolean) (list #t #f))
    ((list) (list '() '(1 2 3) '(("a" . 1)) '((0 1))))
    ((list-of-string) (list '() '("a") '("" "b")))
    (else (list "" 0 '() #f))))

;; One call per parameter position, varying that position and holding the rest
;; at a plain value -- the full cross product would be millions of calls and
;; would not find anything the diagonal misses.
(define (surface-plain type)
  (case type
    ((string) "x")
    ((integer) 1)
    ((boolean) #f)
    ((list) '())
    ((list-of-string) '())
    (else "x")))

(define (surface-call name arguments)
  (set! surface-checks (+ surface-checks 1))
  (catch #t
    (lambda () (apply (symbol->value (string->symbol name) (rootlet)) arguments)
               #t)
    (lambda failure #t)))       ; raising is a fine answer; not returning is not

(define (surface-sweep name)
  (let* ((entry (signature name))
         (parameters (cadddr entry)))
    (if (null? parameters)
        (surface-call name '())
        (let position ((index 0))
          (when (< index (length parameters))
            (let ((type (cadr (list-ref parameters index))))
              (for-each
                (lambda (value)
                  (surface-call
                    name
                    (let build ((k 0) (out '()))
                      (if (= k (length parameters))
                          (reverse out)
                          (build (+ k 1)
                                 (cons (if (= k index)
                                           value
                                           (surface-plain
                                             (cadr (list-ref parameters k))))
                                       out))))))
                (surface-values type)))
            (position (+ index 1)))))))

;; A buffer with content, a selection, and multibyte text, so the calls land on
;; something rather than on an empty scratch buffer where most of them are
;; trivially no-ops.
(core-buffer-create "surface" "alpha beta\ncaf\xc3;\xa9; \xe4;\xbd;\xa0;\xe5;\xa5;\xbd;\nthird line\n")
(core-buffer-switch "surface")
(set-selections (list (list 0 5)))

(for-each
  (lambda (name)
    (unless (member name surface-skip)
      (catch #t
        (lambda () (surface-sweep name))
        (lambda failure
          (set! surface-problems
                (cons (list name (car failure)) surface-problems))))
      ;; put the buffer back: a call that emptied it would make every later
      ;; call a no-op and the sweep would pass by doing nothing
      (catch #t
        (lambda ()
          (core-buffer-switch "surface")
          (when (< (core-buffer-length) 4)
            (core-apply-transaction
              "surface" (core-buffer-version)
              (list (list 0 (core-buffer-length)
                          "alpha beta\ncaf\xc3;\xa9; \xe4;\xbd;\xa0;\xe5;\xa5;\xbd;\nthird line\n"))))
          (set-selections (list (list 0 5)))
          (set-mode "normal"))
        (lambda failure #f))))
  (signature-names))

;; The confinement of the shell-bearing entries, which the sweep skips: a
;; profile that cannot edit must not be able to run a command, and this is the
;; same shape as the `unlet`-to-`system` escape that was open earlier.
(for-each
  (lambda (name)
    (set! surface-checks (+ surface-checks 1))
    (unless (eq? 'capability-denied
                 (catch #t
                   (lambda () (eval (list (string->symbol name) "echo escaped")
                                    (capability-environment "readonly")))
                   (lambda failure (car failure))))
      (set! surface-problems
            (cons (list name 'reachable-from-readonly) surface-problems))))
  '("pipe-selections" "pipe-to-selections" "spawn-job" "spawn-process"
    "core-capture"))

(format #t "~a calls across ~a signed procedures, ~a that escaped their catch~%"
        surface-checks
        (- (length (signature-names)) (length surface-skip))
        (length surface-problems))
(for-each (lambda (problem) (format #t "--- ~a: ~a~%" (car problem) (cadr problem)))
          surface-problems)
(format #t "~a~%" (if (null? surface-problems) "surface: ok" "surface: FAILED"))
