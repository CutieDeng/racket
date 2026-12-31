
(load-relative "loadtest.rktl"
) ; end load-relative

(Section 'swisstable
) ; end Section

(require racket/swisstable
         racket/dict
         (only-in racket/fixnum most-positive-fixnum
         ) ; end only-in
         (prefix-in raw: racket/private/swisstable-runtime-adapter
         ) ; end prefix-in
         (prefix-in fb: racket/private/swisstable
         ) ; end prefix-in
         (only-in racket/private/swisstable-traverse make-swisstable-equal
         ) ; end only-in
) ; end require

;; ----------------------------------------
;; constructors and kinds

(test #t swisstable? (make-swisstable
                     ) ; end make-swisstable
) ; end test
(test #t swisstable? (make-swisstable-eqv
                     ) ; end make-swisstable-eqv
) ; end test
(test #t swisstable? (make-swisstable-eq
                     ) ; end make-swisstable-eq
) ; end test
(test #f swisstable? (make-hash
                     ) ; end make-hash
) ; end test
(test #f swisstable? 17
) ; end test
(test 'equal swisstable-kind (make-swisstable
                             ) ; end make-swisstable
) ; end test
(test 'eqv swisstable-kind (make-swisstable-eqv
                           ) ; end make-swisstable-eqv
) ; end test
(test 'eq swisstable-kind (make-swisstable-eq
                          ) ; end make-swisstable-eq
) ; end test
(test 0 swisstable-count (make-swisstable
                         ) ; end make-swisstable
) ; end test
(test #t swisstable-empty? (make-swisstable
                           ) ; end make-swisstable
) ; end test
(test #t swisstable? (make-swisstable 1000
                     ) ; end make-swisstable
) ; end test

;; ----------------------------------------
;; basic set/ref/remove semantics per kind

(define (basic-battery mk
        ) ; end basic-battery
  (define st (mk
             ) ; end mk
  ) ; end define
  (swisstable-set! st 'a 1
  ) ; end swisstable-set!
  (swisstable-set! st 'b 2
  ) ; end swisstable-set!
  (swisstable-set! st 'a 10
  ) ; end swisstable-set!
  (test 2 swisstable-count st
  ) ; end test
  (test 10 swisstable-ref st 'a
  ) ; end test
  (test 2 swisstable-ref st 'b
  ) ; end test
  (test 'none swisstable-ref st 'zzz 'none
  ) ; end test
  (test 'thunked swisstable-ref st 'zzz (lambda () 'thunked
                                        ) ; end lambda
  ) ; end test
  (test #t swisstable-has-key? st 'a
  ) ; end test
  (test #f swisstable-has-key? st 'zzz
  ) ; end test
  (test #t swisstable-remove! st 'a
  ) ; end test
  (test #f swisstable-remove! st 'a
  ) ; end test
  (test 1 swisstable-count st
  ) ; end test
  (test #f swisstable-has-key? st 'a
  ) ; end test
  (swisstable-clear! st
  ) ; end swisstable-clear!
  (test 0 swisstable-count st
  ) ; end test
  (test #t swisstable-empty? st
  ) ; end test
) ; end define

(basic-battery make-swisstable
) ; end basic-battery
(basic-battery make-swisstable-eqv
) ; end basic-battery
(basic-battery make-swisstable-eq
) ; end basic-battery

;; ----------------------------------------
;; kind-specific key semantics

(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
     ) ; end let args
  (swisstable-set! st (string-append "he" "llo"
                      ) ; end string-append
                   1
  ) ; end swisstable-set!
  (test 1 swisstable-ref st "hello"
  ) ; end test
  (swisstable-set! st (list 1 2 (vector 3
                                ) ; end vector
                      ) ; end list
                   'deep
  ) ; end swisstable-set!
  (test 'deep swisstable-ref st (list 1 2 (vector 3
                                          ) ; end vector
                                ) ; end list
  ) ; end test
) ; end let

(let ([st (make-swisstable-eq
          ) ; end make-swisstable-eq
      ] ; end st
     ) ; end let args
  (define s1 (string-append "he" "llo"
             ) ; end string-append
  ) ; end define
  (define s2 (string-append "he" "llo"
             ) ; end string-append
  ) ; end define
  (swisstable-set! st s1 1
  ) ; end swisstable-set!
  (swisstable-set! st s2 2
  ) ; end swisstable-set!
  (test 2 swisstable-count st
  ) ; end test
  (test 1 swisstable-ref st s1
  ) ; end test
  (test 2 swisstable-ref st s2
  ) ; end test
) ; end let

(let ([st (make-swisstable-eqv
          ) ; end make-swisstable-eqv
      ] ; end st
     ) ; end let args
  (swisstable-set! st 1.5 'flo
  ) ; end swisstable-set!
  (swisstable-set! st #\x 'ch
  ) ; end swisstable-set!
  (test 'flo swisstable-ref st 1.5
  ) ; end test
  (test 'ch swisstable-ref st #\x
  ) ; end test
) ; end let

;; #f, 0, and removed-slot sentinels must not confuse lookup
(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
     ) ; end let args
  (swisstable-set! st #f 'false-key
  ) ; end swisstable-set!
  (swisstable-set! st 0 'zero-key
  ) ; end swisstable-set!
  (swisstable-set! st 'k #f
  ) ; end swisstable-set!
  (test 'false-key swisstable-ref st #f
  ) ; end test
  (test 'zero-key swisstable-ref st 0
  ) ; end test
  (test #f swisstable-ref st 'k 'nope
  ) ; end test
  (test #t swisstable-remove! st #f
  ) ; end test
  (test #f swisstable-has-key? st #f
  ) ; end test
  (test 'gone swisstable-ref st #f 'gone
  ) ; end test
) ; end let

;; ----------------------------------------
;; growth, tombstones, and differential check against make-hash

(define (differential-battery mk-gold mk-st key-space iters seed
        ) ; end differential-battery
  (random-seed seed
  ) ; end random-seed
  (define gold (mk-gold
               ) ; end mk-gold
  ) ; end define
  (define st (mk-st
             ) ; end mk-st
  ) ; end define
  (for ([step (in-range iters
              ) ; end in-range
        ] ; end step
       ) ; end for args
    (define k (random key-space
              ) ; end random
    ) ; end define
    (define op (random 10
               ) ; end random
    ) ; end define
    (cond
      [(< op 5
       ) ; end <
       (define v (random 1000000
                 ) ; end random
       ) ; end define
       (hash-set! gold k v
       ) ; end hash-set!
       (swisstable-set! st k v
       ) ; end swisstable-set!
      ] ; end clause
      [(< op 8
       ) ; end <
       (define had (hash-has-key? gold k
                   ) ; end hash-has-key?
       ) ; end define
       (hash-remove! gold k
       ) ; end hash-remove!
       (unless (eq? had (swisstable-remove! st k
                        ) ; end swisstable-remove!
               ) ; end eq?
         (error 'differential "remove mismatch"
         ) ; end error
       ) ; end unless
      ] ; end clause
      [else
       (unless (equal? (hash-ref gold k 'none
                       ) ; end hash-ref
                       (swisstable-ref st k 'none
                       ) ; end swisstable-ref
               ) ; end equal?
         (error 'differential "ref mismatch"
         ) ; end error
      ) ; end unless
      ] ; end else
    ) ; end cond
  ) ; end for
  (test (hash-count gold) swisstable-count st
  ) ; end test
  (test #t values
        (for/and ([(k v) (in-hash gold
                         ) ; end in-hash
                 ] ; end k v
                 ) ; end for/and args
          (equal? v (swisstable-ref st k 'none
                    ) ; end swisstable-ref
          ) ; end equal?
        ) ; end for/and
  ) ; end test
  (test #t values
        (for/and ([(k v) (in-swisstable st
                         ) ; end in-swisstable
                 ] ; end k v
                 ) ; end for/and args
          (equal? v (hash-ref gold k 'none
                    ) ; end hash-ref
          ) ; end equal?
        ) ; end for/and
  ) ; end test
) ; end define

(differential-battery make-hash make-swisstable 400 12000 20260715
) ; end differential-battery
(differential-battery make-hasheqv make-swisstable-eqv 900 12000 424242
) ; end differential-battery
(differential-battery make-hasheq make-swisstable-eq 900 12000 31337
) ; end differential-battery

;; strided keys stress probe chains and group wraparound
(let ([st (make-swisstable-eq
          ) ; end make-swisstable-eq
      ] ; end st
      [gold (make-hasheq
            ) ; end make-hasheq
      ] ; end gold
     ) ; end let args
  (for ([i (in-range 3000
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (let ([k (* i 131072
             ) ; end *
          ] ; end k
         ) ; end let args
      (swisstable-set! st k i
      ) ; end swisstable-set!
      (hash-set! gold k i
      ) ; end hash-set!
    ) ; end let
  ) ; end for
  (for ([i (in-range 0 3000 2
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (swisstable-remove! st (* i 131072
                           ) ; end *
    ) ; end swisstable-remove!
    (hash-remove! gold (* i 131072
                       ) ; end *
    ) ; end hash-remove!
  ) ; end for
  (test (hash-count gold) swisstable-count st
  ) ; end test
  (test #t values
        (for/and ([(k v) (in-hash gold
                         ) ; end in-hash
                  ] ; end k v
                 ) ; end for/and args
          (equal? v (swisstable-ref st k 'none
                    ) ; end swisstable-ref
          ) ; end equal?
        ) ; end for/and
  ) ; end test
) ; end let

;; custom equal+hash struct keys exercise user comparison callbacks
;; between candidate-scan steps
(let (
     ) ; end let args
  (struct wrap (v
               ) ; end fields
    #:property prop:equal+hash
    (list (lambda (a b rec) (equal? (wrap-v a
                                    ) ; end wrap-v
                                    (wrap-v b
                                    ) ; end wrap-v
                            ) ; end equal?
          ) ; end lambda
          (lambda (a rec) (rec (wrap-v a
                               ) ; end wrap-v
                          ) ; end rec
          ) ; end lambda
          (lambda (a rec) (rec (wrap-v a
                               ) ; end wrap-v
                          ) ; end rec
          ) ; end lambda
    ) ; end list
  ) ; end struct
  (define st (make-swisstable
             ) ; end make-swisstable
  ) ; end define
  (for ([i (in-range 500
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (swisstable-set! st (wrap i) i
    ) ; end swisstable-set!
  ) ; end for
  (test 500 swisstable-count st
  ) ; end test
  (test #t values
        (for/and ([i (in-range 500
                     ) ; end in-range
                  ] ; end i
                 ) ; end for/and args
          (equal? i (swisstable-ref st (wrap i) 'none
                    ) ; end swisstable-ref
          ) ; end equal?
        ) ; end for/and
  ) ; end test
  (test #t swisstable-remove! st (wrap 123
                                 ) ; end wrap
  ) ; end test
  (test 'gone swisstable-ref st (wrap 123) 'gone
  ) ; end test
) ; end let

;; stats sanity: capacity stays a power of two and load stays bounded
(let ([st (make-swisstable-eq
          ) ; end make-swisstable-eq
      ] ; end st
     ) ; end let args
  (for ([i (in-range 1000
           ) ; end in-range
       ] ; end i
       ) ; end for args
    (swisstable-set! st i i
    ) ; end swisstable-set!
  ) ; end for
  (define stats (swisstable-stats st
                ) ; end swisstable-stats
  ) ; end define
  (define cap (vector-ref stats 1
              ) ; end vector-ref
  ) ; end define
  (test 'eq vector-ref stats 0
  ) ; end test
  (test 1000 vector-ref stats 2
  ) ; end test
  (test #t values (= (expt 2 (sub1 (integer-length cap
                                   ) ; end integer-length
                            ) ; end sub1
                     ) ; end expt
                     cap
                  ) ; end =
  ) ; end test
  (test #t values (<= (* 8 1000) (* 7 cap 2
                                 ) ; end *
                  ) ; end <=
  ) ; end test
) ; end let

;; churn: repeated fill/drain must not grow the table without bound
(let ([st (make-swisstable-eq
          ) ; end make-swisstable-eq
      ] ; end st
     ) ; end let args
  (for ([round (in-range 40
               ) ; end in-range
        ] ; end round
       ) ; end for args
    (for ([i (in-range 100
             ) ; end in-range
          ] ; end i
         ) ; end for args
      (swisstable-set! st i i
      ) ; end swisstable-set!
    ) ; end for
    (for ([i (in-range 100
             ) ; end in-range
          ] ; end i
         ) ; end for args
      (swisstable-remove! st i
      ) ; end swisstable-remove!
    ) ; end for
  ) ; end for
  (test 0 swisstable-count st
  ) ; end test
  (test #t values (<= (vector-ref (swisstable-stats st
                                  ) ; end swisstable-stats
                                  1
                      ) ; end vector-ref
                      1024
                  ) ; end <=
  ) ; end test
) ; end let

;; ----------------------------------------
;; iteration, sequences, conveniences

(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
     ) ; end let args
  (for ([i (in-range 100
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (swisstable-set! st i (* i i
                          ) ; end *
    ) ; end swisstable-set!
  ) ; end for
  (test 100 length (swisstable->list st
                   ) ; end swisstable->list
  ) ; end test
  (test (for/list ([i (in-range 100
                      ) ; end in-range
                   ] ; end i
                  ) ; end for/list args
          i
        ) ; end for/list
        values
        (sort (swisstable-keys st
              ) ; end swisstable-keys
              <
        ) ; end sort
  ) ; end test
  (test (for/sum ([i (in-range 100
                     ) ; end in-range
                  ] ; end i
                 ) ; end for/sum args
          (* i i
          ) ; end *
        ) ; end for/sum
        values
        (for/sum ([v (in-swisstable-values st
                     ) ; end in-swisstable-values
                  ] ; end v
                 ) ; end for/sum args
          v
        ) ; end for/sum
  ) ; end test
  (test 4950 values (for/sum ([k (in-swisstable-keys st
                                 ) ; end in-swisstable-keys
                              ] ; end k
                             ) ; end for/sum args
                      k
                    ) ; end for/sum
  ) ; end test
  (test #t values (for/and ([(k v) (in-swisstable st
                                   ) ; end in-swisstable
                            ] ; end k v
                           ) ; end for/and args
                    (= v (* k k
                         ) ; end *
                    ) ; end =
                  ) ; end for/and
  ) ; end test
  ;; manual cursor walk
  (test 100 values
        (let loop ([i (swisstable-iterate-first st
                      ) ; end swisstable-iterate-first
                   ] ; end i
                   [n 0
                   ] ; end n
                  ) ; end loop args
          (if i
              (let-values ([(k v) (swisstable-iterate-key+value st i
                                  ) ; end swisstable-iterate-key+value
                           ] ; end k v
                          ) ; end let-values args
                (unless (and (= v (* k k
                                  ) ; end *
                             ) ; end =
                             (equal? k (swisstable-iterate-key st i
                                       ) ; end swisstable-iterate-key
                             ) ; end equal?
                             (equal? v (swisstable-iterate-value st i
                                       ) ; end swisstable-iterate-value
                             ) ; end equal?
                        ) ; end and
                  (error 'cursor "mismatch"
                  ) ; end error
                ) ; end unless
                (loop (swisstable-iterate-next st i
                      ) ; end swisstable-iterate-next
                      (add1 n
                      ) ; end add1
                ) ; end loop
              ) ; end let-values
              n
          ) ; end if
        ) ; end let
  ) ; end test
  (swisstable-update! st 5 add1
  ) ; end swisstable-update!
  (test 26 swisstable-ref st 5
  ) ; end test
  (swisstable-update! st 'fresh add1 10
  ) ; end swisstable-update!
  (test 11 swisstable-ref st 'fresh
  ) ; end test
  (test 7 swisstable-ref! st 'newkey 7
  ) ; end test
  (test 7 swisstable-ref! st 'newkey 99
  ) ; end test
  (define c (swisstable-copy st
            ) ; end swisstable-copy
  ) ; end define
  (swisstable-set! st 'only-orig 1
  ) ; end swisstable-set!
  (test #t swisstable-has-key? c 'newkey
  ) ; end test
  (test #f swisstable-has-key? c 'only-orig
  ) ; end test
  (test 'equal swisstable-kind c
  ) ; end test
) ; end let

