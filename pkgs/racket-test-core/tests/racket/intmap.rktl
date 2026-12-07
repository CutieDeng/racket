
(load-relative "loadtest.rktl"
) ; end load-relative

(Section 'intmap
) ; end Section

;; `#intmap` literals need the native reader support of the CS
;; implementation: the fallback backend has the data structure but no
;; literal input (the reader's core-intmap-literal->intmap is absent),
;; so the tests that read literals run only where it is available.
(define intmap-literals?
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (read (open-input-string "#intmap()"))
    #t))

(when intmap-literals?
(test "#intmap((1 . a) (2 . b))"
      values
      (let ([out (open-output-string)])
        (write (read (open-input-string "#intmap((1 . a) (2 . b))")) out)
        (get-output-string out))))
(when intmap-literals?
(test "#intmap((1 . a) (2 . b))"
      values
      (let ([out (open-output-string)])
        (print (read (open-input-string "#intmap((1 . a) (2 . b))")) out)
        (get-output-string out))))

(require racket/intmap
         (prefix-in raw: racket/private/intmap-runtime-adapter
         ) ; end prefix-in
) ; end require

(define big (arithmetic-shift 1 80
            ) ; end arithmetic-shift
) ; end define
(define bigger (+ big 7
               ) ; end +
) ; end define

(test #t intmap? intmap-empty
) ; end test
(test #t intmap-empty? intmap-empty
) ; end test
(test 0 intmap-count intmap-empty
) ; end test
(test #f intmap-has-key? intmap-empty 0
) ; end test
(test 'missing intmap-ref intmap-empty 0 (lambda () 'missing
                                         ) ; end lambda
) ; end test
(err/rt-test (intmap-ref intmap-empty 0) exn:fail:contract?
) ; end err/rt-test
(err/rt-test (intmap-set intmap-empty 1.0 'bad) exn:fail:contract?
) ; end err/rt-test
(err/rt-test (intmap-update intmap-empty 1.0 'bad 'bad) exn:fail:contract?
) ; end err/rt-test
(err/rt-test (intmap-set/absent intmap-empty 1.0 'bad) exn:fail:contract?
) ; end err/rt-test
(err/rt-test (intmap-replace/eq intmap-empty 1.0 'old 'new) exn:fail:contract?
) ; end err/rt-test
(err/rt-test (intmap-remove/equal intmap-empty 1.0 'old) exn:fail:contract?
) ; end err/rt-test

(define m
  (for/fold ([m intmap-empty]) ([k '(5 1 3 2 4
                                    ) ; end 5
                                ] ; end k
                               ) ; end form
    (intmap-set m k (string->symbol (format "v~a" k
                                    ) ; end format
                    ) ; end string->symbol
    ) ; end intmap-set
  ) ; end for/fold
) ; end define

(test 5 intmap-count m
) ; end test
(test #f intmap-empty? m
) ; end test
(test 'v3 intmap-ref m 3
) ; end test
(test #t intmap-has-key? m 4
) ; end test
(test #f intmap-has-key? m 99
) ; end test
(test '((1 . v1) (2 . v2) (3 . v3) (4 . v4) (5 . v5
                                            ) ; end 5
       ) ; end form
      intmap-range->list m #f #f
) ; end test
(test '((2 . v2) (3 . v3) (4 . v4
                          ) ; end 4
       ) ; end form
      intmap-range->list m 2 5
) ; end test
(test '((3 . v3) (4 . v4
                 ) ; end 4
       ) ; end form
      intmap-range->list m 2 5 #f #f
) ; end test
(test '((2 . v2) (3 . v3) (4 . v4) (5 . v5
                                   ) ; end 5
       ) ; end form
      intmap-range->list m 2 5 #t #t
) ; end test

(test '(1 . v1) intmap-min-entry m
) ; end test
(test '(5 . v5) intmap-max-entry m
) ; end test
(test '(3 . v3) intmap-entry< m 4
) ; end test
(test '(4 . v4) intmap-entry<= m 4
) ; end test
(test '(5 . v5) intmap-entry> m 4
) ; end test
(test '(4 . v4) intmap-entry>= m 4
) ; end test
(test #f intmap-entry< m 1
) ; end test
(test #f intmap-entry> m 5
) ; end test

