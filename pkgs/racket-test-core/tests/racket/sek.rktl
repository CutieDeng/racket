
(load-relative "loadtest.rktl"
) ; end load-relative

(Section 'sek
) ; end Section

(require racket/sek
         racket/list
         racket/stream
         racket/serialize
         (submod racket/sek internals
         ) ; end submod
) ; end require

;; ---------------------------------------------------------------------------
;; 基本

(test #f sek? 10
) ; end test
(test #t sek? empty-sek
) ; end test
(test #t sek? (sek
              ) ; end sek
) ; end test
(test #t sek? (sek 1 2 3
              ) ; end sek
) ; end test
(test #t sek-empty? (sek
                    ) ; end sek
) ; end test
(test #f sek-empty? (sek 1
                    ) ; end sek
) ; end test
(test 3 sek-length (sek 1 2 3
                   ) ; end sek
) ; end test
(test '(1 2 3
       ) ; end 1
  sek->list (sek 1 2 3
            ) ; end sek
) ; end test
(test #t equal? (sek 1 2 3
                ) ; end sek
  (sek 1 2 3
  ) ; end sek
) ; end test
(test #f equal? (sek 1 2 3
                ) ; end sek
  (sek 1 2 4
  ) ; end sek
) ; end test
(test #f equal? (sek 1 2 3
                ) ; end sek
  (sek 1 2
  ) ; end sek
) ; end test
(test #t equal? (list->sek '(1 2
                            ) ; end 1
                ) ; end list->sek
  (vector->sek (vector 1 2
               ) ; end vector
  ) ; end vector->sek
) ; end test
(test #t = (equal-hash-code (sek 1 2 3
                            ) ; end sek
           ) ; end equal-hash-code
  (equal-hash-code (list->sek '(1 2 3
                               ) ; end 1
                   ) ; end list->sek
  ) ; end equal-hash-code
) ; end test
(test #t equal-always? (sek 1 2 3
                       ) ; end sek
  (sek 1 2 3
  ) ; end sek
) ; end test
(test #f equal-always? (sek "a"
                       ) ; end sek
  (sek (string #\a
       ) ; end string
  ) ; end sek
) ; end test
(test 1 sek-ref (sek 1 2 3
                ) ; end sek
  0
) ; end test
(test 3 sek-ref (sek 1 2 3
                ) ; end sek
  2
) ; end test
(test 1 sek-first (sek 1 2 3
                  ) ; end sek
) ; end test
(test 3 sek-last (sek 1 2 3
                 ) ; end sek
) ; end test
(test '(2 3
       ) ; end 2
  sek->list (sek-rest (sek 1 2 3
                      ) ; end sek
            ) ; end sek-rest
) ; end test
(test '(0 1 2 3
       ) ; end 0
  sek->list (sek-push-front (sek 1 2 3
                            ) ; end sek
                            0
            ) ; end sek-push-front
) ; end test
(test '(1 2 3 4
       ) ; end 1
  sek->list (sek-push-back (sek 1 2 3
                           ) ; end sek
                           4
            ) ; end sek-push-back
) ; end test
(test '(1 9 3
       ) ; end 1
  sek->list (sek-set (sek 1 2 3
                     ) ; end sek
                     1 9
            ) ; end sek-set
) ; end test
(test-values '(1 (2 3
                 ) ; end 2
              ) ; end 1
  (lambda () (let-values ([(x s
                           ) ; end x
                           (sek-pop-front (sek 1 2 3
                                          ) ; end sek
                           ) ; end sek-pop-front
                          ] ; end clause
                         ) ; end form
               (values x (sek->list s
                         ) ; end sek->list
               ) ; end values
             ) ; end let-values
  ) ; end lambda
) ; end test-values
(test-values '(3 (1 2
                 ) ; end 1
              ) ; end 3
  (lambda () (let-values ([(x s
                           ) ; end x
                           (sek-pop-back (sek 1 2 3
                                         ) ; end sek
                           ) ; end sek-pop-back
                          ] ; end clause
                         ) ; end form
               (values x (sek->list s
                         ) ; end sek->list
               ) ; end values
             ) ; end let-values
  ) ; end lambda
) ; end test-values
(test '(1 2 3 4 5
       ) ; end 1
  sek->list (sek-append (sek 1 2
                        ) ; end sek
                        (sek 3
                        ) ; end sek
                        (sek
                        ) ; end sek
                        (sek 4 5
                        ) ; end sek
            ) ; end sek-append
) ; end test
(test '() sek->list (sek-append
                    ) ; end sek-append
) ; end test
(test '(1
       ) ; end 1
  sek->list (sek-append (sek 1
                        ) ; end sek
            ) ; end sek-append
) ; end test
(test-values '((1 2
               ) ; end 1
               (3 4
               ) ; end 3
              ) ; end form
  (lambda () (let-values ([(a b
                           ) ; end a
                           (sek-split (sek 1 2 3 4
                                      ) ; end sek
                                      2
                           ) ; end sek-split
                          ] ; end clause
                         ) ; end form
               (values (sek->list a
                       ) ; end sek->list
                       (sek->list b
                       ) ; end sek->list
               ) ; end values
             ) ; end let-values
  ) ; end lambda
) ; end test-values
(test-values '(() (1 2
                  ) ; end 1
              ) ; end form
  (lambda () (let-values ([(a b
                           ) ; end a
                           (sek-split (sek 1 2
                                      ) ; end sek
                                      0
                           ) ; end sek-split
                          ] ; end clause
                         ) ; end form
               (values (sek->list a
                       ) ; end sek->list
                       (sek->list b
                       ) ; end sek->list
               ) ; end values
             ) ; end let-values
  ) ; end lambda
) ; end test-values
(test '(1 2
       ) ; end 1
  sek->list (sek-take (sek 1 2 3
                      ) ; end sek
                      2
            ) ; end sek-take
) ; end test
(test '(3
       ) ; end 3
  sek->list (sek-drop (sek 1 2 3
                      ) ; end sek
                      2
            ) ; end sek-drop
) ; end test
(test '(2 3
       ) ; end 2
  sek->list (sek-sublist (sek 1 2 3 4
                         ) ; end sek
                         1 3
            ) ; end sek-sublist
) ; end test
(test '(1 9 2 3
       ) ; end 1
  sek->list (sek-insert (sek 1 2 3
                        ) ; end sek
                        1 9
            ) ; end sek-insert
) ; end test
(test '(9 1 2 3
       ) ; end 9
  sek->list (sek-insert (sek 1 2 3
                        ) ; end sek
                        0 9
            ) ; end sek-insert
) ; end test
(test '(1 2 3 9
       ) ; end 1
  sek->list (sek-insert (sek 1 2 3
                        ) ; end sek
                        3 9
            ) ; end sek-insert
) ; end test
(test '(1 3
       ) ; end 1
  sek->list (sek-delete (sek 1 2 3
                        ) ; end sek
                        1
            ) ; end sek-delete
) ; end test
(test '(2 3
       ) ; end 2
  sek->list (sek-delete (sek 1 2 3
                        ) ; end sek
                        0
            ) ; end sek-delete
) ; end test
(test '(1 2
       ) ; end 1
  sek->list (sek-delete (sek 1 2 3
                        ) ; end sek
                        2
            ) ; end sek-delete
) ; end test
(test '(2 4 6
       ) ; end 2
  sek->list (sek-map (sek 1 2 3
                     ) ; end sek
                     (lambda (x
                             ) ; end x
                       (* 2 x
                       ) ; end *
                     ) ; end lambda
            ) ; end sek-map
) ; end test
(test '(2
       ) ; end 2
  sek->list (sek-filter (sek 1 2 3
                        ) ; end sek
                        even?
            ) ; end sek-filter
) ; end test
(test '(3 2 1
       ) ; end 3
  sek->list (sek-reverse (sek 1 2 3
                         ) ; end sek
            ) ; end sek-reverse
) ; end test
(test 6 sek-fold (sek 1 2 3
                 ) ; end sek
  + 0
) ; end test
(test '(3 2 1
       ) ; end 3
  sek-fold (sek 1 2 3
           ) ; end sek
  cons '()
) ; end test
(test #t sek-member? (sek 1 2 3
                     ) ; end sek
  2
) ; end test
(test #f sek-member? (sek 1 2 3
                     ) ; end sek
  5
) ; end test
(test 1 sek-index-of (sek 1 2 3
                     ) ; end sek
  2
) ; end test
(test #f sek-index-of (sek 1 2 3
                      ) ; end sek
  5
) ; end test
(test '#(1 2 3
        ) ; end 1
  sek->vector (sek 1 2 3
              ) ; end sek
) ; end test
(test '(1 2 3
       ) ; end 1
  sek->list (sequence->sek (in-range 1 4
                           ) ; end in-range
            ) ; end sequence->sek
) ; end test
(test '(1 2 3
       ) ; end 1
  sek->list (sequence->sek '(1 2 3
                            ) ; end 1
            ) ; end sequence->sek
) ; end test
(test '(1 2 3
       ) ; end 1
  sek->list (sequence->sek (mutable-sek 1 2 3
                           ) ; end mutable-sek
            ) ; end sequence->sek
) ; end test
(let ([acc '()
      ] ; end acc
     ) ; end form
  (sek-for-each (sek 1 2 3
                ) ; end sek
                (lambda (x
                        ) ; end x
                  (set! acc (cons x acc
                            ) ; end cons
                  ) ; end set!
                ) ; end lambda
  ) ; end sek-for-each
  (test '(3 2 1
         ) ; end 3
    values acc
  ) ; end test
) ; end let

;; 打印
(test "#<sek: 1 2 3>" (lambda (s
                              ) ; end s
                        (format "~a" s
                        ) ; end format
                      ) ; end lambda
  (sek 1 2 3
  ) ; end sek
) ; end test
(test "#<sek: \"a\">" (lambda (s
                              ) ; end s
                        (format "~s" s
                        ) ; end format
                      ) ; end lambda
  (sek "a"
  ) ; end sek
) ; end test
(test "#<sek>" (lambda (s
                       ) ; end s
                 (format "~a" s
                 ) ; end format
               ) ; end lambda
  (sek
  ) ; end sek
) ; end test
(test "(sek 1 \"a\")" (lambda (s
                              ) ; end s
                        (format "~v" s
                        ) ; end format
                      ) ; end lambda
  (sek 1 "a"
  ) ; end sek
) ; end test
(test "#<mutable-sek: 1 2>" (lambda (s
                                    ) ; end s
                              (format "~a" s
                              ) ; end format
                            ) ; end lambda
  (mutable-sek 1 2
  ) ; end mutable-sek
) ; end test
(test "(mutable-sek 1 2)" (lambda (s
                                  ) ; end s
                            (format "~v" s
                            ) ; end format
                          ) ; end lambda
  (mutable-sek 1 2
  ) ; end mutable-sek
) ; end test

;; 序列 / 流 / 推导式
(test '(1 2 3
       ) ; end 1
  (lambda (s
          ) ; end s
    (for/list ([x s
               ] ; end x
              ) ; end form
      x
    ) ; end for/list
  ) ; end lambda
  (sek 1 2 3
  ) ; end sek
) ; end test
(test '(1 2 3
       ) ; end 1
  (lambda (s
          ) ; end s
    (for/list ([x (in-sek s
                  ) ; end in-sek
               ] ; end x
              ) ; end form
      x
    ) ; end for/list
  ) ; end lambda
  (sek 1 2 3
  ) ; end sek
) ; end test
(test '(1 2 3
       ) ; end 1
  (lambda (s
          ) ; end s
    (for/list ([x (in-mutable-sek s
                  ) ; end in-mutable-sek
               ] ; end x
              ) ; end form
      x
    ) ; end for/list
  ) ; end lambda
  (mutable-sek 1 2 3
  ) ; end mutable-sek
) ; end test
(test '(1 2 3
       ) ; end 1
  (lambda (s
          ) ; end s
    (for/list ([x s
               ] ; end x
              ) ; end form
      x
    ) ; end for/list
  ) ; end lambda
  (mutable-sek 1 2 3
  ) ; end mutable-sek
) ; end test
(test '(1 2 3
       ) ; end 1
  stream->list (sek 1 2 3
               ) ; end sek
) ; end test
(test 1 stream-first (sek 1 2 3
                     ) ; end sek
) ; end test
(test '(2 3
       ) ; end 2
  stream->list (stream-rest (sek 1 2 3
                            ) ; end sek
               ) ; end stream-rest
) ; end test
(test #t stream-empty? (sek
                       ) ; end sek
) ; end test
(test '(0 2 4
       ) ; end 0
  sek->list (for/sek ([i 3
                      ] ; end i
                     ) ; end form
              (* 2 i
              ) ; end *
            ) ; end for/sek
) ; end test
(test '((0 0
        ) ; end 0
        (0 1
        ) ; end 0
        (1 0
        ) ; end 1
        (1 1
        ) ; end 1
       ) ; end form
  sek->list (for*/sek ([i 2
                       ] ; end i
                       [j 2
                       ] ; end j
                      ) ; end form
              (list i j
              ) ; end list
            ) ; end for*/sek
) ; end test
(test '(0 2 4
       ) ; end 0
  mutable-sek->list (for/mutable-sek ([i 3
                                      ] ; end i
                                     ) ; end form
                                     (* 2 i
                                     ) ; end *
                    ) ; end for/mutable-sek
) ; end test
(test '((0 0
        ) ; end 0
        (0 1
        ) ; end 0
        (1 0
        ) ; end 1
        (1 1
        ) ; end 1
       ) ; end form
  mutable-sek->list (for*/mutable-sek ([i 2
                                       ] ; end i
                                       [j 2
                                       ] ; end j
                                      ) ; end form
                                      (list i j
                                      ) ; end list
                    ) ; end for*/mutable-sek
) ; end test
(test '(1 2 3
       ) ; end 1
  sek->list (for/sek ([x (in-sek (sek 1 2 3
                                 ) ; end sek
                         ) ; end in-sek
                      ] ; end x
                     ) ; end form
              x
            ) ; end for/sek
) ; end test
(test 3 (lambda () (for/sum ([x (in-sek (sek 1 2
                                        ) ; end sek
                                ) ; end in-sek
                             ] ; end x
                             #:break (> x 1
                                     ) ; end >
                            ) ; end form
                     x
                   ) ; end for/sum
          (for/sum ([x (in-sek (sek 1 2 3
                               ) ; end sek
                       ) ; end in-sek
                    ] ; end x
                   ) ; end form
            (if (> x 2
                ) ; end >
                0 x
            ) ; end if
          ) ; end for/sum
        ) ; end lambda
) ; end test
(test 2 (lambda () (for/last ([x (in-sek (sek 1 2 3
                                         ) ; end sek
                                 ) ; end in-sek
                              ] ; end x
                              #:final (= x 2
                                      ) ; end =
                             ) ; end form
                             x
                   ) ; end for/last
        ) ; end lambda
) ; end test

;; 序列化
(test (sek 1 2 3
      ) ; end sek
  deserialize (serialize (sek 1 2 3
                         ) ; end sek
              ) ; end serialize
) ; end test
(test #t (lambda () (sek? (deserialize (serialize (sek
                                                  ) ; end sek
                                       ) ; end serialize
                          ) ; end deserialize
                    ) ; end sek?
         ) ; end lambda
) ; end test

;; ---------------------------------------------------------------------------
;; 错误

(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      3
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]\n  sek: "
) ; end err/rt-test
(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      -1
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      1.0
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (sek-ref 10 0
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: contract violation\n  expected: sek[?]\n  given: 10"
) ; end err/rt-test
(err/rt-test (sek-set (sek 1 2 3
                      ) ; end sek
                      3 0
             ) ; end sek-set
  exn:fail:contract? #rx"^sek-set: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-first (sek
                        ) ; end sek
             ) ; end sek-first
  exn:fail:contract? #rx"^sek-first: sek is empty"
) ; end err/rt-test
(err/rt-test (sek-last (sek
                       ) ; end sek
             ) ; end sek-last
  exn:fail:contract? #rx"^sek-last: sek is empty"
) ; end err/rt-test
(err/rt-test (sek-rest (sek
                       ) ; end sek
             ) ; end sek-rest
  exn:fail:contract? #rx"^sek-rest: sek is empty"
) ; end err/rt-test
(err/rt-test (sek-pop-front (sek
                            ) ; end sek
             ) ; end sek-pop-front
  exn:fail:contract? #rx"^sek-pop-front: sek is empty"
) ; end err/rt-test
(err/rt-test (sek-pop-back (sek
                           ) ; end sek
             ) ; end sek-pop-back
  exn:fail:contract? #rx"^sek-pop-back: sek is empty"
) ; end err/rt-test
(err/rt-test (sek-split (sek 1 2
                        ) ; end sek
                        3
             ) ; end sek-split
  exn:fail:contract? #rx"^sek-split: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-sublist (sek 1 2 3
                          ) ; end sek
                          2 1
             ) ; end sek-sublist
  exn:fail:contract? #rx"^sek-sublist: ending index is out of range\n  ending index: 1\n  valid range: \\[2, 3\\]"
) ; end err/rt-test
(err/rt-test (sek-delete (sek 1 2 3
                         ) ; end sek
                         3
             ) ; end sek-delete
  exn:fail:contract? #rx"^sek-delete: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-insert (sek 1 2 3
                         ) ; end sek
                         4 0
             ) ; end sek-insert
  exn:fail:contract? #rx"^sek-insert: index is out of range\n  index: 4\n  valid range: \\[0, 3\\]"
) ; end err/rt-test
(err/rt-test (sek-append (sek 1
                         ) ; end sek
                         2
             ) ; end sek-append
  exn:fail:contract? #rx"^sek-append: contract violation\n  expected: sek[?]\n  given: 2"
) ; end err/rt-test
(err/rt-test (sek-map (sek 1
                      ) ; end sek
                      2
             ) ; end sek-map
  exn:fail:contract? #rx"^sek-map: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (list->sek 1
             ) ; end list->sek
  exn:fail:contract? #rx"^list->sek: contract violation\n  expected: list[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (vector->sek 1
             ) ; end vector->sek
  exn:fail:contract? #rx"^vector->sek: contract violation\n  expected: vector[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1 2 3
                              ) ; end mutable-sek
                              3
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]\n  mutable-sek: "
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (mutable-sek 1 2 3
                               ) ; end mutable-sek
                               3 0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-pop-front! (mutable-sek
                                     ) ; end mutable-sek
             ) ; end mutable-sek-pop-front!
  exn:fail:contract? #rx"^mutable-sek-pop-front!: mutable-sek is empty"
) ; end err/rt-test
(err/rt-test (mutable-sek-pop-back! (mutable-sek
                                    ) ; end mutable-sek
             ) ; end mutable-sek-pop-back!
  exn:fail:contract? #rx"^mutable-sek-pop-back!: mutable-sek is empty"
) ; end err/rt-test
(err/rt-test (mutable-sek-first (mutable-sek
                                ) ; end mutable-sek
             ) ; end mutable-sek-first
  exn:fail:contract? #rx"^mutable-sek-first: mutable-sek is empty"
) ; end err/rt-test
(err/rt-test (mutable-sek-last (mutable-sek
                               ) ; end mutable-sek
             ) ; end mutable-sek-last
  exn:fail:contract? #rx"^mutable-sek-last: mutable-sek is empty"
) ; end err/rt-test
(err/rt-test (mutable-sek-split! (mutable-sek 1
                                 ) ; end mutable-sek
                                 2
             ) ; end mutable-sek-split!
  exn:fail:contract? #rx"^mutable-sek-split!: index is out of range\n  index: 2\n  valid range: \\[0, 1\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-append! (mutable-sek 1
                                  ) ; end mutable-sek
                                  (sek 1
                                  ) ; end sek
             ) ; end mutable-sek-append!
  exn:fail:contract? #rx"^mutable-sek-append!: contract violation\n  expected: mutable-sek[?]\n  given: [(]sek 1[)]"
) ; end err/rt-test
(err/rt-test (sek->mutable-sek (mutable-sek 1
                               ) ; end mutable-sek
             ) ; end sek->mutable-sek
  exn:fail:contract? #rx"^sek->mutable-sek: contract violation\n  expected: sek[?]\n  given: [(]mutable-sek 1[)]"
) ; end err/rt-test
(err/rt-test (mutable-sek-snapshot (sek 1
                                   ) ; end sek
             ) ; end mutable-sek-snapshot
  exn:fail:contract? #rx"^mutable-sek-snapshot: contract violation\n  expected: mutable-sek[?]\n  given: [(]sek 1[)]"
) ; end err/rt-test
(err/rt-test (make-mutable-sek -1
             ) ; end make-mutable-sek
  exn:fail:contract? #rx"^make-mutable-sek: contract violation\n  expected: (exact-nonnegative-integer|natural)[?]\n  given: -1"
) ; end err/rt-test

;; ---------------------------------------------------------------------------
;; 短暂

(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
     ) ; end form
  (test #t mutable-sek? e
  ) ; end test
  (test #f mutable-sek? (sek
                        ) ; end sek
  ) ; end test
  (test #t mutable-sek-empty? e
  ) ; end test
  (mutable-sek-push-back! e 2
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-front! e 1
  ) ; end mutable-sek-push-front!
  (mutable-sek-push-back! e 3
  ) ; end mutable-sek-push-back!
  (test '(1 2 3
         ) ; end 1
    mutable-sek->list e
  ) ; end test
  (test 3 mutable-sek-length e
  ) ; end test
  (test 1 mutable-sek-first e
  ) ; end test
  (test 3 mutable-sek-last e
  ) ; end test
  (test 2 mutable-sek-ref e 1
  ) ; end test
  (mutable-sek-set! e 1 9
  ) ; end mutable-sek-set!
  (test '(1 9 3
         ) ; end 1
    mutable-sek->list e
  ) ; end test
  (test 1 mutable-sek-pop-front! e
  ) ; end test
  (test 3 mutable-sek-pop-back! e
  ) ; end test
  (test '(9
         ) ; end 9
    mutable-sek->list e
  ) ; end test
  (test '#(9
          ) ; end 9
    mutable-sek->vector e
  ) ; end test
  (mutable-sek-clear! e
  ) ; end mutable-sek-clear!
  (test '() mutable-sek->list e
  ) ; end test
  (test #t mutable-sek-empty? e
  ) ; end test
) ; end let

(test '(#f #f #f
       ) ; end f
  mutable-sek->list (make-mutable-sek 3
                    ) ; end make-mutable-sek
) ; end test
(test '(a a
       ) ; end a
  mutable-sek->list (make-mutable-sek 2 'a
                    ) ; end make-mutable-sek
) ; end test
(test '() mutable-sek->list (make-mutable-sek 0
                            ) ; end make-mutable-sek
) ; end test
(test '(1 2 3
       ) ; end 1
  mutable-sek->list (list->mutable-sek '(1 2 3
                                        ) ; end 1
                    ) ; end list->mutable-sek
) ; end test
(test '(1 2 3
       ) ; end 1
  mutable-sek->list (vector->mutable-sek (vector 1 2 3
                                         ) ; end vector
                    ) ; end vector->mutable-sek
) ; end test
(test '(1 2 3
       ) ; end 1
  mutable-sek->list (sequence->mutable-sek (in-range 1 4
                                           ) ; end in-range
                    ) ; end sequence->mutable-sek
) ; end test
(test #t equal? (mutable-sek 1 2 3
                ) ; end mutable-sek
  (mutable-sek 1 2 3
  ) ; end mutable-sek
) ; end test
(test #f equal? (mutable-sek 1 2 3
                ) ; end mutable-sek
  (mutable-sek 1 2
  ) ; end mutable-sek
) ; end test
(test #f equal? (mutable-sek 1 2 3
                ) ; end mutable-sek
  (sek 1 2 3
  ) ; end sek
) ; end test
(test #t = (equal-hash-code (mutable-sek 1 2 3
                            ) ; end mutable-sek
           ) ; end equal-hash-code
  (equal-hash-code (list->mutable-sek '(1 2 3
                                       ) ; end 1
                   ) ; end list->mutable-sek
  ) ; end equal-hash-code
) ; end test
(test 6 mutable-sek-fold (mutable-sek 1 2 3
                         ) ; end mutable-sek
  + 0
) ; end test
(let ([acc '()
      ] ; end acc
     ) ; end form
  (mutable-sek-for-each (mutable-sek 1 2 3
                        ) ; end mutable-sek
                        (lambda (x
                                ) ; end x
                          (set! acc (cons x acc
                                    ) ; end cons
                          ) ; end set!
                        ) ; end lambda
  ) ; end mutable-sek-for-each
  (test '(3 2 1
         ) ; end 3
    values acc
  ) ; end test
) ; end let

