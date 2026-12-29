#lang racket/base

;; Benchmark for racket/sek against treelist / mutable-treelist / pvector / list.
;; Reports nanoseconds per operation.  Scenarios follow the paper's push/pop
;; stack benchmark (Charguéraud & Pottier 2026, §4.3) plus random access,
;; split/append and traversal.

(require racket/cmdline
         racket/sek
         racket/treelist
         racket/mutable-treelist
         racket/pvector
         racket/fixnum
) ; end require

(define OPS 2000000
) ; end define
(define SIZES '(100 10000 1000000
               ) ; end 100
) ; end define

(command-line
 #:once-each
 [("--ops"
  ) ; end form
  n "operations per scenario (default 2000000)"
  (set! OPS (string->number n
            ) ; end string->number
  ) ; end set!
 ] ; end clause
 [("--sizes"
  ) ; end form
  s "comma-separated peak sizes (default 100,10000,1000000)"
  (set! SIZES (map string->number (regexp-split #rx"," s
                                  ) ; end regexp-split
              ) ; end map
  ) ; end set!
 ] ; end clause
) ; end command-line

(define (ns-per-op name ops thunk
        ) ; end ns-per-op
  (collect-garbage
  ) ; end collect-garbage
  (collect-garbage
  ) ; end collect-garbage
  (define-values (r cpu real gc
                 ) ; end r
    (time-apply thunk '()
    ) ; end time-apply
  ) ; end define-values
  (printf "  ~a: ~a ns/op (cpu ~a ms, gc ~a ms)\n"
          name (real->decimal-string (/ (* cpu 1000000.0
                                        ) ; end *
                                        ops
                                     ) ; end /
                                     1
               ) ; end real->decimal-string
          cpu gc
  ) ; end printf
) ; end define

