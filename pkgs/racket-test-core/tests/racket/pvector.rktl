
(load-relative "loadtest.rktl"
) ; end load-relative

(Section 'pvector
) ; end Section

(require racket/list
         racket/match
         racket/pretty
         racket/pvector
         racket/sequence
         (prefix-in raw: racket/private/pvector-runtime-adapter
         ) ; end prefix-in
) ; end require

(define (def-id def
                ) ; end def-id
  (car def
  ) ; end car
) ; end define

(define (def-val def
                 ) ; end def-val
  (cadr def
  ) ; end cadr
) ; end define

(define (literal-root datum
                      ) ; end literal-root
  (car datum
  ) ; end car
) ; end define

(define (literal-defs datum
                      ) ; end literal-defs
  (cadr datum
  ) ; end cadr
) ; end define

(define (variant-refs val
                      ) ; end variant-refs
  (match val
    [`(Single ,node-id) (list node-id
                        ) ; end list
    ]
    [`(Digit ,_ ,node-ids ...) node-ids
    ]
    [`(Node ,_ ,node-ids ...) node-ids
    ]
    [`(Deep/val ,_ ,left-id ,right-id ,inner-id)
     (if (eq? inner-id 'Empty
         ) ; end eq?
         (list left-id right-id
         ) ; end list
         (list left-id right-id inner-id
         ) ; end list
     ) ; end if
    ]
    [`(Deep ,_ ,left-id ,right-id ,inner-id)
     (if (eq? inner-id 'Empty
         ) ; end eq?
         (list left-id right-id
         ) ; end list
         (list left-id right-id inner-id
         ) ; end list
     ) ; end if
    ]
    [_ null
    ]
  ) ; end match
) ; end define

(define (dense-ascending-defs? defs
                               ) ; end dense-ascending-defs?
  (let loop ([defs defs
             ] ; end defs
             [id 0
             ] ; end id
            ) ; end loop args
    (cond
      [(null? defs) #t
      ]
      [(equal? (def-id (car defs
                       ) ; end car
               ) ; end def-id
               id
       ) ; end equal?
       (loop (cdr defs
             ) ; end cdr
             (add1 id
             ) ; end add1
       ) ; end loop
      ]
      [else #f
      ]
    ) ; end cond
  ) ; end let
) ; end define

(define (forward-refs-ok? defs
                          ) ; end forward-refs-ok?
  (for/and ([def (in-list defs
                    ) ; end in-list
             ] ; end def
            ) ; end for/and clauses
    (define id (def-id def
               ) ; end def-id
    ) ; end define
    (for/and ([ref-id (in-list (variant-refs (def-val def
                                             ) ; end def-val
                               ) ; end variant-refs
                         ) ; end in-list
               ] ; end ref-id
              ) ; end for/and clauses
      (and (exact-nonnegative-integer? ref-id
           ) ; end exact-nonnegative-integer?
           (< ref-id id
           ) ; end <
      ) ; end and
    ) ; end for/and
  ) ; end for/and
) ; end define

(define (leaf-node2-def? def
                         ) ; end leaf-node2-def? args
  (match (def-val def
         ) ; end def-val
    [`(Node/val 2 ,_ ,_) #t
    ]
    [_ #f
    ]
  ) ; end match
) ; end define

(define (defs-ref defs id
                  ) ; end defs-ref args
  (for/or ([def (in-list defs
                   ) ; end in-list
            ] ; end def
           ) ; end for/or clauses
    (and (equal? (def-id def
                 ) ; end def-id
                 id
         ) ; end equal?
         (def-val def
         ) ; end def-val
    ) ; end and
  ) ; end for/or
) ; end define

(define (single-internal-node-def? defs def
                                   ) ; end single-internal-node-def? args
  (match (def-val def
         ) ; end def-val
    [`(Single ,node-id)
     (match (defs-ref defs node-id
            ) ; end defs-ref
       [`(Node ,_ ,_ ...) #t
       ]
       [_ #f
       ]
     ) ; end match
    ]
    [_ #f
    ]
  ) ; end match
) ; end define

(define (bulk-shape-summary n
                            ) ; end bulk-shape-summary args
  (define stats (raw:pvector-shape-stats (list->pvector (range n
                                                        ) ; end range
                                         ) ; end list->pvector
                ) ; end raw:pvector-shape-stats
  ) ; end define
  (list n
        (hash-ref stats 'prefix-length
        ) ; end hash-ref
        (hash-ref stats 'suffix-length
        ) ; end hash-ref
        (hash-ref stats 'middle-measure
        ) ; end hash-ref
  ) ; end list
) ; end define

(define (literal-tree-shape-ok? n
                                ) ; end literal-tree-shape-ok? args
  (define datum (pvector->literal-datum (list->pvector (range n
                                                       ) ; end range
                                        ) ; end list->pvector
                ) ; end pvector->literal-datum
  ) ; end define
  (define defs (literal-defs datum
               ) ; end literal-defs
  ) ; end define
  (and (equal? (range n
               ) ; end range
               (literal-datum->list datum
               ) ; end literal-datum->list
       ) ; end equal?
       (dense-ascending-defs? defs
       ) ; end dense-ascending-defs?
       (forward-refs-ok? defs
       ) ; end forward-refs-ok?
       (not (ormap leaf-node2-def? defs
            ) ; end ormap
       ) ; end not
       (literal-levels-ok? datum
       ) ; end literal-levels-ok?
  ) ; end and
) ; end define

