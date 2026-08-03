;;; Telling you an agent is waiting, when you are not looking at the editor.
;;;
;;; The editor already says so where you are: the prompt is a global overlay
;;; painted below whatever buffer you are in, and the status line carries a
;;; standing count until the queue is empty. Neither of those helps if you have
;;; switched to a browser, which is exactly when an agent waiting on you is
;;; most expensive.
;;;
;;; So this is a hook and a command, and it is a PLUGIN rather than a feature
;;; for the usual reason: `notify-send`, `terminal-notifier` and `osascript`
;;; already exist, and an editor that grew its own notification subsystem would
;;; be reimplementing them worse. It is here as a shipped example because the
;;; hook is only useful if you know it is there.
;;;
;;; `agent-needs-input` fires the moment a human becomes the bottleneck.
;;; `permission-requested` fires for anything else brokered — a pipe an agent
;;; asked to run. Both are attached, because both mean the same thing to you.

(define-option "notify-command" ""
  (lambda (value) (string? value)))

;; The tools people actually have, probed once. A notifier does not appear and
;; disappear mid-session, and paying a subprocess to ask before every
;; notification would defeat the point.
(define *notify-candidates*
  (list "notify-send" "terminal-notifier -message" "osascript -e"))

(define *notify-detected* 'unknown)

(define (notify--program command)
  (let ((space (string-position " " command)))
    (if space (substring command 0 space) command)))

(define (notify-command)
  (let ((configured (option "notify-command")))
    (cond ((not (string=? configured "")) configured)
          ((not (eq? *notify-detected* 'unknown)) *notify-detected*)
          (else
           (let ((found (let loop ((rest *notify-candidates*))
                          (cond ((null? rest) #f)
                                ((= 0 (car (core-capture
                                             (string-append "command -v "
                                                            (notify--program (car rest))
                                                            " >/dev/null 2>&1"))))
                                 (car rest))
                                (else (loop (cdr rest)))))))
             (set! *notify-detected* found)
             found)))))

;; Fire and forget: a notifier that is slow or wedged must not hold the event
;; loop the agent and the human are both waiting on, so this is a background
;; job rather than a capture.
(define (notify text)
  (let ((command (notify-command)))
    (and command
         (begin (spawn-job (string-append command " "
                                          (pipe--shell-quote text)
                                          " >/dev/null 2>&1"))
                text))))

(add-hook "agent-needs-input"
  (lambda (agent kind title)
    (notify (string-append (or agent "agent") " needs you: " title))))

(add-hook "permission-requested"
  (lambda (kind detail client)
    ;; the agent hook already covered this one; do not say it twice
    (unless (and (>= (string-length kind) 6)
                 (string=? (substring kind 0 6) "agent "))
      (notify (string-append client " is asking to " kind ": " detail)))))

(define-command "notify-test" (lambda () (or (notify "kmacs is here")
                                             (message "no notifier found")))
  "Send a test desktop notification.")