(test '((1 . v1) (2 . v2) (3 . v3) (4 . v4) (5 . v5
                                            ) ; end 5
       ) ; end form
      values
      (for/list ([(k v) (in-intmap m)]) (cons k v
                                        ) ; end cons
      ) ; end for/list
) ; end test
(test '((1 . v1) (2 . v2) (3 . v3) (4 . v4) (5 . v5
                                            ) ; end 5
       ) ; end form
      values
      (for/list ([(k v) m]) (cons k v
                            ) ; end cons
      ) ; end for/list
) ; end test
(test '(1 2 3 4 5) values (for/list ([k (in-intmap-keys m)]) k
                          ) ; end for/list
) ; end test
(test '(v1 v2 v3 v4 v5) values (for/list ([v (in-intmap-values m)]) v
                               ) ; end for/list
) ; end test
(test '((1 . v1) (2 . v2) (3 . v3) (4 . v4) (5 . v5
                                            ) ; end 5
       ) ; end form
      values
      (for/list ([p (in-intmap-pairs m)]) p
      ) ; end for/list
) ; end test
(test '((2 . v2) (3 . v3) (4 . v4
                          ) ; end 4
       ) ; end form
      values
      (for/list ([(k v) (in-intmap-range m 2 5)]) (cons k v
                                                  ) ; end cons
      ) ; end for/list
) ; end test
(test '(2 3 4) values (for/list ([k (in-intmap-range-keys m 2 5)]) k
                      ) ; end for/list
) ; end test
(test '(v2 v3 v4) values (for/list ([v (in-intmap-range-values m 2 5)]) v
                         ) ; end for/list
) ; end test
(test '((2 . v2) (3 . v3) (4 . v4
                          ) ; end 4
       ) ; end form
      values
      (for/list ([p (in-intmap-range-pairs m 2 5)]) p
      ) ; end for/list
) ; end test
(test '((5 . v5) (4 . v4) (3 . v3) (2 . v2) (1 . v1
                                            ) ; end 1
       ) ; end form
      values
      (for/list ([(k v) (in-intmap m #:reverse? #t)]) (cons k v
                                                         ) ; end cons
      ) ; end for/list
) ; end test
(test '(5 4 3 2 1) values (for/list ([k (in-intmap-keys m #:reverse? #t)]) k
                          ) ; end for/list
) ; end test
(test '(v5 v4 v3 v2 v1) values (for/list ([v (in-intmap-values m #:reverse? #t)]) v
                               ) ; end for/list
) ; end test
(test '((5 . v5) (4 . v4) (3 . v3) (2 . v2) (1 . v1
                                            ) ; end 1
       ) ; end form
      values
      (for/list ([p (in-intmap-pairs m #:reverse? #t)]) p
      ) ; end for/list
) ; end test
(test '((4 . v4) (3 . v3) (2 . v2
                          ) ; end 2
       ) ; end form
      values
      (for/list ([(k v) (in-intmap-range m 2 5 #:reverse? #t)]) (cons k v
                                                                  ) ; end cons
      ) ; end for/list
) ; end test
(test '(4 3 2) values (for/list ([k (in-intmap-range-keys m 2 5 #:reverse? #t)]) k
                      ) ; end for/list
) ; end test
(test '(v4 v3 v2) values (for/list ([v (in-intmap-range-values m 2 5 #:reverse? #t)]) v
                         ) ; end for/list
) ; end test
(test '((4 . v4) (3 . v3) (2 . v2
                          ) ; end 2
       ) ; end form
      values
      (for/list ([p (in-intmap-range-pairs m 2 5 #:reverse? #t)]) p
      ) ; end for/list
) ; end test

(define m1 (intmap-set intmap-empty 1 'old
           ) ; end intmap-set
) ; end define
(define m2 (intmap-set m1 1 'new
           ) ; end intmap-set
) ; end define
(define m3 (intmap-remove m2 1
           ) ; end intmap-remove
) ; end define
(test 'old intmap-ref m1 1
) ; end test
(test 'new intmap-ref m2 1
) ; end test
(test #f intmap-has-key? m3 1
) ; end test
(test 1 intmap-count m1
) ; end test
(test 1 intmap-count m2
) ; end test
(test 0 intmap-count m3
) ; end test

(define update-base
  (intmap 1 (list 'old
            ) ; end list
          2 'two
  ) ; end intmap
) ; end define
(define update-same-shape (list 'old
                          ) ; end list
) ; end define
(define update-present
  (intmap-update update-base
                 2
                 'absent
                 (lambda (v) (list v 'seen
                             ) ; end list
                 ) ; end lambda
  ) ; end intmap-update
) ; end define
(define update-absent
  (intmap-update update-present 3 (lambda () 'three
                                  ) ; end lambda
                 'present
  ) ; end intmap-update
) ; end define
(define update-constant
  (intmap-update update-absent 2 'absent 'dos
  ) ; end intmap-update
) ; end define
(test '(two seen) intmap-ref update-present 2
) ; end test
(test 'three intmap-ref update-absent 3
) ; end test
(test 'dos intmap-ref update-constant 2
) ; end test
(test 'two intmap-ref update-base 2
) ; end test

(define-values (set-absent-map set-absent?)
  (intmap-set/absent update-base 3 'three
  ) ; end intmap-set/absent
) ; end define-values
(define-values (set-present-map set-present?)
  (intmap-set/absent update-base 2 'TWO
  ) ; end intmap-set/absent
) ; end define-values
(test #t values set-absent?
) ; end test
(test #f values set-present?
) ; end test
(test 'three intmap-ref set-absent-map 3
) ; end test
(test #t eq? set-present-map update-base
) ; end test

(define-values (replace-map replace?)
  (intmap-replace update-base 2 'TWO
  ) ; end intmap-replace
) ; end define-values
(define-values (replace-missing-map replace-missing?)
  (intmap-replace update-base 9 'nine
  ) ; end intmap-replace
) ; end define-values
(test #t values replace?
) ; end test
(test #f values replace-missing?
) ; end test
(test 'TWO intmap-ref replace-map 2
) ; end test
(test #t eq? replace-missing-map update-base
) ; end test

(define-values (replace-eq-fail replace-eq-fail?)
  (intmap-replace/eq update-base 1 update-same-shape 'new
  ) ; end intmap-replace/eq
) ; end define-values
(define-values (replace-eq-ok replace-eq-ok?)
  (intmap-replace/eq update-base 1 (intmap-ref update-base 1) 'new
  ) ; end intmap-replace/eq
) ; end define-values
(define-values (replace-equal-ok replace-equal-ok?)
  (intmap-replace/equal update-base 1 update-same-shape 'new
  ) ; end intmap-replace/equal
) ; end define-values
(test #f values replace-eq-fail?
) ; end test
(test #t eq? replace-eq-fail update-base
) ; end test
(test #t values replace-eq-ok?
) ; end test
(test #t values replace-equal-ok?
) ; end test
(test 'new intmap-ref replace-eq-ok 1
) ; end test
(test 'new intmap-ref replace-equal-ok 1
) ; end test

(define-values (remove-eq-fail remove-eq-fail?)
  (intmap-remove/eq update-base 1 update-same-shape
  ) ; end intmap-remove/eq
) ; end define-values
(define-values (remove-equal-ok remove-equal-ok?)
  (intmap-remove/equal update-base 1 update-same-shape
  ) ; end intmap-remove/equal
) ; end define-values
(test #f values remove-eq-fail?
) ; end test
(test #t eq? remove-eq-fail update-base
) ; end test
(test #t values remove-equal-ok?
) ; end test
(test #f intmap-has-key? remove-equal-ok 1
) ; end test

(define mixed
  (intmap-set
   (intmap-set
    (intmap-set
     (intmap-set intmap-empty -1 'negative
     ) ; end intmap-set
     0 'zero
    ) ; end intmap-set
    big 'big
   ) ; end intmap-set
   bigger 'bigger
  ) ; end intmap-set
) ; end define
(test '((1 . one) (2 . two) (3 . three
                            ) ; end 3
       ) ; end form
      intmap-range->list
      (sorted-list->intmap '((1 . one) (2 . two) (3 . three
                                                 ) ; end 3
                            ) ; end form
      ) ; end sorted-list->intmap
      #f
      #f
) ; end test
(test '((-1 . negative) (0 . zero)) intmap-range->list mixed -2 big
) ; end test
(test `(,big . big) intmap-entry>= mixed 1
) ; end test
(test `(,big . big) intmap-entry< mixed bigger
) ; end test
(test `(,bigger . bigger) intmap-entry> mixed big
) ; end test
(define mixed-updated
  (intmap-update mixed big 'missing (lambda (v) (list v 'seen
                                                ) ; end list
                                     ) ; end lambda
  ) ; end intmap-update
) ; end define
(test '(big seen) intmap-ref mixed-updated big
) ; end test
(test 'big intmap-ref mixed big
) ; end test
(define-values (mixed-big-removed mixed-big-removed?
                ) ; end mixed-big-removed
  (intmap-remove/eq mixed big 'big
  ) ; end intmap-remove/eq
) ; end define-values
(define-values (mixed-bigger-fail mixed-bigger-fail?
                ) ; end mixed-bigger-fail
  (intmap-remove/equal mixed bigger 'nope
  ) ; end intmap-remove/equal
) ; end define-values
(test #t values mixed-big-removed?
) ; end test
(test #f intmap-has-key? mixed-big-removed big
) ; end test
(test #f values mixed-bigger-fail?
) ; end test
(test #t eq? mixed-bigger-fail mixed
) ; end test

(define sorted-vec (vector (cons -4 'a) (cons 10 'b) (cons big 'c
                                                     ) ; end cons
                   ) ; end vector
) ; end define
(test `((-4 . a) (10 . b) (,big . c
                          ) ; end big
       ) ; end form
      values
      (intmap-range->list (sorted-vector->intmap sorted-vec) #f #f
      ) ; end intmap-range->list
) ; end test
(err/rt-test (sorted-vector->intmap (vector (cons 1 'a) (cons 1 'b
                                                        ) ; end cons
                                    ) ; end vector
             ) ; end sorted-vector->intmap
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (sorted-vector->intmap (vector (cons 2 'a) (cons 1 'b
                                                        ) ; end cons
                                    ) ; end vector
             ) ; end sorted-vector->intmap
             exn:fail:contract?
) ; end err/rt-test

