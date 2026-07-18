;; kmacs stock extension: crash recovery commands (DESIGN §7.5)
;;
;; The core journals every edit to a per-buffer write-ahead file
;; (kak-journal-enable installs the observer; see scheme.cc §7.5). These
;; commands are the human surface: turn journaling on for the session, and
;; recover a buffer's content from a WAL — including a DEAD session's WAL —
;; into a scratch buffer for inspection. Recovery never touches the original
;; file: the human (or agent) diffs *recovered* against disk and decides.
;;
;; Pure scheme over the primitives, per §5. Journaling is off by default;
;; opt in per session (or from kakrc) with :journal-enable.

(kak-define-command "journal-enable"
  (lambda ()
    (kak-exec (string-append "echo journal: " (kak-journal-enable)))))

;; :journal-recover <buffer-name-or-wal-path> — accepts either a buffer name
;; (resolved through this session's journal dir) or a direct .wal path (for
;; recovering from a crashed session's journal). A buffer name is preferred
;; when this session has a WAL for it — a file buffer's NAME is itself a file
;; path, so "does the argument exist as a file" cannot be the test.
(kak-define-command "journal-recover"
  (lambda (arg)
    (let* ((path (catch #t
                   (lambda ()
                     (let ((p (kak-journal-path arg)))
                       (if (kak-file-exists p) p arg)))
                   (lambda (t i) arg))) ; journal off here: arg is a direct path
           (text (kak-journal-recover path)))
      (kak-exec "edit -scratch *recovered*")
      (kak-replace-selections (list text)))))