;; ----------------------------------------
;; weak and ephemeron variants

(test 'strong swisstable-weakness (make-swisstable
                                  ) ; end make-swisstable
) ; end test
(test 'weak swisstable-weakness (make-swisstable-weak-eq
                                ) ; end make-swisstable-weak-eq
) ; end test
(test 'ephemeron swisstable-weakness (make-swisstable-ephemeron
                                     ) ; end make-swisstable-ephemeron
) ; end test

;; held keys survive collection; dropped keys disappear
(let ([st (make-swisstable-weak-eq
          ) ; end make-swisstable-weak-eq
      ] ; end st
      [held (for/list ([i (in-range 16
                          ) ; end in-range
                       ] ; end i
                      ) ; end for/list args
              (vector i
              ) ; end vector
            ) ; end for/list
      ] ; end held
     ) ; end let args
  (for ([k (in-list held
           ) ; end in-list
        ] ; end k
        [i (in-naturals
           ) ; end in-naturals
        ] ; end i
       ) ; end for args
    (swisstable-set! st k i
    ) ; end swisstable-set!
  ) ; end for
  (for ([i (in-range 200
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (swisstable-set! st (vector 'drop i
                        ) ; end vector
                     'junk
    ) ; end swisstable-set!
  ) ; end for
  (collect-garbage
  ) ; end collect-garbage
  (collect-garbage
  ) ; end collect-garbage
  (test #t values (<= 16 (swisstable-count st) 40
                  ) ; end <=
  ) ; end test
  (test #t values
        (for/and ([k (in-list held
                     ) ; end in-list
                  ] ; end k
                  [i (in-naturals
                     ) ; end in-naturals
                  ] ; end i
                 ) ; end for/and args
          (equal? i (swisstable-ref st k 'none
                    ) ; end swisstable-ref
          ) ; end equal?
        ) ; end for/and
  ) ; end test
  ;; iteration only visits live entries
  (test #t values
        (for/and ([(k v) (in-swisstable st
                         ) ; end in-swisstable
                  ] ; end k v
                 ) ; end for/and args
          (vector? k
          ) ; end vector?
        ) ; end for/and
  ) ; end test
) ; end let

;; weak: a value that references its key pins the entry;
;; ephemeron: the same cycle is collected
(let ([wst (make-swisstable-weak-eq
           ) ; end make-swisstable-weak-eq
      ] ; end wst
      [est (make-swisstable-ephemeron-eq
           ) ; end make-swisstable-ephemeron-eq
      ] ; end est
     ) ; end let args
  (let ([k1 (vector 'pinned
            ) ; end vector
        ] ; end k1
        [k2 (vector 'cyclic
            ) ; end vector
        ] ; end k2
       ) ; end let args
    (swisstable-set! wst k1 (list k1
                            ) ; end list
    ) ; end swisstable-set!
    (swisstable-set! est k2 (list k2
                            ) ; end list
    ) ; end swisstable-set!
  ) ; end let
  (collect-garbage
  ) ; end collect-garbage
  (collect-garbage
  ) ; end collect-garbage
  (test 1 swisstable-count wst
  ) ; end test
  (test 0 swisstable-count est
  ) ; end test
) ; end let

;; overwrite on weak and ephemeron entries; immediates never weaken
(let ([st (make-swisstable-weak-eqv
          ) ; end make-swisstable-weak-eqv
      ] ; end st
     ) ; end let args
  (for ([i (in-range 50
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (swisstable-set! st i i
    ) ; end swisstable-set!
  ) ; end for
  (swisstable-set! st 7 'seven
  ) ; end swisstable-set!
  (collect-garbage
  ) ; end collect-garbage
  (test 50 swisstable-count st
  ) ; end test
  (test 'seven swisstable-ref st 7
  ) ; end test
) ; end let

;; copy preserves weakness
(let ([st (make-swisstable-weak-eq
          ) ; end make-swisstable-weak-eq
      ] ; end st
      [k (vector 'copy-key
         ) ; end vector
      ] ; end k
     ) ; end let args
  (swisstable-set! st k 1
  ) ; end swisstable-set!
  (test 'weak swisstable-weakness (swisstable-copy st
                                  ) ; end swisstable-copy
  ) ; end test
) ; end let

;; ----------------------------------------
;; dict interface, comprehensions, and hash conversions

(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
     ) ; end let args
  (test #t dict? st
  ) ; end test
  (dict-set! st "a" 1
  ) ; end dict-set!
  (dict-set! st "b" 2
  ) ; end dict-set!
  (test 2 dict-count st
  ) ; end test
  (test 1 dict-ref st "a"
  ) ; end test
  (test 'none dict-ref st "zzz" 'none
  ) ; end test
  (test #t dict-mutable? st
  ) ; end test
  (test #t dict-can-remove-keys? st
  ) ; end test
  (test #f dict-can-functional-set? st
  ) ; end test
  (test 3 values (for/sum ([(k v) (in-dict st
                                  ) ; end in-dict
                           ] ; end k v
                          ) ; end for/sum args
                   v
                 ) ; end for/sum
  ) ; end test
  (test '(1 2) values (sort (dict-map st (lambda (k v) v
                                         ) ; end lambda
                            ) ; end dict-map
                            <
                      ) ; end sort
  ) ; end test
  (dict-update! st "a" add1
  ) ; end dict-update!
  (test 2 dict-ref st "a"
  ) ; end test
  (dict-remove! st "a"
  ) ; end dict-remove!
  (test 1 dict-count st
  ) ; end test
  (test '("b") values (sort (dict-keys st
                            ) ; end dict-keys
                            string<?
                      ) ; end sort
  ) ; end test
) ; end let

;; dict interface on the pure-Racket fallback backend
(let ([st (fb:make-swisstable 'equal 'strong 0
          ) ; end fb:make-swisstable
      ] ; end st
     ) ; end let args
  (test #t dict? st
  ) ; end test
  (dict-set! st 'k 'v
  ) ; end dict-set!
  (test 'v dict-ref st 'k
  ) ; end test
  (test 1 dict-count st
  ) ; end test
  (test '((k . v)) dict->list st
  ) ; end test
  (dict-remove! st 'k
  ) ; end dict-remove!
  (test 0 dict-count st
  ) ; end test
) ; end let

;; for/swisstable and for*/swisstable
(let ([st (for/swisstable ([i (in-range 20
                              ) ; end in-range
           ] ; end i
          ) ; end clauses
            (values i (* i i
                      ) ; end *
            ) ; end values
          ) ; end for/swisstable
      ] ; end st
     ) ; end let args
  (test 20 swisstable-count st
  ) ; end test
  (test 81 swisstable-ref st 9
  ) ; end test
) ; end let

(let ([st (for*/swisstable ([i (in-range 3
                               ) ; end in-range
                            ] ; end i
                            [j (in-range 3
                               ) ; end in-range
                            ] ; end j
           ) ; end clauses
            (values (cons i j) (+ i j
                               ) ; end +
            ) ; end values
          ) ; end for*/swisstable
      ] ; end st
     ) ; end let args
  (test 9 swisstable-count st
  ) ; end test
  (test 3 swisstable-ref st '(1 . 2)
  ) ; end test
) ; end let

;; conversions
(let* ([st (for/swisstable ([i (in-range 10
                               ) ; end in-range
                            ] ; end i
            ) ; end clauses
             (values i (- i
                       ) ; end -
             ) ; end values
           ) ; end for/swisstable
       ] ; end st
       [h (swisstable->hash st
          ) ; end swisstable->hash
       ] ; end h
      ) ; end let* args
  (test #t hash? h
  ) ; end test
  (test #t hash-equal? h
  ) ; end test
  (test 10 hash-count h
  ) ; end test
  (test -7 hash-ref h 7
  ) ; end test
) ; end let*

(let ([st (hash->swisstable (make-hasheq '((1 . one) (2 . two)
                                          ) ; end alist
                            ) ; end make-hasheq
          ) ; end hash->swisstable
      ] ; end st
     ) ; end let args
  (test 'eq swisstable-kind st
  ) ; end test
  (test 'strong swisstable-weakness st
  ) ; end test
  (test 'one swisstable-ref st 1
  ) ; end test
) ; end let

(test 'weak swisstable-weakness (hash->swisstable (make-weak-hasheqv
                                                  ) ; end make-weak-hasheqv
                                ) ; end hash->swisstable
) ; end test
(test 'ephemeron swisstable-weakness (hash->swisstable (make-ephemeron-hash
                                                       ) ; end make-ephemeron-hash
                                     ) ; end hash->swisstable
) ; end test
(err/rt-test (hash->swisstable (make-hashalw
                               ) ; end make-hashalw
             ) ; end hash->swisstable
             exn:fail:contract?
) ; end err/rt-test

;; ----------------------------------------
;; structural equality, hashing, and direct sequence iteration

(let ([a (for/swisstable ([i (in-range 40
                             ) ; end in-range
          ] ; end i
         ) ; end clauses
           (values i (* i i
                     ) ; end *
           ) ; end values
         ) ; end for/swisstable
      ] ; end a
      [b (for/swisstable ([i (in-range 40
                             ) ; end in-range
          ] ; end i
         ) ; end clauses
           (values (- 39 i) (* (- 39 i) (- 39 i)
                            ) ; end *
           ) ; end values
         ) ; end for/swisstable
      ] ; end b
      [c (for/swisstable ([i (in-range 39
                             ) ; end in-range
          ] ; end i
         ) ; end clauses
           (values i (* i i
                     ) ; end *
           ) ; end values
         ) ; end for/swisstable
      ] ; end c
     ) ; end let args
  (test #t equal? a b
  ) ; end test
  (test #f equal? a c
  ) ; end test
  (test #f equal? a (make-swisstable-eq
                    ) ; end make-swisstable-eq
  ) ; end test
  (test #f equal? a (make-swisstable-weak
                    ) ; end make-swisstable-weak
  ) ; end test
  (test #t values (= (equal-hash-code a) (equal-hash-code b
                                         ) ; end equal-hash-code
                  ) ; end =
  ) ; end test
  ;; usable as a key of an equal?-based table
  (let ([outer (make-hash
               ) ; end make-hash
        ] ; end outer
       ) ; end let args
    (hash-set! outer a 'found
    ) ; end hash-set!
    (test 'found hash-ref outer b 'missing
    ) ; end test
  ) ; end let
  ;; direct iteration: a swisstable is a two-valued sequence
  (test (for/sum ([i (in-range 40
                     ) ; end in-range
                  ] ; end i
                 ) ; end for/sum args
          (* i i
          ) ; end *
        ) ; end for/sum
        values
        (for/sum ([(k v) a
                  ] ; end k v
                 ) ; end for/sum args
          v
        ) ; end for/sum
  ) ; end test
) ; end let

;; nested equal? through recur; fallback backend parity
(let ([n1 (make-swisstable
          ) ; end make-swisstable
      ] ; end n1
      [n2 (make-swisstable
          ) ; end make-swisstable
      ] ; end n2
      [f1 (fb:make-swisstable 'equal 'strong 0
          ) ; end fb:make-swisstable
      ] ; end f1
      [f2 (fb:make-swisstable 'equal 'strong 0
          ) ; end fb:make-swisstable
      ] ; end f2
     ) ; end let args
  (swisstable-set! n1 (string-append "k" "1"
                      ) ; end string-append
                   (list 1 2
                   ) ; end list
  ) ; end swisstable-set!
  (swisstable-set! n2 "k1" (list 1 2
                           ) ; end list
  ) ; end swisstable-set!
  (test #t equal? n1 n2
  ) ; end test
  (fb:swisstable-set! f1 'x 1
  ) ; end fb:swisstable-set!
  (fb:swisstable-set! f2 'x 1
  ) ; end fb:swisstable-set!
  (test #t equal? f1 f2
  ) ; end test
  (test 1 values (for/sum ([(k v) f1
                           ] ; end k v
                          ) ; end for/sum args
                   v
                 ) ; end for/sum
  ) ; end test
) ; end let

;; ----------------------------------------
;; printing via installed custom-write

(let ([st (make-swisstable-eq
          ) ; end make-swisstable-eq
      ] ; end st
     ) ; end let args
  (swisstable-set! st 'a 1
  ) ; end swisstable-set!
  (swisstable-set! st 'b 2
  ) ; end swisstable-set!
  (test #t values
        (and (regexp-match? #rx"swisstable:eq count=2"
                            (format "~a" st
                            ) ; end format
             ) ; end regexp-match?
             #t
        ) ; end and
  ) ; end test
) ; end let

;; ----------------------------------------
;; error cases

(err/rt-test (swisstable-ref (make-swisstable
                             ) ; end make-swisstable
                             'missing-key
             ) ; end swisstable-ref
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (swisstable-count 5
             ) ; end swisstable-count
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (swisstable-set! "not a table" 'k 'v
             ) ; end swisstable-set!
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (make-swisstable -1
             ) ; end make-swisstable
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (raw:make-swisstable 'bogus-kind 0
             ) ; end raw:make-swisstable
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (swisstable-iterate-key (make-swisstable
                                     ) ; end make-swisstable
                                     0
             ) ; end swisstable-iterate-key
             exn:fail:contract?
) ; end err/rt-test

;; ----------------------------------------
;; adapter/back-end introspection and the pure-Racket fallback

(test #t values (and (memq (swisstable-runtime-adapter-backend
                           ) ; end swisstable-runtime-adapter-backend
                           '(cs-core racket
                            ) ; end list
                     ) ; end memq
                     #t
                ) ; end and
) ; end test
(test #t boolean? (swisstable-runtime-adapter-core-available?
                  ) ; end swisstable-runtime-adapter-core-avail...
) ; end test
;; On the CS runtime every core primitive the adapter looks for must be
;; there; one that is missing would switch the library to the fallback
;; unnoticed, with different costs for the operations that sweep.
(when (eq? 'chez-scheme (system-type 'vm
                        ) ; end system-type
      ) ; end eq?
  (test 'cs-core swisstable-runtime-adapter-backend
  ) ; end test
  (test #t swisstable-runtime-adapter-core-available?
  ) ; end test
) ; end when

