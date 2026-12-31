#lang racket/base
;; The count of a weak or ephemeron swisstable on the CS runtime.
;;
;; 1. The collector maintains it: after a collection and before any
;;    operation on the table, the table's dead box already has the
;;    number of entries whose keys were reclaimed, so that `count`
;;    minus the box is the number of surviving entries, while the
;;    slots are untouched.
;;    This part reads the internal record of the core backend, so it
;;    runs only there; without it, a count that silently went back to
;;    sweeping would still return the right numbers.
;; 2. `current-swisstable-collector-count` as #f gives a table without
;;    that machinery and with the same answers.
;; 3. A break or a kill that arrives during an operation leaves the
;;    count equal to the number of entries that a traversal finds.

(require racket/swisstable
         ffi/unsafe/vm)

(define failures 0)
(define (check what got want)
  (unless (equal? got want)
    (set! failures (add1 failures))
    (printf "FAILED ~a: got ~s, want ~s\n" what got want)))

(define core? (and (swisstable-runtime-adapter-core-available?)
                   (eq? (system-type 'vm) 'chez-scheme)))

;; ----------------------------------------
;; internal state of a core table

(define peek*
  (and core?
       (vm-eval
        '(lambda (st)
           (let* ([rtd (record-rtd st)]
                  [names (record-type-field-names rtd)]
                  [get (lambda (name)
                         (let loop ([i 0])
                           (cond
                             [(= i (vector-length names)) (error 'peek "no field ~s" name)]
                             [(eq? (vector-ref names i) name) ((record-accessor rtd i) st)]
                             [else (loop (+ i 1))])))]
                  [slots (get 'slots)]
                  [dead (get 'dead)])
             ;; full control bytes, dead count or #f, tlcs in the value
             ;; slots, tlcs that the collector has not counted yet
             (let loop ([i 1] [n 0] [m 0])
               (if (>= i (vector-length slots))
                   (list (get 'count) (and dead (unbox dead)) n m)
                   (let ([t (vector-ref slots i)])
                     (if (($primitive $tlc?) t)
                         (loop (+ i 2) (+ n 1) (if (($primitive $tlc-next) t) (+ m 1) m))
                         (loop (+ i 2) n m))))))))))

(define constructors
  (list (list 'weak-eq make-swisstable-weak-eq)
        (list 'weak-eqv make-swisstable-weak-eqv)
        (list 'weak-equal make-swisstable-weak)
        (list 'ephemeron-eq make-swisstable-ephemeron-eq)
        (list 'ephemeron-eqv make-swisstable-ephemeron-eqv)
        (list 'ephemeron-equal make-swisstable-ephemeron)))

(define (fill! st n keep-n)
  ;; returns the keys to keep; the others are garbage on return
  (define kept
    (for/list ([i (in-range n)])
      (define k (vector 'key i))
      (swisstable-set! st k i)
      (and (< i keep-n) k)))
  (filter values kept))

(when core?
  (for ([c (in-list constructors)])
    (define name (car c))
    (define make (cadr c))
    ;; the collector maintains the count
    (let ([st (parameterize ([current-swisstable-collector-count #t])
                (make))])
      (define kept (fill! st 1000 400))
      (check (list name 'before-gc) (peek* st) '(1000 0 1000 1000))
      (collect-garbage)
      ;; no operation on the table since the collection
      (check (list name 'after-gc) (peek* st) '(1000 600 1000 400))
      (check (list name 'count) (swisstable-count st) 400)
      ;; the count found dead entries and released them
      (check (list name 'after-count) (peek* st) '(400 0 400 400))
      (check (list name 'remove) (swisstable-remove! st (car kept)) #t)
      (check (list name 'after-remove) (peek* st) '(399 0 399 399))
      (swisstable-clear! st)
      (check (list name 'after-clear) (peek* st) '(0 0 0 0))
      (swisstable-set! st (cadr kept) 'again)
      (check (list name 'after-clear-set) (peek* st) '(1 0 1 1))
      (check (list name 'kept) (length kept) 400))
    ;; the same table without the collector's count
    (let ([st (parameterize ([current-swisstable-collector-count #f])
                (make))])
      (define kept (fill! st 1000 400))
      (check (list name 'off 'before-gc) (peek* st) '(1000 #f 0 0))
      (collect-garbage)
      (check (list name 'off 'after-gc) (peek* st) '(1000 #f 0 0))
      (check (list name 'off 'count) (swisstable-count st) 400)
      (check (list name 'off 'after-count) (peek* st) '(400 #f 0 0))
      (swisstable-clear! st)
      (check (list name 'off 'after-clear) (peek* st) '(0 #f 0 0))
      (check (list name 'off 'kept) (length kept) 400)))
  ;; a table that holds its keys strongly has no dead box
  (let ([st (make-swisstable-eq)])
    (swisstable-set! st 'a 1)
    (check 'strong (peek* st) '(1 #f 0 0))))

;; ----------------------------------------
;; interrupted operations
;;
;; One thread owns a table and inserts, removes, and clears; it is
;; broken or killed at an arbitrary point.  Afterwards the count must
;; be the number of entries that a traversal finds.  A count that is
;; too high after an interrupted `clear!` is the failure that this
;; guards against: the cleared arrays no longer lead to the objects
;; that could correct it.

(define (work! t)
  (define keep (make-vector 256 #f))
  (let loop ([i 0])
    (define k (box i))
    (swisstable-set! t k i)
    (when (zero? (random 4))
      (vector-set! keep (random 256) k))
    (when (zero? (random 3))
      (let ([o (vector-ref keep (random 256))])
        (when o (swisstable-remove! t o))))
    (when (zero? (random 200))
      (swisstable-clear! t))
    (loop (add1 i))))

(define (traverse t)
  (for/sum ([(k v) (in-swisstable t)]) 1))

(define (interrupt-rounds what make stop! rounds)
  (define bad
    (for/sum ([r (in-range rounds)])
      (define t (make))
      (define started (make-semaphore))
      (define th (thread (lambda ()
                           (with-handlers ([exn:break? void])
                             (semaphore-post started)
                             (work! t)))))
      (semaphore-wait started)
      (sleep (* 0.001 (random 8)))
      (stop! th)
      (thread-wait th)
      (collect-garbage)
      (let ([c (swisstable-count t)]
            [m (traverse t)])
        (cond
          [(= c m) 0]
          [else
           (printf "~a round ~a: count ~a, traversal ~a\n" what r c m)
           1]))))
  (check what bad 0))

(define rounds 150)

(for ([mode (in-list '(#t #f))])
  (define (weak) (parameterize ([current-swisstable-collector-count mode])
                   (make-swisstable-weak-eq)))
  (define (ephemeron) (parameterize ([current-swisstable-collector-count mode])
                        (make-swisstable-ephemeron-eq)))
  (interrupt-rounds (list 'break 'weak mode) weak break-thread rounds)
  (interrupt-rounds (list 'kill 'weak mode) weak kill-thread rounds)
  (interrupt-rounds (list 'break 'ephemeron mode) ephemeron break-thread rounds))

;; the core backend makes each change of a table atomic with respect to
;; breaks and kills, so the same holds for a table with strong keys
(when core?
  (interrupt-rounds '(break strong) make-swisstable-eq break-thread rounds)
  (interrupt-rounds '(kill strong) make-swisstable-eq kill-thread rounds))

(unless (zero? failures)
  (error 'swisstable-gc-count "~a check(s) failed" failures))
(printf "swisstable-gc-count: ok\n")