;; split! / append!
(let* ([e (list->mutable-sek '(1 2 3 4 5
                              ) ; end 1
          ) ; end list->mutable-sek
       ] ; end e
       [e2 (mutable-sek-split! e 2
           ) ; end mutable-sek-split!
       ] ; end e2
      ) ; end form
  (test '(1 2
         ) ; end 1
    mutable-sek->list e
  ) ; end test
  (test '(3 4 5
         ) ; end 3
    mutable-sek->list e2
  ) ; end test
  (mutable-sek-push-back! e 'x
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-front! e2 'y
  ) ; end mutable-sek-push-front!
  (test '(1 2 x
         ) ; end 1
    mutable-sek->list e
  ) ; end test
  (test '(y 3 4 5
         ) ; end y
    mutable-sek->list e2
  ) ; end test
  (mutable-sek-append! e e2
  ) ; end mutable-sek-append!
  (test '(1 2 x y 3 4 5
         ) ; end 1
    mutable-sek->list e
  ) ; end test
  (test '() mutable-sek->list e2
  ) ; end test
  (test #t mutable-sek-empty? e2
  ) ; end test
  ;; 被吞并方清空后仍可独立使用
  (mutable-sek-push-back! e2 'z
  ) ; end mutable-sek-push-back!
  (test '(z
         ) ; end z
    mutable-sek->list e2
  ) ; end test
  (test '(1 2 x y 3 4 5
         ) ; end 1
    mutable-sek->list e
  ) ; end test
  ;; 自我 append: 把自身副本接到末尾 (翻倍), 同 mutable-treelist-append!
  (mutable-sek-append! e e
  ) ; end mutable-sek-append!
  (test '(1 2 x y 3 4 5 1 2 x y 3 4 5
         ) ; end 1
    mutable-sek->list e
  ) ; end test
) ; end let*

;; ---------------------------------------------------------------------------
;; 转换: snapshot 稳定, edit 不影响原值, copy 独立

(let* ([s (for/sek ([i 1000
                    ] ; end i
                   ) ; end form
            i
          ) ; end for/sek
       ] ; end s
       [e (sek->mutable-sek s
          ) ; end sek->mutable-sek
       ] ; end e
      ) ; end form
  (mutable-sek-push-back! e 1000
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-front! e -1
  ) ; end mutable-sek-push-front!
  (mutable-sek-set! e 500 'mid
  ) ; end mutable-sek-set!
  (test 1000 sek-length s
  ) ; end test
  (test 500 sek-ref s 500
  ) ; end test
  (test 1002 mutable-sek-length e
  ) ; end test
  (test 'mid mutable-sek-ref e 500
  ) ; end test
  (define snap (mutable-sek-snapshot e
               ) ; end mutable-sek-snapshot
  ) ; end define
  (for ([i 300
        ] ; end i
       ) ; end form
    (mutable-sek-pop-front! e
    ) ; end mutable-sek-pop-front!
    (mutable-sek-pop-back! e
    ) ; end mutable-sek-pop-back!
  ) ; end for
  (for ([i 100
        ] ; end i
       ) ; end form
    (mutable-sek-set! e i 'changed
    ) ; end mutable-sek-set!
  ) ; end for
  (test 1002 sek-length snap
  ) ; end test
  (test -1 sek-first snap
  ) ; end test
  (test 1000 sek-last snap
  ) ; end test
  (test 'mid sek-ref snap 500
  ) ; end test
  (test 0 sek-ref snap 1
  ) ; end test
  (test 402 mutable-sek-length e
  ) ; end test
  (define c (mutable-sek-copy e
            ) ; end mutable-sek-copy
  ) ; end define
  (mutable-sek-push-back! c 'c
  ) ; end mutable-sek-push-back!
  (mutable-sek-set! c 0 'c0
  ) ; end mutable-sek-set!
  (test 403 mutable-sek-length c
  ) ; end test
  (test 402 mutable-sek-length e
  ) ; end test
  (test 'changed mutable-sek-ref e 0
  ) ; end test
  (test 'c0 mutable-sek-ref c 0
  ) ; end test
  (test #t equal? (mutable-sek-snapshot (sek->mutable-sek s
                                        ) ; end sek->mutable-sek
                  ) ; end mutable-sek-snapshot
    s
  ) ; end test
) ; end let*

;; ---------------------------------------------------------------------------
;; 大规模: 深树 + 不变量校验

(printf "sek backend: ~a\n" (sek-runtime-adapter-backend
                            ) ; end sek-runtime-adapter-backend
) ; end printf

(define (check-sek who s lst
        ) ; end check-sek
  (sek-check s who
  ) ; end sek-check
  (test #t (lambda () (equal? (sek->list s
                              ) ; end sek->list
                              lst
                      ) ; end equal?
           ) ; end lambda
  ) ; end test
  (test (length lst
        ) ; end length
    sek-length s
  ) ; end test
) ; end define

(define (check-msek who e lst
        ) ; end check-msek
  (mutable-sek-check e who
  ) ; end mutable-sek-check
  (test #t (lambda () (equal? (mutable-sek->list e
                              ) ; end mutable-sek->list
                              lst
                      ) ; end equal?
           ) ; end lambda
  ) ; end test
  (test (length lst
        ) ; end length
    mutable-sek-length e
  ) ; end test
) ; end define

(define big-N 70000
) ; end define
(define big-list (build-list big-N values
                 ) ; end build-list
) ; end define
(define big (list->sek big-list
            ) ; end list->sek
) ; end define
(check-sek 'big big big-list
) ; end check-sek
(test #t 'ref (for/and ([i (in-range 0 big-N 97
                           ) ; end in-range
                        ] ; end i
                       ) ; end form
                (eqv? i (sek-ref big i
                        ) ; end sek-ref
                ) ; end eqv?
              ) ; end for/and
) ; end test
(test (apply + big-list
      ) ; end apply
  (lambda () (for/sum ([x (in-sek big
                          ) ; end in-sek
                       ] ; end x
                      ) ; end form
               x
             ) ; end for/sum
  ) ; end lambda
) ; end test
(test (apply + big-list
      ) ; end apply
  sek-fold big + 0
) ; end test

;; 逐个 push 构建, 两端
(let ([s (for/fold ([s empty-sek
                    ] ; end s
                   ) ; end form
           ([i (in-range big-N
               ) ; end in-range
            ] ; end i
           ) ; end form
           (sek-push-back s i
           ) ; end sek-push-back
         ) ; end for/fold
      ] ; end s
     ) ; end form
  (check-sek 'push-back s big-list
  ) ; end check-sek
) ; end let
(let ([s (for/fold ([s empty-sek
                    ] ; end s
                   ) ; end form
           ([i (in-range big-N
               ) ; end in-range
            ] ; end i
           ) ; end form
           (sek-push-front s i
           ) ; end sek-push-front
         ) ; end for/fold
      ] ; end s
     ) ; end form
  (check-sek 'push-front s (reverse big-list
                           ) ; end reverse
  ) ; end check-sek
) ; end let

;; split 全部位置抽样 + append 复原
(for ([i (in-list (list 0 1 31 32 33 127 128 129 1000 4095 4096 20000 (- big-N 1
                                                                      ) ; end -
                        big-N
                  ) ; end list
         ) ; end in-list
      ] ; end i
     ) ; end form
  (define-values (a b
                 ) ; end a
    (sek-split big i
    ) ; end sek-split
  ) ; end define-values
  (check-sek 'split-a a (take big-list i
                        ) ; end take
  ) ; end check-sek
  (check-sek 'split-b b (drop big-list i
                        ) ; end drop
  ) ; end check-sek
  (check-sek 'append (sek-append a b
                     ) ; end sek-append
             big-list
  ) ; end check-sek
  (check-sek 'append-rev (sek-append b a
                         ) ; end sek-append
             (append (drop big-list i
                     ) ; end drop
                     (take big-list i
                     ) ; end take
             ) ; end append
  ) ; end check-sek
) ; end for

;; 反复 split/append 后结构仍满足密度不变量
(let loop ([s big
           ] ; end s
           [lst big-list
           ] ; end lst
           [k 0
           ] ; end k
          ) ; end form
  (when (< k 40
        ) ; end <
    (define i (modulo (* k 1777
                      ) ; end *
                      (add1 (length lst
                            ) ; end length
                      ) ; end add1
              ) ; end modulo
    ) ; end define
    (define-values (a b
                   ) ; end a
      (sek-split s i
      ) ; end sek-split
    ) ; end define-values
    (define s* (sek-append b a
               ) ; end sek-append
    ) ; end define
    (define lst* (append (drop lst i
                         ) ; end drop
                         (take lst i
                         ) ; end take
                 ) ; end append
    ) ; end define
    (check-sek 'rotate s* lst*
    ) ; end check-sek
    (loop s* lst* (add1 k
                  ) ; end add1
    ) ; end loop
  ) ; end when
) ; end let

;; 持久 pop 至空
(let loop ([s big
           ] ; end s
           [n big-N
           ] ; end n
          ) ; end form
  (cond
    [(zero? n
     ) ; end zero?
     (test #t sek-empty? s
     ) ; end test
    ] ; end clause
    [else
     (define-values (x s*
                    ) ; end x
       (sek-pop-front s
       ) ; end sek-pop-front
     ) ; end define-values
     (test (- big-N n
           ) ; end -
       values x
     ) ; end test
     (loop s* (sub1 n
              ) ; end sub1
     ) ; end loop
    ] ; end else
  ) ; end cond
) ; end let

;; set 不影响旧版本
(let ([s2 (for/fold ([s big
                     ] ; end s
                    ) ; end form
            ([i (in-range 0 big-N 1000
                ) ; end in-range
             ] ; end i
            ) ; end form
            (sek-set s i 'z
            ) ; end sek-set
          ) ; end for/fold
      ] ; end s2
     ) ; end form
  (test #t 'old-intact (for/and ([i (in-range 0 big-N 1000
                                    ) ; end in-range
                                 ] ; end i
                                ) ; end form
                         (eqv? i (sek-ref big i
                                 ) ; end sek-ref
                         ) ; end eqv?
                       ) ; end for/and
  ) ; end test
  (test #t 'new-set (for/and ([i (in-range 0 big-N 1000
                                 ) ; end in-range
                              ] ; end i
                             ) ; end form
                      (eq? 'z (sek-ref s2 i
                              ) ; end sek-ref
                      ) ; end eq?
                    ) ; end for/and
  ) ; end test
  (check-sek 'set-many s2 (for/list ([x (in-list big-list
                                        ) ; end in-list
                                     ] ; end x
                                    ) ; end form
                            (if (zero? (modulo x 1000
                                       ) ; end modulo
                                ) ; end zero?
                                'z x
                            ) ; end if
                          ) ; end for/list
  ) ; end check-sek
) ; end let

;; 短暂: 队列模式 + 不变量
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
     ) ; end form
  (for ([i (in-range 5000
           ) ; end in-range
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e i
    ) ; end mutable-sek-push-back!
  ) ; end for
  (for ([i (in-range 4000
           ) ; end in-range
        ] ; end i
       ) ; end form
    (test i mutable-sek-pop-front! e
    ) ; end test
  ) ; end for
  (for ([i (in-range 5000 9000
           ) ; end in-range
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e i
    ) ; end mutable-sek-push-back!
  ) ; end for
  (check-msek 'queue e (build-list 5000 (lambda (i
                                                ) ; end i
                                          (+ i 4000
                                          ) ; end +
                                        ) ; end lambda
                       ) ; end build-list
  ) ; end check-msek
  (for ([i (in-range 2000
           ) ; end in-range
        ] ; end i
       ) ; end form
    (mutable-sek-push-front! e (- i
                               ) ; end -
    ) ; end mutable-sek-push-front!
  ) ; end for
  (mutable-sek-check e 'queue2
  ) ; end mutable-sek-check
  (test 7000 mutable-sek-length e
  ) ; end test
  (test -1999 mutable-sek-first e
  ) ; end test
  (test 8999 mutable-sek-last e
  ) ; end test
) ; end let

;; 短暂: split!/append! 深树
(let* ([e (list->mutable-sek big-list
          ) ; end list->mutable-sek
       ] ; end e
       [e2 (mutable-sek-split! e 33333
           ) ; end mutable-sek-split!
       ] ; end e2
      ) ; end form
  (check-msek 'split!-l e (take big-list 33333
                          ) ; end take
  ) ; end check-msek
  (check-msek 'split!-r e2 (drop big-list 33333
                           ) ; end drop
  ) ; end check-msek
  (for ([i 100
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e 'a
    ) ; end mutable-sek-push-back!
    (mutable-sek-push-front! e2 'b
    ) ; end mutable-sek-push-front!
  ) ; end for
  (mutable-sek-append! e e2
  ) ; end mutable-sek-append!
  (check-msek 'append!-deep e (append (take big-list 33333
                                      ) ; end take
                                      (make-list 100 'a
                                      ) ; end make-list
                                      (make-list 100 'b
                                      ) ; end make-list
                                      (drop big-list 33333
                                      ) ; end drop
                              ) ; end append
  ) ; end check-msek
) ; end let*

;; 多版本共享: 从同一 snapshot 派生多个 mutable-sek 互不干扰
(let* ([base (list->sek big-list
             ) ; end list->sek
       ] ; end base
       [e1 (sek->mutable-sek base
           ) ; end sek->mutable-sek
       ] ; end e1
       [e2 (sek->mutable-sek base
           ) ; end sek->mutable-sek
       ] ; end e2
      ) ; end form
  (for ([i 500
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e1 'one
    ) ; end mutable-sek-push-back!
    (mutable-sek-set! e1 i 'one
    ) ; end mutable-sek-set!
    (mutable-sek-pop-front! e2
    ) ; end mutable-sek-pop-front!
  ) ; end for
  (check-sek 'base-intact base big-list
  ) ; end check-sek
  (check-msek 'e1 e1 (append (make-list 500 'one
                             ) ; end make-list
                             (drop big-list 500
                             ) ; end drop
                             (make-list 500 'one
                             ) ; end make-list
                     ) ; end append
  ) ; end check-msek
  (check-msek 'e2 e2 (drop big-list 500
                     ) ; end drop
  ) ; end check-msek
  (define s1 (mutable-sek-snapshot e1
             ) ; end mutable-sek-snapshot
  ) ; end define
  (for ([i 500
        ] ; end i
       ) ; end form
    (mutable-sek-pop-back! e1
    ) ; end mutable-sek-pop-back!
  ) ; end for
  (check-sek 's1-intact s1 (append (make-list 500 'one
                                   ) ; end make-list
                                   (drop big-list 500
                                   ) ; end drop
                                   (make-list 500 'one
                                   ) ; end make-list
                           ) ; end append
  ) ; end check-sek
) ; end let*

;; 并发: 多线程对同一共享 sek 做持久 push (单调更新走 CAS), 结果各自正确
(let* ([base (for/sek ([i 200
                       ] ; end i
                      ) ; end form
               i
             ) ; end for/sek
       ] ; end base
       [results
        (for/list ([t 8
                   ] ; end t
                  ) ; end form
          (thread (lambda ()
                    (for/fold ([s base
                               ] ; end s
                              ) ; end form
                      ([i 2000
                       ] ; end i
                      ) ; end form
                      (sek-push-back (sek-push-front s (cons t i
                                                       ) ; end cons
                                     ) ; end sek-push-front
                                     (cons t i
                                     ) ; end cons
                      ) ; end sek-push-back
                    ) ; end for/fold
                  ) ; end lambda
          ) ; end thread
        ) ; end for/list
       ] ; end results
      ) ; end form
  (void (map thread-wait results
        ) ; end map
  ) ; end void
  (check-sek 'base-after-threads base (build-list 200 values
                                      ) ; end build-list
  ) ; end check-sek
) ; end let*
(let* ([base (for/sek ([i 200
                       ] ; end i
                      ) ; end form
               i
             ) ; end for/sek
       ] ; end base
       [chans (for/list ([t 8
                         ] ; end t
                        ) ; end form
                (make-channel
                ) ; end make-channel
              ) ; end for/list
       ] ; end chans
      ) ; end form
  (for ([ch (in-list chans
            ) ; end in-list
        ] ; end ch
        [t (in-naturals
           ) ; end in-naturals
        ] ; end t
       ) ; end form
    (thread (lambda ()
              (channel-put ch
                           (for/fold ([s base
                                      ] ; end s
                                     ) ; end form
                             ([i 2000
                              ] ; end i
                             ) ; end form
                             (sek-push-back s (cons t i
                                              ) ; end cons
                             ) ; end sek-push-back
                           ) ; end for/fold
              ) ; end channel-put
            ) ; end lambda
    ) ; end thread
  ) ; end for
  (for ([ch (in-list chans
            ) ; end in-list
        ] ; end ch
        [t (in-naturals
           ) ; end in-naturals
        ] ; end t
       ) ; end form
    (define s (channel-get ch
              ) ; end channel-get
    ) ; end define
    (check-sek 'thread-result s (append (build-list 200 values
                                        ) ; end build-list
                                        (build-list 2000 (lambda (i
                                                                 ) ; end i
                                                           (cons t i
                                                           ) ; end cons
                                                         ) ; end lambda
                                        ) ; end build-list
                                ) ; end append
    ) ; end check-sek
  ) ; end for
) ; end let*

;; ---------------------------------------------------------------------------
;; 评审第五轮补充 (原 sek-more.rktl): 名字带 more- 前缀

;; ---------------------------------------------------------------------------
;; 工具

(define (more-iota n [start 0
                     ] ; end start
        ) ; end more-iota
  (build-list n (lambda (i
                        ) ; end i
                  (+ start i
                  ) ; end +
                ) ; end lambda
  ) ; end build-list
) ; end define

;; 长度 n 的序列的边界下标 (块边 32/128/2048/32768 两侧, 两端)
(define (more-bidx n
        ) ; end more-bidx
  (remove-duplicates
   (filter (lambda (i
                   ) ; end i
             (<= 0 i n
             ) ; end <=
           ) ; end lambda
           (list 0 1 2 31 32 33 127 128 129 255 256 257 2047 2048 2049 4095 4096 4097
                 32767 32768 32769 65535 65536 65537
                 (- n 129
                 ) ; end -
                 (- n 128
                 ) ; end -
                 (- n 127
                 ) ; end -
                 (- n 33
                 ) ; end -
                 (- n 32
                 ) ; end -
                 (- n 31
                 ) ; end -
                 (- n 2
                 ) ; end -
                 (- n 1
                 ) ; end -
                 n
           ) ; end list
   ) ; end filter
  ) ; end remove-duplicates
) ; end define

;; 完整校验: 不变量 + 长度 + 内容 + 边界 ref + in-sek 快路径 + 两端
(define (more-chk-s who s lst
        ) ; end more-chk-s
  (sek-check s who
  ) ; end sek-check
  (define n (length lst
            ) ; end length
  ) ; end define
  (define v (list->vector lst
            ) ; end list->vector
  ) ; end define
  (test n who (sek-length s
              ) ; end sek-length
  ) ; end test
  (test #t who (equal? (sek->list s
                       ) ; end sek->list
                       lst
               ) ; end equal?
  ) ; end test
  (test #t who (for/and ([i (in-list (more-bidx n
                                     ) ; end more-bidx
                            ) ; end in-list
                         ] ; end i
                         #:when (< i n
                                ) ; end <
                        ) ; end form
                 (equal? (sek-ref s i
                         ) ; end sek-ref
                         (vector-ref v i
                         ) ; end vector-ref
                 ) ; end equal?
               ) ; end for/and
  ) ; end test
  (test #t who (equal? (for/list ([x (in-sek s
                                     ) ; end in-sek
                                  ] ; end x
                                 ) ; end form
                         x
                       ) ; end for/list
                       lst
               ) ; end equal?
  ) ; end test
  (test (zero? n
        ) ; end zero?
    who (sek-empty? s
        ) ; end sek-empty?
  ) ; end test
  (when (pair? lst
        ) ; end pair?
    (test (car lst
          ) ; end car
      who (sek-first s
          ) ; end sek-first
    ) ; end test
    (test (last lst
          ) ; end last
      who (sek-last s
          ) ; end sek-last
    ) ; end test
  ) ; end when
) ; end define

(define (more-chk-m who e lst
        ) ; end more-chk-m
  (mutable-sek-check e who
  ) ; end mutable-sek-check
  (define n (length lst
            ) ; end length
  ) ; end define
  (define v (list->vector lst
            ) ; end list->vector
  ) ; end define
  (test n who (mutable-sek-length e
              ) ; end mutable-sek-length
  ) ; end test
  (test #t who (equal? (mutable-sek->list e
                       ) ; end mutable-sek->list
                       lst
               ) ; end equal?
  ) ; end test
  (test #t who (equal? (vector->list (mutable-sek->vector e
                                     ) ; end mutable-sek->vector
                       ) ; end vector->list
                       lst
               ) ; end equal?
  ) ; end test
  (test #t who (for/and ([i (in-list (more-bidx n
                                     ) ; end more-bidx
                            ) ; end in-list
                         ] ; end i
                         #:when (< i n
                                ) ; end <
                        ) ; end form
                 (equal? (mutable-sek-ref e i
                         ) ; end mutable-sek-ref
                         (vector-ref v i
                         ) ; end vector-ref
                 ) ; end equal?
               ) ; end for/and
  ) ; end test
  (test #t who (equal? (for/list ([x (in-mutable-sek e
                                     ) ; end in-mutable-sek
                                  ] ; end x
                                 ) ; end form
                         x
                       ) ; end for/list
                       lst
               ) ; end equal?
  ) ; end test
  (test (zero? n
        ) ; end zero?
    who (mutable-sek-empty? e
        ) ; end mutable-sek-empty?
  ) ; end test
  (when (pair? lst
        ) ; end pair?
    (test (car lst
          ) ; end car
      who (mutable-sek-first e
          ) ; end mutable-sek-first
    ) ; end test
    (test (last lst
          ) ; end last
      who (mutable-sek-last e
          ) ; end mutable-sek-last
    ) ; end test
  ) ; end when
) ; end define

(define (more-push-back-build n [f values
                                ] ; end f
        ) ; end more-push-back-build
  (define e (mutable-sek
            ) ; end mutable-sek
  ) ; end define
  (for ([i n
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e (f i
                              ) ; end f
    ) ; end mutable-sek-push-back!
  ) ; end for
  e
) ; end define
(define (more-push-front-build n [f values
                                 ] ; end f
        ) ; end more-push-front-build
  (define e (mutable-sek
            ) ; end mutable-sek
  ) ; end define
  (for ([i (in-range (sub1 n
                     ) ; end sub1
                     -1 -1
           ) ; end in-range
        ] ; end i
       ) ; end form
    (mutable-sek-push-front! e (f i
                               ) ; end f
    ) ; end mutable-sek-push-front!
  ) ; end for
  e
) ; end define

;; ---------------------------------------------------------------------------
;; A. 每个构造器 × 跨阈值的尺寸 (32 / 128 / 2048 / 32768)

(define more-sizes '(0 1 2 31 32 33 127 128 129 255 256 257 2047 2048 2049 4095 4096 4097 32767 32768 32769 40000
                    ) ; end 0
) ; end define