;; 论文 §4.3: 重复 (n 次 push, n 次 pop), 共 OPS 次 push
(define (stack-scenario n
        ) ; end stack-scenario
  (define rounds (max 1 (quotient OPS n
                        ) ; end quotient
                 ) ; end max
  ) ; end define
  (printf "push/pop stack, peak n=~a (~a pushes)\n" n (* rounds n
                                                      ) ; end *
  ) ; end printf
  (ns-per-op "mutable-sek" (* 2 rounds n
                           ) ; end *
             (lambda ()
               (define e (mutable-sek
                         ) ; end mutable-sek
               ) ; end define
               (for ([r (in-range rounds
                        ) ; end in-range
                     ] ; end r
                    ) ; end form
                 (for ([i (in-range n
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
                   (mutable-sek-push-back! e i
                   ) ; end mutable-sek-push-back!
                 ) ; end for
                 (for ([i (in-range n
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
                   (mutable-sek-pop-back! e
                   ) ; end mutable-sek-pop-back!
                 ) ; end for
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "sek (persistent)" (* 2 rounds n
                                ) ; end *
             (lambda ()
               (for ([r (in-range rounds
                        ) ; end in-range
                     ] ; end r
                    ) ; end form
                 (define s (for/fold ([s empty-sek
                                      ] ; end s
                                     ) ; end form
                             ([i (in-range n
                                 ) ; end in-range
                              ] ; end i
                             ) ; end form
                             (sek-push-back s i
                             ) ; end sek-push-back
                           ) ; end for/fold
                 ) ; end define
                 (for/fold ([s s
                            ] ; end s
                           ) ; end form
                   ([i (in-range n
                       ) ; end in-range
                    ] ; end i
                   ) ; end form
                   (define-values (x s*
                                  ) ; end x
                     (sek-pop-back s
                     ) ; end sek-pop-back
                   ) ; end define-values
                   s*
                 ) ; end for/fold
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "mutable-treelist" (* 2 rounds n
                                ) ; end *
             (lambda ()
               (define t (mutable-treelist
                         ) ; end mutable-treelist
               ) ; end define
               (for ([r (in-range rounds
                        ) ; end in-range
                     ] ; end r
                    ) ; end form
                 (for ([i (in-range n
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
                   (mutable-treelist-add! t i
                   ) ; end mutable-treelist-add!
                 ) ; end for
                 (for ([i (in-range n
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
                   (mutable-treelist-delete! t (fx- (mutable-treelist-length t
                                                    ) ; end mutable-treelist-length
                                                    1
                                               ) ; end fx-
                   ) ; end mutable-treelist-delete!
                 ) ; end for
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "treelist" (* 2 rounds n
                        ) ; end *
             (lambda ()
               (for ([r (in-range rounds
                        ) ; end in-range
                     ] ; end r
                    ) ; end form
                 (define t (for/fold ([t empty-treelist
                                      ] ; end t
                                     ) ; end form
                             ([i (in-range n
                                 ) ; end in-range
                              ] ; end i
                             ) ; end form
                             (treelist-add t i
                             ) ; end treelist-add
                           ) ; end for/fold
                 ) ; end define
                 (for/fold ([t t
                            ] ; end t
                           ) ; end form
                   ([i (in-range n
                       ) ; end in-range
                    ] ; end i
                   ) ; end form
                   (treelist-delete t (fx- (treelist-length t
                                           ) ; end treelist-length
                                           1
                                      ) ; end fx-
                   ) ; end treelist-delete
                 ) ; end for/fold
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "pvector" (* 2 rounds n
                       ) ; end *
             (lambda ()
               (for ([r (in-range rounds
                        ) ; end in-range
                     ] ; end r
                    ) ; end form
                 (define p (for/fold ([p (pvector-empty
                                         ) ; end pvector-empty
                                      ] ; end p
                                     ) ; end form
                             ([i (in-range n
                                 ) ; end in-range
                              ] ; end i
                             ) ; end form
                             (pvector-cons-right p i
                             ) ; end pvector-cons-right
                           ) ; end for/fold
                 ) ; end define
                 (for/fold ([p p
                            ] ; end p
                           ) ; end form
                   ([i (in-range n
                       ) ; end in-range
                    ] ; end i
                   ) ; end form
                   (define-values (x p*
                                  ) ; end x
                     (pvector-pop-right p
                     ) ; end pvector-pop-right
                   ) ; end define-values
                   p*
                 ) ; end for/fold
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "list (cons/cdr)" (* 2 rounds n
                               ) ; end *
             (lambda ()
               (for ([r (in-range rounds
                        ) ; end in-range
                     ] ; end r
                    ) ; end form
                 (define l (for/fold ([l '()
                                      ] ; end l
                                     ) ; end form
                             ([i (in-range n
                                 ) ; end in-range
                              ] ; end i
                             ) ; end form
                             (cons i l
                             ) ; end cons
                           ) ; end for/fold
                 ) ; end define
                 (for/fold ([l l
                            ] ; end l
                           ) ; end form
                   ([i (in-range n
                       ) ; end in-range
                    ] ; end i
                   ) ; end form
                   (cdr l
                   ) ; end cdr
                 ) ; end for/fold
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
) ; end define

;; 双端队列: push-back + pop-front
(define (queue-scenario n
        ) ; end queue-scenario
  (printf "queue (push-back/pop-front), steady n=~a\n" n
  ) ; end printf
  (ns-per-op "mutable-sek" (* 2 OPS
                           ) ; end *
             (lambda ()
               (define e (for/mutable-sek ([i (in-range n
                                              ) ; end in-range
                                           ] ; end i
                                          ) ; end form
                                          i
                         ) ; end for/mutable-sek
               ) ; end define
               (for ([i (in-range OPS
                        ) ; end in-range
                     ] ; end i
                    ) ; end form
                 (mutable-sek-push-back! e i
                 ) ; end mutable-sek-push-back!
                 (mutable-sek-pop-front! e
                 ) ; end mutable-sek-pop-front!
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "sek (persistent)" (* 2 OPS
                                ) ; end *
             (lambda ()
               (for/fold ([s (for/sek ([i (in-range n
                                          ) ; end in-range
                                       ] ; end i
                                      ) ; end form
                               i
                             ) ; end for/sek
                          ] ; end s
                         ) ; end form
                 ([i (in-range OPS
                     ) ; end in-range
                  ] ; end i
                 ) ; end form
                 (define-values (x s*
                                ) ; end x
                   (sek-pop-front (sek-push-back s i
                                  ) ; end sek-push-back
                   ) ; end sek-pop-front
                 ) ; end define-values
                 s*
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "treelist" (* 2 OPS
                        ) ; end *
             (lambda ()
               (for/fold ([t (for/treelist ([i (in-range n
                                               ) ; end in-range
                                            ] ; end i
                                           ) ; end form
                                           i
                             ) ; end for/treelist
                          ] ; end t
                         ) ; end form
                 ([i (in-range OPS
                     ) ; end in-range
                  ] ; end i
                 ) ; end form
                 (treelist-rest (treelist-add t i
                                ) ; end treelist-add
                 ) ; end treelist-rest
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "pvector" (* 2 OPS
                       ) ; end *
             (lambda ()
               (for/fold ([p (for/pvector ([i (in-range n
                                              ) ; end in-range
                                           ] ; end i
                                          ) ; end form
                                          i
                             ) ; end for/pvector
                          ] ; end p
                         ) ; end form
                 ([i (in-range OPS
                     ) ; end in-range
                  ] ; end i
                 ) ; end form
                 (define-values (x p*
                                ) ; end x
                   (pvector-pop-left (pvector-cons-right p i
                                     ) ; end pvector-cons-right
                   ) ; end pvector-pop-left
                 ) ; end define-values
                 p*
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
) ; end define

(define (random-access-scenario n
        ) ; end random-access-scenario
  (printf "random ref/set, n=~a\n" n
  ) ; end printf
  (define idx (for/vector ([i (in-range OPS
                              ) ; end in-range
                           ] ; end i
                          ) ; end form
                (random n
                ) ; end random
              ) ; end for/vector
  ) ; end define
  (define s (for/sek ([i (in-range n
                         ) ; end in-range
                      ] ; end i
                     ) ; end form
              i
            ) ; end for/sek
  ) ; end define
  (define e (sek->mutable-sek s
            ) ; end sek->mutable-sek
  ) ; end define
  (define t (for/treelist ([i (in-range n
                              ) ; end in-range
                           ] ; end i
                          ) ; end form
                          i
            ) ; end for/treelist
  ) ; end define
  (define mt (treelist-copy t
             ) ; end treelist-copy
  ) ; end define
  (define p (for/pvector ([i (in-range n
                             ) ; end in-range
                          ] ; end i
                         ) ; end form
                         i
            ) ; end for/pvector
  ) ; end define
  (define v (for/vector ([i (in-range n
                            ) ; end in-range
                         ] ; end i
                        ) ; end form
              i
            ) ; end for/vector
  ) ; end define
  (ns-per-op "sek-ref" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (sek-ref s i
                          ) ; end sek-ref
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "mutable-sek-ref" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (mutable-sek-ref e i
                          ) ; end mutable-sek-ref
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "treelist-ref" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (treelist-ref t i
                          ) ; end treelist-ref
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "pvector-ref" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (pvector-ref p i
                          ) ; end pvector-ref
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "vector-ref" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (vector-ref v i
                          ) ; end vector-ref
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "sek-set" OPS
             (lambda () (for/fold ([s s
                                   ] ; end s
                                  ) ; end form
                          ([i (in-vector idx
                              ) ; end in-vector
                           ] ; end i
                          ) ; end form
                          (sek-set s i 0
                          ) ; end sek-set
                        ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "mutable-sek-set!" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (mutable-sek-set! e i 0
                          ) ; end mutable-sek-set!
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "treelist-set" OPS
             (lambda () (for/fold ([t t
                                   ] ; end t
                                  ) ; end form
                          ([i (in-vector idx
                              ) ; end in-vector
                           ] ; end i
                          ) ; end form
                          (treelist-set t i 0
                          ) ; end treelist-set
                        ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "mutable-treelist-set!" OPS
             (lambda () (for ([i (in-vector idx
                                 ) ; end in-vector
                              ] ; end i
                             ) ; end form
                          (mutable-treelist-set! mt i 0
                          ) ; end mutable-treelist-set!
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "pvector-set" OPS
             (lambda () (for/fold ([p p
                                   ] ; end p
                                  ) ; end form
                          ([i (in-vector idx
                              ) ; end in-vector
                           ] ; end i
                          ) ; end form
                          (pvector-set p i 0
                          ) ; end pvector-set
                        ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
) ; end define

(define (split-append-scenario n
        ) ; end split-append-scenario
  (define reps (max 1 (quotient OPS 200
                      ) ; end quotient
               ) ; end max
  ) ; end define
  (printf "split+append at random index, n=~a (~a reps)\n" n reps
  ) ; end printf
  (define idx (for/vector ([i (in-range reps
                              ) ; end in-range
                           ] ; end i
                          ) ; end form
                (random (add1 n
                        ) ; end add1
                ) ; end random
              ) ; end for/vector
  ) ; end define
  (define s (for/sek ([i (in-range n
                         ) ; end in-range
                      ] ; end i
                     ) ; end form
              i
            ) ; end for/sek
  ) ; end define
  (define t (for/treelist ([i (in-range n
                              ) ; end in-range
                           ] ; end i
                          ) ; end form
                          i
            ) ; end for/treelist
  ) ; end define
  (define p (for/pvector ([i (in-range n
                             ) ; end in-range
                          ] ; end i
                         ) ; end form
                         i
            ) ; end for/pvector
  ) ; end define
  (ns-per-op "sek-split+append" reps
             (lambda ()
               (for/fold ([s s
                          ] ; end s
                         ) ; end form
                 ([i (in-vector idx
                     ) ; end in-vector
                  ] ; end i
                 ) ; end form
                 (define-values (a b
                                ) ; end a
                   (sek-split s i
                   ) ; end sek-split
                 ) ; end define-values
                 (sek-append b a
                 ) ; end sek-append
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "mutable-sek-split!+append!" reps
             (lambda ()
               (define e (sek->mutable-sek s
                         ) ; end sek->mutable-sek
               ) ; end define
               (for ([i (in-vector idx
                        ) ; end in-vector
                     ] ; end i
                    ) ; end form
                 (define e2 (mutable-sek-split! e i
                            ) ; end mutable-sek-split!
                 ) ; end define
                 (mutable-sek-append! e2 e
                 ) ; end mutable-sek-append!
                 (set! e e2
                 ) ; end set!
               ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "treelist-take/drop+append" reps
             (lambda ()
               (for/fold ([t t
                          ] ; end t
                         ) ; end form
                 ([i (in-vector idx
                     ) ; end in-vector
                  ] ; end i
                 ) ; end form
                 (treelist-append (treelist-drop t i
                                  ) ; end treelist-drop
                                  (treelist-take t i
                                  ) ; end treelist-take
                 ) ; end treelist-append
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "pvector-split+append" reps
             (lambda ()
               (for/fold ([p p
                          ] ; end p
                         ) ; end form
                 ([i (in-vector idx
                     ) ; end in-vector
                  ] ; end i
                 ) ; end form
                 (define-values (a b
                                ) ; end a
                   (pvector-split-at p i
                   ) ; end pvector-split-at
                 ) ; end define-values
                 (pvector-append b a
                 ) ; end pvector-append
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
) ; end define

(define (traverse-scenario n
        ) ; end traverse-scenario
  (define reps (max 1 (quotient OPS n
                      ) ; end quotient
               ) ; end max
  ) ; end define
  (printf "traversal, n=~a (~a reps)\n" n reps
  ) ; end printf
  (define s (for/sek ([i (in-range n
                         ) ; end in-range
                      ] ; end i
                     ) ; end form
              i
            ) ; end for/sek
  ) ; end define
  (define e (sek->mutable-sek s
            ) ; end sek->mutable-sek
  ) ; end define
  (define t (for/treelist ([i (in-range n
                              ) ; end in-range
                           ] ; end i
                          ) ; end form
                          i
            ) ; end for/treelist
  ) ; end define
  (define p (for/pvector ([i (in-range n
                             ) ; end in-range
                          ] ; end i
                         ) ; end form
                         i
            ) ; end for/pvector
  ) ; end define
  (define l (for/list ([i (in-range n
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
              i
            ) ; end for/list
  ) ; end define
  (ns-per-op "in-sek" (* reps n
                      ) ; end *
             (lambda () (for ([r (in-range reps
                                 ) ; end in-range
                              ] ; end r
                             ) ; end form
                          (for/sum ([x (in-sek s
                                       ) ; end in-sek
                                    ] ; end x
                                   ) ; end form
                            x
                          ) ; end for/sum
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "in-mutable-sek" (* reps n
                              ) ; end *
             (lambda () (for ([r (in-range reps
                                 ) ; end in-range
                              ] ; end r
                             ) ; end form
                          (for/sum ([x (in-mutable-sek e
                                       ) ; end in-mutable-sek
                                    ] ; end x
                                   ) ; end form
                            x
                          ) ; end for/sum
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "sek-fold" (* reps n
                        ) ; end *
             (lambda () (for ([r (in-range reps
                                 ) ; end in-range
                              ] ; end r
                             ) ; end form
                          (sek-fold s + 0
                          ) ; end sek-fold
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "in-treelist" (* reps n
                           ) ; end *
             (lambda () (for ([r (in-range reps
                                 ) ; end in-range
                              ] ; end r
                             ) ; end form
                          (for/sum ([x (in-treelist t
                                       ) ; end in-treelist
                                    ] ; end x
                                   ) ; end form
                            x
                          ) ; end for/sum
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "in-pvector" (* reps n
                          ) ; end *
             (lambda () (for ([r (in-range reps
                                 ) ; end in-range
                              ] ; end r
                             ) ; end form
                          (for/sum ([x (in-pvector p
                                       ) ; end in-pvector
                                    ] ; end x
                                   ) ; end form
                            x
                          ) ; end for/sum
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "in-list" (* reps n
                       ) ; end *
             (lambda () (for ([r (in-range reps
                                 ) ; end in-range
                              ] ; end r
                             ) ; end form
                          (for/sum ([x (in-list l
                                       ) ; end in-list
                                    ] ; end x
                                   ) ; end form
                            x
                          ) ; end for/sum
                        ) ; end for
             ) ; end lambda
  ) ; end ns-per-op
) ; end define

(define (transient-scenario n
        ) ; end transient-scenario
  (define reps (max 1 (quotient OPS 50
                      ) ; end quotient
               ) ; end max
  ) ; end define
  (printf "snapshot/edit round trips, n=~a (~a reps)\n" n reps
  ) ; end printf
  (define s (for/sek ([i (in-range n
                         ) ; end in-range
                      ] ; end i
                     ) ; end form
              i
            ) ; end for/sek
  ) ; end define
  (ns-per-op "sek->mutable-sek + 10 push + snapshot" reps
             (lambda ()
               (for/fold ([s s
                          ] ; end s
                         ) ; end form
                 ([r (in-range reps
                     ) ; end in-range
                  ] ; end r
                 ) ; end form
                 (define e (sek->mutable-sek s
                           ) ; end sek->mutable-sek
                 ) ; end define
                 (for ([i (in-range 10
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
                   (mutable-sek-push-back! e i
                   ) ; end mutable-sek-push-back!
                 ) ; end for
                 (mutable-sek-snapshot e
                 ) ; end mutable-sek-snapshot
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
  (ns-per-op "treelist-copy + 10 add! + snapshot" reps
             (lambda ()
               (for/fold ([t (for/treelist ([i (in-range n
                                               ) ; end in-range
                                            ] ; end i
                                           ) ; end form
                                           i
                             ) ; end for/treelist
                          ] ; end t
                         ) ; end form
                 ([r (in-range reps
                     ) ; end in-range
                  ] ; end r
                 ) ; end form
                 (define m (treelist-copy t
                           ) ; end treelist-copy
                 ) ; end define
                 (for ([i (in-range 10
                          ) ; end in-range
                       ] ; end i
                      ) ; end form
                   (mutable-treelist-add! m i
                   ) ; end mutable-treelist-add!
                 ) ; end for
                 (mutable-treelist-snapshot m
                 ) ; end mutable-treelist-snapshot
               ) ; end for/fold
             ) ; end lambda
  ) ; end ns-per-op
) ; end define

(for ([n (in-list SIZES
         ) ; end in-list
      ] ; end n
     ) ; end form
  (stack-scenario n
  ) ; end stack-scenario
  (queue-scenario n
  ) ; end queue-scenario
  (random-access-scenario n
  ) ; end random-access-scenario
  (split-append-scenario n
  ) ; end split-append-scenario
  (traverse-scenario n
  ) ; end traverse-scenario
  (transient-scenario n
  ) ; end transient-scenario
  (newline
  ) ; end newline
) ; end for
