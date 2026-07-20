;;; Structural syntax policy over the in-process tree-sitter library service.
;;; The native first checkpoint owns grammar linking and parsing only.

(define (ts-languages) (core-ts-languages))
(define (ts-parse language) (core-ts-parse language))
(define (ts-query language query) (core-ts-query language query))
