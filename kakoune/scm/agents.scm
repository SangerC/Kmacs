;; kmacs stock extension: the agent roster (DESIGN §4.1 — agents as
;; first-class, addressable citizens of a session; §9.6 discovery pattern).
;;
;; Several agents (and humans) share one session. This roster lets each
;; agent announce its identity and status so a human — or another agent —
;; can SEE who is working and STEER to what they are looking at. It is
;; in-memory session state: one server, one s7 instance, one roster shared
;; by every client and every -p connection, so no files or IPC are needed
;; (unlike the cross-session workspace registry in §9.6).
;;
;; Pure scheme over existing primitives (kak-show-location, the picker), per
;; §5 — presence is a feature, not core. The bridge announces on behalf of a
;; confined agent (announcement is trusted infrastructure, not something the
;; sandboxed agent code needs granted).

(define kmacs--agents (make-hash-table))
(define kmacs--agent-order ())

;; s7 in this build has no `filter`; a tiny local one keeps the roster pure
(define (kmacs--filter pred lst)
  (cond ((null? lst) ())
        ((pred (car lst)) (cons (car lst) (kmacs--filter pred (cdr lst))))
        (else (kmacs--filter pred (cdr lst)))))

;; presence is an alist of (key . value) string pairs: "profile", "status",
;; "buffer", "line", and whatever else a harness wants to publish.
(define (kmacs--alist-set alist key value)
  (cons (cons key value)
        (let loop ((a alist))
          (cond ((null? a) ())
                ((equal? (caar a) key) (loop (cdr a)))
                (else (cons (car a) (loop (cdr a))))))))

