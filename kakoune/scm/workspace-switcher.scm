;; kmacs stock extension: the workspace switcher (DESIGN §9.6 reference
;; extension — the Magit test in workspace form).
;;
;; Enumerates workspace servers via the session registry, shows each with
;; its announced metadata in a picker, and on select asks the WINDOW
;; PROVIDER to focus the pane holding that server's client. The editor
;; never moves the user's view itself — viewer-not-host: it asks tmux.
;;
;; This one extension exercises the session registry, the picker, and the
;; window provider together, entirely in the extension language.

;; window provider: (fn session) focuses the client viewing that session.
;; default is tmux (windows named by session); swap for kitty/wezterm/etc.
(define kmacs--window-provider
  (lambda (session)
    (kak-exec (string-append "nop %sh{ tmux select-window -t " session " 2>/dev/null"
                             " || tmux new-window -n " session
                             " kak -c " session " }"))))

(define (kak-set-window-provider fn)
  "(kak-set-window-provider fn) install the window provider used to switch workspaces"
  (set! kmacs--window-provider fn)
  #t)

(define (kak-workspace-switch session)
  "(kak-workspace-switch session) focus the client viewing session via the window provider"
  (kmacs--window-provider session)
  #t)

;; build "session — info" labels from the registry
(define (kmacs--switcher-items)
  (map (lambda (entry)
         (let* ((session (car entry))
                (info (cadr entry))
                (label (if info
                           (string-append session " — " info)
                           session)))
           (list label
                 (let ((s session)) (lambda () (kak-workspace-switch s))))))
       (kak-workspace-sessions)))

(define (kak-workspace-switcher client)
  "(kak-workspace-switcher client) present the workspace picker to client"
  (kak-picker client (kmacs--switcher-items)))

(kak-defsig "kak-workspace-switch" "focus the client viewing a session via the window provider" 'boolean #f
  '("session" string "session name to switch to"))
(for-each kmacs--wrap-contract! '("kak-workspace-switch"))

;; :kmacs-workspaces — open the switcher for the current client
(kak-define-command "kmacs-workspaces"
  (lambda ()
    (kak-workspace-switcher (kak-current-client))))