;; the finger-tree invariants of a raw literal: a node's children and a
;; digit's nodes sit at one level, and a Deep's inner tree holds nodes
;; one level above its digits; returns the level of the root
(define (literal-levels-ok? datum
                            ) ; end literal-levels-ok? args
  (define table (make-hasheqv
                ) ; end make-hasheqv
  ) ; end define
  (for ([def (in-list (literal-defs datum
                      ) ; end literal-defs
             ) ; end in-list
        ] ; end def
       ) ; end for clauses
    (hash-set! table (def-id def
                     ) ; end def-id
               (def-val def
               ) ; end def-val
    ) ; end hash-set!
  ) ; end for
  (define (uniform ids
                   ) ; end uniform args
    (define levels (map level-of ids
                   ) ; end map
    ) ; end define
    (and (pair? levels
         ) ; end pair?
         (andmap (lambda (l
                         ) ; end l
                   (equal? l (car levels
                             ) ; end car
                   ) ; end equal?
                 ) ; end lambda
                 levels
         ) ; end andmap
         (car levels
         ) ; end car
    ) ; end and
  ) ; end define
  (define (level-of id
                    ) ; end level-of args
    (match (hash-ref table id
           ) ; end hash-ref
      [`(Single/val ,_) 0
      ]
      [`(Digit/val ,_ ,_ ...) 0
      ]
      [`(Node/val ,_ ,_ ...) 1
      ]
      [`(Single ,node-id) (level-of node-id
                          ) ; end level-of
      ]
      [`(Digit ,_ ,node-ids ...) (uniform node-ids
                                 ) ; end uniform
      ]
      [`(Node ,_ ,node-ids ...)
       (let ([l (uniform node-ids
                ) ; end uniform
             ] ; end l
            ) ; end bindings
         (and l (add1 l
                ) ; end add1
         ) ; end and
       ) ; end let
      ]
      [`(,(or 'Deep 'Deep/val) ,_ ,left ,right ,inner)
       (let ([l (level-of left
                ) ; end level-of
             ] ; end l
             [r (level-of right
                ) ; end level-of
             ] ; end r
            ) ; end bindings
         (and l
              (equal? l r
              ) ; end equal?
              (or (eq? inner 'Empty
                  ) ; end eq?
                  (equal? (level-of inner
                          ) ; end level-of
                          (add1 l
                          ) ; end add1
                  ) ; end equal?
              ) ; end or
              l
         ) ; end and
       ) ; end let
      ]
      [_ #f
      ]
    ) ; end match
  ) ; end define
  (and (not (eq? (literal-root datum
                 ) ; end literal-root
                 'Empty
            ) ; end eq?
       ) ; end not
       (level-of (literal-root datum
                 ) ; end literal-root
       ) ; end level-of
       #t
  ) ; end and
) ; end define

(define (literal-datum->list datum
                             ) ; end literal-datum->list
  (define table (make-hasheqv
                ) ; end make-hasheqv
  ) ; end define
  (define (id->list id
                    ) ; end id->list
    (if (eq? id 'Empty
        ) ; end eq?
        null
        (hash-ref table id
        ) ; end hash-ref
    ) ; end if
  ) ; end define
  (define (ids->list ids
                     ) ; end ids->list
    (apply append
           (map id->list ids
           ) ; end map
    ) ; end apply
  ) ; end define
  (define (val->list val
                     ) ; end val->list
    (match val
      [`(Single/val ,x) (list x
                        ) ; end list
      ]
      [`(Single ,node-id) (id->list node-id
                          ) ; end id->list
      ]
      [`(Digit/val ,_ ,xs ...) xs
      ]
      [`(Digit ,_ ,node-ids ...) (ids->list node-ids
                                  ) ; end ids->list
      ]
      [`(Node/val ,_ ,xs ...) xs
      ]
      [`(Node ,_ ,node-ids ...) (ids->list node-ids
                                ) ; end ids->list
      ]
      [`(Deep/val ,_ ,left-id ,right-id ,inner-id)
       (append (id->list left-id
               ) ; end id->list
               (id->list inner-id
               ) ; end id->list
               (id->list right-id
               ) ; end id->list
       ) ; end append
      ]
      [`(Deep ,_ ,left-id ,right-id ,inner-id)
       (append (id->list left-id
               ) ; end id->list
               (id->list inner-id
               ) ; end id->list
               (id->list right-id
               ) ; end id->list
       ) ; end append
      ]
    ) ; end match
  ) ; end define
  (for ([def (in-list (literal-defs datum
                       ) ; end literal-defs
                 ) ; end in-list
        ] ; end def
       ) ; end for clauses
    (hash-set! table
               (def-id def
               ) ; end def-id
               (val->list (def-val def
                          ) ; end def-val
               ) ; end val->list
    ) ; end hash-set!
  ) ; end for
  (id->list (literal-root datum
            ) ; end literal-root
  ) ; end id->list
) ; end define

(test #t pvector-literal-pool? (make-pvector-literal-pool
                               ) ; end make-pvector-literal-pool
) ; end test

(if (raw:pvector-runtime-adapter-literal-available?
    ) ; end raw:pvector-runtime-adapter-literal-available?
    (let ()
      (test '(Empty ()) pvector->literal-datum (pvector-empty
                                               ) ; end pvector-empty
      ) ; end test

      (test '(0 ((0 (Single/val a)))) pvector->literal-datum (pvector 'a
                                                              ) ; end pvector
      ) ; end test

      (test '(2 ((0 (Digit/val 1 a))
                 (1 (Digit/val 1 b))
                 (2 (Deep/val 2 0 1 Empty
                    ) ; end Deep/val
                 ) ; end 2
                ) ; end defs
             ) ; end datum
            pvector->literal-datum
            (pvector 'a 'b
            ) ; end pvector
      ) ; end test

      (test '((a b) #f)
            values
            (pvector->literal-datum (pvector 'a 'b
                                     ) ; end pvector
                                     #:mode 'expanded
            ) ; end pvector->literal-datum
      ) ; end test

      (define many (list->pvector (range 12
                                  ) ; end range
                   ) ; end list->pvector
      ) ; end define
      (define many-datum (pvector->literal-datum many
                         ) ; end pvector->literal-datum
      ) ; end define
      (define many-defs (literal-defs many-datum
                        ) ; end literal-defs
      ) ; end define
      (define many-tags (map (lambda (def
                                      ) ; end def
                               (car (def-val def
                                    ) ; end def-val
                               ) ; end car
                             ) ; end lambda
                             many-defs
                       ) ; end map
      ) ; end define

      (test (range 12
            ) ; end range
            literal-datum->list many-datum
      ) ; end test
      (test (range 12
            ) ; end range
            pvector->list
            (literal-datum->pvector many-datum
            ) ; end literal-datum->pvector
      ) ; end test
      (test #t dense-ascending-defs? many-defs
      ) ; end test
      (test #t forward-refs-ok? many-defs
      ) ; end test
      (test #t values (andmap (lambda (tag
                                      ) ; end tag
                                (and (memq tag many-tags
                                     ) ; end memq
                                     #t
                                ) ; end and
                              ) ; end lambda
                              '(Digit/val Node/val Digit Deep Deep/val
                                ) ; end quote
                       ) ; end andmap
      ) ; end test

      (define ten (list->pvector (range 10
                                 ) ; end range
                  ) ; end list->pvector
      ) ; end define
      (define ten-datum (pvector->literal-datum ten
                         ) ; end pvector->literal-datum
      ) ; end define
      (test (range 10
            ) ; end range
            literal-datum->list ten-datum
      ) ; end test
      (test #f
            values
            (ormap leaf-node2-def? (literal-defs ten-datum
                                    ) ; end literal-defs
            ) ; end ormap
      ) ; end test
      (test #f
            values
            (let ([defs (literal-defs ten-datum
                        ) ; end literal-defs
                  ] ; end defs
                 ) ; end let args
              (ormap (lambda (def
                              ) ; end def
                       (single-internal-node-def? defs def
                       ) ; end single-internal-node-def?
                     ) ; end lambda
                     defs
              ) ; end ormap
            ) ; end let
      ) ; end test
      (test '((9 3 3 3)
              (10 2 2 6)
              (11 3 2 6)
              (12 3 3 6)
              (25 2 2 21)
              (26 3 2 21)
              (27 3 3 21)
              (100 2 2 96))
            values
            (map bulk-shape-summary
                 '(9 10 11 12 25 26 27 100
                   ) ; end quote
            ) ; end map
      ) ; end test
      (test #t
            values
            (andmap literal-tree-shape-ok?
                    '(9 10 11 12 25 26 27 100
                      ) ; end quote
            ) ; end andmap
      ) ; end test

      (define pool (make-pvector-literal-pool
                   ) ; end make-pvector-literal-pool
      ) ; end define
      (define pooled-1 (pvector->literal-datum many pool
                       ) ; end pvector->literal-datum
      ) ; end define
      (define pooled-count (length (literal-defs pooled-1
                                    ) ; end literal-defs
                           ) ; end length
      ) ; end define
      (define pooled-2 (pvector->literal-datum many pool
                       ) ; end pvector->literal-datum
      ) ; end define
      (test (literal-root pooled-1
            ) ; end literal-root
            literal-root pooled-2
      ) ; end test
      (test pooled-count length (literal-defs pooled-2
                                ) ; end literal-defs
      ) ; end test

      (define group (pvectors->literal-datum (list many many
                                            ) ; end list
                                             (make-pvector-literal-pool
                                             ) ; end make-pvector-literal-pool
                    ) ; end pvectors->literal-datum
      ) ; end define
      (test (list (literal-root pooled-1
                  ) ; end literal-root
                  (literal-root pooled-1
                  ) ; end literal-root
            ) ; end list
            literal-root group
      ) ; end test
      (test pooled-count length (literal-defs group
                                ) ; end literal-defs
      ) ; end test

      (test #t values (regexp-match?
                       #rx"^#pvector"
                       (let ([out (open-output-string
                                  ) ; end open-output-string
                             ] ; end out
                            ) ; end let args
                         (write-pvector-literal (pvector 'a 'b
                                                ) ; end pvector
                                                out
                         ) ; end write-pvector-literal
                         (get-output-string out
                         ) ; end get-output-string
                       ) ; end let
                      ) ; end regexp-match?
      ) ; end test

      (test "#pvector((a b) #f)"
            values
            (let ([out (open-output-string
                       ) ; end open-output-string
                  ] ; end out
                 ) ; end let args
              (write-pvector-literal (pvector 'a 'b
                                     ) ; end pvector
                                     out
                                     #:mode 'expanded
              ) ; end write-pvector-literal
              (get-output-string out
              ) ; end get-output-string
            ) ; end let
      ) ; end test

      (test '(a b)
            pvector->list
            (read (open-input-string
                   (let ([out (open-output-string
                              ) ; end open-output-string
                         ] ; end out
                        ) ; end let args
                     (write (pvector 'a 'b
                            ) ; end pvector
                            out
                     ) ; end write
                     (get-output-string out
                     ) ; end get-output-string
                   ) ; end let
                  ) ; end open-input-string
            ) ; end read
      ) ; end test

      (test '(a b)
            pvector->list
            (read (open-input-string "#pvector((a b) #f)"
                  ) ; end open-input-string
            ) ; end read
      ) ; end test
      (test #t
            values
            (let ([in (open-input-string "#pvector((1 2 3 4) #f)"
                      ) ; end open-input-string
                 ] ; end in
                 ) ; end let args
              (read in
              ) ; end read
              (eof-object? (read in
                           ) ; end read
              ) ; end eof-object?
            ) ; end let
      ) ; end test

      (test (range 12
            ) ; end range
            pvector->list
            (read (open-input-string
                   (let ([out (open-output-string
                              ) ; end open-output-string
                         ] ; end out
                        ) ; end let args
                     (write-pvector-literal many out
                     ) ; end write-pvector-literal
                     (get-output-string out
                     ) ; end get-output-string
                   ) ; end let
                  ) ; end open-input-string
            ) ; end read
      ) ; end test

      (test (range 12
            ) ; end range
            pvector->list
            (read (open-input-string
                   (let ([out (open-output-string
                              ) ; end open-output-string
                         ] ; end out
                        ) ; end let args
                     (pretty-write many out
                     ) ; end pretty-write
                     (get-output-string out
                     ) ; end get-output-string
                   ) ; end let
                  ) ; end open-input-string
            ) ; end read
      ) ; end test

      (test (range 12
            ) ; end range
            pvector->list
            (read (open-input-string
                   (let ([out (open-output-string
                              ) ; end open-output-string
                         ] ; end out
                        ) ; end let args
                     (write-pvector-literal many out
                                            #:pretty? #t
                     ) ; end write-pvector-literal
                     (get-output-string out
                     ) ; end get-output-string
                   ) ; end let
                  ) ; end open-input-string
            ) ; end read
      ) ; end test

      (define (read-pvector-error-message s
                                          ) ; end read-pvector-error-message args
        (with-handlers ([exn:fail:read? exn-message
                        ] ; end exn:fail:read?
                       ) ; end with-handlers handlers
          (read (open-input-string s
                ) ; end open-input-string
          ) ; end read
          #f
        ) ; end with-handlers
      ) ; end define
      (define (read-after-pvector-error s
                                        ) ; end read-after-pvector-error args
        (let ([in (open-input-string s
                  ) ; end open-input-string
             ] ; end in
             ) ; end let args
          (with-handlers ([exn:fail:read? (lambda (e)
                                            (read in
                                            ) ; end read
                                          ) ; end lambda
                         ] ; end exn:fail:read?
                        ) ; end with-handlers handlers
            (read in
            ) ; end read
            'not-an-error
          ) ; end with-handlers
        ) ; end let
      ) ; end define
      (test 42
            values
            (read-after-pvector-error "#pv\"\"\n42"
            ) ; end read-after-pvector-error
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"`#pvector` forms not enabled"
             (parameterize ([read-accept-pvector #f
                            ] ; end read-accept-pvector
                           ) ; end parameterize args
               (read-pvector-error-message "#pvector((1) #f)"
               ) ; end read-pvector-error-message
             ) ; end parameterize
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"`#pvector` forms not enabled"
             (parameterize ([read-accept-pvector #f
                            ] ; end read-accept-pvector
                           ) ; end parameterize args
               (read-pvector-error-message
                "#pvector(0 ((0 (Single/val 1))))"
               ) ; end read-pvector-error-message
             ) ; end parameterize
            ) ; end regexp-match?
      ) ; end test
      (test 42
            values
            (parameterize ([read-accept-pvector #f
                           ] ; end read-accept-pvector
                          ) ; end parameterize args
              (read-after-pvector-error
               "#pvector((1) #f) \"leftover attack payload\"\n42"
              ) ; end read-after-pvector-error
            ) ; end parameterize
      ) ; end test
      (test '(1)
            pvector->list
            (parameterize ([read-accept-pvector-raw #f
                           ] ; end read-accept-pvector-raw
                          ) ; end parameterize args
              (read (open-input-string "#pvector((1) #f)"
                    ) ; end open-input-string
              ) ; end read
            ) ; end parameterize
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"`#pvector` raw literals not enabled"
             (parameterize ([read-accept-pvector-raw #f
                            ] ; end read-accept-pvector-raw
                           ) ; end parameterize args
               (read-pvector-error-message
                "#pvector(0 ((0 (Single/val 1))))"
               ) ; end read-pvector-error-message
             ) ; end parameterize
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"`#pvector` raw literals not enabled"
             (parameterize ([read-accept-pvector-raw #f
                            ] ; end read-accept-pvector-raw
                           ) ; end parameterize args
               (read-pvector-error-message
                "#pvector(0 ((0 (BadVariant 1))))"
               ) ; end read-pvector-error-message
             ) ; end parameterize
            ) ; end regexp-match?
      ) ; end test
      ;; under the readable-literal rules, `(1 #f)` matches neither the
      ;; expanded nor the raw shape, so it reads as a plain element list
      (test '(1 #f)
            pvector->list
            (parameterize ([read-accept-pvector-raw #f
                           ] ; end read-accept-pvector-raw
                          ) ; end parameterize args
              (read (open-input-string "#pvector(1 #f)"
                    ) ; end open-input-string
              ) ; end read
            ) ; end parameterize
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"expected `e` to continue `#pvector` after `#pv`"
             (read-pvector-error-message "#pv"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test '(1 #f)
            pvector->list
            (read (open-input-string "#pvector(1 #f)"
                  ) ; end open-input-string
            ) ; end read
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"obsolete definition variant: One/val; use Single/val"
             (read-pvector-error-message
              "#pvector(1 ([0 (One/val 1)] [1 (One/val 2)]))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"definition id must be dense and ascending: expected 0, got 2"
             (read-pvector-error-message
              "#pvector(2 ((2 (Deep/val 2 0 1 Empty)) (1 (Digit/val 1 b)) (0 (Digit/val 1 a))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test '(a b)
            pvector->list
            (read (open-input-string
                   "#pvector(2 (#:allow-forward-refs ((2 (Deep/val 2 0 1 Empty)) (1 (Digit/val 1 b)) (0 (Digit/val 1 a)))))"
                  ) ; end open-input-string
            ) ; end read
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"`#pvector` raw literals not enabled"
             (parameterize ([read-accept-pvector-raw #f
                            ] ; end read-accept-pvector-raw
                           ) ; end parameterize args
               (read-pvector-error-message
                "#pvector(2 (#:allow-forward-refs ((2 (Deep/val 2 0 1 Empty)) (1 (Digit/val 1 b)) (0 (Digit/val 1 a)))))"
               ) ; end read-pvector-error-message
             ) ; end parameterize
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"definition id must be dense and ascending: expected 0, got 1"
             (read-pvector-error-message
              "#pvector(0 ((1 (Single/val 1))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"invalid reference id: 0"
             (read-pvector-error-message
              "#pvector(0 ((0 (Single 0))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"cyclic reference id: 0"
             (read-pvector-error-message
              "#pvector(0 (#:allow-forward-refs ((0 (Single 0)))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"cyclic reference id: 0"
             (read-pvector-error-message
              "#pvector(0 (#:allow-forward-refs ((0 (Single 1)) (1 (Single 0)))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"duplicate definition id: 0"
             (read-pvector-error-message
              "#pvector(0 (#:allow-forward-refs ((0 (Single/val a)) (0 (Single/val b)))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"definition-value is not a proper list: #f"
             (read-pvector-error-message
              "#pvector(0 (#:allow-forward-refs ((0 #f))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
      ;; a datum that does not match the raw shape reads as a plain
      ;; element list under the readable-literal rules
      (test '(0 (#:allow-forward-refs))
            pvector->list
            (read (open-input-string "#pvector(0 (#:allow-forward-refs))"
                  ) ; end open-input-string
            ) ; end read
      ) ; end test
      (test #t values
            (regexp-match?
             #rx"Digit/val size mismatch: expected 1, got 999"
             (read-pvector-error-message
              "#pvector(0 ((0 (Digit/val 999 a))))"
             ) ; end read-pvector-error-message
            ) ; end regexp-match?
      ) ; end test
    ) ; end let
    (let ()
      (test '((a b) #f) pvector->literal-datum (pvector 'a 'b
                                               ) ; end pvector
      ) ; end test
    ) ; end let
) ; end if

(err/rt-test (pvector->literal-datum '(not a pvector
                                      ) ; end quote
              ) ; end pvector->literal-datum
             exn:fail:contract?
) ; end err/rt-test

(err/rt-test (pvector->literal-datum (pvector
                                     ) ; end pvector
                                      'not-a-pool
              ) ; end pvector->literal-datum
             exn:fail:contract?
) ; end err/rt-test

(err/rt-test (pvector->literal-datum (pvector
                                     ) ; end pvector
                                      #:mode 'not-a-mode
              ) ; end pvector->literal-datum
             exn:fail:contract?
) ; end err/rt-test

;; ---------- pvector-apply ----------

(arity-test pvector-apply 2 -1
) ; end arity-test

;; the pvector's elements become the trailing arguments
(test '() pvector-apply list (pvector
                             ) ; end pvector
) ; end test
(test '(1) pvector-apply list (pvector 1
                              ) ; end pvector
) ; end test
(test '(1 2) pvector-apply list (pvector 1 2
                                ) ; end pvector
) ; end test
(test '(1 2 3) pvector-apply list (pvector 1 2 3
                                  ) ; end pvector
) ; end test
(test '(1 2 3 4 5) pvector-apply list (pvector 1 2 3 4 5
                                      ) ; end pvector
) ; end test
(test 36 pvector-apply + (pvector 1 2 3 4 5 6 7 8
                          ) ; end pvector
) ; end test

;; leading arguments precede the elements
(test '(a) pvector-apply list 'a (pvector
                                 ) ; end pvector
) ; end test
(test '(a b 1 2) pvector-apply list 'a 'b (pvector 1 2
                                          ) ; end pvector
) ; end test
(test '(a b c d e f 1 2) pvector-apply list 'a 'b 'c 'd 'e 'f (pvector 1 2
                                                              ) ; end pvector
) ; end test

;; rest-argument and fixed-arity receivers
(test '(a b (1 2)) pvector-apply (lambda (x y . r) (list x y r
                                                   ) ; end list
                                 ) ; end lambda
                                 'a 'b (pvector 1 2
                                       ) ; end pvector
) ; end test
(test '(1 2 3) pvector-apply (lambda (x y z) (list x y z
                                             ) ; end list
                             ) ; end lambda
                             (pvector 1 2 3
                             ) ; end pvector
) ; end test

;; the same elements under different construction histories
(test '(0 1 2 3 4 5 6 7) pvector-apply list (list->pvector (build-list 8 values
                                                           ) ; end build-list
                                            ) ; end list->pvector
) ; end test
(test '(0 1 2 3 4 5 6 7) pvector-apply list (vector->pvector (build-vector 8 values
                                                             ) ; end build-vector
                                            ) ; end vector->pvector
) ; end test
(test '(0 1 2 3 4 5 6 7) pvector-apply list (pvector-append (pvector 0 1 2 3
                                                            ) ; end pvector
                                                            (pvector 4 5 6 7
                                                            ) ; end pvector
                                            ) ; end pvector-append
) ; end test
(test '(0 1 2 3 4 5 6 7)
      pvector-apply
      list
      (let loop ([pv (list->pvector (append (build-list 8 values
                                            ) ; end build-list
                                            (build-list 40 (lambda (i) 'junk
                                                           ) ; end lambda
                                            ) ; end build-list
                                    ) ; end append
                 ) ; end list->pvector
                 ] ; end pv
                 [k 40
                 ] ; end k
                ) ; end loop bindings
        (if (zero? k
            ) ; end zero?
            pv
            (let-values ([(v rest) (pvector-pop-right pv
                                   ) ; end pvector-pop-right
                         ] ; end binding
                        ) ; end let-values bindings
              (loop rest (sub1 k
                         ) ; end sub1
              ) ; end loop
            ) ; end let-values
        ) ; end if
      ) ; end let loop
) ; end test

;; sizes past the argument-register count and into the frame
(test 40 pvector-apply + (make-pvector 40 1
                         ) ; end make-pvector
) ; end test
(test 1000 pvector-apply + (make-pvector 1000 1
                           ) ; end make-pvector
) ; end test
(test 100000 pvector-apply + (make-pvector 100000 1
                             ) ; end make-pvector
) ; end test

;; type errors: the last argument must be a pvector, the first a procedure
(err/rt-test (pvector-apply 5 (pvector 1
                              ) ; end pvector
              ) ; end pvector-apply
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (pvector-apply + (vector 1 2
                              ) ; end vector
              ) ; end pvector-apply
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (pvector-apply + '(1 2
                              ) ; end quote
              ) ; end pvector-apply
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (pvector-apply + 1 2
              ) ; end pvector-apply
             exn:fail:contract?
) ; end err/rt-test

;; `apply` itself still rejects pvectors
(err/rt-test (apply + (pvector 1 2
                      ) ; end pvector
              ) ; end apply
             exn:fail:contract?
) ; end err/rt-test

;; ---------- pvector constructor in value position ----------
;; The constructor is a hand-coded entry, so `apply` and
;; `call-with-values` reach it natively for every argument count.

