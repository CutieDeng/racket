;; Memory regions (see "region-gc.design.md" and
;; "region-gc.architecture.md" at the top of the Racket tree): segments
;; that a thread acquires while a region is its allocation region count
;; toward that region, and a collection keeps objects in their region.
;; Regions form a tree, and a region's bytes include its subregions'.
;;
;; This file is the component that keeps regions for Racket: outside of
;; it, a region is a handle or 0 for none. Region numbers are reused:
;; when a handle is unreachable, nothing can allocate in its region or
;; ask about it any more, so its number is released, and the collection
;; after that frees it, giving the region's remaining objects to the
;; nearest region above it. A subregion's handle keeps its parent's
;; handle. Collections of regions are driven by "memory.ss".

(define-record-type (memory-region create-memory-region memory-region?)
  (fields id parent)
  (sealed #t))

;; Computation: a handle or 0 to a region number
(define (region-id r) (if (eqv? r 0) 0 (memory-region-id r)))

(define region-new (foreign-procedure "(cs)region_new" (unsigned-32) unsigned-32))
(define region-release (foreign-procedure "(cs)region_release" (unsigned-32) void))
(define region-bytes (foreign-procedure "(cs)region_bytes" (unsigned-32) uptr))
(define set-allocation-region-id! (foreign-procedure "(cs)set_allocation_region" (unsigned-32) void))
(define set-region-limit! (foreign-procedure "(cs)set_region_limit" (unsigned-32 uptr) void))
(define the-region-guardian (make-guardian))

(define (make-memory-region parent)
  (let ([r (create-memory-region (region-new (region-id parent)) parent)])
    (the-region-guardian r)
    r))

(define (memory-region-bytes r) (if (eqv? r 0) 0 (region-bytes (memory-region-id r))))

(define (set-allocation-region! r) (set-allocation-region-id! (region-id r)))

;; Setting a limit that the region is already over requests a
;; collection (see "region-driver.c" in Chez Scheme)
(define (set-memory-region-limit! r bytes)
  (unless (eqv? r 0) (set-region-limit! (memory-region-id r) bytes)))

;; After a collection, while the other threads are stopped
(define (poll-region-guardian)
  (let ([r (the-region-guardian)])
    (when r
      (region-release (memory-region-id r))
      (poll-region-guardian))))

;; Regions whose custodian was shut down: the next collection collects
;; each, which frees their segments that nothing refers to, instead of
;; waiting for a major collection (see the collect-request handler in
;; "memory.ss"). The list holds the handles, which keeps their numbers
;; from being released and reused meanwhile. Any thread may add.
(define ended-regions (box '()))
(define fire-collector (foreign-procedure "(cs)fire_collector" () void))
(define (memory-region-ended! r)
  (unless (eqv? r 0)
    (let loop ()
      (let ([l (unbox ended-regions)])
        (unless (#%box-cas! ended-regions l (cons r l))
          (loop))))
    (fire-collector)))
;; In the collect-request handler: the ended regions' handles, oldest
;; first; the caller keeps them until it has collected all of them
(define (take-ended-regions!)
  (let loop ()
    (let ([l (unbox ended-regions)])
      (if (#%box-cas! ended-regions l '())
          (reverse l)
          (loop)))))

;; For `dump-memory-stats`: a list of (id . #(parent bytes phantom-bytes
;; limit remembered-cards remembered-objects)), one for each live region
(define region-stats (foreign-procedure "(cs)region_stats" (unsigned-32) scheme-object))
(define region-high-water (foreign-procedure "(cs)region_high_water" () unsigned-32))
(define (memory-region-stats)
  (let ([n (region-high-water)])
    (let loop ([r 1])
      (cond
        [(>= r n) '()]
        [(region-stats r) => (lambda (v) (cons (cons r v) (loop (add1 r))))]
        [else (loop (add1 r))]))))

;; The region table's flags, for the collect-request handler
(define regions-over? (foreign-procedure "(cs)regions_over" () boolean))
(define refresh-regions-over! (foreign-procedure "(cs)refresh_regions_over" () void))
(define first-region-over (foreign-procedure "(cs)first_region_over" () unsigned-32))