;; exercise the fallback implementation directly, regardless of the
;; backend the adapter picked
(let ([st (fb:make-swisstable 'equal 'strong 0
          ) ; end fb:make-swisstable
      ] ; end st
     ) ; end let args
  (random-seed 5150
  ) ; end random-seed
  (define gold (make-hash
               ) ; end make-hash
  ) ; end define
  (for ([step (in-range 8000
              ) ; end in-range
        ] ; end step
       ) ; end for args
    (define k (random 300
              ) ; end random
    ) ; end define
    (if (< (random 10) 6
        ) ; end <
        (let ([v (random 1000
                 ) ; end random
              ] ; end v
             ) ; end let args
          (hash-set! gold k v
          ) ; end hash-set!
          (fb:swisstable-set! st k v
          ) ; end fb:swisstable-set!
        ) ; end let
        (begin
          (hash-remove! gold k
          ) ; end hash-remove!
          (fb:swisstable-remove! st k
          ) ; end fb:swisstable-remove!
        ) ; end begin
    ) ; end if
  ) ; end for
  (test (hash-count gold) fb:swisstable-count st
  ) ; end test
  (test #t values
        (for/and ([(k v) (in-hash gold
                         ) ; end in-hash
                  ] ; end k v
                 ) ; end for/and args
          (equal? v (fb:swisstable-ref st k 'none
                    ) ; end fb:swisstable-ref
          ) ; end equal?
        ) ; end for/and
  ) ; end test
) ; end let

;; A key comparison that changes the table (clear, or inserts that
;; rehash) must not leave the operation that called it working on a
;; slot of the old layout: the operation applies to the table as it is
;; after the comparison
(let (
     ) ; end bindings
  (define (run op
          ) ; end run
    (define st (make-swisstable
               ) ; end make-swisstable
    ) ; end define
    (define armed #f
    ) ; end define
    (define hold '(
                  ) ; end list
    ) ; end define
    (struct K (id
              ) ; end fields
      #:property prop:equal+hash
      (list (lambda (a b rec
                    ) ; end formals
              (when armed
                (set! armed #f
                ) ; end set!
                (case op
                  [(clear-set clear-remove)
                   (swisstable-clear! st
                   ) ; end swisstable-clear!
                  ] ; end clause
                  [else
                   (for ([i 2000
                         ] ; end clause
                        ) ; end clauses
                     (define k (K (+ 1000 i
                                  ) ; end +
                               ) ; end K
                     ) ; end define
                     (set! hold (cons k hold
                                ) ; end cons
                     ) ; end set!
                     (swisstable-set! st k i
                     ) ; end swisstable-set!
                   ) ; end for
                  ] ; end else
                ) ; end case
              ) ; end when
              (= (K-id a
                 ) ; end K-id
                 (K-id b
                 ) ; end K-id
              ) ; end =
            ) ; end lambda
            (lambda (a rec
                    ) ; end formals
              (if (< (K-id a
                     ) ; end K-id
                     1000
                  ) ; end <
                  7
                  (K-id a
                  ) ; end K-id
              ) ; end if
            ) ; end lambda
            (lambda (a rec
                    ) ; end formals
              1
            ) ; end lambda
      ) ; end list
    ) ; end struct
    (define A (K 1
              ) ; end K
    ) ; end define
    (define B (K 2
              ) ; end K
    ) ; end define
    ;; with `clear!`, B alone, so that the comparison that clears is
    ;; the one that finds B
    (unless (memq op '(clear-set clear-remove
                      ) ; end list
            ) ; end memq
      (swisstable-set! st A 'a
      ) ; end swisstable-set!
    ) ; end unless
    (swisstable-set! st B 'b
    ) ; end swisstable-set!
    (set! armed #t
    ) ; end set!
    (case op
      [(clear-set grow-set)
       (swisstable-set! st (K 2
                           ) ; end K
                        'new
       ) ; end swisstable-set!
      ] ; end clause
      [else
       (swisstable-remove! st (K 2
                              ) ; end K
       ) ; end swisstable-remove!
      ] ; end else
    ) ; end case
    (list (swisstable-count st
          ) ; end swisstable-count
          (length (swisstable->list st
                  ) ; end swisstable->list
          ) ; end length
          (swisstable-ref st B 'none
          ) ; end swisstable-ref
          (for/and ([k (in-list hold
                       ) ; end in-list
                    ] ; end clause
                   ) ; end clauses
            (equal? (swisstable-ref st k #f
                    ) ; end swisstable-ref
                    (- (K-id k
                       ) ; end K-id
                       1000
                    ) ; end -
            ) ; end equal?
          ) ; end for/and
    ) ; end list
  ) ; end define
  ;; count, live entries, B's value, every inserted key has its value
  (test '(1 1 new #t) run 'clear-set
  ) ; end test
  (test '(0 0 none #t) run 'clear-remove
  ) ; end test
  (test '(2002 2002 new #t) run 'grow-set
  ) ; end test
  (test '(2001 2001 none #t) run 'grow-remove
  ) ; end test
) ; end let

;; ----------------------------------------
;; an index at the fixnum limit: iterate-next must not wrap around to
;; a negative slot index

(let ([st (make-swisstable-eq
          ) ; end make-swisstable-eq
      ] ; end st
     ) ; end let args
  (swisstable-set! st 1 2
  ) ; end swisstable-set!
  (test #f swisstable-iterate-next st (most-positive-fixnum
                                      ) ; end most-positive-fixnum
  ) ; end test
  (test #f swisstable-iterate-next st 1000000
  ) ; end test
) ; end let

;; ----------------------------------------
;; unsynchronized updates from parallel threads: a usage error, which
;; may lose entries or raise the concurrent-modification error (also
;; later, from a single thread, once the counters no longer match the
;; arrays), but must terminate; `swisstable-clear!` makes the table
;; usable again (before the bounded probes, a full control array made
;; the C probe loop forever)

(let ()
  (define (concurrent-modification? e
          ) ; end concurrent-modification?
    (and (exn:fail:contract? e
         ) ; end exn:fail:contract?
         (regexp-match? #rx"concurrent modification detected" (exn-message e
                                                              ) ; end exn-message
         ) ; end regexp-match?
    ) ; end and
  ) ; end define
  (define (run make-table key
          ) ; end run
    (define st (make-table
               ) ; end make-table
    ) ; end define
    (define other-errors 0
    ) ; end define
    (define threads
      (for/list ([t 4
                 ] ; end t
                ) ; end for/list clauses
        (thread #:pool 'own
                (lambda (
                        ) ; end lambda formals
                  (for ([k (in-range (* t 4096
                                     ) ; end *
                                     (* (add1 t
                                        ) ; end add1
                                        4096
                                     ) ; end *
                           ) ; end in-range
                        ] ; end k
                       ) ; end for clauses
                    (with-handlers ([concurrent-modification? void
                                    ] ; end clause
                                    [exn:fail? (lambda (e
                                                       ) ; end e
                                                 (set! other-errors (add1 other-errors
                                                                    ) ; end add1
                                                 ) ; end set!
                                               ) ; end lambda
                                    ] ; end clause
                                   ) ; end with-handlers clauses
                      (swisstable-set! st (key k
                                          ) ; end key
                                       k
                      ) ; end swisstable-set!
                      (swisstable-ref st (key (- k 3
                                              ) ; end -
                                         ) ; end key
                                      #f
                      ) ; end swisstable-ref
                      (when (zero? (modulo k 5
                                   ) ; end modulo
                            ) ; end zero?
                        (swisstable-remove! st (key (- k 1
                                                    ) ; end -
                                               ) ; end key
                        ) ; end swisstable-remove!
                      ) ; end when
                    ) ; end with-handlers
                  ) ; end for
                ) ; end lambda
        ) ; end thread
      ) ; end for/list
    ) ; end define
    (for-each thread-wait threads
    ) ; end for-each
    ;; afterwards: every operation either works or reports the misuse
    (with-handlers ([concurrent-modification? void
                    ] ; end clause
                   ) ; end with-handlers clauses
      (for ([(k v) (in-swisstable st
                   ) ; end in-swisstable
            ] ; end clause
           ) ; end for clauses
        (void
        ) ; end void
      ) ; end for
    ) ; end with-handlers
    (swisstable-clear! st
    ) ; end swisstable-clear!
    (for ([k 1000
          ] ; end k
         ) ; end for clauses
      (swisstable-set! st (key k
                          ) ; end key
                       k
      ) ; end swisstable-set!
    ) ; end for
    (unless (and (= 1000 (swisstable-count st
                         ) ; end swisstable-count
                 ) ; end =
                 (for/and ([k 1000
                           ] ; end k
                          ) ; end for/and clauses
                   (eqv? k (swisstable-ref st (key k
                                              ) ; end key
                                           #f
                           ) ; end swisstable-ref
                   ) ; end eqv?
                 ) ; end for/and
            ) ; end and
      (set! other-errors (add1 other-errors
                         ) ; end add1
      ) ; end set!
    ) ; end unless
    other-errors
  ) ; end define
  (for ([make-table (list make-swisstable-eq make-swisstable make-swisstable-weak-eq
                    ) ; end list
        ] ; end make-table
        [key (list values number->string values
             ) ; end list
        ] ; end key
       ) ; end for clauses
    (test 0 run make-table key
    ) ; end test
  ) ; end for
) ; end let

;; tables that are `equal?` have the same hash codes, whatever order
;; their entries were added in, so a table works as a key
(for ([make (in-list (list make-swisstable make-swisstable-eqv make-swisstable-eq
                     ) ; end list
            ) ; end in-list
      ] ; end make
     ) ; end clauses
  (define keys (for/list ([i (in-range 300
                             ) ; end in-range
                          ] ; end i
                         ) ; end clauses
                 i
               ) ; end for/list
  ) ; end define
  (define (fill order
          ) ; end fill
    (define t (make
              ) ; end make
    ) ; end define
    (for ([k (in-list order
             ) ; end in-list
          ] ; end k
         ) ; end clauses
      (swisstable-set! t k (list k (number->string k
                                   ) ; end number->string
                           ) ; end list
      ) ; end swisstable-set!
    ) ; end for
    t
  ) ; end define
  (define a (fill keys
            ) ; end fill
  ) ; end define
  (define b (fill (reverse keys
                  ) ; end reverse
            ) ; end fill
  ) ; end define
  (define c (fill (cdr keys
                  ) ; end cdr
            ) ; end fill
  ) ; end define
  (test #t equal? a b
  ) ; end test
  (test (equal-hash-code a) equal-hash-code b
  ) ; end test
  (test (equal-secondary-hash-code a) equal-secondary-hash-code b
  ) ; end test
  (test #f equal? a c
  ) ; end test
  (test #f = (equal-hash-code a) (equal-hash-code c
                                 ) ; end equal-hash-code
  ) ; end test
  (test 'found hash-ref (hash a 'found) b #f
  ) ; end test
  (test 'found hash-ref (make-hash (list (cons a 'found
                                         ) ; end cons
                                   ) ; end list
                        ) ; end make-hash
        b #f
  ) ; end test
  (let ([outer (make-swisstable
               ) ; end make-swisstable
        ] ; end outer
       ) ; end let args
    (swisstable-set! outer a 'found
    ) ; end swisstable-set!
    (test 'found swisstable-ref outer b #f
    ) ; end test
  ) ; end let
) ; end for

;; a table that is a key or a value of itself has a hash code; as for
;; a hash table, the work grows fast with the number of times that a
;; table holds itself, so there are few of them here
(let ([t (make-swisstable
         ) ; end make-swisstable
      ] ; end t
     ) ; end let args
  (swisstable-set! t t 'key
  ) ; end swisstable-set!
  (for ([i (in-range 2
           ) ; end in-range
        ] ; end i
       ) ; end clauses
    (swisstable-set! t i t
    ) ; end swisstable-set!
  ) ; end for
  (test #t fixnum? (equal-hash-code t
                   ) ; end equal-hash-code
  ) ; end test
  (test #t fixnum? (equal-secondary-hash-code t
                   ) ; end equal-secondary-hash-code
  ) ; end test
) ; end let

;; keys of an `eq?`-based table are compared by identity, so changing
;; a key does not change the table's hash code
(let ([t (make-swisstable-eq
         ) ; end make-swisstable-eq
      ] ; end t
      [k (make-vector 3 0
         ) ; end make-vector
      ] ; end k
     ) ; end let args
  (swisstable-set! t k 'v
  ) ; end swisstable-set!
  (let ([code (equal-hash-code t
              ) ; end equal-hash-code
        ] ; end code
       ) ; end let args
    (vector-set! k 0 'changed
    ) ; end vector-set!
    (test code equal-hash-code t
    ) ; end test
  ) ; end let
) ; end let

;; nested tables: equal tables have equal hash codes whatever order
;; the nested tables were filled in, for nested tables that are small
;; and for ones that are large
(let ()
  (define (nested order size
          ) ; end nested
    (define outer (make-swisstable
                  ) ; end make-swisstable
    ) ; end define
    (for ([k (in-list order
             ) ; end in-list
          ] ; end k
         ) ; end clauses
      (define inner (make-swisstable
                    ) ; end make-swisstable
      ) ; end define
      (for ([j (in-list (if (even? k
                            ) ; end even?
                            (build-list size values
                            ) ; end build-list
                            (reverse (build-list size values
                                     ) ; end build-list
                            ) ; end reverse
                        ) ; end if
               ) ; end in-list
            ] ; end j
           ) ; end clauses
        (swisstable-set! inner j (+ j k
                                 ) ; end +
        ) ; end swisstable-set!
      ) ; end for
      (swisstable-set! outer k inner
      ) ; end swisstable-set!
    ) ; end for
    outer
  ) ; end define
  (for ([size (in-list '(0 1 5 8 9 100
                        ) ; end quote
              ) ; end in-list
        ] ; end size
       ) ; end clauses
    (define a (nested '(1 2 3 4 5 6) size
              ) ; end nested
    ) ; end define
    (define b (nested '(6 5 4 3 2 1) size
              ) ; end nested
    ) ; end define
    (test #t equal? a b
    ) ; end test
    (test (equal-hash-code a) equal-hash-code b
    ) ; end test
    (test (equal-secondary-hash-code a) equal-secondary-hash-code b
    ) ; end test
    (test 'found hash-ref (hash a 'found) b #f
    ) ; end test
  ) ; end for
) ; end let

;; the hash code of a table does not depend on the thread that asks,
;; and not on what was hashed before
(let ([t (make-swisstable
         ) ; end make-swisstable
      ] ; end t
      [inner (make-swisstable
             ) ; end make-swisstable
      ] ; end inner
     ) ; end let args
  (for ([i (in-range 50
           ) ; end in-range
        ] ; end i
       ) ; end clauses
    (swisstable-set! inner i (number->string i
                             ) ; end number->string
    ) ; end swisstable-set!
  ) ; end for
  (swisstable-set! t 'inner inner
  ) ; end swisstable-set!
  (define code (equal-hash-code inner
               ) ; end equal-hash-code
  ) ; end define
  (test code 'after-outer (begin
                            (equal-hash-code t
                            ) ; end equal-hash-code
                            (equal-hash-code inner
                            ) ; end equal-hash-code
                          ) ; end begin
  ) ; end test
  (test code 'in-thread (let ([result #f
                              ] ; end result
                             ) ; end let args
                          (thread-wait (thread (lambda (
                                                       ) ; end lambda args
                                                 (set! result (equal-hash-code inner
                                                              ) ; end equal-hash-code
                                                 ) ; end set!
                                               ) ; end lambda
                                       ) ; end thread
                          ) ; end thread-wait
                          result
                        ) ; end let
  ) ; end test
  ;; an escape from the hash procedure of a value leaves no depth behind
  (let ()
    (struct raises ()
      #:property prop:equal+hash
      (list (lambda (a b recur
                    ) ; end lambda args
              #t
            ) ; end lambda
            (lambda (a recur
                    ) ; end lambda args
              (raise 'escaped
              ) ; end raise
            ) ; end lambda
            (lambda (a recur
                    ) ; end lambda args
              (raise 'escaped
              ) ; end raise
            ) ; end lambda
      ) ; end list
    ) ; end struct
    (define bad (make-swisstable-eq
                ) ; end make-swisstable-eq
    ) ; end define
    (swisstable-set! bad 'k (raises
                            ) ; end raises
    ) ; end swisstable-set!
    (test 'escaped 'escape (with-handlers ([symbol? values
                                           ] ; end symbol?
                                          ) ; end handlers
                             (equal-hash-code bad
                             ) ; end equal-hash-code
                           ) ; end with-handlers
    ) ; end test
    (test code equal-hash-code inner
    ) ; end test
  ) ; end let
) ; end let

