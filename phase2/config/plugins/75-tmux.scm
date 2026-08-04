;;; A terminal, by not writing one.
;;;
;;; The expensive way to put a shell in an editor is to implement a terminal:
;;; a pty in the core, and then a state machine for cursor addressing, scroll
;;; regions, alternate screens, SGR, and the twenty years of xterm behaviour
;;; every real program assumes. That is a large amount of native code to own
;;; forever, and it is code somebody else has already written better.
;;;
;;; tmux is that somebody, and `tmux -C` is the door. CONTROL MODE turns tmux
;;; into a server you speak a line protocol to over stdio -- the same transport
;;; as ACP and LSP, which is why this is a plugin and not a subsystem:
;;;
;;;   %begin <time> <n> <flags>     a command's reply starts
;;;   ...lines...                   the reply
;;;   %end <time> <n> <flags>       and ends
;;;   %output %0 <escaped bytes>    a pane produced output
;;;   %window-add @0 / %exit ...    the session changed
;;;
;;; The trick that keeps the emulator out of here is `capture-pane -p`, which
;;; returns the pane's RENDERED screen as plain text. So the loop is: tmux says
;;; a pane produced output, we ask for the screen, we put the screen in a
;;; buffer. Not one escape sequence is interpreted on this side. iTerm2's tmux
;;; integration is the same idea.
;;;
;;; TWO CONSEQUENCES worth being deliberate about.
;;;
;;; The session is NAMED and attached with `-A`, so restarting the editor
;;; reattaches rather than creating a second one. Without that a crash-restart
;;; loop leaves a drift of detached sessions nobody will ever look at again --
;;; which is the failure mode to worry about here, and it is the opposite of
;;; the one that worries an agent. A tmux SERVER outliving its client is the
;;; feature: your shells keep running and you come back to them.
;;;
;;; And what you get is a VIEW of a terminal, not a terminal buffer with editor
;;; semantics. Scrollback, selection and the cursor belong to tmux. Copying out
;;; of it works because the screen is ordinary buffer text; editing it does
;;; nothing, because the pane is the truth and the next capture overwrites it.

(define-option "tmux-session" "kmacs"
  (lambda (value) (and (string? value) (> (string-length value) 0))))

(define-option "tmux-command" "tmux"
  (lambda (value) (string? value)))