(test '() pvector->list (apply pvector '(
                                        ) ; end quote
                        ) ; end apply
) ; end test
(test '(1 2 3 4 5) pvector->list (apply pvector '(1 2 3 4 5
                                                 ) ; end quote
                                 ) ; end apply
) ; end test
(test 200 pvector-length (apply pvector (build-list 200 values
                                        ) ; end build-list
                         ) ; end apply
) ; end test
(test 100000 pvector-apply + (apply pvector (build-list 100000 (lambda (i) 1
                                                               ) ; end lambda
                                            ) ; end build-list
                             ) ; end apply
) ; end test
(test '(1 2 3 4 5 6) pvector->list (call-with-values (lambda () (values 1 2 3 4 5 6
                                                                ) ; end values
                                                     ) ; end lambda
                                                     pvector
                                   ) ; end call-with-values
) ; end test
(test '(1 1 1) map pvector-length (map pvector '(1 2 3
                                                ) ; end quote
                                  ) ; end map
) ; end test
(test #t procedure? pvector
) ; end test
(test 'pvector object-name pvector
) ; end test
;; the same value regardless of how the constructor was reached
(test #t equal? (pvector 1 2 3 4 5 6 7 8 9) (apply pvector '(1 2 3 4 5 6 7 8 9
                                                            ) ; end quote
                                            ) ; end apply
) ; end test

;; ---------- list-library-aligned combinators ----------

(test '(6 2 9 5 1 4 1 3) pvector->list (pvector-reverse (pvector 3 1 4 1 5 9 2 6
                                                        ) ; end pvector
                                       ) ; end pvector-reverse
) ; end test
(test #t pvector-empty? (pvector-reverse (pvector
                                         ) ; end pvector
                        ) ; end pvector-reverse
) ; end test
(test '(1 1 2 3 4 5 6 9) pvector->list (pvector-sort (pvector 3 1 4 1 5 9 2 6
                                                     ) ; end pvector
                                                     <
                                       ) ; end pvector-sort
) ; end test
(test '("a" "bb" "ccc") pvector->list (pvector-sort (pvector "bb" "a" "ccc"
                                                    ) ; end pvector
                                                    <
                                                    #:key string-length
                                      ) ; end pvector-sort
) ; end test
(test '(4 2 6) pvector->list (pvector-filter (pvector 3 1 4 1 5 9 2 6
                                             ) ; end pvector
                                             even?
                             ) ; end pvector-filter
) ; end test
(test '((4 2 6) (3 1 1 5 9))
      call-with-values
      (lambda () (pvector-partition (pvector 3 1 4 1 5 9 2 6
                                    ) ; end pvector
                                    even?
                 ) ; end pvector-partition
      ) ; end lambda
      (lambda (yes no) (list (pvector->list yes
                             ) ; end pvector->list
                             (pvector->list no
                             ) ; end pvector->list
                       ) ; end list
      ) ; end lambda
) ; end test
(test 5 pvector-count (pvector 3 1 4 1 5 9 2 6
                      ) ; end pvector
                      odd?
) ; end test
(test #t pvector-andmap (pvector 1 2 3
                        ) ; end pvector
                        positive?
) ; end test
(test 30 pvector-andmap (pvector 1 2 3
                        ) ; end pvector
                        (lambda (x) (* x 10
                                    ) ; end *
                        ) ; end lambda
) ; end test
(test #t pvector-andmap (pvector
                        ) ; end pvector
                        odd?
) ; end test
(test 400 pvector-ormap (pvector 3 1 4
                        ) ; end pvector
                        (lambda (x) (and (even? x
                                         ) ; end even?
                                         (* x 100
                                         ) ; end *
                                    ) ; end and
                        ) ; end lambda
) ; end test
(test #f pvector-ormap (pvector 3 1 5
                       ) ; end pvector
                       even?
) ; end test
(test '(3 2 1) pvector-fold-left (pvector 1 2 3
                                 ) ; end pvector
                                 '()
                                 (lambda (acc x) (cons x acc
                                                 ) ; end cons
                                 ) ; end lambda
) ; end test
(test '(1 2 3) pvector-fold-right (pvector 1 2 3
                                  ) ; end pvector
                                  '()
                                  cons
) ; end test
(test 1 pvector-member (pvector "a" "b" "c"
                       ) ; end pvector
                       "b"
) ; end test
(test #f pvector-member (pvector 1 2 3
                        ) ; end pvector
                        100
) ; end test
(test 1 pvector-memq (pvector 'a 'b
                     ) ; end pvector
                     'b
) ; end test
(test 1 pvector-memv (pvector 1.0 2.0
                     ) ; end pvector
                     2.0
) ; end test
;; a large pvector exercises the middle tree in every combinator
(let ((big (list->pvector (build-list 1000 values
                          ) ; end build-list
           ) ; end list->pvector
      )) ; end big
  (test 1000 pvector-length (pvector-reverse big
                            ) ; end pvector-reverse
  ) ; end test
  (test 0 pvector-ref (pvector-sort (pvector-reverse big
                                    ) ; end pvector-reverse
                                    <
                      ) ; end pvector-sort
                      0
  ) ; end test
  (test 500 pvector-count big even?
  ) ; end test
  (test 999 pvector-member big 999
  ) ; end test
) ; end let
(err/rt-test (pvector-reverse 5
              ) ; end pvector-reverse
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (pvector-sort 5 <
              ) ; end pvector-sort
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (pvector-member (pvector 1
                             ) ; end pvector
                             1
                             5
              ) ; end pvector-member
             exn:fail:contract?
) ; end err/rt-test

;; ---------- pvector-map over several pvectors ----------

(test '(11 22 33) pvector->list (pvector-map (pvector 1 2 3
                                             ) ; end pvector
                                             (pvector 10 20 30
                                             ) ; end pvector
                                             +
                                ) ; end pvector-map
) ; end test
(test '(111 222) pvector->list (pvector-map (pvector 1 2
                                            ) ; end pvector
                                            (pvector 10 20
                                            ) ; end pvector
                                            (pvector 100 200
                                            ) ; end pvector
                                            +
                               ) ; end pvector-map
) ; end test
(test '() pvector->list (pvector-map (pvector
                                     ) ; end pvector
                                     (pvector
                                     ) ; end pvector
                                     +
                        ) ; end pvector-map
) ; end test
(test 999000 pvector-fold-left (pvector-map (list->pvector (build-list 1000 values
                                                           ) ; end build-list
                                            ) ; end list->pvector
                                            (list->pvector (build-list 1000 values
                                                           ) ; end build-list
                                            ) ; end list->pvector
                                            +
                               ) ; end pvector-map
                               0
                               +
) ; end test
(err/rt-test (pvector-map (pvector 1 2
                          ) ; end pvector
                          (pvector 1
                          ) ; end pvector
                          +
              ) ; end pvector-map
             exn:fail:contract?
) ; end err/rt-test

;; ---------- procedure->pvector-rest ----------

(test '() (procedure->pvector-rest pvector->list)
) ; end test
(test '(1 2 3) (procedure->pvector-rest pvector->list) 1 2 3
) ; end test
(test '(1 2 3 4 5) apply (procedure->pvector-rest pvector->list) '(1 2 3 4 5
                                                                  ) ; end quote
) ; end test
(test 19900 apply (procedure->pvector-rest (lambda (pv) (pvector-fold-left pv 0 +
                                                        ) ; end pvector-fold-left
                                           ) ; end lambda
                  ) ; end procedure->pvector-rest
                  (build-list 200 values
                  ) ; end build-list
) ; end test
(test #t procedure-arity-includes? (procedure->pvector-rest pvector->list) 0
) ; end test
(err/rt-test (procedure->pvector-rest 5
              ) ; end procedure->pvector-rest
             exn:fail:contract?
) ; end err/rt-test
(err/rt-test (procedure->pvector-rest (lambda () 1
                                      ) ; end lambda
              ) ; end procedure->pvector-rest
             exn:fail:contract?
) ; end err/rt-test

;; ---------- place-channel messages ----------

(require racket/place
) ; end require

;; pvector place-message support lives in the CS thread layer; BC has
;; none, and a places-disabled BC build has no place-channel at all
(when (and (place-enabled?)
           (eq? 'chez-scheme (system-type 'vm))
      ) ; end and
(let-values ([(pch1 pch2) (place-channel
                          ) ; end place-channel
             ]
  ) ; end bindings
  ;; a pvector of immutable values passes through with its identity intact
  (let ([pv (pvector 1 2 3
            ) ; end pvector
           ]
    ) ; end bindings
    (place-channel-put pch1 pv
    ) ; end place-channel-put
    (test #t eq? pv (place-channel-get pch2
                    ) ; end place-channel-get
    ) ; end test
  ) ; end let
  ;; larger list->pvector tree
  (let ([pv (list->pvector (build-list 1000 values
                           ) ; end build-list
            ) ; end list->pvector
           ]
    ) ; end bindings
    (place-channel-put pch1 pv
    ) ; end place-channel-put
    (test #t eq? pv (place-channel-get pch2
                    ) ; end place-channel-get
    ) ; end test
  ) ; end let
  ;; append-built middle tree
  (let* ([half (list->pvector (build-list 600 values
                              ) ; end build-list
               ) ; end list->pvector
              ]
         [pv (pvector-append half half
             ) ; end pvector-append
            ]
    ) ; end bindings
    (place-channel-put pch1 pv
    ) ; end place-channel-put
    (test #t eq? pv (place-channel-get pch2
                    ) ; end place-channel-get
    ) ; end test
  ) ; end let*
  ;; nested pvectors and other immutable elements
  (let ([pv (pvector "apple" (pvector 1 2
                             ) ; end pvector
                     3.5 #\a 'sym
            ) ; end pvector
           ]
    ) ; end bindings
    (place-channel-put pch1 pv
    ) ; end place-channel-put
    (test #t eq? pv (place-channel-get pch2
                    ) ; end place-channel-get
    ) ; end test
  ) ; end let
  ;; empty pvector
  (let ([pv (pvector
            ) ; end pvector
           ]
    ) ; end bindings
    (place-channel-put pch1 pv
    ) ; end place-channel-put
    (test #t eq? pv (place-channel-get pch2
                    ) ; end place-channel-get
    ) ; end test
  ) ; end let
  ;; a pvector inside a message that is otherwise copied keeps its identity
  (let* ([pv (pvector 1 2 3
             ) ; end pvector
            ]
         [msg (list pv (string-copy "mutable"
                       ) ; end string-copy
              ) ; end list
             ]
    ) ; end bindings
    (place-channel-put pch1 msg
    ) ; end place-channel-put
    (let ([r (place-channel-get pch2
             ) ; end place-channel-get
            ]
      ) ; end bindings
      (test #t eq? pv (car r
                      ) ; end car
      ) ; end test
      (test "mutable" cadr r
      ) ; end test
    ) ; end let
  ) ; end let*
) ; end let-values
) ; end when place

;; predicate consistency with the put behavior
(test #t place-message-allowed? (pvector 1 2 3
                                ) ; end pvector
) ; end test
(test #t place-message-allowed? (pvector
                                ) ; end pvector
) ; end test
(test #t place-message-allowed? (pvector (vector->immutable-vector (vector 1
                                                                   ) ; end vector
                                         ) ; end vector->immutable-vector
                                ) ; end pvector
) ; end test
;; without OS-level places every message stays in one address space
;; and is allowed, as in place.rktl
(test (not (place-enabled?)) place-message-allowed? (pvector (string-copy "mutable"
                                         ) ; end string-copy
                                ) ; end pvector
) ; end test
(test (not (place-enabled?)) place-message-allowed? (pvector (vector 1
                                         ) ; end vector
                                ) ; end pvector
) ; end test

;; a pvector with a mutable element is refused by put
(err/rt-test (let-values ([(a b) (place-channel
                                 ) ; end place-channel
                          ]
              ) ; end bindings
               (place-channel-put a (pvector (string-copy "mutable"
                                             ) ; end string-copy
                                    ) ; end pvector
               ) ; end place-channel-put
             ) ; end let-values
             exn:fail:contract?
) ; end err/rt-test

;; ---------- procedure->pvector-rest, host-procedure wrapper ----------

;; an applicable struct cannot take the host-procedure wrapper and must
;; still work through the fallback
(let ()
  (struct app (f) #:property prop:procedure (struct-field-index f
                             ) ; end struct-field-index
  ) ; end struct
  (let ([g (procedure->pvector-rest (app pvector->list
                                    ) ; end app
           ) ; end procedure->pvector-rest
          ]
    ) ; end bindings
    (test '(1 2 3) g 1 2 3
    ) ; end test
    (test #t procedure-arity-includes? g 0
    ) ; end test
  ) ; end let
) ; end let

;; a chaperoned procedure keeps its interposition through the wrapper
(let* ([hits 0]
       [g (procedure->pvector-rest (chaperone-procedure pvector->list
                                                        (lambda (pv) (set! hits (add1 hits
                                                                                ) ; end add1
                                                                     ) ; end set!
                                                                     pv
                                                        ) ; end lambda
                                   ) ; end chaperone-procedure
          ) ; end procedure->pvector-rest
         ]
  ) ; end bindings
  (test '(a b) g 'a 'b
  ) ; end test
  (test 1 'chaperone-hits hits
  ) ; end test
) ; end let*

;; wrapped result flows through tail positions and multiple shapes
(test 500500 'pvector-rest-sum
      (apply (procedure->pvector-rest (lambda (pv) (pvector-fold-left pv 0 +
                                                   ) ; end pvector-fold-left
                                      ) ; end lambda
             ) ; end procedure->pvector-rest
             (build-list 1000 add1
             ) ; end build-list
      ) ; end apply
) ; end test

;; ---------- non-host procedures through direct-call primitives ----------

