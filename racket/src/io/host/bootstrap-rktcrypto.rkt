#lang racket/base
(require racket/include
         (only-in '#%linklet primitive-table))

;; Demo mode runs without librktcrypto, in the same way as a build that
;; does not include it: every function raises when called
(primitive-table '#%rktcrypto
                 (let ()
                   (define-syntax extract-functions
                     (syntax-rules (define-constant define-type define-struct-type define-function)
                       [(_ accum) (hasheq . accum)]
                       [(_ accum (define-constant . _) . rest)
                        (extract-functions accum . rest)]
                       [(_ accum (define-type . _) . rest)
                        (extract-functions accum . rest)]
                       [(_ accum (define-struct-type . _) . rest)
                        (extract-functions accum . rest)]
                       [(_ accum (define-function _ _ id . _) . rest)
                        (extract-functions ('id (lambda args (error 'id "unavailable in demo mode")) . accum) . rest)]))
                   (define-syntax-rule (begin form ...)
                     (extract-functions ['rktcrypto-available? (lambda () #f)] form ...))
                   (include "../../crypto/rktcrypto.rktl")))