;; hashing ends for a table that is reached again through a value
;; whose hash procedure installs a continuation prompt, and for a
;; table that has one table as each of its values
(let ()
  (struct via-prompt (table)
    #:property prop:equal+hash
    (list (lambda (a b recur
                  ) ; end lambda args
            (recur (via-prompt-table a
                   ) ; end via-prompt-table
                   (via-prompt-table b
                   ) ; end via-prompt-table
            ) ; end recur
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            (call-with-continuation-prompt
             (lambda (
                     ) ; end lambda args
               (recur (via-prompt-table a
                      ) ; end via-prompt-table
               ) ; end recur
             ) ; end lambda
            ) ; end call-with-continuation-prompt
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            (call-with-continuation-prompt
             (lambda (
                     ) ; end lambda args
               (recur (via-prompt-table a
                      ) ; end via-prompt-table
               ) ; end recur
             ) ; end lambda
            ) ; end call-with-continuation-prompt
          ) ; end lambda
    ) ; end list
  ) ; end struct
  (define (finishes? thunk
          ) ; end finishes?
    (define th (thread thunk
               ) ; end thread
    ) ; end define
    (define done? (and (sync/timeout 60 th
                       ) ; end sync/timeout
                       #t
                  ) ; end and
    ) ; end define
    (kill-thread th
    ) ; end kill-thread
    done?
  ) ; end define
  (define cyclic (make-swisstable
                 ) ; end make-swisstable
  ) ; end define
  (for ([i (in-range 4
           ) ; end in-range
        ] ; end i
       ) ; end clauses
    (swisstable-set! cyclic i (via-prompt cyclic
                              ) ; end via-prompt
    ) ; end swisstable-set!
  ) ; end for
  (test #t finishes? (lambda (
                             ) ; end lambda args
                       (equal-hash-code cyclic
                       ) ; end equal-hash-code
                       (equal-secondary-hash-code cyclic
                       ) ; end equal-secondary-hash-code
                     ) ; end lambda
  ) ; end test
  (define large (make-swisstable
                ) ; end make-swisstable
  ) ; end define
  (for ([i (in-range 300
           ) ; end in-range
        ] ; end i
       ) ; end clauses
    (swisstable-set! large i i
    ) ; end swisstable-set!
  ) ; end for
  (define shares (make-swisstable
                 ) ; end make-swisstable
  ) ; end define
  (for ([i (in-range 300
           ) ; end in-range
        ] ; end i
       ) ; end clauses
    (swisstable-set! shares i large
    ) ; end swisstable-set!
  ) ; end for
  (test #t finishes? (lambda (
                             ) ; end lambda args
                       (for ([i (in-range 20
                                ) ; end in-range
                             ] ; end i
                            ) ; end clauses
                         (equal-hash-code shares
                         ) ; end equal-hash-code
                         (equal-hash-code large
                         ) ; end equal-hash-code
                       ) ; end for
                     ) ; end lambda
  ) ; end test
) ; end let

;; the hash code of a table is the same when it is asked for while
;; another table is being hashed: a value that records the hash code
;; of its table from inside its own hash procedure gets the code that
;; the table has on its own
(let ()
  (define seen '()
  ) ; end define
  (struct recorder (table)
    #:property prop:equal+hash
    (list (lambda (a b recur
                  ) ; end lambda args
            (recur (recorder-table a
                   ) ; end recorder-table
                   (recorder-table b
                   ) ; end recorder-table
            ) ; end recur
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            (set! seen (cons (equal-hash-code (recorder-table a
                                              ) ; end recorder-table
                             ) ; end equal-hash-code
                             seen
                       ) ; end cons
            ) ; end set!
            1
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            2
          ) ; end lambda
    ) ; end list
  ) ; end struct
  (for ([size (in-list '(1 8 9 40)
              ) ; end in-list
        ] ; end size
       ) ; end for clauses
    (define inner (make-swisstable
                  ) ; end make-swisstable
    ) ; end define
    (for ([i (in-range size
             ) ; end in-range
          ] ; end i
         ) ; end for clauses
      (swisstable-set! inner i (list i
                               ) ; end list
      ) ; end swisstable-set!
    ) ; end for
    (define alone (equal-hash-code inner
                  ) ; end equal-hash-code
    ) ; end define
    (define outer (make-swisstable
                  ) ; end make-swisstable
    ) ; end define
    (swisstable-set! outer 'in (list (recorder inner
                                     ) ; end recorder
                               ) ; end list
    ) ; end swisstable-set!
    (define middle (make-swisstable
                   ) ; end make-swisstable
    ) ; end define
    (swisstable-set! middle 'outer outer
    ) ; end swisstable-set!
    (set! seen '()
    ) ; end set!
    (equal-hash-code outer
    ) ; end equal-hash-code
    (equal-hash-code middle
    ) ; end equal-hash-code
    (test #t pair? seen
    ) ; end test
    (test #t andmap (lambda (code
                            ) ; end lambda args
                      (eqv? code alone
                      ) ; end eqv?
                    ) ; end lambda
          seen
    ) ; end test
  ) ; end for
) ; end let

;; tables that differ in a nested table get different hash codes, also
;; when the nested tables have many entries
(let ()
  (define (holder n
          ) ; end holder
    (define inner (make-swisstable
                  ) ; end make-swisstable
    ) ; end define
    (for ([i (in-range 12
             ) ; end in-range
          ] ; end i
         ) ; end for clauses
      (swisstable-set! inner i (+ n i
                               ) ; end +
      ) ; end swisstable-set!
    ) ; end for
    (define outer (make-swisstable
                  ) ; end make-swisstable
    ) ; end define
    (swisstable-set! outer 'a inner
    ) ; end swisstable-set!
    outer
  ) ; end define
  (define codes (make-hasheqv
                ) ; end make-hasheqv
  ) ; end define
  (for ([n (in-range 500
           ) ; end in-range
        ] ; end n
       ) ; end for clauses
    (hash-set! codes (equal-hash-code (holder n
                                      ) ; end holder
                     ) ; end equal-hash-code
               #t
    ) ; end hash-set!
  ) ; end for
  (test #t < 400 (hash-count codes
                 ) ; end hash-count
  ) ; end test
) ; end let

;; values with parts: equal tables have equal hash codes whatever
;; order they were filled in, when there are more such values than
;; contribute to the hash code, and when the keys of all of them have
;; the same hash code
(let ()
  (struct same-hash (n)
    #:property prop:equal+hash
    (list (lambda (a b recur
                  ) ; end lambda args
            (eqv? (same-hash-n a
                  ) ; end same-hash-n
                  (same-hash-n b
                  ) ; end same-hash-n
            ) ; end eqv?
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            5
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            6
          ) ; end lambda
    ) ; end list
  ) ; end struct
  (define (filled order key-of
          ) ; end filled
    (define t (make-swisstable
              ) ; end make-swisstable
    ) ; end define
    (for ([i (in-list order
             ) ; end in-list
          ] ; end i
         ) ; end for clauses
      (swisstable-set! t
                       (key-of i
                       ) ; end key-of
                       (vector i (list i
                                 ) ; end list
                       ) ; end vector
      ) ; end swisstable-set!
    ) ; end for
    t
  ) ; end define
  (define up (for/list ([i (in-range 100
                           ) ; end in-range
                        ] ; end i
                       ) ; end for/list clauses
               i
             ) ; end for/list
  ) ; end define
  (define mixed (append (filter odd? (reverse up
                                     ) ; end reverse
                        ) ; end filter
                        (filter even? up
                        ) ; end filter
                ) ; end append
  ) ; end define
  (for ([key-of (in-list (list values same-hash number->string
                         ) ; end list
                ) ; end in-list
        ] ; end key-of
       ) ; end for clauses
    (define a (filled up key-of
              ) ; end filled
    ) ; end define
    (define b (filled (reverse up
                      ) ; end reverse
                      key-of
              ) ; end filled
    ) ; end define
    (define c (filled mixed key-of
              ) ; end filled
    ) ; end define
    (test #t equal? a b
    ) ; end test
    (test #t equal? a c
    ) ; end test
    (test (equal-hash-code a
          ) ; end equal-hash-code
          equal-hash-code b
    ) ; end test
    (test (equal-hash-code a
          ) ; end equal-hash-code
          equal-hash-code c
    ) ; end test
    (test (equal-secondary-hash-code a
          ) ; end equal-secondary-hash-code
          equal-secondary-hash-code b
    ) ; end test
    (test (equal-secondary-hash-code a
          ) ; end equal-secondary-hash-code
          equal-secondary-hash-code c
    ) ; end test
  ) ; end for
) ; end let

;; the hash codes of the variants and of the pure-Racket backend:
;; equal tables have equal hash codes whatever order they were filled
;; in, and tables that differ in one value have different hash codes
(let ()
  (define keys (list 1 2.5 (expt 2 70
                           ) ; end expt
                     1/3 #\a "s" 'sym (list 1 2
                                      ) ; end list
               ) ; end list
  ) ; end define
  (define (check-maker make set
          ) ; end check-maker
    (define (fill order last-value
            ) ; end fill
      (let ([t (make
               ) ; end make
            ] ; end t
           ) ; end let args
        (for ([k (in-list order
                 ) ; end in-list
              ] ; end k
             ) ; end clauses
          (set t k (if (eq? k 'sym
                       ) ; end eq?
                       last-value
                       (list k 0.5
                       ) ; end list
                   ) ; end if
          ) ; end set
        ) ; end for
        t
      ) ; end let
    ) ; end define
    (define a (fill keys 'v
              ) ; end fill
    ) ; end define
    (define b (fill (reverse keys
                    ) ; end reverse
                    'v
              ) ; end fill
    ) ; end define
    (define c (fill keys 'w
              ) ; end fill
    ) ; end define
    (test #t equal? a b
    ) ; end test
    (test (equal-hash-code a
          ) ; end equal-hash-code
          equal-hash-code b
    ) ; end test
    (test (equal-secondary-hash-code a
          ) ; end equal-secondary-hash-code
          equal-secondary-hash-code b
    ) ; end test
    (test #f equal? a c
    ) ; end test
    (test #f = (equal-hash-code a
               ) ; end equal-hash-code
          (equal-hash-code c
          ) ; end equal-hash-code
    ) ; end test
  ) ; end define
  (for ([make (in-list (list make-swisstable make-swisstable-eqv make-swisstable-eq
                             make-swisstable-weak make-swisstable-weak-eqv
                             make-swisstable-weak-eq make-swisstable-ephemeron
                       ) ; end list
              ) ; end in-list
        ] ; end make
       ) ; end clauses
    (check-maker make swisstable-set!
    ) ; end check-maker
  ) ; end for
  (for ([kind (in-list '(equal eqv eq)
              ) ; end in-list
        ] ; end kind
       ) ; end clauses
    (check-maker (lambda ()
                   (fb:make-swisstable kind 'strong 0
                   ) ; end fb:make-swisstable
                 ) ; end lambda
                 fb:swisstable-set!
    ) ; end check-maker
  ) ; end for
  ;; the keys are still referenced here, for the weak tables
  (test 8 length keys
  ) ; end test
) ; end let

;; tables that differ only in a number that is a value, or in which
;; value goes with which key, get different hash codes
(let ()
  (define (table . kvs
          ) ; end table
    (let ([t (make-swisstable
             ) ; end make-swisstable
          ] ; end t
         ) ; end let args
      (let loop ([l kvs
                 ] ; end l
                ) ; end loop args
        (unless (null? l
                ) ; end null?
          (swisstable-set! t (car l
                             ) ; end car
                           (cadr l
                           ) ; end cadr
          ) ; end swisstable-set!
          (loop (cddr l
                ) ; end cddr
          ) ; end loop
        ) ; end unless
      ) ; end let
      t
    ) ; end let
  ) ; end define
  (define (distinct-codes hash-code value-of n
          ) ; end distinct-codes
    (let ([codes (make-hasheqv
                 ) ; end make-hasheqv
          ] ; end codes
         ) ; end let args
      (for ([i (in-range n
               ) ; end in-range
            ] ; end i
           ) ; end clauses
        (hash-set! codes
                   (hash-code (table 'price (value-of i
                                            ) ; end value-of
                              ) ; end table
                   ) ; end hash-code
                   #t
        ) ; end hash-set!
      ) ; end for
      (hash-count codes
      ) ; end hash-count
    ) ; end let
  ) ; end define
  (define (halves i
          ) ; end halves
    (* 0.5 i
    ) ; end *
  ) ; end define
  (define (large i
          ) ; end large
    (expt 2 (+ 40 i
            ) ; end +
    ) ; end expt
  ) ; end define
  (test #t < 990 (distinct-codes equal-hash-code halves 1000
                 ) ; end distinct-codes
  ) ; end test
  (test #t < 990 (distinct-codes equal-secondary-hash-code halves 1000
                 ) ; end distinct-codes
  ) ; end test
  (test #t < 190 (distinct-codes equal-hash-code large 200
                 ) ; end distinct-codes
  ) ; end test
  (test #f = (equal-hash-code (table 1 10 2 20
                              ) ; end table
             ) ; end equal-hash-code
        (equal-hash-code (table 1 20 2 10
                         ) ; end table
        ) ; end equal-hash-code
  ) ; end test
  (test #f = (equal-secondary-hash-code (table 1 10 2 20
                                        ) ; end table
             ) ; end equal-secondary-hash-code
        (equal-secondary-hash-code (table 1 20 2 10
                                   ) ; end table
        ) ; end equal-secondary-hash-code
  ) ; end test
) ; end let