(for ([n (in-list more-sizes
         ) ; end in-list
      ] ; end n
     ) ; end form
  (define lst (more-iota n
              ) ; end more-iota
  ) ; end define
  (define vec (list->vector lst
              ) ; end list->vector
  ) ; end define
  (more-chk-s 'list->sek (list->sek lst
                         ) ; end list->sek
              lst
  ) ; end more-chk-s
  (more-chk-s 'vector->sek (vector->sek vec
                           ) ; end vector->sek
              lst
  ) ; end more-chk-s
  (more-chk-s 'for/sek (for/sek ([i n
                                 ] ; end i
                                ) ; end form
                         i
                       ) ; end for/sek
              lst
  ) ; end more-chk-s
  (more-chk-s 'sequence->sek/range (sequence->sek (in-range n
                                                  ) ; end in-range
                                   ) ; end sequence->sek
              lst
  ) ; end more-chk-s
  (more-chk-s 'sequence->sek/list (sequence->sek lst
                                  ) ; end sequence->sek
              lst
  ) ; end more-chk-s
  (more-chk-s 'sequence->sek/vector (sequence->sek vec
                                    ) ; end sequence->sek
              lst
  ) ; end more-chk-s
  (more-chk-s 'sek-apply (apply sek lst
                         ) ; end apply
              lst
  ) ; end more-chk-s
  (more-chk-s 'push-back-fold (for/fold ([s empty-sek
                                         ] ; end s
                                        ) ; end form
                                ([i n
                                 ] ; end i
                                ) ; end form
                                (sek-push-back s i
                                ) ; end sek-push-back
                              ) ; end for/fold
              lst
  ) ; end more-chk-s
  (more-chk-s 'push-front-fold (for/fold ([s empty-sek
                                          ] ; end s
                                         ) ; end form
                                 ([i (in-range (sub1 n
                                               ) ; end sub1
                                               -1 -1
                                     ) ; end in-range
                                  ] ; end i
                                 ) ; end form
                                 (sek-push-front s i
                                 ) ; end sek-push-front
                               ) ; end for/fold
              lst
  ) ; end more-chk-s
  (more-chk-s 'sek-map (sek-map (list->sek lst
                                ) ; end list->sek
                                values
                       ) ; end sek-map
              lst
  ) ; end more-chk-s
  (more-chk-s 'sek-filter (sek-filter (list->sek lst
                                      ) ; end list->sek
                                      (lambda (x
                                              ) ; end x
                                        #t
                                      ) ; end lambda
                          ) ; end sek-filter
              lst
  ) ; end more-chk-s
  (more-chk-s 'sek-reverse (sek-reverse (list->sek (reverse lst
                                                   ) ; end reverse
                                        ) ; end list->sek
                           ) ; end sek-reverse
              lst
  ) ; end more-chk-s
  (more-chk-m 'list->mutable-sek (list->mutable-sek lst
                                 ) ; end list->mutable-sek
              lst
  ) ; end more-chk-m
  (more-chk-m 'vector->mutable-sek (vector->mutable-sek vec
                                   ) ; end vector->mutable-sek
              lst
  ) ; end more-chk-m
  (more-chk-m 'make-mutable-sek (make-mutable-sek n 'q
                                ) ; end make-mutable-sek
              (make-list n 'q
              ) ; end make-list
  ) ; end more-chk-m
  (more-chk-m 'mutable-sek-apply (apply mutable-sek lst
                                 ) ; end apply
              lst
  ) ; end more-chk-m
  (more-chk-m 'for/mutable-sek (for/mutable-sek ([i n
                                                 ] ; end i
                                                ) ; end form
                                                i
                               ) ; end for/mutable-sek
              lst
  ) ; end more-chk-m
  (more-chk-m 'sequence->mutable-sek/range (sequence->mutable-sek (in-range n
                                                                  ) ; end in-range
                                           ) ; end sequence->mutable-sek
              lst
  ) ; end more-chk-m
  (more-chk-m 'push-back-loop (more-push-back-build n
                              ) ; end more-push-back-build
              lst
  ) ; end more-chk-m
  (more-chk-m 'push-front-loop (more-push-front-build n
                               ) ; end more-push-front-build
              lst
  ) ; end more-chk-m
  (more-chk-m 'sek->mutable-sek (sek->mutable-sek (list->sek lst
                                                  ) ; end list->sek
                                ) ; end sek->mutable-sek
              lst
  ) ; end more-chk-m
  (more-chk-s 'snapshot (mutable-sek-snapshot (list->mutable-sek lst
                                              ) ; end list->mutable-sek
                        ) ; end mutable-sek-snapshot
              lst
  ) ; end more-chk-s
  (more-chk-m 'copy (mutable-sek-copy (list->mutable-sek lst
                                      ) ; end list->mutable-sek
                    ) ; end mutable-sek-copy
              lst
  ) ; end more-chk-m
) ; end for

;; 短向量 + 短向量跨过 32
(more-chk-s 'short+short (sek-append (list->sek (more-iota 20
                                                ) ; end more-iota
                                     ) ; end list->sek
                                     (list->sek (more-iota 20 20
                                                ) ; end more-iota
                                     ) ; end list->sek
                         ) ; end sek-append
            (more-iota 40
            ) ; end more-iota
) ; end more-chk-s
(more-chk-s 'short+short-32 (sek-append (list->sek (more-iota 16
                                                   ) ; end more-iota
                                        ) ; end list->sek
                                        (list->sek (more-iota 16 16
                                                   ) ; end more-iota
                                        ) ; end list->sek
                            ) ; end sek-append
            (more-iota 32
            ) ; end more-iota
) ; end more-chk-s
(more-chk-s 'short+short-33 (sek-append (list->sek (more-iota 16
                                                   ) ; end more-iota
                                        ) ; end list->sek
                                        (list->sek (more-iota 17 16
                                                   ) ; end more-iota
                                        ) ; end list->sek
                            ) ; end sek-append
            (more-iota 33
            ) ; end more-iota
) ; end more-chk-s
(more-chk-s 'append-1-by-1 (for/fold ([s empty-sek
                                      ] ; end s
                                     ) ; end form
                             ([i 3000
                              ] ; end i
                             ) ; end form
                             (sek-append s (sek i
                                           ) ; end sek
                             ) ; end sek-append
                           ) ; end for/fold
            (more-iota 3000
            ) ; end more-iota
) ; end more-chk-s
(more-chk-s 'prepend-1-by-1 (for/fold ([s empty-sek
                                       ] ; end s
                                      ) ; end form
                              ([i (in-range 2999 -1 -1
                                  ) ; end in-range
                               ] ; end i
                              ) ; end form
                              (sek-append (sek i
                                          ) ; end sek
                                          s
                              ) ; end sek-append
                            ) ; end for/fold
            (more-iota 3000
            ) ; end more-iota
) ; end more-chk-s

;; ---------------------------------------------------------------------------
;; B. 深树 (≥ 3 层, 200000 > 6 × 128·16·16): 边界下标上的 split / insert / delete / set / sublist

(define more-N 200000
) ; end define
(define more-lst (more-iota more-N
                 ) ; end more-iota
) ; end define
(define more-vec (list->vector more-lst
                 ) ; end list->vector
) ; end define
(define more-big (list->sek more-lst
                 ) ; end list->sek
) ; end define
(more-chk-s 'deep more-big more-lst
) ; end more-chk-s
(test #t 'deep-equal-vector (equal? more-big (vector->sek more-vec
                                             ) ; end vector->sek
                            ) ; end equal?
) ; end test
(test #t 'deep-equal-for/sek (equal? more-big (for/sek ([i more-N
                                                        ] ; end i
                                                       ) ; end form
                                                i
                                              ) ; end for/sek
                             ) ; end equal?
) ; end test
(test #t 'deep-hash (= (equal-hash-code more-big
                       ) ; end equal-hash-code
                       (equal-hash-code (for/sek ([i more-N
                                                  ] ; end i
                                                 ) ; end form
                                          i
                                        ) ; end for/sek
                       ) ; end equal-hash-code
                    ) ; end =
) ; end test

(define more-big-hash (equal-hash-code more-big
                      ) ; end equal-hash-code
) ; end define
(for ([i (in-list (more-bidx more-N
                  ) ; end more-bidx
         ) ; end in-list
      ] ; end i
     ) ; end form
  (define-values (a b
                 ) ; end a
    (sek-split more-big i
    ) ; end sek-split
  ) ; end define-values
  (sek-check a 'deep-split-a
  ) ; end sek-check
  (sek-check b 'deep-split-b
  ) ; end sek-check
  (test (list i (- more-N i
                ) ; end -
        ) ; end list
    'deep-split-len (list (sek-length a
                          ) ; end sek-length
                          (sek-length b
                          ) ; end sek-length
                    ) ; end list
  ) ; end test
  (test #t 'deep-split-ends
        (and (or (zero? i
                 ) ; end zero?
                 (and (eqv? 0 (sek-first a
                              ) ; end sek-first
                      ) ; end eqv?
                      (eqv? (sub1 i
                            ) ; end sub1
                            (sek-last a
                            ) ; end sek-last
                      ) ; end eqv?
                 ) ; end and
             ) ; end or
             (or (= i more-N
                 ) ; end =
                 (and (eqv? i (sek-first b
                              ) ; end sek-first
                      ) ; end eqv?
                      (eqv? (sub1 more-N
                            ) ; end sub1
                            (sek-last b
                            ) ; end sek-last
                      ) ; end eqv?
                 ) ; end and
             ) ; end or
        ) ; end and
  ) ; end test
  (define back (sek-append a b
               ) ; end sek-append
  ) ; end define
  (sek-check back 'deep-split-append
  ) ; end sek-check
  (test #t 'deep-split-append-equal (equal? back more-big
                                    ) ; end equal?
  ) ; end test
  (test #t 'deep-split-hash (= (equal-hash-code back
                               ) ; end equal-hash-code
                               more-big-hash
                            ) ; end =
  ) ; end test
  ;; sublist/take/drop 与 split 一致
  (define tk (sek-take more-big i
             ) ; end sek-take
  ) ; end define
  (define dr (sek-drop more-big i
             ) ; end sek-drop
  ) ; end define
  (test #t 'deep-take (equal? tk a
                      ) ; end equal?
  ) ; end test
  (test #t 'deep-drop (equal? dr b
                      ) ; end equal?
  ) ; end test
  (sek-check tk 'deep-take
  ) ; end sek-check
  (sek-check dr 'deep-drop
  ) ; end sek-check
  (when (< i more-N
        ) ; end <
    ;; insert / delete / set 在同一下标
    (define ins (sek-insert more-big i 'ins
                ) ; end sek-insert
    ) ; end define
    (sek-check ins 'deep-insert
    ) ; end sek-check
    (test (add1 more-N
          ) ; end add1
      sek-length ins
    ) ; end test
    (test 'ins sek-ref ins i
    ) ; end test
    (test #t 'deep-insert-neighbors
          (and (or (zero? i
                   ) ; end zero?
                   (eqv? (sub1 i
                         ) ; end sub1
                         (sek-ref ins (sub1 i
                                      ) ; end sub1
                         ) ; end sek-ref
                   ) ; end eqv?
               ) ; end or
               (eqv? i (sek-ref ins (add1 i
                                    ) ; end add1
                       ) ; end sek-ref
               ) ; end eqv?
          ) ; end and
    ) ; end test
    (define del (sek-delete more-big i
                ) ; end sek-delete
    ) ; end define
    (sek-check del 'deep-delete
    ) ; end sek-check
    (test (sub1 more-N
          ) ; end sub1
      sek-length del
    ) ; end test
    (test #t 'deep-delete-neighbors
          (and (or (zero? i
                   ) ; end zero?
                   (eqv? (sub1 i
                         ) ; end sub1
                         (sek-ref del (sub1 i
                                      ) ; end sub1
                         ) ; end sek-ref
                   ) ; end eqv?
               ) ; end or
               (or (= i (sub1 more-N
                        ) ; end sub1
                   ) ; end =
                   (eqv? (add1 i
                         ) ; end add1
                         (sek-ref del i
                         ) ; end sek-ref
                   ) ; end eqv?
               ) ; end or
          ) ; end and
    ) ; end test
    (define set (sek-set more-big i 'set
                ) ; end sek-set
    ) ; end define
    (sek-check set 'deep-set
    ) ; end sek-check
    (test 'set sek-ref set i
    ) ; end test
    (test i sek-ref more-big i
    ) ; end test
  ) ; end when
) ; end for

;; 大窗口 sublist
(for ([pair (in-list '((0 200000
                       ) ; end 0
                       (1 199999
                       ) ; end 1
                       (128 199872
                       ) ; end 128
                       (2048 197952
                       ) ; end 2048
                       (32768 167232
                       ) ; end 32768
                       (32769 167231
                       ) ; end 32769
                       (65536 131072
                       ) ; end 65536
                       (100000 100001
                       ) ; end 100000
                      ) ; end form
            ) ; end in-list
      ] ; end pair
     ) ; end form
  (define a (car pair
            ) ; end car
  ) ; end define
  (define b (cadr pair
            ) ; end cadr
  ) ; end define
  (define r (sek-sublist more-big a b
            ) ; end sek-sublist
  ) ; end define
  (sek-check r 'deep-sublist
  ) ; end sek-check
  (test (- b a
        ) ; end -
    sek-length r
  ) ; end test
  (test #t 'deep-sublist-content (and (eqv? a (sek-first r
                                              ) ; end sek-first
                                      ) ; end eqv?
                                      (eqv? (sub1 b
                                            ) ; end sub1
                                            (sek-last r
                                            ) ; end sek-last
                                      ) ; end eqv?
                                      (eqv? (quotient (+ a b
                                                      ) ; end +
                                                      2
                                            ) ; end quotient
                                            (sek-ref r (- (quotient (+ a b
                                                                    ) ; end +
                                                                    2
                                                          ) ; end quotient
                                                          a
                                                       ) ; end -
                                            ) ; end sek-ref
                                      ) ; end eqv?
                                 ) ; end and
  ) ; end test
) ; end for

;; 多参数 append 与其校验
(let ([parts (for/list ([k 5
                        ] ; end k
                       ) ; end form
               (list->sek (more-iota 40000 (* k 40000
                                           ) ; end *
                          ) ; end more-iota
               ) ; end list->sek
             ) ; end for/list
      ] ; end parts
     ) ; end form
  (define s (apply sek-append parts
            ) ; end apply
  ) ; end define
  (more-chk-s 'append-5 s more-lst
  ) ; end more-chk-s
  (test #t 'append-0 (eq? empty-sek (sek-append
                                    ) ; end sek-append
                     ) ; end eq?
  ) ; end test
  (test #t 'append-1 (eq? (car parts
                          ) ; end car
                          (sek-append (car parts
                                      ) ; end car
                          ) ; end sek-append
                     ) ; end eq?
  ) ; end test
  (more-chk-s 'append-with-empties (sek-append empty-sek (car parts
                                                         ) ; end car
                                               empty-sek (cadr parts
                                                         ) ; end cadr
                                               empty-sek
                                   ) ; end sek-append
              (more-iota 80000
              ) ; end more-iota
  ) ; end more-chk-s
) ; end let

;; 持久 pop-back 到空 (sek.rktl 只做了 pop-front), 每 997 步校验不变量
(let loop ([s more-big
           ] ; end s
           [n more-N
           ] ; end n
          ) ; end form
  (cond
    [(zero? n
     ) ; end zero?
     (test #t sek-empty? s
     ) ; end test
    ] ; end clause
    [else
     (define-values (x s*
                    ) ; end x
       (sek-pop-back s
       ) ; end sek-pop-back
     ) ; end define-values
     (unless (eqv? x (sub1 n
                     ) ; end sub1
             ) ; end eqv?
       (test (sub1 n
             ) ; end sub1
         'pop-back x
       ) ; end test
     ) ; end unless
     (when (zero? (modulo n 997
                  ) ; end modulo
           ) ; end zero?
       (sek-check s* 'pop-back
       ) ; end sek-check
     ) ; end when
     (loop s* (sub1 n
              ) ; end sub1
     ) ; end loop
    ] ; end else
  ) ; end cond
) ; end let
(test #t 'pop-back-src-intact (equal? more-big (list->sek more-lst
                                               ) ; end list->sek
                              ) ; end equal?
) ; end test

;; sek-rest 链 (prop:stream 的 rest) 跨过 32 与 128
(let loop ([s (list->sek (more-iota 300
                         ) ; end more-iota
              ) ; end list->sek
           ] ; end s
           [k 0
           ] ; end k
          ) ; end form
  (unless (sek-empty? s
          ) ; end sek-empty?
    (when (memv k '(0 1 100 128 171 172 267 268 269 299
                   ) ; end 0
          ) ; end memv
      (sek-check s 'rest
      ) ; end sek-check
      (test k sek-first s
      ) ; end test
    ) ; end when
    (loop (sek-rest s
          ) ; end sek-rest
      (add1 k
      ) ; end add1
    ) ; end loop
  ) ; end unless
) ; end let

;; ---------------------------------------------------------------------------
;; C. 别名: 转换不得与参数 / 结果共享可变向量

(let* ([v (vector 1 2 3
          ) ; end vector
       ] ; end v
       [s (vector->sek v
          ) ; end vector->sek
       ] ; end s
      ) ; end form
  (vector-set! v 0 'z
  ) ; end vector-set!
  (test '(1 2 3
         ) ; end 1
    sek->list s
  ) ; end test
) ; end let*
(let* ([v (build-vector 300 values
          ) ; end build-vector
       ] ; end v
       [s (vector->sek v
          ) ; end vector->sek
       ] ; end s
      ) ; end form
  (vector-set! v 0 'z
  ) ; end vector-set!
  (vector-set! v 299 'z
  ) ; end vector-set!
  (test '(0 299
         ) ; end 0
    'vector->sek-alias (list (sek-ref s 0
                             ) ; end sek-ref
                             (sek-ref s 299
                             ) ; end sek-ref
                       ) ; end list
  ) ; end test
) ; end let*
(let* ([s (sek 1 2 3
          ) ; end sek
       ] ; end s
       [v (sek->vector s
          ) ; end sek->vector
       ] ; end v
      ) ; end form
  (vector-set! v 0 'z
  ) ; end vector-set!
  (test '(1 2 3
         ) ; end 1
    sek->list s
  ) ; end test
) ; end let*
(let* ([v (vector 1 2 3
          ) ; end vector
       ] ; end v
       [e (vector->mutable-sek v
          ) ; end vector->mutable-sek
       ] ; end e
      ) ; end form
  (vector-set! v 0 'z
  ) ; end vector-set!
  (test '(1 2 3
         ) ; end 1
    mutable-sek->list e
  ) ; end test
) ; end let*
(let* ([e (mutable-sek 1 2 3
          ) ; end mutable-sek
       ] ; end e
       [v (mutable-sek->vector e
          ) ; end mutable-sek->vector
       ] ; end v
      ) ; end form
  (vector-set! v 0 'z
  ) ; end vector-set!
  (test '(1 2 3
         ) ; end 1
    mutable-sek->list e
  ) ; end test
) ; end let*
(let* ([v (build-vector 300 values
          ) ; end build-vector
       ] ; end v
       [e (vector->mutable-sek v
          ) ; end vector->mutable-sek
       ] ; end e
      ) ; end form
  (vector-set! v 0 'z
  ) ; end vector-set!
  (mutable-sek-set! e 1 'y
  ) ; end mutable-sek-set!
  (test '(0 1
         ) ; end 0
    'vector->mutable-sek-alias (list (mutable-sek-ref e 0
                                     ) ; end mutable-sek-ref
                                     (vector-ref v 1
                                     ) ; end vector-ref
                               ) ; end list
  ) ; end test
) ; end let*
;; 伪装 / 监护向量: 经由伪装器读取
(let ([v (impersonate-vector (build-vector 300 values
                             ) ; end build-vector
                             (lambda (v i x
                                     ) ; end v
                               (* 2 x
                               ) ; end *
                             ) ; end lambda
                             (lambda (v i x
                                     ) ; end v
                               x
                             ) ; end lambda
         ) ; end impersonate-vector
      ] ; end v
     ) ; end form
  (test 598 sek-ref (vector->sek v
                    ) ; end vector->sek
    299
  ) ; end test
  (test 300 sek-length (vector->sek v
                       ) ; end vector->sek
  ) ; end test
  (test 598 mutable-sek-ref (vector->mutable-sek v
                            ) ; end vector->mutable-sek
    299
  ) ; end test
  (test 598 sek-ref (sequence->sek v
                    ) ; end sequence->sek
    299
  ) ; end test
  (test 598 mutable-sek-ref (sequence->mutable-sek v
                            ) ; end sequence->mutable-sek
    299
  ) ; end test
) ; end let
(let ([v (chaperone-vector (vector 1 2 3
                           ) ; end vector
                           (lambda (v i x
                                   ) ; end v
                             x
                           ) ; end lambda
                           (lambda (v i x
                                   ) ; end v
                             x
                           ) ; end lambda
         ) ; end chaperone-vector
      ] ; end v
     ) ; end form
  (test '(1 2 3
         ) ; end 1
    sek->list (vector->sek v
              ) ; end vector->sek
  ) ; end test
  (test '(1 2 3
         ) ; end 1
    mutable-sek->list (vector->mutable-sek v
                      ) ; end vector->mutable-sek
  ) ; end test
) ; end let
;; 监护的元素原样存取
(let* ([p (chaperone-procedure add1 (lambda (x
                                            ) ; end x
                                      x
                                    ) ; end lambda
          ) ; end chaperone-procedure
       ] ; end p
       [s (sek p
          ) ; end sek
       ] ; end s
       [e (sek->mutable-sek s
          ) ; end sek->mutable-sek
       ] ; end e
      ) ; end form
  (test #t 'chaperoned-elem (and (eq? p (sek-ref s 0
                                        ) ; end sek-ref
                                 ) ; end eq?
                                 (eq? p (mutable-sek-ref e 0
                                        ) ; end mutable-sek-ref
                                 ) ; end eq?
                                 (eq? p (sek-first (mutable-sek-snapshot e
                                                   ) ; end mutable-sek-snapshot
                                        ) ; end sek-first
                                 ) ; end eq?
                            ) ; end and
  ) ; end test
) ; end let*

;; ---------------------------------------------------------------------------
;; D. 性质: 相等 / 哈希 / 打印 / 流 / 序列 / 序列化

(let ([n 5000
      ] ; end n
     ) ; end form
  (define lst (more-iota n
              ) ; end more-iota
  ) ; end define
  (define a (list->sek lst
            ) ; end list->sek
  ) ; end define
  (define b (for/fold ([s empty-sek
                       ] ; end s
                      ) ; end form
              ([i (in-range (sub1 n
                            ) ; end sub1
                            -1 -1
                  ) ; end in-range
               ] ; end i
              ) ; end form
              (sek-push-front s i
              ) ; end sek-push-front
            ) ; end for/fold
  ) ; end define
  (define c (let-values ([(x y
                          ) ; end x
                          (sek-split a 1234
                          ) ; end sek-split
                         ] ; end clause
                        ) ; end form
              (sek-append x y
              ) ; end sek-append
            ) ; end let-values
  ) ; end define
  (define d (sek-map a values
            ) ; end sek-map
  ) ; end define
  (define e (sek-append (sek-take a 777
                        ) ; end sek-take
                        (sek-drop a 777
                        ) ; end sek-drop
            ) ; end sek-append
  ) ; end define
  (test #t 'equal-structures (and (equal? a b
                                  ) ; end equal?
                                  (equal? b c
                                  ) ; end equal?
                                  (equal? c d
                                  ) ; end equal?
                                  (equal? d e
                                  ) ; end equal?
                                  (equal? e a
                                  ) ; end equal?
                             ) ; end and
  ) ; end test
  (test #t 'hash-structures (= (equal-hash-code a
                               ) ; end equal-hash-code
                               (equal-hash-code b
                               ) ; end equal-hash-code
                               (equal-hash-code c
                               ) ; end equal-hash-code
                               (equal-hash-code d
                               ) ; end equal-hash-code
                               (equal-hash-code e
                               ) ; end equal-hash-code
                            ) ; end =
  ) ; end test
  (test #t 'equal-always (equal-always? a c
                         ) ; end equal-always?
  ) ; end test
  (test #f 'equal-tail (equal? a (sek-set a (sub1 n
                                            ) ; end sub1
                                          'x
                                 ) ; end sek-set
                       ) ; end equal?
  ) ; end test
  (test #f 'equal-head (equal? a (sek-set a 0 'x
                                 ) ; end sek-set
                       ) ; end equal?
  ) ; end test
  (test #f 'equal-len (equal? a (sek-take a (sub1 n
                                            ) ; end sub1
                                ) ; end sek-take
                      ) ; end equal?
  ) ; end test
  (define m1 (list->mutable-sek lst
             ) ; end list->mutable-sek
  ) ; end define
  (define m2 (more-push-front-build n
             ) ; end more-push-front-build
  ) ; end define
  (define m3 (more-push-back-build n
             ) ; end more-push-back-build
  ) ; end define
  (define m4 (sek->mutable-sek a
             ) ; end sek->mutable-sek
  ) ; end define
  (test #t 'equal-mutable-structures (and (equal? m1 m2
                                          ) ; end equal?
                                          (equal? m2 m3
                                          ) ; end equal?
                                          (equal? m3 m4
                                          ) ; end equal?
                                     ) ; end and
  ) ; end test
  (test #t 'hash-mutable-structures (= (equal-hash-code m1
                                       ) ; end equal-hash-code
                                       (equal-hash-code m2
                                       ) ; end equal-hash-code
                                       (equal-hash-code m3
                                       ) ; end equal-hash-code
                                       (equal-hash-code m4
                                       ) ; end equal-hash-code
                                    ) ; end =
  ) ; end test
  (mutable-sek-set! m4 2500 'x
  ) ; end mutable-sek-set!
  (test #f 'equal-mutable-after-set (equal? m1 m4
                                    ) ; end equal?
  ) ; end test
  (test #f 'equal-sek-vs-mutable (equal? a m1
                                 ) ; end equal?
  ) ; end test
  ;; 嵌套
  (test #t 'equal-nested (equal? (sek (sek 1 2
                                      ) ; end sek
                                      (mutable-sek 3
                                      ) ; end mutable-sek
                                      "s"
                                 ) ; end sek
                                 (sek (sek 1 2
                                      ) ; end sek
                                      (mutable-sek 3
                                      ) ; end mutable-sek
                                      (string #\s
                                      ) ; end string
                                 ) ; end sek
                         ) ; end equal?
  ) ; end test
  (test #t 'hash-nested (= (equal-hash-code (sek (sek 1 2
                                                 ) ; end sek
                                                 (mutable-sek 3
                                                 ) ; end mutable-sek
                                            ) ; end sek
                           ) ; end equal-hash-code
                           (equal-hash-code (sek (sek 1 2
                                                 ) ; end sek
                                                 (mutable-sek 3
                                                 ) ; end mutable-sek
                                            ) ; end sek
                           ) ; end equal-hash-code
                        ) ; end =
  ) ; end test
  (test #f 'equal-always-nested (equal-always? (sek (mutable-sek 3
                                                    ) ; end mutable-sek
                                               ) ; end sek
                                               (sek (mutable-sek 3
                                                    ) ; end mutable-sek
                                               ) ; end sek
                                ) ; end equal-always?
  ) ; end test
  ;; 哈希表键
  (define h (make-hash
            ) ; end make-hash
  ) ; end define
  (hash-set! h a 'a
  ) ; end hash-set!
  (test 'a hash-ref h c #f
  ) ; end test
  (test #f hash-ref h (sek-push-back a 'z
                      ) ; end sek-push-back
    #f
  ) ; end test
) ; end let

