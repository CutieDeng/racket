
(load-relative "loadtest.rktl")

(Section 'sek-random)

;; Randomized tests of racket/sek with fixed seeds:
;;
;;  A. a pool of immutable and mutable seks against a list model;
;;  B. a mutable sek that is modified while it is traversed;
;;  C. a thread that is killed or broken in the middle of a mutation;
;;  D. cursors that are forged, stale or reused.
;;
;; "sek-fallback.rktl" runs this file and "sek.rktl" again with the
;; pure-Racket backend. The environment variable PLT_SEK_RANDOM_SCALE
;; multiplies the number of rounds.

(require racket/sek
         racket/list
         (submod racket/sek internals)
         (only-in racket/private/sek-runtime-adapter
                  sek-cursor-start sek-cursor-next mutable-sek-cursor-start))

(define sek-random-scale
  (let ([n (string->number (or (getenv "PLT_SEK_RANDOM_SCALE") "1"))])
    (if (exact-positive-integer? n) n 1)))

(define (call-with-seed seed thunk)
  (define g (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator g])
    (random-seed seed)
    (thunk)))

;; ---------------------------------------------------------------------------
;; A. Each step applies one operation to a member of the pool and to its
;; list; then every member is compared with its list, so a write that
;; reaches another sek through a shared chunk is found, too. The result is
;; #f, or a description of the first difference.

