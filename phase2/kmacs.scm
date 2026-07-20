;;; Phase 2 image bootstrap. The host injects *kmacs-runtime* so the image is
;;; relocatable and can load its Scheme-owned editor layers from any cwd.

(define (kmacs-load name)
  (load (string-append *kmacs-runtime* "/scm/" name ".scm")))

(kmacs-load "runtime")
(kmacs-load "json")
(kmacs-load "editor")
(kmacs-load "editing")
(kmacs-load "activity")
(kmacs-load "movement")
(kmacs-load "merge")
(kmacs-load "workspace")
(kmacs-load "roster")
(kmacs-load "picker")
(kmacs-load "git")
(kmacs-load "stock")
(kmacs-load "jobs")
(kmacs-load "journal")
(kmacs-load "proposals")
(kmacs-load "capabilities")
(kmacs-load "signatures")
(kmacs-load "view")