(test '((1 . v1) (2 . v2) (3 . v3) (4 . v4) (5 . v5
                                            ) ; end 5
       ) ; end form
      intmap->literal-datum
      m
) ; end test
(test '((1 . a) (2 . b)
       ) ; end form
      intmap-range->list
      (literal-datum->intmap '((1 . a) (2 . b
                                      ) ; end 2
                             ) ; end form
      ) ; end literal-datum->intmap
      #f
      #f
) ; end test
(test "#intmap((1 . a) (2 . b))"
      values
      (let ([out (open-output-string
                 ) ; end open-output-string
            ] ; end out
           ) ; end let args
        (write-intmap-literal (intmap 2 'b 1 'a
                              ) ; end intmap
                              out
        ) ; end write-intmap-literal
        (get-output-string out
        ) ; end get-output-string
      ) ; end let
) ; end test
(when intmap-literals?
(test '((1 . a) (2 . b)
       ) ; end form
      intmap-range->list
      (read (open-input-string "#intmap((1 . a) (2 . b))"
            ) ; end open-input-string
      ) ; end read
      #f
      #f
)) ; end test
(when intmap-literals?
(test '()
      intmap-range->list
      (read (open-input-string "#intmap()"
            ) ; end open-input-string
      ) ; end read
      #f
      #f
)) ; end test
(when intmap-literals?
(test '((1 . a) (2 . b)
       ) ; end form
      intmap-range->list
      (read (open-input-string
             (let ([out (open-output-string
                        ) ; end open-output-string
                   ] ; end out
                  ) ; end let args
               (write (intmap 2 'b 1 'a
                      ) ; end intmap
                      out
               ) ; end write
               (get-output-string out
               ) ; end get-output-string
             ) ; end let
            ) ; end open-input-string
      ) ; end read
      #f
      #f
)) ; end test
(when intmap-literals?
(test '((1 . a) (2 . b)
       ) ; end form
      intmap-range->list
      (read (open-input-string
             (let ([out (open-output-string
                        ) ; end open-output-string
                   ] ; end out
                  ) ; end let args
               (pretty-write (intmap 2 'b 1 'a
                             ) ; end intmap
                             out
               ) ; end pretty-write
               (get-output-string out
               ) ; end get-output-string
             ) ; end let
            ) ; end open-input-string
      ) ; end read
      #f
      #f
)) ; end test
(when intmap-literals?
(test '((1 . a) (2 . b)
       ) ; end form
      intmap-range->list
      (read (open-input-string
             (let ([out (open-output-string
                        ) ; end open-output-string
                   ] ; end out
                  ) ; end let args
               (write-intmap-literal (intmap 2 'b 1 'a
                                     ) ; end intmap
                                     out
                                     #:pretty? #t
               ) ; end write-intmap-literal
               (get-output-string out
               ) ; end get-output-string
             ) ; end let
            ) ; end open-input-string
      ) ; end read
      #f
      #f
)) ; end test