;; 打印
(test "(sek 'a \"b\" (sek 1) (mutable-sek 2))" (lambda (s
                                                       ) ; end s
                                                 (format "~v" s
                                                 ) ; end format
                                               ) ; end lambda
  (sek 'a "b" (sek 1
              ) ; end sek
       (mutable-sek 2
       ) ; end mutable-sek
  ) ; end sek
) ; end test
(test "#<sek: a \"b\" #<sek: 1> #<mutable-sek: 2>>" (lambda (s
                                                            ) ; end s
                                                      (format "~s" s
                                                      ) ; end format
                                                    ) ; end lambda
  (sek 'a "b" (sek 1
              ) ; end sek
       (mutable-sek 2
       ) ; end mutable-sek
  ) ; end sek
) ; end test
(test "#<sek: a b>" (lambda (s
                            ) ; end s
                      (format "~a" s
                      ) ; end format
                    ) ; end lambda
  (sek 'a "b"
  ) ; end sek
) ; end test
(test "(list (sek 1) (mutable-sek 2))" (lambda (s
                                               ) ; end s
                                         (format "~v" s
                                         ) ; end format
                                       ) ; end lambda
  (list (sek 1
        ) ; end sek
        (mutable-sek 2
        ) ; end mutable-sek
  ) ; end list
) ; end test
(test "#<mutable-sek>" (lambda (s
                               ) ; end s
                         (format "~a" s
                         ) ; end format
                       ) ; end lambda
  (mutable-sek
  ) ; end mutable-sek
) ; end test
(test "(mutable-sek)" (lambda (s
                              ) ; end s
                        (format "~v" s
                        ) ; end format
                      ) ; end lambda
  (mutable-sek
  ) ; end mutable-sek
) ; end test
(test "(sek)" (lambda (s
                      ) ; end s
                (format "~v" s
                ) ; end format
              ) ; end lambda
  (sek
  ) ; end sek
) ; end test
(let ([str (format "~a" (list->sek (more-iota 300
                                   ) ; end more-iota
                        ) ; end list->sek
           ) ; end format
      ] ; end str
     ) ; end form
  (test #t 'print-big (and (regexp-match? #rx"^#<sek: 0 1 2 " str
                           ) ; end regexp-match?
                           (regexp-match? #rx" 298 299>$" str
                           ) ; end regexp-match?
                           (= 300 (length (cdr (regexp-split #rx" " (substring str 0 (sub1 (string-length str
                                                                                           ) ; end string-length
                                                                                     ) ; end sub1
                                                                    ) ; end substring
                                               ) ; end regexp-split
                                          ) ; end cdr
                                  ) ; end length
                           ) ; end =
                      ) ; end and
  ) ; end test
) ; end let
(let ([str (format "~v" (more-push-front-build 300
                        ) ; end more-push-front-build
           ) ; end format
      ] ; end str
     ) ; end form
  (test #t 'print-big-mutable (and (regexp-match? #rx"^\\(mutable-sek 0 1 2 " str
                                   ) ; end regexp-match?
                                   (regexp-match? #rx" 298 299\\)$" str
                                   ) ; end regexp-match?
                              ) ; end and
  ) ; end test
) ; end let

;; 流 / 序列 (大尺寸, 跨段)
(let ([n 5000
      ] ; end n
     ) ; end form
  (define lst (more-iota n
              ) ; end more-iota
  ) ; end define
  (define s (list->sek lst
            ) ; end list->sek
  ) ; end define
  (define e (list->mutable-sek lst
            ) ; end list->mutable-sek
  ) ; end define
  (test #t 'prop:sequence-big (equal? (for/list ([x s
                                                 ] ; end x
                                                ) ; end form
                                        x
                                      ) ; end for/list
                                      lst
                              ) ; end equal?
  ) ; end test
  (test #t 'prop:sequence-mutable-big (equal? (for/list ([x e
                                                         ] ; end x
                                                        ) ; end form
                                                x
                                              ) ; end for/list
                                              lst
                                      ) ; end equal?
  ) ; end test
  (test #t 'in-sek-as-value (equal? (for/list ([x (in-values-sequence (in-sek s
                                                                      ) ; end in-sek
                                                  ) ; end in-values-sequence
                                               ] ; end x
                                              ) ; end form
                                      (car x
                                      ) ; end car
                                    ) ; end for/list
                                    lst
                            ) ; end equal?
  ) ; end test
  (test #t 'in-mutable-sek-as-value (equal? (sequence->list (in-mutable-sek e
                                                            ) ; end in-mutable-sek
                                            ) ; end sequence->list
                                            lst
                                    ) ; end equal?
  ) ; end test
  (test #t 'sequence-ref (= 4321 (sequence-ref s 4321
                                 ) ; end sequence-ref
                         ) ; end =
  ) ; end test
  (test #t 'in-stream-big (equal? (for/list ([x (in-stream s
                                                ) ; end in-stream
                                             ] ; end x
                                            ) ; end form
                                    x
                                  ) ; end for/list
                                  lst
                          ) ; end equal?
  ) ; end test
  (test #t 'stream-ref-big (= 2500 (stream-ref s 2500
                                   ) ; end stream-ref
                           ) ; end =
  ) ; end test
  (test #t 'stream-fold (= (apply + lst
                           ) ; end apply
                           (stream-fold + 0 s
                           ) ; end stream-fold
                        ) ; end =
  ) ; end test
  (test #t 'stream-take (equal? (stream->list (stream-take s 200
                                              ) ; end stream-take
                                ) ; end stream->list
                                (more-iota 200
                                ) ; end more-iota
                        ) ; end equal?
  ) ; end test
  (test #t 'stream-tail-check (let ([t (stream-tail s 4990
                                       ) ; end stream-tail
                                    ] ; end t
                                   ) ; end form
                                (sek-check t 'stream-tail
                                ) ; end sek-check
                                (equal? (stream->list t
                                        ) ; end stream->list
                                        (more-iota 10 4990
                                        ) ; end more-iota
                                ) ; end equal?
                              ) ; end let
  ) ; end test
  (test '(0 1 2 3
         ) ; end 0
    'in-sek-break (for/list ([x (in-sek s
                                ) ; end in-sek
                             ] ; end x
                             #:break (= x 4
                                     ) ; end =
                            ) ; end form
                    x
                  ) ; end for/list
  ) ; end test
  (test (more-iota 130
        ) ; end more-iota
    'in-sek-break-cross-chunk (for/list ([x (in-sek s
                                            ) ; end in-sek
                                         ] ; end x
                                         #:break (= x 130
                                                 ) ; end =
                                        ) ; end form
                                x
                              ) ; end for/list
  ) ; end test
  (test 40 'in-sek-when (for/sum ([x (in-sek s
                                     ) ; end in-sek
                                  ] ; end x
                                  #:when (zero? (modulo x 128
                                                ) ; end modulo
                                         ) ; end zero?
                                 ) ; end form
                          1
                        ) ; end for/sum
  ) ; end test
  (test (more-iota 129
        ) ; end more-iota
    'in-sek-final (for/list ([x (in-sek s
                                ) ; end in-sek
                             ] ; end x
                             #:final (= x 128
                                     ) ; end =
                            ) ; end form
                    x
                  ) ; end for/list
  ) ; end test
  (test (more-iota 130
        ) ; end more-iota
    'in-mutable-sek-break (for/list ([x (in-mutable-sek e
                                        ) ; end in-mutable-sek
                                     ] ; end x
                                     #:break (= x 130
                                             ) ; end =
                                    ) ; end form
                            x
                          ) ; end for/list
  ) ; end test
  (test 40 'in-mutable-sek-when (for/sum ([x (in-mutable-sek e
                                             ) ; end in-mutable-sek
                                          ] ; end x
                                          #:when (zero? (modulo x 128
                                                        ) ; end modulo
                                                 ) ; end zero?
                                         ) ; end form
                                  1
                                ) ; end for/sum
  ) ; end test
  (test '(0 1 2
         ) ; end 0
    'in-sek-nested (for*/list ([x (in-sek (sek 0 1 2
                                          ) ; end sek
                                  ) ; end in-sek
                               ] ; end x
                               [y (in-sek (sek 'a
                                          ) ; end sek
                                  ) ; end in-sek
                               ] ; end y
                              ) ; end form
                              x
                   ) ; end for*/list
  ) ; end test
  (test (* 2 (apply + lst
             ) ; end apply
        ) ; end *
    'in-sek-two-seqs (for/sum ([x (in-sek s
                                  ) ; end in-sek
                               ] ; end x
                               [y (in-mutable-sek e
                                  ) ; end in-mutable-sek
                               ] ; end y
                              ) ; end form
                       (+ x y
                       ) ; end +
                     ) ; end for/sum
  ) ; end test
) ; end let

;; 推导式: #:break / #:final / 体内 break / #:when
(test '(0 1 2 3 4
       ) ; end 0
  sek->list (for/sek ([i 10
                      ] ; end i
                      #:break (= i 5
                              ) ; end =
                     ) ; end form
              i
            ) ; end for/sek
) ; end test
(test '(0 1 2
       ) ; end 0
  sek->list (for/sek ([i 10
                      ] ; end i
                     ) ; end form
              #:break (= i 3
                      ) ; end =
              i
            ) ; end for/sek
) ; end test
(test '(0 2 4 6 8
       ) ; end 0
  sek->list (for/sek ([i 10
                      ] ; end i
                      #:when (even? i
                             ) ; end even?
                     ) ; end form
              i
            ) ; end for/sek
) ; end test
(test '(0 1 2 3
       ) ; end 0
  sek->list (for/sek ([i 10
                      ] ; end i
                      #:final (= i 3
                              ) ; end =
                     ) ; end form
              i
            ) ; end for/sek
) ; end test
(test '((0 0
        ) ; end 0
        (0 1
        ) ; end 0
       ) ; end form
  mutable-sek->list (for*/mutable-sek ([i 3
                                       ] ; end i
                                       [j 3
                                       ] ; end j
                                       #:final (= j 1
                                               ) ; end =
                                      ) ; end form
                                      (list i j
                                      ) ; end list
                    ) ; end for*/mutable-sek
) ; end test
(test '(a b
       ) ; end a
  sek->list (for/sek ([i 2
                      ] ; end i
                     ) ; end form
              (define x (if (= i 0
                            ) ; end =
                            'a 'b
                        ) ; end if
              ) ; end define
              x
            ) ; end for/sek
) ; end test
(sek-check (for/sek ([i 300
                     ] ; end i
                    ) ; end form
             i
           ) ; end for/sek
           'for/sek-check
) ; end sek-check
(mutable-sek-check (for/mutable-sek ([i 300
                                     ] ; end i
                                    ) ; end form
                                    i
                   ) ; end for/mutable-sek
                   'for/mutable-sek-check
) ; end mutable-sek-check

;; 五段都有内容的 mutable-sek (front 裸 / ifront / middle / iback / back 裸)
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
     ) ; end form
  (for ([i 300
        ] ; end i
       ) ; end form
    (mutable-sek-push-front! e (- 299 i
                               ) ; end -
    ) ; end mutable-sek-push-front!
  ) ; end for
  (for ([i 300
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e (+ 300 i
                              ) ; end +
    ) ; end mutable-sek-push-back!
  ) ; end for
  (define lst (more-iota 600
              ) ; end more-iota
  ) ; end define
  (more-chk-m 'five-segments e lst
  ) ; end more-chk-m
  (test #t 'five-segments-ref-all (for/and ([i 600
                                            ] ; end i
                                           ) ; end form
                                    (eqv? i (mutable-sek-ref e i
                                            ) ; end mutable-sek-ref
                                    ) ; end eqv?
                                  ) ; end for/and
  ) ; end test
  (test (apply + lst
        ) ; end apply
    'five-segments-fold (mutable-sek-fold e + 0
                        ) ; end mutable-sek-fold
  ) ; end test
  (let ([acc '()
        ] ; end acc
       ) ; end form
    (mutable-sek-for-each e (lambda (x
                                    ) ; end x
                              (set! acc (cons x acc
                                        ) ; end cons
                              ) ; end set!
                            ) ; end lambda
    ) ; end mutable-sek-for-each
    (test lst 'five-segments-for-each (reverse acc
                                      ) ; end reverse
    ) ; end test
  ) ; end let
  (for ([i 600
        ] ; end i
       ) ; end form
    (mutable-sek-set! e i (- i
                          ) ; end -
    ) ; end mutable-sek-set!
  ) ; end for
  (more-chk-m 'five-segments-set e (map - lst
                                   ) ; end map
  ) ; end more-chk-m
  (test #t 'five-segments-pop (for/and ([i 300
                                        ] ; end i
                                       ) ; end form
                                (and (eqv? (- i
                                           ) ; end -
                                           (mutable-sek-pop-front! e
                                           ) ; end mutable-sek-pop-front!
                                     ) ; end eqv?
                                     (eqv? (- (- 599 i
                                              ) ; end -
                                           ) ; end -
                                           (mutable-sek-pop-back! e
                                           ) ; end mutable-sek-pop-back!
                                     ) ; end eqv?
                                ) ; end and
                              ) ; end for/and
  ) ; end test
  (test #t mutable-sek-empty? e
  ) ; end test
  (mutable-sek-check e 'five-segments-empty
  ) ; end mutable-sek-check
) ; end let

;; member? / index-of 的 eql? 参数 (顺序: (eql? v elem)) 与大尺寸
(test 2 sek-index-of (sek 1 2 3
                     ) ; end sek
  2 <
) ; end test
(test #t sek-member? (sek "a" "b"
                     ) ; end sek
  "B" string-ci=?
) ; end test
(test #f sek-member? (sek "a" "b"
                     ) ; end sek
  "B"
) ; end test
(test 0 sek-index-of (sek 'x 'y 'x
                     ) ; end sek
  'x
) ; end test
(test #f sek-index-of empty-sek 1
) ; end test
(test 150000 sek-index-of more-big 150000
) ; end test
(test #t sek-member? more-big 199999 eqv?
) ; end test
(test #f sek-member? more-big 200000
) ; end test
(test 3 sek-index-of (sek 1 2 3 'z
                     ) ; end sek
  'z eq?
) ; end test

;; 序列化: 大尺寸 / 嵌套 / 后端无关
;; deserialize 一律放在 lambda 内: 反序列化失败只记失败, 不中断整份文件
(let ([s (list->sek (more-iota 5000
                    ) ; end more-iota
         ) ; end list->sek
      ] ; end s
     ) ; end form
  (test #t (lambda () (let ([s2 (deserialize (serialize s
                                             ) ; end serialize
                                ) ; end deserialize
                            ] ; end s2
                           ) ; end form
                        (sek-check s2 'deserialize
                        ) ; end sek-check
                        (and (sek? s2
                             ) ; end sek?
                             (equal? s s2
                             ) ; end equal?
                        ) ; end and
                      ) ; end let
           ) ; end lambda
  ) ; end test
) ; end let
(test (sek (sek 1 2
           ) ; end sek
           "s" (list (sek 3
                     ) ; end sek
               ) ; end list
      ) ; end sek
  deserialize (serialize (sek (sek 1 2
                              ) ; end sek
                              "s" (list (sek 3
                                        ) ; end sek
                                  ) ; end list
                         ) ; end sek
              ) ; end serialize
) ; end test
(test #t (lambda () (sek? (sek-ref (deserialize (serialize (sek (sek 1 2
                                                                ) ; end sek
                                                           ) ; end sek
                                                ) ; end serialize
                                   ) ; end deserialize
                                   0
                          ) ; end sek-ref
                    ) ; end sek?
         ) ; end lambda
) ; end test
;; 序列化形式不得指向某个后端私有模块: 一个后端写出、另一个后端读入的值必须仍是 sek?
;; (fallback 后端写出的形式指向 sek-fallback.rkt 的 deserialize 子模块, kernel 后端读入后 sek? 为 #f)
(test #f 'serialize-backend-neutral (regexp-match? #rx"sek-fallback" (format "~s" (serialize (sek 1 2 3
                                                                                             ) ; end sek
                                                                                  ) ; end serialize
                                                                     ) ; end format
                                    ) ; end regexp-match?
) ; end test

;; ---------------------------------------------------------------------------
;; E. transience: 共享之后的写都不得穿透

;; E1. sek->mutable-sek: 各尺寸 (裸两端 / 中树 / 深树), 边界下标 set! + 两端 push/pop
(for ([n (in-list (list 3 20 33 100 1000 5000 more-N
                  ) ; end list
         ) ; end in-list
      ] ; end n
     ) ; end form
  (define lst (if (= n more-N
                  ) ; end =
                  more-lst (more-iota n
                           ) ; end more-iota
              ) ; end if
  ) ; end define
  (define s (if (= n more-N
                ) ; end =
                more-big (list->sek lst
                         ) ; end list->sek
            ) ; end if
  ) ; end define
  (define e (sek->mutable-sek s
            ) ; end sek->mutable-sek
  ) ; end define
  (define idxs (filter (lambda (i
                               ) ; end i
                         (< i n
                         ) ; end <
                       ) ; end lambda
                       (more-bidx n
                       ) ; end more-bidx
               ) ; end filter
  ) ; end define
  (for ([i idxs
        ] ; end i
       ) ; end form
    (mutable-sek-set! e i (list 'e i
                          ) ; end list
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-push-back! e 'eb
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-front! e 'ef
  ) ; end mutable-sek-push-front!
  (define e-lst (append '(ef
                         ) ; end ef
                        (for/list ([x lst
                                   ] ; end x
                                   [i (in-naturals
                                      ) ; end in-naturals
                                   ] ; end i
                                  ) ; end form
                          (if (memv i idxs
                              ) ; end memv
                              (list 'e i
                              ) ; end list
                              x
                          ) ; end if
                        ) ; end for/list
                        '(eb
                         ) ; end eb
                ) ; end append
  ) ; end define
  (more-chk-m 'e1-e e e-lst
  ) ; end more-chk-m
  (more-chk-s 'e1-s-intact s lst
  ) ; end more-chk-s
  ;; snapshot 之后再写
  (define snap (mutable-sek-snapshot e
               ) ; end mutable-sek-snapshot
  ) ; end define
  (more-chk-s 'e1-snap snap e-lst
  ) ; end more-chk-s
  (test 'ef mutable-sek-pop-front! e
  ) ; end test
  (test 'eb mutable-sek-pop-back! e
  ) ; end test
  (for ([i idxs
        ] ; end i
       ) ; end form
    (mutable-sek-set! e i (list 'e2 i
                          ) ; end list
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-push-back! e 'eb2
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-front! e 'ef2
  ) ; end mutable-sek-push-front!
  (define e2-lst (append '(ef2
                          ) ; end ef2
                         (for/list ([x lst
                                    ] ; end x
                                    [i (in-naturals
                                       ) ; end in-naturals
                                    ] ; end i
                                   ) ; end form
                           (if (memv i idxs
                               ) ; end memv
                               (list 'e2 i
                               ) ; end list
                               x
                           ) ; end if
                         ) ; end for/list
                         '(eb2
                          ) ; end eb2
                 ) ; end append
  ) ; end define
  (more-chk-m 'e1-e-after-snap e e2-lst
  ) ; end more-chk-m
  (more-chk-s 'e1-snap-intact snap e-lst
  ) ; end more-chk-s
  (more-chk-s 'e1-s-intact2 s lst
  ) ; end more-chk-s
  ;; copy 之后两边各写
  (define c (mutable-sek-copy e
            ) ; end mutable-sek-copy
  ) ; end define
  (for ([i idxs
        ] ; end i
       ) ; end form
    (mutable-sek-set! c (add1 i
                        ) ; end add1
                      (list 'c i
                      ) ; end list
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-push-back! c 'cb
  ) ; end mutable-sek-push-back!
  (for ([i idxs
        ] ; end i
       ) ; end form
    (mutable-sek-set! e (add1 i
                        ) ; end add1
                      (list 'e3 i
                      ) ; end list
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-push-front! e 'ef3
  ) ; end mutable-sek-push-front!
  (define c-lst (append (for/list ([x e2-lst
                                   ] ; end x
                                   [j (in-naturals
                                      ) ; end in-naturals
                                   ] ; end j
                                  ) ; end form
                          (if (and (> j 0
                                   ) ; end >
                                   (memv (sub1 j
                                         ) ; end sub1
                                         idxs
                                   ) ; end memv
                              ) ; end and
                              (list 'c (sub1 j
                                       ) ; end sub1
                              ) ; end list
                              x
                          ) ; end if
                        ) ; end for/list
                        '(cb
                         ) ; end cb
                ) ; end append
  ) ; end define
  (define e3-lst (cons 'ef3 (for/list ([x e2-lst
                                       ] ; end x
                                       [j (in-naturals
                                          ) ; end in-naturals
                                       ] ; end j
                                      ) ; end form
                              (if (and (> j 0
                                       ) ; end >
                                       (memv (sub1 j
                                             ) ; end sub1
                                             idxs
                                       ) ; end memv
                                  ) ; end and
                                  (list 'e3 (sub1 j
                                            ) ; end sub1
                                  ) ; end list
                                  x
                              ) ; end if
                            ) ; end for/list
                 ) ; end cons
  ) ; end define
  (more-chk-m 'e1-c c c-lst
  ) ; end more-chk-m
  (more-chk-m 'e1-e-after-copy e e3-lst
  ) ; end more-chk-m
  (more-chk-s 'e1-snap-intact3 snap e-lst
  ) ; end more-chk-s
  (more-chk-s 'e1-s-intact3 s lst
  ) ; end more-chk-s
  ;; 同一 sek 派生两个 mutable, 同端争用认领
  (define f1 (sek->mutable-sek s
             ) ; end sek->mutable-sek
  ) ; end define
  (define f2 (sek->mutable-sek s
             ) ; end sek->mutable-sek
  ) ; end define
  (mutable-sek-push-back! f1 'f1b
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-back! f2 'f2b
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-front! f1 'f1f
  ) ; end mutable-sek-push-front!
  (mutable-sek-push-front! f2 'f2f
  ) ; end mutable-sek-push-front!
  (mutable-sek-push-back! f2 'f2b2
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-back! f1 'f1b2
  ) ; end mutable-sek-push-back!
  (more-chk-m 'e1-f1 f1 (append '(f1f
                                 ) ; end f1f
                                lst '(f1b f1b2
                                     ) ; end f1b
                        ) ; end append
  ) ; end more-chk-m
  (more-chk-m 'e1-f2 f2 (append '(f2f
                                 ) ; end f2f
                                lst '(f2b f2b2
                                     ) ; end f2b
                        ) ; end append
  ) ; end more-chk-m
  (more-chk-s 'e1-s-intact4 s lst
  ) ; end more-chk-s
  ;; sequence->mutable-sek 共享 / sequence->sek 复制
  (define g (sequence->mutable-sek s
            ) ; end sequence->mutable-sek
  ) ; end define
  (when (> n 0
        ) ; end >
    (mutable-sek-set! g 0 'g0
    ) ; end mutable-sek-set!
  ) ; end when
  (mutable-sek-push-back! g 'gb
  ) ; end mutable-sek-push-back!
  (more-chk-s 'e1-s-intact5 s lst
  ) ; end more-chk-s
  (define gs (sequence->sek g
             ) ; end sequence->sek
  ) ; end define
  (mutable-sek-push-back! g 'gb2
  ) ; end mutable-sek-push-back!
  (when (> n 0
        ) ; end >
    (mutable-sek-set! g 1 'g1
    ) ; end mutable-sek-set!
  ) ; end when
  (more-chk-s 'e1-gs gs (append (if (> n 0
                                    ) ; end >
                                    (cons 'g0 (cdr lst
                                              ) ; end cdr
                                    ) ; end cons
                                    '()
                                ) ; end if
                                '(gb
                                 ) ; end gb
                        ) ; end append
  ) ; end more-chk-s
) ; end for

