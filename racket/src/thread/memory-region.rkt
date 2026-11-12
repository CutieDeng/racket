#lang racket/base
(require "host.rkt"
         "custodian-object.rkt"
         "memory-region-util.rkt")

;; Memory regions, the region limits of custodians (see
;; "region-gc.architecture.md" at the top of the Racket tree): the
;; custodians with their own memory region and armed limits. Their
;; limits are checked against their region's bytes: acquiring a segment
;; that takes the region over its smallest armed limit requests a
;; collection of the region, followed by a major collection if the
;; region stays over, after which `check-region-limits!` in
;; "custodian.rkt" fires the limits that the region still reaches.
;; Reachability accounting does not apply to them. The regions
;; themselves are kept by "rumble/memory-region.ss" (through
;; "host.rkt").

(provide region-limit-custodians
         set-region-limit!
         region-limit-custodian-list
         region-memory-use)

(define region-limit-custodians (host:unsafe-make-hasheq))

;; With interrupts disabled, and the memory-limit lock held or in a GC
;; callback: gives the region of `c` the limit `amt`, or none for #f
(define (set-region-limit! c amt)
  (cond
    [amt
     (hash-set! region-limit-custodians c #t)
     (host:set-memory-region-limit! (custodian-memory-region c) (region-limit-bytes amt))]
    [else
     (hash-remove! region-limit-custodians c)
     (host:set-memory-region-limit! (custodian-memory-region c) 0)]))

(define (region-limit-custodian-list)
  (hash-keys region-limit-custodians))

;; Memory use of a custodian with its own region: the bytes in the
;; segments of its region, which include its subregions, without a
;; collection; it includes garbage that has not been collected yet (see
;; "region-gc.design.md" at the top of the Racket tree)
(define (region-memory-use c)
  (host:memory-region-bytes (custodian-memory-region c)))