(define (read-intmap-error-message s
                                  ) ; end read-intmap-error-message
  (with-handlers ([exn:fail:read? exn-message
                  ] ; end exn:fail:read?
                 ) ; end with-handlers args
    (read (open-input-string s
          ) ; end open-input-string
    ) ; end read
    #f
  ) ; end with-handlers
) ; end define

(define (read-after-intmap-error s
                                ) ; end read-after-intmap-error
  (let ([in (open-input-string s
            ) ; end open-input-string
       ] ; end in
       ) ; end let args
    (with-handlers ([exn:fail:read? (lambda (e)
                                      (read in
                                      ) ; end read
                                    ) ; end lambda
                   ] ; end exn:fail:read?
                  ) ; end with-handlers args
      (read in
      ) ; end read
      'not-an-error
    ) ; end with-handlers
  ) ; end let
) ; end define

(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"`#intmap` forms not enabled"
       (parameterize ([read-accept-intmap #f
                      ] ; end read-accept-intmap
                     ) ; end parameterize args
         (read-intmap-error-message "#intmap((1 . a))"
         ) ; end read-intmap-error-message
       ) ; end parameterize
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test 42
      values
      (parameterize ([read-accept-intmap #f
                     ] ; end read-accept-intmap
                    ) ; end parameterize args
        (read-after-intmap-error "#intmap((1 . a)) \"payload\"\n42"
        ) ; end read-after-intmap-error
      ) ; end parameterize
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"expected `t` to continue `#intmap` after `#in`"
       (read-intmap-error-message "#in"
       ) ; end read-intmap-error-message
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test 42 values
      (read-after-intmap-error "#in\"\"\n42"
      ) ; end read-after-intmap-error
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"entry-list is not a proper list"
       (read-intmap-error-message "#intmap(1 . 2)"
       ) ; end read-intmap-error-message
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"exact-integer\\?"
       (read-intmap-error-message "#intmap((a . b))"
       ) ; end read-intmap-error-message
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"expected strictly increasing integer keys"
       (read-intmap-error-message "#intmap((1 . a) (1 . b))"
       ) ; end read-intmap-error-message
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"expected strictly increasing integer keys"
       (read-intmap-error-message "#intmap((2 . b) (1 . a))"
       ) ; end read-intmap-error-message
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test '((1 . a) (2 . b)
       ) ; end form
      intmap-range->list
      (parameterize ([read-accept-intmap-unordered #t
                     ] ; end read-accept-intmap-unordered
                    ) ; end parameterize args
        (read (open-input-string "#intmap((2 . b) (1 . a))"
              ) ; end open-input-string
        ) ; end read
      ) ; end parameterize
      #f
      #f
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"duplicate key"
       (parameterize ([read-accept-intmap-unordered #t
                      ] ; end read-accept-intmap-unordered
                     ) ; end parameterize args
         (read-intmap-error-message "#intmap((1 . a) (2 . b) (1 . c))"
         ) ; end read-intmap-error-message
       ) ; end parameterize
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test '((1 . c) (2 . b)
       ) ; end form
      intmap-range->list
      (parameterize ([read-accept-intmap-duplicate-keys #t
                     ] ; end read-accept-intmap-duplicate-keys
                    ) ; end parameterize args
        (read (open-input-string "#intmap((1 . a) (1 . c) (2 . b))"
              ) ; end open-input-string
        ) ; end read
      ) ; end parameterize
      #f
      #f
)) ; end test
(when intmap-literals?
(test #t values
      (regexp-match?
       #rx"expected strictly increasing integer keys"
       (parameterize ([read-accept-intmap-duplicate-keys #t
                      ] ; end read-accept-intmap-duplicate-keys
                     ) ; end parameterize args
         (read-intmap-error-message "#intmap((2 . b) (1 . a))"
         ) ; end read-intmap-error-message
       ) ; end parameterize
      ) ; end regexp-match?
)) ; end test
(when intmap-literals?
(test '((1 . c) (2 . b)
       ) ; end form
      intmap-range->list
      (parameterize ([read-accept-intmap-unordered #t
                     ] ; end read-accept-intmap-unordered
                     [read-accept-intmap-duplicate-keys #t
                     ] ; end read-accept-intmap-duplicate-keys
                    ) ; end parameterize args
        (read (open-input-string "#intmap((1 . a) (2 . b) (1 . c))"
              ) ; end open-input-string
        ) ; end read
      ) ; end parameterize
      #f
      #f
)) ; end test
(define unordered-many-literal
  (string-append
   "#intmap("
   (apply string-append
          (for/list ([i (in-range 199 -1 -1
                                  ) ; end in-range
                        ] ; end i
                    ) ; end for/list args
            (format "(~a . ~a)" i i
            ) ; end format
          ) ; end for/list
   ) ; end apply
   ")"
  ) ; end string-append
) ; end define
(define unordered-many-literal-map
  (and intmap-literals?
  (parameterize ([read-accept-intmap-unordered #t
                 ] ; end read-accept-intmap-unordered
                ) ; end parameterize args
    (read (open-input-string unordered-many-literal
          ) ; end open-input-string
    ) ; end read
  ) ; end parameterize
)) ; end define
(when intmap-literals?
(test 200 intmap-count unordered-many-literal-map
)) ; end test
(when intmap-literals?
(test #t values
      (<= (hash-ref (raw:intmap-shape-stats unordered-many-literal-map
                    ) ; end raw:intmap-shape-stats
                    'height
          ) ; end hash-ref
          10
      ) ; end <=
)) ; end test
(err/rt-test (literal-datum->intmap '(1 . 2
                                      ) ; end quote
              ) ; end literal-datum->intmap
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (write-intmap-literal m (current-output-port
                                      ) ; end current-output-port
                                #:pretty? 'yes
              ) ; end write-intmap-literal
             exn:fail:contract?
) ; end err/rt-test

