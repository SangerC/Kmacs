;;; Cross-session shared register bank. Native code owns only the narrow,
;;; owner-only atomic byte store; Scheme owns names, JSON representation,
;;; multi-value validation, and the bridge to ordinary session registers.

(define (shared-register-configure directory)
  (core-shared-register-configure directory))

(define (shared-register-set name values)
  (unless (and (list? values) (all? string? values))
    (error 'wrong-type-arg "shared register value must be a string list"))
  (core-shared-register-write (canonical-name name)
                              (json-serialize (list->vector values)))
  values)

(define (shared-register-get name)
  (let ((payload (core-shared-register-read (canonical-name name))))
    (if (not payload) '()
        (let ((value (json-parse payload)))
          (unless (and (vector? value) (all? string? (vector->list value)))
            (error 'invalid-register "shared register payload is not a string array"))
          (vector->list value)))))

(define (shared-register-push shared-name register-name)
  (shared-register-set shared-name (register register-name)))

(define (shared-register-pull shared-name register-name)
  (set-register register-name (shared-register-get shared-name)))

(define-command "shared-register-push" shared-register-push
  "Copy a session register into the configured cross-session bank.")
(define-command "shared-register-pull" shared-register-pull
  "Copy a cross-session register into this session.")