(define (differential seed steps max-len)
  (define pool-size 8)
  (define objs (for/vector ([i pool-size]) (if (even? i) (sek) (mutable-sek))))
  (define models (make-vector pool-size '()))
  (define counter 0)
  (define (fresh) (set! counter (add1 counter)) counter)
  (define (obj i) (vector-ref objs i))
  (define (model i) (vector-ref models i))
  (define (put! i o l) (vector-set! objs i o) (vector-set! models i l))
  (define (pick-p) (* 2 (random (quotient pool-size 2))))
  (define (pick-m) (add1 (pick-p)))
  (define (len i) (length (model i)))
  (define op #f)
  (define-syntax-rule (note! e ...) (set! op (list e ...)))
  (let/ec return
    (define (check what a b)
      (unless (equal? a b)
        (return (list 'seed seed 'op op what))))
    (define (random-size)
      (case (random 6)
        [(0) (random 5)]
        [(1) (+ 30 (random 5))]
        [(2) (+ 120 (random 20))]
        [(3) (random 600)]
        [else (random max-len)]))
    (define (push-model l x front?) (if front? (cons x l) (append l (list x))))
    (define (step!)
      (case (random 24)
        [(0 1)
         (define i (pick-p)) (define x (fresh)) (define front? (zero? (random 2)))
         (note! 'push i front?)
         (put! i ((if front? sek-push-front sek-push-back) (obj i) x) (push-model (model i) x front?))]
        [(2 3)
         (define i (pick-p)) (define front? (zero? (random 2)))
         (note! 'pop i front?)
         (unless (null? (model i))
           (define-values (x s) ((if front? sek-pop-front sek-pop-back) (obj i)))
           (check 'popped x ((if front? first last) (model i)))
           (put! i s (if front? (cdr (model i)) (drop-right (model i) 1))))]
        [(4)
         (define i (pick-p)) (define j (pick-p))
         (note! 'append i j)
         (when (<= (+ (len i) (len j)) max-len)
           (put! i (sek-append (obj i) (obj j)) (append (model i) (model j))))]
        [(5)
         (define i (pick-p)) (define j (pick-p)) (define k (random (add1 (len i))))
         (note! 'split i j k)
         (define-values (a b) (sek-split (obj i) k))
         (define l (model i))
         (put! i a (take l k))
         (put! j b (drop l k))]
        [(6)
         (define i (pick-p))
         (unless (null? (model i))
           (define k (random (len i))) (define x (fresh))
           (note! 'set i k)
           (put! i (sek-set (obj i) k x) (list-set (model i) k x)))]
        [(7)
         (define i (pick-p)) (define k (random (add1 (len i)))) (define x (fresh))
         (note! 'insert i k)
         (put! i (sek-insert (obj i) k x) (append (take (model i) k) (list x) (drop (model i) k)))]
        [(8)
         (define i (pick-p))
         (unless (null? (model i))
           (define k (random (len i)))
           (note! 'delete i k)
           (put! i (sek-delete (obj i) k) (append (take (model i) k) (drop (model i) (add1 k)))))]
        [(9)
         (define i (pick-p)) (define j (pick-p))
         (define a (random (add1 (len i)))) (define b (+ a (random (add1 (- (len i) a)))))
         (note! 'sublist i j a b)
         (put! j (sek-sublist (obj i) a b) (take (drop (model i) a) (- b a)))]
        [(10)
         (define i (random pool-size)) (define l (for/list ([k (random-size)]) (fresh)))
         (note! 'build i (length l))
         (put! i (if (even? i) (list->sek l) (vector->mutable-sek (list->vector l))) l)]
        [(11 12)
         (define i (pick-m)) (define front? (zero? (random 2)))
         (define xs (for/list ([k (if (zero? (random 2)) 1 (random 200))]) (fresh)))
         (note! 'push! i front? (length xs))
         (for ([x (in-list xs)])
           ((if front? mutable-sek-push-front! mutable-sek-push-back!) (obj i) x))
         (put! i (obj i) (if front? (append (reverse xs) (model i)) (append (model i) xs)))]
        [(13 14)
         (define i (pick-m)) (define front? (zero? (random 2)))
         (define n (min (len i) (if (zero? (random 2)) 1 (random 200))))
         (note! 'pop! i front? n)
         (define got (for/list ([k n])
                       ((if front? mutable-sek-pop-front! mutable-sek-pop-back!) (obj i))))
         (check 'popped got (if front? (take (model i) n) (reverse (take-right (model i) n))))
         (put! i (obj i) (if front? (drop (model i) n) (drop-right (model i) n)))]
        [(15 16)
         (define i (pick-m))
         (unless (null? (model i))
           (define k (random (len i))) (define x (fresh))
           (note! 'set! i k)
           (mutable-sek-set! (obj i) k x)
           (put! i (obj i) (list-set (model i) k x)))]
        [(17)
         (define i (pick-m)) (define j (pick-m))
         (note! 'append! i j)
         (when (<= (+ (len i) (len j)) max-len)
           (define l (append (model i) (model j)))
           (mutable-sek-append! (obj i) (obj j))
           (unless (= i j) (put! j (obj j) '()))
           (put! i (obj i) l))]
        [(18)
         (define i (pick-m)) (define j (pick-m)) (define k (random (add1 (len i))))
         (note! 'split! i j k)
         (define rest (mutable-sek-split! (obj i) k))
         (define l (model i))
         (put! i (obj i) (take l k))
         (put! j rest (drop l k))]
        [(19)
         (define i (pick-m)) (define j (pick-p))
         (note! 'snapshot i j)
         (put! j (mutable-sek-snapshot (obj i)) (model i))]
        [(20)
         (define i (pick-p)) (define j (pick-m))
         (note! 'sek->mutable-sek i j)
         (put! j (sek->mutable-sek (obj i)) (model i))]
        [(21)
         (define i (pick-m)) (define j (pick-m))
         (note! 'copy i j)
         (put! j (mutable-sek-copy (obj i)) (model i))]
        [(22)
         (define i (pick-m))
         (note! 'clear! i)
         (when (zero? (random 8))
           (mutable-sek-clear! (obj i))
           (put! i (obj i) '()))]
        [else
         (define i (pick-p)) (define j (pick-p))
         (note! 'equal i j)
         (check 'equal? (equal? (obj i) (obj j)) (equal? (model i) (model j)))
         (check 'equal-hash
                (equal-hash-code (obj i))
                (equal-hash-code (list->sek (model i))))]))
    (define (verify!)
      (for ([i pool-size])
        (define o (obj i))
        (define l (model i))
        (define n (length l))
        (define mutable? (odd? i))
        (define ref (if mutable? mutable-sek-ref sek-ref))
        (check 'length ((if mutable? mutable-sek-length sek-length) o) n)
        (check '->list ((if mutable? mutable-sek->list sek->list) o) l)
        (check 'in-sek
               (if mutable? (for/list ([x (in-mutable-sek o)]) x) (for/list ([x (in-sek o)]) x))
               l)
        (unless (zero? n)
          (for ([t 4])
            (define k (random n))
            (check 'ref (ref o k) (list-ref l k))))
        ((if mutable? mutable-sek-check sek-check) o 'sek-random)))
    (with-handlers ([exn:fail? (lambda (e) (return (list 'seed seed 'op op (exn-message e))))])
      (for ([s steps])
        (step!)
        (verify!)))
    #f))

(for ([seed (in-range (* 6 sek-random-scale))])
  (test #f values (call-with-seed (+ 100 seed) (lambda () (differential seed 250 700)))))
(for ([seed (in-range (* 2 sek-random-scale))])
  (test #f values (call-with-seed (+ 200 seed) (lambda () (differential seed 60 40000)))))

;; ---------------------------------------------------------------------------
;; Every element that the tests below store is a fixnum. A slot that a pop
;; cleared holds #f. Any other value was read from outside a sek.

(define (stored? x) (or (fixnum? x) (not x)))

;; The only exception that misuse of a mutable sek may cause is
;; exn:fail:contract; a memory error is reported as exn:fail:contract, too
;; (by a kernel compiled in unsafe mode), so the message is checked.
(define (allowed-exn? e)
  (and (exn:fail:contract? e)
       (not (regexp-match? #rx"invalid memory|out of memory" (exn-message e)))))

(define traversals
  (list (lambda (m visit) (for ([x (in-mutable-sek m)]) (visit x)))
        (lambda (m visit) (for ([x m]) (visit x)))
        (lambda (m visit) (mutable-sek-for-each m visit))
        (lambda (m visit)
          ;; cursors that are used again after they were advanced
          (let loop ([cur (mutable-sek-cursor-start m)] [last #f])
            (define-values (v start end next) (sek-cursor-next cur))
            (when last
              (define-values (v2 start2 end2 next2) (sek-cursor-next last))
              (when v2 (for ([x (in-vector v2 start2 end2)]) (visit x))))
            (when v
              (for ([x (in-vector v start end)]) (visit x))
              (loop next cur))))))

;; One random mutation of `m` and of the list `l`; returns the new list.
(define (mutate! m l fresh max-pops)
  (define n (length l))
  (case (random 9)
    [(0) (define x (fresh)) (mutable-sek-push-back! m x) (append l (list x))]
    [(1) (define x (fresh)) (mutable-sek-push-front! m x) (cons x l)]
    [(2) (define k (min n (random max-pops)))
         (for ([i k]) (mutable-sek-pop-back! m))
         (drop-right l k)]
    [(3) (define k (min n (random max-pops)))
         (for ([i k]) (mutable-sek-pop-front! m))
         (drop l k)]
    [(4) (cond
           [(zero? n) l]
           [else
            (define k (random n)) (define x (fresh))
            (mutable-sek-set! m k x)
            (list-set l k x)])]
    [(5) (define k (random (add1 n)))
         (mutable-sek-split! m k)
         (take l k)]
    [(6) (define new (for/list ([i (random 300)]) (fresh)))
         (mutable-sek-append! m (list->mutable-sek new))
         (append l new)]
    [(7) (mutable-sek-snapshot m) l]
    [else (cond
            [(zero? (random 6)) (mutable-sek-clear! m) '()]
            [else l])]))

;; ---------------------------------------------------------------------------
;; B. The elements that a traversal delivers are unspecified when the sek is
;; modified meanwhile, but the traversal ends, delivers only values that
;; were stored, and does not disturb the sek or an earlier snapshot.

(define (mutate-while-traversing rounds)
  (define counter 0)
  (define (fresh) (set! counter (add1 counter)) counter)
  (let/ec return
    (for ([round rounds])
      (define l (for/list ([i (random (if (zero? (random 3)) 5000 400))]) (fresh)))
      (define m (list->mutable-sek l))
      (when (zero? (random 2))
        ;; own all chunks instead of sharing them
        (for ([x (in-list l)] [i (in-naturals)]) (mutable-sek-set! m i x)))
      (define snapshot (and (zero? (random 2)) (mutable-sek-snapshot m)))
      (define budget (add1 (random 6)))
      (define next-at (random (add1 (quotient (length l) 2))))
      (define model l)
      (define seen 0)
      (define (fail what) (return (list 'round round what)))
      (define traverse (list-ref traversals (random (length traversals))))
      (define (visit x)
        (unless (stored? x) (fail 'foreign-value))
        (set! seen (add1 seen))
        ;; at most `budget` mutations, each adding at most 300 elements
        (when (> seen (* 4 (+ (length l) 3000))) (fail 'endless))
        (when (and (positive? budget) (>= seen next-at))
          (set! budget (sub1 budget))
          (set! next-at (+ seen (random 200)))
          (set! model (mutate! m model fresh 600))))
      (with-handlers ([exn:fail? (lambda (e)
                                   (unless (allowed-exn? e) (fail (exn-message e))))])
        (traverse m visit))
      (unless (equal? (mutable-sek->list m) model) (fail 'content))
      (unless (= (mutable-sek-length m) (length model)) (fail 'length))
      (mutable-sek-check m 'mutate-while-traversing)
      (when snapshot
        (unless (equal? (sek->list snapshot) l) (fail 'snapshot))))
    #f))

(for ([seed (in-range (* 4 sek-random-scale))])
  (test #f values (call-with-seed (+ 300 seed) (lambda () (mutate-while-traversing 100)))))

;; ---------------------------------------------------------------------------
;; C. When a thread is killed or broken during a mutation, the length and the
;; elements of the mutable sek are unspecified. Every later operation still
;; ends, and it returns a value that was stored or raises exn:fail:contract;
;; after `mutable-sek-clear!`, the mutable sek is an ordinary empty one.

(define (use-after-interruption m)
  (define-syntax-rule (try e ...)
    (with-handlers ([(lambda (x) (and (exn:fail? x) (allowed-exn? x))) void]) e ... (void)))
  (define (check x) (unless (stored? x) (error 'use-after-interruption "foreign value: ~e" x)))
  ;; the operations read more than what a consistent sek of this length has
  (define n (mutable-sek-length m))
  (unless (exact-nonnegative-integer? n) (error 'use-after-interruption "bad length: ~e" n))
  (for ([t (in-list traversals)]) (try (t m check)))
  (try (for-each check (mutable-sek->list m)))
  (try (for ([x (in-vector (mutable-sek->vector m))]) (check x)))
  (for ([i (in-list (list 0 (quotient n 3) (quotient n 2) (max 0 (sub1 n))))])
    (try (check (mutable-sek-ref m i))))
  (for ([i (in-range 0 n 37)]) (try (check (mutable-sek-ref m i))))
  (try (equal? m (mutable-sek-copy m)))
  (try (equal-hash-code m))
  (try
   (define s (mutable-sek-snapshot m))
   (define-values (a b) (sek-split s (quotient (sek-length s) 3)))
   (for ([x (in-sek (sek-append b a))]) (check x)))
  (for ([k 300])
    (try (mutable-sek-push-back! m k))
    (try (mutable-sek-push-front! m k))
    (try (check (mutable-sek-pop-front! m)))
    (try (check (mutable-sek-pop-back! m))))
  (try (mutable-sek-append! m (for/mutable-sek ([i 500]) i)))
  (try (for ([x (in-mutable-sek (mutable-sek-split! m (quotient (mutable-sek-length m) 2)))]) (check x)))
  (try (let loop ([fuel 100000])
         (unless (or (zero? fuel) (mutable-sek-empty? m))
           (check (mutable-sek-pop-front! m))
           (loop (sub1 fuel)))))
  (mutable-sek-clear! m)
  (for ([i 400]) (mutable-sek-push-back! m i))
  (unless (equal? (mutable-sek->list m) (for/list ([i 400]) i))
    (error 'use-after-interruption "not usable after clear!"))
  (mutable-sek-check m 'use-after-interruption))

;; Returns the number of rounds in which the interruption left the length
;; and the content different, which can be 0, or a description of a failure.
(define (interrupt-mutations rounds how)
  (define torn 0)
  (let/ec return
    (for ([round rounds])
      (define m (for/mutable-sek ([i (random 3000)]) i))
      (define other (for/mutable-sek ([i (random 3000)]) i))
      (define seed (random 1000000))
      (define (work)
        (call-with-seed
         seed
         (lambda ()
           (let loop ([j 0])
             (case (random 9)
               [(0 1) (mutable-sek-push-back! m j)]
               [(2 3) (mutable-sek-push-front! m j)]
               [(4) (unless (mutable-sek-empty? m) (mutable-sek-pop-front! m))]
               [(5) (unless (mutable-sek-empty? m) (mutable-sek-pop-back! m))]
               [(6) (when (< (mutable-sek-length m) 100000)
                      (mutable-sek-append! m (mutable-sek-copy other)))]
               [(7) (mutable-sek-split! m (quotient (mutable-sek-length m) 2))]
               [else (let ([n (mutable-sek-length m)])
                       (unless (zero? n) (mutable-sek-set! m (random n) j)))])
             (loop (add1 j))))))
      (define t (thread (lambda ()
                          (with-handlers ([exn:break? void]) (work)))))
      (for ([i (random 4)]) (sleep 0))
      (when (zero? (random 3)) (sleep (* 0.0005 (random 4))))
      (case how
        [(kill) (kill-thread t)]
        [else (break-thread t)])
      (thread-wait t)
      ;; the rest runs in a thread, so that an endless loop is reported
      (define result 'ended)
      (define c (make-custodian))
      (custodian-limit-memory c (* 1024 1024 1024) c)
      (define user
        (parameterize ([current-custodian c])
          (thread (lambda ()
                    (set! result
                          (with-handlers ([exn:fail? exn-message])
                            (unless (with-handlers ([exn:fail? (lambda (e) #f)])
                                      (= (mutable-sek-length m) (length (mutable-sek->list m))))
                              (set! torn (add1 torn)))
                            (use-after-interruption m)
                            'ok))))))
      (define done? (sync/timeout 60 user))
      (custodian-shutdown-all c)
      (unless (and done? (eq? result 'ok))
        (return (list how 'round round (if done? result 'endless)))))
    torn))

(for ([how (in-list '(kill break))])
  (test #t exact-integer?
        (let ([r (call-with-seed 400 (lambda () (interrupt-mutations (* 150 sek-random-scale) how)))])
          (printf "sek-random ~a: ~s\n" how r)
          r)))

;; ---------------------------------------------------------------------------
;; D. Cursors

(let ()
  (define (check-contract v)
    (err/rt-test (sek-cursor-next v) exn:fail:contract?))
  (call-with-seed
   500
   (lambda ()
     (define (forge depth)
       (case (random (if (zero? depth) 6 9))
         [(0) (random 1000)]
         [(1) #f]
         [(2) (make-vector (random 6) (random 10))]
         [(3) "abc"]
         [(4) (sek 1 2 3)]
         [(5) (mutable-sek 1 2 3)]
         [(6) (list (forge (sub1 depth)))]
         [(7) (cons (vector (list-ref '(seg chunk tree) (random 3))
                            (forge (sub1 depth)) (- (random 100) 50) (random 100))
                    (forge (sub1 depth)))]
         [else (vector 'tree (forge (sub1 depth)) 0)]))
     (for ([i 300]) (check-contract (forge 3)))))
  (for ([v (in-list (list (sek-cursor-start (sek)) (mutable-sek-cursor-start (mutable-sek))))])
    ;; at the end, a cursor gives no segment, however often it is asked
    (for ([k 3])
      (define-values (data start end next) (sek-cursor-next v))
      (test #f values data)
      (define-values (data2 start2 end2 next2) (sek-cursor-next next))
      (test #f values data2)))
  (err/rt-test (sek-cursor-start (mutable-sek 1)) exn:fail:contract?)
  (err/rt-test (sek-cursor-start '(1)) exn:fail:contract?)
  (err/rt-test (mutable-sek-cursor-start (sek 1)) exn:fail:contract?)
  ;; stale: cursors taken before and during mutations, advanced afterwards
  (define (stale-cursors rounds)
    (define counter 0)
    (define (fresh) (set! counter (add1 counter)) counter)
    (let/ec return
      (for ([round rounds])
        (define l (for/list ([i (random 6000)]) (fresh)))
        (define m (list->mutable-sek l))
        (define s (mutable-sek-snapshot m))
        (define s-cur (sek-cursor-start s))
        (define cursors (list (mutable-sek-cursor-start m)))
        (define model l)
        (for ([k (random 12)])
          (set! model (mutate! m model fresh 2500))
          (with-handlers ([allowed-exn? void])
            (define cur (list-ref cursors (random (length cursors))))
            (define-values (data start end next) (sek-cursor-next cur))
            (when data (set! cursors (list* next (mutable-sek-cursor-start m) cursors)))))
        (for ([cur (in-list cursors)])
          (with-handlers ([exn:fail? (lambda (e)
                                       (unless (allowed-exn? e)
                                         (return (list 'round round (exn-message e)))))])
            (let loop ([cur cur] [fuel 10000])
              (when (zero? fuel) (return (list 'round round 'endless)))
              (define-values (data start end next) (sek-cursor-next cur))
              (when data
                (unless (<= 0 start end (vector-length data))
                  (return (list 'round round 'segment start end)))
                (for ([x (in-vector data start end)])
                  (unless (stored? x) (return (list 'round round 'foreign-value))))
                (loop next (sub1 fuel))))))
        ;; the cursor of an immutable sek is not affected
        (define from-cursor
          (let loop ([cur s-cur])
            (define-values (data start end next) (sek-cursor-next cur))
            (if data
                (append (for/list ([x (in-vector data start end)]) x) (loop next))
                '())))
        (unless (equal? from-cursor l) (return (list 'round round 'snapshot-cursor)))
        (unless (equal? (mutable-sek->list m) model) (return (list 'round round 'content))))
      #f))
  (test #f values (call-with-seed 600 (lambda () (stale-cursors (* 150 sek-random-scale))))))

(report-errs)