;; E2. 单调认领: push / snapshot 交替, 每个快照都只看到自己的前缀
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
      [K 600
      ] ; end K
     ) ; end form
  (define snaps (for/list ([i K
                           ] ; end i
                          ) ; end form
                  (mutable-sek-push-back! e i
                  ) ; end mutable-sek-push-back!
                  (mutable-sek-snapshot e
                  ) ; end mutable-sek-snapshot
                ) ; end for/list
  ) ; end define
  (test #t 'claim-back-prefixes (for/and ([s snaps
                                          ] ; end s
                                          [i (in-naturals 1
                                             ) ; end in-naturals
                                          ] ; end i
                                         ) ; end form
                                  (and (= i (sek-length s
                                            ) ; end sek-length
                                       ) ; end =
                                       (equal? (sek->list s
                                               ) ; end sek->list
                                               (more-iota i
                                               ) ; end more-iota
                                       ) ; end equal?
                                  ) ; end and
                                ) ; end for/and
  ) ; end test
  (sek-check (last snaps
             ) ; end last
             'claim-back
  ) ; end sek-check
  (mutable-sek-check e 'claim-back-e
  ) ; end mutable-sek-check
) ; end let
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
      [K 600
      ] ; end K
     ) ; end form
  (define snaps (for/list ([i K
                           ] ; end i
                          ) ; end form
                  (mutable-sek-push-front! e i
                  ) ; end mutable-sek-push-front!
                  (mutable-sek-snapshot e
                  ) ; end mutable-sek-snapshot
                ) ; end for/list
  ) ; end define
  (test #t 'claim-front-prefixes (for/and ([s snaps
                                           ] ; end s
                                           [i (in-naturals 1
                                              ) ; end in-naturals
                                           ] ; end i
                                          ) ; end form
                                   (and (= i (sek-length s
                                             ) ; end sek-length
                                        ) ; end =
                                        (equal? (sek->list s
                                                ) ; end sek->list
                                                (reverse (more-iota i
                                                         ) ; end more-iota
                                                ) ; end reverse
                                        ) ; end equal?
                                   ) ; end and
                                 ) ; end for/and
  ) ; end test
  (sek-check (last snaps
             ) ; end last
             'claim-front
  ) ; end sek-check
  (mutable-sek-check e 'claim-front-e
  ) ; end mutable-sek-check
) ; end let
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
      [K 500
      ] ; end K
     ) ; end form
  ;; 两端交替 + 每步快照 + 每 7 步穿插 pop (pop 后再 push 必须复制而不是认领)
  (define-values (snaps model
                 ) ; end snaps
    (for/fold ([snaps '()
               ] ; end snaps
               [model '()
               ] ; end model
              ) ; end form
      ([i K
       ] ; end i
      ) ; end form
      (define model*
        (cond
          [(and (zero? (modulo i 7
                       ) ; end modulo
                ) ; end zero?
                (pair? model
                ) ; end pair?
           ) ; end and
           (define x (mutable-sek-pop-back! e
                     ) ; end mutable-sek-pop-back!
           ) ; end define
           (test (last model
                 ) ; end last
             'alt-pop x
           ) ; end test
           (mutable-sek-push-back! e (list 'r i
                                     ) ; end list
           ) ; end mutable-sek-push-back!
           (append (drop-right model 1
                   ) ; end drop-right
                   (list (list 'r i
                         ) ; end list
                   ) ; end list
           ) ; end append
          ] ; end clause
          [(even? i
           ) ; end even?
           (mutable-sek-push-back! e i
           ) ; end mutable-sek-push-back!
           (append model (list i
                         ) ; end list
           ) ; end append
          ] ; end clause
          [else (mutable-sek-push-front! e i
                ) ; end mutable-sek-push-front!
            (cons i model
            ) ; end cons
          ] ; end else
        ) ; end cond
      ) ; end define
      (values (cons (cons (mutable-sek-snapshot e
                          ) ; end mutable-sek-snapshot
                          model*
                    ) ; end cons
                    snaps
              ) ; end cons
              model*
      ) ; end values
    ) ; end for/fold
  ) ; end define-values
  (test #t 'alt-snapshots (for/and ([p snaps
                                    ] ; end p
                                   ) ; end form
                            (equal? (sek->list (car p
                                               ) ; end car
                                    ) ; end sek->list
                                    (cdr p
                                    ) ; end cdr
                            ) ; end equal?
                          ) ; end for/and
  ) ; end test
  (test #t 'alt-final (equal? (mutable-sek->list e
                              ) ; end mutable-sek->list
                              model
                      ) ; end equal?
  ) ; end test
  (mutable-sek-check e 'alt-e
  ) ; end mutable-sek-check
  (sek-check (car (car snaps
                  ) ; end car
             ) ; end car
             'alt-snap
  ) ; end sek-check
) ; end let

;; E3. split! 在块边界: 独占 (无快照) 与共享 (先快照) 两种, 分完两边各自写
(for ([n (in-list (list 5 100 1000 5000 70000
                  ) ; end list
         ) ; end in-list
      ] ; end n
     ) ; end form
  (define lst (more-iota n
              ) ; end more-iota
  ) ; end define
  (for ([i (in-list (more-bidx n
                    ) ; end more-bidx
           ) ; end in-list
        ] ; end i
       ) ; end form
    (for ([shared? '(#f #t
                    ) ; end f
          ] ; end shared?
         ) ; end form
      (define e (list->mutable-sek lst
                ) ; end list->mutable-sek
      ) ; end define
      (define snap0 (and shared? (mutable-sek-snapshot e
                                 ) ; end mutable-sek-snapshot
                    ) ; end and
      ) ; end define
      (define e2 (mutable-sek-split! e i
                 ) ; end mutable-sek-split!
      ) ; end define
      (define l1 (take lst i
                 ) ; end take
      ) ; end define
      (define l2 (drop lst i
                 ) ; end drop
      ) ; end define
      (mutable-sek-check e 'split!-l
      ) ; end mutable-sek-check
      (mutable-sek-check e2 'split!-r
      ) ; end mutable-sek-check
      (test (list i (- n i
                    ) ; end -
            ) ; end list
        'split!-len (list (mutable-sek-length e
                          ) ; end mutable-sek-length
                          (mutable-sek-length e2
                          ) ; end mutable-sek-length
                    ) ; end list
      ) ; end test
      ;; 两边都写: 边界下标 set!, 两端 push
      (define i1 (filter (lambda (j
                                 ) ; end j
                           (< j i
                           ) ; end <
                         ) ; end lambda
                         (more-bidx i
                         ) ; end more-bidx
                 ) ; end filter
      ) ; end define
      (define i2 (filter (lambda (j
                                 ) ; end j
                           (< j (- n i
                                ) ; end -
                           ) ; end <
                         ) ; end lambda
                         (more-bidx (- n i
                                    ) ; end -
                         ) ; end more-bidx
                 ) ; end filter
      ) ; end define
      (for ([j i1
            ] ; end j
           ) ; end form
        (mutable-sek-set! e j (list 'L j
                              ) ; end list
        ) ; end mutable-sek-set!
      ) ; end for
      (for ([j i2
            ] ; end j
           ) ; end form
        (mutable-sek-set! e2 j (list 'R j
                               ) ; end list
        ) ; end mutable-sek-set!
      ) ; end for
      (mutable-sek-push-back! e 'Lb
      ) ; end mutable-sek-push-back!
      (mutable-sek-push-front! e2 'Rf
      ) ; end mutable-sek-push-front!
      (mutable-sek-push-front! e 'Lf
      ) ; end mutable-sek-push-front!
      (mutable-sek-push-back! e2 'Rb
      ) ; end mutable-sek-push-back!
      (define l1* (append '(Lf
                           ) ; end Lf
                          (for/list ([x l1
                                     ] ; end x
                                     [j (in-naturals
                                        ) ; end in-naturals
                                     ] ; end j
                                    ) ; end form
                            (if (memv j i1
                                ) ; end memv
                                (list 'L j
                                ) ; end list
                                x
                            ) ; end if
                          ) ; end for/list
                          '(Lb
                           ) ; end Lb
                  ) ; end append
      ) ; end define
      (define l2* (append '(Rf
                           ) ; end Rf
                          (for/list ([x l2
                                     ] ; end x
                                     [j (in-naturals
                                        ) ; end in-naturals
                                     ] ; end j
                                    ) ; end form
                            (if (memv j i2
                                ) ; end memv
                                (list 'R j
                                ) ; end list
                                x
                            ) ; end if
                          ) ; end for/list
                          '(Rb
                           ) ; end Rb
                  ) ; end append
      ) ; end define
      (more-chk-m 'split!-l-after e l1*
      ) ; end more-chk-m
      (more-chk-m 'split!-r-after e2 l2*
      ) ; end more-chk-m
      (when shared? (more-chk-s 'split!-snap0-intact snap0 lst
                    ) ; end more-chk-s
      ) ; end when
      ;; 分完再接回
      (mutable-sek-append! e e2
      ) ; end mutable-sek-append!
      (more-chk-m 'split!-rejoin e (append l1* l2*
                                   ) ; end append
      ) ; end more-chk-m
      (test #t mutable-sek-empty? e2
      ) ; end test
      (when shared? (test #t 'split!-snap0-intact2 (equal? (sek->list snap0
                                                           ) ; end sek->list
                                                           lst
                                                   ) ; end equal?
                    ) ; end test
      ) ; end when
    ) ; end for
  ) ; end for
) ; end for

;; E4. append! 融合扫描: dst 的 back 裸端 (a 个) + src (b 个), a + b ≤ 128 时融合为一块;
;; dst 在 middle 有块 (base = 256 / 2176), src 用三种来源
(for* ([base '(256 2176
              ) ; end 256
       ] ; end base
       [a '(0 1 2 50 63 64 65 100 127 128
           ) ; end 0
       ] ; end a
       [b '(0 1 10 28 63 64 65 100 127 128 129 200
           ) ; end 0
       ] ; end b
       [kind '(push-back push-front shared split
              ) ; end push-back
       ] ; end kind
      ) ; end form
  (define n1 (+ base a
             ) ; end +
  ) ; end define
  (define l1 (more-iota n1
             ) ; end more-iota
  ) ; end define
  (define l2 (more-iota b 10000
             ) ; end more-iota
  ) ; end define
  (define dst (more-push-back-build n1
              ) ; end more-push-back-build
  ) ; end define
  (define src
    (case kind
      [(push-back
       ) ; end push-back
       (more-push-back-build b (lambda (i
                                       ) ; end i
                                 (+ i 10000
                                 ) ; end +
                               ) ; end lambda
       ) ; end more-push-back-build
      ] ; end clause
      [(push-front
       ) ; end push-front
       (more-push-front-build b (lambda (i
                                        ) ; end i
                                  (+ i 10000
                                  ) ; end +
                                ) ; end lambda
       ) ; end more-push-front-build
      ] ; end clause
      [(shared
       ) ; end shared
       (sek->mutable-sek (list->sek l2
                         ) ; end list->sek
       ) ; end sek->mutable-sek
      ] ; end clause
      [(split
       ) ; end split
       (let ([big (more-push-back-build (+ 300 b
                                        ) ; end +
                                        (lambda (i
                                                ) ; end i
                                          (+ i 9700
                                          ) ; end +
                                        ) ; end lambda
                  ) ; end more-push-back-build
             ] ; end big
            ) ; end form
         (mutable-sek-split! big 300
         ) ; end mutable-sek-split!
       ) ; end let
      ] ; end clause
    ) ; end case
  ) ; end define
  (define src-snap (and (eq? kind 'shared
                        ) ; end eq?
                        (mutable-sek-snapshot src
                        ) ; end mutable-sek-snapshot
                   ) ; end and
  ) ; end define
  (mutable-sek-append! dst src
  ) ; end mutable-sek-append!
  (define who (string->symbol (format "append!-~a-~a-~a-~a" base a b kind
                              ) ; end format
              ) ; end string->symbol
  ) ; end define
  (mutable-sek-check dst who
  ) ; end mutable-sek-check
  (mutable-sek-check src who
  ) ; end mutable-sek-check
  (test (+ n1 b
        ) ; end +
    who (mutable-sek-length dst
        ) ; end mutable-sek-length
  ) ; end test
  (test #t who (equal? (mutable-sek->list dst
                       ) ; end mutable-sek->list
                       (append l1 l2
                       ) ; end append
               ) ; end equal?
  ) ; end test
  (test #t who (mutable-sek-empty? src
               ) ; end mutable-sek-empty?
  ) ; end test
  ;; 快照后再写 dst 的 src 区域与融合块
  (define snap (mutable-sek-snapshot dst
               ) ; end mutable-sek-snapshot
  ) ; end define
  (sek-check snap who
  ) ; end sek-check
  (define n (+ n1 b
            ) ; end +
  ) ; end define
  (define idxs (filter (lambda (i
                               ) ; end i
                         (< i n
                         ) ; end <
                       ) ; end lambda
                       (append (more-bidx n
                               ) ; end more-bidx
                               (list (max 0 (- n1 1
                                            ) ; end -
                                     ) ; end max
                                     n1 (+ n1 1
                                        ) ; end +
                                     (- n1 64
                                     ) ; end -
                                     (+ n1 b -1
                                     ) ; end +
                               ) ; end list
                       ) ; end append
               ) ; end filter
  ) ; end define
  (define idxs* (remove-duplicates (filter (lambda (i
                                                   ) ; end i
                                             (and (<= 0 i
                                                  ) ; end <=
                                                  (< i n
                                                  ) ; end <
                                             ) ; end and
                                           ) ; end lambda
                                           idxs
                                   ) ; end filter
                ) ; end remove-duplicates
  ) ; end define
  (for ([i idxs*
        ] ; end i
       ) ; end form
    (mutable-sek-set! dst i (list 'd i
                            ) ; end list
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-push-back! dst 'db
  ) ; end mutable-sek-push-back!
      (mutable-sek-push-front! dst 'df
      ) ; end mutable-sek-push-front!
  (mutable-sek-push-back! src 'sb
  ) ; end mutable-sek-push-back!
  (test #t who (equal? (mutable-sek->list dst
                       ) ; end mutable-sek->list
                       (append '(df
                                ) ; end df
                               (for/list ([x (append l1 l2
                                             ) ; end append
                                          ] ; end x
                                          [i (in-naturals
                                             ) ; end in-naturals
                                          ] ; end i
                                         ) ; end form
                                 (if (memv i idxs*
                                     ) ; end memv
                                     (list 'd i
                                     ) ; end list
                                     x
                                 ) ; end if
                               ) ; end for/list
                               '(db
                                ) ; end db
                       ) ; end append
               ) ; end equal?
  ) ; end test
  (test '(sb
         ) ; end sb
    who (mutable-sek->list src
        ) ; end mutable-sek->list
  ) ; end test
  (test #t who (equal? (sek->list snap
                       ) ; end sek->list
                       (append l1 l2
                       ) ; end append
               ) ; end equal?
  ) ; end test
  (when src-snap (test #t who (equal? (sek->list src-snap
                                      ) ; end sek->list
                                      l2
                              ) ; end equal?
                 ) ; end test
  ) ; end when
  (mutable-sek-check dst who
  ) ; end mutable-sek-check
  (mutable-sek-check src who
  ) ; end mutable-sek-check
) ; end for*

;; E4b. 镜像: 小 dst (a 个) + 大 src (front 裸端 b 个, 由 push-front 构成)
(for* ([a '(0 1 50 100 127 128
           ) ; end 0
       ] ; end a
       [b '(0 1 28 64 100 128 129
           ) ; end 0
       ] ; end b
      ) ; end form
  (define dst (more-push-back-build a
              ) ; end more-push-back-build
  ) ; end define
  (define src (more-push-front-build (+ 256 b
                                     ) ; end +
                                     (lambda (i
                                             ) ; end i
                                       (+ i 1000
                                       ) ; end +
                                     ) ; end lambda
              ) ; end more-push-front-build
  ) ; end define
  (define l (append (more-iota a
                    ) ; end more-iota
                    (more-iota (+ 256 b
                               ) ; end +
                               1000
                    ) ; end more-iota
            ) ; end append
  ) ; end define
  (mutable-sek-append! dst src
  ) ; end mutable-sek-append!
  (define who (string->symbol (format "append!-mirror-~a-~a" a b
                              ) ; end format
              ) ; end string->symbol
  ) ; end define
  (mutable-sek-check dst who
  ) ; end mutable-sek-check
  (test #t who (equal? (mutable-sek->list dst
                       ) ; end mutable-sek->list
                       l
               ) ; end equal?
  ) ; end test
  (test #t who (mutable-sek-empty? src
               ) ; end mutable-sek-empty?
  ) ; end test
  (for ([i (filter (lambda (i
                           ) ; end i
                     (< i (length l
                          ) ; end length
                     ) ; end <
                   ) ; end lambda
                   (more-bidx (length l
                              ) ; end length
                   ) ; end more-bidx
           ) ; end filter
        ] ; end i
       ) ; end form
    (mutable-sek-set! dst i 'd
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-check dst who
  ) ; end mutable-sek-check
  (sek-check (mutable-sek-snapshot dst
             ) ; end mutable-sek-snapshot
             who
  ) ; end sek-check
) ; end for*

;; E4c. 深树 append! (dst 70000 + a, src b)
(for* ([a '(1 60 127
           ) ; end 1
       ] ; end a
       [b '(1 60 127 129
           ) ; end 1
       ] ; end b
      ) ; end form
  (define dst (list->mutable-sek (more-iota 70000
                                 ) ; end more-iota
              ) ; end list->mutable-sek
  ) ; end define
  (for ([i a
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! dst (+ 70000 i
                                ) ; end +
    ) ; end mutable-sek-push-back!
  ) ; end for
  (define src (more-push-back-build b (lambda (i
                                              ) ; end i
                                        (+ i 90000
                                        ) ; end +
                                      ) ; end lambda
              ) ; end more-push-back-build
  ) ; end define
  (mutable-sek-append! dst src
  ) ; end mutable-sek-append!
  (define l (append (more-iota (+ 70000 a
                               ) ; end +
                    ) ; end more-iota
                    (more-iota b 90000
                    ) ; end more-iota
            ) ; end append
  ) ; end define
  (define who (string->symbol (format "append!-deep-~a-~a" a b
                              ) ; end format
              ) ; end string->symbol
  ) ; end define
  (more-chk-m who dst l
  ) ; end more-chk-m
  (test #t who (mutable-sek-empty? src
               ) ; end mutable-sek-empty?
  ) ; end test
  (define snap (mutable-sek-snapshot dst
               ) ; end mutable-sek-snapshot
  ) ; end define
  (sek-check snap who
  ) ; end sek-check
  (for ([i (filter (lambda (i
                           ) ; end i
                     (< i (length l
                          ) ; end length
                     ) ; end <
                   ) ; end lambda
                   (more-bidx (length l
                              ) ; end length
                   ) ; end more-bidx
           ) ; end filter
        ] ; end i
       ) ; end form
    (mutable-sek-set! dst i 'd
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-check dst who
  ) ; end mutable-sek-check
  (test #t who (equal? (sek->list snap
                       ) ; end sek->list
                       l
               ) ; end equal?
  ) ; end test
) ; end for*

;; E5. append! 之后: src 的旧快照 / dst 的旧快照 / src 的 copy 都不受 dst 后续写影响
(let* ([l1 (more-iota 3000
           ) ; end more-iota
       ] ; end l1
       [l2 (more-iota 3000 5000
           ) ; end more-iota
       ] ; end l2
       [dst (list->mutable-sek l1
            ) ; end list->mutable-sek
       ] ; end dst
       [src (list->mutable-sek l2
            ) ; end list->mutable-sek
       ] ; end src
       [snap-dst (mutable-sek-snapshot dst
                 ) ; end mutable-sek-snapshot
       ] ; end snap-dst
       [snap-src (mutable-sek-snapshot src
                 ) ; end mutable-sek-snapshot
       ] ; end snap-src
       [c-src (mutable-sek-copy src
              ) ; end mutable-sek-copy
       ] ; end c-src
      ) ; end form
  (mutable-sek-append! dst src
  ) ; end mutable-sek-append!
  (more-chk-m 'e5-dst dst (append l1 l2
                          ) ; end append
  ) ; end more-chk-m
  (for ([i (in-range 0 6000 97
           ) ; end in-range
        ] ; end i
       ) ; end form
    (mutable-sek-set! dst i 'd
    ) ; end mutable-sek-set!
  ) ; end for
  (for ([i 200
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! dst 'x
    ) ; end mutable-sek-push-back!
    (mutable-sek-push-front! dst 'y
    ) ; end mutable-sek-push-front!
  ) ; end for
  (more-chk-s 'e5-snap-dst snap-dst l1
  ) ; end more-chk-s
  (more-chk-s 'e5-snap-src snap-src l2
  ) ; end more-chk-s
  (more-chk-m 'e5-copy-src c-src l2
  ) ; end more-chk-m
  (mutable-sek-check dst 'e5-dst2
  ) ; end mutable-sek-check
  ;; src 清空后独立: push / set! 不影响 dst
  (for ([i 300
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! src i
    ) ; end mutable-sek-push-back!
  ) ; end for
  (mutable-sek-set! src 0 'z
  ) ; end mutable-sek-set!
  (test 300 mutable-sek-length src
  ) ; end test
  (test (+ 6000 400
        ) ; end +
    mutable-sek-length dst
  ) ; end test
  (test 'd mutable-sek-ref dst 200
  ) ; end test
  (mutable-sek-check src 'e5-src
  ) ; end mutable-sek-check
  ;; 自我 append 在深尺寸: 把自身副本接到末尾 (翻倍)
  (define before (mutable-sek->list dst
                 ) ; end mutable-sek->list
  ) ; end define
  (mutable-sek-append! dst dst
  ) ; end mutable-sek-append!
  (test #t 'e5-self-append (equal? (mutable-sek->list dst
                                   ) ; end mutable-sek->list
                                   (append before before
                                   ) ; end append
                           ) ; end equal?
  ) ; end test
  (mutable-sek-check dst 'e5-self
  ) ; end mutable-sek-check
) ; end let*

