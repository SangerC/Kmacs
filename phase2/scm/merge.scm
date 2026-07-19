;;; Three-way reload policy: S=last saved, C=current, D=disk.

(define (merge-lines text)
  (let loop ((characters (string->list text)) (current '()) (result '()))
    (cond ((null? characters)
           (reverse (if (null? current) result
                        (cons (list->string (reverse current)) result))))
          ((char=? (car characters) #\newline)
           (loop (cdr characters) '()
                 (cons (list->string (reverse (cons #\newline current))) result)))
          (else (loop (cdr characters) (cons (car characters) current) result)))))

(define (merge-text lines)
  (apply string-append lines))

(define (merge-slice vector start count)
  (let loop ((index (+ start count -1)) (result '()))
    (if (< index start) result
        (loop (- index 1) (cons (vector-ref vector index) result)))))

(define (merge-lcs-matrix base other)
  (let* ((n (vector-length base)) (m (vector-length other))
         (matrix (make-vector (+ n 1))))
    (do ((i 0 (+ i 1))) ((> i n))
      (vector-set! matrix i (make-vector (+ m 1) 0)))
    (do ((i (- n 1) (- i 1))) ((< i 0))
      (do ((j (- m 1) (- j 1))) ((< j 0))
        (vector-set! (vector-ref matrix i) j
          (if (string=? (vector-ref base i) (vector-ref other j))
              (+ 1 (vector-ref (vector-ref matrix (+ i 1)) (+ j 1)))
              (max (vector-ref (vector-ref matrix (+ i 1)) j)
                   (vector-ref (vector-ref matrix i) (+ j 1)))))))
    matrix))

(define (merge-hunks base-lines other-lines)
  (let* ((base (list->vector base-lines)) (other (list->vector other-lines))
         (n (vector-length base)) (m (vector-length other))
         (matrix (merge-lcs-matrix base other)))
    (let loop ((i 0) (j 0) (pending #f) (result '()))
      (cond
        ((and (= i n) (= j m))
         (reverse (if pending (cons pending result) result)))
        ((and (< i n) (< j m)
              (string=? (vector-ref base i) (vector-ref other j)))
         (loop (+ i 1) (+ j 1) #f (if pending (cons pending result) result)))
        ((and (< j m)
              (or (= i n)
                  (> (vector-ref (vector-ref matrix i) (+ j 1))
                     (vector-ref (vector-ref matrix (+ i 1)) j))))
         (let ((hunk (or pending (list i i '()))))
           (loop i (+ j 1)
                 (list (car hunk) (cadr hunk)
                       (append (caddr hunk) (list (vector-ref other j))))
                 result)))
        (else
         (let ((hunk (or pending (list i i '()))))
           (loop (+ i 1) j (list (car hunk) (+ i 1) (caddr hunk)) result)))))))

(define merge-conflict-begin "<<<<<<< buffer\n")
(define merge-conflict-mid "=======\n")
(define merge-conflict-end ">>>>>>> disk\n")

(define (merge-conflict-block mine theirs)
  (append (list merge-conflict-begin) mine
          (list merge-conflict-mid) theirs
          (list merge-conflict-end)))

(define (merge-diff3 base mine theirs)
  (let* ((base-lines (merge-lines base))
         (base-vector (list->vector base-lines))
         (mine-hunks (merge-hunks base-lines (merge-lines mine)))
         (their-hunks (merge-hunks base-lines (merge-lines theirs)))
         (count (vector-length base-vector))
         (past (+ count 1)))
    (let loop ((position 0) (mine mine-hunks) (theirs their-hunks)
               (result '()) (conflicts 0))
      (if (and (null? mine) (null? theirs))
          (cons (merge-text (append (reverse result)
                                    (merge-slice base-vector position (- count position))))
                conflicts)
          (let* ((mine-start (if (null? mine) past (caar mine)))
                 (mine-end (if (null? mine) past (cadar mine)))
                 (their-start (if (null? theirs) past (caar theirs)))
                 (their-end (if (null? theirs) past (cadar theirs)))
                 (first (min mine-start their-start)))
            (cond
              ((< position first)
               (loop first mine theirs
                     (append (reverse (merge-slice base-vector position
                                                   (- first position))) result)
                     conflicts))
              ((and (not (null? mine)) (not (null? theirs))
                    (or (= mine-start their-start)
                        (and (< mine-start their-end) (< their-start mine-end))))
               (if (and (= mine-start their-start) (= mine-end their-end)
                        (equal? (caddar mine) (caddar theirs)))
                   (loop mine-end (cdr mine) (cdr theirs)
                         (append (reverse (caddar mine)) result) conflicts)
                   (loop (max mine-end their-end) (cdr mine) (cdr theirs)
                         (append (reverse (merge-conflict-block
                                           (caddar mine) (caddar theirs))) result)
                         (+ conflicts 1))))
              ((= position mine-start)
               (loop mine-end (cdr mine) theirs
                     (append (reverse (caddar mine)) result) conflicts))
              (else
               (loop their-end mine (cdr theirs)
                     (append (reverse (caddar theirs)) result) conflicts))))))))

(define (merge-disk-buffer)
  (let ((base (core-buffer-saved-text))
        (current (core-buffer-text))
        (disk (core-buffer-disk-text)))
    (unless base (error 'no-file "buffer has no saved baseline"))
    (cond ((string=? current disk)
           (core-buffer-merge-commit current disk #t)
           'in-sync)
          ((string=? current base)
           (core-buffer-merge-commit disk disk #t)
           'reloaded)
          (else
           (let* ((result (merge-diff3 base current disk))
                  (merged (car result)) (conflicts (cdr result)))
             (core-buffer-merge-commit merged disk (= conflicts 0))
             (if (= conflicts 0) 'merged (cons 'conflict conflicts)))))))

(define-option "autoreload" "warn"
  (lambda (value) (if (member value '("warn" "merge")) #t #f)))
