;; kmacs stock extension: reload-as-rebase — the disk-change modal dies
;; (DESIGN §9.3).
;;
;; When a file changes on disk while the buffer has UNSAVED edits, the
;; single-author-era answer is a modal: "file changed — reload and lose your
;; work, or keep yours and ignore disk?" With agents writing files in
;; parallel that question is constant and both answers are bad. The right
;; answer is a merge: rebase the buffer's unsaved edits (S->C) onto the new
;; disk content (S->D), where S is the last-saved base.
;;
;; The three states:
;;   S = last-saved content (base) — snapshotted on open/save/reload
;;   C = current buffer content    (= S + your unsaved edits)
;;   D = current disk content      (= S + the external change)
;; diff3(S, C, D) auto-merges disjoint changes, collapses identical changes,
;; and reports a CONFLICT when both sides changed the same base region
;; differently — in which case the buffer is left untouched for the human to
;; resolve (no data loss either way). The merge mechanism is kakoune's tested
;; line diff (kak-line-diff); the policy — diff3 and the merge decision —
;; lives here, per §8.4.

;; ---- last-saved snapshots -------------------------------------------------
(define kmacs--saved (make-hash-table))   ; buffer name -> content as last saved

(define (kmacs--snapshot!)
  (hash-table-set! kmacs--saved (kak-buffer-name) (kak-buffer-text)))

;; a file buffer's content equals disk at open, at save, and after a reload
(kak-define-command "kmacs-merge-snapshot" (lambda () (kmacs--snapshot!)))
(kak-exec "hook -group kmacs-merge global BufOpenFile .* %{ kmacs-merge-snapshot }")
(kak-exec "hook -group kmacs-merge global BufWritePost .* %{ kmacs-merge-snapshot }")
(kak-exec "hook -group kmacs-merge global BufReload .* %{ kmacs-merge-snapshot }")

