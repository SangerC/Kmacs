;;; Structural syntax policy over the in-process tree-sitter library service.
;;; The native first checkpoint owns grammar linking and parsing only.

(define (ts-languages) (core-ts-languages))
(define (ts-parse language) (core-ts-parse language))
(define (ts-query language query) (core-ts-query language query))

(define (ts-select language query)
  (let ((ranges (map (lambda (capture) (list (caddr capture) (cadddr capture)))
                     (ts-query language query))))
    (set-selections ranges)
    (length ranges)))

(define (ts-node-at language offset) (core-ts-node-at language offset))
(define (ts-status language) (core-ts-status language))

(define (ts-expand language)
  (let ((ranges
          (map (lambda (selection)
                 (let ((node (core-ts-expand language
                               (min (car selection) (cadr selection))
                               (max (car selection) (cadr selection)))))
                   (if node (list (cadr node) (caddr node)) selection)))
               (selections))))
    (set-selections ranges)
    (length ranges)))

(define (ts-children language)
  (let ((ranges
          (apply append
            (map (lambda (selection)
                   (map (lambda (node) (list (cadr node) (caddr node)))
                        (core-ts-children language
                          (min (car selection) (cadr selection))
                          (max (car selection) (cadr selection)))))
                 (selections)))))
    (set-selections ranges)
    (length ranges)))