;; keyword procedures and applicable structs must be applied through
;; extraction, not passed raw to hand-coded entries
(let ()
  (struct app (p) #:property prop:procedure (struct-field-index p
                             ) ; end struct-field-index
  ) ; end struct
  (define (kw x y #:s [s 10]) (+ x y s
                              ) ; end +
  ) ; end define kw
  (define (kw/required #:must k x) (list k x
                                   ) ; end list
  ) ; end define kw/required
  (test 13 pvector-apply kw (pvector 1 2
                            ) ; end pvector
  ) ; end test
  (test 4950 pvector-apply + (list->pvector (build-list 100 values
                                            ) ; end build-list
                             ) ; end list->pvector
  ) ; end test
  (test '(1 2 3) pvector-apply (app list) (pvector 1 2 3
                                          ) ; end pvector
  ) ; end test
  (test 500 'apply-appstruct-big
        (length (pvector-apply (app list) (list->pvector (build-list 500 values
                                                         ) ; end build-list
                                          ) ; end list->pvector
                ) ; end pvector-apply
        ) ; end length
  ) ; end test
  (err/rt-test (pvector-apply kw/required (pvector 1
                                          ) ; end pvector
               ) ; end pvector-apply
               exn:fail:contract?
  ) ; end err/rt-test
  (err/rt-test (pvector-apply (app (lambda (x) x
                                   ) ; end lambda
                              ) ; end app
                              (pvector 1 2 3
                              ) ; end pvector
               ) ; end pvector-apply
               exn:fail:contract?
  ) ; end err/rt-test
  (test '(2 3) pvector->list (pvector-map (pvector 1 2) (app add1
                                                        ) ; end app
                             ) ; end pvector-map
  ) ; end test
  (test 6 'for-each-appstruct
        (let ([n 0]
          ) ; end bindings
          (pvector-for-each (pvector 1 2 3) (app (lambda (x) (set! n (+ n x
                                                                      ) ; end +
                                                             ) ; end set!
                                                 ) ; end lambda
                                            ) ; end app
          ) ; end pvector-for-each
          n
        ) ; end let
  ) ; end test
  (test 6 pvector-fold-left (pvector 1 2 3) 0 (app +
                                              ) ; end app
  ) ; end test
  (test '(7 8) (procedure->pvector-rest (app pvector->list
                                        ) ; end app
               ) ; end procedure->pvector-rest
        7 8
  ) ; end test
  (test 42 'continuation-through-pvector-apply
        (call/cc (lambda (k) (pvector-apply k (pvector 42
                                              ) ; end pvector
                             ) ; end pvector-apply
                 ) ; end lambda
        ) ; end call/cc
  ) ; end test
) ; end let

;; ---------- error names use public operation names ----------

;; primitives report the public name, not an internal core-* name
(err/rt-test (pvector-length 5
              ) ; end pvector-length
             exn:fail:contract? #rx"^pvector-length:"
) ; end err/rt-test
(err/rt-test (pvector-ref 5 0
              ) ; end pvector-ref
             exn:fail:contract? #rx"^pvector-ref:"
) ; end err/rt-test
(err/rt-test (pvector-ref (pvector 1) 5
              ) ; end pvector-ref
             exn:fail? #rx"^pvector-ref:"
) ; end err/rt-test
(err/rt-test (pvector-first 5
              ) ; end pvector-first
             exn:fail:contract? #rx"^pvector-first:"
) ; end err/rt-test
(err/rt-test (pvector-first (pvector
                            ) ; end pvector
              ) ; end pvector-first
             exn:fail? #rx"^pvector-first:"
) ; end err/rt-test
(err/rt-test (pvector-last (pvector
                           ) ; end pvector
              ) ; end pvector-last
             exn:fail? #rx"^pvector-last:"
) ; end err/rt-test
(err/rt-test (pvector-map 5 add1
              ) ; end pvector-map
             exn:fail:contract? #rx"^pvector-map:"
) ; end err/rt-test
(err/rt-test (pvector->list 5
              ) ; end pvector->list
             exn:fail:contract? #rx"^pvector->list:"
) ; end err/rt-test
(err/rt-test (pvector->vector 5
              ) ; end pvector->vector
             exn:fail:contract? #rx"^pvector->vector:"
) ; end err/rt-test
;; derived operations validate at their own entry
(err/rt-test (pvector-reverse 5
              ) ; end pvector-reverse
             exn:fail:contract? #rx"^pvector-reverse:"
) ; end err/rt-test
(err/rt-test (pvector-sort 5 <
              ) ; end pvector-sort
             exn:fail:contract? #rx"^pvector-sort:"
) ; end err/rt-test
(err/rt-test (pvector-fold-right 5 0 +
              ) ; end pvector-fold-right
             exn:fail:contract? #rx"^pvector-fold-right:"
) ; end err/rt-test
(err/rt-test (pvector-filter 5 odd?
              ) ; end pvector-filter
             exn:fail:contract? #rx"^pvector-filter:"
) ; end err/rt-test
(err/rt-test (pvector-count 5 odd?
              ) ; end pvector-count
             exn:fail:contract? #rx"^pvector-count:"
) ; end err/rt-test
(err/rt-test (pvector-member 5 1
              ) ; end pvector-member
             exn:fail:contract? #rx"^pvector-member:"
) ; end err/rt-test
(err/rt-test (pvector-andmap 5 odd?
              ) ; end pvector-andmap
             exn:fail:contract? #rx"^pvector-andmap:"
) ; end err/rt-test
(err/rt-test (pvector-empty? 5
              ) ; end pvector-empty?
             exn:fail:contract? #rx"^pvector-empty[?]:"
) ; end err/rt-test
(test #t pvector-empty? (pvector
                        ) ; end pvector
) ; end test
(test #f pvector-empty? (pvector 1
                        ) ; end pvector
) ; end test
;; the match pattern for an empty pvector still fails (not raises) on
;; a non-pvector value
(test 'no 'match-empty-pattern-non-pvector
      (match 5
        [(pvector) 'yes
        ] ; end clause
        [_ 'no
        ] ; end clause
      ) ; end match
) ; end test

;; ---------- pvector-keyword-apply ----------

(let ()
  (define (f x y #:s [s 10] #:t [t 0]) (list x y s t
                                       ) ; end list
  ) ; end define f
  (define (g #:must k x) (list k x
                          ) ; end list
  ) ; end define g
  (test '(1 2 10 0) pvector-keyword-apply f '() '() (pvector 1 2
                                                    ) ; end pvector
  ) ; end test
  (test '(1 2 5 0) pvector-keyword-apply f '(#:s) '(5) (pvector 1 2
                                                       ) ; end pvector
  ) ; end test
  (test '(1 2 5 7) pvector-keyword-apply f '(#:s #:t) '(5 7) (pvector 1 2
                                                              ) ; end pvector
  ) ; end test
  ;; leading by-position arguments before the pvector
  (test '(1 2 5 0) pvector-keyword-apply f '(#:s) '(5) 1 (pvector 2
                                                         ) ; end pvector
  ) ; end test
  (test '(1 2 5 0) pvector-keyword-apply f '(#:s) '(5) 1 2 (pvector
                                                           ) ; end pvector
  ) ; end test
  ;; required keyword supplied / missing
  (test '(9 1) pvector-keyword-apply g '(#:must) '(9) (pvector 1
                                                      ) ; end pvector
  ) ; end test
  (err/rt-test (pvector-keyword-apply g '() '() (pvector 1
                                                ) ; end pvector
               ) ; end pvector-keyword-apply
               exn:fail:contract?
  ) ; end err/rt-test
  ;; a plain procedure refuses keywords with a proper error
  (err/rt-test (pvector-keyword-apply car '(#:s) '(5) (pvector 1
                                                      ) ; end pvector
               ) ; end pvector-keyword-apply
               exn:fail:contract?
  ) ; end err/rt-test
  ;; large sequence stays correct
  (test 500500 'kw-apply-large
        (pvector-keyword-apply (lambda args (apply + args
                                            ) ; end apply
                               ) ; end lambda
                               '() '()
                               (list->pvector (build-list 1000 add1
                                              ) ; end build-list
                               ) ; end list->pvector
        ) ; end pvector-keyword-apply
  ) ; end test
  ;; validation carries this operation's name
  (err/rt-test (pvector-keyword-apply 5 '() '() (pvector
                                                ) ; end pvector
               ) ; end pvector-keyword-apply
               exn:fail:contract? #rx"^pvector-keyword-apply:"
  ) ; end err/rt-test
  (err/rt-test (pvector-keyword-apply f '(#:t #:s) '(1 2) (pvector
                                                          ) ; end pvector
               ) ; end pvector-keyword-apply
               exn:fail:contract? #rx"^pvector-keyword-apply:"
  ) ; end err/rt-test
  (err/rt-test (pvector-keyword-apply f '(#:s) '(1 2) (pvector
                                                      ) ; end pvector
               ) ; end pvector-keyword-apply
               exn:fail:contract? #rx"^pvector-keyword-apply:"
  ) ; end err/rt-test
  (err/rt-test (pvector-keyword-apply f '(#:s) '(5) '(1 2
                                                     ) ; end quoted list
               ) ; end pvector-keyword-apply
               exn:fail:contract? #rx"^pvector-keyword-apply:"
  ) ; end err/rt-test
) ; end let

;; ---------- structural map and reverse ----------

;; map calls the procedure left-to-right (observable order)
(test '(0 1 2 3 4 5 6 7 8 9) 'map-call-order
      (let ([order '()
            ] ; end binding
        ) ; end bindings
        (pvector-map (list->pvector (build-list 10 values
                                    ) ; end build-list
                     ) ; end list->pvector
                     (lambda (x) (set! order (cons x order
                                             ) ; end cons
                                  ) ; end set!
                                  x
                     ) ; end lambda
        ) ; end pvector-map
        (reverse order
        ) ; end reverse
      ) ; end let
) ; end test
;; reverse agrees with the list reverse across construction shapes
(let ([shapes (list (pvector
                    ) ; end pvector
                    (pvector 1
                    ) ; end pvector
                    (pvector 1 2 3 4 5
                    ) ; end pvector
                    (list->pvector (build-list 1000 values
                                   ) ; end build-list
                    ) ; end list->pvector
                    (let ([h (list->pvector (build-list 600 values
                                            ) ; end build-list
                             ) ; end list->pvector
                            ]
                      ) ; end bindings
                      (pvector-append h h
                      ) ; end pvector-append
                    ) ; end let
              ) ; end list
      ]
  ) ; end bindings
  (for-each (lambda (pv)
              (test (reverse (pvector->list pv
                             ) ; end pvector->list
                    ) ; end reverse
                    'reverse-shape
                    (pvector->list (pvector-reverse pv
                                   ) ; end pvector-reverse
                    ) ; end pvector->list
              ) ; end test
              (test (pvector->list pv
                    ) ; end pvector->list
                    'reverse-idempotent
                    (pvector->list (pvector-reverse (pvector-reverse pv
                                                    ) ; end inner reverse
                                   ) ; end outer reverse
                    ) ; end pvector->list
              ) ; end test
            ) ; end lambda
            shapes
  ) ; end for-each
) ; end let

;; ---------- pvector-lambda and readable literals ----------

(test '(1 2 3) (pvector-lambda pv (pvector->list pv
                                  ) ; end pvector->list
               ) ; end pvector-lambda
      1 2 3
) ; end test
(test '(1 2 (3 4)) (pvector-lambda (x y . pv) (list x y (pvector->list pv
                                                        ) ; end pvector->list
                                              ) ; end list
                   ) ; end pvector-lambda
      1 2 3 4
) ; end test
(arity-test (pvector-lambda (x y . pv) x
            ) ; end pvector-lambda
            2 -1
) ; end arity-test
(err/rt-test ((pvector-lambda (x y . pv) x
              ) ; end pvector-lambda
              1
             ) ; end call
             exn:fail:contract:arity?
) ; end err/rt-test
(test 10 'define/pvector-rest
      (let (
        ) ; end bindings
        (define/pvector-rest (sum-all . pv) (pvector-fold-left pv 0 +
                                            ) ; end pvector-fold-left
        ) ; end define/pvector-rest
        (sum-all 1 2 3 4
        ) ; end sum-all
      ) ; end let
) ; end test
;; readable literal form
(test '(1 2 3) pvector->list (read (open-input-string "#pvector(1 2 3)"
                                   ) ; end open-input-string
                             ) ; end read
) ; end test
(test #t pvector-empty? (read (open-input-string "#pvector()"
                              ) ; end open-input-string
                        ) ; end read
) ; end test
(test '(1 2) pvector->list (read (open-input-string "#pvector(1 2)"
                                 ) ; end open-input-string
                           ) ; end read
) ; end test
;; the elements escape form expresses shape-colliding element lists
(test '((1 2) 3) pvector->list (read (open-input-string "#pvector(((1 2) 3) #f)"
                                     ) ; end open-input-string
                               ) ; end read
) ; end test
;; the canonical raw form of the empty pvector reads back empty,
;; while a plain two-element list whose second element is `()` stays
;; an element list
(test #t pvector-empty? (read (open-input-string "#pvector(Empty ())"
                              ) ; end open-input-string
                        ) ; end read
) ; end test
(test '(a ()) pvector->list (read (open-input-string "#pvector(a ())"
                                  ) ; end open-input-string
                            ) ; end read
) ; end test
(let ([o (open-output-string)])
  (write-pvector-literal (pvector) o)
  (test #t pvector-empty? (read (open-input-string (get-output-string o)
                                ) ; end get-output-string
                          ) ; end read
  ) ; end test
) ; end let