;; E6. clear!: 快照之后 clear! 不影响快照; clear! 之后复用并校验
(let* ([lst (more-iota 3000
            ) ; end more-iota
       ] ; end lst
       [e (list->mutable-sek lst
          ) ; end list->mutable-sek
       ] ; end e
       [snap (mutable-sek-snapshot e
             ) ; end mutable-sek-snapshot
       ] ; end snap
      ) ; end form
  (mutable-sek-clear! e
  ) ; end mutable-sek-clear!
  (mutable-sek-check e 'clear!
  ) ; end mutable-sek-check
  (test #t mutable-sek-empty? e
  ) ; end test
  (test #t 'clear!-snapshot-empty (sek-empty? (mutable-sek-snapshot e
                                              ) ; end mutable-sek-snapshot
                                  ) ; end sek-empty?
  ) ; end test
  (test #t 'clear!-snapshot-eq (eq? empty-sek (mutable-sek-snapshot e
                                              ) ; end mutable-sek-snapshot
                               ) ; end eq?
  ) ; end test
  (for ([i 500
        ] ; end i
       ) ; end form
    (mutable-sek-push-front! e i
    ) ; end mutable-sek-push-front!
  ) ; end for
  (more-chk-m 'clear!-reuse e (reverse (more-iota 500
                                       ) ; end more-iota
                              ) ; end reverse
  ) ; end more-chk-m
  (more-chk-s 'clear!-snap-intact snap lst
  ) ; end more-chk-s
  (define e2 (sek->mutable-sek snap
             ) ; end sek->mutable-sek
  ) ; end define
  (mutable-sek-clear! e2
  ) ; end mutable-sek-clear!
  (mutable-sek-push-back! e2 'a
  ) ; end mutable-sek-push-back!
  (test '(a
         ) ; end a
    mutable-sek->list e2
  ) ; end test
  (more-chk-s 'clear!-snap-intact2 snap lst
  ) ; end more-chk-s
) ; end let*

;; E7. mutable-sek-copy 深尺寸: 两边各写
(let* ([lst (more-iota 70000
            ) ; end more-iota
       ] ; end lst
       [e (list->mutable-sek lst
          ) ; end list->mutable-sek
       ] ; end e
       [c (mutable-sek-copy e
          ) ; end mutable-sek-copy
       ] ; end c
      ) ; end form
  (define ie (filter even? (more-bidx 70000
                           ) ; end more-bidx
             ) ; end filter
  ) ; end define
  (define ic (filter odd? (more-bidx 70000
                          ) ; end more-bidx
             ) ; end filter
  ) ; end define
  (for ([i ie
        ] ; end i
        #:when (< i 70000
               ) ; end <
       ) ; end form
    (mutable-sek-set! e i 'e
    ) ; end mutable-sek-set!
  ) ; end for
  (for ([i ic
        ] ; end i
        #:when (< i 70000
               ) ; end <
       ) ; end form
    (mutable-sek-set! c i 'c
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-push-front! e 'ef
  ) ; end mutable-sek-push-front!
  (mutable-sek-push-back! c 'cb
  ) ; end mutable-sek-push-back!
  (more-chk-m 'copy-e e (cons 'ef (for/list ([x lst
                                             ] ; end x
                                             [i (in-naturals
                                                ) ; end in-naturals
                                             ] ; end i
                                            ) ; end form
                                    (if (and (memv i ie
                                             ) ; end memv
                                        ) ; end and
                                        'e x
                                    ) ; end if
                                  ) ; end for/list
                        ) ; end cons
  ) ; end more-chk-m
  (more-chk-m 'copy-c c (append (for/list ([x lst
                                           ] ; end x
                                           [i (in-naturals
                                              ) ; end in-naturals
                                           ] ; end i
                                          ) ; end form
                                  (if (memv i ic
                                      ) ; end memv
                                      'c x
                                  ) ; end if
                                ) ; end for/list
                                '(cb
                                 ) ; end cb
                        ) ; end append
  ) ; end more-chk-m
) ; end let*

;; ---------------------------------------------------------------------------
;; F. pop 清槽 (文档: popped slot is cleared) — 独占端

(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
      [wb #f
      ] ; end wb
     ) ; end form
  (let ([o (make-string 10 #\a
           ) ; end make-string
        ] ; end o
       ) ; end form
    (set! wb (make-weak-box o
             ) ; end make-weak-box
    ) ; end set!
    (mutable-sek-push-back! e o
    ) ; end mutable-sek-push-back!
    (void (mutable-sek-pop-back! e
          ) ; end mutable-sek-pop-back!
    ) ; end void
  ) ; end let
  (collect-garbage
  ) ; end collect-garbage
  (collect-garbage
  ) ; end collect-garbage
  (test #f 'popped-slot-cleared-back (weak-box-value wb
                                     ) ; end weak-box-value
  ) ; end test
  (test 0 mutable-sek-length e
  ) ; end test
) ; end let
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
      [wb #f
      ] ; end wb
     ) ; end form
  (let ([o (make-string 10 #\a
           ) ; end make-string
        ] ; end o
       ) ; end form
    (set! wb (make-weak-box o
             ) ; end make-weak-box
    ) ; end set!
    (mutable-sek-push-front! e o
    ) ; end mutable-sek-push-front!
    (mutable-sek-push-front! e 'keep
    ) ; end mutable-sek-push-front!
    (void (mutable-sek-pop-back! e
          ) ; end mutable-sek-pop-back!
    ) ; end void
  ) ; end let
  (collect-garbage
  ) ; end collect-garbage
  (collect-garbage
  ) ; end collect-garbage
  (test #f 'popped-slot-cleared-front-data (weak-box-value wb
                                           ) ; end weak-box-value
  ) ; end test
  (test 1 mutable-sek-length e
  ) ; end test
) ; end let

;; ---------------------------------------------------------------------------
;; G. 1e6 构建与遍历

(let* ([n 1000000
       ] ; end n
       [s (for/sek ([i n
                    ] ; end i
                   ) ; end form
            i
          ) ; end for/sek
       ] ; end s
      ) ; end form
  (test n sek-length s
  ) ; end test
  (test (/ (* n (sub1 n
                ) ; end sub1
           ) ; end *
           2
        ) ; end /
    'sum-in-sek (for/sum ([x (in-sek s
                             ) ; end in-sek
                          ] ; end x
                         ) ; end form
                  x
                ) ; end for/sum
  ) ; end test
  (test (/ (* n (sub1 n
                ) ; end sub1
           ) ; end *
           2
        ) ; end /
    'sum-fold (sek-fold s + 0
              ) ; end sek-fold
  ) ; end test
  (test #t 'ref-1e6 (for/and ([i (in-range 0 n 9973
                                 ) ; end in-range
                              ] ; end i
                             ) ; end form
                      (eqv? i (sek-ref s i
                              ) ; end sek-ref
                      ) ; end eqv?
                    ) ; end for/and
  ) ; end test
  (test (sub1 n
        ) ; end sub1
    sek-last s
  ) ; end test
  (sek-check s 'sek-1e6
  ) ; end sek-check
  (define-values (a b
                 ) ; end a
    (sek-split s 500000
    ) ; end sek-split
  ) ; end define-values
  (sek-check a 'split-1e6
  ) ; end sek-check
  (sek-check b 'split-1e6
  ) ; end sek-check
  (test #t 'split-1e6-equal (equal? (sek-append b a
                                    ) ; end sek-append
                                    (sek-append (sek-drop s 500000
                                                ) ; end sek-drop
                                                (sek-take s 500000
                                                ) ; end sek-take
                                    ) ; end sek-append
                            ) ; end equal?
  ) ; end test
  (test #t 'equal-1e6 (equal? s (vector->sek (build-vector n values
                                             ) ; end build-vector
                                ) ; end vector->sek
                      ) ; end equal?
  ) ; end test
) ; end let*
(let ([e (mutable-sek
         ) ; end mutable-sek
      ] ; end e
      [n 1000000
      ] ; end n
     ) ; end form
  (for ([i n
        ] ; end i
       ) ; end form
    (mutable-sek-push-back! e i
    ) ; end mutable-sek-push-back!
  ) ; end for
  (test n mutable-sek-length e
  ) ; end test
  (mutable-sek-check e 'msek-1e6
  ) ; end mutable-sek-check
  (define snap (mutable-sek-snapshot e
               ) ; end mutable-sek-snapshot
  ) ; end define
  (test (/ (* n (sub1 n
                ) ; end sub1
           ) ; end *
           2
        ) ; end /
    'sum-in-mutable-sek (for/sum ([x (in-mutable-sek e
                                     ) ; end in-mutable-sek
                                  ] ; end x
                                 ) ; end form
                          x
                        ) ; end for/sum
  ) ; end test
  (test #t 'pop-front-1e6 (for/and ([i n
                                    ] ; end i
                                   ) ; end form
                            (eqv? i (mutable-sek-pop-front! e
                                    ) ; end mutable-sek-pop-front!
                            ) ; end eqv?
                          ) ; end for/and
  ) ; end test
  (test #t mutable-sek-empty? e
  ) ; end test
  (mutable-sek-check e 'msek-1e6-empty
  ) ; end mutable-sek-check
  (test n sek-length snap
  ) ; end test
  (test 999999 sek-last snap
  ) ; end test
) ; end let


;; ---------------------------------------------------------------------------
;; H. 错误: 上面未覆盖的契约 (消息措辞以 treelist 为准)

;; 第一个参数类型错: 以 op 自己的名字报 "expected: <expected>"
(define-syntax-rule (more-bad-arg (op arg ...
                                  ) ; end op
                                  expected
                    ) ; end more-bad-arg
  (err/rt-test (op arg ...
               ) ; end op
    exn:fail:contract?
               (regexp (string-append "^" (regexp-quote (symbol->string 'op
                                                        ) ; end symbol->string
                                          ) ; end regexp-quote
                                      ": contract violation\n  expected: " (regexp-quote expected
                                                                           ) ; end regexp-quote
                                      "\n  given: "
                       ) ; end string-append
               ) ; end regexp
  ) ; end err/rt-test
) ; end define-syntax-rule

(more-bad-arg (sek-reverse 1
              ) ; end sek-reverse
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-member? 1 1
              ) ; end sek-member?
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-index-of 1 1
              ) ; end sek-index-of
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-length 1
              ) ; end sek-length
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-empty? 1
              ) ; end sek-empty?
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-first 1
              ) ; end sek-first
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-last 1
              ) ; end sek-last
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-rest 1
              ) ; end sek-rest
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-push-front 1 1
              ) ; end sek-push-front
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-push-back 1 1
              ) ; end sek-push-back
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-pop-front 1
              ) ; end sek-pop-front
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-pop-back 1
              ) ; end sek-pop-back
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-split 1 0
              ) ; end sek-split
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-set 1 0 0
              ) ; end sek-set
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-insert 1 0 0
              ) ; end sek-insert
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-delete 1 0
              ) ; end sek-delete
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek->list 1
              ) ; end sek->list
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek->vector 1
              ) ; end sek->vector
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-append 1
              ) ; end sek-append
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-append (sek 1
                          ) ; end sek
                          (sek 2
                          ) ; end sek
                          3
              ) ; end sek-append
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-map 1 values
              ) ; end sek-map
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-filter 1 values
              ) ; end sek-filter
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-for-each 1 values
              ) ; end sek-for-each
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek-fold 1 + 0
              ) ; end sek-fold
              "sek?"
) ; end more-bad-arg
(more-bad-arg (sek->mutable-sek 1
              ) ; end sek->mutable-sek
              "sek?"
) ; end more-bad-arg
(more-bad-arg (in-sek 1
              ) ; end in-sek
              "sek?"
) ; end more-bad-arg
(err/rt-test (for/list ([x (in-sek 1
                           ) ; end in-sek
                        ] ; end x
                       ) ; end form
               x
             ) ; end for/list
  exn:fail:contract? #rx"^in-sek: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(more-bad-arg (mutable-sek-ref 1 0
              ) ; end mutable-sek-ref
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-set! 1 0 0
              ) ; end mutable-sek-set!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-split! 1 0
              ) ; end mutable-sek-split!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-append! 1 1
              ) ; end mutable-sek-append!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-append! (sek 1
                                   ) ; end sek
                                   (mutable-sek 1
                                   ) ; end mutable-sek
              ) ; end mutable-sek-append!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-for-each 1 values
              ) ; end mutable-sek-for-each
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-fold 1 + 0
              ) ; end mutable-sek-fold
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-copy (sek 1
                                ) ; end sek
              ) ; end mutable-sek-copy
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-clear! 1
              ) ; end mutable-sek-clear!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-length 1
              ) ; end mutable-sek-length
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-empty? 1
              ) ; end mutable-sek-empty?
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-push-back! 1 1
              ) ; end mutable-sek-push-back!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-push-front! 1 1
              ) ; end mutable-sek-push-front!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-pop-front! 1
              ) ; end mutable-sek-pop-front!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-pop-back! 1
              ) ; end mutable-sek-pop-back!
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-first 1
              ) ; end mutable-sek-first
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-last 1
              ) ; end mutable-sek-last
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek->list 1
              ) ; end mutable-sek->list
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek->vector 1
              ) ; end mutable-sek->vector
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (mutable-sek-snapshot 1
              ) ; end mutable-sek-snapshot
              "mutable-sek?"
) ; end more-bad-arg
(more-bad-arg (in-mutable-sek 1
              ) ; end in-mutable-sek
              "mutable-sek?"
) ; end more-bad-arg
(err/rt-test (for/list ([x (in-mutable-sek (sek 1
                                           ) ; end sek
                           ) ; end in-mutable-sek
                        ] ; end x
                       ) ; end form
               x
             ) ; end for/list
  exn:fail:contract? #rx"^in-mutable-sek: contract violation\n  expected: mutable-sek[?]\n  given: [(]sek 1[)]"
) ; end err/rt-test
(more-bad-arg (list->sek '(1 . 2
                          ) ; end 1
              ) ; end list->sek
              "list?"
) ; end more-bad-arg
(more-bad-arg (list->mutable-sek 1
              ) ; end list->mutable-sek
              "list?"
) ; end more-bad-arg
(more-bad-arg (vector->mutable-sek 1
              ) ; end vector->mutable-sek
              "vector?"
) ; end more-bad-arg
(more-bad-arg (sequence->sek 'a
              ) ; end sequence->sek
              "sequence?"
) ; end more-bad-arg
(more-bad-arg (sequence->mutable-sek 'a
              ) ; end sequence->mutable-sek
              "sequence?"
) ; end more-bad-arg

;; 下标参数
(err/rt-test (sek-take (sek 1 2
                       ) ; end sek
                       3
             ) ; end sek-take
  exn:fail:contract? #rx"^sek-take: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-take (sek 1 2
                       ) ; end sek
                       -1
             ) ; end sek-take
  exn:fail:contract? #rx"^sek-take: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-take (sek 1 2
                       ) ; end sek
                       1.0
             ) ; end sek-take
  exn:fail:contract? #rx"^sek-take: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (sek-drop (sek 1 2
                       ) ; end sek
                       3
             ) ; end sek-drop
  exn:fail:contract? #rx"^sek-drop: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-drop (sek 1 2
                       ) ; end sek
                       -1
             ) ; end sek-drop
  exn:fail:contract? #rx"^sek-drop: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-sublist (sek 1 2
                          ) ; end sek
                          0 3
             ) ; end sek-sublist
  exn:fail:contract? #rx"^sek-sublist: ending index is out of range\n  ending index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-sublist (sek 1 2
                          ) ; end sek
                          3 3
             ) ; end sek-sublist
  exn:fail:contract? #rx"^sek-sublist: starting index is out of range\n  starting index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-sublist (sek 1 2
                          ) ; end sek
                          -1 1
             ) ; end sek-sublist
  exn:fail:contract? #rx"^sek-sublist: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-sublist (sek 1 2
                          ) ; end sek
                          0 1.5
             ) ; end sek-sublist
  exn:fail:contract? #rx"^sek-sublist: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.5"
) ; end err/rt-test
(err/rt-test (sek-split (sek 1 2
                        ) ; end sek
                        -1
             ) ; end sek-split
  exn:fail:contract? #rx"^sek-split: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-split (sek 1 2
                        ) ; end sek
                        1.0
             ) ; end sek-split
  exn:fail:contract? #rx"^sek-split: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (sek-insert (sek 1 2
                         ) ; end sek
                         -1 0
             ) ; end sek-insert
  exn:fail:contract? #rx"^sek-insert: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-insert (sek 1 2
                         ) ; end sek
                         1.0 0
             ) ; end sek-insert
  exn:fail:contract? #rx"^sek-insert: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (sek-delete (sek 1 2
                         ) ; end sek
                         -1
             ) ; end sek-delete
  exn:fail:contract? #rx"^sek-delete: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-delete (sek
                         ) ; end sek
                         0
             ) ; end sek-delete
  exn:fail:contract? #rx"^sek-delete: index is out of range for empty sek\n  index: 0"
) ; end err/rt-test
(err/rt-test (sek-set (sek 1 2
                      ) ; end sek
                      -1 0
             ) ; end sek-set
  exn:fail:contract? #rx"^sek-set: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-set (sek
                      ) ; end sek
                      0 0
             ) ; end sek-set
  exn:fail:contract? #rx"^sek-set: index is out of range for empty sek\n  index: 0"
) ; end err/rt-test
(err/rt-test (sek-ref more-big more-N
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: index is out of range\n  index: 200000\n  valid range: \\[0, 199999\\]"
) ; end err/rt-test
(err/rt-test (sek-ref more-big (expt 2 70
                               ) ; end expt
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 199999\\]"
) ; end err/rt-test
(err/rt-test (make-mutable-sek 1.0
             ) ; end make-mutable-sek
  exn:fail:contract? #rx"^make-mutable-sek: contract violation\n  expected: (exact-nonnegative-integer|natural)[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1 2 3
                              ) ; end mutable-sek
                              -1
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1 2 3
                              ) ; end mutable-sek
                              1.0
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek
                              ) ; end mutable-sek
                              0
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range for empty mutable-sek\n  index: 0"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (list->mutable-sek (more-iota 1000
                                                 ) ; end more-iota
                              ) ; end list->mutable-sek
                              1000
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range\n  index: 1000\n  valid range: \\[0, 999\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (more-push-back-build 1000
                              ) ; end more-push-back-build
                              1000
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range\n  index: 1000\n  valid range: \\[0, 999\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (more-push-front-build 1000
                              ) ; end more-push-front-build
                              1000
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range\n  index: 1000\n  valid range: \\[0, 999\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (mutable-sek 1 2 3
                               ) ; end mutable-sek
                               -1 0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (mutable-sek
                               ) ; end mutable-sek
                               0 0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: index is out of range for empty mutable-sek\n  index: 0"
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (list->mutable-sek (more-iota 1000
                                                  ) ; end more-iota
                               ) ; end list->mutable-sek
                               1000 0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: index is out of range\n  index: 1000\n  valid range: \\[0, 999\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (more-push-back-build 1000
                               ) ; end more-push-back-build
                               1000 0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: index is out of range\n  index: 1000\n  valid range: \\[0, 999\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-split! (mutable-sek 1
                                 ) ; end mutable-sek
                                 -1
             ) ; end mutable-sek-split!
  exn:fail:contract? #rx"^mutable-sek-split!: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (mutable-sek-split! (mutable-sek 1
                                 ) ; end mutable-sek
                                 1.0
             ) ; end mutable-sek-split!
  exn:fail:contract? #rx"^mutable-sek-split!: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: 1.0"
) ; end err/rt-test
(err/rt-test (mutable-sek-split! (list->mutable-sek (more-iota 1000
                                                    ) ; end more-iota
                                 ) ; end list->mutable-sek
                                 1001
             ) ; end mutable-sek-split!
  exn:fail:contract? #rx"^mutable-sek-split!: index is out of range\n  index: 1001\n  valid range: \\[0, 1000\\]"
) ; end err/rt-test

;; 过程参数
(err/rt-test (sek-for-each (sek 1
                           ) ; end sek
                           2
             ) ; end sek-for-each
  exn:fail:contract? #rx"^sek-for-each: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (sek-for-each (sek 1
                           ) ; end sek
                           (lambda () 1
                           ) ; end lambda
             ) ; end sek-for-each
  exn:fail:contract? #rx"^sek-for-each: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]"
) ; end err/rt-test
(err/rt-test (sek-fold (sek 1
                       ) ; end sek
                       add1 0
             ) ; end sek-fold
  exn:fail:contract? #rx"^sek-fold: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]"
) ; end err/rt-test
(err/rt-test (sek-filter (sek 1
                         ) ; end sek
                         2
             ) ; end sek-filter
  exn:fail:contract? #rx"^sek-filter: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (sek-map (sek 1
                      ) ; end sek
                      (lambda (a b
                              ) ; end a
                        1
                      ) ; end lambda
             ) ; end sek-map
  exn:fail:contract? #rx"^sek-map: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]"
) ; end err/rt-test
(err/rt-test (mutable-sek-for-each (mutable-sek 1
                                   ) ; end mutable-sek
                                   2
             ) ; end mutable-sek-for-each
  exn:fail:contract? #rx"^mutable-sek-for-each: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (mutable-sek-fold (mutable-sek 1
                               ) ; end mutable-sek
                               add1 0
             ) ; end mutable-sek-fold
  exn:fail:contract? #rx"^mutable-sek-fold: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]"
) ; end err/rt-test
(err/rt-test (stream-rest (sek
                          ) ; end sek
             ) ; end stream-rest
  exn:fail:contract? #rx"^stream-rest: contract violation"
) ; end err/rt-test

;; 出错后原值完好
(let ([e (list->mutable-sek (more-iota 1000
                            ) ; end more-iota
         ) ; end list->mutable-sek
      ] ; end e
     ) ; end form
  (err/rt-test (mutable-sek-set! e 1000 'x
               ) ; end mutable-sek-set!
    exn:fail:contract? #rx"^mutable-sek-set!: index is out of range"
  ) ; end err/rt-test
  (err/rt-test (mutable-sek-split! e 1001
               ) ; end mutable-sek-split!
    exn:fail:contract? #rx"^mutable-sek-split!: index is out of range"
  ) ; end err/rt-test
  (more-chk-m 'intact-after-error e (more-iota 1000
                                    ) ; end more-iota
  ) ; end more-chk-m
) ; end let

;; ---------------------------------------------------------------------------
;; I. 第五轮评审定下的语义 (编号同评审清单 1–8)

;; 1. make-mutable-sek 默认填充 #f (同 make-mutable-treelist)
(test '(#f #f
       ) ; end f
  mutable-sek->list (make-mutable-sek 2
                    ) ; end make-mutable-sek
) ; end test
(test '() mutable-sek->list (make-mutable-sek 0
                            ) ; end make-mutable-sek
) ; end test
(test '(0 0
       ) ; end 0
  mutable-sek->list (make-mutable-sek 2 0
                    ) ; end make-mutable-sek
) ; end test
(test #t 'make-mutable-sek-default-300 (equal? (mutable-sek->list (make-mutable-sek 300
                                                                  ) ; end make-mutable-sek
                                               ) ; end mutable-sek->list
                                               (make-list 300 #f
                                               ) ; end make-list
                                       ) ; end equal?
) ; end test
(more-chk-m 'make-mutable-sek-default-3000 (make-mutable-sek 3000
                                           ) ; end make-mutable-sek
            (make-list 3000 #f
            ) ; end make-list
) ; end more-chk-m