(define many
  (for/fold ([m intmap-empty]) ([i (in-range 200
                                   ) ; end in-range
                                ] ; end i
                               ) ; end form
    (intmap-set m i i
    ) ; end intmap-set
  ) ; end for/fold
) ; end define
(define many-stats (raw:intmap-shape-stats many
                   ) ; end raw:intmap-shape-stats
) ; end define
(test 200 hash-ref many-stats 'count
) ; end test
(test #t values (<= (hash-ref many-stats 'height) 40
                ) ; end <=
) ; end test
(test (for/list ([i (in-range 50 60)]) (cons i i
                                       ) ; end cons
      ) ; end for/list
      intmap-range->list many 50 60
) ; end test

;; the BC bytecode tools (compiler/zo-parse, compiler/zo-marshal) read and
;; write the intmap literal subtag of compiled code (CPT_OTHER_INTMAP under
;; CPT_OTHER_FORM); keys include bignums and negatives, and values include
;; ones that the reader represents through placeholders and nested intmaps
(let ([zo-parse (dynamic-require 'compiler/zo-parse 'zo-parse
                ) ; end dynamic-require
      ] ; end zo-parse
      [zo-marshal (dynamic-require 'compiler/zo-marshal 'zo-marshal
                  ) ; end dynamic-require
      ] ; end zo-marshal
      [linkl-bundle (dynamic-require 'compiler/zo-structs 'linkl-bundle
                    ) ; end dynamic-require
      ] ; end linkl-bundle
      [linkl-bundle-table (dynamic-require 'compiler/zo-structs 'linkl-bundle-table
                          ) ; end dynamic-require
      ] ; end linkl-bundle-table
      [ims (list intmap-empty
                 (intmap-set intmap-empty 1 'one
                 ) ; end intmap-set
                 (for/fold ([m intmap-empty]) ([k (list (- (expt 2 70
                                                           ) ; end expt
                                                        ) ; end -
                                                        -1 0 5 (expt 2 70
                                                               ) ; end expt
                                                  ) ; end list
                                               ] ; end k
                                              ) ; end for clauses
                   (intmap-set m k (list (hash 'k k
                                         ) ; end hash
                                         (box k
                                         ) ; end box
                                         (intmap-set intmap-empty k (cons k "v"
                                                                    ) ; end cons
                                         ) ; end intmap-set
                                   ) ; end list
                   ) ; end intmap-set
                 ) ; end for/fold
                 many
           ) ; end list
      ] ; end ims
     ) ; end let bindings
  ;; a bundle table value goes through the writer's and reader's generic
  ;; data path on either VM; the bytes carry the BC form (CPT_OTHER_FORM,
  ;; then 1000 as a compact number: #x2E #xA8 #x0F), and a failure counts
  ;; as a failed test instead of ending the file
  (for ([im (in-list ims
            ) ; end in-list
        ] ; end im
       ) ; end for clauses
    (define bs (with-handlers ([exn:fail? (lambda (e
                                                  ) ; end args
                                            #""
                                          ) ; end lambda
                               ] ; end exn:fail?
                              ) ; end handlers
                 (zo-marshal (linkl-bundle (hasheq 'vm #"racket" 'v (vector im im
                                                                    ) ; end vector
                                           ) ; end hasheq
                             ) ; end linkl-bundle
                 ) ; end zo-marshal
               ) ; end with-handlers
    ) ; end define
    (test #t regexp-match? (if (intmap-empty? im
                               ) ; end intmap-empty?
                               (regexp-quote #"\56\250\17\0")
                               (regexp-quote #"\56\250\17")
                           ) ; end if
          bs
    ) ; end test
    (test (vector im im
          ) ; end vector
          values
          (with-handlers ([exn:fail? exn-message
                          ] ; end exn:fail?
                         ) ; end handlers
            (hash-ref (linkl-bundle-table (zo-parse (open-input-bytes bs
                                                    ) ; end open-input-bytes
                                          ) ; end zo-parse
                      ) ; end linkl-bundle-table
                      'v
            ) ; end hash-ref
          ) ; end with-handlers
    ) ; end test
  ) ; end for
  ;; on BC, compiled quoted intmaps parse and re-marshal to the same value
  (unless (eq? 'chez-scheme (system-type 'vm
                            ) ; end system-type
          ) ; end eq?
    (for ([im (in-list ims
              ) ; end in-list
          ] ; end im
         ) ; end for clauses
      (define o (open-output-bytes
                ) ; end open-output-bytes
      ) ; end define
      (parameterize ([current-namespace (make-base-namespace
                                        ) ; end make-base-namespace
                     ] ; end current-namespace
                    ) ; end parameterize bindings
        (write (compile (list 'quote im
                        ) ; end list
               ) ; end compile
               o
        ) ; end write
      ) ; end parameterize
      ;; BC writes the literal in its intmap form
      (test #t regexp-match? (regexp-quote #"\56\250\17") (get-output-bytes o
                                                ) ; end get-output-bytes
      ) ; end test
      (define back
        (with-handlers ([exn:fail? exn-message
                        ] ; end exn:fail?
                       ) ; end handlers
          (define parsed (zo-parse (open-input-bytes (get-output-bytes o
                                                     ) ; end get-output-bytes
                                   ) ; end open-input-bytes
                         ) ; end zo-parse
          ) ; end define
          (parameterize ([current-namespace (make-base-namespace
                                            ) ; end make-base-namespace
                         ] ; end current-namespace
                         [read-accept-compiled #t]
                        ) ; end parameterize bindings
            (eval (read (open-input-bytes (zo-marshal parsed
                                          ) ; end zo-marshal
                        ) ; end open-input-bytes
                  ) ; end read
            ) ; end eval
          ) ; end parameterize
        ) ; end with-handlers
      ) ; end define
      (test im values back
      ) ; end test
    ) ; end for
  ) ; end unless
) ; end let