;; expected-count: the capacity is the smallest power of two with a load
;; of at most 7/8, and a count that is too large is an error (the
;; computation used to wrap around for 2^57 and more, giving the smallest
;; table)
(let ()
  (define max-fixnum (if (fixnum? (expt 2 60
                                  ) ; end expt
                         ) ; end fixnum?
                         (sub1 (expt 2 62
                               ) ; end expt
                         ) ; end sub1
                         (sub1 (expt 2 60
                               ) ; end expt
                         ) ; end sub1
                     ) ; end if
  ) ; end define
  (define (check-sizes make! stats set!! min-capacity
          ) ; end check-sizes
    (for ([n (in-list '(0 1 7 8 14 15 28 29 56 57 112 113 896 897 1000
                       ) ; end 0
             ) ; end in-list
          ] ; end n
         ) ; end
      (define st (make! n
                 ) ; end make!
      ) ; end define
      (define cap (vector-ref (stats st
                              ) ; end stats
                              1
                  ) ; end vector-ref
      ) ; end define
      (test #t 'fits (<= (* 8 n
                         ) ; end *
                         (* 7 cap
                         ) ; end *
                     ) ; end <=
      ) ; end test
      (test #t 'smallest (or (= cap min-capacity
                             ) ; end =
                             (> (* 8 n
                                ) ; end *
                                (* 7 (quotient cap 2
                                     ) ; end quotient
                                ) ; end *
                             ) ; end >
                         ) ; end or
      ) ; end test
      (for ([i (in-range n
               ) ; end in-range
            ] ; end i
           ) ; end
        (set!! st i i
        ) ; end set!!
      ) ; end for
      (test cap 'not-resized (vector-ref (stats st
                                         ) ; end stats
                                         1
                             ) ; end vector-ref
      ) ; end test
    ) ; end for
    (for ([n (in-list (list (expt 2 57
                            ) ; end expt
                            (add1 (expt 2 57
                                  ) ; end expt
                            ) ; end add1
                            (expt 2 59
                            ) ; end expt
                            max-fixnum
                            (add1 max-fixnum
                            ) ; end add1
                            (expt 2 70
                            ) ; end expt
                      ) ; end list
             ) ; end in-list
          ] ; end n
         ) ; end
      (err/rt-test (make! n
                   ) ; end make!
                   exn:fail?
      ) ; end err/rt-test
    ) ; end for
    (for ([n (in-list (list -1 1.0 'x (- (expt 2 70
                                         ) ; end expt
                                      ) ; end -
                      ) ; end list
             ) ; end in-list
          ] ; end n
         ) ; end
      (err/rt-test (make! n
                   ) ; end make!
                   exn:fail:contract?
      ) ; end err/rt-test
    ) ; end for
  ) ; end define
  (for ([make! (in-list (list make-swisstable make-swisstable-eqv make-swisstable-eq
                              make-swisstable-weak make-swisstable-ephemeron-eq
                        ) ; end list
               ) ; end in-list
        ] ; end make!
       ) ; end
    (check-sizes make! swisstable-stats swisstable-set!
                 (vector-ref (swisstable-stats (make!
                                               ) ; end make!
                             ) ; end swisstable-stats
                             1
                 ) ; end vector-ref
    ) ; end check-sizes
  ) ; end for
  (check-sizes (lambda (n
                       ) ; end n
                       (fb:make-swisstable 'eq 'strong n
                       ) ; end fb:make-swisstable
               ) ; end lambda
               fb:swisstable-stats fb:swisstable-set! 8
  ) ; end check-sizes
  (for ([make! (in-list (list make-swisstable-eq
                              (lambda (n
                                      ) ; end n
                                (fb:make-swisstable 'eq 'strong n
                                ) ; end fb:make-swisstable
                              ) ; end lambda
                        ) ; end list
               ) ; end in-list
        ] ; end make!
       ) ; end for args
    (err/rt-test (make! (add1 (* 7 (expt 2 25
                                   ) ; end expt
                              ) ; end *
                        ) ; end add1
                 ) ; end make!
                 exn:fail:contract?
                 #rx"too large"
    ) ; end err/rt-test
  ) ; end for
) ; end let

;; ----------------------------------------
;; weak and ephemeron tables: collections during a traversal, in both
;; backends

(define swisstable-backends
  (list (list 'public
              (lambda (kind weakness
                      ) ; end kind
                      (raw:make-swisstable kind weakness
                      ) ; end raw:make-swisstable
              ) ; end lambda
              swisstable-set! swisstable-ref swisstable-count
              swisstable-iterate-first swisstable-iterate-next
              swisstable-iterate-key swisstable-iterate-value
              swisstable-iterate-key+value
        ) ; end list
        (list 'fallback
              (lambda (kind weakness) (fb:make-swisstable kind weakness 0
                                      ) ; end fb:make-swisstable
              ) ; end lambda
              fb:swisstable-set! fb:swisstable-ref fb:swisstable-count
              fb:swisstable-iterate-first fb:swisstable-iterate-next
              fb:swisstable-iterate-key fb:swisstable-iterate-value
              fb:swisstable-iterate-key+value
        ) ; end list
  ) ; end list
) ; end define
;; a table with `kept` as keys, and 100 entries with unreachable keys
(define (mostly-unreachable make set kept
        ) ; end mostly-unreachable
  (define st (make
             ) ; end make
  ) ; end define
  (for ([i (in-range 100
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (set st (vector 'dropped i
            ) ; end vector
            i
    ) ; end set
  ) ; end for
  (for ([k (in-list kept
           ) ; end in-list
        ] ; end k
       ) ; end for args
    (set st k 'kept
    ) ; end set
  ) ; end for
  st
) ; end define
;; `traverse` takes a table and a procedure to call with each key; a
;; collection happens in the 5th call
(define (check-traversal make set traverse
        ) ; end check-traversal
  (define kept (for/list ([i (in-range 20
                             ) ; end in-range
                          ] ; end i
                         ) ; end for/list args
                 (vector 'kept i
                 ) ; end vector
               ) ; end for/list
  ) ; end define
  (define st (mostly-unreachable make set kept
             ) ; end mostly-unreachable
  ) ; end define
  (define seen '(
                ) ; end define args
  ) ; end define
  (traverse st
            (lambda (k)
              (set! seen (cons k seen
                         ) ; end cons
              ) ; end set!
              (when (= 5 (length seen
                         ) ; end length
                    ) ; end =
                (set! seen (map (lambda (k) (if (memq k kept
                                                ) ; end memq
                                                k 'dropped
                                            ) ; end if
                                ) ; end lambda
                                seen
                           ) ; end map
                ) ; end set!
                (collect-garbage
                ) ; end collect-garbage
              ) ; end when
            ) ; end lambda
  ) ; end traverse
  (test #t 'all-kept (for/and ([k (in-list kept
                                  ) ; end in-list
                               ] ; end k
                              ) ; end for/and args
                       (and (memq k seen
                            ) ; end memq
                            #t
                       ) ; end and
                     ) ; end for/and
  ) ; end test
  ;; nothing but the kept keys after the collection
  (test #t 'only-kept (for/and ([k (in-list seen
                                   ) ; end in-list
                                ] ; end k
                               ) ; end for/and args
                        (or (eq? k 'dropped
                            ) ; end eq?
                            (and (memq k kept
                                 ) ; end memq
                                 #t
                            ) ; end and
                        ) ; end or
                      ) ; end for/and
  ) ; end test
  (test #t 'at-most-once (<= (length seen
                             ) ; end length
                             25
                         ) ; end <=
  ) ; end test
) ; end define
(for* ([backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [kind (in-list '(eq eqv equal)
             ) ; end in-list
       ] ; end kind
       [weakness (in-list '(weak ephemeron)
                 ) ; end in-list
       ] ; end weakness
      ) ; end for* args
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define (check traverse
          ) ; end check
    (check-traversal (lambda () (make kind weakness
                                ) ; end make
                     ) ; end lambda
                     set
                     traverse
    ) ; end check-traversal
  ) ; end define
  (when (eq? name 'public
        ) ; end eq?
    (check (lambda (st f) (swisstable-for-each st (lambda (k v) (f k
                                                                ) ; end f
                                                  ) ; end lambda
                          ) ; end swisstable-for-each
           ) ; end lambda
    ) ; end check
    (check (lambda (st f) (swisstable-map st (lambda (k v) (f k
                                                           ) ; end f
                                             ) ; end lambda
                          ) ; end swisstable-map
           ) ; end lambda
    ) ; end check
    (check (lambda (st f) (for ([(k v) (in-swisstable st
                                       ) ; end in-swisstable
                                ] ; end clause
                               ) ; end for args
                               (f k
                               ) ; end f
                          ) ; end for
           ) ; end lambda
    ) ; end check
    (check (lambda (st f) (for ([k (in-swisstable-keys st
                                   ) ; end in-swisstable-keys
                                ] ; end k
                               ) ; end for args
                               (f k
                               ) ; end f
                          ) ; end for
           ) ; end lambda
    ) ; end check
  ) ; end when
  (check (lambda (st f) (dict-for-each st (lambda (k v) (f k
                                                        ) ; end f
                                          ) ; end lambda
                        ) ; end dict-for-each
         ) ; end lambda
  ) ; end check
  (check (lambda (st f) (dict-map st (lambda (k v) (f k
                                                   ) ; end f
                                     ) ; end lambda
                        ) ; end dict-map
         ) ; end lambda
  ) ; end check
  (check (lambda (st f) (for ([(k v) st
                              ] ; end clause
                             ) ; end for args
                             (f k
                             ) ; end f
                        ) ; end for
         ) ; end lambda
  ) ; end check

  ;; a position whose entry has been collected
  (let* ([st (mostly-unreachable (lambda () (make kind weakness
                                            ) ; end make
                                 ) ; end lambda
                                 set '(
                                      ) ; end mostly-unreachable args
             ) ; end mostly-unreachable
         ] ; end st
         [i (first st
            ) ; end first
         ] ; end i
        ) ; end let* args
    (test #t exact-nonnegative-integer? i
    ) ; end test
    (collect-garbage
    ) ; end collect-garbage
    (test 'bad key st i 'bad
    ) ; end test
    (test 'bad value st i 'bad
    ) ; end test
    (test '(bad bad
           ) ; end bad
          call-with-values (lambda () (key+value st i 'bad
                                      ) ; end key+value
                           ) ; end lambda
                           list
    ) ; end test
    (when (eq? name 'public
          ) ; end eq?
      (err/rt-test (key st i
                   ) ; end key
                   exn:fail:contract?
      ) ; end err/rt-test
      (err/rt-test (value st i
                   ) ; end value
                   exn:fail:contract?
      ) ; end err/rt-test
      (err/rt-test (key+value st i
                   ) ; end key+value
                   exn:fail:contract?
      ) ; end err/rt-test
    ) ; end when
    (test #f next st i
    ) ; end test
    (test 0 count st
    ) ; end test
  ) ; end let*

  ;; a sequence that has settled on an entry delivers it, even when
  ;; the entry is collected in between
  (for ([in (in-list (if (eq? name 'public
                         ) ; end eq?
                         (list values in-swisstable
                         ) ; end list
                         (list values
                         ) ; end list
                     ) ; end if
            ) ; end in-list
        ] ; end in
       ) ; end for args
    (define st (mostly-unreachable (lambda () (make kind weakness
                                              ) ; end make
                                   ) ; end lambda
                                   set '(
                                        ) ; end mostly-unreachable args
               ) ; end mostly-unreachable
    ) ; end define
    (define-values (more? get
                   ) ; end more?
                   (sequence-generate (in st
                                      ) ; end in
                   ) ; end sequence-generate
    ) ; end define-values
    (test #t more?
    ) ; end test
    (collect-garbage
    ) ; end collect-garbage
    (test #t 'entry (let-values ([(k v) (get
                                        ) ; end get
                                 ] ; end k v
                                ) ; end let-values args
                      (and (vector? k
                           ) ; end vector?
                           (eq? 'dropped (vector-ref k 0
                                         ) ; end vector-ref
                           ) ; end eq?
                           (eqv? v (vector-ref k 1
                                   ) ; end vector-ref
                           ) ; end eqv?
                      ) ; end and
                    ) ; end let-values
    ) ; end test
    (test #f more?
    ) ; end test
  ) ; end for
  (when (eq? name 'public
        ) ; end eq?
    (for ([in (in-list (list in-swisstable-keys in-swisstable-values
                       ) ; end list
              ) ; end in-list
          ] ; end in
          [ok? (in-list (list vector? fixnum?
                        ) ; end list
               ) ; end in-list
          ] ; end ok?
         ) ; end for args
      (define st (mostly-unreachable (lambda () (make kind weakness
                                                ) ; end make
                                     ) ; end lambda
                                     set '(
                                          ) ; end mostly-unreachable args
                 ) ; end mostly-unreachable
      ) ; end define
      (define-values (more? get
                     ) ; end more?
                     (sequence-generate (in st
                                        ) ; end in
                     ) ; end sequence-generate
      ) ; end define-values
      (test #t more?
      ) ; end test
      (collect-garbage
      ) ; end collect-garbage
      (test #t 'element (ok? (get
                             ) ; end get
                        ) ; end ok?
      ) ; end test
      (test #f more?
      ) ; end test
    ) ; end for
  ) ; end when

  ;; a sequence does not retain the entry that is being processed
  (let ([st (mostly-unreachable (lambda () (make kind weakness
                                           ) ; end make
                                ) ; end lambda
                                set '(
                                     ) ; end mostly-unreachable args
            ) ; end mostly-unreachable
        ] ; end st
       ) ; end let args
    (test 0 'not-retained
          (for/last ([(k v) st
                     ] ; end clause
                    ) ; end for/last args
            (collect-garbage
            ) ; end collect-garbage
            (count st
            ) ; end count
          ) ; end for/last
    ) ; end test
  ) ; end let

  ;; Entries of the first table that disappear while two tables with
  ;; the same number of entries are compared do not hide an entry that
  ;; only the second one has.  Which of its two entries is compared
  ;; first is unspecified, so there are several tables.
  (test #f 'equal
        (for/or ([i (in-range 20
                    ) ; end in-range
                 ] ; end i
                ) ; end for/or args
          (define a (make kind weakness
                    ) ; end make
          ) ; end define
          (define b (make kind weakness
                    ) ; end make
          ) ; end define
          (define k (vector 'shared i
                    ) ; end vector
          ) ; end define
          (define others (box (vector 'only-in-a i
                              ) ; end vector
                         ) ; end box
          ) ; end define
          (define only-in-b (vector 'only-in-b i
                            ) ; end vector
          ) ; end define
          (struct v (
                    ) ; end struct args
            #:property prop:equal+hash
            (list (lambda (x y recur)
                    (when (unbox others
                          ) ; end unbox
                      (set-box! others #f
                      ) ; end set-box!
                      (collect-garbage
                      ) ; end collect-garbage
                    ) ; end when
                    #t
                  ) ; end lambda
                  (lambda (x recur) 1
                  ) ; end lambda
                  (lambda (x recur) 1
                  ) ; end lambda
            ) ; end list
          ) ; end struct
          (set a k (v
                   ) ; end v
          ) ; end set
          (set a (unbox others
                 ) ; end unbox
                 (v
                 ) ; end v
          ) ; end set
          (set b k (v
                   ) ; end v
          ) ; end set
          (set b only-in-b (v
                           ) ; end v
          ) ; end set
          (begin0
            (equal? a b
            ) ; end equal?
            (void (vector-ref k 0
                  ) ; end vector-ref
                  (vector-ref only-in-b 0
                  ) ; end vector-ref
            ) ; end void
          ) ; end begin0
        ) ; end for/or
  ) ; end test

  ;; the hash code covers the live entries
  (let ([st (mostly-unreachable (lambda () (make kind weakness
                                           ) ; end make
                                ) ; end lambda
                                set '(
                                     ) ; end mostly-unreachable args
            ) ; end mostly-unreachable
        ] ; end st
       ) ; end let args
    (collect-garbage
    ) ; end collect-garbage
    (test (equal-hash-code (make kind weakness
                           ) ; end make
          ) ; end equal-hash-code
          equal-hash-code st
    ) ; end test
  ) ; end let
) ; end for*

