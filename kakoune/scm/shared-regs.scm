;; kmacs stock extension: the cross-session shared register bank.
;;
;; Pure scheme over general FFI primitives — per DESIGN §5, features like
;; this live in extensions, not core. Per-session registers stay isolated
;; (workspaces don't pollute each other); this bank is the explicit,
;; named, multi-value channel between sessions. It's files beside the
;; session sockets, so it needs no clipboard and headless agents can use
;; it too.

(define (kmacs--shared-reg-dir)
  (let ((dir (string-append (kak-session-dir) "/shared-regs")))
    (kak-mkdir dir)
    dir))

(define (kak-shared-reg-set name strings)
  "(kak-shared-reg-set name strings) store a list of strings in the shared register bank"
  (call-with-output-file (string-append (kmacs--shared-reg-dir) "/" name)
    (lambda (p) (write strings p)))
  #t)

(define (kak-shared-reg-get name)
  "(kak-shared-reg-get name) list of strings from the shared register bank, or ()"
  (catch #t
    (lambda ()
      (call-with-input-file (string-append (kmacs--shared-reg-dir) "/" name) read))
    (lambda ignored ())))

;; extensions declare signatures like core does: same contracts, same docs,
;; same MCP tool projection
(kak-defsig "kak-shared-reg-set" "store strings in the cross-session shared register bank" 'boolean #f
  '("name" string "shared register name")
  '("strings" list-of-string "values to store"))
(kak-defsig "kak-shared-reg-get" "read strings from the cross-session shared register bank" 'list-of-string #f
  '("name" string "shared register name"))

(for-each kmacs--wrap-contract! '("kak-shared-reg-set" "kak-shared-reg-get"))

;; human-facing bridge commands: kak registers <-> shared bank
(kak-define-command "kmacs-reg-push"
  (lambda (shared-name reg)
    (kak-shared-reg-set shared-name (kak-register reg))))

(kak-define-command "kmacs-reg-pull"
  (lambda (shared-name reg)
    (kak-set-register reg (kak-shared-reg-get shared-name))))