;; incremental growth keeps the middle balanced: depth stays
;; logarithmic under one-sided consing, chunked appending, and
;; repeated middle insertion (each formerly built a linear spine)
(let ([depth-of
       (lambda (pv)
         (let ([tbl (make-hash)]
               [d0 (pvector->literal-datum pv)])
           (for-each (lambda (def) (hash-set! tbl (car def) (cadr def)))
                     (cadr d0))
           (let loop ([id (car d0)])
             (let ([v (hash-ref tbl id #f)])
               (if (not v)
                   0
                   (case (car v)
                     [(Node Digit Deep Deep/val)
                      (+ 1 (apply max 0 (map loop (cddr v))))]
                     [(Node/val Digit/val) 1]
                     [else 0]
                   ) ; end case
               ) ; end if
             ) ; end let v
           ) ; end loop
         ) ; end let tbl
       ) ; end lambda
      ])
  (test #t < (depth-of (for/fold ([p (pvector)]) ([i 4096])
                         (pvector-cons-right p i)))
          20)
  (test #t < (depth-of (for/fold ([p (pvector)]) ([i 4096])
                         (pvector-cons-left p i)))
          20)
  (test #t < (depth-of (for/fold ([p (pvector)]) ([i 4096])
                         (pvector-insert p (quotient (pvector-length p) 2) i)))
          20)
  (test #t < (depth-of (for/fold ([p (pvector)]) ([i 256])
                         (pvector-append p (list->pvector (list i i i i)))))
          20)
  ;; popping interleaved with same-side growth reloads the edge from
  ;; the middle instead of slicing, so depth stays logarithmic
  (test #t < (depth-of
              (for/fold ([p (pvector 0 1 2 3)]) ([i 4000])
                (if (zero? (modulo i 3))
                    (call-with-values (lambda () (pvector-pop-right p))
                                      (lambda (v r) r))
                    (pvector-cons-right p i))))
          20)
  (test #t < (depth-of
              (for/fold ([p (pvector 0 1 2 3)]) ([i 4000])
                (if (zero? (modulo i 3))
                    (call-with-values (lambda () (pvector-pop-left p))
                                      (lambda (v r) r))
                    (pvector-cons-right p i))))
          20)
) ; end let depth-of
;; random-position inserts agree with the list model
(let loop ([p (pvector)] [l '()] [i 0])
  (if (= i 400)
      (test #t equal? (pvector->list p) l)
      (let* ([pos (modulo (* i 2654435761) (add1 (length l)))]
             [p2 (pvector-insert p pos i)]
             [l2 (append (take l pos) (list i) (drop l pos))])
        (loop p2 l2 (add1 i))
      ) ; end let*
  ) ; end if
) ; end loop

;; a long consing chain overflows the packed word's six-bit level
;; field without saturation, corrupting the measure of a middle node
;; (indices then shift by one in a mid-range window); audit every
;; index over a chain deep into the saturation region
(let ([p (for/fold ([p (pvector)]) ([i (in-range 600)]) (pvector-cons-right p i))])
  (test #t andmap values
        (for/list ([i (in-range 600)]) (= (pvector-ref p i) i))
  ) ; end test
  (test 'X pvector-ref (pvector-set p 253 'X) 253)
) ; end let
(let ([q (for/fold ([q (pvector)]) ([i (in-range 600)]) (pvector-cons-left q i))])
  (test #t andmap values
        (for/list ([i (in-range 600)]) (= (pvector-ref q i) (- 599 i)))
  ) ; end test
) ; end let

;; graph references (#N#) inside pvector literals resolve through
;; make-reader-graph instead of leaving placeholders in the elements
(let ([v (read (open-input-string "(#0=1 #pvector(#0# 2))"
               ) ; end open-input-string
         ) ; end read
      ])
  (test 1 pvector-ref (cadr v) 0)
) ; end let
(let ([v (read (open-input-string "(#0=(a b) #pvector(#0#))"
               ) ; end open-input-string
         ) ; end read
      ])
  (test #t eq? (car v) (pvector-ref (cadr v) 0))
) ; end let
(let ([v (read (open-input-string "#0=(x #pvector(#0#))"
               ) ; end open-input-string
         ) ; end read
      ])
  (test #t eq? v (pvector-ref (cadr v) 0))
) ; end let

;; `write` and `read` agree on two-element pvectors whose elements look
;; like the bodies of the other literal forms: `((element ...) #f)` and
;; the raw `(root ((id form) ...))`; the writer escapes exactly those
;; that the reader would take for another form
(let ([round-trip (lambda (pv)
                    (read (open-input-string (format "~s" pv
                                                     ) ; end format
                          ) ; end open-input-string
                    ) ; end read
                  ) ; end lambda
      ] ; end round-trip
     ) ; end bindings
  (for* ([e1 (list #f 'Empty 'x 0 2 '() '(1) '((0 1))
              ) ; end list
         ] ; end clause
         [e2 (list #f '() '((0 1)) '(#:allow-forward-refs ((0 1))) '(1 2) 'y
              ) ; end list
         ] ; end clause
        ) ; end clauses
    (define pv (pvector e1 e2
               ) ; end pvector
    ) ; end define
    (test pv round-trip pv
    ) ; end test
  ) ; end for*
  (let ([pv (pvector 2 '((0 (Digit/val 1 hello)) (1 (Digit/val 1 world)) (2 (Deep/val 2 0 1 Empty)))
            ) ; end pvector
        ] ; end pv
       ) ; end bindings
    (test pv round-trip pv
    ) ; end test
  ) ; end let
  (let ([pv (pvector #f '((0 1))
            ) ; end pvector
        ] ; end pv
       ) ; end bindings
    (test pv syntax->datum (read-syntax 'src (open-input-string (format "~s" pv
                                                                        ) ; end format
                                             ) ; end open-input-string
                           ) ; end read-syntax
    ) ; end test
  ) ; end let
) ; end let

;; make-reader-graph also looks inside a pvector that is not a literal,
;; as inside an immutable vector: placeholders in its elements are
;; resolved, an unchanged pvector is kept, and a placeholder can refer
;; back to the pvector
(test (pvector 1 7) make-reader-graph (pvector 1 (make-placeholder 7
                                                 ) ; end make-placeholder
                                      ) ; end pvector
) ; end test
(let ([pv (pvector 1 2 (list 3)
          ) ; end pvector
      ] ; end pv
     ) ; end bindings
  (test #t eq? pv (make-reader-graph pv
                  ) ; end make-reader-graph
  ) ; end test
) ; end let
(let* ([ph (make-placeholder #f
           ) ; end make-placeholder
       ] ; end ph
       [pv (pvector 'a ph
           ) ; end pvector
       ] ; end pv
      ) ; end bindings
  (placeholder-set! ph pv
  ) ; end placeholder-set!
  (let ([g (make-reader-graph pv
           ) ; end make-reader-graph
        ] ; end g
       ) ; end bindings
    (test 'a pvector-ref g 0
    ) ; end test
    (test #t eq? g (pvector-ref g 1
                   ) ; end pvector-ref
    ) ; end test
  ) ; end let
) ; end let
(let ([g (make-reader-graph (list (pvector (make-placeholder 'x
                                                            ) ; end make-placeholder
                                           ) ; end pvector
                                  ) ; end list
         ) ; end make-reader-graph
      ] ; end g
     ) ; end bindings
  (test 'x pvector-ref (car g
                       ) ; end car
                       0
  ) ; end test
) ; end let

;; make-reader-graph reaches the elements of a pvector node by node and
;; resolves a shared node once, so its work follows the number of nodes:
;; a pvector appended to itself 40 times has 2^40 times the length and a
;; few hundred nodes. Listing the elements, as it used to, would run out
;; of memory, so each call here runs under a memory limit and a timeout.
;; The pvectors are kept out of the arguments of `test`, which writes
;; them.
(let* (;; fewer on a 32-bit platform, where the length is bounded by 2^23
       [doublings (if (eqv? 64 (system-type 'word
                               ) ; end system-type
                      ) ; end eqv?
                      40
                      16
                  ) ; end if
       ] ; end doublings
       [doubled (lambda (pv
                        ) ; end pv
                  (for/fold ([pv pv
                             ] ; end pv
                            ) ; end accumulators
                            ([i (in-range doublings
                                ) ; end in-range
                             ] ; end i
                            ) ; end clauses
                    (pvector-append pv pv
                    ) ; end pvector-append
                  ) ; end for/fold
                ) ; end lambda
       ] ; end doubled
       ;; the result of `thunk` and the milliseconds that it took, or
       ;; #f when it was stopped
       [bounded (lambda (thunk
                        ) ; end thunk
                  (let* ([c (make-custodian
                            ) ; end make-custodian
                         ] ; end c
                         [result #f
                         ] ; end result
                         [th (parameterize ([current-custodian c
                                            ] ; end clause
                                           ) ; end parameters
                               (custodian-limit-memory c (* 512 1024 1024
                                                         ) ; end *
                               ) ; end custodian-limit-memory
                               (thread (lambda (
                                               ) ; end formals
                                         (let* ([start (current-inexact-milliseconds
                                                       ) ; end current-inexact-milliseconds
                                                ] ; end start
                                                [v (thunk
                                                   ) ; end thunk
                                                ] ; end v
                                               ) ; end bindings
                                           (set! result (cons v (- (current-inexact-milliseconds
                                                                   ) ; end current-inexact-milliseconds
                                                                   start
                                                                ) ; end -
                                                        ) ; end cons
                                           ) ; end set!
                                         ) ; end let*
                                       ) ; end lambda
                               ) ; end thread
                             ) ; end parameterize
                         ] ; end th
                        ) ; end bindings
                    (sync/timeout 30 th
                    ) ; end sync/timeout
                    (custodian-shutdown-all c
                    ) ; end custodian-shutdown-all
                    result
                  ) ; end let*
                ) ; end lambda
       ] ; end bounded
       [len (* 10 (expt 2 doublings
                  ) ; end expt
            ) ; end *
       ] ; end len
      ) ; end bindings
  ;; nothing to resolve: the same pvector, within a second
  (let* ([big (doubled (pvector 0 1 2 3 4 5 6 (list 7
                                              ) ; end list
                                8 9
                       ) ; end pvector
              ) ; end doubled
         ] ; end big
         [r (bounded (lambda (
                             ) ; end formals
                       (make-reader-graph (list big
                                          ) ; end list
                       ) ; end make-reader-graph
                     ) ; end lambda
            ) ; end bounded
         ] ; end r
        ) ; end bindings
    (test len 'doubled-length (pvector-length big
                              ) ; end pvector-length
    ) ; end test
    (test #t 'unchanged-finished (pair? r
                                 ) ; end pair?
    ) ; end test
    (when r
      (test #t 'unchanged-same (eq? big (caar r
                                        ) ; end caar
                               ) ; end eq?
      ) ; end test
      (test #t < (cdr r
                 ) ; end cdr
            1000
      ) ; end test
    ) ; end when
  ) ; end let*
  ;; a placeholder in a shared node: a pvector of the same length with
  ;; the placeholder resolved at every position that it has, and with
  ;; the nodes still shared
  (let* ([shared (list 'shared
                 ) ; end list
         ] ; end shared
         [big (doubled (pvector 0 (make-placeholder 'x
                                  ) ; end make-placeholder
                                2 3 4 5 6
                                (make-placeholder shared
                                ) ; end make-placeholder
                                8 9
                       ) ; end pvector
              ) ; end doubled
         ] ; end big
         [r (bounded (lambda (
                             ) ; end formals
                       (make-reader-graph big
                       ) ; end make-reader-graph
                     ) ; end lambda
            ) ; end bounded
         ] ; end r
        ) ; end bindings
    (test #t 'resolved-finished (pair? r
                                ) ; end pair?
    ) ; end test
    (when r
      (let ([g (car r
               ) ; end car
            ] ; end g
           ) ; end bindings
        (test #t 'resolved-pvector (pvector? g
                                   ) ; end pvector?
        ) ; end test
        (test len 'resolved-length (pvector-length g
                                   ) ; end pvector-length
        ) ; end test
        (test #t < (cdr r
                   ) ; end cdr
              1000
        ) ; end test
        (for ([i (list 0 1 2 (quotient len 2
                             ) ; end quotient
                       (- len 10
                       ) ; end -
                       (- len 1
                       ) ; end -
                 ) ; end list
              ] ; end i
             ) ; end clauses
          (test (case (remainder i 10
                      ) ; end remainder
                  [(1) 'x
                  ] ; end clause
                  [(7) shared
                  ] ; end clause
                  [else (remainder i 10
                        ) ; end remainder
                  ] ; end else
                ) ; end case
                'resolved-element
                (pvector-ref g i
                ) ; end pvector-ref
          ) ; end test
        ) ; end for
        (test #t eq? shared (pvector-ref g 7
                            ) ; end pvector-ref
        ) ; end test
        (test #t eq? shared (pvector-ref g (- len 3
                                           ) ; end -
                            ) ; end pvector-ref
        ) ; end test
        ;; the placeholders are still in `big`
        (test #t placeholder? (pvector-ref big 1
                              ) ; end pvector-ref
        ) ; end test
      ) ; end let
    ) ; end when
  ) ; end let*
) ; end let*

;; the result has the elements of the argument, in order, for pvectors
;; of every small shape, built in ways that share nodes or do not
(let ([resolved (lambda (lst
                        ) ; end lst
                  (map (lambda (e
                               ) ; end e
                         (if (placeholder? e
                             ) ; end placeholder?
                             (placeholder-get e
                             ) ; end placeholder-get
                             e
                         ) ; end if
                       ) ; end lambda
                       lst
                  ) ; end map
                ) ; end lambda
      ] ; end resolved
     ) ; end bindings
  (for ([n (in-range 0 70
           ) ; end in-range
        ] ; end n
       ) ; end clauses
    (let* ([plain (for/list ([i (in-range n
                                ) ; end in-range
                             ] ; end i
                            ) ; end clauses
                    i
                  ) ; end for/list
           ] ; end plain
           [marked (for/list ([i (in-range n
                                 ) ; end in-range
                              ] ; end i
                             ) ; end clauses
                     (if (zero? (remainder i 7
                                ) ; end remainder
                         ) ; end zero?
                         (make-placeholder (list i
                                           ) ; end list
                         ) ; end make-placeholder
                         i
                     ) ; end if
                   ) ; end for/list
           ] ; end marked
          ) ; end bindings
      (for ([lst (list plain marked
                 ) ; end list
            ] ; end lst
           ) ; end clauses
        (let* ([pv (list->pvector lst
                   ) ; end list->pvector
               ] ; end pv
               [by-cons (for/fold ([pv (pvector
                                       ) ; end pvector
                                   ] ; end pv
                                  ) ; end accumulators
                                  ([e (in-list lst
                                      ) ; end in-list
                                   ] ; end e
                                  ) ; end clauses
                          (pvector-cons-right pv e
                          ) ; end pvector-cons-right
                        ) ; end for/fold
               ] ; end by-cons
               [twice (pvector-append pv pv
                      ) ; end pvector-append
               ] ; end twice
               [four (pvector-append twice twice
                     ) ; end pvector-append
               ] ; end four
              ) ; end bindings
          (test (resolved lst
                ) ; end resolved
                pvector->list (make-reader-graph pv
                              ) ; end make-reader-graph
          ) ; end test
          (test (resolved lst
                ) ; end resolved
                pvector->list (make-reader-graph by-cons
                              ) ; end make-reader-graph
          ) ; end test
          (test (resolved (append lst lst lst lst
                          ) ; end append
                ) ; end resolved
                pvector->list (make-reader-graph four
                              ) ; end make-reader-graph
          ) ; end test
          ;; pvectors that share nodes, in one value
          (let ([g (make-reader-graph (list pv twice four
                                      ) ; end list
                   ) ; end make-reader-graph
                ] ; end g
               ) ; end bindings
            (test (list (resolved lst
                        ) ; end resolved
                        (resolved (append lst lst
                                  ) ; end append
                        ) ; end resolved
                        (resolved (append lst lst lst lst
                                  ) ; end append
                        ) ; end resolved
                  ) ; end list
                  map pvector->list g
            ) ; end test
            (when (eq? lst plain
                  ) ; end eq?
              (test #t eq? four (caddr g
                                ) ; end caddr
              ) ; end test
            ) ; end when
          ) ; end let
        ) ; end let*
      ) ; end for
    ) ; end let*
  ) ; end for
) ; end let

