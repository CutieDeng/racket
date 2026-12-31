#lang racket/base
;; Stress test for memory regions (see `make-memory-region-custodian`):
;; random objects of every kind are made in K regions (some of them
;; subregions) and stored across regions, in host objects, and on region
;; threads' stacks; regions are shut down, and in the second mode
;; replaced by new ones, which reuse freed region numbers; collections
;; of all kinds happen along the way, including region-local ones,
;; those that a region's limit triggers, and ones that keep generation 0
;; in generation 0. About half of the regions have a limit that they do
;; not reach; while no live region has a limit, collections keep no
;; remembered sets and region-local collections are refused, so runs
;; also go back and forth between those states. After each major or
;; region-local collection, every stored object is checked.
;;
;; Usage: racket memory-region-stress.rkt [<runs> [<steps>]]
;; runs each mode with K = 4 and K = 8 for seeds 1 to <runs> (default
;; 2), with <steps> steps each (default 6000).

(require ffi/unsafe/vm)

;; The memory-region and pausing custodian primitives exist only in
;; the CS implementation; they are looked up dynamically so that this
;; module compiles on every implementation, and the tests run where
;; the primitives are present.
(define regions? (custodian-memory-accounting-available? 'region))
(define-syntax-rule (define-cs-primitives id ...)
  (define-values (id ...)
    (values (dynamic-require ''#%kernel 'id
                             (lambda () (lambda args (error 'id "not available on this implementation"))))
            ...)))
(define-cs-primitives make-memory-region-custodian call-with-memory-region)

(define collect-region (and regions? (vm-eval '($primitive $collect-region))))
(define allocation-region (and regions? (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32))))
(define regions-live (and regions? (vm-eval '(foreign-procedure "(cs)regions_live" () unsigned-32))))
;; a collection whose copies of generation 0 stay in generation 0, the
;; only one that leaves remembered objects there
(define collect-into-gen0 (and regions? (vm-eval '(lambda () (collect 0 0)))))
(define (region-number c) (call-with-memory-region c allocation-region))

;; region-local collections done and refused
(define region-gcs 0)
(define region-gcs-refused 0)
(define (collect-region/count r)
  (if (collect-region r)
      (set! region-gcs (add1 region-gcs))
      (set! region-gcs-refused (add1 region-gcs-refused))))

;; a region custodian, half the time with a limit that it does not reach
(define (make-region-custodian [parent #f])
  (define c (if parent (make-memory-region-custodian parent) (make-memory-region-custodian)))
  (when (zero? (random 2)) (custodian-limit-memory c (* 4096 MB)))
  c)

(define MB (* 1024 1024))
(define N 64) ; slots per container

;; A thing tagged with `tag`, of a random kind
(define (make-thing tag will-ex)
  (case (random 9)
    [(0) (for/list ([i (+ 1 (random 40))]) (cons tag i))]
    [(1) (make-vector (+ 1 (random 100)) tag)]
    [(2) (string->bytes/utf-8 (make-string (+ 1 (random 300)) (integer->char (+ 65 (modulo tag 26)))))]
    [(3) (let ([k (list tag)]) (vector 'weak k (make-weak-box k)))]
    [(4) (let ([k (list tag)]) (vector 'eph k (make-ephemeron k (list tag 'v))))]
    [(5) (let ([h (make-hasheq)]) (for ([i 4]) (hash-set! h (list i) (list tag i))) (vector 'hash h))]
    [(6) (vector 'sym (string->symbol (format "region-stress-~a" tag)) tag)]
    [(7) (vector 'proc (eval `(lambda (x) (+ x ,tag)) (make-base-namespace)) tag)]
    [else (let ([b (box (list tag))]) (will-register will-ex b void) (vector 'will b tag))]))

(define (thing-ok? t tag)
  (cond
    [(pair? t) (for/and ([p t] [i (in-naturals)]) (and (eqv? (car p) tag) (eqv? (cdr p) i)))]
    [(bytes? t) (for/and ([b t]) (= b (+ 65 (modulo tag 26))))]
    [(and (vector? t) (positive? (vector-length t)) (symbol? (vector-ref t 0)))
     (case (vector-ref t 0)
       [(weak) (eq? (weak-box-value (vector-ref t 2)) (vector-ref t 1))]
       [(eph) (equal? (ephemeron-value (vector-ref t 2) #f (vector-ref t 1)) (list tag 'v))]
       [(hash) (for/and ([(k v) (in-hash (vector-ref t 1))]) (equal? v (list tag (car k))))]
       [(sym) (and (eq? (vector-ref t 1) (string->symbol (format "region-stress-~a" tag)))
                   (eqv? (vector-ref t 2) tag))]
       [(proc) (= ((vector-ref t 1) 1) (+ 1 tag))]
       [(will) (equal? (unbox (vector-ref t 1)) (list tag))]
       [else #f])]
    [(vector? t) (for/and ([x (in-vector t)]) (eqv? x tag))]
    [else #f]))

;; One run; `replace?` replaces ended regions with new ones. Raises an
;; exception when a stored thing is damaged.
(define (run seed K steps replace?)
  (random-seed seed)
  (define (where) (format "seed ~a, K ~a, ~a" seed K (if replace? "replacing" "destroying")))
  (define custs (make-vector K #f))
  (for ([i K])
    (vector-set! custs i
                 (if (and (> i 0) (zero? (random 2)))
                     (make-region-custodian (vector-ref custs (random i)))
                     (make-region-custodian))))
  (define numbers (for/vector ([c (in-vector custs)]) (region-number c)))
  (define (alive? i) (not (custodian-shut-down? (vector-ref custs i))))
  ;; each region's container is allocated in the region
  (define containers (for/vector ([c (in-vector custs)])
                       (call-with-memory-region c (lambda () (make-vector N #f)))))
  (define host (make-vector N #f))
  (define host-table (make-hasheq))
  (define will-ex (make-will-executor))
  ;; a region thread per region that keeps a thing on its stack
  (define keepers (make-vector K #f))
  ;; the first region gets a limit 3 MB above its use, and garbage made
  ;; there now and then sends it over, so the collect handler collects it
  (collect-garbage)
  (custodian-limit-memory (vector-ref custs 0) (+ (current-memory-use (vector-ref custs 0)) (* 3 MB)))
  (define garbage #f)
  (define (check-all at)
    (define bad 0)
    (define (check e) (when e (unless (thing-ok? (cdr e) (car e)) (set! bad (add1 bad)))))
    (for ([v (in-vector containers)]) (for ([e (in-vector v)]) (check e)))
    (for ([e (in-vector host)]) (check e))
    ;; the keys are objects allocated in a region, so a lookup here
    ;; also checks that a collection left the table hashed on their
    ;; addresses in a state where they can be found
    (for ([k (in-list (hash-keys host-table))])
      (unless (eqv? (hash-ref host-table k #f) (car k)) (set! bad (add1 bad)))
      (check k))
    (for ([k (in-vector keepers)]) (when k (check (unbox (car k)))))
    (unless (zero? bad)
      (error 'memory-region-stress "~a: ~a damaged at ~a" (where) bad at)))
  (for ([step steps])
    (define from (random K))
    (define tag (+ (* step 1000) (random 1000)))
    (define thing
      (if (alive? from)
          (call-with-memory-region (vector-ref custs from) (lambda () (cons tag (make-thing tag will-ex))))
          (cons tag (make-thing tag will-ex))))
    (case (random 5)
      [(0) (vector-set! host (random N) thing)]
      [(1) (when (> (hash-count host-table) 64) (hash-clear! host-table))
           (hash-set! host-table thing (car thing))]
      [(2)
       (define r (random K))
       (when (alive? r)
         (define old (vector-ref keepers r))
         (when old (kill-thread (cdr old)))
         (define bx (box thing))
         (define ch (make-channel))
         (define t (parameterize ([current-custodian (vector-ref custs r)])
                     (thread (lambda () (define x (unbox bx)) (channel-put ch 'ok) (sync never-evt) x))))
         (channel-get ch)
         (vector-set! keepers r (cons bx t)))]
      [else (vector-set! (vector-ref containers (random K)) (random N) thing)])
    (when (zero? (random 3)) (vector-set! (vector-ref containers (random K)) (random N) #f))
    (when (zero? (random 3)) (vector-set! host (random N) #f))
    (set! garbage #f)
    (when (and (zero? (random 20)) (alive? 0))
      (set! garbage (call-with-memory-region (vector-ref custs 0) (lambda () (make-bytes (* 64 1024))))))
    ;; shut a region down (with its subregions); half the time its
    ;; container is dropped, while other regions still refer to its things
    (when (zero? (random (if replace? 300 1500)))
      (define r (random K))
      (when (alive? r)
        (custodian-shutdown-all (vector-ref custs r))
        (for ([i K]) (unless (alive? i)
                       (vector-set! keepers i #f)
                       (when (zero? (random 2))
                         (vector-set! containers i (make-vector N #f)))))))
    ;; replace an ended region, other than the limited one, with a new
    ;; one that is a subregion of a random live region or of none
    (when (and replace? (zero? (random 50)))
      (define r (+ 1 (random (sub1 K))))
      (unless (alive? r)
        (define live (for/list ([i K] #:when (alive? i)) i))
        (define p (and (pair? live) (zero? (random 2)) (list-ref live (random (length live)))))
        (vector-set! custs r (if p
                                 (make-region-custodian (vector-ref custs p))
                                 (make-region-custodian)))
        (vector-set! numbers r (region-number (vector-ref custs r)))
        (vector-set! containers r (call-with-memory-region (vector-ref custs r) (lambda () (make-vector N #f))))))
    (case (random 400)
      [(0) (collect-garbage) (check-all step)]
      [(1 2) (collect-garbage 'minor)]
      [(3 4) (collect-into-gen0)]
      [(5 6 7 8 9 10) (collect-region/count (vector-ref numbers (random K))) (check-all step)]
      [else (void)])
    (will-try-execute will-ex))
  (collect-garbage)
  (check-all 'end)
  (for ([r (in-vector numbers)]) (collect-region/count r))
  (check-all 'after-region-collections)
  (collect-garbage)
  (collect-garbage)
  (check-all 'final)
  (for ([k (in-vector keepers)]) (when k (kill-thread (cdr k))))
  (for ([c (in-vector custs)]) (custodian-shutdown-all c)))

(define (run-all runs steps)
  (collect-garbage)
  (define live0 (regions-live))
  (for* ([replace? '(#f #t)] [K '(4 8)] [seed (in-range 1 (add1 runs))])
    (run seed K steps replace?))
  ;; every region of the runs has ended
  (collect-garbage)
  (collect-garbage)
  (unless (= (regions-live) live0)
    (error 'memory-region-stress "~a regions left, ~a before" (regions-live) live0))
  (printf "memory-region-stress: ~a runs passed; region-local collections ~a, refused ~a\n"
          (* 2 2 runs) region-gcs region-gcs-refused))

(define (skip!)
  (printf "memory-region-stress: skipped, no memory regions on ~a\n" (system-type 'vm)))

(module+ test
  (if regions?
      (run-all 2 6000)
      (skip!)))

(module+ main
  (define args (current-command-line-arguments))
  (if regions?
      (run-all (if (> (vector-length args) 0) (string->number (vector-ref args 0)) 2)
               (if (> (vector-length args) 1) (string->number (vector-ref args 1)) 6000))
      (skip!)))