(define (kak-agent-announce name info)
  "(kak-agent-announce name info) register/replace an agent's presence; info is an alist of string pairs"
  (unless (hash-table-ref kmacs--agents name)
    (set! kmacs--agent-order (append kmacs--agent-order (list name))))
  (hash-table-set! kmacs--agents name info)
  #t)

(define (kak-agent-set name key value)
  "(kak-agent-set name key value) update one presence field, preserving the rest"
  (kak-agent-announce name
    (kmacs--alist-set (or (hash-table-ref kmacs--agents name) ()) key value)))

(define (kak-agent-get name)
  "(kak-agent-get name) an agent's presence alist, or #f if unknown"
  (hash-table-ref kmacs--agents name))

(define (kak-agent-field name key)
  "(kak-agent-field name key) one presence field for an agent, or #f"
  (let ((info (hash-table-ref kmacs--agents name)))
    (and info (let ((p (assoc key info))) (and p (cdr p))))))

(define (kak-agents)
  "(kak-agents) list of (name . info) for every announced agent, in announce order"
  (map (lambda (n) (cons n (hash-table-ref kmacs--agents n)))
       (kmacs--filter (lambda (n) (hash-table-ref kmacs--agents n)) kmacs--agent-order)))

(define (kak-agent-forget name)
  "(kak-agent-forget name) drop an agent from the roster (e.g. on disconnect)"
  (hash-table-set! kmacs--agents name #f)
  (set! kmacs--agent-order (kmacs--filter (lambda (n) (not (equal? n name))) kmacs--agent-order))
  #t)

;; steering: make `client` display the location an agent announced (its
;; "buffer" and "line" fields). This is the human jumping TO an agent — the
;; inverse of an agent driving a human via kak-show-location.
(define (kak-agent-goto name client)
  "(kak-agent-goto name client) make client display the agent's announced buffer:line"
  (let ((buffer (kak-agent-field name "buffer"))
        (line (kak-agent-field name "line")))
    (if (and buffer line)
        (begin (kak-show-location client buffer (string->number line)) #t)
        #f)))

;; follow mode: when the agent is a genuine client, its location is not
;; announced by hand — it IS the client's live state. Called in the agent
;; client's own context, this publishes its current buffer and cursor line
;; into the roster (1-based), so kak-agent-goto mirrors the agent's real
;; viewport. A NormalIdle hook in the agent client can call this to make the
;; follow continuous; on demand is enough to drive it.
(define (kak-agent-sync name)
  "(kak-agent-sync name) publish the current context's buffer:cursor as the agent's roster location"
  (kak-agent-set name "buffer" (kak-buffer-name))
  (let ((ranges (kak-selection-ranges)))
    (when (pair? ranges)
      (kak-agent-set name "line" (number->string (+ 1 (caddr (car ranges)))))))
  #t)

;; continuous follow: keep the roster location live without polling. Called in
;; the agent client's own context, this installs a window-scoped NormalIdle
;; hook so the agent republishes its cursor whenever it goes idle — the
;; presence layer becomes real-time, and any human who then jumps (kak-agent-
;; goto / :kmacs-agents) lands on where the agent actually is.
(kak-define-command "kmacs-agent-sync-cmd"
  (lambda (name) (kak-agent-sync name)))

(define (kak-agent-autosync name)
  "(kak-agent-autosync name) auto-publish the current client's cursor to the roster on every idle"
  (kak-exec (string-append
             "hook -group kmacs-agent-sync window NormalIdle .* %{ kmacs-agent-sync-cmd " name " }"))
  (kak-agent-sync name) ; publish once immediately
  #t)

(kak-defsig "kak-agent-announce" "register or replace an agent's presence in the session roster" 'boolean #f
  '("name" string "agent identity")
  '("info" list "presence alist of (key . value) string pairs"))
(kak-defsig "kak-agent-set" "update a single presence field for an agent" 'boolean #f
  '("name" string "agent identity")
  '("key" string "field name (e.g. status, buffer, line)")
  '("value" string "field value"))
(kak-defsig "kak-agent-get" "an agent's presence alist, or #f" 'list #f
  '("name" string "agent identity"))
(kak-defsig "kak-agent-field" "one presence field for an agent, or #f" 'string #f
  '("name" string "agent identity")
  '("key" string "field name"))
(kak-defsig "kak-agents" "list of (name . info) for every announced agent" 'list #f)
(kak-defsig "kak-agent-forget" "drop an agent from the roster" 'boolean #f
  '("name" string "agent identity"))
(kak-defsig "kak-agent-goto" "make a client display the agent's announced location" 'boolean #f
  '("name" string "agent identity")
  '("client" string "client to steer"))
(kak-defsig "kak-agent-sync" "publish the current context's buffer:cursor as the agent's roster location" 'boolean #f
  '("name" string "agent identity"))
(kak-defsig "kak-agent-autosync" "auto-publish the current client's cursor to the roster on every idle (continuous follow)" 'boolean #f
  '("name" string "agent identity"))
(for-each kmacs--wrap-contract!
          '("kak-agent-announce" "kak-agent-set" "kak-agent-field"
            "kak-agent-forget" "kak-agent-goto" "kak-agent-sync" "kak-agent-autosync"))

;; blame-backed activity (DESIGN §8.4): the authored transaction log records
;; who edited what; kak-author-stats aggregates it per author. The roster reads
;; it so presence shows real work — how many edits an agent has committed and
;; how recently — rather than only self-reported status. Recency is last-seq
;; (the position of the author's newest transaction in the global log): a
;; clock-free "who edited most recently" ordering. An agent's roster name is its
;; author name, so the two line up.
(define (kak-agent-activity name)
  "(kak-agent-activity name) the agent's (tx-count delta-count last-seq) from the blame log, or #f if it has authored nothing"
  (let loop ((s (kak-author-stats)))
    (cond ((null? s) #f)
          ((equal? (caar s) name) (cdar s))
          (else (loop (cdr s))))))

(kak-defsig "kak-agent-activity" "the agent's (tx-count delta-count last-seq) from the blame log, or #f" 'list #f
  '("name" string "agent identity"))
(kmacs--wrap-contract! "kak-agent-activity")

;; the roster picker: view agents with status + blame activity, jump to the
;; selected one. The most recently active agent (highest last-seq) sorts first,
;; so the roster answers "who is working right now" at a glance.
(define (kmacs--agent-blame-label name)
  (let ((a (kak-agent-activity name)))
    (if a
        (string-append " " (number->string (car a)) " edits")
        "")))

(define (kmacs--agent-items client)
  (let ((entries (kak-agents)))
    (map (lambda (entry)
           (let* ((name (car entry))
                  (status (or (kak-agent-field name "status") "?"))
                  (profile (or (kak-agent-field name "profile") "trusted"))
                  (label (string-append name " [" status "] (" profile ")"
                                        (kmacs--agent-blame-label name))))
             (list label
                   (let ((n name) (c client)) (lambda () (kak-agent-goto n c))))))
         ;; most recently active first (by blame last-seq; unedited agents last)
         (kmacs--sort-by-recency entries))))

;; stable sort of roster entries by blame recency (last-seq), descending; agents
;; that have authored nothing keep announce order at the end. s7 here has no
;; stable sort helper, so this is a tiny insertion sort (rosters are small).
(define (kmacs--recency name)
  (let ((a (kak-agent-activity name))) (if a (caddr a) 0)))

(define (kmacs--sort-by-recency entries)
  ;; out stays fully ordered after each insertion, so no final reverse
  (let loop ((in entries) (out ()))
    (if (null? in)
        out
        (loop (cdr in) (kmacs--insert-by-recency (car in) out)))))

(define (kmacs--insert-by-recency e out)
  ;; out is already sorted descending; find e's slot (higher recency first)
  (let ((r (kmacs--recency (car e))))
    (let loop ((before ()) (after out))
      (if (or (null? after) (> r (kmacs--recency (caar after))))
          (append (reverse before) (list e) after)
          (loop (cons (car after) before) (cdr after))))))

(define (kak-agent-roster client)
  "(kak-agent-roster client) present the agent roster picker to client"
  (kak-picker client (kmacs--agent-items client)))

;; :kmacs-agents — open the roster for the current client
(kak-define-command "kmacs-agents"
  (lambda ()
    (kak-agent-roster (kak-current-client))))
