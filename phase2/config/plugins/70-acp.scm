;;; ACP — an agent client, which is the LSP client wearing different clothes.
;;;
;;; The Agent Client Protocol is JSON-RPC 2.0 over a subprocess's stdio, like
;;; LSP, differing in three ways that matter here: messages are NEWLINE
;;; delimited rather than Content-Length framed, the agent asks the editor for
;;; things (read this file, write this file, may I run this) rather than only
;;; answering, and the interesting traffic is streamed notifications rather
;;; than request/response pairs.
;;;
;;; None of that needs the core. `core-spawn-process` already gives a
;;; long-lived child with a writable stdin whose output arrives on the
;;; `job-output` hook; framing is a line split; JSON is `json.scm`; the
;;; conversation is an ordinary buffer. The protocol is policy, and policy is
;;; Scheme — the same conclusion `lsp.scm` reached, reached again by a plugin
;;; this time, which is the part worth noticing.
;;;
;;; TWO DECISIONS give this its shape.
;;;
;;; Reads are served from BUFFERS, not from disk. An agent asking for a file
;;; gets what you are looking at, including edits you have not saved. That is
;;; the whole reason to run an agent inside an editor rather than beside it in
;;; a terminal; serving the file from disk would make this a worse CLI.
;;;
;;; Writes become PROPOSALS, never writes. `fs/write_text_file` does not touch
;;; the file and does not touch the buffer's text: it opens the file, computes
;;; the changed span, and creates a proposal branch — inert ghost text you
;;; accept with `space a a` or reject with `space a r`. An agent cannot change
;;; your buffer, only ask to. The machinery for that already existed and had no
;;; user of it; this is what it was built for.
;;;
;;; Confinement is unaffected by any of this. `capability-environment` sweeps
;;; the rootlet at the moment it is called, so the procedures defined here are
;;; denied to confined profiles exactly like the stock ones — a plugin cannot
;;; widen an agent's authority by existing.

;; What an extension can attach to. `agent-needs-input` is the one worth having
;; by name: it fires the moment a human becomes the bottleneck, which is exactly
;; when something outside the editor -- a desktop notification, a phone, a light
;; on a shelf -- should say so. The editor does not grow a notification
;; subsystem for that; `notify-send` already exists and this is where you reach
;; it from.
(define-hook "agent-needs-input"
  "An agent is waiting on a human. Receives the agent name, the request kind, and its title.")
(define-hook "agent-turn-ended"
  "An agent finished a turn. Receives the agent name and the stop reason.")
(define-hook "agent-message"
  "An agent produced visible output. Receives the agent name and the text.")