;; The callback of a traversal can remove other entries, which are
;; then not visited.
(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
      [calls 0
      ] ; end calls
     ) ; end let args
  (for ([i (in-range 20
           ) ; end in-range
        ] ; end i
       ) ; end for args
    (swisstable-set! st i i
    ) ; end swisstable-set!
  ) ; end for
  (swisstable-for-each st
                       (lambda (k v)
                         (set! calls (add1 calls
                                     ) ; end add1
                         ) ; end set!
                         (for ([i (in-range 20
                                  ) ; end in-range
                               ] ; end i
                               #:unless (= i k
                                        ) ; end =
                              ) ; end for args
                           (swisstable-remove! st i
                           ) ; end swisstable-remove!
                         ) ; end for
                       ) ; end lambda
  ) ; end swisstable-for-each
  (test 1 'calls calls
  ) ; end test
  (test 1 swisstable-count st
  ) ; end test
) ; end let
;; the results of the callback are ignored
(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
     ) ; end let args
  (swisstable-set! st 1 1
  ) ; end swisstable-set!
  (test (void
        ) ; end void
        swisstable-for-each st (lambda (k v) (values k v
                                             ) ; end values
                               ) ; end lambda
  ) ; end test
) ; end let

;; the optional result for a position without an entry
(let ([st (make-swisstable
          ) ; end make-swisstable
      ] ; end st
     ) ; end let args
  (swisstable-set! st 'a 1
  ) ; end swisstable-set!
  (define i (swisstable-iterate-first st
            ) ; end swisstable-iterate-first
  ) ; end define
  (test 'a swisstable-iterate-key st i 'bad
  ) ; end test
  (test 1 swisstable-iterate-value st i 'bad
  ) ; end test
  (test '(a 1
         ) ; end a
        call-with-values (lambda () (swisstable-iterate-key+value st i 'bad
                                    ) ; end swisstable-iterate-key+value
                         ) ; end lambda
                         list
  ) ; end test
  (swisstable-remove! st 'a
  ) ; end swisstable-remove!
  (for ([i (in-list (list i 1000 (most-positive-fixnum
                                 ) ; end most-positive-fixnum
                                 (expt 2 100
                                 ) ; end expt
                    ) ; end list
           ) ; end in-list
        ] ; end i
       ) ; end for args
    (test 'bad swisstable-iterate-key st i 'bad
    ) ; end test
    (test 'bad swisstable-iterate-value st i 'bad
    ) ; end test
    (test '(bad bad
           ) ; end bad
          call-with-values (lambda () (swisstable-iterate-key+value st i 'bad
                                      ) ; end swisstable-iterate-key+value
                           ) ; end lambda
                           list
    ) ; end test
    (err/rt-test (swisstable-iterate-key st i
                 ) ; end swisstable-iterate-key
                 exn:fail:contract?
    ) ; end err/rt-test
    (err/rt-test (swisstable-iterate-value st i
                 ) ; end swisstable-iterate-value
                 exn:fail:contract?
    ) ; end err/rt-test
    (err/rt-test (swisstable-iterate-key+value st i
                 ) ; end swisstable-iterate-key+value
                 exn:fail:contract?
    ) ; end err/rt-test
  ) ; end for
  (err/rt-test (swisstable-iterate-key st 'x 'bad
               ) ; end swisstable-iterate-key
               exn:fail:contract?
  ) ; end err/rt-test
) ; end let

;; Overwriting an entry with an equal key keeps the key of the entry,
;; so the value has to last as long as that key.
(for* ([backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [kind (in-list '(eqv equal)
             ) ; end in-list
       ] ; end kind
       [weakness (in-list '(weak ephemeron)
                 ) ; end in-list
       ] ; end weakness
      ) ; end for* args
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define (make-key
          ) ; end make-key
    (string->number "1267650600228229401496703205376"
    ) ; end string->number
  ) ; end define
  (define st (make kind weakness
             ) ; end make
  ) ; end define
  (define k (make-key
            ) ; end make-key
  ) ; end define
  (set st k (list 'old
            ) ; end list
  ) ; end set
  (set st (make-key
          ) ; end make-key
          (list 'new
          ) ; end list
  ) ; end set
  (collect-garbage
  ) ; end collect-garbage
  (test '(new
         ) ; end new
        ref st k 'none
  ) ; end test
  (test 1 count st
  ) ; end test
  (test '(new
         ) ; end new
        value st (first st
                 ) ; end first
                 'none
  ) ; end test
  (set st (make-key
          ) ; end make-key
          (list 'newer
          ) ; end list
  ) ; end set
  (collect-garbage
  ) ; end collect-garbage
  (test '(newer
         ) ; end newer
        ref st k 'none
  ) ; end test
  ;; and no longer than that
  (let ([entry (make-weak-box (list 'dropped
                              ) ; end list
               ) ; end make-weak-box
        ] ; end entry
       ) ; end let args
    (set st (vector 'dropped
            ) ; end vector
            (weak-box-value entry
            ) ; end weak-box-value
    ) ; end set
    (collect-garbage
    ) ; end collect-garbage
    (when (eq? weakness 'ephemeron
          ) ; end eq?
      (test #f weak-box-value entry
      ) ; end test
    ) ; end when
    (test 1 count st
    ) ; end test
  ) ; end let
  (test #t number? k
  ) ; end test
) ; end for*

;; Collections at arbitrary points, caused by another thread: a key
;; or value that is delivered is one that was added, and traversals
;; do not fail.
(for* ([backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [weakness (in-list '(weak ephemeron)
                 ) ; end in-list
       ] ; end weakness
      ) ; end for* args
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  ;; the default for a missing entry is an exception
  (define (fetch get st i
          ) ; end fetch
    (cond
      [(eq? name 'fallback
       ) ; end eq?
       (get st i 'none
       ) ; end get
      ] ; end clause
      [else
       (with-handlers ([exn:fail:contract? (lambda (e)
                                             (if (eq? get key+value
                                                 ) ; end eq?
                                                 (values 'none 'none
                                                 ) ; end values
                                                 'none
                                             ) ; end if
                                           ) ; end lambda
                       ] ; end exn:fail:contract?
                      ) ; end with-handlers args
         (get st i
         ) ; end get
       ) ; end with-handlers
      ] ; end else
    ) ; end cond
  ) ; end define
  (define stop (+ (current-inexact-monotonic-milliseconds
                  ) ; end current-inexact-monotonic-milliseconds
                  1000
               ) ; end +
  ) ; end define
  (define allocator
    (thread (lambda ()
              (let loop (
                        ) ; end loop args
                (when (< (current-inexact-monotonic-milliseconds
                         ) ; end current-inexact-monotonic-milliseconds
                         stop
                      ) ; end <
                  (for/list ([i (in-range 500
                                ) ; end in-range
                             ] ; end i
                            ) ; end for/list args
                    (make-vector 60 i
                    ) ; end make-vector
                  ) ; end for/list
                  (loop
                  ) ; end loop
                ) ; end when
              ) ; end let
            ) ; end lambda
    ) ; end thread
  ) ; end define
  (define bad
    (let loop ([bad 0
               ] ; end bad
              ) ; end loop args
      (cond
        [(< (current-inexact-monotonic-milliseconds
            ) ; end current-inexact-monotonic-milliseconds
            stop
         ) ; end <
         (define st (make 'eq weakness
                    ) ; end make
         ) ; end define
         (for ([i (in-range 8
                  ) ; end in-range
               ] ; end i
              ) ; end for args
           (set st (vector i
                   ) ; end vector
                   i
           ) ; end set
         ) ; end for
         (define positions
           (let loop ([i (first st
                         ) ; end first
                      ] ; end i
                     ) ; end loop args
             (if i
                 (cons i (loop (next st i
                               ) ; end next
                         ) ; end loop
                 ) ; end cons
                 '(
                  ) ; end if args
             ) ; end if
           ) ; end let
         ) ; end define
         (loop
          (let again ([n 200
                      ] ; end n
                      [bad bad
                      ] ; end bad
                     ) ; end again args
            (define-values (live new-bad
                           ) ; end live
              (for/fold ([live 0
                         ] ; end live
                         [bad bad
                         ] ; end bad
                        ) ; end for/fold args
                        ([i (in-list positions
                            ) ; end in-list
                         ] ; end i
                        ) ; end for/fold args
                (define k (fetch key st i
                          ) ; end fetch
                ) ; end define
                (define v (fetch value st i
                          ) ; end fetch
                ) ; end define
                (define-values (k2 v2
                               ) ; end k2
                               (fetch key+value st i
                               ) ; end fetch
                ) ; end define-values
                (values (if (eq? k2 'none
                            ) ; end eq?
                            live (add1 live
                                 ) ; end add1
                        ) ; end if
                        (if (and (or (vector? k
                                     ) ; end vector?
                                     (eq? k 'none
                                     ) ; end eq?
                                 ) ; end or
                                 (or (fixnum? v
                                     ) ; end fixnum?
                                     (eq? v 'none
                                     ) ; end eq?
                                 ) ; end or
                                 (or (and (vector? k2
                                          ) ; end vector?
                                          (eqv? v2 (vector-ref k2 0
                                                   ) ; end vector-ref
                                          ) ; end eqv?
                                     ) ; end and
                                     (and (eq? k2 'none
                                          ) ; end eq?
                                          (eq? v2 'none
                                          ) ; end eq?
                                     ) ; end and
                                 ) ; end or
                            ) ; end and
                            bad
                            (add1 bad
                            ) ; end add1
                        ) ; end if
                ) ; end values
              ) ; end for/fold
            ) ; end define-values
            (if (or (zero? n
                    ) ; end zero?
                    (zero? live
                    ) ; end zero?
                ) ; end or
                new-bad
                (again (sub1 n
                       ) ; end sub1
                       new-bad
                ) ; end again
            ) ; end if
          ) ; end let
         ) ; end loop
        ] ; end clause
        [else bad
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end define
  (thread-wait allocator
  ) ; end thread-wait
  (test 0 'bad bad
  ) ; end test
) ; end for*

;; A collection while a table is being counted, or while an insertion
;; rebuilds it: the next count is correct.
(let ([size (* 7 32768
            ) ; end *
      ] ; end size
     ) ; end let args
     ; the most entries for the capacity
  (for* ([rebuild? (in-list '(#f #t)
                   ) ; end in-list
         ] ; end rebuild?
         [kind (in-list '(eq equal)
               ) ; end in-list
         ] ; end kind
         [weakness (in-list '(weak ephemeron)
                   ) ; end in-list
         ] ; end weakness
        ) ; end for* args
    (define st (raw:make-swisstable kind weakness size
               ) ; end raw:make-swisstable
    ) ; end define
    (define keys (box (for/list ([i (in-range size
                                    ) ; end in-range
                                 ] ; end i
                                ) ; end for/list args
                        (define k (number->string i
                                  ) ; end number->string
                        ) ; end define
                        (swisstable-set! st k i
                        ) ; end swisstable-set!
                        k
                      ) ; end for/list
                 ) ; end box
    ) ; end define
    (define extra (string #\x
                  ) ; end string
    ) ; end define
    (collect-garbage 'minor
    ) ; end collect-garbage
    (when rebuild?
      ;; otherwise, the insertion would sweep first
      (swisstable-count st
      ) ; end swisstable-count
    ) ; end when
    (sleep 0
    ) ; end sleep
    (define other
      (thread (lambda ()
                (set-box! keys #f
                ) ; end set-box!
                (collect-garbage
                ) ; end collect-garbage
              ) ; end lambda
      ) ; end thread
    ) ; end define
    ;; `other` runs when this thread's time slice ends, which is
    ;; normally during the sweep or the rebuild
    (if rebuild?
        (swisstable-set! st extra 'extra
        ) ; end swisstable-set!
        (swisstable-count st
        ) ; end swisstable-count
    ) ; end if
    (thread-wait other
    ) ; end thread-wait
    (test (for/sum ([k (in-swisstable-keys st
                       ) ; end in-swisstable-keys
                    ] ; end k
                   ) ; end for/sum args
                   1
          ) ; end for/sum
          swisstable-count st
    ) ; end test
    (test (if rebuild? 'extra 'none
          ) ; end if
          swisstable-ref st extra 'none
    ) ; end test
  ) ; end for*
) ; end let

;; Two tables that have the same entries at every moment are equal,
;; whenever entries are collected: here, a collection happens before
;; and after each step of the comparison, or between the two counts.
(for* ([backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [kind (in-list '(eq eqv equal
                       ) ; end eq
             ) ; end in-list
       ] ; end kind
       [weakness (in-list '(weak ephemeron
                           ) ; end weak
                 ) ; end in-list
       ] ; end weakness
      ) ; end form
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define ((collecting proc) . args
          ) ; end form
    (collect-garbage 'minor
    ) ; end collect-garbage
    (begin0
      (apply proc args
      ) ; end apply
      (collect-garbage 'minor
      ) ; end collect-garbage
    ) ; end begin0
  ) ; end define
  (define same?
    (make-swisstable-equal (lambda (v) #t
                           ) ; end lambda
                           (lambda (st) kind
                           ) ; end lambda
                           (lambda (st) weakness
                           ) ; end lambda
                           (collecting count
                           ) ; end collecting
                           (collecting first
                           ) ; end collecting
                           (collecting next
                           ) ; end collecting
                           (collecting key+value
                           ) ; end collecting
                           (collecting ref
                           ) ; end collecting
    ) ; end make-swisstable-equal
  ) ; end define
  ;; the unreachable keys of both tables are the same objects
  (define (tables kept
          ) ; end tables
    (define a (make kind weakness
              ) ; end make
    ) ; end define
    (define b (make kind weakness
              ) ; end make
    ) ; end define
    (for ([k (in-list (append (for/list ([i (in-range 20
                                            ) ; end in-range
                                         ] ; end i
                                        ) ; end form
                                (vector 'dropped i
                                ) ; end vector
                              ) ; end for/list
                              kept
                      ) ; end append
             ) ; end in-list
          ] ; end k
          [i (in-naturals
             ) ; end in-naturals
          ] ; end i
         ) ; end form
      (set a k i
      ) ; end set
      (set b k i
      ) ; end set
    ) ; end for
    (values a b
    ) ; end values
  ) ; end define
  (define kept (list (vector 'kept 0) (vector 'kept 1
                                      ) ; end vector
               ) ; end list
  ) ; end define
  (let-values ([(a b) (tables kept
                      ) ; end tables
               ] ; end clause
              ) ; end form
    (test #t same? a b eqv?
    ) ; end test
  ) ; end let-values
  ;; keys of both tables that are collected between the two counts
  (let* ([held (box (for/list ([i (in-range 20
                                  ) ; end in-range
                               ] ; end i
                              ) ; end for/list args
                      (vector 'held i
                      ) ; end vector
                    ) ; end for/list
               ) ; end box
         ] ; end held
         [a (make kind weakness
            ) ; end make
         ] ; end a
         [b (make kind weakness
            ) ; end make
         ] ; end b
        ) ; end let* args
    (for ([k (in-list (append (unbox held
                              ) ; end unbox
                              kept
                      ) ; end append
             ) ; end in-list
          ] ; end k
          [i (in-naturals
             ) ; end in-naturals
          ] ; end i
         ) ; end for args
      (set a k i
      ) ; end set
      (set b k i
      ) ; end set
    ) ; end for
    (define same/release?
      (make-swisstable-equal (lambda (v) #t
                             ) ; end lambda
                             (lambda (st) kind
                             ) ; end lambda
                             (lambda (st) weakness
                             ) ; end lambda
                             (lambda (st
                                     ) ; end lambda args
                               (begin0
                                 (count st
                                 ) ; end count
                                 (when (unbox held
                                       ) ; end unbox
                                   (set-box! held #f
                                   ) ; end set-box!
                                   (collect-garbage
                                   ) ; end collect-garbage
                                 ) ; end when
                               ) ; end begin0
                             ) ; end lambda
                             first next key+value ref
      ) ; end make-swisstable-equal
    ) ; end define
    (test #t same/release? a b eqv?
    ) ; end test
    (test 2 count b
    ) ; end test
  ) ; end let*
  (let-values ([(a b) (tables kept
                      ) ; end tables
               ] ; end clause
              ) ; end form
    (test #t equal? a b
    ) ; end test
    ;; an entry that only one of the tables has, or another value
    (define extra (vector 'extra
                  ) ; end vector
    ) ; end define
    (set a extra 1
    ) ; end set
    (test #f same? a b eqv?
    ) ; end test
    (test #f same? b a eqv?
    ) ; end test
    (set b extra 2
    ) ; end set
    (test #f same? a b eqv?
    ) ; end test
    (set b extra 1
    ) ; end set
    (test #t same? a b eqv?
    ) ; end test
    (test #t vector? extra
    ) ; end test
  ) ; end let-values
  (test 2 length kept
  ) ; end test
) ; end for*

;; The work of a sweep is bounded: with frequent collections, a
;; mutation, an iteration start, or `empty?` on a large table does not
;; sweep it every time, and a count does so once per collection.  The limits are
;; far above the normal times, and far below the times for a sweep in
;; every operation.
(let (
     ) ; end form
  (define size 300000
  ) ; end define
  (define keys (for/vector #:length size ([i (in-range size
                                             ) ; end in-range
                                          ] ; end i
                                         ) ; end form
                 (box i
                 ) ; end box
               ) ; end for/vector
  ) ; end define
  (define limit 20000
  ) ; end define
  (define (now) (current-inexact-monotonic-milliseconds
                ) ; end current-inexact-monotonic-milliseconds
  ) ; end define
  (for ([start-thread (in-list (list thread
                                     (lambda (thunk) (thread #:pool 'own thunk
                                                     ) ; end thread
                                     ) ; end lambda
                               ) ; end list
                      ) ; end in-list
        ] ; end start-thread
        [count? (in-list '(#t #f
                          ) ; end #t
                ) ; end in-list
        ] ; end count?
       ) ; end form
    (define st (raw:make-swisstable 'eq 'weak size
               ) ; end raw:make-swisstable
    ) ; end define
    (for ([k (in-vector keys
             ) ; end in-vector
          ] ; end k
         ) ; end form
      (swisstable-set! st k 0
      ) ; end swisstable-set!
    ) ; end for
    (define done? #f
    ) ; end define
    (define allocator
      (start-thread (lambda (
                            ) ; end form
                      (let loop (
                                ) ; end form
                        (unless done?
                          (for/list ([i (in-range 300
                                        ) ; end in-range
                                     ] ; end i
                                    ) ; end form
                            (make-vector 60 i
                            ) ; end make-vector
                          ) ; end for/list
                          (loop
                          ) ; end loop
                        ) ; end unless
                      ) ; end let
                    ) ; end lambda
      ) ; end start-thread
    ) ; end define
    (define (within-limit? n op
            ) ; end within-limit?
      (define stop (+ (now) limit
                   ) ; end +
      ) ; end define
      (for/and ([i (in-range n
                   ) ; end in-range
                ] ; end i
               ) ; end form
        (op (vector-ref keys (modulo (* i 7919) size
                             ) ; end modulo
            ) ; end vector-ref
        ) ; end op
        (< (now) stop
        ) ; end <
      ) ; end for/and
    ) ; end define
    (test #t 'set! (within-limit? 200000 (lambda (k) (swisstable-set! st k 1
                                                     ) ; end swisstable-set!
                                         ) ; end lambda
                   ) ; end within-limit?
    ) ; end test
    (test #t 'remove! (within-limit? 200000 (lambda (k
                                                    ) ; end k
                                              (swisstable-remove! st k
                                              ) ; end swisstable-remove!
                                              (swisstable-set! st k 2
                                              ) ; end swisstable-set!
                                            ) ; end lambda
                      ) ; end within-limit?
    ) ; end test
    ;; the other backend sweeps in every count and iteration start
    (when (raw:swisstable-runtime-adapter-core-available?
          ) ; end raw:swisstable-runtime-adapter-core-available?
      (when count?
        (test #t 'count (within-limit? 200000 (lambda (k) (swisstable-count st
                                                          ) ; end swisstable-count
                                              ) ; end lambda
                        ) ; end within-limit?
        ) ; end test
      ) ; end when
      (test #t 'iterate-first (within-limit? 200000
                                             (lambda (k) (swisstable-iterate-first st
                                                         ) ; end swisstable-iterate-first
                                             ) ; end lambda
                              ) ; end within-limit?
      ) ; end test
      ;; does not need the exact count
      (test #t 'empty? (within-limit? 5000000
                                      (lambda (k) (swisstable-empty? st
                                                  ) ; end swisstable-empty?
                                      ) ; end lambda
                       ) ; end within-limit?
      ) ; end test
    ) ; end when
    (set! done? #t
    ) ; end set!
    (thread-wait allocator
    ) ; end thread-wait
    (test size swisstable-count st
    ) ; end test
  ) ; end for
) ; end let