;; 2. (mutable-sek-append! m m) 把 m 的副本接到自身末尾 (翻倍), 同 mutable-treelist-append!
(let ([m (mutable-sek 1 2 3
         ) ; end mutable-sek
      ] ; end m
     ) ; end form
  (mutable-sek-append! m m
  ) ; end mutable-sek-append!
  (more-chk-m 'self-append m '(1 2 3 1 2 3
                              ) ; end 1
  ) ; end more-chk-m
  (mutable-sek-append! m m
  ) ; end mutable-sek-append!
  (more-chk-m 'self-append-again m '(1 2 3 1 2 3 1 2 3 1 2 3
                                    ) ; end 1
  ) ; end more-chk-m
  (mutable-sek-set! m 0 'z
  ) ; end mutable-sek-set!
  (test '(z 2 3 1 2 3 1 2 3 1 2 3
         ) ; end z
    mutable-sek->list m
  ) ; end test
) ; end let
(let ([m (mutable-sek
         ) ; end mutable-sek
      ] ; end m
     ) ; end form
  (mutable-sek-append! m m
  ) ; end mutable-sek-append!
  (test #t mutable-sek-empty? m
  ) ; end test
  (mutable-sek-check m 'self-append-empty
  ) ; end mutable-sek-check
) ; end let
(let* ([lst (more-iota 3000
            ) ; end more-iota
       ] ; end lst
       [m (list->mutable-sek lst
          ) ; end list->mutable-sek
       ] ; end m
       [snap (mutable-sek-snapshot m
             ) ; end mutable-sek-snapshot
       ] ; end snap
      ) ; end form
  (mutable-sek-append! m m
  ) ; end mutable-sek-append!
  (more-chk-m 'self-append-deep m (append lst lst
                                  ) ; end append
  ) ; end more-chk-m
  (for ([i (in-list (more-bidx 6000
                    ) ; end more-bidx
           ) ; end in-list
        ] ; end i
        #:when (< i 6000
               ) ; end <
       ) ; end form
    (mutable-sek-set! m i 'd
    ) ; end mutable-sek-set!
  ) ; end for
  (mutable-sek-check m 'self-append-deep-set
  ) ; end mutable-sek-check
  (more-chk-s 'self-append-snap-intact snap lst
  ) ; end more-chk-s
) ; end let*
(let ([m (more-push-back-build 20000
         ) ; end more-push-back-build
      ] ; end m
     ) ; end form
  (mutable-sek-append! m m
  ) ; end mutable-sek-append!
  (more-chk-m 'self-append-20000 m (append (more-iota 20000
                                           ) ; end more-iota
                                           (more-iota 20000
                                           ) ; end more-iota
                                   ) ; end append
  ) ; end more-chk-m
) ; end let

;; 3. 越界: 两个后端都用 raise-range-error 的格式 (同 treelist); 空序列有专门措辞; bignum 下标也报越界
(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      3
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]\n  sek: [(]sek 1 2 3[)]$"
) ; end err/rt-test
(err/rt-test (sek-ref (sek
                      ) ; end sek
                      0
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: index is out of range for empty sek\n  index: 0$"
) ; end err/rt-test
(err/rt-test (sek-ref (sek 1
                      ) ; end sek
                      1
             ) ; end sek-ref
  exn:fail:contract? #rx"valid range: \\[0, 0\\]"
) ; end err/rt-test
(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      (expt 2 70
                      ) ; end expt
             ) ; end sek-ref
  exn:fail:contract? #rx"^sek-ref: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-set (sek 1 2 3
                      ) ; end sek
                      (expt 2 70
                      ) ; end expt
                      0
             ) ; end sek-set
  exn:fail:contract? #rx"^sek-set: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-split (sek 1 2
                        ) ; end sek
                        (expt 2 70
                        ) ; end expt
             ) ; end sek-split
  exn:fail:contract? #rx"^sek-split: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1 2 3
                              ) ; end mutable-sek
                              3
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]\n  mutable-sek: [(]mutable-sek 1 2 3[)]$"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1
                              ) ; end mutable-sek
                              1
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"valid range: \\[0, 0\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek
                              ) ; end mutable-sek
                              0
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range for empty mutable-sek\n  index: 0$"
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1 2 3
                              ) ; end mutable-sek
                              (expt 2 70
                              ) ; end expt
             ) ; end mutable-sek-ref
  exn:fail:contract? #rx"^mutable-sek-ref: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (mutable-sek 1 2 3
                               ) ; end mutable-sek
                               (expt 2 70
                               ) ; end expt
                               0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (mutable-sek
                               ) ; end mutable-sek
                               0 0
             ) ; end mutable-sek-set!
  exn:fail:contract? #rx"^mutable-sek-set!: index is out of range for empty mutable-sek\n  index: 0$"
) ; end err/rt-test
(err/rt-test (mutable-sek-split! (mutable-sek 1 2
                                 ) ; end mutable-sek
                                 (expt 2 70
                                 ) ; end expt
             ) ; end mutable-sek-split!
  exn:fail:contract? #rx"^mutable-sek-split!: index is out of range\n  index: 1180591620717411303424\n  valid range: \\[0, 2\\]"
) ; end err/rt-test

;; 4. sek-take / sek-drop / sek-sublist 对非 sek 参数以自己的名字报错
(err/rt-test (sek-take 1 0
             ) ; end sek-take
  exn:fail:contract? #rx"^sek-take: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (sek-drop 1 0
             ) ; end sek-drop
  exn:fail:contract? #rx"^sek-drop: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (sek-sublist 1 0 0
             ) ; end sek-sublist
  exn:fail:contract? #rx"^sek-sublist: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (sek-drop (mutable-sek 1
                       ) ; end mutable-sek
                       0
             ) ; end sek-drop
  exn:fail:contract? #rx"^sek-drop: contract violation\n  expected: sek[?]\n  given: [(]mutable-sek 1[)]"
) ; end err/rt-test
(err/rt-test (sek-take (mutable-sek 1
                       ) ; end mutable-sek
                       0
             ) ; end sek-take
  exn:fail:contract? #rx"^sek-take: contract violation\n  expected: sek[?]\n  given: [(]mutable-sek 1[)]"
) ; end err/rt-test

;; 5. sek-member? / sek-index-of 的 eql? 须是能接两个参数的过程
(err/rt-test (sek-member? (sek 1
                          ) ; end sek
                          1 2
             ) ; end sek-member?
  exn:fail:contract? #rx"^sek-member[?]: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (sek-member? (sek 1
                          ) ; end sek
                          1 (lambda (x
                                    ) ; end x
                              x
                            ) ; end lambda
             ) ; end sek-member?
  exn:fail:contract? #rx"^sek-member[?]: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]"
) ; end err/rt-test
(err/rt-test (sek-member? empty-sek 1 2
             ) ; end sek-member?
  exn:fail:contract? #rx"^sek-member[?]: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]"
) ; end err/rt-test
(err/rt-test (sek-index-of (sek 1
                           ) ; end sek
                           1 2
             ) ; end sek-index-of
  exn:fail:contract? #rx"^sek-index-of: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (sek-index-of (sek 1
                           ) ; end sek
                           1 (lambda (x
                                     ) ; end x
                               x
                             ) ; end lambda
             ) ; end sek-index-of
  exn:fail:contract? #rx"^sek-index-of: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]"
) ; end err/rt-test
(err/rt-test (sek-index-of empty-sek 1 2
             ) ; end sek-index-of
  exn:fail:contract? #rx"^sek-index-of: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]"
) ; end err/rt-test
(test #t sek-member? (sek 1 2 3
                     ) ; end sek
  2 (lambda (a b . rest
            ) ; end a
      (= a b
      ) ; end =
    ) ; end lambda
) ; end test
(test 1 sek-index-of (sek 1 2 3
                     ) ; end sek
  2 (case-lambda [(a b
                  ) ; end a
                  (= a b
                  ) ; end =
                 ] ; end clause
      [(a
       ) ; end a
       #f
      ] ; end clause
    ) ; end case-lambda
) ; end test

;; 6. sek-find / sek-sort / sek-take-right / sek-drop-right (签名同 treelist)
;; 引用都放在 lambda / err/rt-test 内: 名字未导出时只记失败, 不中断整份文件
(test 2 (lambda () (sek-find (sek 1 2 3
                             ) ; end sek
                             even?
                   ) ; end sek-find
        ) ; end lambda
) ; end test
(test #f (lambda () (sek-find (sek 1 3 5
                              ) ; end sek
                              even?
                    ) ; end sek-find
         ) ; end lambda
) ; end test
(test #f (lambda () (sek-find empty-sek even?
                    ) ; end sek-find
         ) ; end lambda
) ; end test
(test 'a (lambda () (sek-find (sek 'a 'b
                              ) ; end sek
                              symbol?
                    ) ; end sek-find
         ) ; end lambda
) ; end test
(test 1000 (lambda () (sek-find more-big (lambda (x
                                                 ) ; end x
                                           (>= x 1000
                                           ) ; end >=
                                         ) ; end lambda
                      ) ; end sek-find
           ) ; end lambda
) ; end test
(test #f (lambda () (sek-find more-big (lambda (x
                                               ) ; end x
                                         (>= x more-N
                                         ) ; end >=
                                       ) ; end lambda
                    ) ; end sek-find
         ) ; end lambda
) ; end test
(test '(1 2
       ) ; end 1
  (lambda () (let ([seen '()
                   ] ; end seen
                  ) ; end form
               (sek-find (sek 1 2 3
                         ) ; end sek
                         (lambda (x
                                 ) ; end x
                           (set! seen (cons x seen
                                      ) ; end cons
                           ) ; end set!
                           (= x 2
                           ) ; end =
                         ) ; end lambda
               ) ; end sek-find
               (reverse seen
               ) ; end reverse
             ) ; end let
  ) ; end lambda
) ; end test
(err/rt-test (sek-find 1 even?
             ) ; end sek-find
  exn:fail:contract? #rx"^sek-find: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (sek-find (sek 1
                       ) ; end sek
                       2
             ) ; end sek-find
  exn:fail:contract? #rx"^sek-find: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]\n  given: 2"
) ; end err/rt-test
(test '(1 2 3
       ) ; end 1
  (lambda () (sek->list (sek-sort (sek 3 1 2
                                  ) ; end sek
                                  <
                        ) ; end sek-sort
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '() (lambda () (sek->list (sek-sort empty-sek <
                                ) ; end sek-sort
                     ) ; end sek->list
          ) ; end lambda
) ; end test
(test '(3 2 1
       ) ; end 3
  (lambda () (sek->list (sek-sort (sek 3 1 2
                                  ) ; end sek
                                  >
                        ) ; end sek-sort
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '("a" "bb" "ccc"
       ) ; end form
  (lambda () (sek->list (sek-sort (sek "bb" "ccc" "a"
                                  ) ; end sek
                                  < #:key string-length
                        ) ; end sek-sort
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '("a" "bb" "ccc"
       ) ; end form
  (lambda () (sek->list (sek-sort (sek "bb" "ccc" "a"
                                  ) ; end sek
                                  < #:key string-length #:cache-keys? #t
                        ) ; end sek-sort
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '((0 . b
        ) ; end 0
        (1 . a
        ) ; end 1
        (1 . c
        ) ; end 1
       ) ; end form
  (lambda () (sek->list (sek-sort (sek '(1 . a
                                        ) ; end 1
                                       '(0 . b
                                        ) ; end 0
                                       '(1 . c
                                        ) ; end 1
                                  ) ; end sek
                                  < #:key car
                        ) ; end sek-sort
             ) ; end sek->list
  ) ; end lambda
) ; end test
(let ([g (make-pseudo-random-generator
         ) ; end make-pseudo-random-generator
      ] ; end g
     ) ; end form
  (parameterize ([current-pseudo-random-generator g
                 ] ; end current-pseudo-random-generator
                ) ; end form
    (random-seed 20261114
    ) ; end random-seed
  ) ; end parameterize
  (define lst (for/list ([i 5000
                         ] ; end i
                        ) ; end form
                (random 100000 g
                ) ; end random
              ) ; end for/list
  ) ; end define
  (define s (list->sek lst
            ) ; end list->sek
  ) ; end define
  (test (sort lst <
        ) ; end sort
    (lambda () (let ([r (sek-sort s <
                        ) ; end sek-sort
                     ] ; end r
                    ) ; end form
                 (sek-check r 'sek-sort
                 ) ; end sek-check
                 (sek->list r
                 ) ; end sek->list
               ) ; end let
    ) ; end lambda
  ) ; end test
  (test (sort lst >
        ) ; end sort
    (lambda () (sek->list (sek-sort s > #:key values #:cache-keys? #t
                          ) ; end sek-sort
               ) ; end sek->list
    ) ; end lambda
  ) ; end test
  (test lst (lambda () (sek->list s
                       ) ; end sek->list
            ) ; end lambda
  ) ; end test
) ; end let
(err/rt-test (sek-sort 1 <
             ) ; end sek-sort
  exn:fail:contract? #rx"^sek-sort: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (sek-sort (sek 1
                       ) ; end sek
                       2
             ) ; end sek-sort
  exn:fail:contract? #rx"^sek-sort: contract violation\n  expected: [(]procedure-arity-includes/c 2[)]\n  given: 2"
) ; end err/rt-test
(err/rt-test (sek-sort (sek 1
                       ) ; end sek
                       < #:key 2
             ) ; end sek-sort
  exn:fail:contract? #rx"^sek-sort: contract violation\n  expected: [(]procedure-arity-includes/c 1[)]\n  given: 2"
) ; end err/rt-test
(test '(2 3
       ) ; end 2
  (lambda () (sek->list (sek-take-right (sek 1 2 3
                                        ) ; end sek
                                        2
                        ) ; end sek-take-right
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '() (lambda () (sek->list (sek-take-right (sek 1 2 3
                                                ) ; end sek
                                                0
                                ) ; end sek-take-right
                     ) ; end sek->list
          ) ; end lambda
) ; end test
(test '(1 2 3
       ) ; end 1
  (lambda () (sek->list (sek-take-right (sek 1 2 3
                                        ) ; end sek
                                        3
                        ) ; end sek-take-right
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '(1
       ) ; end 1
  (lambda () (sek->list (sek-drop-right (sek 1 2 3
                                        ) ; end sek
                                        2
                        ) ; end sek-drop-right
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '(1 2 3
       ) ; end 1
  (lambda () (sek->list (sek-drop-right (sek 1 2 3
                                        ) ; end sek
                                        0
                        ) ; end sek-drop-right
             ) ; end sek->list
  ) ; end lambda
) ; end test
(test '() (lambda () (sek->list (sek-drop-right (sek 1 2 3
                                                ) ; end sek
                                                3
                                ) ; end sek-drop-right
                     ) ; end sek->list
          ) ; end lambda
) ; end test
(test #t (lambda () (let ([a (sek-take-right more-big 33333
                             ) ; end sek-take-right
                          ] ; end a
                          [b (sek-drop-right more-big 33333
                             ) ; end sek-drop-right
                          ] ; end b
                         ) ; end form
                      (sek-check a 'take-right
                      ) ; end sek-check
                      (sek-check b 'drop-right
                      ) ; end sek-check
                      (and (equal? a (sek-drop more-big (- more-N 33333
                                                        ) ; end -
                                     ) ; end sek-drop
                           ) ; end equal?
                           (equal? b (sek-take more-big (- more-N 33333
                                                        ) ; end -
                                     ) ; end sek-take
                           ) ; end equal?
                           (equal? (sek-append b a
                                   ) ; end sek-append
                                   more-big
                           ) ; end equal?
                      ) ; end and
                    ) ; end let
         ) ; end lambda
) ; end test
(err/rt-test (sek-take-right (sek 1 2
                             ) ; end sek
                             3
             ) ; end sek-take-right
  exn:fail:contract? #rx"^sek-take-right: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-drop-right (sek 1 2
                             ) ; end sek
                             3
             ) ; end sek-drop-right
  exn:fail:contract? #rx"^sek-drop-right: index is out of range\n  index: 3\n  valid range: \\[0, 2\\]"
) ; end err/rt-test
(err/rt-test (sek-take-right (sek 1 2
                             ) ; end sek
                             -1
             ) ; end sek-take-right
  exn:fail:contract? #rx"^sek-take-right: contract violation\n  expected: exact-nonnegative-integer[?]\n  given: -1"
) ; end err/rt-test
(err/rt-test (sek-take-right 1 0
             ) ; end sek-take-right
  exn:fail:contract? #rx"^sek-take-right: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test
(err/rt-test (sek-drop-right 1 0
             ) ; end sek-drop-right
  exn:fail:contract? #rx"^sek-drop-right: contract violation\n  expected: sek[?]\n  given: 1"
) ; end err/rt-test

;; 7. 序列化形式与后端无关: 反序列化路径是 (submod racket/sek deserialize), 不指向 private 模块
(let ([str (format "~s" (serialize (sek 1 2 3
                                   ) ; end sek
                        ) ; end serialize
           ) ; end format
      ] ; end str
     ) ; end form
  (test #f 'serialize-no-private (regexp-match? #rx"private" str
                                 ) ; end regexp-match?
  ) ; end test
  (test #t 'serialize-racket/sek (regexp-match? #rx"racket/sek" str
                                 ) ; end regexp-match?
  ) ; end test
) ; end let
(test (sek 1 2 3
      ) ; end sek
  deserialize (serialize (sek 1 2 3
                         ) ; end sek
              ) ; end serialize
) ; end test
(test (sek
      ) ; end sek
  deserialize (serialize (sek
                         ) ; end sek
              ) ; end serialize
) ; end test
(test #t 'serialize-roundtrip-nested (equal? (sek (sek 1
                                                  ) ; end sek
                                                  (list (sek 2 "x"
                                                        ) ; end sek
                                                  ) ; end list
                                             ) ; end sek
                                             (deserialize (serialize (sek (sek 1
                                                                          ) ; end sek
                                                                          (list (sek 2 "x"
                                                                                ) ; end sek
                                                                          ) ; end list
                                                                     ) ; end sek
                                                          ) ; end serialize
                                             ) ; end deserialize
                                     ) ; end equal?
) ; end test
;; 跨后端 (进程内): 直接取 pure-Racket 后端模块的构造器, 序列化后在当前后端反序列化
(let* ([fb-sek (dynamic-require 'racket/private/sek-fallback 'sek
               ) ; end dynamic-require
       ] ; end fb-sek
       [s (fb-sek 1 2 3
          ) ; end fb-sek
       ] ; end s
       [str (format "~s" (serialize s
                         ) ; end serialize
            ) ; end format
       ] ; end str
      ) ; end form
  (test #f 'fallback-serialize-no-private (regexp-match? #rx"private" str
                                          ) ; end regexp-match?
  ) ; end test
  (test #t 'fallback-serialize-racket/sek (regexp-match? #rx"racket/sek" str
                                          ) ; end regexp-match?
  ) ; end test
  (test #t (lambda () (sek? (deserialize (serialize s
                                         ) ; end serialize
                            ) ; end deserialize
                      ) ; end sek?
           ) ; end lambda
  ) ; end test
  (test (sek 1 2 3
        ) ; end sek
    (lambda () (deserialize (serialize s
                            ) ; end serialize
               ) ; end deserialize
    ) ; end lambda
  ) ; end test
) ; end let*
;; 跨后端 (子进程): 让另一个后端写出序列化形式, 在当前后端读回
(require racket/system compiler/find-exe
) ; end require
(let* ([other-fallback? (not (eq? 'racket (sek-runtime-adapter-backend
                                          ) ; end sek-runtime-adapter-backend
                             ) ; end eq?
                        ) ; end not
       ] ; end other-fallback?
       [env (environment-variables-copy (current-environment-variables
                                        ) ; end current-environment-variables
            ) ; end environment-variables-copy
       ] ; end env
       [out (open-output-bytes
            ) ; end open-output-bytes
       ] ; end out
      ) ; end form
  (environment-variables-set! env #"PLT_SEK_FALLBACK" (and other-fallback? #"1"
                                                      ) ; end and
  ) ; end environment-variables-set!
  (define ok?
    (parameterize ([current-environment-variables env
                   ] ; end current-environment-variables
                   [current-output-port out
                   ] ; end current-output-port
                   [current-error-port out
                   ] ; end current-error-port
                  ) ; end form
      (system* (find-exe
               ) ; end find-exe
               "-l" "racket/base" "-l" "racket/sek" "-l" "racket/serialize"
               "-e" "(write (serialize (sek 1 2 3)))"
      ) ; end system*
    ) ; end parameterize
  ) ; end define
  (test #t 'cross-backend-subprocess-ran ok?
  ) ; end test
  (define datum (and ok? (read (open-input-bytes (get-output-bytes out
                                                 ) ; end get-output-bytes
                               ) ; end open-input-bytes
                         ) ; end read
                ) ; end and
  ) ; end define
  (test #f 'cross-backend-form-no-private (regexp-match? #rx"private" (format "~s" datum
                                                                      ) ; end format
                                          ) ; end regexp-match?
  ) ; end test
  (test (sek 1 2 3
        ) ; end sek
    (lambda () (deserialize datum
               ) ; end deserialize
    ) ; end lambda
  ) ; end test
) ; end let*

;; 8. 过程名与结构名在两个后端一致
(test 'sek-ref object-name sek-ref
) ; end test
(test 'sek-set object-name sek-set
) ; end test
(test 'sek-push-back object-name sek-push-back
) ; end test
(test 'sek-pop-front object-name sek-pop-front
) ; end test
(test 'sek-append object-name sek-append
) ; end test
(test 'sek-split object-name sek-split
) ; end test
(test 'sek-length object-name sek-length
) ; end test
(test 'sek? object-name sek?
) ; end test
(test 'mutable-sek? object-name mutable-sek?
) ; end test
(test 'mutable-sek-ref object-name mutable-sek-ref
) ; end test
(test 'mutable-sek-set! object-name mutable-sek-set!
) ; end test
(test 'mutable-sek-push-back! object-name mutable-sek-push-back!
) ; end test
(test 'mutable-sek-snapshot object-name mutable-sek-snapshot
) ; end test
(test 'sek->mutable-sek object-name sek->mutable-sek
) ; end test
(test "#<procedure:sek-ref>" (lambda () (format "~a" sek-ref
                                        ) ; end format
                             ) ; end lambda
) ; end test
(test 'struct:sek (lambda () (vector-ref (struct->vector (sek 1 2
                                                         ) ; end sek
                                         ) ; end struct->vector
                                         0
                             ) ; end vector-ref
                  ) ; end lambda
) ; end test
(test 'struct:sek (lambda () (vector-ref (struct->vector empty-sek
                                         ) ; end struct->vector
                                         0
                             ) ; end vector-ref
                  ) ; end lambda
) ; end test
(test 'struct:sek (lambda () (vector-ref (struct->vector more-big
                                         ) ; end struct->vector
                                         0
                             ) ; end vector-ref
                  ) ; end lambda
) ; end test
(test 'struct:mutable-sek (lambda () (vector-ref (struct->vector (mutable-sek 1 2
                                                                 ) ; end mutable-sek
                                                 ) ; end struct->vector
                                                 0
                                     ) ; end vector-ref
                          ) ; end lambda
) ; end test
(test 'struct:mutable-sek (lambda () (vector-ref (struct->vector (mutable-sek
                                                                 ) ; end mutable-sek
                                                 ) ; end struct->vector
                                                 0
                                     ) ; end vector-ref
                          ) ; end lambda
) ; end test

;; Re-entering the continuation of a callback of sek-map or sek-filter,
;; or of a for/sek body, after the result was returned is an error, as
;; for for/pvector, and the first result stays intact (the second run
;; used to add to the transient, giving a second result of 5 elements)
(let (
     ) ; end bindings
  (define (reenter build
          ) ; end reenter
    (define k #f
    ) ; end define
    (define first-result #f
    ) ; end define
    (call-with-continuation-prompt
     (lambda (
             ) ; end formals
       (define r (build (lambda (x
                                ) ; end x
                          (when (and (= x 1
                                     ) ; end =
                                     (not k
                                     ) ; end not
                                ) ; end and
                            (call/cc (lambda (c
                                             ) ; end c
                                       (set! k c
                                       ) ; end set!
                                     ) ; end lambda
                            ) ; end call/cc
                          ) ; end when
                          x
                        ) ; end lambda
                 ) ; end build
       ) ; end define
       (unless first-result
         (set! first-result r
         ) ; end set!
       ) ; end unless
     ) ; end lambda
    ) ; end call-with-continuation-prompt
    (with-handlers ([exn:fail:contract? (lambda (e
                                                ) ; end e
                                          (list 'error (sek->list first-result
                                                       ) ; end sek->list
                                          ) ; end list
                                        ) ; end lambda
                    ] ; end clause
                   ) ; end handlers
      (call-with-continuation-prompt (lambda (
                                             ) ; end formals
                                       (k #f
                                       ) ; end k
                                     ) ; end lambda
      ) ; end call-with-continuation-prompt
      (list 'no-error (sek->list first-result
                      ) ; end sek->list
      ) ; end list
    ) ; end with-handlers
  ) ; end define
  (test '(error (0 1 2)) reenter (lambda (f
                                         ) ; end f
                                   (sek-map (sek 0 1 2
                                            ) ; end sek
                                            f
                                   ) ; end sek-map
                                 ) ; end lambda
  ) ; end test
  (test '(error (0 1 2)) reenter (lambda (f
                                         ) ; end f
                                   (sek-filter (sek 0 1 2
                                               ) ; end sek
                                               (lambda (x
                                                       ) ; end x
                                                 (f x
                                                 ) ; end f
                                                 #t
                                               ) ; end lambda
                                   ) ; end sek-filter
                                 ) ; end lambda
  ) ; end test
  (test '(error (0 1 2)) reenter (lambda (f
                                         ) ; end f
                                   (for/sek ([x '(0 1 2)
                                             ] ; end clause
                                            ) ; end clauses
                                     (f x
                                     ) ; end f
                                   ) ; end for/sek
                                 ) ; end lambda
  ) ; end test
) ; end let

