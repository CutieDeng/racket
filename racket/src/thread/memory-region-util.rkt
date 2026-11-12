#lang racket/base

;; Memory regions, computation (see "region-gc.architecture.md" at the
;; top of the Racket tree): functions of their arguments only. The
;; region limits of custodians are kept by "memory-region.rkt".

(provide max-region-limit
         smallest-armed-amount
         region-limit-bytes
         reached-limits)

;; Fits in a C `uptr`; a larger limit cannot be reached
(define max-region-limit (sub1 (arithmetic-shift 1 (if (fixnum? (expt 2 40)) 62 31))))

;; The smallest amount of the limits in `limits` that are `armed?`,
;; or #f if none is
(define (smallest-armed-amount limits armed? amount)
  (for/fold ([n #f]) ([l (in-list limits)]
                      #:when (armed? l))
    (define amt (amount l))
    (if (or (not n) (amt . < . n)) amt n)))

;; The limit to give a region for a custodian limit of `amt`: at least
;; one byte, since 0 means no limit, and no more than a C `uptr` holds
(define (region-limit-bytes amt)
  (max 1 (min amt max-region-limit)))

;; The limits in `limits` that are `armed?` and that a region with
;; `use` bytes reaches
(define (reached-limits limits armed? amount use)
  (for/list ([l (in-list limits)]
             #:when (and (armed? l)
                         ((amount l) . <= . use)))
    l))