;; intmaps and their cursors are opaque on both VMs: no inspector that
;; Racket code can hold controls their types, so `struct?` is #f and
;; `struct->vector` shows no fields
(require (only-in '#%kernel core-intmap-cursor-start
         ) ; end only-in
) ; end require
(for ([v (list intmap-empty
               many
               (core-intmap-cursor-start many #f #f #f #t #t
               ) ; end core-intmap-cursor-start
         ) ; end list
      ] ; end v
     ) ; end for clauses
  (test #f struct? v
  ) ; end test
  (test 2 vector-length (struct->vector v
                        ) ; end struct->vector
  ) ; end test
) ; end for
(test '#(struct:core-intmap-node ...) struct->vector many
) ; end test
(test '#(struct:core-intmap-cursor ...) struct->vector (core-intmap-cursor-start many #f #f #f #t #t
                                                       ) ; end core-intmap-cursor-start
) ; end test
(parameterize ([current-inspector (make-inspector
                                   ) ; end make-inspector
                ] ; end current-inspector
               ) ; end parameterize bindings
  (test #f struct? many
  ) ; end test
) ; end parameterize
;; cursors have no equality of their own: two cursors at the same place
;; are different values
(test #f equal? (core-intmap-cursor-start many #f #f #f #t #t
                ) ; end core-intmap-cursor-start
      (core-intmap-cursor-start many #f #f #f #t #t
      ) ; end core-intmap-cursor-start
) ; end test