;; a pvector that reaches itself through a mutable value, without a
;; placeholder, is copied along with that value, and a placeholder can
;; refer back to a pvector that is larger than its top-level record
(let* ([v (vector #f
          ) ; end vector
       ] ; end v
       [pv (list->pvector (cons v (for/list ([i (in-range 50
                                                ) ; end in-range
                                             ] ; end i
                                            ) ; end clauses
                                    i
                                  ) ; end for/list
                          ) ; end cons
           ) ; end list->pvector
       ] ; end pv
      ) ; end bindings
  (vector-set! v 0 pv
  ) ; end vector-set!
  (let ([g (make-reader-graph pv
           ) ; end make-reader-graph
        ] ; end g
       ) ; end bindings
    (test 51 pvector-length g
    ) ; end test
    (test #t eq? g (vector-ref (pvector-ref g 0
                               ) ; end pvector-ref
                               0
                   ) ; end vector-ref
    ) ; end test
    (test 49 pvector-ref g 50
    ) ; end test
  ) ; end let
) ; end let*
(let* ([ph (make-placeholder #f
           ) ; end make-placeholder
       ] ; end ph
       [pv (list->pvector (for/list ([i (in-range 100
                                        ) ; end in-range
                                     ] ; end i
                                    ) ; end clauses
                            (if (= i 50
                                ) ; end =
                                ph
                                i
                            ) ; end if
                          ) ; end for/list
           ) ; end list->pvector
       ] ; end pv
      ) ; end bindings
  (placeholder-set! ph pv
  ) ; end placeholder-set!
  (let ([g (make-reader-graph (pvector-append pv pv
                              ) ; end pvector-append
           ) ; end make-reader-graph
        ] ; end g
       ) ; end bindings
    (test 200 pvector-length g
    ) ; end test
    (test 100 pvector-length (pvector-ref g 50
                             ) ; end pvector-ref
    ) ; end test
    (test #t eq? (pvector-ref g 50
                 ) ; end pvector-ref
          (pvector-ref g 150
          ) ; end pvector-ref
    ) ; end test
    (test #t eq? (pvector-ref g 50
                 ) ; end pvector-ref
          (pvector-ref (pvector-ref g 50
                       ) ; end pvector-ref
                       50
          ) ; end pvector-ref
    ) ; end test
    (test 99 pvector-ref (pvector-ref g 50
                         ) ; end pvector-ref
                         99
    ) ; end test
  ) ; end let
) ; end let*

