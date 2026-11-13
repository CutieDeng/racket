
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
(test #t sek? (deserialize (serialize (sek
                                      ) ; end sek
                           ) ; end serialize
              ) ; end deserialize
) ; end test

;; ---------------------------------------------------------------------------
;; 错误

(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      3
             ) ; end sek-ref
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      -1
             ) ; end sek-ref
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-ref (sek 1 2 3
                      ) ; end sek
                      1.0
             ) ; end sek-ref
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-ref 10 0
             ) ; end sek-ref
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-set (sek 1 2 3
                      ) ; end sek
                      3 0
             ) ; end sek-set
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-first (sek
                        ) ; end sek
             ) ; end sek-first
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-last (sek
                       ) ; end sek
             ) ; end sek-last
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-rest (sek
                       ) ; end sek
             ) ; end sek-rest
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-pop-front (sek
                            ) ; end sek
             ) ; end sek-pop-front
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-pop-back (sek
                           ) ; end sek
             ) ; end sek-pop-back
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-split (sek 1 2
                        ) ; end sek
                        3
             ) ; end sek-split
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-sublist (sek 1 2 3
                          ) ; end sek
                          2 1
             ) ; end sek-sublist
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-delete (sek 1 2 3
                         ) ; end sek
                         3
             ) ; end sek-delete
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-insert (sek 1 2 3
                         ) ; end sek
                         4 0
             ) ; end sek-insert
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-append (sek 1
                         ) ; end sek
                         2
             ) ; end sek-append
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek-map (sek 1
                      ) ; end sek
                      2
             ) ; end sek-map
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (list->sek 1
             ) ; end list->sek
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (vector->sek 1
             ) ; end vector->sek
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-ref (mutable-sek 1 2 3
                              ) ; end mutable-sek
                              3
             ) ; end mutable-sek-ref
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-set! (mutable-sek 1 2 3
                               ) ; end mutable-sek
                               3 0
             ) ; end mutable-sek-set!
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-pop-front! (mutable-sek
                                     ) ; end mutable-sek
             ) ; end mutable-sek-pop-front!
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-pop-back! (mutable-sek
                                    ) ; end mutable-sek
             ) ; end mutable-sek-pop-back!
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-first (mutable-sek
                                ) ; end mutable-sek
             ) ; end mutable-sek-first
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-last (mutable-sek
                               ) ; end mutable-sek
             ) ; end mutable-sek-last
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-split! (mutable-sek 1
                                 ) ; end mutable-sek
                                 2
             ) ; end mutable-sek-split!
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-append! (mutable-sek 1
                                  ) ; end mutable-sek
                                  (sek 1
                                  ) ; end sek
             ) ; end mutable-sek-append!
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sek->mutable-sek (mutable-sek 1
                               ) ; end mutable-sek
             ) ; end sek->mutable-sek
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (mutable-sek-snapshot (sek 1
                                   ) ; end sek
             ) ; end mutable-sek-snapshot
  exn:fail:contract?
) ; end err/rt-test
(err/rt-test (make-mutable-sek -1
             ) ; end make-mutable-sek
  exn:fail:contract?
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

(test '(0 0 0
       ) ; end 0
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
  ;; 自我 append 无效果
  (mutable-sek-append! e e
  ) ; end mutable-sek-append!
  (test '(1 2 x y 3 4 5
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

(report-errs
) ; end report-errs