;; `read-syntax` gives each value of an `#intmap` literal syntax objects
;; inside, as for the same value read on its own: hash tables (values),
;; prefab structures, and pvectors included
(when intmap-literals?
(let* ([stx (read-syntax 'intmap-test
                         (open-input-string
                          "#intmap((1 . #hash((k . (x y)))) (2 . #s(pt (a) b)) (3 . #pvector((c))) (4 . #hashalw((a . 1))) (5 . #hasheqv((1 . 2))))"
                         ) ; end open-input-string
            ) ; end read-syntax
       ] ; end stx
       [im (syntax-e stx
           ) ; end syntax-e
       ] ; end im
       [val (lambda (k)
              (syntax-e (intmap-ref im k
                        ) ; end intmap-ref
              ) ; end syntax-e
            ) ; end lambda
       ] ; end val
      ) ; end let* args
  (test #t syntax? (hash-ref (val 1) 'k
                   ) ; end hash-ref
  ) ; end test
  (test #t syntax? (vector-ref (struct->vector (val 2)
                               ) ; end struct->vector
                               1
                   ) ; end vector-ref
  ) ; end test
  (test #t syntax? (pvector-ref (val 3) 0
                   ) ; end pvector-ref
  ) ; end test
  ;; the kind of a hash table is kept
  (test #t hash-equal-always? (val 4)
  ) ; end test
  (test #t hash-eqv? (val 5)
  ) ; end test
  (test (read (open-input-string
               "#intmap((1 . #hash((k . (x y)))) (2 . #s(pt (a) b)) (3 . #pvector((c))) (4 . #hashalw((a . 1))) (5 . #hasheqv((1 . 2))))"
              ) ; end open-input-string
        ) ; end read
        syntax->datum
        stx
  ) ; end test
) ; end let*
) ; end when