(define *acp-agents* '())               ; name -> command
(define *acp-connections* '())          ; job id -> state alist
(define *acp-current* '())              ; client -> job id
(define *acp-lines* '())                ; job id -> (handler . pending bytes)
(define *acp-proposal-sequence* 0)

(define (acp-owner) (or (core-current-client) "batch"))

(define-option "acp-show-thoughts" #f boolean?)

;; --- transport: newline-delimited JSON over a long-lived child ---------------
;; `core-spawn-process` directly rather than `spawn-process`, so the raw bytes
;; are not ALSO accumulated in *jobs*: an agent session runs for an hour and
;; would grow an unbounded string there. lsp-frame.scm avoids the same trap.

(define (acp--deliver handler payload)
  (catch #t
    (lambda () (handler payload))
    (lambda failure (message "acp handler error") 'acp-handler-error)))

(define (acp--dispatch-lines id chunk done status)
  (let ((state (get-entry id *acp-lines*)))
    (when state
      (let ((handler (car state)))
        (let loop ((buffer (string-append (cdr state) chunk)))
          (let ((cut (string-position "\n" buffer)))
            (cond (cut (acp--deliver handler (substring buffer 0 cut))
                       (loop (substring buffer (+ cut 1))))
                  (done
                   (set! *acp-lines* (remove-key id *acp-lines*))
                   (unless (string=? buffer "") (acp--deliver handler buffer))
                   (acp--deliver handler 'closed))
                  (else
                   (set! *acp-lines*
                         (put-entry id (cons handler buffer) *acp-lines*))))))))))

(add-hook "job-output" acp--dispatch-lines)

;; The handler needs the id the spawn is about to return, so it reads it out of
;; a cell filled in immediately afterwards. Nothing can arrive in between —
;; output is delivered from the event loop, not from inside the spawn.
(define (acp--spawn command)
  (let ((slot (list #f)))
    (let ((id (core-spawn-process command)))
      (set! *acp-lines*
            (put-entry id (cons (lambda (payload) (acp--receive (car slot) payload)) "")
                       *acp-lines*))
      (set-car! slot id)
      id)))

(define (acp--send id message)
  (core-job-write id (string-append (json-serialize message) "\n")))

(define (acp--notify id method params)
  (acp--send id (list (cons "jsonrpc" "2.0") (cons "method" method)
                      (cons "params" params))))

(define (acp--request id method params k)
  (let ((rid (or (acp-get id "next-id") 1)))
    (acp-put id "next-id" (+ rid 1))
    (acp-put id "pending" (put-entry rid k (or (acp-get id "pending") '())))
    (acp--send id (list (cons "jsonrpc" "2.0") (cons "id" rid)
                        (cons "method" method) (cons "params" params)))
    rid))

(define (acp--respond id rid result)
  (acp--send id (list (cons "jsonrpc" "2.0") (cons "id" rid) (cons "result" result))))

(define (acp--respond-error id rid code text)
  (acp--send id (list (cons "jsonrpc" "2.0") (cons "id" rid)
                      (cons "error" (list (cons "code" code) (cons "message" text))))))

;; --- per-connection state ----------------------------------------------------

(define (acp-connection id) (get-entry id *acp-connections*))

(define (acp-get id key)
  (let ((state (acp-connection id))) (and state (get-entry key state))))

(define (acp-put id key value)
  (let ((state (acp-connection id)))
    (when state
      (set! *acp-connections*
            (put-entry id (put-entry key value state) *acp-connections*)))))

;; A client that has not started an agent still gets to talk to the one that is
;; running. Without the fallback a session survives its starter's disconnect —
;; the process is still there, the transcript is still there — and becomes
;; unreachable, which is the most annoying possible way to lose an agent. It
;; also makes a second viewer on the same session useful rather than inert.
(define (acp-connection-id)
  (let ((id (get-entry (acp-owner) *acp-current*)))
    (cond ((and id (acp-connection id)) id)
          ((pair? *acp-connections*) (caar *acp-connections*))  ; newest
          (else #f))))

(define (acp-connections) (map car *acp-connections*))

;; --- the transcript buffer ---------------------------------------------------
;; An ordinary buffer written through an ordinary transaction, so the
;; conversation participates in history, the change stream, and viewer updates
;; like any other text — and can be searched, yanked from, and saved.

(define (acp--append id text)
  (let ((buffer (acp-get id "buffer")))
    (when (and buffer (member buffer (core-buffer-names)))
      (let ((previous (core-buffer-name)))
        (core-buffer-switch buffer)
        (let ((end (core-buffer-length)))
          (catch #t
            (lambda ()
              (core-apply-transaction "acp" (core-buffer-version)
                                      (list (list end end text))))
            (lambda failure #f)))
        (core-buffer-switch previous)
        (notify-all-views)))
    text))

;; --- incoming dispatch -------------------------------------------------------

(define (acp--receive id payload)
  (cond ((eq? payload 'closed) (acp--closed id))
        ((not (acp-connection id)) #f)
        (else
         (let ((message (catch #t (lambda () (json-parse payload))
                          (lambda failure #f))))
           (when (pair? message) (acp--on-message id message))))))

(define (acp--closed id)
  (when (acp-connection id)
    (acp--append id "\n* agent exited\n")
    (set! *acp-connections* (remove-key id *acp-connections*))
    (let loop ((rest *acp-current*))
      (unless (null? rest)
        (when (equal? (cdar rest) id)
          (set! *acp-current* (remove-key (caar rest) *acp-current*)))
        (loop (cdr rest))))
    (notify-all-views)))

(define (acp--on-message id message)
  (let ((rid (jget message "id")) (method (jget message "method")))
    (cond ((and rid (not method))       ; a response to something we asked
           (let* ((pending (or (acp-get id "pending") '()))
                  (k (get-entry rid pending)))
             (when k
               (acp-put id "pending" (remove-key rid pending))
               (if (assoc "error" message)
                   (acp--append id (string-append "\n* agent error: "
                                                  (or (jref message "error" "message")
                                                      "unknown")
                                                  "\n"))
                   (k (jget message "result"))))))
          ((and rid method) (acp--serve id rid method (jget message "params")))
          (method (acp--serve-notification id method (jget message "params")))
          (else #f))))

;; --- notifications: the streamed conversation --------------------------------

(define (acp--content-text content)
  (cond ((not content) "")
        ((string? content) content)
        ((vector? content)
         (apply string-append (map acp--content-text (vector->list content))))
        ((pair? content) (or (jget content "text") ""))
        (else "")))

(define (acp--serve-notification id method params)
  (if (equal? method "session/update")
      (let* ((update (jget params "update"))
             (kind (jget update "sessionUpdate")))
        (cond ((equal? kind "agent_message_chunk")
               (let ((text (acp--content-text (jget update "content"))))
                 (run-hook "agent-message" (acp-get id "agent") text)
                 (acp--append id text)))
              ((equal? kind "agent_thought_chunk")
               (if (option "acp-show-thoughts")
                   (acp--append id (acp--content-text (jget update "content")))
                   #f))
              ((equal? kind "tool_call")
               (acp--append id (string-append "\n  · " (or (jget update "title")
                                                           (or (jget update "kind") "tool"))
                                              "\n")))
              ((equal? kind "tool_call_update")
               (if (equal? (jget update "status") "failed")
                   (acp--append id "  · failed\n")
                   #f))
              ((equal? kind "plan") (acp--append id "\n  · plan updated\n"))
              (else #f)))
      #f))

;; --- requests: what the agent asks the editor for ----------------------------

(define (acp--serve id rid method params)
  (cond ((equal? method "fs/read_text_file") (acp--serve-read id rid params))
        ((equal? method "fs/write_text_file") (acp--serve-write id rid params))
        ((equal? method "session/request_permission")
         (acp--serve-permission id rid params))
        (else (acp--respond-error id rid -32601
                                  (string-append "unsupported method: " method)))))

;; The buffer holding a path, or #f. Reads and writes both go through this, so
;; both see the same text: what you are looking at, not what is on disk.
(define (acp--buffer-for path)
  (let ((previous (core-buffer-name)))
    (let loop ((rest (core-buffer-names)) (found #f))
      (if (or found (null? rest))
          (begin (core-buffer-switch previous) found)
          (begin
            (core-buffer-switch (car rest))
            (loop (cdr rest)
                  (and (equal? (core-buffer-path) path) (car rest))))))))

(define (acp--text-of buffer)
  (let ((previous (core-buffer-name)))
    (core-buffer-switch buffer)
    (let ((text (core-buffer-text)))
      (core-buffer-switch previous)
      text)))

;; Opening is how a file is read at all — the core has no read primitive
;; separate from a buffer, and it should not: a file the agent has looked at
;; becoming a buffer you can look at too is the behaviour you want.
(define (acp--ensure-open path)
  (or (acp--buffer-for path)
      (catch #t
        (lambda ()
          (let ((previous (core-buffer-name)))
            (let ((name (open-file path)))
              (switch-buffer previous)
              name)))
        (lambda failure #f))))

(define (acp--serve-read id rid params)
  (let* ((path (jget params "path"))
         (buffer (and (string? path) (acp--ensure-open path))))
    (if (not buffer)
        (acp--respond-error id rid -32602 "cannot read that path")
        (acp--respond id rid (list (cons "content" (acp--text-of buffer)))))))

;; --- writes become proposals -------------------------------------------------
;; A whole-file replacement is reduced to ONE edit spanning the changed middle,
;; by trimming the common prefix and suffix. That is coarse next to a real diff
;; — a change at the top and the bottom of a file produces one span covering
;; everything between — but it is CORRECT, which a line differ guessing at
;; alignment is not, and the ghost text shows exactly what would replace what.

(define (acp--continuation? byte) (and (>= byte 128) (< byte 192)))

;; Both boundaries are pulled back onto a character boundary: cutting a
;; multibyte character in half would produce an edit that renders as mojibake
;; and, worse, one whose acceptance corrupts the file.
(define (acp--common-prefix old new)
  (let ((limit (min (string-length old) (string-length new))))
    (let loop ((at 0))
      (if (and (< at limit) (char=? (string-ref old at) (string-ref new at)))
          (loop (+ at 1))
          (let back ((cut at))
            (if (and (> cut 0) (< cut (string-length old))
                     (acp--continuation? (char->integer (string-ref old cut))))
                (back (- cut 1))
                cut))))))

(define (acp--common-suffix old new skip)
  (let ((old-size (string-length old)) (new-size (string-length new)))
    (let loop ((count 0))
      (if (and (< count (- old-size skip)) (< count (- new-size skip))
               (char=? (string-ref old (- old-size count 1))
                       (string-ref new (- new-size count 1))))
          (loop (+ count 1))
          (let back ((n count))
            (if (and (> n 0)
                     (acp--continuation? (char->integer (string-ref old (- old-size n)))))
                (back (- n 1))
                n))))))

;; #f when the texts are identical — an agent rewriting a file it did not
;; change must not leave an empty proposal for you to dismiss.
(define (acp-replacement-edit old new)
  (if (string=? old new)
      #f
      (let* ((prefix (acp--common-prefix old new))
             (suffix (acp--common-suffix old new prefix)))
        (list prefix (- (string-length old) suffix)
              (substring new prefix (- (string-length new) suffix))))))

(define (acp--proposal-name path)
  (set! *acp-proposal-sequence* (+ *acp-proposal-sequence* 1))
  (string-append "acp:" (number->string *acp-proposal-sequence*) ":" path))

(define (acp-propose-write path content)
  (let ((buffer (acp--ensure-open path)))
    (if (not buffer)
        #f
        (let ((edit (acp-replacement-edit (acp--text-of buffer) content)))
          (if (not edit)
              'unchanged
              (let ((previous (core-buffer-name))
                    (name (acp--proposal-name path)))
                (switch-buffer buffer)
                (let ((outcome (catch #t
                                 (lambda () (propose-edits name "acp" (list edit)))
                                 (lambda failure #f))))
                  (switch-buffer previous)
                  outcome)))))))

(define (acp--serve-write id rid params)
  (let* ((path (jget params "path"))
         (content (jget params "content"))
         (result (and (string? path) (string? content)
                      (acp-propose-write path content))))
    (cond ((not result) (acp--respond-error id rid -32602 "cannot write that path"))
          ((eq? result 'unchanged)
           (acp--respond id rid '()))
          (else
           (acp--append id (string-append "\n  · proposed a change to " path
                                          " — space a a to accept\n"))
           (acp--respond id rid '())))))

;; --- permission --------------------------------------------------------------
;; ACP's `session/request_permission` IS the integration point: under this
;; protocol the agent does not own the decision, it hands it to the client. So
;; there is one permission system here, not two -- this routes straight into
;; `scm/permissions.scm`, and `permission-mode`, the remembered rules and the
;; prompt are the same ones a pipe or anything else goes through.
;;
;; It is also the case the broker is BEST at. A socket EVAL cannot wait for an
;; answer, because its reply is owed on the one event loop the human needs in
;; order to answer, which is why that path retries. ACP is asynchronous: the
;; JSON-RPC request simply goes unanswered until a human decides. The
;; continuation this passes is that deferral.
;;
;; PIGGYBACKING THE AGENT'S CLASSIFIER. `toolCall.kind` -- read, edit, execute,
;; fetch, delete, move, search -- is the agent's own classification of what it
;; is about to do, and it is exactly the grain "always" wants. Keying a rule on
;; the title instead would make "always" nearly useless, since every call's
;; title differs; keying on the kind gives "allow every read" as one keystroke.
;; Rebuilding that classification from the title would be inventing a worse
;; copy of something the asker already told us.

(define (acp--option-list params)
  (let ((options (jget params "options")))
    (if (vector? options) (vector->list options) '())))

(define (acp--option-of-kind options kinds)
  (let loop ((rest options))
    (cond ((null? rest) #f)
          ((member (jget (car rest) "kind") kinds) (car rest))
          (else (loop (cdr rest))))))

(define (acp--answer-permission id rid option)
  (acp--respond id rid
    (list (cons "outcome"
                (if option
                    (list (cons "outcome" "selected")
                          (cons "optionId" (jget option "optionId")))
                    (list (cons "outcome" "cancelled")))))))

;; A decision is expressed back in the AGENT'S vocabulary, by choosing from the
;; option list it sent. Answering with an id it did not offer would be a
;; protocol error dressed up as an answer.
(define (acp--decide id rid options decision title)
  (if (eq? decision 'allow)
      (begin
        (acp--append id (string-append "  · allowed: " title "\n"))
        (acp--answer-permission id rid
          (or (acp--option-of-kind options '("allow_once" "allow_always"))
              (and (pair? options) (car options)))))
      (begin
        (acp--append id (string-append "  · denied: " title "\n"))
        (acp--answer-permission id rid
          (acp--option-of-kind options '("reject_once" "reject_always"))))))

(define (acp--serve-permission id rid params)
  (let* ((options (acp--option-list params))
         (title (or (jref params "toolCall" "title") "a tool call"))
         (kind (string-append "agent " (or (jref params "toolCall" "kind") "call")))
         (owner (or (acp-get id "owner") "batch")))
    (acp--append id (string-append "  · asking: " title "\n"))
    (run-hook "agent-needs-input" (acp-get id "agent") kind title)
    (let ((decision (request-permission kind title
                      (lambda (answer) (acp--decide id rid options answer title)))))
      decision)))

;; --- starting and prompting --------------------------------------------------

(define (acp-register-agent name command)
  (unless (and (string? name) (string? command))
    (error 'wrong-type-arg "an agent needs a name and a command"))
  (set! *acp-agents* (put-entry (canonical-name name) command *acp-agents*))
  (canonical-name name))

(define (acp-agents) (reverse (map car *acp-agents*)))

(define (acp--cwd)
  (let ((roots (workspace-roots)))
    (if (pair? roots) (car roots) (or (getenv "PWD") "."))))

(define (acp-transcript-buffer name) (string-append "*acp:" name "*"))

(define (acp-start name)
  (let* ((key (canonical-name name))
         (command (get-entry key *acp-agents*)))
    (unless command (error 'unknown-agent (string-append "no such agent: " key)))
    (let ((id (acp--spawn command))
          (buffer (acp-transcript-buffer key))
          (owner (acp-owner)))
      (unless (member buffer (core-buffer-names)) (core-buffer-create buffer ""))
      (set! *acp-connections*
            (put-entry id (list (cons "agent" key) (cons "buffer" buffer)
                                (cons "owner" owner) (cons "next-id" 1))
                       *acp-connections*))
      (set! *acp-current* (put-entry owner id *acp-current*))
      (acp--append id (string-append "* " key ": " command "\n"))
      (acp--request id "initialize"
        (list (cons "protocolVersion" 1)
              (cons "clientCapabilities"
                    (list (cons "fs" (list (cons "readTextFile" #t)
                                           (cons "writeTextFile" #t))))))
        (lambda (result)
          (acp-put id "agent-capabilities" (jget result "agentCapabilities"))
          (acp--request id "session/new"
            (list (cons "cwd" (acp--cwd)) (cons "mcpServers" #()))
            (lambda (session)
              (acp-put id "session" (jget session "sessionId"))
              (acp--append id "* ready\n")))))
      id)))

(define (acp-send-prompt text)
  (let ((id (acp-connection-id)))
    (cond ((not id) (message "no agent is running; space a s starts one") #f)
          ((not (acp-get id "session")) (message "the agent is still starting") #f)
          (else
           (acp--append id (string-append "\n> " text "\n\n"))
           (acp--request id "session/prompt"
             (list (cons "sessionId" (acp-get id "session"))
                   (cons "prompt" (vector (list (cons "type" "text")
                                                (cons "text" text)))))
             (lambda (result)
               (let ((reason (or (jget result "stopReason") "done")))
                 (acp--append id (string-append "\n* " reason "\n"))
                 (run-hook "agent-turn-ended" (acp-get id "agent") reason))))
           id))))

(define (acp-prompt)
  (if (not (acp-connection-id))
      (begin (message "no agent is running; space a s starts one") #f)
      (open-prompt "agent" (lambda (text) (acp-send-prompt text)))))

(define (acp-show)
  (let ((id (acp-connection-id)))
    (if (not id)
        (begin (message "no agent is running") #f)
        (switch-buffer (acp-get id "buffer")))))

(define (acp-stop)
  (let ((id (acp-connection-id)))
    (if (not id)
        (begin (message "no agent is running") #f)
        (begin (core-job-kill id) id))))

;; Starting picks the agent when there is more than one, because an editor with
;; a single hardcoded agent is an editor that has chosen for you.
(define (acp-start-picker)
  (let ((names (acp-agents)))
    (cond ((null? names)
           (message "no agents registered; see acp-register-agent") #f)
          ((null? (cdr names)) (acp-start (car names)))
          (else (open-picker (map (lambda (name)
                                    (list name (lambda () (acp-start name))))
                                  names))))))

;; --- commands and keys -------------------------------------------------------

;; A leader command must LEAVE the leader, or the next key is read as another
;; agent command. Dropping to normal first and letting the command set its own
;; mode afterwards is the only version of this that cannot be forgotten: a
;; command that opens a prompt or a picker still wins, and one that opens
;; nothing still returns you to editing.
(define (acp--leader-command thunk)
  (lambda ()
    (set-mode "normal")
    (thunk)))

(define-command "acp-start" (acp--leader-command acp-start-picker)
  "Start an ACP agent.")
(define-command "acp-prompt" (acp--leader-command acp-prompt)
  "Send a prompt to the agent.")
(define-command "acp-show" (acp--leader-command acp-show)
  "Show the agent transcript.")
(define-command "acp-stop" (acp--leader-command acp-stop)
  "Stop the running agent.")

;; The proposal branch model shipped with no way for a HUMAN to answer one:
;; propose-edits, accept-proposals, and reject-proposals were reachable from
;; agents and from MCP and from nothing a person could press. An agent that can
;; only propose needs a person who can accept.
(define-command "accept-changes" (acp--leader-command (lambda () (accept-proposals)))
  "Accept every pending proposal for this buffer.")
(define-command "reject-changes" (acp--leader-command (lambda () (reject-proposals)))
  "Reject every pending proposal for this buffer.")

(define-command "agent-leader-prefix" (lambda () (set-mode "agent-leader"))
  "Read an agent command.")
(define-command "agent-leader-cancel" (lambda () (set-mode "normal"))
  "Cancel the agent leader.")

(map-key "extension-leader" "a" "agent-leader-prefix")

(add-hint-mode "agent-leader")

(map-key "agent-leader" "s" "acp-start")
(map-key "agent-leader" "p" "acp-prompt")
(map-key "agent-leader" "ret" "acp-prompt")
(map-key "agent-leader" "t" "acp-show")
(map-key "agent-leader" "q" "acp-stop")
(map-key "agent-leader" "a" "accept-changes")
(map-key "agent-leader" "r" "reject-changes")
(map-key "agent-leader" "escape" "agent-leader-cancel")

;; a departed client's connection pointer is state nothing will ever close
(add-hook "client-disconnected"
  (lambda (client)
    (set! *acp-current* (remove-key client *acp-current*))))