;; Re-entering while the result is being built is an error too: a
;; continuation captured at the first element and resumed at the third
;; would add the elements again (the result used to be (10 20 10 20 30)
;; for a map over (1 2 3)); so is re-entering a sequence's producer that
;; sequence->sek is reading
(let (
     ) ; end bindings
  (define (during build
          ) ; end during
    (define k #f
    ) ; end define
    (define jumped? #f
    ) ; end define
    (build (lambda (x
                   ) ; end x
             (when (= x 1
                   ) ; end =
               (let/cc c (set! k c
                         ) ; end set!
               ) ; end let/cc
             ) ; end when
             (when (and (= x 3
                        ) ; end =
                        (not jumped?
                        ) ; end not
                   ) ; end and
               (set! jumped? #t
               ) ; end set!
               (k 'again
               ) ; end k
             ) ; end when
             x
           ) ; end lambda
    ) ; end build
  ) ; end define
  (err/rt-test (during (lambda (f
                               ) ; end f
                         (sek-map (sek 1 2 3
                                  ) ; end sek
                                  f
                         ) ; end sek-map
                       ) ; end lambda
               ) ; end during
               exn:fail:contract?
               #rx"^sek-map: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (during (lambda (f
                               ) ; end f
                         (for/sek ([x '(1 2 3)
                                   ] ; end clause
                                  ) ; end clauses
                           (f x
                           ) ; end f
                         ) ; end for/sek
                       ) ; end lambda
               ) ; end during
               exn:fail:contract?
               #rx"^for/sek: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (let (
                    ) ; end bindings
                 (define k #f
                 ) ; end define
                 (define n 0
                 ) ; end define
                 (define seq (in-producer (lambda (
                                                  ) ; end formals
                                            (set! n (add1 n
                                                    ) ; end add1
                                            ) ; end set!
                                            (when (= n 2
                                                  ) ; end =
                                              (let/cc c (set! k c
                                                        ) ; end set!
                                              ) ; end let/cc
                                            ) ; end when
                                            (if (> n 3
                                                ) ; end >
                                                'stop
                                                n
                                            ) ; end if
                                          ) ; end lambda
                                          'stop
                             ) ; end in-producer
                 ) ; end define
                 (define first-result #f
                 ) ; end define
                 (define r (sequence->sek seq
                           ) ; end sequence->sek
                 ) ; end define
                 (unless first-result
                   (set! first-result r
                   ) ; end set!
                   (set! n 1
                   ) ; end set!
                   (k #f
                   ) ; end k
                 ) ; end unless
                 r
               ) ; end let
               exn:fail:contract?
  ) ; end err/rt-test
) ; end let

;; the same for a continuation captured outside the body of a `for/sek`
;; form: in a `#:when` or `#:break` guard, in the sequence expression of
;; a nested clause, or in the sequence itself (the result used to be
;; (a b a b c) for a guard captured at the first of (a b c) and resumed
;; at the third)
(let (
     ) ; end bindings
  ;; a procedure that captures its continuation when first called and
  ;; resumes it, once, when called for the third time
  (define (make-point
          ) ; end make-point
    (define k #f
    ) ; end define
    (define calls 0
    ) ; end define
    (define jumped? #f
    ) ; end define
    (lambda (
            ) ; end formals
      (set! calls (add1 calls
                  ) ; end add1
      ) ; end set!
      (when (= calls 1
            ) ; end =
        (let/cc c (set! k c
                  ) ; end set!
        ) ; end let/cc
      ) ; end when
      (when (and (>= calls 3
                 ) ; end >=
                 (not jumped?
                 ) ; end not
            ) ; end and
        (set! jumped? #t
        ) ; end set!
        (k 'again
        ) ; end k
      ) ; end when
      #t
    ) ; end lambda
  ) ; end define
  (err/rt-test (let ([point (make-point
                            ) ; end make-point
                     ] ; end point
                    ) ; end bindings
                 (for/sek ([x '(a b c)
                           ] ; end clause
                           #:when (point
                                  ) ; end point
                          ) ; end clauses
                   x
                 ) ; end for/sek
               ) ; end let
               exn:fail:contract?
               #rx"^for/sek: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (let ([point (make-point
                            ) ; end make-point
                     ] ; end point
                    ) ; end bindings
                 (for/sek ([x '(a b c)
                           ] ; end clause
                          ) ; end clauses
                   #:break (not (point
                                ) ; end point
                           ) ; end not
                   x
                 ) ; end for/sek
               ) ; end let
               exn:fail:contract?
               #rx"^for/sek: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (let ([point (make-point
                            ) ; end make-point
                     ] ; end point
                    ) ; end bindings
                 (for*/sek ([x '(a b c)
                            ] ; end clause
                            [y (begin
                                 (point
                                 ) ; end point
                                 (list x
                                 ) ; end list
                               ) ; end begin
                            ] ; end clause
                           ) ; end clauses
                   y
                 ) ; end for*/sek
               ) ; end let
               exn:fail:contract?
               #rx"^for[*]/sek: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (let ([point (make-point
                            ) ; end make-point
                     ] ; end point
                    ) ; end bindings
                 (for/mutable-sek ([x '(a b c)
                                   ] ; end clause
                                   #:break (not (point
                                                ) ; end point
                                           ) ; end not
                                  ) ; end clauses
                   x
                 ) ; end for/mutable-sek
               ) ; end let
               exn:fail:contract?
               #rx"^for/mutable-sek: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (let ([point (make-point
                            ) ; end make-point
                     ] ; end point
                    ) ; end bindings
                 (for*/mutable-sek ([x '(a b c)
                                    ] ; end clause
                                    #:when (point
                                           ) ; end point
                                    [y '(1)
                                    ] ; end clause
                                   ) ; end clauses
                   (cons x y
                   ) ; end cons
                 ) ; end for*/mutable-sek
               ) ; end let
               exn:fail:contract?
               #rx"^for[*]/mutable-sek: continuation re-entered"
  ) ; end err/rt-test
  (err/rt-test (let ([point (make-point
                            ) ; end make-point
                     ] ; end point
                    ) ; end bindings
                 (for/sek ([x (in-producer (let ([l '(a b c stop)
                                                 ] ; end l
                                                ) ; end bindings
                                             (lambda (
                                                     ) ; end formals
                                               (point
                                               ) ; end point
                                               (begin0
                                                 (car l
                                                 ) ; end car
                                                 (set! l (cdr l
                                                         ) ; end cdr
                                                 ) ; end set!
                                               ) ; end begin0
                                             ) ; end lambda
                                           ) ; end let
                                           'stop
                              ) ; end in-producer
                           ] ; end clause
                          ) ; end clauses
                   x
                 ) ; end for/sek
               ) ; end let
               exn:fail:contract?
               #rx"^for/sek: continuation re-entered"
  ) ; end err/rt-test
  ;; guards and nested clauses without a continuation
  (test '((1 . a) (1 . b) (3 . a) (3 . b))
        sek->list
        (for*/sek ([x '(1 2 3)
                   ] ; end clause
                   #:when (odd? x
                          ) ; end odd?
                   [y '(a b)
                   ] ; end clause
                  ) ; end clauses
          (cons x y
          ) ; end cons
        ) ; end for*/sek
  ) ; end test
  (test '(1 2)
        mutable-sek->list
        (for/mutable-sek ([x '(1 2 3 4)
                          ] ; end clause
                          #:break (= x 3
                                  ) ; end =
                         ) ; end clauses
          x
        ) ; end for/mutable-sek
  ) ; end test
) ; end let

;; `sequence->mutable-sek` returns the sek that it builds, so a
;; continuation of the sequence that is re-entered after the result was
;; returned must not add to it; one captured where the sequence reports
;; its end has the index of the next element, which is the length (the
;; returned sek used to become (1 2 3 3))
(let (
     ) ; end bindings
  ;; `note-first` receives the result when it is first returned
  (define (convert-and-re-enter note-first
          ) ; end convert-and-re-enter
    (define k #f
    ) ; end define
    (define n 0
    ) ; end define
    (define seq (in-producer (lambda (
                                     ) ; end formals
                               (set! n (add1 n
                                       ) ; end add1
                               ) ; end set!
                               (when (and (= n 4
                                          ) ; end =
                                          (not k
                                          ) ; end not
                                     ) ; end and
                                 (let/cc c (set! k c
                                           ) ; end set!
                                 ) ; end let/cc
                               ) ; end when
                               (if (> n 3
                                   ) ; end >
                                   'stop
                                   n
                               ) ; end if
                             ) ; end lambda
                             'stop
                ) ; end in-producer
    ) ; end define
    (define re-entered? #f
    ) ; end define
    (define r (sequence->mutable-sek seq
              ) ; end sequence->mutable-sek
    ) ; end define
    (unless re-entered?
      (set! re-entered? #t
      ) ; end set!
      (note-first r
      ) ; end note-first
      (set! n 3
      ) ; end set!
      (k #f
      ) ; end k
    ) ; end unless
    r
  ) ; end define
  (err/rt-test (convert-and-re-enter void
               ) ; end convert-and-re-enter
               exn:fail:contract?
               #rx"^sequence->mutable-sek: continuation re-entered"
  ) ; end err/rt-test
  (test '(1 2 3)
        'sequence->mutable-sek-result-kept
        (let ([first-result #f
              ] ; end first-result
             ) ; end bindings
          (with-handlers ([exn:fail:contract? void
                          ] ; end clause
                         ) ; end handlers
            (convert-and-re-enter (lambda (r
                                          ) ; end r
                                    (set! first-result r
                                    ) ; end set!
                                  ) ; end lambda
            ) ; end convert-and-re-enter
          ) ; end with-handlers
          (mutable-sek->list first-result
          ) ; end mutable-sek->list
        ) ; end let
  ) ; end test
) ; end let

;; ---------------------------------------------------------------------------
;; 游标只能由后端构造: 伪造的帧列表 (旧实现直接无检查地解引用) 报 contract 错误

(let ([forged (list (vector 'tree 12345 0
                    ) ; end vector
              ) ; end list
      ] ; end forged
     ) ; end let args
  (define nexts
    (filter values
            (list (dynamic-require 'racket/private/sek-fallback 'sek-cursor-next
                  ) ; end dynamic-require
                  (dynamic-require 'racket/private/sek-runtime-adapter 'sek-cursor-next
                  ) ; end dynamic-require
                  (dynamic-require ''#%kernel 'core-sek-cursor-next (lambda (
                                                                            ) ; end lambda formals
                                                                      #f
                                                                    ) ; end lambda
                  ) ; end dynamic-require
            ) ; end list
    ) ; end filter
  ) ; end define
  (for ([next (in-list nexts
              ) ; end in-list
        ] ; end next
       ) ; end for clauses
    (err/rt-test (next forged
                 ) ; end next
                 exn:fail:contract?
    ) ; end err/rt-test
    (err/rt-test (next '(
                        ) ; end list
                 ) ; end next
                 exn:fail:contract?
    ) ; end err/rt-test
    (err/rt-test (next (list (vector 'seg (vector 1 2
                                          ) ; end vector
                                     0 100
                             ) ; end vector
                       ) ; end list
                 ) ; end next
                 exn:fail:contract?
    ) ; end err/rt-test
  ) ; end for
) ; end let

;; ---------------------------------------------------------------------------
;; 遍历期间原地缩小可变 sek: 元素结果不作保证, 但不得越界访问
;; (旧实现以 fx= 判块帧结束, 块缩小后越过 view 读出非块的槽)

(let ()
  (define (shrink-during-for-each pop!
          ) ; end shrink-during-for-each
    (define m (for/mutable-sek ([i 5000
                                ] ; end i
                               ) ; end for/mutable-sek clauses
                i
              ) ; end for/mutable-sek
    ) ; end define
    (mutable-sek-for-each m (lambda (x
                                    ) ; end x
                              (unless (mutable-sek-empty? m
                                      ) ; end mutable-sek-empty?
                                (pop! m
                                ) ; end pop!
                              ) ; end unless
                            ) ; end lambda
    ) ; end mutable-sek-for-each
    (mutable-sek-length m
    ) ; end mutable-sek-length
  ) ; end define
  (test #t exact-nonnegative-integer? (shrink-during-for-each mutable-sek-pop-front!
                                      ) ; end shrink-during-for-each
  ) ; end test
  (test #t exact-nonnegative-integer? (shrink-during-for-each mutable-sek-pop-back!
                                      ) ; end shrink-during-for-each
  ) ; end test
  ;; in-mutable-sek: 在第 trig 个元素处从后端弹到只剩 keep 个
  (define (shrink-during-for trig keep
          ) ; end shrink-during-for
    (define m (mutable-sek
              ) ; end mutable-sek
    ) ; end define
    (for ([i 40000
          ] ; end i
         ) ; end for clauses
      (mutable-sek-push-back! m i
      ) ; end mutable-sek-push-back!
    ) ; end for
    (for/fold ([n 0
               ] ; end n
              ) ; end for/fold accumulators
              ([x (in-mutable-sek m
                  ) ; end in-mutable-sek
               ] ; end x
              ) ; end for/fold clauses
      (when (= n trig
               ) ; end =
        (let loop (
                  ) ; end loop args
          (when (> (mutable-sek-length m
                   ) ; end mutable-sek-length
                   keep
                ) ; end >
            (mutable-sek-pop-back! m
            ) ; end mutable-sek-pop-back!
            (loop
            ) ; end loop
          ) ; end when
        ) ; end let
      ) ; end when
      (add1 n
      ) ; end add1
    ) ; end for/fold
    (mutable-sek-length m
    ) ; end mutable-sek-length
  ) ; end define
  (for* ([trig (list 300 400 520
                ) ; end list
         ] ; end trig
         [keep (list 0 1 50 129 257 300 500
               ) ; end list
         ] ; end keep
        ) ; end for* clauses
    (test keep shrink-during-for trig keep
    ) ; end test
  ) ; end for*
) ; end let

;; ---------------------------------------------------------------------------
;; equal? 的元素比较过程重入修改被比较的序列: 两个游标的元素数不再相同, 比较必须结束
;; (以前一个游标用完后另一个仍在走时会死循环)

(let ()
  (define a (mutable-sek
            ) ; end mutable-sek
  ) ; end define
  (define b (mutable-sek
            ) ; end mutable-sek
  ) ; end define
  (struct grow (
               ) ; end grow fields
    #:property prop:equal+hash
    (list (lambda (x y recur
                  ) ; end lambda args
            (for ([i 1000
                  ] ; end i
                 ) ; end for clauses
              (mutable-sek-push-back! a i
              ) ; end mutable-sek-push-back!
            ) ; end for
            #t
          ) ; end lambda
          (lambda (x recur
                  ) ; end lambda args
            0
          ) ; end lambda
          (lambda (x recur
                  ) ; end lambda args
            0
          ) ; end lambda
    ) ; end list
  ) ; end struct
  (mutable-sek-push-back! a (grow
                            ) ; end grow
  ) ; end mutable-sek-push-back!
  (mutable-sek-push-back! b (grow
                            ) ; end grow
  ) ; end mutable-sek-push-back!
  (for ([i (in-range 1 3000
                     ) ; end in-range
        ] ; end i
       ) ; end for clauses
    (mutable-sek-push-back! a i
    ) ; end mutable-sek-push-back!
    (mutable-sek-push-back! b i
    ) ; end mutable-sek-push-back!
  ) ; end for
  (define result (box 'running
                 ) ; end box
  ) ; end define
  (define th (thread (lambda (
                             ) ; end lambda args
                       (set-box! result (equal? a b
                                        ) ; end equal?
                       ) ; end set-box!
                     ) ; end lambda
             ) ; end thread
  ) ; end define
  (sync/timeout 20 th
  ) ; end sync/timeout
  (kill-thread th
  ) ; end kill-thread
  (test #t boolean? (unbox result
                    ) ; end unbox
  ) ; end test
) ; end let

;; ---------------------------------------------------------------------------
;; 多个线程无同步地修改同一个 mutable-sek: 用法错误, 结果未定义, 但只能抛
;; contract 异常, 不能越界访存 (越界读会产生没存进去过的值, 遍历时检查每个值都是
;; 存入的 fixnum 或被 pop 清掉的 #f); clear! 之后单线程可继续使用。
;; 绿色线程在过程调用处切换, 所以不需要 OS 线程也能交错。
;; small: 序列保持在几个元素, 让 pop 和 refill 在两端之间来回竞争。

(let ()
  (define (race pool ops small?
          ) ; end race
    (define m (mutable-sek
              ) ; end mutable-sek
    ) ; end define
    (define limit (if small? 4 50000
                  ) ; end if
    ) ; end define
    (define rare (if small? 4 2000
                 ) ; end if
    ) ; end define
    (define (note-bad!
            ) ; end note-bad!
      (semaphore-wait lock
      ) ; end semaphore-wait
      (set! bad (add1 bad
                ) ; end add1
      ) ; end set!
      (semaphore-post lock
      ) ; end semaphore-post
    ) ; end define
    (define (check-values! xs
            ) ; end check-values!
      (for ([x xs
            ] ; end x
           ) ; end for clauses
        (unless (or (fixnum? x
                    ) ; end fixnum?
                    (not x
                    ) ; end not
                ) ; end or
          (note-bad!
          ) ; end note-bad!
        ) ; end unless
      ) ; end for
    ) ; end define
    (for ([i (if small? 2 20000
             ) ; end if
          ] ; end i
         ) ; end for clauses
      (mutable-sek-push-back! m i
      ) ; end mutable-sek-push-back!
    ) ; end for
    (define bad 0
    ) ; end define
    (define lock (make-semaphore 1
                 ) ; end make-semaphore
    ) ; end define
    (define (worker seed
            ) ; end worker
      (define g (make-pseudo-random-generator
                ) ; end make-pseudo-random-generator
      ) ; end define
      (parameterize ([current-pseudo-random-generator g
                     ] ; end current-pseudo-random-generator
                    ) ; end parameterize args
        (random-seed seed
        ) ; end random-seed
        (for ([k ops
              ] ; end k
             ) ; end for clauses
          (with-handlers ([exn:fail?
                           (lambda (e
                                   ) ; end e args
                             (unless (and (exn:fail:contract? e
                                          ) ; end exn:fail:contract?
                                          (not (regexp-match? #rx"invalid memory"
                                                              (exn-message e
                                                              ) ; end exn-message
                                               ) ; end regexp-match?
                                          ) ; end not
                                     ) ; end and
                               (note-bad!
                               ) ; end note-bad!
                             ) ; end unless
                           ) ; end lambda
                          ] ; end handler
                         ) ; end with-handlers clauses
            (define len (mutable-sek-length m
                        ) ; end mutable-sek-length
            ) ; end define
            (case (random 13
                  ) ; end random
              [(0) (when (< len limit
                         ) ; end <
                     (mutable-sek-push-back! m k
                     ) ; end mutable-sek-push-back!
                   ) ; end when
              ] ; end clause
              [(1) (when (< len limit
                         ) ; end <
                     (mutable-sek-push-front! m k
                     ) ; end mutable-sek-push-front!
                   ) ; end when
              ] ; end clause
              [(2) (unless (zero? len
                           ) ; end zero?
                     (mutable-sek-pop-back! m
                     ) ; end mutable-sek-pop-back!
                   ) ; end unless
              ] ; end clause
              [(3) (unless (zero? len
                           ) ; end zero?
                     (mutable-sek-pop-front! m
                     ) ; end mutable-sek-pop-front!
                   ) ; end unless
              ] ; end clause
              [(4) (unless (zero? len
                           ) ; end zero?
                     (mutable-sek-ref m (random len
                                        ) ; end random
                     ) ; end mutable-sek-ref
                   ) ; end unless
              ] ; end clause
              [(5) (unless (zero? len
                           ) ; end zero?
                     (mutable-sek-set! m (random len
                                         ) ; end random
                                       k
                     ) ; end mutable-sek-set!
                   ) ; end unless
              ] ; end clause
              [(6) (when (zero? (random 1000
                                ) ; end random
                         ) ; end zero?
                     (mutable-sek-snapshot m
                     ) ; end mutable-sek-snapshot
                   ) ; end when
              ] ; end clause
              [(7) (when (zero? (random (if small? 2 3000
                                         ) ; end if
                                ) ; end random
                         ) ; end zero?
                     (mutable-sek-append! m (mutable-sek-split! m (quotient len 2
                                                                  ) ; end quotient
                                            ) ; end mutable-sek-split!
                     ) ; end mutable-sek-append!
                   ) ; end when
              ] ; end clause
              [(8) (when (zero? (random rare
                                ) ; end random
                         ) ; end zero?
                     (check-values! (sek->list (mutable-sek-snapshot m
                                               ) ; end mutable-sek-snapshot
                                    ) ; end sek->list
                     ) ; end check-values!
                     (check-values! (vector->list (sek->vector (mutable-sek-snapshot m
                                                               ) ; end mutable-sek-snapshot
                                                  ) ; end sek->vector
                                    ) ; end vector->list
                     ) ; end check-values!
                   ) ; end when
              ] ; end clause
              [(9) (when (zero? (random rare
                                ) ; end random
                         ) ; end zero?
                     (check-values! (vector->list (mutable-sek->vector m
                                                  ) ; end mutable-sek->vector
                                    ) ; end vector->list
                     ) ; end check-values!
                   ) ; end when
              ] ; end clause
              [(10) (when (zero? (random rare
                                 ) ; end random
                          ) ; end zero?
                      (check-values! (for/list ([x (in-mutable-sek m
                                                   ) ; end in-mutable-sek
                                                ] ; end x
                                               ) ; end for/list clauses
                                       x
                                     ) ; end for/list
                      ) ; end check-values!
                    ) ; end when
              ] ; end clause
              [(11) (when (zero? (random rare
                                 ) ; end random
                          ) ; end zero?
                      (equal? m (mutable-sek-copy m
                                ) ; end mutable-sek-copy
                      ) ; end equal?
                    ) ; end when
              ] ; end clause
              [else
               (when small?
                 (mutable-sek-clear! m
                 ) ; end mutable-sek-clear!
               ) ; end when
              ] ; end else
            ) ; end case
          ) ; end with-handlers
        ) ; end for
      ) ; end parameterize
    ) ; end define
    (define ths
      (for/list ([t 2
                 ] ; end t
                ) ; end for/list clauses
        (if pool
            (thread #:pool pool (lambda (
                                        ) ; end lambda args
                                  (worker (+ 4 t
                                          ) ; end +
                                  ) ; end worker
                                ) ; end lambda
            ) ; end thread
            (thread (lambda (
                            ) ; end lambda args
                      (worker (+ 4 t
                              ) ; end +
                      ) ; end worker
                    ) ; end lambda
            ) ; end thread
        ) ; end if
      ) ; end for/list
    ) ; end define
    (for-each thread-wait ths
    ) ; end for-each
    ;; 恢复: clear! 之后单线程使用正常
    (mutable-sek-clear! m
    ) ; end mutable-sek-clear!
    (for ([i 1000
          ] ; end i
         ) ; end for clauses
      (mutable-sek-push-back! m i
      ) ; end mutable-sek-push-back!
    ) ; end for
    (unless (and (= 1000 (mutable-sek-length m
                         ) ; end mutable-sek-length
                 ) ; end =
                 (for/and ([i 1000
                           ] ; end i
                          ) ; end for/and clauses
                   (eqv? i (mutable-sek-ref m i
                           ) ; end mutable-sek-ref
                   ) ; end eqv?
                 ) ; end for/and
                 (eq? #t (mutable-sek-check m 'race
                         ) ; end mutable-sek-check
                 ) ; end eq?
            ) ; end and
      (set! bad (add1 bad
                ) ; end add1
      ) ; end set!
    ) ; end unless
    bad
  ) ; end define
  (test 0 race #f 300000 #f
  ) ; end test
  (test 0 race 'own 100000 #f
  ) ; end test
  (test 0 race #f 300000 #t
  ) ; end test
  (test 0 race 'own 100000 #t
  ) ; end test
) ; end let

(report-errs
) ; end report-errs