;; fasl: nested intmaps round-trip with their order, and a table whose
;; entries are cut off is an error
(when intmap-literals?
(let* ([im (read (open-input-string
                  (string-append
                   "#intmap((1 . #intmap((5 . a) (7 . b))) (3 . c)"
                   (apply string-append
                          (for/list ([i (in-range 10 400 3)
                                     ] ; end for/list clause
                                    ) ; end for/list clauses
                            (format " (~a . ~a)" i (* i i)
                            ) ; end format
                          ) ; end for/list
                   ) ; end apply
                   ")"
                  ) ; end string-append
                 ) ; end open-input-string
           ) ; end read
       ] ; end im
       [bs ((dynamic-require 'racket/fasl 's-exp->fasl
            ) ; end dynamic-require
            im
           ) ; end s-exp->fasl
       ] ; end bs
       [from-fasl (dynamic-require 'racket/fasl 'fasl->s-exp
                  ) ; end dynamic-require
       ] ; end from-fasl
      ) ; end let* args
  (test im from-fasl bs
  ) ; end test
  (test (intmap-range->list im #f #f
        ) ; end intmap-range->list
        intmap-range->list
        (from-fasl bs
        ) ; end from-fasl
        #f
        #f
  ) ; end test
  (err/rt-test (from-fasl (subbytes bs 0 (- (bytes-length bs) 3
                                         ) ; end -
                          ) ; end subbytes
               ) ; end from-fasl
               exn:fail:contract?
  ) ; end err/rt-test
) ; end let*
) ; end when
