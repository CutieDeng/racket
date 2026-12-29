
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

;; ---- graph references: `#n=` and `#n#` in `#intmap`, and `make-reader-graph`

(define (intmap-graph-read str)
  (parameterize ([read-accept-graph #t])
    (read (open-input-string str))))

;; every node of an intmap of any size, with values at the root, inside, and at the leaves
(for ([n (in-list '(1 2 3 10 1000))])
  (define ph (make-placeholder #f))
  (placeholder-set! ph 'done)
  (for ([at (in-list (list 0 (quotient n 2) (sub1 n)))])
    (define im (for/fold ([m intmap-empty]) ([i (in-range n)])
                 (intmap-set m i (if (= i at) ph (list i)))))
    (define r (make-reader-graph im))
    (test 'done intmap-ref r at)
    (test ph intmap-ref im at)          ; the argument is not changed
    (test n intmap-count r)
    (for ([i (in-range n)] #:unless (= i at))
      (test #t eq? (intmap-ref im i) (intmap-ref r i)))
    ;; the result is a normal intmap
    (test 'new intmap-ref (intmap-set r at 'new) at)
    (test (sub1 n) intmap-count (intmap-remove r at))))
(let ([im (intmap 1 'a 2 (list 'b) (expt 2 100) "c")])
  (test im make-reader-graph im)
  (test #t eq? im (make-reader-graph im))
  (test #t eq? intmap-empty (make-reader-graph intmap-empty)))
;; a cycle through a mutable value, and one intmap at two places
(let* ([b (box #f)] [ph (make-placeholder #f)] [im (intmap 1 b 2 ph)])
  (set-box! b im)
  (placeholder-set! ph im)
  (define r (make-reader-graph (list im im)))
  (test #t eq? (car r) (cadr r))
  (test #t eq? (car r) (intmap-ref (car r) 2))
  (test #t eq? (car r) (unbox (intmap-ref (car r) 1))))
;; resolving the first value allocates enough for collections that move the unfinished result to an
;; older generation before its fields are set
(let* ([ph (make-placeholder #f)]
       [val (make-placeholder #f)]
       [im (intmap 1 (for/list ([i (in-range 300000)]) (list i val)) 2 ph 3 (list val))])
  (placeholder-set! ph (vector im))
  (placeholder-set! val 'v)
  (define r (make-reader-graph im))
  (collect-garbage 'minor)
  (collect-garbage 'minor)
  (test #t eq? r (vector-ref (intmap-ref r 2) 0))
  (test '(v) intmap-ref r 3)
  (test '(299999 v) list-ref (intmap-ref r 1) 299999)
  (collect-garbage)
  (test '(v) intmap-ref (vector-ref (intmap-ref r 2) 0) 3))

(when intmap-literals?
  (let ([r (intmap-graph-read "(#0=(a) #intmap((1 . #0#) (2 . (x #0#))))")])
    (test '(a) car r)
    (test #t eq? (car r) (intmap-ref (cadr r) 1))
    (test #t eq? (car r) (cadr (intmap-ref (cadr r) 2))))
  (let ([r (intmap-graph-read "#0=#intmap((1 . #&#0#) (2 . b))")])
    (test #t eq? r (unbox (intmap-ref r 1)))
    ;; write and read back
    (define o (open-output-string))
    (parameterize ([print-graph #t]) (write r o))
    (define r2 (intmap-graph-read (get-output-string o)))
    (test #t eq? r2 (unbox (intmap-ref r2 1)))
    (test 'b intmap-ref r2 2))
  ;; directly, without a mutable value
  (let ([r (intmap-graph-read "#0=#intmap((1 . #0#))")])
    (test #t eq? r (intmap-ref r 1)))
  ;; a reference to a definition that comes later in the intmap's own values
  (let ([r (intmap-graph-read "#intmap((1 . #0=(a)) (2 . #0#))")])
    (test #t eq? (intmap-ref r 1) (intmap-ref r 2)))
  (let ([r (intmap-graph-read "(#0=#intmap((1 . x)) #pvector(#0#) #hash((k . #0#)) #intmap((5 . #0#)))")])
    (test #t eq? (car r) (intmap-ref (cadddr r) 5))
    (test #t eq? (car r) (hash-ref (caddr r) 'k)))
  ;; placeholders that lead only to each other
  (for ([str (in-list '("#0=#1=#0#" "#intmap((1 . #0=#1=#0#))" "#intmap((#0=#1=#0# . 1))"
                        "(#0=#1=#2=#1#)" "#hash((1 . #0=#1=#0#))"))])
    (err/rt-test (intmap-graph-read str) exn:fail?))
  ;; keys
  (test (list 5 (intmap 5 1)) intmap-graph-read "(#0=5 #intmap((#0# . 1)))")
  (test (intmap 5 5) intmap-graph-read "#intmap((#0=5 . #0#))")
  (test (list 5 (intmap 4 'a 5 'b 6 'c)) intmap-graph-read "(#0=5 #intmap((4 . a) (#0# . b) (6 . c)))")
  (test (list 5 5 (intmap 5 1)) intmap-graph-read "(#0=5 #1=#0# #intmap((#1# . 1)))")
  (for ([str (in-list '("(#0=5 #intmap((6 . a) (#0# . b)))"         ; not increasing
                        "(#0=5 #intmap((#0# . a) (#0# . b)))"       ; duplicate
                        "(#0=x #intmap((#0# . 1)))"                 ; not an integer
                        "#0=#intmap((#0# . 1))"                     ; not known yet
                        "#0=#intmap(#0#)"))])
    (err/rt-test (intmap-graph-read str) exn:fail:read?))
  (parameterize ([read-accept-intmap-unordered #t])
    (test (list 5 (intmap 5 'b 6 'a)) intmap-graph-read "(#0=5 #intmap((6 . a) (#0# . b)))")))

;; ---------------------------------------------------------------------------
;; Randomized comparison of the runtime's intmap and of the pure-Racket
;; implementation with a sorted association list. The seed is fixed, the keys
;; include both ends of the fixnum range and bignums, and each step checks
;; every observer. The result is #f, or a description of the first difference.

(require racket/list
         (only-in racket/fixnum most-positive-fixnum most-negative-fixnum)
         (only-in racket/fasl s-exp->fasl fasl->s-exp))

(define (intmap-differential impl seed rounds steps literals?)
  (define (op name) (hash-ref impl name))
  (define MF (most-positive-fixnum))
  (define mf (most-negative-fixnum))
  (define special (list 0 1 -1 MF (sub1 MF) (add1 MF) mf (add1 mf) (sub1 mf)
                        (expt 2 64) (- (expt 2 64)) (add1 (expt 2 64)) (expt 2 100) (- (expt 2 100))))
  (define g (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator g])
    (random-seed seed)
    (let/ec return
      (define last-op #f)
      (define (check what got want)
        (unless (equal? got want)
          (return (list 'seed seed 'op last-op what 'got got 'want want))))
      (for ([round rounds])
        ;; narrow key ranges give many hits, wide ones give large maps
        (define width (list-ref '(8 40 1000) (random 3)))
        (define (random-key)
          (if (zero? (random 4))
              (list-ref special (random (length special)))
              (- (random (* 2 width)) width)))
        (define (alist-set l k v)
          (let loop ([l l])
            (cond
              [(or (null? l) (< k (caar l))) (cons (cons k v) l)]
              [(= k (caar l)) (cons (cons k v) (cdr l))]
              [else (cons (car l) (loop (cdr l)))])))
        (define (alist-remove l k) (filter (lambda (p) (not (= (car p) k))) l))
        (for/fold ([m (op 'empty)] [l '()] #:result (void)) ([step steps])
          (define k (random-key))
          (define old (assv k l))
          ;; sometimes a value that is equal? but not eq? to the old one
          (define v (if (and old (zero? (random 2))) (list (cadr old)) (list (random 10))))
          (define r (list 'r))
          (define kind (random 12))
          (set! last-op (list 'round round 'step step 'kind kind 'key k))
          (define (conditional name m2 done? l2 want-done?)
            (check name done? want-done?)
            (unless want-done? (check (list name 'eq?) (eq? m m2) #t))
            (values m2 (if want-done? l2 l)))
          (define-values (m2 l2)
            (case kind
              [(0 1 2 3) (values ((op 'set) m k v) (alist-set l k v))]
              [(4 5) (values ((op 'remove) m k) (alist-remove l k))]
              [(6) (define new (if old (cons 'x (cdr old)) '(new)))
                   (values ((op 'update) m k
                                         (lambda () (and (not old) new))
                                         (lambda (v) (and old (eq? v (cdr old)) new)))
                           (alist-set l k new))]
              [(7) (let-values ([(m2 done?) ((op 'set/absent) m k v)])
                     (conditional 'set/absent m2 done? (alist-set l k v) (not old)))]
              [(8) (let-values ([(m2 done?) ((op 'replace) m k v)])
                     (conditional 'replace m2 done? (alist-set l k v) (and old #t)))]
              [(9) (let*-values ([(expected) (if (and old (zero? (random 2))) (cdr old) v)]
                                 [(m2 done?) ((op 'replace/eq) m k expected r)])
                     (conditional 'replace/eq m2 done? (alist-set l k r)
                                  (and old (eq? (cdr old) expected))))]
              [(10) (let-values ([(m2 done?) ((op 'replace/equal) m k v r)])
                      (conditional 'replace/equal m2 done? (alist-set l k r)
                                   (and old (equal? (cdr old) v))))]
              [else (let*-values ([(name) (if (zero? (random 2)) 'remove/eq 'remove/equal)]
                                  [(m2 done?) ((op name) m k v)])
                      (conditional name m2 done? (alist-remove l k)
                                   (and old (if (eq? name 'remove/eq)
                                                (eq? (cdr old) v)
                                                (equal? (cdr old) v)))))]))
          (define q (random-key))
          (define q2 (random-key))
          (define lo (min q q2))
          (define hi (max q q2))
          (check 'old-version ((op 'range->list) m #f #f #t #t) l)
          (check 'content ((op 'range->list) m2 #f #f #t #t) l2)
          (check 'count ((op 'count) m2) (length l2))
          (check 'empty? ((op 'empty?) m2) (null? l2))
          (check 'ref ((op 'ref) m2 q 'none) (let ([p (assv q l2)]) (if p (cdr p) 'none)))
          (check 'identity (for/and ([p (in-list l2)]) (eq? (cdr p) ((op 'ref) m2 (car p)))) #t)
          (check 'has-key? ((op 'has-key?) m2 q) (and (assv q l2) #t))
          (check 'min ((op 'min-entry) m2 #f) (and (pair? l2) (first l2)))
          (check 'max ((op 'max-entry) m2 #f) (and (pair? l2) (last l2)))
          (for ([name (in-list '(entry< entry<= entry> entry>=))]
                [compare (in-list (list < <= > >=))])
            (define candidates (filter (lambda (p) (compare (car p) q)) l2))
            (check name ((op name) m2 q 'none)
                   (cond
                     [(null? candidates) 'none]
                     [(memq name '(entry< entry<=)) (last candidates)]
                     [else (first candidates)])))
          (for* ([lo (in-list (list lo #f))]
                 [hi (in-list (list hi #f))]
                 [in-lo? (in-list '(#t #f))]
                 [in-hi? (in-list '(#t #f))])
            (check (list 'range->list lo hi in-lo? in-hi?)
                   ((op 'range->list) m2 lo hi in-lo? in-hi?)
                   (filter (lambda (p)
                             (and (or (not lo) ((if in-lo? >= >) (car p) lo))
                                  (or (not hi) ((if in-hi? <= <) (car p) hi))))
                           l2)))
          (define half-open (filter (lambda (p) (and (>= (car p) lo) (< (car p) hi))) l2))
          (for ([reverse? (in-list '(#f #t))])
            (define (maybe-reverse l) (if reverse? (reverse l) l))
            (check 'in-intmap
                   (for/list ([(k v) ((op 'in-intmap) m2 #:reverse? reverse?)]) (cons k v))
                   (maybe-reverse l2))
            (check 'in-intmap-keys
                   (for/list ([k ((op 'in-intmap-keys) m2 #:reverse? reverse?)]) k)
                   (maybe-reverse (map car l2)))
            (check 'in-intmap-range
                   (for/list ([(k v) ((op 'in-intmap-range) m2 lo hi #:reverse? reverse?)]) (cons k v))
                   (maybe-reverse half-open))
            (check 'in-intmap-range-values
                   (for/list ([v ((op 'in-intmap-range-values) m2 lo hi #:reverse? reverse?)]) v)
                   (maybe-reverse (map cdr half-open))))
          ;; the same content, built in one step
          (define built ((op 'sorted-list->intmap) l2))
          (check 'equal? (equal? built m2) #t)
          (check 'equal-hash (equal-hash-code built) (equal-hash-code m2))
          (check 'not-equal? (equal? m m2) (equal? l l2))
          (when literals?
            (check 'fasl (equal? (fasl->s-exp (s-exp->fasl m2)) m2) #t)
            (check 'literal
                   (equal? m2 (read (open-input-string
                                     (let ([o (open-output-string)]) (write m2 o) (get-output-string o)))))
                   #t))
          (values m2 l2)))
      #f)))

(define intmap-implementation
  (hash 'empty intmap-empty 'empty? intmap-empty? 'count intmap-count
        'ref intmap-ref 'has-key? intmap-has-key?
        'set intmap-set 'remove intmap-remove 'update intmap-update
        'set/absent intmap-set/absent 'replace intmap-replace
        'replace/eq intmap-replace/eq 'replace/equal intmap-replace/equal
        'remove/eq intmap-remove/eq 'remove/equal intmap-remove/equal
        'entry< intmap-entry< 'entry<= intmap-entry<= 'entry> intmap-entry> 'entry>= intmap-entry>=
        'min-entry intmap-min-entry 'max-entry intmap-max-entry
        'range->list intmap-range->list
        'in-intmap (lambda (m #:reverse? r?) (in-intmap m #:reverse? r?))
        'in-intmap-keys (lambda (m #:reverse? r?) (in-intmap-keys m #:reverse? r?))
        'in-intmap-range (lambda (m lo hi #:reverse? r?) (in-intmap-range m lo hi #:reverse? r?))
        'in-intmap-range-values
        (lambda (m lo hi #:reverse? r?) (in-intmap-range-values m lo hi #:reverse? r?))
        'sorted-list->intmap sorted-list->intmap))

(define fallback-intmap-implementation
  (for/hash ([name (in-hash-keys intmap-implementation)])
    (define s (symbol->string name))
    (define full (cond
                   [(regexp-match? #rx"intmap" s) name]
                   [else (string->symbol (string-append "intmap-" s))]))
    (values name (dynamic-require 'racket/private/intmap full))))

(for ([seed (in-list '(1 2 3 4))])
  (test #f intmap-differential intmap-implementation seed 40 60 intmap-literals?)
  (test #f intmap-differential fallback-intmap-implementation seed 40 60 #f))

(report-errs)
