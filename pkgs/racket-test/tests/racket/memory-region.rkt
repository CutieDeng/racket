#lang racket/base
;; Memory regions (`make-memory-region-custodian`): memory that a
;; region's threads and futures allocate is counted where it was
;; allocated, collections keep it there, and `current-memory-use`
;; reports it without a collection.

(require racket/future
         racket/set
         racket/swisstable
         ffi/unsafe/vm)

;; The memory-region and pausing custodian primitives exist only in
;; the CS implementation; they are looked up dynamically so that this
;; module compiles on every implementation, and each test below runs
;; only where regions are available. The definitions stay at module
;; level, as the tests depend on where their data is reachable from.
(define regions? (custodian-memory-accounting-available? 'region))
(define-syntax-rule (define-cs-primitives id ...)
  (define-values (id ...)
    (values (dynamic-require ''#%kernel 'id
                             (lambda () (lambda args (error 'id "not available on this implementation"))))
            ...)))
(define-cs-primitives make-memory-region-custodian call-with-memory-region
  custodian-limit-evt custodian-resume-all custodian-set-memory-limit!
  custodian-shutdown-reason custodian-suspended?)

(define MB (* 1024 1024))
(define errors 0)

(define (gc!) (collect-garbage) (collect-garbage))

(define-syntax-rule (check what expr)
  (unless expr
    (set! errors (add1 errors))
    (eprintf "FAIL: ~a: ~s\n" what 'expr)))

(define (mb n) (/ (round (* 10 (/ n MB))) 10.0))

;; `n` vectors of 128 words (1 KB each on 64-bit), kept
(define (allocate-kb n)
  (for/list ([i n]) (make-vector 128 i)))

(define (in-thread c thunk)
  (define result #f)
  (thread-wait (parameterize ([current-custodian c])
                 (thread (lambda () (set! result (thunk))))))
  result)

(define word-bytes (if (fixnum? (expt 2 40)) 8 4))
(define vector-kb (/ (* 129 word-bytes) 1024))

;; ----------------------------------------
;; A thread's allocation is counted in its custodian's region, and the
;; count follows the live data across collections

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (check "fresh region is empty" (< (current-memory-use c) MB))
  (define data (in-thread c (lambda () (allocate-kb 10240))))
  (define data-bytes (* 10240 vector-kb 1024))
  (define after (current-memory-use c))
  (check "allocation counted" (>= after data-bytes))
  (check "allocation counted closely" (< after (* 1.3 data-bytes)))
  (gc!)
  (define after-gc (current-memory-use c))
  (check "live data stays in its region" (>= after-gc data-bytes))
  (check "live data stays in its region closely" (< after-gc (* 1.1 data-bytes)))
  (check "data intact" (for/and ([v (in-list data)] [i (in-naturals)])
                         (eqv? (vector-ref v 127) i)))
  (set! data #f)
  (gc!)
  (check "dropped data leaves its region" (< (current-memory-use c) MB))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Subordinate custodians share the region, unless they have their own,
;; which counts toward the parent's total

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define sub (make-custodian c))
  (define own (make-memory-region-custodian c))
  (define d1 (in-thread sub (lambda () (allocate-kb 4096))))
  (define d2 (in-thread own (lambda () (allocate-kb 2048))))
  (gc!)
  (define d1-bytes (* 4096 vector-kb 1024))
  (define d2-bytes (* 2048 vector-kb 1024))
  (define own-use (current-memory-use own))
  (define c-use (current-memory-use c))
  (check "own region counts its own" (and (>= own-use d2-bytes) (< own-use (* 1.1 d2-bytes))))
  (check "parent counts both" (and (>= c-use (+ d1-bytes d2-bytes))
                                   (< c-use (* 1.1 (+ d1-bytes d2-bytes)))))
  (check "data intact" (and (= (length d1) 4096) (= (length d2) 2048)))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Threads of several regions that take turns on the scheduler each get
;; their own allocation counted

(when regions?
(let ()
  (define cs (for/list ([i 4]) (make-memory-region-custodian)))
  (define results (make-vector 4 #f))
  (define ts
    (for/list ([c (in-list cs)] [j (in-naturals)])
      (parameterize ([current-custodian c])
        (thread (lambda ()
                  (vector-set! results j
                               (for/fold ([l '()]) ([i 100000])
                                 (when (zero? (modulo i 1000)) (sleep 0))
                                 (cons i l))))))))
  (for-each thread-wait ts)
  (gc!)
  (define pair-bytes (* 100000 2 word-bytes))
  (for ([c (in-list cs)] [j (in-naturals)])
    (define use (current-memory-use c))
    (check (format "interleaved region ~a" j)
           (and (>= use pair-bytes) (< use (* 1.2 pair-bytes))))
    (check "list intact" (= (length (vector-ref results j)) 100000)))
  (for-each custodian-shutdown-all cs)))

;; ----------------------------------------
;; Data that only the current thread's running stack keeps stays where
;; it was allocated: a running stack is a root, and roots do not claim
;; objects

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define data (in-thread c (lambda () (allocate-kb 4096))))
  (gc!)
  (check "data kept by others stays in the region"
         (>= (current-memory-use c) (* 4096 vector-kb 1024)))
  (check "data intact" (= (length data) 4096))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; A major collection moves an object that is reachable only through
;; another region's objects to that region; an earlier region (higher
;; in the custodian tree) takes first. Objects in no region never claim
;; a region's objects, so code cannot shed its data onto the host by
;; storing it in an object that the host allocated.

(define blocked-threads '()) ; keeps blocked threads reachable

;; a thread under `c` that keeps `v` while it is blocked
(define (hold-in c v)
  (define ch (make-channel))
  (define done (make-semaphore))
  (define t (parameterize ([current-custodian c])
              (thread (lambda ()
                        (define d (channel-get ch))
                        (semaphore-post done)
                        (sync never-evt)
                        (length d)))))
  (set! blocked-threads (cons t blocked-threads))
  (channel-put ch v)
  (semaphore-wait done))

(define host-box (box #f))

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define data-bytes (* 8192 vector-kb 1024))
  (hold-in c (allocate-kb 8192))
  (gc!)
  (check "host data kept by a region moves to it" (>= (current-memory-use c) data-bytes))
  (custodian-shutdown-all c)))

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (set-box! host-box (in-thread c (lambda () (allocate-kb 8192))))
  (check "region data before a collection" (>= (current-memory-use c) (* 8192 vector-kb 1024)))
  (gc!)
  (check "region data kept by the host stays" (>= (current-memory-use c) (* 8192 vector-kb 1024)))
  (check "kept data intact" (= (length (unbox host-box)) 8192))
  (set-box! host-box #f)
  (custodian-shutdown-all c)))

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define d (in-thread c (lambda () (allocate-kb 8192))))
  (hold-in c d)
  (set-box! host-box d)
  (set! d #f)
  (gc!)
  (check "data kept by its region and the host stays" (>= (current-memory-use c) (* 8192 vector-kb 1024)))
  (set-box! host-box #f)
  (custodian-shutdown-all c)))

(when regions?
(let ()
  ;; data of one region kept only by another region moves there
  (define b (make-memory-region-custodian))
  (define c (make-memory-region-custodian))
  (define d (in-thread c (lambda () (allocate-kb 8192))))
  (hold-in b d)
  (set! d #f)
  (gc!)
  (check "region data kept only by another region moves to it" (>= (current-memory-use b) (* 8192 vector-kb 1024)))
  (check "and leaves its region" (< (current-memory-use c) MB))
  (custodian-shutdown-all b)
  (custodian-shutdown-all c)))

(when regions?
(let ()
  (define b (make-memory-region-custodian))
  (define c (make-memory-region-custodian))
  (define data (allocate-kb 8192))
  (hold-in c data)
  (hold-in b data)
  (set! data #f)
  (gc!)
  (check "the earlier region takes shared data" (>= (current-memory-use b) (* 8192 vector-kb 1024)))
  (check "the later region does not" (< (current-memory-use c) MB))
  (custodian-shutdown-all b)
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Code compiled in a region that refers, through its relocations, to
;; structures allocated outside any region: a collection relocates
;; those references through a copy in C memory, so it must not defer
;; them to a later round of a transfer

(when regions?
(let ()
  (struct pt (x y))
  (define ns (make-base-namespace))
  (define host-data (for/list ([i 200]) (pt i (list i))))
  (define c (make-memory-region-custodian))
  (define procs
    (call-with-memory-region
     c
     (lambda ()
       (for/list ([d (in-list host-data)])
         (eval `(lambda () (quote ,d)) ns)))))
  (define (intact?)
    (for/and ([p (in-list procs)] [d (in-list host-data)] [i (in-naturals)])
      (and (eq? (p) d) (equal? (pt-y (p)) (list i)))))
  (check "code refers to host structures" (intact?))
  (for ([i 4]) (collect-garbage))
  (check "code still refers to host structures after majors" (intact?))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Memory that only C refers to, allocated by code running in a region
;; for objects of older generations outside the region: the list bits
;; of a host segment (set by `list?`) and the symbol-table buckets of
;; old gensyms (made by forcing their unique names). A region-local
;; collection of the region must not free them. The region has a limit
;; that it does not reach, since collections keep the remembered sets
;; that a region-local collection needs only while a region has one.

(when regions?
(let ()
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (define make-gensym (vm-eval '(lambda () (($primitive gensym)))))
  (define unique-name (vm-eval '(lambda (g) (($primitive gensym->unique-string) g))))
  (for ([round 3])
    (define host (for/list ([i 2000]) (for/list ([j 50]) j)))
    (define gs (for/vector ([i 3000]) (make-gensym)))
    (define c (make-memory-region-custodian))
    (custodian-limit-memory c (* 1024 MB))
    (gc!)
    (define r (call-with-memory-region c allocation-region))
    (define n (call-with-memory-region
               c
               (lambda () (for/sum ([l (in-list host)]) (if (list? l) 1 0)))))
    (define names (call-with-memory-region
                   c
                   (lambda () (for/vector ([g (in-vector gs)]) (unique-name g)))))
    (call-with-memory-region c (lambda () (for ([i 20000]) (exact->inexact i))))
    (check "region-local collection" (collect-region r))
    (collect-region r)
    (custodian-shutdown-all c)
    (for ([i 200]) (make-bytes 100000 7))
    (gc!)
    (check "list? in a region" (= n 2000))
    (check "list? after a region-local collection"
           (for/and ([l (in-list host)]) (list? l)))
    (check "gensym names after a region-local collection"
           (for/and ([g (in-vector gs)] [n (in-vector names)])
             (equal? (unique-name g) n))))))

;; ----------------------------------------
;; Host closures in an older generation that refer to a region's
;; objects through all of their free variables, and a region-local
;; collection of those objects: every variable refers to its object
;; afterward, when the closures' segments were marked in place by a
;; major collection (a locked closure in each segment makes it so), and
;; when the closures are locked themselves (locked young objects stay
;; where they were allocated). A region-local collection marks the
;; region's older objects where they are, so the objects do not move
;; (see `REGION_GC_KEEPS_WEAK` in "gc.c"); it moved them before that,
;; and the closures' variables had to be updated

(when regions?
(for ([locked '(one-per-segment all)])
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (define lock (vm-eval 'lock-object))
  (define unlock (vm-eval 'unlock-object))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 MB))
  (define r (call-with-memory-region c allocation-region))
  (define n 20000)
  (define xs (call-with-memory-region c (lambda () (for/vector ([i n]) (vector i)))))
  (define (x i) (vector-ref xs (modulo i n)))
  (define ks
    (for/list ([i n])
      (let ([x0 (x i)] [x1 (x (+ i 1))] [x2 (x (+ i 2))] [x3 (x (+ i 3))]
            [x4 (x (+ i 4))] [x5 (x (+ i 5))] [x6 (x (+ i 6))] [x7 (x (+ i 7))])
        (lambda (j)
          (case j [(0) x0] [(1) x1] [(2) x2] [(3) x3] [(4) x4] [(5) x5] [(6) x6] [else x7])))))
  (define (locked? i) (or (eq? locked 'all) (zero? (modulo i 50))))
  (when (eq? locked 'all)
    (for ([k (in-list ks)]) (lock k)))
  (collect-garbage)
  (when (eq? locked 'one-per-segment)
    (for ([k (in-list ks)] [i (in-naturals)] #:when (locked? i)) (lock k)))
  (for ([i 2]) (collect-garbage))
  (check "region-local collection of the region objects" (collect-region r))
  (check (format "every free variable refers to its object, ~a locked" locked)
         (for/and ([k (in-list ks)] [i (in-naturals)])
           (for/and ([j 8]) (eq? (k j) (x (+ i j))))))
  (for ([k (in-list ks)] [i (in-naturals)] #:when (locked? i)) (unlock k))
  (gc!)
  (check (format "the objects after a major collection, ~a locked" locked)
         (for/and ([k (in-list ks)] [i (in-naturals)])
           (for/and ([j 8]) (eqv? (vector-ref (k j) 0) (modulo (+ i j) n)))))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Structures that hash on an object's address, with the keys in a
;; region and the structures outside it: a region-local collection
;; must leave every one of them as a collection of generation 0 leaves
;; it, since nothing repairs them afterward. The tlc of such a key (an
;; `eq` hashtable's entry, see "gc.c") is an object that a
;; region-local collection need not visit, so it cannot be registered
;; for rehashing; the collection marks the region's older objects
;; where they are instead, and keeps a weak referent of theirs (see
;; `REGION_GC_KEEPS_WEAK` in "gc.c"). `eq-hash-code` is here because
;; every other structure that hashes on an address goes through it:
;; immutable `hasheq`, `seteq`, the swisstables, and `equal?`-based
;; tables with opaque keys.

(when regions?
(let ()
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (struct opaque (i))
  (define n 20000)
  ;; `trigger` asks for a region-local collection: `primitive` calls
  ;; the collector, `ended` only shuts the custodian down, which asks
  ;; for one through the collect-request handler
  (define (run trigger)
    (define c (make-memory-region-custodian))
    ;; collections keep the remembered sets that a region-local
    ;; collection needs only while a region has a limit
    (custodian-limit-memory c (* 1024 MB))
    (define r (call-with-memory-region c allocation-region))
    (define keys (call-with-memory-region c (lambda () (for/vector ([i n]) (opaque i)))))
    (define codes (for/vector ([k (in-vector keys)]) (eq-hash-code k)))
    (define tables
      (list (cons 'hasheq (make-hasheq))
            (cons 'hasheqv (make-hasheqv))
            (cons 'hash (make-hash))
            (cons 'weak-hasheq (make-weak-hasheq))
            (cons 'weak-hasheqv (make-weak-hasheqv))
            (cons 'weak-hash (make-weak-hash))
            (cons 'ephemeron-hasheq (make-ephemeron-hasheq))
            (cons 'ephemeron-hash (make-ephemeron-hash))))
    (for ([t (in-list tables)])
      (for ([k (in-vector keys)] [i (in-naturals)]) (hash-set! (cdr t) k i)))
    (define swisstables
      (list (cons 'swisstable-eq (make-swisstable-eq))
            (cons 'swisstable-weak-eq (make-swisstable-weak-eq))))
    (for ([t (in-list swisstables)])
      (for ([k (in-vector keys)] [i (in-naturals)]) (swisstable-set! (cdr t) k i)))
    (define immutable (for/hasheq ([k (in-vector keys)] [i (in-naturals)]) (values k i)))
    (define a-set (for/seteq ([k (in-vector keys)]) k))
    (define (intact? what)
      (for ([t (in-list tables)])
        (define h (cdr t))
        (check (format "~a found, ~a, ~a" (car t) trigger what)
               (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (hash-ref h k #f) i)))
        (check (format "~a count, ~a, ~a" (car t) trigger what) (= (hash-count h) n))
        (check (format "~a iteration, ~a, ~a" (car t) trigger what)
               (= n (for/sum ([(k v) (in-hash h)]) 1)))
        (check (format "~a iteration agrees with lookup, ~a, ~a" (car t) trigger what)
               (for/and ([(k v) (in-hash h)]) (eqv? (hash-ref h k #f) v))))
      (for ([t (in-list swisstables)])
        (define h (cdr t))
        (check (format "~a found, ~a, ~a" (car t) trigger what)
               (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (swisstable-ref h k #f) i)))
        (check (format "~a count, ~a, ~a" (car t) trigger what) (= (swisstable-count h) n))
        (check (format "~a iteration, ~a, ~a" (car t) trigger what)
               (= n (length (swisstable-keys h)))))
      (check (format "immutable hasheq found, ~a, ~a" trigger what)
             (and (= (hash-count immutable) n)
                  (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (hash-ref immutable k #f) i))))
      (check (format "seteq found, ~a, ~a" trigger what)
             (and (= (set-count a-set) n)
                  (for/and ([k (in-vector keys)]) (set-member? a-set k))))
      (check (format "eq-hash-code unchanged, ~a, ~a" trigger what)
             (for/and ([k (in-vector keys)] [c (in-vector codes)]) (eqv? (eq-hash-code k) c))))
    (gc!)
    (intact? "before")
    (case trigger
      [(primitive) (check "region-local collection of the keys" (collect-region r))]
      [(ended) (custodian-shutdown-all c)
               ;; the shutdown asks for a collection; allocation serves it
               (for ([i 1000]) (make-bytes 10000))])
    (intact? "after a region-local collection")
    ;; a write of a key that is there must not make a second entry
    (let ([h (cdr (assq 'hasheq tables))])
      (for ([k (in-vector keys)] [i (in-naturals)]) (hash-set! h k (- -1 i)))
      (check (format "no second entry for a key written again, ~a" trigger) (= (hash-count h) n))
      (check (format "the value written again is the value read back, ~a" trigger)
             (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (hash-ref h k #f) (- -1 i))))
      (for ([k (in-vector keys)] [i (in-naturals)]) (hash-set! h k i)))
    ;; and a removed key must be gone
    (let ([h (cdr (assq 'hasheqv tables))])
      (for ([k (in-vector keys)]) (hash-remove! h k))
      (check (format "keys removed after a region-local collection, ~a" trigger)
             (and (zero? (hash-count h)) (for/and ([k (in-vector keys)]) (not (hash-ref h k #f)))))
      (for ([k (in-vector keys)] [i (in-naturals)]) (hash-set! h k i)))
    (gc!)
    (intact? "after a major collection")
    (unless (eq? trigger 'ended) (custodian-shutdown-all c)))
  (run 'primitive)
  (run 'ended)))

;; ----------------------------------------
;; A weak table whose keys in a region die: the region-local
;; collection keeps them, since nothing would drop them from the table
;; or take them off its count, and the next major collection drops
;; them, with the count following

(when regions?
(let ()
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (define n 20000)
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 MB))
  (define r (call-with-memory-region c allocation-region))
  (define keys (call-with-memory-region c (lambda () (for/vector ([i n]) (box i)))))
  (define tables (list (cons 'weak (make-weak-hasheq))
                       (cons 'ephemeron (make-ephemeron-hasheq))))
  (for ([t (in-list tables)])
    (for ([k (in-vector keys)] [i (in-naturals)]) (hash-set! (cdr t) k i)))
  (gc!)
  (for ([i (in-range 0 n 2)]) (vector-set! keys i #f))
  (check "region-local collection with dead keys" (collect-region r))
  (define (consistent? what [live #f])
    (for ([t (in-list tables)])
      (define h (cdr t))
      (check (format "a ~a table counts what it delivers, ~a" (car t) what)
             (= (hash-count h) (for/sum ([(k v) (in-hash h)]) 1)))
      (check (format "the live keys of a ~a table are found, ~a" (car t) what)
             (for/and ([k (in-vector keys)] [i (in-naturals)])
               (or (not k) (eqv? (hash-ref h k #f) i))))
      (when live
        (check (format "a ~a table has only the live keys, ~a" (car t) what)
               (= (hash-count h) live)))))
  (consistent? "after a region-local collection")
  (gc!)
  (consistent? "after a major collection" (/ n 2))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; The same, on the path that an application takes without asking for
;; anything: a region whose own allocation goes over its limit, with
;; the keys of the tables already in a generation that a region-local
;; collection does not collect by generation. Nothing here calls the
;; collector; the collect-request handler asks for a region-local
;; collection when a region is over its limit (see
;; `collect-request-handler` in "racket/src/cs/rumble/memory.ss"), and
;; the handler's own log line says how many of those happened, so the
;; test cannot pass by never reaching the path. The limit is far
;; enough above the live data that each collection brings the region
;; back under it, which the check on the custodian states.

(when regions?
(let ()
  (struct opaque (i))
  (define n 20000)
  (define rounds 120)
  (define c (make-memory-region-custodian))
  (define keys (call-with-memory-region c (lambda () (for/vector ([i n]) (opaque i)))))
  (define codes (for/vector ([k (in-vector keys)]) (eq-hash-code k)))
  (define tables
    (list (cons 'hasheq (make-hasheq))
          (cons 'weak-hasheq (make-weak-hasheq))
          (cons 'ephemeron-hasheq (make-ephemeron-hasheq))))
  (for ([t (in-list tables)])
    (for ([k (in-vector keys)] [i (in-naturals)]) (hash-set! (cdr t) k i)))
  (define swiss (make-swisstable-eq))
  (for ([k (in-vector keys)] [i (in-naturals)]) (swisstable-set! swiss k i))
  (define immutable (for/hasheq ([k (in-vector keys)] [i (in-naturals)]) (values k i)))
  (define a-set (for/seteq ([k (in-vector keys)]) k))
  ;; count the region-local collections that the handler reports
  (define region-collections 0)
  (define gc-log (make-log-receiver (current-logger) 'debug 'GC))
  (define (count-collections!)
    (let loop ()
      (define m (sync/timeout 0 gc-log))
      (when m
        (when (regexp-match? #rx"; region " (vector-ref m 1))
          (set! region-collections (add1 region-collections)))
        (loop))))
  (define (intact? what)
    (for ([t (in-list tables)])
      (define h (cdr t))
      (check (format "~a found over the limit, ~a" (car t) what)
             (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (hash-ref h k #f) i)))
      (check (format "~a count over the limit, ~a" (car t) what) (= (hash-count h) n)))
    (check (format "swisstable found over the limit, ~a" what)
           (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (swisstable-ref swiss k #f) i)))
    (check (format "immutable hasheq found over the limit, ~a" what)
           (for/and ([k (in-vector keys)] [i (in-naturals)]) (eqv? (hash-ref immutable k #f) i)))
    (check (format "seteq found over the limit, ~a" what)
           (for/and ([k (in-vector keys)]) (set-member? a-set k)))
    (check (format "eq-hash-code unchanged over the limit, ~a" what)
           (for/and ([k (in-vector keys)] [c (in-vector codes)]) (eqv? (eq-hash-code k) c))))
  ;; the keys are promoted while the region has no limit, and the limit
  ;; is set afterward, since a collection keeps the remembered sets
  ;; that a region-local collection needs only while a region has one
  (gc!)
  (intact? "before the limit")
  (custodian-limit-memory c (+ (current-memory-use c) (* 4 MB)))
  (define garbage #f)
  (for ([i rounds])
    (set! garbage (call-with-memory-region c (lambda () (make-bytes MB 7))))
    (when (zero? (modulo i 25))
      (count-collections!)
      (intact? (format "round ~a" i))))
  (set! garbage #f)
  (count-collections!)
  (intact? "after the churn")
  (check "the limit asked for region-local collections" (positive? region-collections))
  (check "the region-local collections kept the region under its limit"
         (not (custodian-shut-down? c)))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Futures and parallel threads allocate in the region of their
;; custodian, whether a future runs in a worker or when touched

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define v (in-thread c (lambda ()
                           (touch (future (lambda () (make-vector (* 1024 1024) 0)))))))
  (gc!)
  (check "future's allocation counted" (>= (current-memory-use c) (* 1024 1024 word-bytes)))
  (check "future's result" (= (vector-length v) (* 1024 1024)))
  (custodian-shutdown-all c)))

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define result #f)
  (thread-wait (parameterize ([current-custodian c])
                 (thread #:pool 'own
                         (lambda () (set! result (allocate-kb 4096))))))
  (gc!)
  (check "parallel thread's allocation counted"
         (>= (current-memory-use c) (* 4096 vector-kb 1024)))
  (check "parallel thread's result" (= (length result) 4096))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Limits on a custodian with its own region are checked against the
;; region: acquiring a segment past the limit triggers a major
;; collection, and the limit fires if the region still reaches it

;; Runs `step` in a new thread under `c` until the thread stops or
;; `max-steps`; returns the number of steps done
(define (run-until-stopped c step max-steps)
  (define steps (box 0))
  (define t (parameterize ([current-custodian c])
              (thread (lambda ()
                        (let loop ()
                          (when (< (unbox steps) max-steps)
                            (step)
                            (set-box! steps (add1 (unbox steps)))
                            (loop)))))))
  (sync/timeout 30 t (custodian-limit-evt c))
  ;; let a pending shutdown or suspension finish
  (sync/timeout 0.1 t)
  (values (unbox steps) t))

(define (shutdown-run)
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 20 MB))
  (define kept '())
  (define-values (steps t)
    (run-until-stopped c (lambda () (set! kept (cons (make-vector 128 0) kept))) 1000000))
  (values c steps t))

(when regions?
(let ()
  (define-values (c steps t) (shutdown-run))
  (define kept-bytes (* steps vector-kb 1024))
  (check "limit shuts down" (custodian-shut-down? c))
  (check "limit reason" (eq? (custodian-shutdown-reason c) 'memory))
  ;; the region also holds the list's pairs, the thread's own data, and
  ;; the unused ends of segments, so the vectors alone stay below
  (check "limit reached" (>= kept-bytes (* 18 MB)))
  (check "limit overshoot" (< kept-bytes (* 21 MB)))
  (define-values (c2 steps2 t2) (shutdown-run))
  (check "limit point repeats" (< (abs (- steps steps2)) (quotient MB 1024)))))

(when regions?
(let ()
  ;; garbage does not reach the limit, since the triggered collection is major
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 20 MB))
  (define-values (steps t)
    (run-until-stopped c (lambda () (make-vector (* 16 1024) 0)) 3000)) ; 3000 x 128 KB
  (check "garbage is not over the limit" (not (custodian-shut-down? c)))
  (check "garbage run completes" (= steps 3000))
  (custodian-shutdown-all c)))

(when regions?
(let ()
  ;; near the limit, collections of the region are spaced out: with
  ;; phantom bytes keeping the region 1/64 of its limit under it, 32 MB
  ;; of garbage is collected after each 1/16 of the limit of growth
  ;; (about 16 times), not each time the region reaches the limit
  ;; again (about 70 times)
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 32 MB))
  (define ph (in-thread c (lambda () (make-phantom-bytes (- (* 32 MB) (quotient MB 2))))))
  (define receiver (make-log-receiver (current-logger) 'debug 'GC))
  (in-thread c (lambda () (for ([i 40000]) (make-vector 100 0))))
  (define n
    (let loop ([n 0])
      (define v (sync/timeout 0 receiver))
      (cond
        [(not v) n]
        [(regexp-match? #rx"; region " (vector-ref v 1)) (loop (add1 n))]
        [else (loop n)])))
  (check "region-local collections near the limit" (<= 4 n 32))
  (check "garbage near the limit is not over it" (not (custodian-shut-down? c)))
  (check "phantom bytes kept" (phantom-bytes? ph))
  (custodian-shutdown-all c)))

(when regions?
(let ()
  ;; a 'suspend limit suspends, and raising it lets the thread go on
  (define parent (make-custodian))
  (define c (parameterize ([current-custodian parent])
              (make-memory-region-custodian)))
  (parameterize ([current-custodian parent])
    (custodian-set-memory-limit! c (* 20 MB) 'suspend))
  (define kept '())
  (define-values (steps t)
    (run-until-stopped c (lambda () (set! kept (cons (make-vector 128 0) kept))) 40000))
  (check "suspend limit suspends" (custodian-suspended? c))
  (check "suspended thread is not done" (< steps 40000))
  (parameterize ([current-custodian parent])
    (custodian-set-memory-limit! c (* 100 MB) 'suspend)
    (custodian-resume-all c))
  (sync/timeout 30 t)
  (check "resumed thread finishes" (thread-dead? t))
  (check "resumed custodian is not shut down" (not (custodian-shut-down? c)))
  (custodian-shutdown-all parent)))

(when regions?
(let ()
  ;; a subregion counts toward the parent region's limit
  (define c (make-memory-region-custodian))
  (define sub (make-memory-region-custodian c))
  (custodian-limit-memory c (* 20 MB))
  (define kept '())
  (define-values (steps t)
    (run-until-stopped sub (lambda () (set! kept (cons (make-vector 128 0) kept))) 1000000))
  (check "subregion reaches parent's limit" (custodian-shut-down? c))
  (check "subregion shut down with parent" (custodian-shut-down? sub))
  (check "subregion limit point" (< (* steps vector-kb 1024) (* 21 MB)))))

;; ----------------------------------------
;; `call-with-memory-region` directs the current thread's allocation

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (define before (current-memory-use c))
  (define data (call-with-memory-region c (lambda () (allocate-kb 4096))))
  (define data-bytes (* 4096 vector-kb 1024))
  (gc!)
  (check "call-with-memory-region counts" (>= (- (current-memory-use c) before) data-bytes))
  (define after (current-memory-use c))
  (define more (allocate-kb 4096))
  (gc!)
  (check "allocation afterward is not counted" (< (- (current-memory-use c) after) MB))
  ;; an exception restores the region
  (with-handlers ([exn:fail? void])
    (call-with-memory-region c (lambda () (error "out"))))
  (define after-exn (current-memory-use c))
  (define more2 (allocate-kb 4096))
  (gc!)
  (check "allocation after an exception is not counted" (< (- (current-memory-use c) after-exn) MB))
  ;; results pass through
  (check "results" (equal? (call-with-values (lambda () (call-with-memory-region c (lambda () (values 1 2))))
                                             list)
                           '(1 2)))
  ;; a custodian cannot direct allocation to a region it does not manage
  (define sibling (make-memory-region-custodian))
  (define err (in-thread c (lambda ()
                             (with-handlers ([exn:fail:contract? (lambda (e) 'denied)])
                               (call-with-memory-region sibling void)))))
  (check "not managed" (eq? err 'denied))
  (check "data intact" (and (= (length data) 4096) (= (length more) 4096) (= (length more2) 4096)))
  (custodian-shutdown-all c)
  (custodian-shutdown-all sibling)))

;; ----------------------------------------
;; A region ends once its custodian is shut down or unreachable and its
;; threads have ended; what is still reachable counts toward the region
;; above it, and region numbers are reused

(when regions?
(let ()
  (define live-regions (vm-eval '(foreign-procedure "(cs)regions_live" () unsigned-32)))
  (define high-water (vm-eval '(foreign-procedure "(cs)region_high_water" () unsigned-32)))
  (gc!)
  (define live0 (live-regions))
  (define high0 (high-water))
  ;; shut down, or dropped without a shutdown
  (for ([i 1000])
    (define c (make-memory-region-custodian))
    (in-thread c (lambda () (allocate-kb 10)))
    (when (even? i) (custodian-shutdown-all c))
    (when (zero? (modulo i 100)) (collect-garbage)))
  (gc!)
  (check "ended regions are freed" (= (live-regions) live0))
  (check "region numbers are reused" (< (high-water) (+ high0 300)))
  ;; data that outlives its region
  (define p (make-memory-region-custodian))
  (define c (make-memory-region-custodian p))
  (define data (in-thread c (lambda () (allocate-kb 4096))))
  (define data-bytes (* 4096 vector-kb 1024)) ; 4 MB on 64-bit, 2 MB on 32-bit
  (gc!)
  (check "child counts the data" (> (current-memory-use c) (* 3/4 data-bytes)))
  (custodian-shutdown-all c)
  (gc!)
  (check "shut-down region custodian reports 0" (zero? (current-memory-use c)))
  (check "parent counts the data that outlives the child" (> (current-memory-use p) (* 3/4 data-bytes)))
  (check "child region is freed" (= (live-regions) (+ live0 1)))
  ;; the parent's limit applies to that data
  (custodian-limit-memory p (quotient data-bytes 2))
  (sync/timeout 10 (custodian-limit-evt p))
  (check "parent limit fires on inherited data" (eq? (custodian-shutdown-reason p) 'memory))
  (gc!)
  (check "parent region is freed" (= (live-regions) live0))
  (check "data intact" (and (= (length data) 4096) (= (vector-ref (list-ref data 4095) 0) 4095)))
  ;; a thread that another custodian keeps alive keeps its region
  (define c1 (make-memory-region-custodian))
  (define go (make-semaphore))
  (define t (parameterize ([current-custodian c1])
              (thread (lambda () (semaphore-wait go) (allocate-kb 1000)))))
  (thread-resume t (current-custodian))
  (custodian-shutdown-all c1)
  (gc!)
  (check "region of a running thread stays" (= (live-regions) (+ live0 1)))
  (semaphore-post go)
  (thread-wait t)
  (gc!)
  (check "region ends with the thread" (= (live-regions) live0))))

;; ----------------------------------------
;; Ordinary custodians are not affected

(when regions?
(let ()
  (define c (make-custodian))
  (define data (in-thread c (lambda () (allocate-kb 1024))))
  (check "ordinary custodian" (exact-nonnegative-integer? (current-memory-use c)))
  (check "data intact" (= (length data) 1024))))

;; ----------------------------------------
;; Phantom bytes count toward the region where they were created, for
;; its limits too, and only once across region-local collections

(when regions?
(let ()
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 MB))
  (define before (current-memory-use c))
  (define ph (in-thread c (lambda () (make-phantom-bytes (* 64 MB)))))
  (define with (current-memory-use c))
  (check "phantom bytes count in the region" (>= (- with before) (* 64 MB)))
  (check "phantom bytes counted once" (< (- with before) (* 65 MB)))
  (gc!)
  (check "phantom bytes survive a collection in the region"
         (>= (current-memory-use c) (* 64 MB)))
  (define r (call-with-memory-region c allocation-region))
  (define total0 (current-memory-use))
  (for ([i 5]) (collect-region r))
  (check "region-local collections do not count phantom bytes again"
         (< (- (current-memory-use) total0) (* 32 MB)))
  (check "phantom bytes still in the region" (>= (current-memory-use c) (* 64 MB)))
  (set-phantom-bytes! ph 0)
  (check "phantom bytes shrink" (< (current-memory-use c) (* 8 MB)))
  (set-phantom-bytes! ph (* 64 MB))
  (set! ph #f)
  (gc!)
  (check "dead phantom bytes go away" (< (current-memory-use c) (* 8 MB)))
  (custodian-shutdown-all c)))

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 20 MB))
  ;; each one is below the limit, which an allocation alone reaching it
  ;; would raise out-of-memory for; together they are over
  (define t (parameterize ([current-custodian c])
              (thread (lambda ()
                        (define phs (for/list ([i 3]) (make-phantom-bytes (* 8 MB))))
                        (sync never-evt)
                        phs))))
  (sync/timeout 5 (thread-dead-evt t))
  (check "phantom bytes reach the limit" (custodian-shut-down? c))
  (check "phantom limit reason" (eq? (custodian-shutdown-reason c) 'memory))))

;; ----------------------------------------
;; Shutting down a custodian with its own region gets the region
;; collected by the next collection: its data in older generations goes
;; away without a major collection

(when regions?
(let ()
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 MB))
  (define ready (make-semaphore))
  ;; `t` stays reachable, so that the data lives until the shutdown (a
  ;; thread blocked on `never-evt` is otherwise unreachable)
  (define t (parameterize ([current-custodian c])
              (thread (lambda ()
                        (define data (allocate-kb (* 48 1024)))
                        (semaphore-post ready)
                        (sync never-evt)
                        data))))
  (semaphore-wait ready)
  (gc!) ; the data is in the oldest generation now
  (define before (current-memory-use))
  (custodian-shutdown-all c)
  ;; the collection is requested; let it happen
  (for ([i 10]) (sync/timeout 0.01 never-evt))
  (define after (current-memory-use))
  (check "ended region's data is freed without a major collection"
         (> (- before after) (* 30 MB)))
  (check "thread ended" (thread-dead? t))))

;; ----------------------------------------
;; Reports: `dump-memory-stats` lists the regions, and the GC log names
;; the region of a region-local collection

(when regions?
(let ()
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 MB))
  (define data (in-thread c (lambda () (allocate-kb 1024))))
  (define r (call-with-memory-region c allocation-region))
  ;; `dump-memory-stats` writes to the process's error output, so it runs
  ;; in another process
  (define dump
    (let-values ([(p out in err)
                  (subprocess #f #f #f (find-system-path 'exec-file)
                              "-l" "racket/base" "-e"
                              (string-append
                               "(define c (make-memory-region-custodian))"
                               "(custodian-limit-memory c 100000000)"
                               "(define v (call-with-memory-region c (lambda () (make-vector 100000 0))))"
                               "(dump-memory-stats)"
                               "(void (vector-length v))"))])
      (close-output-port in)
      (define s (let ([o (open-output-string)])
                  (let loop ()
                    (define b (read-bytes 4096 err))
                    (unless (eof-object? b)
                      (write-bytes b o)
                      (loop)))
                  (get-output-string o)))
      (close-input-port out)
      (close-input-port err)
      (subprocess-wait p)
      s))
  (check "dump lists regions" (regexp-match? #rx"Begin Memory Regions" dump))
  (check "dump lists a region with a limit"
         (regexp-match? #px"\n [0-9]+ +0 +[0-9,]+ +[0-9,]+ +100,0[0-9,]+ " dump))
  (check "data intact" (= (length data) 1024))
  ;; the collection after the shutdown is region-local, through the
  ;; collect-request handler, which logs it
  (define receiver (make-log-receiver (current-logger) 'debug 'GC))
  (custodian-shutdown-all c)
  (for ([i 10]) (sync/timeout 0.01 never-evt))
  (check "GC log names the region"
         (let loop ()
           (define v (sync/timeout 0 receiver))
           (cond
             [(not v) #f]
             [(regexp-match? (pregexp (format "; region ~a " r)) (vector-ref v 1)) #t]
             [else (loop)])))))

;; ----------------------------------------
;; While regions exist but none has a segment, collections skip region
;; checks; once a region acquires segments again, it is collected as
;; before

(when regions?
(let ()
  (define collect-region (vm-eval '($primitive $collect-region)))
  (define allocation-region (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 MB))
  (gc!)
  (define host (for/list ([i 100000]) (cons i (number->string i))))
  (for ([i 20]) (make-vector 100000 0))
  (gc!)
  (check "host data while the region is empty"
         (for/and ([p (in-list host)] [i (in-naturals)])
           (and (= (car p) i) (equal? (cdr p) (number->string i)))))
  (define data (in-thread c (lambda () (allocate-kb 1024))))
  (define r (call-with-memory-region c allocation-region))
  (check "region-local collection after the region was empty" (collect-region r))
  (gc!)
  (check "region data after the region was empty"
         (for/and ([v (in-list data)] [i (in-naturals)]) (eqv? (vector-ref v 0) i)))
  (check "region counts its data" (>= (current-memory-use c) (* 1024 vector-kb 1024)))
  (custodian-shutdown-all c)))

;; ----------------------------------------
;; Feature detection

(when regions?
(check "accounting available" (custodian-memory-accounting-available?)))
(when regions?
(check "accounting available, #f" (custodian-memory-accounting-available? #f)))
(when regions?
(check "regions available" (custodian-memory-accounting-available? 'region)))
(when regions?
(check "unknown kind" (not (custodian-memory-accounting-available? 'no-such-kind))))
(when regions?
(check "kind contract"
       (with-handlers ([exn:fail:contract? (lambda (e) #t)])
         (custodian-memory-accounting-available? "region")
         #f)))

(when regions?
(when (positive? errors)
  (error 'memory-region "~a failures" errors)))
(when regions?
(printf "memory-region: all tests passed\n"))
(unless regions?
  (printf "memory-region: skipped, no memory regions on ~a\n" (system-type 'vm)))