;; a graph reference inside a pvector literal can refer back to the
;; pvector itself, directly or through other values
(let ([rd (lambda (s)
            (read (open-input-string s
                  ) ; end open-input-string
            ) ; end read
          ) ; end lambda
      ] ; end rd
     ) ; end bindings
  (let ([c (rd "#0=#pvector(1 #0#)")])
    (test #t pvector? c)
    (test 2 pvector-length c)
    (test 1 pvector-ref c 0)
    (test #t eq? c (pvector-ref c 1))
    (test #t eq? c (pvector-last c))
    ;; a functional update makes a new pvector that refers to the old one
    (test #t eq? c (pvector-ref (pvector-set c 0 'z) 1))
    (test 3 pvector-length (pvector-cons-right c 'end))
  ) ; end let
  (let ([c (rd "#0=#pvector(1 (#0#) 3)")])
    (test #t eq? c (car (pvector-ref c 1)))
    (test 3 pvector-ref c 2)
  ) ; end let
  ;; more elements than fit in the pvector's top-level record
  (let ([c (rd (string-append "#0=#pvector("
                              (apply string-append
                                     (for/list ([i 40]) (format "~a " i))
                              ) ; end apply
                              "#0# (x #0#))"
               ) ; end string-append
           ) ; end rd
        ])
    (test 42 pvector-length c)
    (test 39 pvector-ref c 39)
    (test #t eq? c (pvector-ref c 40))
    (test #t eq? c (cadr (pvector-ref c 41)))
  ) ; end let
  ;; two pvectors that reach each other
  (let* ([c (rd "#0=#pvector(a #1=#pvector(b #0# #1#))")]
         [d (pvector-ref c 1)])
    (test #t eq? c (pvector-ref d 1))
    (test #t eq? d (pvector-ref d 2))
  ) ; end let*
  ;; sharing without a cycle, and the empty pvector
  (let ([c (rd "#pvector(#0=(1 2) #0# #1=#pvector(x) #1#)")])
    (test #t eq? (pvector-ref c 0) (pvector-ref c 1))
    (test #t eq? (pvector-ref c 2) (pvector-ref c 3))
  ) ; end let
  (let ([c (rd "#0=(#pvector() . #0#)")])
    (test 0 pvector-length (car c))
    (test #t eq? c (cdr c))
  ) ; end let
  ;; printing shows the cycle, and the output reads back
  (let ([c (rd "#0=#pvector(1 (#0#) 3)")]
        [o (open-output-string)])
    (write c o)
    (test "#0=#pvector(1 (#0#) 3)" get-output-string o)
    (let ([c2 (rd (get-output-string o))])
      (test #t eq? c2 (car (pvector-ref c2 1)))
      (test #t equal? c c2)
    ) ; end let
  ) ; end let
  ;; equality and hashing end
  (test #t equal? (rd "#0=#pvector(1 #0#)") (rd "#0=#pvector(1 #0#)"))
  (test #f equal? (rd "#0=#pvector(1 #0#)") (rd "#0=#pvector(1 (#0#) 3)"))
  (test #t = (equal-hash-code (rd "#0=#pvector(1 #0#)"))
             (equal-hash-code (rd "#0=#pvector(1 #0#)")))
  (let ([h (make-hash)])
    (hash-set! h (rd "#0=#pvector(1 #0#)") 'found)
    (test 'found hash-ref h (rd "#0=#pvector(1 #0#)") #f)
  ) ; end let
  ;; `serialize` refuses it in the way that it refuses an immutable
  ;; vector that reaches itself, and a mutable value on the cycle
  ;; makes the cycle serializable; a pvector is serializable only where
  ;; it is a structure (Racket CS)
  (let ([serialize (dynamic-require 'racket/serialize 'serialize)]
        [deserialize (dynamic-require 'racket/serialize 'deserialize)]
        [serializable? (dynamic-require 'racket/serialize 'serializable?)])
   (when (serializable? (pvector 1))
    (err/rt-test (serialize (rd "#0=#pvector(1 #0#)"))
                 (lambda (e)
                   (and (exn:fail? e)
                        (regexp-match? #rx"cycle of immutable values" (exn-message e))
                   ) ; end and
                 ) ; end lambda
    ) ; end err/rt-test
    (let ([r (deserialize (serialize (rd "#0=#(1 #pvector(#0#))")))])
      (test #t eq? r (pvector-ref (vector-ref r 1) 0))
    ) ; end let
    (let ([p (pvector 1 (list 2 "s") (pvector 3))])
      (test #t equal? p (deserialize (serialize p)))
    ) ; end let
   ) ; end when
  ) ; end let
) ; end let

;; adapter-layer semantics: one-argument map is an arity error, the
;; member equality sees the sought value first, and the partition
;; predicate runs once per element
(err/rt-test (pvector-map (pvector 1 2)) exn:fail:contract:arity?)
(test #f procedure-arity-includes? pvector-map 1)
(test 1 pvector-member (pvector 1 5 9) 4 <)
(let ([calls (box 0)])
  (define-values (yes no)
    (pvector-partition (pvector 1 2 3 4)
                       (lambda (x)
                         (set-box! calls (+ 1 (unbox calls)))
                         (odd? x))
    ) ; end pvector-partition
  ) ; end define-values
  (test '(1 3) pvector->list yes)
  (test '(2 4) pvector->list no)
  (test 4 unbox calls)
) ; end let calls
;; a bad pvector with a bad index reports the index first, under the
;; operation's own name
(err/rt-test (pvector-insert '(not a pvector) -1 'x)
             exn:fail:contract? #rx"pvector-insert")

;; every growth path checks the maximum length; structure sharing
;; makes reaching the cap cheap
(let* ([d52 (for/fold ([p (pvector 0 1)]) ([i 52]) (pvector-append p p))]
       [d52- (call-with-values (lambda () (pvector-pop-right d52))
                               (lambda (v rest) rest)
             ) ; end call-with-values
       ]
       [near (pvector-append d52 d52-)])
  (err/rt-test (pvector-cons-right near 99) exn:fail? #rx"pvector-cons-right.*maximum")
  (err/rt-test (pvector-cons-left near 99) exn:fail? #rx"pvector-cons-left.*maximum")
  (err/rt-test (pvector-insert near 5 99) exn:fail? #rx"pvector-insert.*maximum")
  (err/rt-test (pvector-append near near) exn:fail? #rx"pvector-append.*maximum")
  (let ([near-1 (call-with-values (lambda () (pvector-pop-right near))
                                  (lambda (v rest) rest)
                ) ; end call-with-values
        ])
    (test #t = (pvector-length (pvector-cons-right near-1 7))
            (- (expt 2 54) 1)
    ) ; end test
  ) ; end let near-1
) ; end let cap

;; write escapes element sequences that would read back as a
;; different literal shape
(let ([rt (lambda (pv)
            (let ([o (open-output-string)])
              (write pv o)
              (let ([back (read (open-input-string (get-output-string o)
                                ) ; end open-input-string
                          ) ; end read
                    ])
                (equal? (pvector->list back) (pvector->list pv))
              ) ; end let back
            ) ; end let o
          ) ; end lambda
        ])
  (test #t rt (pvector (list 1 2) #f))
  (test #t rt (pvector 'x '((a 1))))
  (test #t rt (pvector 'Empty '()))
  (test #t rt (pvector 'a '(1 2)))
) ; end let rt
;; a structure-shared pvector past the write threshold falls back to
;; the structural form, stays readable, and stays fast
(let ([big (for/fold ([pv (pvector 0 1)]) ([i 40]) (pvector-append pv pv))])
  (let ([o (open-output-string)])
    (write big o)
    (let ([back (read (open-input-string (get-output-string o)
                      ) ; end open-input-string
                ) ; end read
          ])
      (test #t = (pvector-length back) (pvector-length big))
      (test #t equal? (pvector-ref back 12345) (pvector-ref big 12345))
    ) ; end let back
  ) ; end let o
) ; end let big
;; the raw literal form round-trips appended structures, whose inner
;; trees are shared between the halves
(test #t pvector? (literal-datum->pvector
                   (pvector->literal-datum
                    (for/fold ([pv (pvector 0 1)]) ([i 8]) (pvector-append pv pv))
                   ) ; end pvector->literal-datum
                  ) ; end literal-datum->pvector
) ; end test

;; write emits the readable form and round-trips
(let ([pv (list->pvector (build-list 100 values
                         ) ; end build-list
          ) ; end list->pvector
         ]
  ) ; end bindings
  (test pv 'write-read-round-trip
        (read (open-input-string (let ([o (open-output-string
                                          ) ; end open-output-string
                                         ]
                                    ) ; end bindings
                                    (write pv o
                                    ) ; end write
                                    (get-output-string o
                                    ) ; end get-output-string
                                  ) ; end let
              ) ; end open-input-string
        ) ; end read
  ) ; end test
) ; end let

;; quoted pvector literals travel through compiled code: directly and
;; inside syntax objects, machine-dependent and machine-independent
(define (read-pvector-datum str
                            ) ; end read-pvector-datum args
  (parameterize ([read-accept-pvector #t
                 ] ; end read-accept-pvector
                ) ; end parameterize args
    (read (open-input-string str
          ) ; end open-input-string
    ) ; end read
  ) ; end parameterize
) ; end define

(define (compiled-round-trip datum target [finish values]
                             ) ; end compiled-round-trip args
  (parameterize ([current-namespace (make-base-namespace
                                     ) ; end make-base-namespace
                 ] ; end current-namespace
                 [current-compile-target-machine target
                 ] ; end current-compile-target-machine
                 [read-accept-compiled #t
                 ] ; end read-accept-compiled
                ) ; end parameterize args
    (define o (open-output-bytes
               ) ; end open-output-bytes
    ) ; end define
    (write (compile datum
           ) ; end compile
           o
    ) ; end write
    (finish (eval (read (open-input-bytes (get-output-bytes o
                                          ) ; end get-output-bytes
                        ) ; end open-input-bytes
                  ) ; end read
            ) ; end eval
    ) ; end finish
  ) ; end parameterize
) ; end define

(for ([target (in-list (list (current-compile-target-machine
                             ) ; end current-compile-target-machine
                             #f
                       ) ; end list
               ) ; end in-list
      ] ; end target
     ) ; end for clauses
  (test (pvector 1 "two" 'three
        ) ; end pvector
        compiled-round-trip
        (read-pvector-datum "(quote #pvector(1 \"two\" three))"
        ) ; end read-pvector-datum
        target
  ) ; end test
  (test (pvector
        ) ; end pvector
        compiled-round-trip
        (read-pvector-datum "(quote #pvector())"
        ) ; end read-pvector-datum
        target
  ) ; end test
  (test (pvector 1 "two" 'three
        ) ; end pvector
        compiled-round-trip
        (read-pvector-datum "(quote-syntax #pvector(1 \"two\" three))"
        ) ; end read-pvector-datum
        target
        syntax->datum
  ) ; end test
  (let ([pv (list->pvector (build-list 100 values
                           ) ; end build-list
            ) ; end list->pvector
           ]
       ) ; end bindings
    (test pv compiled-round-trip (list 'quote pv
                                 ) ; end list
          target
    ) ; end test
    (test (list pv (vector pv
                   ) ; end vector
          ) ; end list
          compiled-round-trip
          (list 'quote (list pv (vector pv
                                ) ; end vector
                       ) ; end list
          ) ; end list
          target
    ) ; end test
  ) ; end let
  ;; the empty pvector literal loads as the runtime's empty pvector, so
  ;; `pvector-empty?` and the `(pvector)` pattern recognize it
  (let ([e (compiled-round-trip (read-pvector-datum "(quote #pvector())"
                                ) ; end read-pvector-datum
                                target
          ) ; end compiled-round-trip
         ]
       ) ; end bindings
    (test #t pvector-empty? e
    ) ; end test
    (test #t eq? e (pvector-empty
                   ) ; end pvector-empty
    ) ; end test
    (test 'empty
          (lambda (v
                   ) ; end lambda args
            (match v
              [(pvector) 'empty
               ] ; end clause
              [_ 'other
               ] ; end clause
            ) ; end match
          ) ; end lambda
          e
    ) ; end test
    (test #t pvector-empty? (syntax-e (compiled-round-trip (read-pvector-datum "(quote-syntax #pvector())"
                                                           ) ; end read-pvector-datum
                                                           target
                                      ) ; end compiled-round-trip
                            ) ; end syntax-e
    ) ; end test
  ) ; end let
  ;; the shape survives: a cons-built pvector comes back with the same
  ;; digit lengths and node tree, on both the native and the
  ;; machine-independent path
  (let ([pv (for/fold ([pv (pvector
                           ) ; end pvector
                          ]
                      ) ; end accumulator
                      ([i 300
                       ] ; end i
                      ) ; end for clauses
              (pvector-cons-right pv i
              ) ; end pvector-cons-right
            ) ; end for/fold
           ]
       ) ; end bindings
    (test (raw:pvector-shape-stats pv
          ) ; end raw:pvector-shape-stats
          raw:pvector-shape-stats
          (compiled-round-trip (list 'quote pv
                               ) ; end list
                               target
          ) ; end compiled-round-trip
    ) ; end test
  ) ; end let
  ;; a gensym inside a pvector literal is exposed to the whole linklet
  ;; directory, like one inside a vector literal, so the module body
  ;; and its syntax literals agree on it after a compiled round trip;
  ;; in the syntax literal the element is itself a syntax object
  (let* ([g (gensym "pv"
            ) ; end gensym
           ]
         [a+b (compiled-round-trip
               `(module pvector-literal-gensym racket/base
                  (provide a b
                  ) ; end provide
                  (define a (quote ,(pvector g
                                    ) ; end pvector
                            ) ; end quote
                  ) ; end define
                  (define b (quote-syntax ,(pvector g
                                           ) ; end pvector
                            ) ; end quote-syntax
                  ) ; end define
               ) ; end module
               target
               (lambda (_
                        ) ; end lambda args
                 (list (dynamic-require ''pvector-literal-gensym 'a
                       ) ; end dynamic-require
                       (dynamic-require ''pvector-literal-gensym 'b
                       ) ; end dynamic-require
                 ) ; end list
               ) ; end lambda
              ) ; end compiled-round-trip
             ]
        ) ; end bindings
    (test #t pvector? (car a+b
                      ) ; end car
    ) ; end test
    (test #t eq?
          (pvector-ref (car a+b
                       ) ; end car
                       0
          ) ; end pvector-ref
          (syntax-e (pvector-ref (syntax-e (cadr a+b
                                           ) ; end cadr
                                 ) ; end syntax-e
                                 0
                    ) ; end pvector-ref
          ) ; end syntax-e
    ) ; end test
  ) ; end let*
) ; end for

;; the BC bytecode tools (compiler/zo-parse, compiler/zo-marshal) read
;; and write the pvector literal tag of compiled code, keeping the shape
(unless (eq? 'chez-scheme (system-type 'vm))
  (define zo-parse (dynamic-require 'compiler/zo-parse 'zo-parse))
  (define zo-marshal (dynamic-require 'compiler/zo-marshal 'zo-marshal))
  (for ([pv (list (pvector)
                  (pvector 'one)
                  (pvector 1 "two" 'three)
                  (for/fold ([pv (pvector)]) ([i 300]) (pvector-cons-right pv i))
                  ;; elements that the reader represents through placeholders,
                  ;; nested pvectors, and the product of an append
                  (pvector (hash 'a 1) (cons 1 2) (box "b"))
                  (pvector (pvector 1 2) (vector (pvector)) 3)
                  (pvector-append (for/fold ([pv (pvector)]) ([i 40]) (pvector-cons-left pv i))
                                  (for/fold ([pv (pvector)]) ([i 40]) (pvector-cons-right pv (hash i i)))))])
    (define o (open-output-bytes))
    (parameterize ([current-namespace (make-base-namespace)])
      (write (compile (list 'quote pv)) o))
    (define parsed (zo-parse (open-input-bytes (get-output-bytes o))))
    (define back
      (parameterize ([current-namespace (make-base-namespace)]
                     [read-accept-compiled #t])
        (eval (read (open-input-bytes (zo-marshal parsed))))))
    (test pv values back)
    (test (raw:pvector-shape-stats pv) raw:pvector-shape-stats back)))

;; the raw literal parser bounds measures like the fasl constructors: a
;; nested tree whose shared nodes double in measure at each level is
;; accepted below the maximum length and rejected once it exceeds it.
;; Node id i has level i+1 and measure 2^(i+1); the inner trees nest
;; one Deep per level, innermost first, so that each definition refers
;; only to earlier ids; the total length is 3 * 2^(k+1) - 2.

(define (doubling-literal k
                          ) ; end doubling-literal args
  (define nodes
    (cons (list 0 '(Node/val 2 1 1)
          ) ; end list
          (for/list ([i (in-range 1 (+ k 1
                                     ) ; end +
                        ) ; end in-range
                     ] ; end i
                    ) ; end for clauses
            (list i (list 'Node (expt 2 (+ i 1
                                         ) ; end +
                                ) ; end expt
                          (- i 1
                          ) ; end -
                          (- i 1
                          ) ; end -
                    ) ; end list
            ) ; end list
          ) ; end for/list
    ) ; end cons
  ) ; end define
  ;; id k+1 is the innermost tree: a Single over the level-(k+1) node
  (define single (list (+ k 1
                       ) ; end +
                       (list 'Single k
                       ) ; end list
                 ) ; end list
  ) ; end define
  ;; then for levels k down to 1: two digits over node (L-1) and a Deep,
  ;; three ids per level starting at k+2
  (define-values (deeps inner-id inner-size)
    (for/fold ([defs '()
               ] ; end defs
               [inner-id (+ k 1
                         ) ; end +
               ] ; end inner-id
               [inner-size (expt 2 (+ k 1
                                   ) ; end +
                           ) ; end expt
               ] ; end inner-size
              ) ; end accumulators
              ([level (in-range k 0 -1
                      ) ; end in-range
               ] ; end level
              ) ; end for clauses
      (define base (+ (+ k 2
                      ) ; end +
                      (* 3 (- k level
                           ) ; end -
                      ) ; end *
                   ) ; end +
      ) ; end define
      (define digit-measure (expt 2 level
                            ) ; end expt
      ) ; end define
      (define size (+ (* 2 digit-measure
                      ) ; end *
                      inner-size
                   ) ; end +
      ) ; end define
      (values (append defs
                      (list (list base (list 'Digit digit-measure (- level 1
                                                                  ) ; end -
                                             ) ; end list
                            ) ; end list
                            (list (+ base 1
                                  ) ; end +
                                  (list 'Digit digit-measure (- level 1
                                                             ) ; end -
                                  ) ; end list
                            ) ; end list
                            (list (+ base 2
                                  ) ; end +
                                  (list 'Deep size base (+ base 1
                                                       ) ; end +
                                        inner-id
                                  ) ; end list
                            ) ; end list
                      ) ; end list
              ) ; end append
              (+ base 2
              ) ; end +
              size
      ) ; end values
    ) ; end for/fold
  ) ; end define-values
  (define root (+ inner-id 3
               ) ; end +
  ) ; end define
  (list root
        (append nodes
                (list single
                ) ; end list
                deeps
                (list (list (+ inner-id 1
                            ) ; end +
                            '(Digit/val 1 0)
                      ) ; end list
                      (list (+ inner-id 2
                            ) ; end +
                            '(Digit/val 1 0)
                      ) ; end list
                      (list root
                            (list 'Deep/val (+ 2 inner-size
                                            ) ; end +
                                  (+ inner-id 1
                                  ) ; end +
                                  (+ inner-id 2
                                  ) ; end +
                                  inner-id
                            ) ; end list
                      ) ; end list
                ) ; end list
        ) ; end append
  ) ; end list
) ; end define
(test (- (* 3 (expt 2 11
              ) ; end expt
         ) ; end *
         2
      ) ; end -
      pvector-length
      (literal-datum->pvector (doubling-literal 10
                              ) ; end doubling-literal
      ) ; end literal-datum->pvector
) ; end test
(test #t literal-levels-ok? (doubling-literal 10
                            ) ; end doubling-literal
) ; end test
(err/rt-test (literal-datum->pvector (doubling-literal 57
                                     ) ; end doubling-literal
             ) ; end literal-datum->pvector
             exn:fail?
             #rx"too large"
) ; end err/rt-test

;; the raw literal form is structure-preserving through nested middles:
;; a consed pvector emits nested Deep definitions and reads back to the
;; same datum
(let* ([pv (for/fold ([p (pvector)]) ([i 1000])
             (pvector-cons-right p i)
           ) ; end for/fold
       ] ; end pv
       [datum (pvector->literal-datum pv
              ) ; end pvector->literal-datum
       ] ; end datum
      ) ; end bindings
  (test #t literal-levels-ok? datum)
  (test #t < 1 (length (filter (lambda (def
                                        ) ; end def
                                 (eq? (car (def-val def
                                           ) ; end def-val
                                      ) ; end car
                                      'Deep
                                 ) ; end eq?
                               ) ; end lambda
                               (literal-defs datum
                               ) ; end literal-defs
                       ) ; end filter
               ) ; end length
  ) ; end test
  (test pv literal-datum->pvector datum)
  (test datum pvector->literal-datum (literal-datum->pvector datum
                                     ) ; end literal-datum->pvector
  ) ; end test
) ; end let*

;; a raw literal that breaks the finger-tree level invariants is rejected
(err/rt-test (literal-datum->pvector
              '(5 ((0 (Node/val 2 a b)) (1 (Node 4 0 0)) (2 (Node 6 0 1))
                   (3 (Digit/val 1 x)) (4 (Digit/val 1 y)) (5 (Deep/val 8 3 4 2))))
             ) ; end literal-datum->pvector
             exn:fail? #rx"different levels"
) ; end err/rt-test
(err/rt-test (literal-datum->pvector
              '(4 ((0 (Node/val 2 a b)) (1 (Node 4 0 0)) (2 (Digit/val 1 x))
                   (3 (Digit/val 1 y)) (4 (Deep/val 6 2 3 1))))
             ) ; end literal-datum->pvector
             exn:fail? #rx"level"
) ; end err/rt-test
(err/rt-test (literal-datum->pvector
              '(5 ((0 (Node/val 2 a b)) (1 (Node 4 0 0)) (2 (Digit 6 0 1))
                   (3 (Digit 2 0)) (4 (Deep 8 2 3 Empty)) (5 (Deep/val 10 6 7 4))
                   (6 (Digit/val 1 x)) (7 (Digit/val 1 y))))
             ) ; end literal-datum->pvector
             exn:fail? #rx"different levels"
) ; end err/rt-test

;; applying through a pvector whose middle is a nested tree
(let ([pv (for/fold ([p (pvector)]) ([i 1000])
            (pvector-cons-left p i)
          ) ; end for/fold
      ] ; end pv
     ) ; end bindings
  (test (pvector->list pv) pvector-apply list pv)
  (test (apply + (pvector->list pv)) pvector-apply + 0 pv)
) ; end let

;; ----------------------------------------
;; The position of a pvector sequence is a value: a continuation that
;; is captured in a loop body and entered again after the loop has
;; finished goes on from the element that it captured, with the
;; accumulators that it captured, as it does for a list.

;; Runs `loop` on `seq` and a procedure to call with each element.
;; The procedure captures a continuation at element 10, and that
;; continuation is entered once after the loop is done. The result
;; lists the number of calls and the loop's result for each of the
;; two times that it finishes.
(define (run-with-reentry seq loop)
  (call-with-continuation-prompt
   (lambda ()
     (define k #f)
     (define calls 0)
     (define results '())
     (define entered? #f)
     (define (visit x)
       (set! calls (add1 calls))
       (when (eqv? x 10)
         (let/cc c
           (unless k
             (set! k c)
           ) ; end unless
         ) ; end let/cc
       ) ; end when
     ) ; end define
     (define r (call-with-values (lambda () (loop seq visit)) list))
     (set! results (cons r results))
     (unless entered?
       (set! entered? #t)
       (k (void))
     ) ; end unless
     (list calls results)
   ) ; end lambda
  ) ; end call-with-continuation-prompt
) ; end define

(define-syntax-rule (test-reentry n list-loop pvector-loop)
  (test (run-with-reentry (for/list ([i (in-range n)]) i) list-loop)
        run-with-reentry (for/pvector ([i (in-range n)]) i) pvector-loop
  ) ; end test
) ; end define-syntax-rule

;; 40000 elements is past the length where a generic sequence over a
;; pvector uses a walk
(for ([n (in-list '(11 100 40000))])
  ;; the pvector as a sequence, without `in-pvector`
  (let ([loop (lambda (s v) (for ([x s]) (v x)))])
    (test-reentry n loop loop)
  ) ; end let
  (let ([loop (lambda (s v) (for/list ([x s]) (v x) x))])
    (test-reentry n loop loop)
  ) ; end let
  (let ([loop (lambda (s v) (for/fold ([a 0] [b 1]) ([x s]) (v x) (values (+ a x) (- b x))))])
    (test-reentry n loop loop)
  ) ; end let
  (let ([loop (lambda (s v) (sequence-for-each v s))])
    (test-reentry n loop loop)
  ) ; end let
  ;; `in-pvector` as a `for` clause
  (test-reentry n
                (lambda (s v) (for ([x (in-list s)]) (v x)))
                (lambda (s v) (for ([x (in-pvector s)]) (v x)))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list s)]) (v x) x))
                (lambda (s v) (for/list ([x (in-pvector s)]) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list s)] #:when (even? x)) (v x) x))
                (lambda (s v) (for/list ([x (in-pvector s)] #:when (even? x)) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list s)] #:break (eqv? x 30)) (v x) x))
                (lambda (s v) (for/list ([x (in-pvector s)] #:break (eqv? x 30)) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list s)] #:final (eqv? x 30)) (v x) x))
                (lambda (s v) (for/list ([x (in-pvector s)] #:final (eqv? x 30)) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/fold ([a 0]) ([x (in-list s)]) (v x) (+ a x)))
                (lambda (s v) (for/fold ([a 0]) ([x (in-pvector s)]) (v x) (+ a x)))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v)
                  (for/fold ([a 0] [b '()]) ([x (in-list s)]) (v x) (values (+ a x) (cons x b))))
                (lambda (s v)
                  (for/fold ([a 0] [b '()]) ([x (in-pvector s)]) (v x) (values (+ a x) (cons x b))))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v)
                  (for/fold ([a 0] [b 0]) ([x (in-list s)] #:unless (eqv? x 7)) (v x) (values (+ a x) (add1 b))))
                (lambda (s v)
                  (for/fold ([a 0] [b 0]) ([x (in-pvector s)] #:unless (eqv? x 7)) (v x) (values (+ a x) (add1 b))))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list s)] [j (in-naturals)]) (v x) (+ x j)))
                (lambda (s v) (for/list ([x (in-pvector s)] [j (in-naturals)]) (v x) (+ x j)))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for*/list ([q (in-range 2)] [x (in-list s)]) (v x) (+ x q)))
                (lambda (s v) (for*/list ([q (in-range 2)] [x (in-pvector s)]) (v x) (+ x q)))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list (reverse s))]) (v x) x))
                (lambda (s v) (for/list ([x (in-pvector-reverse s)]) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list (reverse s))] [j (in-naturals)]) (v x) (+ x j)))
                (lambda (s v) (for/list ([x (in-pvector-reverse s)] [j (in-naturals)]) (v x) (+ x j)))
  ) ; end test-reentry
  ;; `in-pvector` as a procedure
  (test-reentry n
                (lambda (s v) (for/list ([x (values (in-list s))]) (v x) x))
                (lambda (s v) (for/list ([x (values (in-pvector s))]) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (values (in-list (reverse s)))]) (v x) x))
                (lambda (s v) (for/list ([x (values (in-pvector-reverse s))]) (v x) x))
  ) ; end test-reentry
  ;; the same, in the runtime adapter
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list s)] [j (in-naturals)]) (v x) (+ x j)))
                (lambda (s v) (for/list ([x (raw:in-pvector s)] [j (in-naturals)]) (v x) (+ x j)))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (in-list (reverse s))]) (v x) x))
                (lambda (s v) (for/list ([x (raw:in-pvector-reverse s)]) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (values (in-list s))]) (v x) x))
                (lambda (s v) (for/list ([x (values (raw:in-pvector s))]) (v x) x))
  ) ; end test-reentry
  (test-reentry n
                (lambda (s v) (for/list ([x (values (in-list (reverse s)))]) (v x) x))
                (lambda (s v) (for/list ([x (values (raw:in-pvector-reverse s))]) (v x) x))
  ) ; end test-reentry
) ; end for

;; a position can be used more than once, and in any order
(for ([n (in-list '(1 2 100 40000))])
  (define pv (for/pvector ([i (in-range n)]) (* 3 i)))
  (for ([seq (in-list (list pv (in-pvector pv) (raw:in-pvector pv)))])
    (define-values (vals next) (sequence-generate* seq))
    (test '(0) values vals)
    (define-values (vals-a next-a) (next))
    (define-values (vals-b next-b) (next))
    (test vals-a values vals-b)
    (when (> n 2)
      (define-values (vals-a2 next-a2) (next-a))
      (define-values (vals-a3 next-a3) (next-a2))
      (define-values (vals-b2 next-b2) (next-b))
      (define-values (vals-a2-again next-a2-again) (next-a))
      (test '(6) values vals-a2)
      (test '(9) values vals-a3)
      (test '(6) values vals-b2)
      (test '(6) values vals-a2-again)
    ) ; end when
  ) ; end for
  (for ([seq (in-list (list (in-pvector-reverse pv) (raw:in-pvector-reverse pv)))])
    (define-values (vals next) (sequence-generate* seq))
    (test (list (* 3 (sub1 n))) values vals)
    (define-values (vals-a next-a) (next))
    (define-values (vals-b next-b) (next))
    (test vals-a values vals-b)
  ) ; end for
) ; end for

;; sequences over the same pvector, stepped in turns
(let* ([n 40000]
       [pv (for/pvector ([i (in-range n)]) i)]
       [seq (in-pvector pv)])
  (test (for/list ([i (in-range n)]) (list i i (- n i 1)))
        values
        (for/list ([x seq] [y seq] [z (in-pvector-reverse pv)]) (list x y z))
  ) ; end test
  (test (* n 3)
        values
        (for*/sum ([x (in-pvector (pvector 1 2 3))] [y seq]) 1)
  ) ; end test
) ; end let

;; every length up to a few levels of the tree, in both directions
(for ([n (in-range 0 300)])
  (define pv (for/pvector ([i (in-range n)]) i))
  (define lst (for/list ([i (in-range n)]) i))
  (test lst values (for/list ([x pv]) x))
  (test lst values (for/list ([x (in-pvector pv)]) x))
  (test lst values (for/list ([x (in-pvector pv)] [j (in-naturals)]) x))
  (test (reverse lst) values (for/list ([x (in-pvector-reverse pv)]) x))
  (test (reverse lst) values (for/list ([x (values (in-pvector-reverse pv))]) x))
  (test lst sequence->list (in-pvector pv))
) ; end for

;; ----------------------------------------
;; A `for` form over `in-pvector` gives the result that it gives over
;; `in-list`, for each way of combining the clause with `#:when`,
;; `#:unless`, `#:break`, `#:final`, `#:do` and other clauses.

;; `expr` uses `IN` as a sequence form and `d` as its argument
(define-syntax-rule (test-list=pvector IN d expr)
  (test (let ([d (list 0 1 2 3 4)])
          (let-syntax ([IN (make-rename-transformer #'in-list)])
            (call-with-values (lambda () expr) list)
          ) ; end let-syntax
        ) ; end let
        values
        (let ([d (pvector 0 1 2 3 4)])
          (let-syntax ([IN (make-rename-transformer #'in-pvector)])
            (call-with-values (lambda () expr) list)
          ) ; end let-syntax
        ) ; end let
  ) ; end test
) ; end define-syntax-rule

;; stopping the loop from the pvector clause, alone and after other clauses
(test-list=pvector IN d (for/list ([x (IN d)] #:break (= x 2)) x))
(test-list=pvector IN d (for/list ([x (IN d)] #:final (= x 2)) x))
(test-list=pvector IN d (for/list ([y '(1 2)] #:when #t [x (IN d)] #:break (= x 2)) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:when #t [x (IN d)] #:final (= x 2)) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:when #t [x (IN d)] #:break (= (+ x y) 5)) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:when #t [x (IN d)] #:when (odd? x) #:break #f) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:when #t [x (IN d)] #:unless (odd? x) #:final #f) (list y x)))
;; a `#:final` or `#:break` before the pvector clause
(test-list=pvector IN d (for/list ([y '(1 2)] #:final (= y 1) [x (IN d)]) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:final (= y 2) [x (IN d)] #:when (odd? x)) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:final (= y 1) [x (IN d)] #:unless (even? x)) (list y x)))
(test-list=pvector IN d (for/list ([y '(1 2)] #:break (= y 2) [x (IN d)]) (list y x)))
;; a `#:final` followed by a clause that skips the body
(test-list=pvector IN d (for/list ([x (IN d)] #:final (= x 1) #:when (odd? x)) x))
(test-list=pvector IN d (for/list ([x (IN d)] #:final (= x 1) #:when (even? x)) x))
(test-list=pvector IN d (for/list ([x (IN d)] #:final (= x 1) #:unless (odd? x)) x))
(test-list=pvector IN d (for/list ([x (IN d)] #:final (= x 1) #:unless (even? x)) x))
(test-list=pvector IN d (for/list ([x (IN d)] #:when (odd? x) #:final (= x 1)) x))
(test-list=pvector IN d (for/list ([x (IN d)] #:final (= x 1) #:break (= x 3)) x))
;; accumulators
(test-list=pvector IN d (for/fold ([a 0] [b '()]) ([x (IN d)]) (values (+ a x) (cons x b))))
(test-list=pvector IN d (for/fold ([a 0] [b '()] [c 1]) ([x (IN d)] #:when (odd? x)) (values (+ a x) (cons x b) (* c 2))))
(test-list=pvector IN d (for/fold ([a 0] [b '()]) ([y '(1 2)] #:when #t [x (IN d)] #:break (= x 3))
                          (values (+ a x) (cons y b))))
(test-list=pvector IN d (for/fold ([a 0] [b '()]) ([x (IN d)] #:unless (= x 2) #:final (= x 3))
                          (values (+ a x) (cons x b))))
(test-list=pvector IN d (for/fold ([a 0] [b '()] #:result (list b a)) ([x (IN d)] #:break (= x 4))
                          (values (+ a x) (cons x b))))
(test-list=pvector IN d (for/fold () ([x (IN d)]) (values)))
(test-list=pvector IN d (for/fold () ([x (IN d)] #:break (= x 2)) (values)))
(test-list=pvector IN d (for/fold ([a 0]) ([x (IN d)]) (set! a (+ a 1)) (+ a x)))
(test-list=pvector IN d (for/fold ([a 0] [b 0]) ([x (IN d)] #:when (odd? x)) (set! b (+ b 10)) (values (+ a x) b)))
(test-list=pvector IN d (for/list ([x (IN d)] #:do [(define z (* x x))] #:when (odd? z)) z))
(test-list=pvector IN d (for/list ([y '(1 2 3)] #:when (odd? y) [x (IN d)] #:when (even? x)) (cons y x)))
;; forms that are defined with `for/fold`
(test-list=pvector IN d (for/or ([x (IN d)]) (and (= x 3) 'found)))
(test-list=pvector IN d (for/or ([x (IN d)]) (and (= x 30) 'found)))
(test-list=pvector IN d (for/and ([x (IN d)]) (and (< x 3) x)))
(test-list=pvector IN d (for/and ([x (IN d)]) (and (< x 30) x)))
(test-list=pvector IN d (for/first ([x (IN d)] #:when (> x 2)) x))
(test-list=pvector IN d (for/last ([x (IN d)] #:when (< x 2)) x))
(test-list=pvector IN d (for/sum ([x (IN d)] #:unless (= x 1)) x))
(test-list=pvector IN d (for/product ([x (IN d)] #:unless (= x 0)) x))
(test-list=pvector IN d (for/vector ([x (IN d)] #:break (= x 3)) x))
(test-list=pvector IN d (for/hash ([x (IN d)] #:final (= x 3)) (values x (* x x))))
(test-list=pvector IN d (for/lists (a b) ([x (IN d)] #:when (odd? x)) (values x (- x))))
(test-list=pvector IN d (let ([n 0]) (for ([x (IN d)] #:break (= x 3)) (set! n (+ n x))) n))
(test-list=pvector IN d (let ([n 0]) (for ([y '(1 2)] #:when #t [x (IN d)] #:final (= x 3)) (set! n (+ n x y))) n))
(test-list=pvector IN d (for*/list ([y '(1 2)] [x (IN d)] #:break (= x 1)) (list y x)))
(test-list=pvector IN d (for*/fold ([a 0] [b 0]) ([y '(1 2)] [x (IN d)] #:final (= x 3)) (values (+ a x) (+ b y))))
(err/rt-test (for/fold ([a 0] [b 0]) ([x (in-pvector (pvector 1 2))]) a) exn:fail:contract:arity?)

;; an outer loop that the pvector clause goes back to many times
(test 300000
      values
      (for/fold ([n 0]) ([y (in-range 100000)] #:when #t [x (in-pvector (pvector 1 2 3))] #:break #f)
        (add1 n)
      ) ; end for/fold
) ; end test

;; `#:break` and `#:final` between the body forms
(test-list=pvector IN d (for/list ([x (IN d)]) #:break (= x 2) x))
(test-list=pvector IN d (for/list ([x (IN d)]) #:final (= x 2) x))
(test-list=pvector IN d (for/list ([x (IN d)]) (define y (* x 2)) #:break (= y 6) (define z (+ y 1)) #:final (= z 5) z))
(test-list=pvector IN d (for/fold ([a 0] [b '()]) ([x (IN d)] #:when (odd? x)) #:break (= x 3) (values (+ a x) (cons x b))))
(test-list=pvector IN d (for/fold ([a 0]) ([y '(1 2)] #:when #t [x (IN d)]) #:final (= x 3) (+ a x y)))
(test-list=pvector IN d (let ([n 0]) (for ([x (IN d)]) #:break (= x 3) (set! n (+ n x))) n))
(test-list=pvector IN d (let ([n 0]) (for ([y '(1 2)] #:when #t [x (IN d)]) #:final (= x 3) (set! n (+ n x y))) n))
(test-list=pvector IN d (for/first ([x (IN d)]) #:break (= x 0) x))
(test-list=pvector IN d (for/vector ([x (IN d)] #:final (= x 3)) #:break (= x 4) x))

;; a continuation captured in a guard that follows a `#:final`, and
;; entered again when the guard has another result
(let ()
  (define-syntax-rule (final-reentry IN d)
    (call-with-continuation-prompt
     (lambda ()
       (define k #f)
       (define flag #f)
       (define results '())
       (define r
         (for/list ([x (IN d)]
                    #:final (= x 1)
                    #:when (begin
                             (when (= x 1)
                               (let/cc c (unless k (set! k c)))
                             ) ; end when
                             (or flag (not (= x 1)))
                           ) ; end begin
                   ) ; end clauses
           x
         ) ; end for/list
       ) ; end define
       (set! results (cons r results))
       (unless flag
         (set! flag #t)
         (k (void))
       ) ; end unless
       results
     ) ; end lambda
    ) ; end call-with-continuation-prompt
  ) ; end define-syntax-rule
  (test (final-reentry in-list (list 0 1 2 3 4))
        'final-reentry
        (final-reentry in-pvector (pvector 0 1 2 3 4))
  ) ; end test
) ; end let

;; the positions of a pvector sequence are values: each one keeps
;; giving its element, in whatever order the positions are used
(for ([make-seq (in-list (list values
                               (lambda (pv) (in-pvector pv))
                               (lambda (pv) (in-pvector-reverse pv))
                               (lambda (pv) (in-parallel (in-pvector pv) (in-naturals)))
                         ) ; end list
                ) ; end in-list
      ] ; end make-seq
      [reverse? (in-list '(#f #f #t #f))]
     ) ; end clauses
  (for ([n (in-list '(1 8 9 31 32 33 40 64 65 127 128 129 200 1000 5000 40000))])
    (define pv (for/pvector ([i (in-range n)]) i))
    (define expected (if reverse?
                         (for/list ([i (in-range (sub1 n) -1 -1)]) i)
                         (for/list ([i (in-range n)]) i)
                     ) ; end if
    ) ; end define
    ;; every state of the sequence, first to last
    (define states
      (let loop ([state (call-with-values (lambda () (sequence-generate* (make-seq pv))) cons)])
        (if (car state)
            (cons state (loop (call-with-values (cdr state) cons)))
            '()
        ) ; end if
      ) ; end let
    ) ; end define
    (test expected map caar states)
    ;; go on from each state again: last to first, every 7th, first to last
    (define (following state)
      (define next (call-with-values (cdr state) cons))
      (and (car next) (caar next))
    ) ; end define
    (define expected-following (append (cdr expected) (list #f)))
    (test (reverse expected-following) map following (reverse states))
    (test (for/list ([e (in-list expected-following)] [i (in-naturals)] #:when (zero? (modulo i 7))) e)
          'every-7th
          (for/list ([s (in-list states)] [i (in-naturals)] #:when (zero? (modulo i 7))) (following s))
    ) ; end test
    (test expected-following map following states)
  ) ; end for
) ; end for

;; one sequence state used from several threads at once
(let ()
  (define n 5000)
  (define pv (for/pvector ([i (in-range n)]) i))
  (define-values (first-vals first-next) (sequence-generate* (in-parallel (in-pvector pv) (in-naturals))))
  (define (collect)
    (let loop ([vals first-vals] [next first-next] [acc '()])
      (if vals
          (let-values ([(new-vals new-next) (next)])
            (sleep 0)
            (loop new-vals new-next (cons (car vals) acc))
          ) ; end let-values
          (reverse acc)
      ) ; end if
    ) ; end let
  ) ; end define
  (define results (make-vector 4 #f))
  (for-each thread-wait
            (for/list ([t (in-range 4)])
              (thread (lambda () (vector-set! results t (collect))))
            ) ; end for/list
  ) ; end for-each
  (define expected (for/list ([i (in-range n)]) i))
  (for ([r (in-vector results)])
    (test #t equal? expected r)
  ) ; end for
) ; end let

(report-errs)
