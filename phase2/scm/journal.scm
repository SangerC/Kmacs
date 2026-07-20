;;; Trusted recovery policy over the native write-ahead journal mechanism.

(define (journal-enable path)
  (core-journal-enable path))

(define (journal-ledger-enable path)
  (core-journal-ledger-enable path))

(define (journal-disable)
  (core-journal-disable))

(define (journal-recover path name)
  (save-selection-context)
  (let ((recovered (core-journal-recover path name)))
    (restore-selection-context)
    recovered))