;; ---- lines <-> text (must match kak-line-diff's split) --------------------
;; split on newline; a trailing newline does not create a final empty line
(define (kmacs--lines text)
  (let loop ((chars (string->list text)) (cur ()) (acc ()))
    (cond ((null? chars)
           (if (null? cur) (reverse acc)
               (reverse (cons (list->string (reverse cur)) acc))))
          ((char=? (car chars) #\newline)
           (loop (cdr chars) () (cons (list->string (reverse cur)) acc)))
          (else (loop (cdr chars) (cons (car chars) cur) acc)))))

(define (kmacs--unlines lines)   ; join with newlines, trailing newline
  (apply string-append (map (lambda (l) (string-append l "\n")) lines)))

(define (kmacs--slice vec start n)   ; vec[start .. start+n) as a list
  (let loop ((i (+ start n -1)) (acc ()))
    (if (< i start) acc (loop (- i 1) (cons (vector-ref vec i) acc)))))

;; ---- hunks: turn a base->other diff into base-region replacements ---------
;; each hunk is (base-lo base-hi repl-lines): base[lo,hi) becomes repl-lines.
;; keep advances both; remove consumes base; add contributes other lines.
(define (kmacs--hunks ops othv)
  (let loop ((ops ops) (bi 0) (oi 0) (p #f) (out ()))
    (if (null? ops)
        (reverse (if p (cons p out) out))
        (let ((op (caar ops)) (n (cdar ops)) (rest (cdr ops)))
          (cond
            ((eq? op 'keep)
             (loop rest (+ bi n) (+ oi n) #f (if p (cons p out) out)))
            ((eq? op 'remove)
             (let ((pp (or p (list bi bi ()))))
               (loop rest (+ bi n) oi
                     (list (car pp) (+ bi n) (caddr pp)) out)))
            ((eq? op 'add)
             (let ((pp (or p (list bi bi ()))))
               (loop rest bi (+ oi n)
                     (list (car pp) (cadr pp)
                           (append (caddr pp) (kmacs--slice othv oi n)))
                     out))))))))

;; ---- diff3 ----------------------------------------------------------------
;; -> (cons merged-lines conflicts). merged-lines is #f when conflicts>0.
;; Conservative: overlapping or same-start changes that are not identical are
;; conflicts (safe — no silent clobber); disjoint changes auto-merge;
;; identical changes on both sides collapse to one.
(define (kmacs--diff3 base mine theirs)
  (let* ((bv (list->vector (kmacs--lines base)))
         (mv (list->vector (kmacs--lines mine)))
         (tv (list->vector (kmacs--lines theirs)))
         (n (vector-length bv))
         (big (+ n 1))
         (hm (kmacs--hunks (kak-line-diff base mine) mv))
         (ht (kmacs--hunks (kak-line-diff base theirs) tv)))
    (let loop ((bi 0) (hm hm) (ht ht) (acc ()) (conf 0))
      (cond
        ((and (null? hm) (null? ht))
         (cons (if (> conf 0) #f (append (reverse acc) (kmacs--slice bv bi (- n bi))))
               conf))
        (else
         (let* ((mlo (if (null? hm) big (caar hm))) (mhi (if (null? hm) big (cadar hm)))
                (tlo (if (null? ht) big (caar ht))) (thi (if (null? ht) big (cadar ht)))
                (first (min mlo tlo)))
           (cond
             ;; copy the unchanged base region before the earliest hunk
             ((< bi first)
              (loop first hm ht
                    (append (reverse (kmacs--slice bv bi (- first bi))) acc) conf))
             ;; both sides touch here (overlap, or both start at bi)
             ((and (not (null? hm)) (not (null? ht))
                   (or (= mlo tlo) (and (< mlo thi) (< tlo mhi))))
              (if (and (= mlo tlo) (= mhi thi) (equal? (caddar hm) (caddar ht)))
                  ;; identical change on both sides -> apply once
                  (loop mhi (cdr hm) (cdr ht) (append (reverse (caddar hm)) acc) conf)
                  ;; genuine conflict -> skip both, count it (merged invalidated)
                  (loop (max mhi thi) (cdr hm) (cdr ht) acc (+ conf 1))))
             ;; only mine starts here
             ((= bi mlo)
              (loop mhi (cdr hm) ht (append (reverse (caddar hm)) acc) conf))
             ;; only theirs
             (else
              (loop thi hm (cdr ht) (append (reverse (caddar ht)) acc) conf)))))))))

;; ---- the reload-merge operation -------------------------------------------
(define (kak-reload-merge)
  "(kak-reload-merge) 3-way merge the current buffer's unsaved edits with the disk change; returns 'merged, 'reloaded, 'in-sync, 'no-base, or (conflict . count)"
  (let* ((name (kak-buffer-name))
         (base (hash-table-ref kmacs--saved name))
         (cur (kak-buffer-text))
         (disk (kak-read-file name)))
    (cond
      ((not base) 'no-base)                 ; never snapshotted; caller falls back
      ((equal? cur disk) 'in-sync)          ; buffer already equals disk
      ((equal? cur base)                    ; no unsaved edits -> take disk wholesale
       (kak-set-buffer-text disk "disk")
       (hash-table-set! kmacs--saved name disk)
       'reloaded)
      (else
       (let* ((r (kmacs--diff3 base cur disk))
              (merged (car r)) (conf (cdr r)))
         (if merged
             (begin
               (kak-set-buffer-text (kmacs--unlines merged) "merge")
               ;; the disk state is now the base future changes diff against
               (hash-table-set! kmacs--saved name disk)
               'merged)
             (cons 'conflict conf)))))))

(kak-defsig "kak-reload-merge" "3-way merge unsaved buffer edits with the disk change instead of the reload modal; 'merged / 'reloaded / 'in-sync / 'no-base / (conflict . count)" 'symbol #t)
(kmacs--wrap-contract! "kak-reload-merge")

;; :reload-merge — merge the disk change into this buffer, or report a conflict
(kak-define-command "reload-merge"
  (lambda ()
    (let ((r (kak-reload-merge)))
      (kak-exec (string-append "echo " (kak-quote
        (cond ((eq? r 'merged) "merged the disk change with your edits")
              ((eq? r 'reloaded) "reloaded from disk (no local edits)")
              ((eq? r 'in-sync) "already in sync with disk")
              ((eq? r 'no-base) "no saved baseline; use reload to discard or write to keep")
              ((and (pair? r) (eq? (car r) 'conflict))
               (string-append (number->string (cdr r))
                              " conflicting region(s); buffer unchanged"))
              (else "reload-merge: unknown result"))))))))
