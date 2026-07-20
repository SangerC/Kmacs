;;; Agent roster (DESIGN §4.1): several agents and humans share one session,
;;; so each announces its own presence and any client can see who is working.
;;; Presence is self-reported string fields keyed by the request identity;
;;; edit activity is NOT self-reported — it is derived from authored
;;; transactions (activity.scm) and joined in here. Steering a client to
;;; another's location needs cross-client view control the native layer does
;;; not yet expose; it is a deliberate follow-on, not part of this policy.

(define *presence* '())                 ; client name -> alist of string fields

(define (requesting-client) (or (core-current-client) "batch"))

;; announce a field for the REQUESTING identity only; a client can shape its
;; own presence row and no other's, so this is safe even for readonly agents
(define (announce-presence key value)
  (unless (string? value)
    (error 'wrong-type-arg "presence value must be a string"))
  (let* ((client (requesting-client))
         (fields (or (get-entry client *presence*) '())))
    (set! *presence*
          (put-entry client (put-entry (canonical-name key) value fields) *presence*))
    (core-view-changed)
    value))

(define (presence name)
  (or (get-entry (canonical-name name) *presence*) '()))

(define (forget-presence)
  (let ((client (requesting-client)))
    (set! *presence* (remove-key client *presence*))
    (core-view-changed)
    client))

;; the roster joins every live client with its profile, derived edit activity,
;; and announced presence — one view of who is present and what they are doing
(define (roster)
  (map (lambda (activity)
         (let ((name (car activity)))
           (list name (cadr activity) (caddr activity) (cadddr activity)
                 (or (get-entry name *presence*) '()))))
       (client-activity)))

;; a disconnecting client's presence is dropped automatically (internal, so it
;; is never subject to the signed self-only rule)
(add-hook "client-disconnected"
          (lambda (name) (set! *presence* (remove-key name *presence*))))
