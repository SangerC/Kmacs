;;; Phase 2 image bootstrap. The host injects *kmacs-runtime* so the image is
;;; relocatable and can load its Scheme-owned editor layers from any cwd.

(define (kmacs-load name)
  (load (string-append *kmacs-runtime* "/scm/" name ".scm")))

(kmacs-load "runtime")
(kmacs-load "json")
(kmacs-load "editor")
(kmacs-load "shared-registers")
(kmacs-load "editing")
(kmacs-load "decorations")
(kmacs-load "faces")
(kmacs-load "activity")
(kmacs-load "movement")
(kmacs-load "regex")
(kmacs-load "fuzzy")
(kmacs-load "jumps")
(kmacs-load "macros")
(kmacs-load "search")
(kmacs-load "selection-ops")
(kmacs-load "pipe")
(kmacs-load "indent")
(kmacs-load "text-ops")
(kmacs-load "merge")
(kmacs-load "workspace")
(kmacs-load "roster")
(kmacs-load "picker")
(kmacs-load "permissions")
(kmacs-load "prompt")
(kmacs-load "workspace-switcher")
(kmacs-load "completion")
(kmacs-load "git")
(kmacs-load "tmux-workspace")
(kmacs-load "git-worktrees")
(kmacs-load "lsp")
(kmacs-load "stock")
(kmacs-load "jobs")
(kmacs-load "lsp-frame")
(kmacs-load "lsp-position")
(kmacs-load "syntax")
(kmacs-load "comment")
(kmacs-load "journal")
(kmacs-load "proposals")
(kmacs-load "marks")
(kmacs-load "investigation")
(kmacs-load "ibuffer")
(kmacs-load "workspace-dashboard")
(kmacs-load "config")
(kmacs-load "find-file")
(kmacs-load "grep")
(kmacs-load "mouse")
(kmacs-load "brackets")
(kmacs-load "windows")
(kmacs-load "folds")
(kmacs-load "help")
(kmacs-load "capabilities")
(kmacs-load "signatures")
(kmacs-load "view")

;; Every stock module has now loaded. The host checks this sentinel, so a
;; module that raises part-way through fails loudly instead of leaving the
;; editor running against a half-built image.
(define *kmacs-image-ready* #t)

;; The config module above only defines the loader; the user's init file is
;; READ last, after every stock module and signature, so it can redefine any of
;; them. Its errors are contained, so a broken init cannot unset readiness.
;; The hook table is snapshotted first, so a later reload can discard whatever
;; the user's files added rather than doubling it.
(remember-stock-hooks)
(load-user-config)
(load-user-plugins)
