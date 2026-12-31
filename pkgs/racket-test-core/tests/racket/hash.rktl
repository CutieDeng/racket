
(load-relative "loadtest.rktl")

(Section 'hash)

(require racket/hash
         (only-in '#%unsafe unsafe-impersonate-hash))

;; ----------------------------------------
;; Hash-key sorting:

(let ([u/apple (string->uninterned-symbol "apple")]
      [u/banana (string->uninterned-symbol "banana")]
      [u/coconut (string->uninterned-symbol "coconut")]
      [apple (string->unreadable-symbol "apple")]
      [banana (string->unreadable-symbol "banana")]
      [coconut (string->unreadable-symbol "coconut")])
  (test (list #f #t
              #\a #\b #\c #\u3BB
              (- (expt 2 79))
              -3 -2 -1
              0
              1/2 0.75 8.5f-1
              1 2 3
              (expt 2 79)
              u/apple u/banana u/coconut
              apple banana coconut
              'apple 'banana 'coconut 'coconut+
              '#:apple '#:banana '#:coconut
              "Apple"
              "apple" "banana" "coconut"
              #"Apple"
              #"apple" #"banana" #"coconut"
              null
              (void)
              eof)
        'ordered
        (hash-map (hash #t 'x
                        #f 'x
                        #\a 'a #\b 'b #\c 'c #\u3BB 'lam
                        1 'a 2 'b 3 'c
                        1/2 'n 0.75 'n 8.5f-1 'n
                        0 'z
                        -1 'a -2 'b -3 'c
                        (expt 2 79) 'b
                        (- (expt 2 79)) 'b
                        "Apple" 'a
                        "apple" 'a "banana" 'b "coconut" 'c
                        #"Apple" 'a
                        #"apple" 'a #"banana" 'b #"coconut" 'c
                        u/apple 'a u/banana 'b u/coconut 'c
                        apple 'a banana 'b coconut 'c
                        'apple 'a 'banana 'b 'coconut 'c 'coconut+ '+
                        '#:apple 'a '#:banana 'b '#:coconut 'c
                        null 'one
                        (void) 'one
                        eof 'one)
                  (lambda (k v) k)
                  #t)))

;; ----------------------------------------

(test #hash([4 . four] [3 . three] [1 . one] [2 . two])
      hash-union #hash([1 . one] [2 . two]) #hash([3 . three] [4 . four]))
(test #hash([four . 4] [three . 3] [one . 1] [two . 2])
      hash-union #hash([one . 1] [two . 1]) #hash([three . 3] [four . 4] [two . 1])
      #:combine +)
(test #hash([1 . 1] [2 . 2] [3 . 3] [4 . 4])
      hash-union #hash([1 . 1]) #hasheq([2 . 2] [3 . 3]) #hasheq([4 . 4]))
(test #hasheq([1 . 1] [2 . 2] [3 . 3] [4 . 4])
      hash-union #hasheq([1 . 1]) #hash([2 . 2] [3 . 3]) #hash([4 . 4]))
(test #hash([1 . -2] [2 . 2])
      hash-union #hash([1 . 1] [2 . 2]) #hash([1 . 3])
      #:combine -)

(test #hash([4 . four] [3 . three] [1 . one] [2 . two])
      hash-union #hash([1 . one]) (make-hash '([2 . two] [3 . three] [4 . four])))
(test #hash([four . 4] [three . 3] [one . 1] [two . 2])
      hash-union #hash([one . 1] [two . 1]) (make-hash '([two . 1] [three . 3] [four . 4]))
      #:combine +)
(test #hash([1 . 1] [2 . 2] [3 . 3] [4 . 4])
      hash-union #hash([1 . 1]) (make-hasheq '([2 . 2] [3 . 3])) (make-hasheq '([4 . 4])))
(test #hasheq([1 . 1] [2 . 2] [3 . 3] [4 . 4])
      hash-union #hasheq([1 . 1]) (make-hash '([2 . 2] [3 . 3])) (make-hash '([4 . 4])))
(test #hash([1 . -2] [2 . 2])
      hash-union #hash([1 . 1]) (make-hash '([1 . 3] [2 . 2]))
      #:combine -)

(test #hash((a . 5) (b . 7))
      hash-intersect #hash((a . 1) (b . 2) (c . 3)) #hash((a . 4) (b . 5))
      #:combine +)
(test #hash((a . 5) (b . -3))
      hash-intersect #hash((a . 1) (b . 2) (c . 3)) #hash((a . 4) (b . 5))
      #:combine/key
      (lambda (k v1 v2) (if (eq? k 'a) (+ v1 v2) (- v1 v2))))

;; Does hash-intersect preserve the kind of the hash?
(test (hasheq "a" 11)
      hash-intersect (hasheq "a" 1 (string #\a) 2 (string #\a) 3)
      (hasheq "a" 10 (string #\a) 20)
      #:combine +)

(let ()
  (define h (make-hash))
  (hash-union! h #hash([1 . one] [2 . two]))
  (hash-union! h #hash([3 . three] [4 . four]))
  (test #t
        equal?
        (hash-copy
         #hash([1 . one] [2 . two] [3 . three] [4 . four]))
        h))
(let ()
  (define h (make-hash))
  (hash-union! h #hash([one . 1] [two . 1]))
  (err/rt-test (hash-union! h #hash([three . 3] [four . 4] [two . 1])) exn:fail?))
(let ()
  (define h (make-hash))
  (hash-union! h #hash([one . 1] [two . 1]))
  (hash-union! h #hash([three . 3] [four . 4] [two . 1])
               #:combine/key (lambda (k x y) (+ x y)))
  (test #t
        equal?
        (hash-copy
         #hash([one . 1] [two . 2] [three . 3] [four . 4]))
        h))

;; ----------------------------------------
;; hash-filter, hash-filter-key, and hash-filter-value:

;; Filtering where key is a string and value is 1
(test (hash "one" 1)
      hash-filter
      (hash "one" 1 "two" 2 "three" 3)
      (λ (k v) (and (string? k) (= v 1))))

;; Filtering where value is "vegetable" and key is a symbol
(test (hash 'carrot "vegetable")
      hash-filter
      (hash 'apple "fruit" 'carrot "vegetable" 'banana "fruit")
      (λ (k v) (and (symbol? k) (string=? v "vegetable"))))

;; Filtering by key-value pairs where key is a list of numbers and value is a symbol
(test (hash (list 3 4) 'another-number-list (list 1 2) 'number-list)
      hash-filter
      (hash (list 1 2) 'number-list (list "a" "b") 'letter-list (list 3 4) 'another-number-list)
      (λ (k v) (and (list? k) (number? (car k)) (symbol? v))))

;; Filtering by key-value pairs where the value is in the list ["hot", "cold"] and key is a symbol
(test (hash 'summer "hot" 'winter "cold")
      hash-filter
      (hash 'spring "warm" 'summer "hot" 'autumn "cool" 'winter "cold")
      (λ (k v) (and (symbol? k) (member v '("hot" "cold")))))

;; Filtering by key-value pairs where the key is boolean
(test (hash #t 'truth #f 'falsehood)
      hash-filter
      (hash #t 'truth #f 'falsehood 'unknown 'mystery)
      (λ (k _) (boolean? k)))

;; Filtering by key-value pairs with eq? comparator
(test (hasheq #t "true")
      hash-filter
      (hasheq #f "false" #t "true")
      (λ (k v) (and (eq? k #t) (string=? v "true"))))

;; Filtering by key-value pairs with eqv? comparator
(test (hasheqv 2 "two")
      hash-filter
      (hasheqv 1 "one" 2 "two")
      (λ (k v) (and (eqv? k 2) (string=? v "two"))))

;; Mutable hash with equal-always?: filtering by key-value pairs
(test (make-hashalw (list (cons 'pear "fruit")))
      hash-filter
      (make-hashalw (list (cons 'apple "not-fruit") (cons 'pear "fruit")))
      (λ (k v) (and (equal-always? k 'pear) (string=? v "fruit"))))

;; Immutable hash with equal-always?: filtering by key-value pairs
(test (make-immutable-hashalw (list (cons 'cherry "fruit")))
      hash-filter
      (make-immutable-hashalw (list (cons 'apple "not-fruit") (cons 'cherry "fruit")))
      (λ (k v) (and (equal-always? k 'cherry) (string=? v "fruit"))))

;; Filtering by key-value pairs in an immutable hash table
(test (hash (list 1 2) 'pair)
      hash-filter
      (hash (list 1 2) 'pair #(3 4) 'vector)
      (λ (k v) (and (list? k) (symbol? v))))

;; Filtering by key-value pairs in a mutable hash table
(test (make-hash (list (cons 'b 2)))
      hash-filter
      (make-hash (list (cons 'a 1) (cons 'b 2)))
      (λ (_ v) (> v 1)))

;; Ephemerons with equal comparator
(test (make-ephemeron-hash (list (cons 'grape "fruit")))
      hash-filter
      (make-ephemeron-hash (list (cons 'grape "fruit") (cons 'lettuce "vegetable")))
      (λ (k v) (and (equal? k 'grape) (string=? v "fruit"))))

;; Ephemerons with eqv comparator
(test (make-ephemeron-hasheqv (list (cons 3.14 "pi")))
      hash-filter
      (make-ephemeron-hasheqv (list (cons 3.14 "pi") (cons 2.71 "e")))
      (λ (k v) (and (eqv? k 3.14) (string=? v "pi"))))

;; Filtering by key-value pairs in an ephemeron hash table with equal-always?
(let ([al1 (list 'a)]
      [al2 (list 'a)])
  (test (make-ephemeron-hashalw (list (cons al1 "list-a")))
        hash-filter
        (make-ephemeron-hashalw (list (cons al2 "list-a") (cons (list 'b) "list-b")))
        (λ (k v) (and (equal? k (list 'a)) (string=? v "list-a"))))
  (black-box al1)
  (black-box al2))

;; Weak hashes with equal comparator
(test (make-weak-hash (list (cons 'melon "fruit")))
      hash-filter
      (make-weak-hash (list (cons 'melon "fruit") (cons 'cucumber "vegetable")))
      (λ (k v) (and (equal? k 'melon) (string=? v "fruit"))))

;; Weak hashes with eqv comparator
(test (make-weak-hasheqv (list (cons 1.618 "golden")))
      hash-filter
      (make-weak-hasheqv (list (cons 1.618 "golden") (cons 0.618 "silver")))
      (λ (k v) (and (eqv? k 1.618) (string=? v "golden"))))

;; Filtering by key-value pairs in a weak hash table with equal-always?
(test (make-weak-hashalw (list (cons 'apple "fruit")))
      hash-filter
      (make-weak-hashalw (list (cons 'apple "fruit") (cons 'carrot "vegetable")))
      (λ (k v) (and (equal-always? k 'apple) (string=? v "fruit"))))

;; filtering by key with strings
(test (hash "one" 1)
      hash-filter-keys
      (hash "one" 1 "two" 2 "three" 3)
      (λ (k) (string=? k "one")))

;; filtering by value with strings
(test (hash 'carrot "vegetable")
      hash-filter-values
      (hash 'apple "fruit" 'carrot "vegetable" 'banana "fruit")
      (λ (v) (string=? v "vegetable")))

;; filtering by key with number lists
(test (hash (list 1 2) 'number-list)
      hash-filter-keys
      (hash (list 1 2) 'number-list (list "a" "b") 'letter-list)
      (λ (k) (list? k) (number? (car k))))

;; filtering by value with membership in list
(test (hash 'summer "hot" 'winter "cold")
      hash-filter-values
      (hash 'spring "warm" 'summer "hot" 'autumn "cool" 'winter "cold")
      (λ (v) (member v '("hot" "cold"))))

;; filtering by key with booleans
(test (hash #t 'truth #f 'falsehood)
      hash-filter-keys
      (hash #t 'truth #f 'falsehood 'unknown 'mystery)
      (λ (k) (boolean? k)))

;; test alternate equal implementations and for mutability
;; eq
(test (hasheq #t "true")
      hash-filter-keys
      (hasheq #f "false" #t "true")
      (λ (k) (eq? k #t)))

;;eqv
(test (hasheqv 2 "two")
      hash-filter-values
      (hasheqv 1 "one" 2 "two")
      (λ (v) (eqv? v "two")))

;; immutable
(test (hash (list 1 2) 'pair)
      hash-filter-keys
      (hash (list 1 2) 'pair #(3 4) 'vector)
      list?)

;; mutable
(test (make-hash (list (cons 'b 2)))
      hash-filter-values
      (make-hash (list (cons 'a 1) (cons 'b 2)))
      (λ (v) (> v 1)))

;; Ephemerons: filtering by key
(test (make-ephemeron-hash (list (cons 'a "ephemeron-a")))
      hash-filter-keys
      (make-ephemeron-hash (list (cons 'a "ephemeron-a") (cons 'b "ephemeron-b")))
      (λ (k) (equal? k 'a)))

;; Ephemerons: filtering by value
(test (make-ephemeron-hash (list (cons 'b "ephemeron-b")))
      hash-filter-values
      (make-ephemeron-hash (list (cons 'a "ephemeron-a") (cons 'b "ephemeron-b")))
      (λ (v) (string=? v "ephemeron-b")))

;; Weak hashes: filtering by key
(test (make-weak-hash (list (cons 'apple "fruit")))
      hash-filter-keys
      (make-weak-hash (list (cons 'apple "fruit") (cons "carrot" "vegetable")))
      (λ (k) (symbol? k)))

;; Weak hashes: filtering by value
(test (make-weak-hash (list (cons 'carrot "vegetable")))
      hash-filter-values
      (make-weak-hash (list (cons 'apple "fruit") (cons 'carrot "vegetable")))
      (λ (v) (string=? v "vegetable")))

;; Ephemerons with eqv?: filtering by key
(test (make-ephemeron-hasheqv (list (cons 1.0 "one")))
      hash-filter-keys
      (make-ephemeron-hasheqv (list (cons 1.0 "one") (cons 2.0 "two")))
      (λ (k) (eqv? k 1.0)))

;; Weak hashes with eqv?: filtering by value
(test (make-weak-hasheqv (list (cons 'number 2.0)))
      hash-filter-values
      (make-weak-hasheqv (list (cons 'number 2.0) (cons 'string "two")))
      (λ (v) (eqv? v 2.0)))

;; Ephemeron with equal-always?: filtering by key
(let ([al1 (list 'a)]
      [al2 (list 'a)])
  (test (make-ephemeron-hashalw (list (cons al1 "list-a")))
        hash-filter-keys
        (make-ephemeron-hashalw (list (cons al2 "list-a") (cons (list 'b) "list-b")))
        (λ (k) (equal? k (list 'a))))
  (black-box al1)
  (black-box al2))

;; Ephemeron with equal-always?: filtering by value
(test (make-ephemeron-hashalw (list (cons 'unique (vector 1 2 3))))
      hash-filter-values
      (make-ephemeron-hashalw (list (cons 'unique (vector 1 2 3)) (cons 'common (vector 4 5 6))))
      (λ (v) (equal? v (vector 1 2 3))))

;; Weak hash with equal-always?: filtering by key
(test (make-weak-hashalw (list (cons 'apple "fruit")))
      hash-filter-keys
      (make-weak-hashalw (list (cons 'apple "fruit") (cons 'carrot "vegetable")))
      (λ (k) (equal-always? k 'apple)))

;; Weak hash with equal-always?: filtering by value
(test (make-weak-hashalw (list (cons 'carrot "vegetable")))
      hash-filter-values
      (make-weak-hashalw (list (cons 'apple "fruit") (cons 'carrot "vegetable")))
      (λ (v) (equal-always? v "vegetable")))

(let ()
  (struct a (n m)
          #:property
          prop:equal+hash
          (list (lambda (a b eql) (and (= (a-n a) (a-n b))
                                  (= (a-m a) (a-m b))))
                (lambda (a hc) (a-n a))
                (lambda (a hc) (a-n a))))

  (define ht0 (hash (a 1 0) #t))
  ;; A hash table with two keys that have the same hash code
  (define ht1 (hash (a 1 0) #t
                    (a 1 2) #t))
  ;; Another hash table with the same two keys, plus another
  ;; with an extra key whose hash code is different but the
  ;; same in the last 5 bits:
  (define ht2 (hash (a 1 0) #t
                    (a 1 2) #t
                    (a 33 0) #t))
  ;; A hash table with no collision, but the same last
  ;; 5 bits for both keys:
  (define ht3 (hash (a 1 0) #t
                    (a 33 0) #t))
  ;; A hash with the same (colliding) keys as h1 but
  ;; different values:
  (define ht4 (hash (a 1 0) #f
                    (a 1 2) #f))

  ;; Subset must compare a collision node with a subtree node (that
  ;; contains a collision node):
  (test #t hash-keys-subset? ht1 ht2)

  (test #t hash-keys-subset? ht3 ht2)
  (test #t hash-keys-subset? ht0 ht3)

  (test #t hash-keys-subset? ht0 ht2)
  (test #t hash-keys-subset? ht0 ht1)
  (test #f hash-keys-subset? ht2 ht1)
  (test #f hash-keys-subset? ht2 ht0)
  (test #f hash-keys-subset? ht1 ht0)
  (test #f hash-keys-subset? ht1 ht3)

  ;; Equality of collision nodes:
  (test #f equal? ht1 ht4)
  (let ([ht4a (hash-set ht4 (a 1 0) #t)]
        [ht4b (hash-set ht4 (a 1 2) #t)]
        [ht5 (hash-set* ht4
                        (a 1 0) #t
                        (a 1 2) #t)])
    (test #f equal? ht1 ht4a)
    (test #f equal? ht1 ht4b)
    (test #t equal? ht1 ht5)))

(let ()
  (define-syntax (define-hash-iterations-tester stx)
    (syntax-case stx ()
     [(_ tag -in-hash -in-pairs -in-keys -in-values)
      #'(define-hash-iterations-tester tag
          -in-hash -in-hash -in-hash -in-hash
          -in-pairs -in-pairs -in-pairs -in-pairs
          -in-keys -in-keys -in-keys -in-keys
          -in-values -in-values -in-values -in-values)]
     [(_ tag
         -in-immut-hash -in-mut-hash -in-weak-hash -in-ephemeron-hash
         -in-immut-hash-pairs -in-mut-hash-pairs -in-weak-hash-pairs -in-ephemeron-hash-pairs
         -in-immut-hash-keys -in-mut-hash-keys -in-weak-hash-keys -in-ephemeron-hash-keys
         -in-immut-hash-values -in-mut-hash-values -in-weak-hash-values -in-ephemeron-hash-values)
      (with-syntax
       ([name
         (datum->syntax #'tag
           (string->symbol
             (format "test-hash-iters-~a" (syntax->datum #'tag))))])
       #'(define (name lst1 lst2)
          (define ht/immut (make-immutable-hash (map cons lst1 lst2)))
          (define ht/mut (make-hash (map cons lst1 lst2)))
          (define ht/weak (make-weak-hash (map cons lst1 lst2)))
          (define ht/ephemeron (make-ephemeron-hash (map cons lst1 lst2)))

          (define fake-ht/immut
            (chaperone-hash
                ht/immut
              (lambda (h k) (values k (lambda (h k v) v))) ; ref-proc
              (lambda (h k v) values k v) ; set-proc
              (lambda (h k) k) ; remove-proc
              (lambda (h k) k))) ; key-proc
          (define fake-ht/immut-unsafe
            (unsafe-impersonate-hash
                #f
                ht/immut
              (lambda (h k) (values k (lambda (h k v) v))) ; ref-proc
              (lambda (h k v) values k v) ; set-proc
              (lambda (h k) k) ; remove-proc
              (lambda (h k) k))) ; key-proc
          (define fake-ht/mut
            (impersonate-hash
                ht/mut
              (lambda (h k) (values k (lambda (h k v) v))) ; ref-proc
              (lambda (h k v) values k v) ; set-proc
              (lambda (h k) k) ; remove-proc
              (lambda (h k) k))) ; key-proc
          (define fake-ht/weak
            (impersonate-hash
                ht/weak
              (lambda (h k) (values k (lambda (h k v) v))) ; ref-proc
              (lambda (h k v) values k v) ; set-proc
              (lambda (h k) k) ; remove-proc
              (lambda (h k) k)))
          (define fake-ht/ephemeron
            (impersonate-hash
                ht/ephemeron
              (lambda (h k) (values k (lambda (h k v) v))) ; ref-proc
              (lambda (h k v) values k v) ; set-proc
              (lambda (h k) k) ; remove-proc
              (lambda (h k) k))) ; key-proc

          (define ht/immut/seq (-in-immut-hash ht/immut))
          (define ht/mut/seq (-in-mut-hash ht/mut))
          (define ht/weak/seq (-in-weak-hash ht/weak))
          (define ht/ephemeron/seq (-in-ephemeron-hash ht/ephemeron))
          (define ht/immut-pair/seq (-in-immut-hash-pairs ht/immut))
          (define ht/mut-pair/seq (-in-mut-hash-pairs ht/mut))
          (define ht/weak-pair/seq (-in-weak-hash-pairs ht/weak))
          (define ht/ephemeron-pair/seq (-in-ephemeron-hash-pairs ht/ephemeron))
          (define ht/immut-keys/seq (-in-immut-hash-keys ht/immut))
          (define ht/mut-keys/seq (-in-mut-hash-keys ht/mut))
          (define ht/weak-keys/seq (-in-weak-hash-keys ht/weak))
          (define ht/ephemeron-keys/seq (-in-ephemeron-hash-keys ht/ephemeron))
          (define ht/immut-vals/seq (-in-immut-hash-values ht/immut))
          (define ht/mut-vals/seq (-in-mut-hash-values ht/mut))
          (define ht/weak-vals/seq (-in-weak-hash-values ht/weak))
          (define ht/ephemeron-vals/seq (-in-ephemeron-hash-values ht/ephemeron))

          (test #t =
           (for/sum ([(k v) (-in-immut-hash ht/immut)]) (+ k v))
           (for/sum ([(k v) (-in-mut-hash ht/mut)]) (+ k v))
           (for/sum ([(k v) (-in-weak-hash ht/weak)]) (+ k v))
           (for/sum ([(k v) (-in-ephemeron-hash ht/ephemeron)]) (+ k v))
           (for/sum ([(k v) (-in-immut-hash fake-ht/immut)]) (+ k v))
           (for/sum ([(k v) (-in-immut-hash fake-ht/immut-unsafe)]) (+ k v))
           (for/sum ([(k v) (-in-mut-hash fake-ht/mut)]) (+ k v))
           (for/sum ([(k v) (-in-weak-hash fake-ht/weak)]) (+ k v))
           (for/sum ([(k v) (-in-ephemeron-hash fake-ht/ephemeron)]) (+ k v))
           (for/sum ([(k v) ht/immut/seq]) (+ k v))
           (for/sum ([(k v) ht/mut/seq]) (+ k v))
           (for/sum ([(k v) ht/weak/seq]) (+ k v))
           (for/sum ([(k v) ht/ephemeron/seq]) (+ k v))
           (for/sum ([k+v (-in-immut-hash-pairs ht/immut)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-mut-hash-pairs ht/mut)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-weak-hash-pairs ht/weak)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-ephemeron-hash-pairs ht/ephemeron)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-immut-hash-pairs fake-ht/immut)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-immut-hash-pairs fake-ht/immut-unsafe)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-mut-hash-pairs fake-ht/mut)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-weak-hash-pairs fake-ht/weak)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v (-in-ephemeron-hash-pairs fake-ht/ephemeron)])
             (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v ht/immut-pair/seq]) (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v ht/mut-pair/seq]) (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v ht/weak-pair/seq]) (+ (car k+v) (cdr k+v)))
           (for/sum ([k+v ht/ephemeron-pair/seq]) (+ (car k+v) (cdr k+v)))
           (+ (for/sum ([k (-in-immut-hash-keys ht/immut)]) k)
              (for/sum ([v (-in-immut-hash-values ht/immut)]) v))
           (+ (for/sum ([k (-in-mut-hash-keys ht/mut)]) k)
              (for/sum ([v (-in-mut-hash-values ht/mut)]) v))
           (+ (for/sum ([k (-in-weak-hash-keys ht/weak)]) k)
              (for/sum ([v (-in-weak-hash-values ht/weak)]) v))
           (+ (for/sum ([k (-in-ephemeron-hash-keys ht/ephemeron)]) k)
              (for/sum ([v (-in-ephemeron-hash-values ht/ephemeron)]) v))
           (+ (for/sum ([k (-in-immut-hash-keys fake-ht/immut)]) k)
              (for/sum ([v (-in-immut-hash-values fake-ht/immut)]) v))
           (+ (for/sum ([k (-in-immut-hash-keys fake-ht/immut-unsafe)]) k)
              (for/sum ([v (-in-immut-hash-values fake-ht/immut-unsafe)]) v))
           (+ (for/sum ([k (-in-mut-hash-keys fake-ht/mut)]) k)
              (for/sum ([v (-in-mut-hash-values fake-ht/mut)]) v))
           (+ (for/sum ([k (-in-weak-hash-keys fake-ht/weak)]) k)
              (for/sum ([v (-in-weak-hash-values fake-ht/weak)]) v))
           (+ (for/sum ([k (-in-ephemeron-hash-keys fake-ht/ephemeron)]) k)
              (for/sum ([v (-in-ephemeron-hash-values fake-ht/ephemeron)]) v))
           (+ (for/sum ([k ht/immut-keys/seq]) k)
              (for/sum ([v ht/immut-vals/seq]) v))
           (+ (for/sum ([k ht/mut-keys/seq]) k)
              (for/sum ([v ht/mut-vals/seq]) v))
           (+ (for/sum ([k ht/weak-keys/seq]) k)
              (for/sum ([v ht/weak-vals/seq]) v))
           (+ (for/sum ([k ht/ephemeron-keys/seq]) k)
              (for/sum ([v ht/ephemeron-vals/seq]) v)))

          (test #t =
           (for/sum ([(k v) (-in-immut-hash ht/immut)]) k)
           (for/sum ([(k v) (-in-mut-hash ht/mut)]) k)
           (for/sum ([(k v) (-in-weak-hash ht/weak)]) k)
           (for/sum ([(k v) (-in-ephemeron-hash ht/ephemeron)]) k)
           (for/sum ([(k v) (-in-immut-hash fake-ht/immut)]) k)
           (for/sum ([(k v) (-in-immut-hash fake-ht/immut-unsafe)]) k)
           (for/sum ([(k v) (-in-mut-hash fake-ht/mut)]) k)
           (for/sum ([(k v) (-in-weak-hash fake-ht/weak)]) k)
           (for/sum ([(k v) (-in-ephemeron-hash fake-ht/ephemeron)]) k)
           (for/sum ([(k v) ht/immut/seq]) k)
           (for/sum ([(k v) ht/mut/seq]) k)
           (for/sum ([(k v) ht/weak/seq]) k)
           (for/sum ([(k v) ht/ephemeron/seq]) k)
           (for/sum ([k+v (-in-immut-hash-pairs ht/immut)]) (car k+v))
           (for/sum ([k+v (-in-mut-hash-pairs ht/mut)]) (car k+v))
           (for/sum ([k+v (-in-weak-hash-pairs ht/weak)]) (car k+v))
           (for/sum ([k+v (-in-ephemeron-hash-pairs ht/ephemeron)]) (car k+v))
           (for/sum ([k+v (-in-immut-hash-pairs fake-ht/immut)]) (car k+v))
           (for/sum ([k+v (-in-immut-hash-pairs fake-ht/immut-unsafe)]) (car k+v))
           (for/sum ([k+v (-in-mut-hash-pairs fake-ht/mut)]) (car k+v))
           (for/sum ([k+v (-in-weak-hash-pairs fake-ht/weak)]) (car k+v))
           (for/sum ([k+v (-in-ephemeron-hash-pairs fake-ht/ephemeron)]) (car k+v))
           (for/sum ([k+v ht/immut-pair/seq]) (car k+v))
           (for/sum ([k+v ht/mut-pair/seq]) (car k+v))
           (for/sum ([k+v ht/weak-pair/seq]) (car k+v))
           (for/sum ([k+v ht/ephemeron-pair/seq]) (car k+v))
           (for/sum ([k (-in-immut-hash-keys ht/immut)]) k)
           (for/sum ([k (-in-mut-hash-keys ht/mut)]) k)
           (for/sum ([k (-in-weak-hash-keys ht/weak)]) k)
           (for/sum ([k (-in-ephemeron-hash-keys ht/ephemeron)]) k)
           (for/sum ([k (-in-immut-hash-keys fake-ht/immut)]) k)
           (for/sum ([k (-in-immut-hash-keys fake-ht/immut-unsafe)]) k)
           (for/sum ([k (-in-mut-hash-keys fake-ht/mut)]) k)
           (for/sum ([k (-in-weak-hash-keys fake-ht/weak)]) k)
           (for/sum ([k (-in-ephemeron-hash-keys fake-ht/ephemeron)]) k)
           (for/sum ([k ht/immut-keys/seq]) k)
           (for/sum ([k ht/mut-keys/seq]) k)
           (for/sum ([k ht/weak-keys/seq]) k)
           (for/sum ([k ht/ephemeron-keys/seq]) k))

          (test #t =
           (for/sum ([(k v) (-in-immut-hash ht/immut)]) v)
           (for/sum ([(k v) (-in-mut-hash ht/mut)]) v)
           (for/sum ([(k v) (-in-weak-hash ht/weak)]) v)
           (for/sum ([(k v) (-in-ephemeron-hash ht/ephemeron)]) v)
           (for/sum ([(k v) (-in-immut-hash fake-ht/immut)]) v)
           (for/sum ([(k v) (-in-immut-hash fake-ht/immut-unsafe)]) v)
           (for/sum ([(k v) (-in-mut-hash fake-ht/mut)]) v)
           (for/sum ([(k v) (-in-weak-hash fake-ht/weak)]) v)
           (for/sum ([(k v) (-in-ephemeron-hash fake-ht/ephemeron)]) v)
           (for/sum ([(k v) ht/immut/seq]) v)
           (for/sum ([(k v) ht/mut/seq]) v)
           (for/sum ([(k v) ht/weak/seq]) v)
           (for/sum ([(k v) ht/ephemeron/seq]) v)
           (for/sum ([k+v (-in-immut-hash-pairs ht/immut)]) (cdr k+v))
           (for/sum ([k+v (-in-mut-hash-pairs ht/mut)]) (cdr k+v))
           (for/sum ([k+v (-in-weak-hash-pairs ht/weak)]) (cdr k+v))
           (for/sum ([k+v (-in-ephemeron-hash-pairs ht/ephemeron)]) (cdr k+v))
           (for/sum ([k+v (-in-immut-hash-pairs fake-ht/immut)]) (cdr k+v))
           (for/sum ([k+v (-in-immut-hash-pairs fake-ht/immut-unsafe)]) (cdr k+v))
           (for/sum ([k+v (-in-mut-hash-pairs fake-ht/mut)]) (cdr k+v))
           (for/sum ([k+v (-in-weak-hash-pairs fake-ht/weak)]) (cdr k+v))
           (for/sum ([k+v (-in-ephemeron-hash-pairs fake-ht/ephemeron)]) (cdr k+v))
           (for/sum ([k+v ht/immut-pair/seq]) (cdr k+v))
           (for/sum ([k+v ht/mut-pair/seq]) (cdr k+v))
           (for/sum ([k+v ht/weak-pair/seq]) (cdr k+v))
           (for/sum ([k+v ht/ephemeron-pair/seq]) (cdr k+v))
           (for/sum ([v (-in-immut-hash-values ht/immut)]) v)
           (for/sum ([v (-in-mut-hash-values ht/mut)]) v)
           (for/sum ([v (-in-weak-hash-values ht/weak)]) v)
           (for/sum ([v (-in-ephemeron-hash-values ht/ephemeron)]) v)
           (for/sum ([v (-in-immut-hash-values fake-ht/immut)]) v)
           (for/sum ([v (-in-immut-hash-values fake-ht/immut-unsafe)]) v)
           (for/sum ([v (-in-mut-hash-values fake-ht/mut)]) v)
           (for/sum ([v (-in-weak-hash-values fake-ht/weak)]) v)
           (for/sum ([v (-in-ephemeron-hash-values fake-ht/ephemeron)]) v)
           (for/sum ([v ht/immut-vals/seq]) v)
           (for/sum ([v ht/mut-vals/seq]) v)
           (for/sum ([v ht/weak-vals/seq]) v)
           (for/sum ([v ht/ephemeron-vals/seq]) v))))]))
  (define-hash-iterations-tester generic
    in-hash in-hash-pairs in-hash-keys in-hash-values)
  (define-hash-iterations-tester specific
    in-immutable-hash in-mutable-hash in-weak-hash in-ephemeron-hash
    in-immutable-hash-pairs in-mutable-hash-pairs in-weak-hash-pairs in-ephemeron-hash-pairs
    in-immutable-hash-keys in-mutable-hash-keys in-weak-hash-keys in-ephemeron-hash-keys
    in-immutable-hash-values in-mutable-hash-values in-weak-hash-values in-ephemeron-hash-values)

  (define lst1 (build-list 10 values))
  (define lst2 (build-list 10 add1))
  (test-hash-iters-generic lst1 lst2)
  (test-hash-iters-specific lst1 lst2)
  (define lst3 (build-list 100000 values))
  (define lst4 (build-list 100000 add1))
  (test-hash-iters-generic lst3 lst4)
  (test-hash-iters-specific lst3 lst4))


;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
; Use keys that are a multiple of a power of 2 to
; get "almost" collisions that force the hash table
; to use a deeper tree.

(let ()
  (define vals (for/list ([j (in-range 100)]) (add1 j)))
  (define sum-vals (for/sum ([v (in-list vals)]) v))
  (for ([shift (in-range 150)])
    (define keys (for/list ([j (in-range 100)])
                   (arithmetic-shift j shift)))
    ; test first the weak table to ensure the keys are not collected
    (define ht/weak (make-weak-hash (map cons keys vals)))
    (define sum-ht/weak (for/sum ([v (in-weak-hash-values ht/weak)]) v))
    (define ht/mut (make-hash (map cons keys vals)))
    (define sum-ht/mut (for/sum ([v (in-mutable-hash-values ht/mut)]) v))
    (define ht/immut (make-immutable-hash (map cons keys vals)))
    (define sum-ht/immut (for/sum ([v (in-immutable-hash-values ht/immut)]) v))
    (test #t = sum-vals sum-ht/weak sum-ht/mut sum-ht/immut)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ()
  (define err-msg "no element at index")

;; Check that unsafe-weak-hash-iterate- ops do not segfault
;; when a key is collected before access; throw exception instead.
;; They are used for safe iteration in in-weak-hash- sequence forms
  (let ()
    (define ht #f)

    (define lst (build-list 10 add1))
    (set! ht (make-weak-hash `((,lst . val))))

    (define i (hash-iterate-first ht))

    ;; everything ok
    (test #t number? i)
    (test #t list? (hash-iterate-key ht i))
    (test #t equal? (hash-iterate-value ht i) 'val)
    (test #t equal? (cdr (hash-iterate-pair ht i)) 'val)
    (test #t equal?
          (call-with-values (lambda () (hash-iterate-key+value ht i)) cons)
          '((1 2 3 4 5 6 7 8 9 10) . val))
    (test #f hash-iterate-next ht i)

    ;; keep `lst` live until here
    (test #t eq? lst (hash-iterate-key ht i))

    (unless (eq? 'cgc (system-type 'gc))
      ;; collect key, everything should error
      (collect-garbage)
      (test #t boolean? (hash-iterate-first ht))
      (err/rt-test (hash-iterate-key ht i) exn:fail:contract? err-msg)
      (err/rt-test (hash-iterate-value ht i) exn:fail:contract? err-msg)
      (err/rt-test (hash-iterate-pair ht i) exn:fail:contract? err-msg)
      (err/rt-test (hash-iterate-key+value ht i) exn:fail:contract? err-msg)
      (test #f hash-iterate-next ht i)))

;; Check that unsafe mutable hash table operations do not segfault
;; after getting valid index from unsafe-mutable-hash-iterate-first and -next.
;; Throw exception instead since they're used for safe iteration
  (let ()
    (define ht (make-hash '((a . b))))

    (define i (hash-iterate-first ht))

    ;; everything ok
    (test #t number? i)
    (test #t equal? (hash-iterate-key ht i) 'a)
    (test #t equal? (hash-iterate-value ht i) 'b)
    (test #t equal? (hash-iterate-pair ht i) '(a . b))
    (test #t equal?
          (call-with-values (lambda () (hash-iterate-key+value ht i)) cons)
          '(a . b))
    (test #t boolean? (hash-iterate-next ht i))

    ;; remove element, everything should error
    (hash-remove! ht 'a)
    (test #t boolean? (hash-iterate-first ht))
    (err/rt-test (hash-iterate-key ht i) exn:fail:contract? err-msg)
    (err/rt-test (hash-iterate-value ht i) exn:fail:contract? err-msg)
    (err/rt-test (hash-iterate-pair ht i) exn:fail:contract? err-msg)
    (err/rt-test (hash-iterate-key+value ht i) exn:fail:contract? err-msg)
    (test #f hash-iterate-next ht i))


  (let ()
    (define ht (make-weak-hash '((a . b))))

    (define i (hash-iterate-first ht))

    ;; everything ok
    (test #t number? i)
    (test #t equal? (hash-iterate-key ht i) 'a)
    (test #t equal? (hash-iterate-value ht i) 'b)
    (test #t equal? (hash-iterate-pair ht i) '(a . b))
    (test #t equal? (call-with-values
                        (lambda () (hash-iterate-key+value ht i)) cons)
                    '(a . b))
    (test #t boolean? (hash-iterate-next ht i))

    ;; remove element, everything should error
    (hash-remove! ht 'a)
    (test #t boolean? (hash-iterate-first ht))
    (err/rt-test (hash-iterate-key ht i) exn:fail:contract?)
    (err/rt-test (hash-iterate-value ht i) exn:fail:contract?)
    (err/rt-test (hash-iterate-pair ht i) exn:fail:contract?)
    (err/rt-test (hash-iterate-key+value ht i) exn:fail:contract?)
    (test #f hash-iterate-next ht i)))

;; ----------------------------------------

(define-syntax-rule (hash-remove-iterate-test make-hash (X ...) in-hash-X sel)
  (let ([ht (make-hash)])
    (arity-test in-hash-X 1 2)
    (test 'in-hash-X object-name in-hash-X)
    (define keys (for/list ([k (in-range 10)])
                   (gensym)))
    (define (add-keys!)
      (for ([k (in-list keys)]
            [i (in-naturals)])
        (hash-set! ht k i)))
    (add-keys!)
    (test 5 '(remove-during-loop make-hash in-hash-X)
          (for/sum ([(X ...) (in-hash-X ht #f)]
                    [i (in-naturals)])
            (when (= i 4)
              (for ([k (in-list keys)])
                (hash-remove! ht k)))
            (if (sel X ...) 1 0)))
    (add-keys!)
    (test 'ok '(remove-during-loop make-hash in-hash-X)
          (for/fold ([v 'ok]) ([(X ...) (in-hash-X ht #f)]
                               [i (in-naturals)])
            (when (= i 4)
              (set! keys #f)
              (collect-garbage))
            v))))

(define-syntax-rule (hash-remove-iterate-test* [make-hash ...] (X ...) in-hash-X in-Y-hash-X sel)
  (begin
    (hash-remove-iterate-test make-hash (X ...) in-hash-X sel) ...
    (hash-remove-iterate-test make-hash (X ...) in-Y-hash-X sel) ...))

(hash-remove-iterate-test* [make-hash make-hasheq make-hasheqv make-hashalw]
                          (k v) in-hash in-mutable-hash and)
(hash-remove-iterate-test* [make-hash make-hasheq make-hasheqv make-hashalw]
                          (k) in-hash-keys in-mutable-hash-keys values)
(hash-remove-iterate-test* [make-hash make-hasheq make-hasheqv make-hashalw]
                          (v) in-hash-values in-mutable-hash-values values)
(hash-remove-iterate-test* [make-hash make-hasheq make-hasheqv make-hashalw]
                           (p) in-hash-pairs in-mutable-hash-pairs car)

(hash-remove-iterate-test* [make-weak-hash make-weak-hasheq make-weak-hasheqv make-weak-hashalw]
                          (k v) in-hash in-weak-hash and)
(hash-remove-iterate-test* [make-weak-hash make-weak-hasheq make-weak-hasheqv make-weak-hashalw]
                          (k) in-hash-keys in-weak-hash-keys values)
(hash-remove-iterate-test* [make-weak-hash make-weak-hasheq make-weak-hasheqv make-weak-hashalw]
                          (v) in-hash-values in-weak-hash-values values)
(hash-remove-iterate-test* [make-weak-hash make-weak-hasheq make-weak-hasheqv make-weak-hashalw]
                           (p) in-hash-pairs in-weak-hash-pairs car)

;; ----------------------------------------
;; weak and ephemeron hash tables

(unless (eq? 'cgc (system-type 'gc))
  (let ([wht (make-weak-hash)]
        [eht (make-ephemeron-hash)])
    (define key1 (gensym "key"))
    (define key2 (gensym "key"))
    (define key3 (gensym "key"))

    (hash-set! wht key1 (list key1))
    (hash-set! wht key2 'ok)
    (hash-set! wht key3 'not-key3)
    (hash-set! eht key1 (list key1))
    (hash-set! eht key2 'ok)
    (hash-set! eht key3 (box key3))

    (test (list key1) hash-ref wht key1)
    (test 'ok hash-ref wht key2)
    (test (list key1) hash-ref eht key1)
    (test 'ok hash-ref eht key2)

    (collect-garbage)

    (test 1 values (hash-count wht))
    (test 1 values (hash-count eht))

    (test (list key1) hash-ref wht key1)
    (test (list key1) hash-ref eht key1)

    (void)))

;; ----------------------------------------
;; hash-ref-key

(let ()
  (arity-test hash-ref-key 2 3)

  (define (test-hash-ref-key ht eql? expected-retained-key expected-excised-key)
    (define actual-retained-key (hash-ref-key ht expected-excised-key))
    (define non-key (gensym 'nope))
    (test #t eql? expected-retained-key expected-excised-key)
    (test #t eq? actual-retained-key expected-retained-key)
    (test (eq? eql? eq?) eq? actual-retained-key expected-excised-key)
    (test #t eq? (hash-ref-key ht non-key 'absent) 'absent)
    (test #t eq? (hash-ref-key ht non-key (lambda () 'absent)) 'absent)
    (err/rt-test (hash-ref-key ht non-key) exn:fail:contract?))

  (define (test-hash-ref-key/mut ht eql? expected-retained-key expected-excised-key)
    (hash-set! ht expected-retained-key 'here)
    (hash-set! ht expected-excised-key 'there)
    (test-hash-ref-key ht eql? expected-retained-key expected-excised-key))

  (define (test-hash-ref-key/immut ht eql? expected-retained-key expected-excised-key)
    (define ht1 (hash-set (hash-set ht expected-excised-key 'here)
                          expected-retained-key
                          'there))
    (test-hash-ref-key ht1 eql? expected-retained-key expected-excised-key))

  ;; equal?-based hashes
  (let* ([k1 "hello"]
         [k2 (substring k1 0)])
    (test-hash-ref-key/mut (make-hash) equal? k1 k2)
    (test-hash-ref-key/mut (make-weak-hash) equal? k1 k2)
    (test-hash-ref-key/immut (hash) equal? k1 k2))

  ;; equal-always?-based hashes
  (let* ([k1 "hello"]
         [k2 (string->immutable-string (substring k1 0))])
    (test-hash-ref-key/mut (make-hashalw) equal-always? k1 k2)
    (test-hash-ref-key/mut (make-weak-hashalw) equal-always? k1 k2)
    (test-hash-ref-key/immut (hashalw) equal-always? k1 k2))

  ;; eqv?-based hashes
  (let ([k1 (expt 2 64)]
        [k2 (expt 2 64)])
    (test-hash-ref-key/mut (make-hasheqv) eqv? k1 k2)
    (test-hash-ref-key/mut (make-weak-hasheqv) eqv? k1 k2)
    (test-hash-ref-key/immut (hasheqv) eqv? k1 k2))

  ;; eq?-based hashes
  (test-hash-ref-key/mut (make-hasheqv) eq? 'foo 'foo)
  (test-hash-ref-key/mut (make-weak-hasheqv) eq? 'foo 'foo)
  (test-hash-ref-key/immut (hasheqv) eq? 'foo 'foo))

;; ----------------------------------------
;; Run a GC concurrent to `hash-for-each` or `hash-map`
;; to make sure a disappearing key doesn't break the
;; iteration

(define (check-concurrent-gc-of-keys hash-iterate)
  (define gc-thread
    (thread
     (lambda ()
       (let loop ([n 10])
         (unless (zero? n)
           (collect-garbage)
           (sleep)
           (loop (sub1 n)))))))

  (let loop ()
    (unless (thread-dead? gc-thread)
      (let ([ls (for/list ([i 100])
                  (gensym))])
        (define ht (make-weak-hasheq))
        (for ([e (in-list ls)])
          (hash-set! ht e 0))
        ;; `ls` is unreferenced here here on
        (define counter 0)
        (hash-iterate
         ht
         (lambda (k v)
           (set! counter (add1 counter))
           'ok))
        '(printf "~s @ ~a\n" counter j))
      (loop))))

(check-concurrent-gc-of-keys hash-for-each)
(check-concurrent-gc-of-keys hash-map)
(check-concurrent-gc-of-keys (lambda (ht proc)
                               (equal? ht (hash-copy ht))))
(check-concurrent-gc-of-keys (lambda (ht proc)
                               (equal-hash-code ht)))

;; ----------------------------------------
;; Make sure a new `equal?`-based key is used when the "new" value is
;; `eq?` to the old one:

(let ()
  (define ht (hash))
  (define f (string-copy "apple"))
  (define g (string-copy "apple"))
  (define ht2 (hash-set (hash-set ht f 1) g 1))
  (test 1 hash-count ht2)
  (test #t eq? (car (hash-keys ht2)) g))

;; ----------------------------------------
;; Regression test to make sure all elements are still
;; reachable by iteration in a copy of a mutable hash table:

(let ([ht (make-hash)])
  (for ([i 113])
    (hash-set! ht i 1))

  (define new-ht (hash-copy ht))

  (test (hash-count ht) hash-count new-ht)
  (test (for/sum ([k (in-hash-keys ht)])
          k)
        'sum
        (for/sum ([k (in-hash-keys new-ht)])
          k))
  (test (hash-count ht)
        'count
        (for/sum ([v (in-hash-values new-ht)])
          v)))

;; ----------------------------------------
;; Make sure hash-table iteration can call an applicable struct

(let ()
  (struct proc (f) #:property prop:procedure (struct-field-index f))

  (test '(2) hash-map (hash 'one 1) (proc (lambda (k v) (add1 v))))
  (test '(2) hash-map (hasheq 'one 1) (proc (lambda (k v) (add1 v))))
  (test '(2) hash-map (hasheqv 'one 1) (proc (lambda (k v) (add1 v))))
  (test '(2) hash-map (hashalw 'one 1) (proc (lambda (k v) (add1 v))))

  (test (void) hash-for-each (hash 'one 1) (proc void))
  (test (void) hash-for-each (hasheq 'one 1) (proc void))
  (test (void) hash-for-each (hasheqv 'one 1) (proc void))
  (test (void) hash-for-each (hashalw 'one 1) (proc void))

  (test (hash 'one 2) hash-map/copy (hash 'one 1) (proc (lambda (k v) (values k (add1 v)))))
  (test (hasheq 'one 2) hash-map/copy (hasheq 'one 1) (proc (lambda (k v) (values k (add1 v)))))
  (test (hasheqv 'one 2) hash-map/copy (hasheqv 'one 1) (proc (lambda (k v) (values k (add1 v)))))
  (test (hashalw 'one 2) hash-map/copy (hashalw 'one 1) (proc (lambda (k v) (values k (add1 v)))))

  (test (hash 'one 2)
        hash-map/copy
        (make-hash '((one . 1)))
        (proc (lambda (k v) (values k (add1 v))))
        #:kind 'immutable)
  (test (hasheq 'one 2)
        hash-map/copy
        (make-hasheq '((one . 1)))
        (proc (lambda (k v) (values k (add1 v))))
        #:kind 'immutable)
  (test (hasheqv 'one 2)
        hash-map/copy
        (make-hasheqv '((one . 1)))
        (proc (lambda (k v) (values k (add1 v))))
        #:kind 'immutable)
  (test (hashalw 'one 2)
        hash-map/copy
        (make-hashalw '((one . 1)))
        (proc (lambda (k v) (values k (add1 v))))
        #:kind 'immutable))

;; ----------------------------------------

(for ([make-hash (in-list (list make-hash make-weak-hash make-ephemeron-hash))]
      [hash-clear! (in-list (list hash-clear!
                                  (lambda (ht)
                                    (hash-for-each ht (lambda (k v) (hash-remove! ht k))))))]
      [op (in-list (list
                    (lambda (ht ht2) (hash-set! ht ht #t))
                    (lambda (ht ht2) (equal? ht ht2))
                    (lambda (ht ht2) (equal-hash-code ht))
                    (lambda (ht ht2) (equal-secondary-hash-code ht))
                    (lambda (ht ht2) (hash-map ht (lambda (k v) (hash-clear! ht) k)))
                    (lambda (ht ht2) (hash-for-each ht (lambda (k v) (hash-clear! ht) k)))))])
  (define amok? #f)

  (define ht (make-hash))
  (define ht2 (make-hash))

  (struct a (x)
    #:property prop:equal+hash (list (lambda (a1 a2 eql?)
                                       (when amok?
                                         (hash-clear! ht))
                                       (eql? (a-x a1) (a-x a2)))
                                     (lambda (a1 hc)
                                       (when amok?
                                         (hash-clear! ht))
                                       (a-x a1))
                                     (lambda (a2 hc)
                                       (when amok?
                                         (hash-clear! ht))
                                       (a-x a2))))

  (define saved null)
  (define (save v)
    (set! saved (cons v saved))
    v)

  (for ([i (in-range 1000)])
    (hash-set! ht (save (a i)) #t)
    (hash-set! ht2 (save (a i)) #t))

  (set! amok? #t)

  ;; This operation can get stuck or raise an exception,
  ;; but it should not crash
  (let* ([fail? #f]
         [t (thread
             (lambda ()
               (with-handlers ([exn:fail:contract? void]
                               [exn:fail? (lambda (x)
                                            (set! fail? #t)
                                            (raise x))])
                 (op ht ht2))))])
    (sync (system-idle-evt))
    (test #f `(no-crash? ,op) fail?)))

;; ----------------------------------------
;; check `hash-keys` on a table with weakly held keys:

(test #t 'hash-keys
      (for/and ([i 10000])
        (define ht (make-weak-hasheq))
        (for ([i (in-range 1000)])
          (hash-set! ht (number->string i) i))
        (list? (hash-keys ht))))

;; ----------------------------------------

(test #t hash-ephemeron? (hash-copy-clear (make-ephemeron-hash)))
(test #t hash-ephemeron? (hash-copy-clear (make-ephemeron-hasheq)))
(test #t hash-ephemeron? (hash-copy-clear (make-ephemeron-hasheqv)))
(test #t hash-ephemeron? (hash-copy-clear (make-ephemeron-hashalw)))

(test #f hash-ephemeron? (hash-copy-clear (make-hash)))
(test #f hash-ephemeron? (hash-copy-clear (make-hasheq)))
(test #f hash-ephemeron? (hash-copy-clear (make-hasheqv)))
(test #f hash-ephemeron? (hash-copy-clear (make-hashalw)))

(test #t hash-equal? (hash-copy-clear (make-ephemeron-hash)))
(test #t hash-eq? (hash-copy-clear (make-ephemeron-hasheq)))
(test #t hash-eqv? (hash-copy-clear (make-ephemeron-hasheqv)))
(test #t hash-equal-always? (hash-copy-clear (make-ephemeron-hashalw)))

;; ----------------------------------------

(for ([make-immutable-hash
       (in-cycle
        (list make-immutable-hash make-immutable-hasheq make-immutable-hasheqv))]
      [make-hash
       (in-list
        (list make-immutable-hash make-immutable-hasheq make-immutable-hasheqv
              make-hash make-hasheq make-hasheqv
              make-weak-hash make-weak-hasheq make-weak-hasheqv
              make-ephemeron-hash make-ephemeron-hasheq make-ephemeron-hasheqv))])
  (define (10*v k v) (values k (* 10 v)))
  (test (make-hash '((a . 10) (b . 20))) hash-map/copy (make-hash '((a . 1) (b . 2))) 10*v)
  (test (make-immutable-hash '((a . 10) (b . 20)))
        hash-map/copy
        (make-hash '((a . 1) (b . 2)))
        10*v
        #:kind 'immutable))

;; ----------------------------------------
;; regression test to make sure this doesn't take too long:

(test #t integer? (equal-hash-code (- (expt 2 10000000))))

;; ----------------------------------------

(let* ([ht
        (for/fold ([ht #hash()]) ([i (in-range 100000)])
          (hash-set ht (equal-hash-code (hash i #t)) #t))]
       [ht
        (for/fold ([ht ht]) ([i (in-range 100000)])
          (hash-set ht (equal-hash-code (hash (number->string i) #t)) #t))]
       [ht
        (for/fold ([ht ht]) ([i (in-range 100000)])
          (hash-set ht (equal-hash-code (list i)) #t))]
       [ht
        (for/fold ([ht ht]) ([i (in-range 100000)])
          (hash-set ht (equal-hash-code (vector i)) #t))]
       [ht
        (for/fold ([ht ht]) ([i (in-range 1000)])
          (hash-set ht (equal-hash-code (hash (integer->char i) #t)) #t))])
  ;; allow some collisions, at worst 2 collisions per key; at the time of
  ;; writing, we expect collisions with chars, but not other collisions
  (test #t > (hash-count ht) 200000))

(let ([ht
       (for*/fold ([ht #hash()]) ([x (in-range 320)]
                                  [y (in-range 320)])
         (hash-set ht (equal-hash-code (make-rectangular x y)) #t))])
  ;; 320*320 = 102400 distinct complex numbers; allow some collisions
  (test #t > (hash-count ht) 100000))

(let ([ht
       (for*/fold ([ht #hash()]) ([n (in-range 1 321)]
                                  [d (in-range 1 321)])
         (hash-set ht (equal-hash-code (/ n d)) #t))])
  ;; 62463 distinct rationals in the grid; allow some collisions
  (test #t > (hash-count ht) 50000))

;; ----------------------------------------
;; Check that no keys are lost during mutating traversal
;; that doesn't add keys

(for* ([remove-via-map? (in-list '(#f #t))]
       [ht (in-list (list (make-hasheq)
                          (make-hash)
                          (make-weak-hasheq)
                          (make-weak-hash)))])
  (define N 100000)
  (test 0 hash-count ht)
  (for ([i (in-range N)])
    (hash-set! ht i i))
  (test N
        'mutate-half
        (cond
          [remove-via-map?
           (hash-map ht (lambda (i v)
                          (when (even? i)
                            (hash-remove! ht i))))
           (* 2 (hash-count ht))]
          [else
           (for/sum ([i (in-hash-keys ht)])
             (when (even? i)
               (hash-remove! ht i))
             1)]))
  (test (/ N 2)
        'mutate-later
        (for/sum ([i (in-hash-keys ht)])
          (when (i . > . (/ N 2))
            (hash-set! ht i (add1 i)))
          1)))

(let ()
  (define ht (make-hasheqv))
  (for ([idx (in-range 32)])
    (hash-set! ht idx 1))
  (test 32 length (hash-values ht))
  (hash-clear! ht)
  (for ([idx (in-range 64)])
    (hash-set! ht idx 1))
  (test 64 length (hash-values ht)))

;; ----------------------------------------
;; check that various functions work ok with disappearing keys

(for ([i (in-range 10000)])
  (black-box
   (equal? (make-ephemeron-hashalw (list (cons (list 'a) "list-a")))
           (hash-filter
            (make-ephemeron-hashalw (list (cons (list 'a) "list-a") (cons (list 'b) "list-b")))
            (λ (k v) (and (equal? k (list 'a)) (string=? v "list-a")))))))

(for ([i (in-range 10000)])
  (black-box
   (hash-union! (make-ephemeron-hashalw (list (cons (list 'c) "list-a")))
                (make-ephemeron-hashalw (list (cons (list 'a) "list-a") (cons (list 'b) "list-b"))))))

;; ----------------------------------------

(let ([ht (make-hasheq)]
      [w-ht (make-weak-hasheq)]
      [e-ht (make-ephemeron-hasheq)])
  (test "'#hasheq()" format "~v" ht)
  (test "#<hash>" format "~v" w-ht)
  (test "#<hash>" format "~v" e-ht)
  (parameterize ([print-hash-table #f])
    (test "#<hash>" format "~v" ht)
    (test "#<hash>" format "~v" w-ht)
    (test "#<hash>" format "~v" e-ht)))


;; ----------------------------------------

;; check that iterating in a weak or ephemeron
;; table does not end up retaining values
(unless (eq? 'cgc (system-type 'gc))
  (for ([make (in-list (list make-weak-hash
                             make-ephemeron-hash))])
    (define ht (make))
    (define key (gensym))
    (define val (gensym))
    (define b (make-weak-box val))
    (hash-set! ht key val)
    (black-box
     (for/fold ([v #f]) ([k (in-hash-keys ht)])
       k))
    (set! key #f)
    (collect-garbage)
    (collect-garbage)
    (test #f weak-box-value b)
    (black-box ht)))

;; ----------------------------------------
;; A break must not escape while a thread holds the lock of an
;; `equal?`-based mutable table, since that would leave the lock held
;; and block every later operation on the table. A break that arrives
;; meanwhile is delivered after the operation, while a thread that is
;; blocked waiting for the lock can still be broken.

(let ()
  ;; Hashing a `hook-key` runs its procedure, which lets a test hold
  ;; a table's lock for as long as it wants
  (struct hook-key (n proc)
    #:property prop:equal+hash
    (list (lambda (a b rec) (= (hook-key-n a) (hook-key-n b)))
          (lambda (a rec) ((hook-key-proc a)) (hook-key-n a))
          (lambda (a rec) 1)))

  ;; Tables are not passed to `test`, because printing a table whose
  ;; lock is stuck would block
  (define (usable? ht)
    (and (sync/timeout 5 (thread (lambda () (hash-ref ht 'other #f))))
         #t))

  (define (make-blocking-key n)
    (define entered (make-semaphore))
    (define go (make-semaphore))
    (values (hook-key n (lambda ()
                          (semaphore-post entered)
                          (sync (semaphore-peek-evt go))))
            entered
            go))

  (for ([make (in-list (list make-hash make-weak-hash make-ephemeron-hash make-hashalw))])
    ;; The lock holder is not broken in the middle of an operation;
    ;; the break arrives after it
    (let ()
      (define ht (make))
      (define-values (k entered go) (make-blocking-key 1))
      (define result #f)
      (define broken? #f)
      (define break-enabled-inside #f)
      ;; Kept reachable, so a weak table keeps the entry
      (define k1 (hook-key 1 (lambda ()
                               (set! break-enabled-inside (break-enabled))
                               ((hook-key-proc k)))))
      (define t (thread (lambda ()
                          (with-handlers ([exn:break? (lambda (e) (set! broken? #t))])
                            (hash-set! ht k1 'v)
                            (set! result 'done)))))
      (sync entered)
      (break-thread t)
      (sleep 0.05)
      (semaphore-post go)
      (test t sync/timeout 5 t)
      (test #t values broken?)
      (test #f values result)
      (test #f values break-enabled-inside)
      (define ok? (usable? ht))
      (test #t values ok?)
      (when ok?
        (test 'v values (hash-ref ht k1 #f))))

    ;; The same when the key procedure installs its own enabled break
    ;; cell while the lock is held. CS only: in the BC implementation,
    ;; a key procedure that enables breaks itself can still be broken
    ;; with the lock held.
    (when (eq? 'chez-scheme (system-type 'vm))
      (for ([wait (in-list
                   (list (lambda (entered go)
                           (parameterize-break #t
                             (semaphore-post entered)
                             (sync (semaphore-peek-evt go))))
                         (lambda (entered go)
                           (semaphore-post entered)
                           (sync/enable-break (semaphore-peek-evt go)))
                         (lambda (entered go)
                           (parameterize-break #f
                             (break-enabled #t)
                             (semaphore-post entered)
                             (sync (semaphore-peek-evt go))))
                         ;; A nested thread runs on behalf of the lock
                         ;; holder, and the break is forwarded to it
                         (lambda (entered go)
                           (parameterize-break #t
                             (call-in-nested-thread
                              (lambda ()
                                (semaphore-post entered)
                                (sync (semaphore-peek-evt go))))))
                         (lambda (entered go)
                           (call-in-nested-thread
                            (lambda ()
                              (call-in-nested-thread
                               (lambda ()
                                 (semaphore-post entered)
                                 (sync/enable-break (semaphore-peek-evt go)))))))))])
        (define ht (make))
        (define entered (make-semaphore))
        (define go (make-semaphore))
        (define result #f)
        (define broken? #f)
        (define broken-inside? #f)
        ;; Kept reachable, so a weak table keeps the entry
        (define k (hook-key 6 (lambda ()
                                (with-handlers ([exn:break? (lambda (e)
                                                              (set! broken-inside? #t)
                                                              (raise e))])
                                  (wait entered go)))))
        (define t (thread (lambda ()
                            (with-handlers ([exn:break? (lambda (e) (set! broken? #t))])
                              (hash-set! ht k 'v)
                              (set! result 'done)))))
        ;; A timeout means that the key procedure failed before it
        ;; got to the point of waiting
        (define entered? (and (sync/timeout 10 entered) #t))
        (test #t values entered?)
        (when entered?
          (break-thread t)
          (sleep 0.05)
          (semaphore-post go)
          (test t sync/timeout 5 t)
          (test #f values broken-inside?)
          (test #t values broken?)
          (test #f values result)
          (define ok? (usable? ht))
          (test #t values ok?)
          (when ok?
            (test 'v values (hash-ref ht k #f)))))

      ;; Killing the lock holder still ends its nested thread, which
      ;; is otherwise not breakable
      (let ()
        (define ht (make))
        (define entered (make-semaphore))
        (define nested #f)
        (define k (hook-key 7 (lambda ()
                                (call-in-nested-thread
                                 (lambda ()
                                   (set! nested (current-thread))
                                   (semaphore-post entered)
                                   (sync/enable-break (make-semaphore)))))))
        (define t (thread (lambda () (hash-set! ht k 'v))))
        (define entered? (and (sync/timeout 10 entered) #t))
        (test #t values entered?)
        (kill-thread t)
        (when entered?
          (test nested sync/timeout 5 nested)))

      ;; The same with two levels, where the inner nested thread is
      ;; created while the outer nested thread holds a lock of its own,
      ;; and with a break pending before the lock holder is killed
      (let ()
        (define ht (make))
        (define ht2 (make))
        (define entered (make-semaphore))
        (define nested1 #f)
        (define nested2 #f)
        (define k2 (hook-key 9 (lambda ()
                                 (call-in-nested-thread
                                  (lambda ()
                                    (set! nested2 (current-thread))
                                    (parameterize-break #t
                                      (semaphore-post entered)
                                      (sync (make-semaphore))))))))
        (define k (hook-key 8 (lambda ()
                                (call-in-nested-thread
                                 (lambda ()
                                   (set! nested1 (current-thread))
                                   (hash-set! ht2 k2 'v))))))
        (define t (thread (lambda () (hash-set! ht k 'v))))
        (define entered? (and (sync/timeout 10 entered) #t))
        (test #t values entered?)
        (when entered?
          ;; A break that is pending already must not get in the way
          (break-thread t)
          (sleep 0.05)
          (test #f sync/timeout 0 nested2))
        (kill-thread t)
        (when entered?
          (test nested2 sync/timeout 5 nested2)
          (test nested1 sync/timeout 5 nested1)))

      ;; A break that stays pending for a lock holder does not keep it
      ;; from making progress, even with many continuation frames
      ;; between the lock and the point where the break is checked
      ;; each time that the thread is swapped in. One kind of table is
      ;; enough, since the check does not depend on it.
      (when (eq? make make-hash)
        (define (spin-count pending?)
          (define ht (make))
          (define entered (make-semaphore))
          (define count 0)
          (define stop? #f)
          (define k (hook-key 10 (lambda ()
                                   (let loop ([n 200000])
                                     (if (zero? n)
                                         (parameterize-break #t
                                           (semaphore-post entered)
                                           (let spin ()
                                             (unless stop?
                                               (set! count (add1 count))
                                               (spin))))
                                         (parameterize-break #t
                                           (begin0 (loop (sub1 n)) (void))))))))
          (define t (thread (lambda ()
                              (with-handlers ([exn:break? void])
                                (hash-set! ht k 'v)))))
          (define entered? (and (sync/timeout 10 entered) #t))
          (when (and entered? pending?) (break-thread t))
          (set! count 0)
          (sleep 0.5)
          (define c count)
          (set! stop? #t)
          (define done? (and (sync/timeout 20 t) #t))
          (unless done? (kill-thread t))
          (and entered? done? c))
        (define plain (spin-count #f))
        (define pending (spin-count #t))
        (test #t values (and plain pending
                             (positive? pending)
                             (>= (* 20 pending) plain)))))

    ;; A thread blocked waiting for the lock can be broken, and the
    ;; lock is not affected
    (let ()
      (define ht (make))
      (define-values (k entered go) (make-blocking-key 2))
      (define holder (thread (lambda () (hash-set! ht k 'v))))
      (sync entered)
      (define waiter-broken? #f)
      (define waiter-started (make-semaphore))
      (define waiter (thread (lambda ()
                               (with-handlers ([exn:break? (lambda (e) (set! waiter-broken? #t))])
                                 (semaphore-post waiter-started)
                                 (hash-ref ht 'other #f)))))
      (sync waiter-started)
      (sleep 0.05)
      (break-thread waiter)
      (test waiter sync/timeout 5 waiter)
      (test #t values waiter-broken?)
      (semaphore-post go)
      (test holder sync/timeout 5 holder)
      (define ok? (usable? ht))
      (test #t values ok?)
      (when ok?
        (test 'v values (hash-ref ht k #f))))

    ;; A thread that holds one table's lock and waits for another's
    ;; is not broken while waiting, since it would leave the first
    ;; lock held
    (let ()
      (define outer (make))
      (define inner (make))
      (define-values (k entered go) (make-blocking-key 3))
      (define holder (thread (lambda () (hash-set! inner k 'v))))
      (sync entered)
      (define outer-entered (make-semaphore))
      (define broken? #f)
      (define result #f)
      (define t (thread (lambda ()
                          (with-handlers ([exn:break? (lambda (e) (set! broken? #t))])
                            (hash-set! outer
                                       (hook-key 4 (lambda ()
                                                     (semaphore-post outer-entered)
                                                     (hash-ref inner 'other #f)))
                                       'w)
                            (set! result 'done)))))
      (sync outer-entered)
      (sleep 0.05)
      (break-thread t)
      (sleep 0.05)
      (semaphore-post go)
      (test holder sync/timeout 5 holder)
      (test t sync/timeout 5 t)
      (test #t values broken?)
      (test #f values result)
      (test #t values (usable? inner))
      (test #t values (usable? outer)))

    ;; A thread created by a key's hash procedure starts with breaks
    ;; disabled, like the creator, but it can enable them
    (let ()
      (define ht (make))
      (define worker #f)
      (define worker-initially-enabled 'unset)
      (define worker-broken? #f)
      (define started (make-semaphore))
      (hash-set! ht (hook-key 5 (lambda ()
                                  (unless worker
                                    (set! worker
                                          (thread (lambda ()
                                                    (set! worker-initially-enabled (break-enabled))
                                                    (with-handlers ([exn:break? (lambda (e) (set! worker-broken? #t))])
                                                      (break-enabled #t)
                                                      (semaphore-post started)
                                                      (sync (make-semaphore)))))))))
                 'v)
      (sync started)
      (break-thread worker)
      (test worker sync/timeout 5 worker)
      (test #f values worker-initially-enabled)
      (test #t values worker-broken?))

    ;; Breaks that arrive when the lock holder is swapped out (as
    ;; opposed to blocked in a key procedure) do not leave the lock held
    (let ()
      (define ht (make))
      (define key (for/list ([i 20000]) (string->path (format "/a/b/~a" i))))
      (hash-set! ht key 1)
      ;; Breaks are enabled only inside the handler's body, so that
      ;; none is delivered between iterations
      (define t (thread (lambda ()
                          (parameterize-break #f
                            (let loop ()
                              (with-handlers ([exn:break? void])
                                (parameterize-break #t
                                  (let loop2 ()
                                    (hash-ref ht (map values key) #f)
                                    (loop2))))
                              (loop))))))
      (define ok? (for/and ([i (in-range 100)])
                    (sleep (* (random) 0.003))
                    (break-thread t)
                    (or (positive? (modulo i 10))
                        (usable? ht))))
      (kill-thread t)
      (test #t values ok?))))

;; ----------------------------------------
;; The procedure that a `prop:equal+hash` hash procedure receives
;; accepts a second argument; when it is true, the value is hashed as
;; an entry of an unordered collection: with the same budget for
;; every such call, so the order of the calls does not matter

(let ()
  ;; a bag: equal when the items are the same up to order; an item is
  ;; a pair that starts with a number, and no two items of a bag start
  ;; with the same number
  (struct bag (items)
    #:mutable
    #:property prop:equal+hash
    (list (lambda (a b recur)
            (let ([as (sort (bag-items a) < #:key car)]
                  [bs (sort (bag-items b) < #:key car)])
              (and (= (length as) (length bs))
                   (andmap recur as bs))))
          (lambda (a recur)
            (for/fold ([hc 0]) ([x (in-list (bag-items a))])
              (bitwise-and (+ hc (recur x #t)) #xFFFFFFF)))
          (lambda (a recur)
            (for/fold ([hc 1]) ([x (in-list (bag-items a))])
              (bitwise-and (+ hc (recur x #t)) #xFFFFFFF)))))
  (define (item i) (list i (vector (number->string i) (list i i)) (box i)))
  (define up (for/list ([i (in-range 300)]) (item i)))
  (define a (bag up))
  (define b (bag (reverse up)))
  (define c (bag (append (list-tail up 150) (reverse (list-tail (reverse up) 150)))))
  (test #t equal? a b)
  (test #t equal? a c)
  (test (equal-hash-code a) equal-hash-code b)
  (test (equal-hash-code a) equal-hash-code c)
  (test (equal-secondary-hash-code a) equal-secondary-hash-code b)
  (test (equal-secondary-hash-code a) equal-secondary-hash-code c)
  ;; every item counts, also the ones late in the list
  (test #f = (equal-hash-code a)
        (equal-hash-code (bag (append (cdr (reverse up)) (list (item 1000))))))
  ;; inside other data and as a key
  (test (equal-hash-code (list 1 a)) equal-hash-code (list 1 b))
  (test (equal-hash-code (vector a a)) equal-hash-code (vector c b))
  (let ([ht (make-hash)])
    (hash-set! ht a 'found)
    (test 'found hash-ref ht b #f)
    (test 'found hash-ref ht c #f))
  ;; nested bags, filled in different orders at each level
  (let ([nest (lambda (order)
                (bag (for/list ([i (in-list order)])
                       (cons i
                             (bag (for/list ([j (in-list order)])
                                    (list j i)))))))])
    (test (equal-hash-code (nest '(1 2 3 4 5 6 7 8 9 10 11 12)))
          equal-hash-code (nest '(12 11 10 9 8 7 6 5 4 3 2 1)))
    (test #t equal? (nest '(1 2 3 4 5 6 7 8 9 10 11 12)) (nest '(12 11 10 9 8 7 6 5 4 3 2 1))))
  ;; a bag that holds itself has a hash code
  (let ([self (bag '())])
    (set-bag-items! self (list (cons 1 self) (cons 2 self)))
    (test #t fixnum? (equal-hash-code self))
    (test #t fixnum? (equal-secondary-hash-code self))))

(let ()
  ;; a false second argument is the same as no second argument
  (define seen-arity #f)
  (struct one (v mode)
    #:property prop:equal+hash
    (list (lambda (a b recur) (recur (one-v a) (one-v b)))
          (lambda (a recur)
            (set! seen-arity (list (procedure-arity-includes? recur 1)
                                   (procedure-arity-includes? recur 2)
                                   (procedure-arity-includes? recur 3)))
            (case (one-mode a)
              [(plain) (recur (one-v a))]
              [(false) (recur (one-v a) #f)]
              [else (recur (one-v a) #t)]))
          (lambda (a recur)
            (case (one-mode a)
              [(plain) (recur (one-v a))]
              [(false) (recur (one-v a) #f)]
              [else (recur (one-v a) #t)]))))
  (define v (list 1 "two" (vector 3 4.0) 'five))
  (test (equal-hash-code (one v 'plain)) equal-hash-code (one v 'false))
  (test (equal-secondary-hash-code (one v 'plain)) equal-secondary-hash-code (one v 'false))
  (test '(#t #t #f) values seen-arity)
  (test #t fixnum? (equal-hash-code (one v 'entry)))
  (test #t fixnum? (equal-secondary-hash-code (one v 'entry)))
  ;; the entry mode goes through a procedure given to `equal-hash-code/recur`
  (let ([calls 0])
    (equal-hash-code/recur (one v 'entry) (lambda (x) (set! calls (add1 calls)) 7))
    (test #t positive? calls)))

(let ()
  (define (nested n [leaf 'x]) (for/fold ([v leaf]) ([i (in-range n)]) (vector v)))
  (define depths '(1 30 60 62 63 64 65 100 120 124 125 126 127 128 130 200))

  ;; a structure whose hash procedures escape
  (struct boom ()
    #:property prop:equal+hash
    (list (lambda (a b recur) #t)
          (lambda (a recur) (raise 'no-hash))
          (lambda (a recur) (raise 'no-hash))))

  ;; calls in the entry mode are hashed like the entries of a hash
  ;; table that is reached where the first of them is made: all of
  ;; them get the same budget, and they leave that budget to the
  ;; calls that follow, also when one of them is escaped from
  (struct mixed (v order)
    #:property prop:equal+hash
    (let ([hash-proc (lambda (a recur)
                       (case (mixed-order a)
                         [(before) (recur 1 #t) (recur (mixed-v a))]
                         [(before2) (recur 1 #t) (recur 2 #t) (recur (mixed-v a))]
                         [(entry) (recur (mixed-v a) #t)]
                         [(entry2) (recur 1 #t) (recur (mixed-v a) #t)]
                         [(groups) (recur 1 #t) (recur 2) (recur (mixed-v a) #t)]
                         [(table) (recur (let ([ht (make-hash)])
                                           (hash-set! ht 0 (mixed-v a))
                                           ht))]
                         [(deep-escape) (with-handlers ([symbol? void])
                                          (recur (vector (vector (boom))) #t))
                                        (recur (mixed-v a))]
                         [(escape) (with-handlers ([symbol? void]) (recur (boom) #t))
                                   (recur (mixed-v a))]
                         [(false) (recur (mixed-v a) #f)]
                         [else (recur (mixed-v a))]))])
      (list (lambda (a b recur) (recur (mixed-v a) (mixed-v b)))
            hash-proc
            hash-proc)))
  (for ([n (in-list depths)])
    (define v (nested n))
    (for ([hash-code (in-list (list equal-hash-code equal-secondary-hash-code))])
      (test (hash-code (mixed v 'before)) hash-code (mixed v 'before2))
      (test (hash-code (mixed v 'before)) hash-code (mixed v 'escape))
      (test (hash-code (mixed v 'before)) hash-code (mixed v 'deep-escape))
      (test (hash-code (mixed v 'entry)) hash-code (mixed v 'entry2))
      ;; a false second argument is the same as no second argument,
      ;; also for a value that uses up the budget
      (test (hash-code (mixed v 'none)) hash-code (mixed v 'false))))
  ;; the budget of an entry, and of what follows the entries, is less
  ;; than the budget of the structure
  (let ([deepest (lambda (order)
                   (for/fold ([deepest 0]) ([n (in-range 1 140)])
                     (if (= (equal-hash-code (mixed (nested n 'x) order))
                            (equal-hash-code (mixed (nested n 'y) order)))
                         deepest
                         n)))])
    (test #t positive? (deepest 'before))
    (test #t positive? (deepest 'entry))
    (test #t < (deepest 'before) (deepest 'none))
    (test #t < (deepest 'entry) (deepest 'none))
    ;; a call with one argument ends the calls in the entry mode, so
    ;; the ones after it are the entries of another table
    (test #t < (deepest 'groups) (deepest 'entry)))
  ;; a value that is hashed in the entry mode contributes exactly
  ;; when it would as the value of a hash table in the same place,
  ;; also where the budget runs out
  (for ([n (in-range 0 140)])
    (define (sees? order hash-code)
      (not (= (hash-code (nested n (mixed 'x order)))
              (hash-code (nested n (mixed "y" order))))))
    (test (sees? 'table equal-hash-code) sees? 'entry equal-hash-code)
    (test (sees? 'table equal-secondary-hash-code) sees? 'entry equal-secondary-hash-code))

  ;; a structure that reaches itself through calls of both kinds is
  ;; hashed with about as many calls of its hash procedure as a
  ;; structure that holds itself in a hash table
  (let ([calls 0])
    (struct both (self items entries-first?)
      #:mutable
      #:property prop:equal+hash
      (let ([hash-proc (lambda (a recur)
                         (set! calls (add1 calls))
                         (define (entries)
                           (for/fold ([hc 1]) ([x (in-list (both-items a))])
                             (bitwise-and (+ hc (recur x #t)) #xFFFFFFF)))
                         (if (both-entries-first? a)
                             (let ([hc (entries)])
                               (bitwise-and (+ hc (recur (both-self a))) #xFFFFFFF))
                             (let ([hc (recur (both-self a))])
                               (bitwise-and (+ hc (entries)) #xFFFFFFF))))])
        (list (lambda (a b recur) (eq? a b))
              hash-proc
              hash-proc)))
    (for ([entries-first? (in-list '(#f #t))]
          [limit (in-list '(1000 100000))])
      (define b (both #f '() entries-first?))
      (set-both-self! b b)
      (set-both-items! b (list b b b b))
      (for ([hash-code (in-list (list equal-hash-code equal-secondary-hash-code))])
        (set! calls 0)
        (test #t fixnum? (hash-code b))
        (test #t < calls limit))))

  ;; an escape from a call in the entry mode, when the hash procedure
  ;; catches it, does not change the calls that follow
  (struct tolerant (items)
    #:property prop:equal+hash
    (let ([hash-proc (lambda (a recur)
                       (for/fold ([hc 0]) ([x (in-list (tolerant-items a))])
                         (bitwise-and (+ hc (with-handlers ([symbol? (lambda (e) 0)])
                                              (recur x #t)))
                                      #xFFFFFFF)))])
      (list (lambda (a b recur) #t)
            hash-proc
            hash-proc)))
  (for ([n (in-list depths)])
    (define v (nested n))
    (test (equal-hash-code (tolerant (list v))) equal-hash-code (tolerant (list (boom) v)))
    (test (equal-hash-code (tolerant (list v))) equal-hash-code (tolerant (list v (boom))))
    (test (equal-secondary-hash-code (tolerant (list v)))
          equal-secondary-hash-code (tolerant (list (boom) v)))
    (test (equal-secondary-hash-code (tolerant (list v)))
          equal-secondary-hash-code (tolerant (list v (boom)))))
  ;; the same for an escape from deep inside the value, and when the
  ;; structure is in a structure that hashes more content after it
  (struct pair-of (a b)
    #:property prop:equal+hash
    (let ([hash-proc (lambda (a recur)
                       (bitwise-and (+ (* 3 (recur (pair-of-a a))) (recur (pair-of-b a)))
                                    #xFFFFFFF))])
      (list (lambda (a b recur) #t)
            hash-proc
            hash-proc)))
  (for ([n (in-list depths)])
    (define v (nested n))
    (define deep-boom (vector (vector (boom))))
    (for ([hash-code (in-list (list equal-hash-code equal-secondary-hash-code))])
      (test (hash-code (tolerant (list v))) hash-code (tolerant (list deep-boom v)))
      (test (hash-code (pair-of (tolerant (list 1 deep-boom)) v))
            hash-code (pair-of (tolerant (list deep-boom 1)) v))
      (test (hash-code (pair-of (tolerant (list 1)) v))
            hash-code (pair-of (tolerant (list 1 deep-boom)) v))))

  ;; structures that hash their content in the entry mode and are
  ;; nested in each other: the budget runs out after the same number
  ;; of them in every implementation, and hashing ends for one that
  ;; holds itself many times in each of its items
  (let ([calls 0])
    (struct link (next)
      #:mutable
      #:property prop:equal+hash
      (let ([hash-proc (lambda (a recur)
                         (set! calls (add1 calls))
                         (for/fold ([hc 1]) ([x (in-list (link-next a))])
                           (bitwise-and (+ hc (recur x #t)) #xFFFFFFF)))])
        (list (lambda (a b recur) (recur (link-next a) (link-next b)))
              hash-proc
              hash-proc)))
    (define chain (for/fold ([l (link '())]) ([i (in-range 12)]) (link (list l))))
    (equal-hash-code chain)
    (test 6 values calls)
    (set! calls 0)
    (equal-secondary-hash-code chain)
    (test 6 values calls)
    (let ([wide (link '())])
      (set-link-next! wide (for/list ([i (in-range 8)])
                             (list wide wide wide (vector wide wide))))
      (test #t fixnum? (equal-hash-code wide))
      (test #t fixnum? (equal-secondary-hash-code wide))))

  ;; a continuation jump back into a hash procedure that uses the
  ;; entry mode, after it returned, gives the same hash code again
  (let ([k #f])
    (struct again (x)
      #:property prop:equal+hash
      (list (lambda (a b recur) #t)
            (lambda (a recur) (let/cc kk (set! k kk)) (recur (again-x a) #t))
            (lambda (a recur) (let/cc kk (set! k kk)) (recur (again-x a) #t))))
    (define (codes hash-code tail)
      (let ([n 0] [out '()])
        (call-with-continuation-prompt
         (lambda ()
           (set! out (cons (hash-code (list (again 1) tail "zzz")) out))
           (when (< n 2)
             (set! n (add1 n))
             (k (void)))))
        out))
    (for ([hash-code (in-list (list equal-hash-code equal-secondary-hash-code))])
      (let ([a (codes hash-code "a")]
            [b (codes hash-code "b")])
        (test 3 length a)
        (test #t = (car a) (cadr a) (caddr a))
        (test #t = (car b) (cadr b) (caddr b))
        (test #f = (car a) (car b)))))

  ;; the procedure accepts no third argument
  (struct three (v)
    #:property prop:equal+hash
    (list (lambda (a b recur) #t)
          (lambda (a recur) (recur (three-v a) #t #t))
          (lambda (a recur) (recur (three-v a) #t #t))))
  (err/rt-test (equal-hash-code (three 1)) exn:fail:contract:arity?)
  (err/rt-test (equal-secondary-hash-code (three 1)) exn:fail:contract:arity?))

;; ----------------------------------------
;; Setting a key keeps the equal key that an ephemeron or weak table
;; already has, so the value must last as long as that key

(for ([make-table (in-list (list make-ephemeron-hash
                                 make-ephemeron-hashalw
                                 make-ephemeron-hasheqv
                                 make-weak-hash
                                 make-weak-hashalw
                                 make-weak-hasheqv))])
  (define (make-key) (string->number "1267650600228229401496703205376"))
  (define ht (make-table))
  (define k (make-key))
  (hash-set! ht k (list 'old))
  (hash-set! ht (make-key) (list 'new))
  (collect-garbage)
  (test '(new) hash-ref ht k 'none)
  (hash-update! ht (make-key) (lambda (v) (cons 'newer v)))
  (collect-garbage)
  (test '(newer new) hash-ref ht k 'none)
  (test 1 hash-count ht)
  (test #t number? k))

(report-errs)
