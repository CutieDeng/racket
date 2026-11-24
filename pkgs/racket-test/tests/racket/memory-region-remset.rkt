#lang racket/base
;; Remembered cards of memory regions on segments that a collection
;; marks in place. When nothing on such a segment is marked, the segment
;; is released after the sweep, and its cards must leave the remembered
;; set: a card that survives can later refer to a reused segment in a
;; space that cannot be swept by card (a region-local collection then
;; aborts in `region_gc_roots`).
;;
;; A segment is marked in place once objects on it have been locked
;; often enough (`MUST_MARK_INFINITY` in "types.h"), and stays so after
;; unlocking; locking every host once is enough. The hosts are unlocked
;; in reverse order because `unlock-object` searches its list from the
;; most recently locked object.

(require ffi/unsafe/vm)

(define regions? (custodian-memory-accounting-available? 'region))

(module+ test
  (cond
    [(not regions?)
     (printf "memory-region-remset: skipped, no memory regions on ~a\n" (system-type 'vm))]
    [else
     (define make-memory-region-custodian
       (dynamic-require ''#%kernel 'make-memory-region-custodian))
     (define call-with-memory-region
       (dynamic-require ''#%kernel 'call-with-memory-region))
     (define region-stats (vm-eval '(foreign-procedure "(cs)region_stats" (unsigned-32) scheme-object)))
     (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
     (define chez-collect (vm-eval '(lambda (g mn mx) (collect g mn mx))))
     (define lock (vm-eval 'lock-object))
     (define unlock (vm-eval 'unlock-object))
     (define c (make-memory-region-custodian))
     (custodian-limit-memory c (* 1024 1024 1024))
     (define r (call-with-memory-region c allocation-region))
     (define x (call-with-memory-region c (lambda () (vector 'region-object))))
     (define hosts (for/list ([i 200000]) (cons x i)))
     (collect-garbage)
     (define cards-before (vector-ref (region-stats r) 4))
     (for ([h (in-list hosts)]) (lock h))
     (for ([h (in-list (reverse hosts))]) (unlock h))
     (set! hosts #f)
     (chez-collect 1 1 2)
     (chez-collect 2 1 3)
     (define cards-after (vector-ref (region-stats r) 4))
     (custodian-shutdown-all c)
     (unless (> cards-before 100)
       (error 'memory-region-remset "host cards were not remembered: ~a" cards-before))
     ;; before the fix, about as many cards stayed as there were before;
     ;; after it, a few dozen
     (unless (< (* 10 cards-after) cards-before)
       (error 'memory-region-remset "cards of released marked segments kept: ~a of ~a"
              cards-after cards-before))
     (printf "memory-region-remset: ~a of ~a cards left\n" cards-after cards-before)]))