(define *tmux-job* #f)
(define *tmux-pane* #f)
(define *tmux-buffer* "*tmux*")
(define *tmux-replies* '())             ; FIFO of continuations, one per command
(define *tmux-block* #f)                ; lines of the reply being collected
(define *tmux-capturing* #f)            ; a capture is already in flight
(define *tmux-dirty* #f)

(define (tmux-running?) (and *tmux-job* #t))

(define (tmux-pane) *tmux-pane*)

;; --- talking to the server ----------------------------------------------------
;; Replies arrive in order, one %begin/%end block per command, so correlating
;; them needs a queue and not an id. That is the protocol's own guarantee; a
;; command number is in the %begin line but tracking it would add bookkeeping
;; to re-derive an order we already have.

(define (tmux-send command k)
  (when *tmux-job*
    (set! *tmux-replies* (append *tmux-replies* (list (or k (lambda (lines) #f)))))
    (core-job-write *tmux-job* (string-append command "\n"))))

(define (tmux--prefix? line prefix)
  (let ((size (string-length prefix)))
    (and (>= (string-length line) size)
         (string=? (substring line 0 size) prefix))))

(define (tmux--deliver lines)
  (if (null? *tmux-replies*)
      #f
      (let ((k (car *tmux-replies*)))
        (set! *tmux-replies* (cdr *tmux-replies*))
        (catch #t (lambda () (k lines))
          (lambda failure (message "tmux reply handler error"))))))

;; tmux emits a %begin/%end block of its OWN when a client attaches, before it
;; has been asked anything. Queueing the first command's continuation at spawn
;; time therefore handed it that empty block and threw the real reply away --
;; the pane id was never learned and the view stayed blank. So nothing is sent
;; until %session-changed says the attach is done, and a block arriving with an
;; empty queue is discarded rather than matched to whatever comes next.
;; The id is checked rather than ignored, and that is not defensive tidiness:
;; detaching and reattaching produced exactly the line this drops. `%exit` and
;; end-of-file can arrive in DIFFERENT reads, so `%exit` closed the connection,
;; the caller saw `tmux-running?` go false and started a new client, and then
;; the old connection's end-of-file landed -- on the new client's state, wiping
;; its pane. The view then stayed blank forever with nothing to read. It
;; reproduced about one run in six.
(define (tmux--receive id line)
  (cond ((not (eqv? id *tmux-job*)) #f)
        ((eq? line 'closed) (tmux--closed))
        (*tmux-block*
         (if (tmux--prefix? line "%end ")
             (let ((lines (reverse *tmux-block*)))
               (set! *tmux-block* #f)
               (tmux--deliver lines))
             (set! *tmux-block* (cons line *tmux-block*))))
        ((tmux--prefix? line "%begin ") (set! *tmux-block* '()))
        ;; An error block is still a reply, so the queue must advance or every
        ;; later command would be handed the wrong one.
        ((tmux--prefix? line "%error ") (tmux--deliver '()))
        ((tmux--prefix? line "%session-changed") (tmux--attached))
        ((tmux--prefix? line "%output ") (tmux--touch))
        ((tmux--prefix? line "%exit") (tmux--closed))
        (else #f)))

;; The pane is asked for rather than assumed: %0 is only the right answer for a
;; session nobody has split.
(define (tmux--attached)
  (unless *tmux-pane*
    (tmux-send "list-panes -F '#{pane_id}'"
      (lambda (lines)
        (when (pair? lines)
          (set! *tmux-pane* (car lines))
          (tmux-capture))))))

(define (tmux--closed)
  (set! *tmux-job* #f)
  (set! *tmux-pane* #f)
  (set! *tmux-replies* '())
  (set! *tmux-block* #f)
  (set! *tmux-capturing* #f)
  (message "tmux detached")
  (notify-all-views))

;; --- the screen ---------------------------------------------------------------
;; At most ONE capture is in flight. Output arrives in bursts -- a build prints
;; thousands of lines -- and asking for the screen once per burst rather than
;; once per line is the difference between a view and a load generator. A burst
;; that arrives while a capture is out sets the flag again, so the last state is
;; never the one that was skipped.

(define (tmux--touch)
  (if *tmux-capturing*
      (set! *tmux-dirty* #t)
      (tmux-capture)))

(define (tmux-capture)
  (when (and *tmux-job* *tmux-pane*)
    (set! *tmux-capturing* #t)
    (set! *tmux-dirty* #f)
    (tmux-send (string-append "capture-pane -p -t " *tmux-pane*)
      (lambda (lines)
        (set! *tmux-capturing* #f)
        (tmux--render lines)
        (when *tmux-dirty* (tmux-capture))))))

(define (tmux--render lines)
  (let ((text (string-append (join lines "\n") "\n")))
    (unless (member *tmux-buffer* (core-buffer-names))
      (core-buffer-create *tmux-buffer* ""))
    (let ((previous (core-buffer-name)))
      (core-buffer-switch *tmux-buffer*)
      (catch #t
        (lambda ()
          (core-apply-transaction "tmux" (core-buffer-version)
                                  (list (list 0 (core-buffer-length) text))))
        (lambda failure #f))
      (core-buffer-switch previous))
    (notify-all-views)
    (string-length text)))

;; --- attaching ------------------------------------------------------------------

(define (tmux-start)
  (if *tmux-job*
      (begin (tmux-show) *tmux-job*)
      (let ((command (string-append
                       (option "tmux-command")
                       " -C new-session -A -s "
                       (pipe--shell-quote (option "tmux-session")))))
        (set! *tmux-replies* '())
        (set! *tmux-block* #f)
        (set! *tmux-job* (spawn-line-process command tmux--receive))
        (tmux-show)
        *tmux-job*)))

(define (tmux-show)
  (unless (member *tmux-buffer* (core-buffer-names))
    (core-buffer-create *tmux-buffer* ""))
  (switch-buffer *tmux-buffer*)
  (set-mode "tmux")
  *tmux-buffer*)

;; Detaching kills OUR CLIENT and nothing else. The server, the shells and
;; whatever they are running carry on, which is the entire reason for using
;; tmux rather than owning a pty.
(define (tmux-detach)
  (set-mode "normal")
  (if (not *tmux-job*)
      (begin (message "no tmux client") #f)
      (begin (core-job-kill *tmux-job*) #t)))

;; --- keys -------------------------------------------------------------------------
;; tmux has its own names for the keys that are not characters, so the mapping
;; is a table rather than a guess. Anything not in it and not a control byte is
;; sent LITERALLY with -l, which is what makes typing a quote or a backslash
;; work: -l means "these are characters", not "parse this as a key name".

(define *tmux-key-names*
  '(("ret" . "Enter") ("tab" . "Tab") ("escape" . "Escape")
    ("backspace" . "BSpace") ("delete" . "DC")
    ("up" . "Up") ("down" . "Down") ("left" . "Left") ("right" . "Right")
    ("home" . "Home") ("end" . "End")
    ("pageup" . "PageUp") ("pagedown" . "PageDown")))

(define (tmux--control-name key)
  (and (= (core-byte-length key) 1)
       (let ((code (char->integer (string-ref key 0))))
         (and (> code 0) (< code 27)
              (string-append "C-" (string (integer->char (+ 96 code))))))))

(define (tmux-send-key key)
  (cond ((not (and *tmux-job* *tmux-pane*)) (message "no tmux pane") #f)
        ((get-entry key *tmux-key-names*)
         => (lambda (name)
              (tmux-send (string-append "send-keys -t " *tmux-pane* " " name) #f)))
        ((tmux--control-name key)
         => (lambda (name)
              (tmux-send (string-append "send-keys -t " *tmux-pane* " " name) #f)))
        (else
         (tmux-send (string-append "send-keys -t " *tmux-pane* " -l "
                                   (pipe--shell-quote key))
                    #f))))

;; --- commands and keys ---------------------------------------------------------------

(define-command "tmux" (lambda () (set-mode "normal") (tmux-start))
  "Attach to the tmux session and show its pane.")
(define-command "tmux-show" (lambda () (set-mode "normal") (tmux-show))
  "Show the tmux pane.")
(define-command "tmux-detach" (lambda () (tmux-detach))
  "Detach this client; the session and its shells keep running.")
(define-command "tmux-refresh" (lambda () (tmux-capture))
  "Re-read the pane's screen.")
(define-command "tmux-key" (lambda (key) (tmux-send-key key))
  "Send one key to the tmux pane.")

(map-key "extension-leader" "t" "tmux")

;; Every key goes to the pane, which is what a terminal view is for -- so
;; leaving needs a key the pane will never want. ctrl-] is the telnet
;; convention for exactly this, and escape stays available to the program
;; inside, which vi and every menu need.
(set-mode-default "tmux" "tmux-key")
(map-key "tmux" "\x1d" "tmux-detach-view")
(define-command "tmux-detach-view" (lambda () (set-mode "normal") (switch-buffer "*scratch*"))
  "Leave the tmux view; the client stays attached.")
