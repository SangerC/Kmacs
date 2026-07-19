;;; Activity is derived from authored transactions, never self-reported.

(define (insert-author-stat statistic statistics)
  (cond ((null? statistics) (list statistic))
        ((> (caddr statistic) (caddr (car statistics)))
         (cons statistic statistics))
        (else (cons (car statistics)
                    (insert-author-stat statistic (cdr statistics))))))

(define (author-stats)
  (let ((aggregates '()))
    (for-each
      (lambda (transaction)
        (let* ((version (car transaction))
               (author (cadr transaction))
               (current (get-entry author aggregates)))
          (set! aggregates
                (put-entry author
                           (list (+ 1 (if current (car current) 0)) version)
                           aggregates))))
      (core-changes-since 0))
    (let loop ((entries aggregates) (result '()))
      (if (null? entries) result
          (loop (cdr entries)
                (insert-author-stat
                  (list (caar entries) (cadr (car entries)) (caddr (car entries)))
                  result))))))

(define (insert-client-activity activity activities)
  (cond ((null? activities) (list activity))
        ((and (cadddr activity)
              (or (not (cadddr (car activities)))
                  (> (cadddr activity) (cadddr (car activities)))))
         (cons activity activities))
        (else (cons (car activities)
                    (insert-client-activity activity (cdr activities))))))

(define (client-activity)
  (let ((statistics (author-stats)))
    (let loop ((remaining (clients)) (result '()))
      (if (null? remaining) result
          (let* ((name (car remaining))
                 (statistic (assoc name statistics))
                 (activity (list name (client-profile name)
                                 (if statistic (cadr statistic) 0)
                                 (and statistic (caddr statistic)))))
            (loop (cdr remaining) (insert-client-activity activity result)))))))
