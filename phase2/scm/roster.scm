;;; Agent roster (DESIGN §4.1): several agents and humans share one session,
;;; so each announces its own presence and any client can see who is working.
;;; Presence is self-reported string fields keyed by the request identity;
;;; edit activity is NOT self-reported — it is derived from authored
;;; transactions (activity.scm) and joined in here. Steering (below) makes a
;;; human jump to where an agent is working: the agent publishes its buffer and
;;; cursor as presence, and an editor moves a client's view there through the
;;; native core-steer-client primitive.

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

;; publish the REQUESTING client's current buffer and cursor offset as its own
;; presence, so a follower can later jump to it. Self-only, like every other
;; announcement, so a readonly agent can still make itself followable.
(define (announce-location)
  (announce-presence "buffer" (core-buffer-name))
  (announce-presence "offset" (number->string (car (car (selection-ranges)))))
  (core-buffer-name))

;; steer `client` to where `name` announced it is working: point its view at the
;; announced buffer and seed the announced cursor. Returns the destination buffer
;; name, or #f when `name` published no location or `client` is not connected.
;; This moves someone else's view, so it is edit authority, not a self action.
(define (steer-to name client)
  (let* ((fields (presence name))
         (buffer (get-entry "buffer" fields))
         (offset (get-entry "offset" fields)))
    (if buffer
        (begin
          (when offset
            (let ((byte (string->number offset)))
              (when byte
                (set-client-selection client buffer (list (list byte byte))))))
          (core-steer-client client buffer))
        #f)))

;; a disconnecting client's presence is dropped automatically (internal, so it
;; is never subject to the signed self-only rule)
(add-hook "client-disconnected"
          (lambda (name) (set! *presence* (remove-key name *presence*))))