;; Entries with collected keys do not make a table grow, and their
;; values are released while the table is only mutated.  At most 6000
;; keys are not collected yet when the table is rebuilt, and those are
;; less than half of 16384 slots.
(for* ([backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [kind (in-list '(eq equal
                       ) ; end eq
             ) ; end in-list
       ] ; end kind
       [weakness (in-list '(weak ephemeron
                           ) ; end weak
                 ) ; end in-list
       ] ; end weakness
      ) ; end form
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define st (make kind weakness
             ) ; end make
  ) ; end define
  (define released
    (for/list ([i (in-range 60000
                  ) ; end in-range
               ] ; end i
              ) ; end form
      (when (zero? (modulo i 6000
                   ) ; end modulo
            ) ; end zero?
        (collect-garbage
        ) ; end collect-garbage
      ) ; end when
      (define v (vector 'value i
                ) ; end vector
      ) ; end define
      (set st (vector 'key i) v
      ) ; end set
      (and (= i 0) (make-weak-box v
                   ) ; end make-weak-box
      ) ; end and
    ) ; end for/list
  ) ; end define
  (collect-garbage
  ) ; end collect-garbage
  (test #f 'released (weak-box-value (car released
                                     ) ; end car
                     ) ; end weak-box-value
  ) ; end test
  (test #t 'capacity (<= (vector-ref ((if (eq? name 'public
                                          ) ; end eq?
                                          swisstable-stats
                                          fb:swisstable-stats
                                      ) ; end if
                                      st
                                     ) ; end form
                                     1
                         ) ; end vector-ref
                         16384
                     ) ; end <=
  ) ; end test
) ; end for*
(when (raw:swisstable-runtime-adapter-core-available?
      ) ; end raw:swisstable-runtime-adapter-core-available?
  (define st (make-swisstable-weak-eq
             ) ; end make-swisstable-weak-eq
  ) ; end define
  (define kept (box 'kept
               ) ; end box
  ) ; end define
  ;; the keys stay reachable until a sweep has just happened
  (define keys (box (for/list ([i (in-range 100
                                  ) ; end in-range
                               ] ; end i
                              ) ; end form
                      (box i
                      ) ; end box
                    ) ; end for/list
               ) ; end box
  ) ; end define
  (define dropped
    (for/list ([k (in-list (unbox keys
                           ) ; end unbox
                  ) ; end in-list
               ] ; end k
              ) ; end form
      (define v (vector (unbox k
                        ) ; end unbox
                ) ; end vector
      ) ; end define
      (swisstable-set! st k v
      ) ; end swisstable-set!
      (make-weak-box v
      ) ; end make-weak-box
    ) ; end for/list
  ) ; end define
  (collect-garbage
  ) ; end collect-garbage
  (test 100 swisstable-count st
  ) ; end test
  (set-box! keys #f
  ) ; end set-box!
  ;; the first mutation after the collection removes the entries; no
  ;; other OS thread allocates here, so no collection runs during
  ;; that sweep
  (collect-garbage
  ) ; end collect-garbage
  (swisstable-set! st kept 1
  ) ; end swisstable-set!
  (collect-garbage
  ) ; end collect-garbage
  (test '() 'released (filter weak-box-value dropped
                      ) ; end filter
  ) ; end test
  (test 1 swisstable-ref st kept
  ) ; end test
  (test #f swisstable-empty? st
  ) ; end test
) ; end when

;; `swisstable-empty?` of a weak table does not count it, and entries
;; with collected keys do not make it #f
(for ([make (in-list (list make-swisstable-weak-eq
                           make-swisstable-weak
                           make-swisstable-ephemeron-eqv
                           make-swisstable-ephemeron
                     ) ; end list
            ) ; end in-list
       ] ; end make
      ) ; end form
  (define st (make
             ) ; end make
  ) ; end define
  (define kept (box 'kept
               ) ; end box
  ) ; end define
  (test #t swisstable-empty? st
  ) ; end test
  (for ([i (in-range 50
           ) ; end in-range
        ] ; end i
       ) ; end form
    (swisstable-set! st (box i) i
    ) ; end swisstable-set!
  ) ; end for
  (swisstable-set! st kept 'v
  ) ; end swisstable-set!
  (collect-garbage
  ) ; end collect-garbage
  (test #f swisstable-empty? st
  ) ; end test
  (swisstable-remove! st kept
  ) ; end swisstable-remove!
  (test #t swisstable-empty? st
  ) ; end test
  (for ([i (in-range 50
           ) ; end in-range
        ] ; end i
       ) ; end form
    (swisstable-set! st (box i) i
    ) ; end swisstable-set!
  ) ; end for
  (collect-garbage
  ) ; end collect-garbage
  (test #t swisstable-empty? st
  ) ; end test
  (test 0 swisstable-count st
  ) ; end test
  (swisstable-set! st kept 'v
  ) ; end swisstable-set!
  (test #f swisstable-empty? st
  ) ; end test
) ; end for

;; `swisstable-empty?` and `dict-empty?` of a large table that removals
;; left with one entry, in its last slot, do not scan the table when it
;; holds its keys strongly or when no collection has happened since the
;; last sweep; the other backend counts a weak table, which sweeps it.
;; The limit is far above the normal time and far below the time for a
;; scan in every call.
(for* ([backend (in-list '(public fallback
                          ) ; end public
                ) ; end in-list
       ] ; end backend
       [weakness (in-list '(strong weak ephemeron
                           ) ; end strong
                 ) ; end in-list
       ] ; end weakness
      ) ; end form
  (define public? (eq? backend 'public
                  ) ; end eq?
  ) ; end define
  (define size 200000
  ) ; end define
  (define st (if public?
                 (raw:make-swisstable 'eq weakness
                 ) ; end raw:make-swisstable
                 (fb:make-swisstable 'eq weakness 0
                 ) ; end fb:make-swisstable
             ) ; end if
  ) ; end define
  (define-values (set remove! first next key empty?
                 ) ; end set
    (if public?
        (values swisstable-set! swisstable-remove! swisstable-iterate-first
                swisstable-iterate-next swisstable-iterate-key swisstable-empty?
        ) ; end values
        (values fb:swisstable-set! fb:swisstable-remove! fb:swisstable-iterate-first
                fb:swisstable-iterate-next
                (lambda (st i
                        ) ; end lambda args
                  (fb:swisstable-iterate-key st i #f
                  ) ; end fb:swisstable-iterate-key
                ) ; end lambda
                fb:swisstable-empty?
        ) ; end values
    ) ; end if
  ) ; end define-values
  (define keys (for/list ([i (in-range size
                                       ) ; end in-range
                          ] ; end i
                         ) ; end form
                 (box i
                 ) ; end box
               ) ; end for/list
  ) ; end define
  (for ([k (in-list keys
           ) ; end in-list
        ] ; end k
       ) ; end form
    (set st k 0
    ) ; end set
  ) ; end for
  (define kept (key st (let loop ([i (first st
                                     ) ; end first
                                  ] ; end i
                                  [last #f
                                  ] ; end last
                                 ) ; end loop args
                         (if i
                             (loop (next st i
                                   ) ; end next
                                   i
                             ) ; end loop
                             last
                         ) ; end if
                       ) ; end let
               ) ; end key
  ) ; end define
  (for ([k (in-list keys
           ) ; end in-list
        ] ; end k
       ) ; end form
    (unless (eq? k kept
            ) ; end eq?
      (remove! st k
      ) ; end remove!
    ) ; end unless
  ) ; end for
  (set! keys #f
  ) ; end set!
  (collect-garbage
  ) ; end collect-garbage
  (test 1 (if public? swisstable-count fb:swisstable-count
          ) ; end if
        st
  ) ; end test
  (when (or (eq? weakness 'strong
            ) ; end eq?
            (and public?
                 (raw:swisstable-runtime-adapter-core-available?
                 ) ; end raw:swisstable-runtime-adapter-core-available?
            ) ; end and
        ) ; end or
    (for ([op (in-list (list empty? dict-empty?
                       ) ; end list
              ) ; end in-list
          ] ; end op
         ) ; end form
      (define stop (+ (current-inexact-monotonic-milliseconds
                      ) ; end current-inexact-monotonic-milliseconds
                      5000
                   ) ; end +
      ) ; end define
      (test #t (list 'constant-time backend weakness op
               ) ; end list
            (for/and ([i (in-range 100000
                         ) ; end in-range
                      ] ; end i
                     ) ; end form
              (and (not (op st
                        ) ; end op
                   ) ; end not
                   (< (current-inexact-monotonic-milliseconds
                      ) ; end current-inexact-monotonic-milliseconds
                      stop
                   ) ; end <
              ) ; end and
            ) ; end for/and
      ) ; end test
    ) ; end for
  ) ; end when
  (test #f empty? st
  ) ; end test
  (test #f dict-empty? st
  ) ; end test
  (remove! st kept
  ) ; end remove!
  (test #t empty? st
  ) ; end test
  (test #t dict-empty? st
  ) ; end test
) ; end for

;; The same while a parallel thread allocates, so that a collection can
;; happen during each sweep of the table and its count is not known to
;; be exact afterwards: `swisstable-empty?` does not scan the table in
;; every call.  The table is large enough for a sweep to take longer
;; than the time between two collections.
(when (raw:swisstable-runtime-adapter-core-available?
      ) ; end raw:swisstable-runtime-adapter-core-available?
  (for ([weakness (in-list '(weak ephemeron
                            ) ; end weak
                  ) ; end in-list
        ] ; end weakness
       ) ; end form
    (define st (raw:make-swisstable 'eq weakness
               ) ; end raw:make-swisstable
    ) ; end define
    (define keys (for/list ([i (in-range 1000000
                                          ) ; end in-range
                            ] ; end i
                           ) ; end form
                   (box i
                   ) ; end box
                 ) ; end for/list
    ) ; end define
    (for ([k (in-list keys
             ) ; end in-list
          ] ; end k
         ) ; end form
      (swisstable-set! st k 0
      ) ; end swisstable-set!
    ) ; end for
    (define kept (swisstable-iterate-key
                  st
                  (let loop ([i (swisstable-iterate-first st
                                ) ; end swisstable-iterate-first
                             ] ; end i
                             [last #f
                             ] ; end last
                            ) ; end loop args
                    (if i
                        (loop (swisstable-iterate-next st i
                              ) ; end swisstable-iterate-next
                              i
                        ) ; end loop
                        last
                    ) ; end if
                  ) ; end let
                 ) ; end swisstable-iterate-key
    ) ; end define
    (for ([k (in-list keys
             ) ; end in-list
          ] ; end k
         ) ; end form
      (unless (eq? k kept
              ) ; end eq?
        (swisstable-remove! st k
        ) ; end swisstable-remove!
      ) ; end unless
    ) ; end for
    (set! keys #f
    ) ; end set!
    (define done? #f
    ) ; end define
    (define allocator
      (thread #:pool 'own
              (lambda (
                      ) ; end form
                (let loop (
                          ) ; end form
                  (unless done?
                    (for/list ([i (in-range 300
                                  ) ; end in-range
                               ] ; end i
                              ) ; end form
                      (make-vector 60 i
                      ) ; end make-vector
                    ) ; end for/list
                    (loop
                    ) ; end loop
                  ) ; end unless
                ) ; end let
              ) ; end lambda
      ) ; end thread
    ) ; end define
    (define stop (+ (current-inexact-monotonic-milliseconds
                    ) ; end current-inexact-monotonic-milliseconds
                    20000
                 ) ; end +
    ) ; end define
    (test #t (list 'empty?-while-allocating weakness
             ) ; end list
          (for/and ([i (in-range 1000000
                       ) ; end in-range
                    ] ; end i
                   ) ; end form
            (and (not (swisstable-empty? st
                      ) ; end swisstable-empty?
                 ) ; end not
                 (< (current-inexact-monotonic-milliseconds
                    ) ; end current-inexact-monotonic-milliseconds
                    stop
                 ) ; end <
            ) ; end and
          ) ; end for/and
    ) ; end test
    (set! done? #t
    ) ; end set!
    (thread-wait allocator
    ) ; end thread-wait
    (swisstable-remove! st kept
    ) ; end swisstable-remove!
    (test #t swisstable-empty? st
    ) ; end test
  ) ; end for
) ; end when

;; A lookup can be the last use of a key, and it finds the entry of
;; that key even when a collection happens in the meantime.
(for ([backend (in-list swisstable-backends
               ) ; end in-list
      ] ; end backend
     ) ; end form
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define stop (+ (current-inexact-monotonic-milliseconds) 1000
               ) ; end +
  ) ; end define
  (define (running?) (< (current-inexact-monotonic-milliseconds) stop
                     ) ; end <
  ) ; end define
  (define collector
    (thread #:pool 'own
            (lambda (
                    ) ; end form
              (let loop (
                        ) ; end form
                (when (running?
                      ) ; end running?
                  (for ([i (in-range 50
                           ) ; end in-range
                        ] ; end i
                       ) ; end form
                    (make-vector 200 i
                    ) ; end make-vector
                  ) ; end for
                  (collect-garbage 'minor
                  ) ; end collect-garbage
                  (sleep 0
                  ) ; end sleep
                  (loop
                  ) ; end loop
                ) ; end when
              ) ; end let
            ) ; end lambda
    ) ; end thread
  ) ; end define
  (define lost
    (let loop ([lost 0
               ] ; end lost
              ) ; end form
      (cond
        [(running?
         ) ; end running?
         (define st (make 'eq 'ephemeron
                    ) ; end make
         ) ; end define
         (define keys (for/vector ([i (in-range 100
                                      ) ; end in-range
                                   ] ; end i
                                  ) ; end form
                        (define k (box i
                                  ) ; end box
                        ) ; end define
                        (set st k i
                        ) ; end set
                        k
                      ) ; end for/vector
         ) ; end define
         (loop
          (for/fold ([lost lost]) ([i (in-range 100
                                      ) ; end in-range
                                   ] ; end i
                                  ) ; end form
            (define v (ref st
                           (begin0
                             (vector-ref keys i
                             ) ; end vector-ref
                             (vector-set! keys i #f
                             ) ; end vector-set!
                           ) ; end begin0
                           'none
                      ) ; end ref
            ) ; end define
            (if (eqv? v i) lost (add1 lost
                                ) ; end add1
            ) ; end if
          ) ; end for/fold
         ) ; end loop
        ] ; end clause
        [else lost
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end define
  (thread-wait collector
  ) ; end thread-wait
  (test 0 'lost lost
  ) ; end test
) ; end for

;; the table is checked with every index, also when there is a result
;; for a bad index
(for ([i (in-list (list 0 1000 (most-positive-fixnum) (expt 2 100
                                                      ) ; end expt
                  ) ; end list
         ) ; end in-list
      ] ; end i
     ) ; end form
  (for ([get (in-list (list swisstable-iterate-key swisstable-iterate-value
                            swisstable-iterate-key+value
                      ) ; end list
             ) ; end in-list
        ] ; end get
       ) ; end form
    (err/rt-test (get 5 i) exn:fail:contract? #rx"swisstable[?]"
    ) ; end err/rt-test
    (err/rt-test (get 5 i 'bad) exn:fail:contract? #rx"swisstable[?]"
    ) ; end err/rt-test
  ) ; end for
  (err/rt-test (swisstable-iterate-next 5 i) exn:fail:contract?
               #rx"swisstable[?]"
  ) ; end err/rt-test
) ; end for

;; the dictionary operations that make a new table
(for* ([backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [kind (in-list '(eq eqv equal
                       ) ; end eq
             ) ; end in-list
       ] ; end kind
       [weakness (in-list '(strong weak ephemeron
                           ) ; end strong
                 ) ; end in-list
       ] ; end weakness
      ) ; end form
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define (check-new new st entries
          ) ; end check-new
    (test #f eq? new st
    ) ; end test
    (test kind (if (eq? name 'public) swisstable-kind fb:swisstable-kind) new
    ) ; end test
    (test weakness
          (if (eq? name 'public) swisstable-weakness fb:swisstable-weakness
          ) ; end if
          new
    ) ; end test
    (test (length entries) count new
    ) ; end test
    (for ([e (in-list entries
             ) ; end in-list
          ] ; end e
         ) ; end form
      (test (cdr e) ref new (car e) 'none
      ) ; end test
    ) ; end for
  ) ; end define
  (define st (make kind weakness
             ) ; end make
  ) ; end define
  (define keys (for/list ([i (in-range 20)]) (vector i
                                             ) ; end vector
               ) ; end for/list
  ) ; end define
  (for ([k (in-list keys)] [i (in-naturals
                              ) ; end in-naturals
                           ] ; end i
       ) ; end form
    (set st k i
    ) ; end set
  ) ; end for
  (define entries (for/list ([k (in-list keys)] [i (in-naturals)]) (cons k i
                                                                   ) ; end cons
                  ) ; end for/list
  ) ; end define
  (check-new (dict-clear st) st '(
                                 ) ; end form
  ) ; end check-new
  (check-new (dict-copy st) st entries
  ) ; end check-new
  (check-new (dict-map/copy st (lambda (k v) (values k (- v
                                                       ) ; end -
                                             ) ; end values
                               ) ; end lambda
             ) ; end dict-map/copy
             st
             (for/list ([e (in-list entries)]) (cons (car e) (- (cdr e
                                                                ) ; end cdr
                                                             ) ; end -
                                               ) ; end cons
             ) ; end for/list
  ) ; end check-new
  ;; the original is unchanged, and independent of the copy
  (define copy (dict-copy st
               ) ; end dict-copy
  ) ; end define
  (dict-set! copy (car keys) 'changed
  ) ; end dict-set!
  (check-new st copy entries
  ) ; end check-new
  (test 20 length keys
  ) ; end test
  ;; collections during the traversal
  (unless (eq? weakness 'strong
          ) ; end eq?
    (define kept (list (vector 'kept
                       ) ; end vector
                 ) ; end list
    ) ; end define
    (test #t
          'map/copy
          (let ([new (dict-map/copy (mostly-unreachable
                                     (lambda () (make kind weakness)) set kept
                                    ) ; end mostly-unreachable
                                    (lambda (k v
                                            ) ; end k
                                      (collect-garbage 'minor
                                      ) ; end collect-garbage
                                      (values k v
                                      ) ; end values
                                    ) ; end lambda
                     ) ; end dict-map/copy
                ] ; end new
               ) ; end form
            (eq? 'kept (ref new (car kept) 'none
                       ) ; end ref
            ) ; end eq?
          ) ; end let
    ) ; end test
  ) ; end unless
) ; end for*

;; a count that is the first operation after a collection is right, also
;; after removals, growth, and `clear!`, whether the collector maintains
;; the count (the default on the CS runtime) or a sweep produces it
(test #t current-swisstable-collector-count
) ; end test
(test #f 'collector-count-guard (parameterize ([current-swisstable-collector-count #f
                                                ] ; end current-swisstable-collector-count
                                               ) ; end parameterize bindings
                                  (current-swisstable-collector-count
                                  ) ; end current-swisstable-collector-count
                                ) ; end parameterize
) ; end test
(test #t 'collector-count-guard (parameterize ([current-swisstable-collector-count 'yes
                                                ] ; end current-swisstable-collector-count
                                               ) ; end parameterize bindings
                                  (current-swisstable-collector-count
                                  ) ; end current-swisstable-collector-count
                                ) ; end parameterize
) ; end test
(for* ([collector-count? (in-list '(#t #f
                                   ) ; end quote
                         ) ; end in-list
       ] ; end collector-count?
       [backend (in-list swisstable-backends
                ) ; end in-list
       ] ; end backend
       [kind (in-list '(eq eqv equal
                       ) ; end quote
             ) ; end in-list
       ] ; end kind
       [weakness (in-list '(weak ephemeron
                           ) ; end quote
                 ) ; end in-list
       ] ; end weakness
      ) ; end for* clauses
  (define-values (name make set ref count first next key value key+value
                 ) ; end name
    (apply values backend
    ) ; end apply
  ) ; end define-values
  (define public? (eq? name 'public
                  ) ; end eq?
  ) ; end define
  (define remove! (if public? swisstable-remove! fb:swisstable-remove!
                  ) ; end if
  ) ; end define
  (define clear! (if public? swisstable-clear! fb:swisstable-clear!
                 ) ; end if
  ) ; end define
  (define empty? (if public? swisstable-empty? fb:swisstable-empty?
                 ) ; end if
  ) ; end define
  (define stats (if public? swisstable-stats fb:swisstable-stats
                ) ; end if
  ) ; end define
  (define st (parameterize ([current-swisstable-collector-count collector-count?
                            ] ; end current-swisstable-collector-count
                           ) ; end parameterize bindings
               (make kind weakness
               ) ; end make
             ) ; end parameterize
  ) ; end define
  (define kept (for/list ([i (in-range 50)]) (vector 'kept i
                                             ) ; end vector
               ) ; end for/list
  ) ; end define
  (define (add-dropped! n
          ) ; end add-dropped!
    (for ([i (in-range n
             ) ; end in-range
          ] ; end i
         ) ; end for clauses
      (set st (vector 'dropped i
              ) ; end vector
           i
      ) ; end set
    ) ; end for
  ) ; end define
  (for ([k (in-list kept
           ) ; end in-list
        ] ; end k
       ) ; end for clauses
    (set st k 'kept
    ) ; end set
  ) ; end for
  ;; enough to make the table grow several times
  (add-dropped! 500
  ) ; end add-dropped!
  (collect-garbage
  ) ; end collect-garbage
  (test 50 count st
  ) ; end test
  (collect-garbage
  ) ; end collect-garbage
  (test 50 vector-ref (stats st) 2
  ) ; end test
  (collect-garbage
  ) ; end collect-garbage
  (test #f empty? st
  ) ; end test
  ;; live entries removed, and more entries that die
  (test #t remove! st (car kept
                      ) ; end car
  ) ; end test
  (test #t remove! st (cadr kept
                      ) ; end cadr
  ) ; end test
  (add-dropped! 300
  ) ; end add-dropped!
  (collect-garbage
  ) ; end collect-garbage
  (test 48 count st
  ) ; end test
  ;; entries that die after `clear!` do not count against the new content
  (add-dropped! 300
  ) ; end add-dropped!
  (clear! st
  ) ; end clear!
  (set st (caddr kept) 'again
  ) ; end set
  (add-dropped! 100
  ) ; end add-dropped!
  (collect-garbage
  ) ; end collect-garbage
  (test 1 count st
  ) ; end test
  (collect-garbage
  ) ; end collect-garbage
  (test #f empty? st
  ) ; end test
  (test 'again ref st (caddr kept) 'none
  ) ; end test
  (test #t remove! st (caddr kept
                      ) ; end caddr
  ) ; end test
  (collect-garbage
  ) ; end collect-garbage
  (test 0 count st
  ) ; end test
  (collect-garbage
  ) ; end collect-garbage
  (test #t empty? st
  ) ; end test
  (test 50 length kept
  ) ; end test
  ;; an operation that reports the count releases the values of the
  ;; entries whose keys were collected, like a mutating one
  (for ([report (in-list (list count
                               empty?
                               stats
                         ) ; end list
                ) ; end in-list
        ] ; end report
       ) ; end for clauses
    (define st2 (parameterize ([current-swisstable-collector-count collector-count?
                               ] ; end current-swisstable-collector-count
                              ) ; end parameterize bindings
                  (make kind weakness
                  ) ; end make
                ) ; end parameterize
    ) ; end define
    (define (add-valued! n
            ) ; end add-valued!
      (for/list ([i (in-range n
                    ) ; end in-range
                 ] ; end i
                ) ; end for/list clauses
        (define v (vector 'value i
                  ) ; end vector
        ) ; end define
        (set st2 (vector 'dropped i
                 ) ; end vector
             v
        ) ; end set
        (make-weak-box v
        ) ; end make-weak-box
      ) ; end for/list
    ) ; end define
    (define value-boxes (add-valued! 200
                        ) ; end add-valued!
    ) ; end define
    (set st2 (car kept
             ) ; end car
         'kept
    ) ; end set
    (collect-garbage
    ) ; end collect-garbage
    (report st2
    ) ; end report
    (collect-garbage
    ) ; end collect-garbage
    (test 0 'values-released-by-count (for/sum ([b (in-list value-boxes
                                                  ) ; end in-list
                                                ] ; end b
                                               ) ; end for/sum clauses
                                        (if (weak-box-value b
                                            ) ; end weak-box-value
                                            1
                                            0
                                        ) ; end if
                                      ) ; end for/sum
    ) ; end test
    (test 1 count st2
    ) ; end test
  ) ; end for
) ; end for*

(report-errs
) ; end report-errs
