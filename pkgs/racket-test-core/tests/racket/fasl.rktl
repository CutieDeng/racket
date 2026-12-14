
(load-relative "loadtest.rktl")

(Section 'fasl)

(require racket/fasl
         (only-in racket/linklet
                  correlated?
                  correlated-e
                  datum->correlated
                  correlated-property)
         (only-in racket/fixnum fxvector)
         (only-in racket/flonum flvector)
         (only-in racket/pvector
                  pvector pvector? pvector-ref pvector-length list->pvector
                  pvector-cons-right pvector-cons-left pvector-append
                  pvector-take pvector-drop)
         (only-in racket/private/pvector-runtime-adapter
                  pvector-shape-stats))

(define immutables
  ;; If you update this list, then also update `immutable-regression-bstr`:
  `(0 #t #f ,(void) ,eof
      1 #\2 three "four" #"five" #:six #&7 #(8 9 10) (11 . 12) (13 14 . fifteen)
      ;; Use only hash tables where the keys sort
      #hash((sixteen . 17) (nineteen . 18))
      #hasheq((20 . "twenty-one") (22 . "twenty-three"))
      #hasheqv((24 . 25) (26 . 27))
      #s(twenty-eight 29 30 "31")
      -32
      -275
      3300
      34000
      350000
      3600000
      370000000
      -370000001
      38000000000
      390000000000000
      4000000000000000000
      15511210043330985984000000
      -15511210043330985984000000
      41.0
      4.2
      43/100
      44+100i
      45.0+100.0i
      ;; 46f0 <- test separately, because RacketCS doesn't support single-precision
      ,(srcloc "x" 1 2 3 4)
      ,(prefab-key->struct-type 'record 5)))

;; The fasl format is meant to be forward-compatible:
(define immutables-regression-bstr
  #"racket/fasl:\0\200A\1\34'n\4\3\6\ao\r2\16\5three\23\4four\25\4five\21\3six\"u \3vwx\36yz\35\2{|\16\afifteen%\1\2\16\bnineteen\200\16\asixteen\177%\0\2\202\23\ntwenty-one\204\23\ftwenty-three%\2\2\206\207\210\211#\16\ftwenty-eight\3\213\214\23\00231\b\340\b\200\355\376\b\200\344\f\b\201\320\204\0\0\b\2010W\5\0\b\201\200\3566\0\b\201\200\300\r\26\b\201\177?\362\351\b\202\0\374\371\330\b\0\0\0\b\202\0`v\363\263b\1\0\b\202\0\0\220\235\316\332\2027\b\203\25cd4a0619fb0907bc00000\b\203\26-cd4a0619fb0907bc00000\t\0\0\0\0\0\200D@\t\315\314\314\314\314\314\20@\v\231\322\f\232\322\f\t\0\0\0\0\0\200F@\t\0\0\0\0\0\0Y@&\23\1xopqr*\16\6records")

(for ([i (in-list immutables)])
  (test i fasl->s-exp (s-exp->fasl i)))

(when (single-flonum-available?)
  (let ([n46f0 (real->single-flonum 46.0)])
    (test n46f0 fasl->s-exp (s-exp->fasl n46f0))
    (test (vector #t n46f0) fasl->s-exp (s-exp->fasl (vector #t n46f0))))
  (let ([nan (real->single-flonum +nan.0)])
    (test #t eqv? nan (fasl->s-exp (s-exp->fasl nan)))))

(test "4.5t0" format "~a" (fasl->s-exp (s-exp->fasl 4.5t0)))

(test immutables fasl->s-exp (s-exp->fasl immutables))
(test (list immutables immutables) fasl->s-exp (s-exp->fasl (list immutables immutables)))

(test immutables-regression-bstr s-exp->fasl immutables)

(let* ([g (gensym)])
  (define s-exp (fasl->s-exp (s-exp->fasl (list g g g))))
  (test #f eq? g (car s-exp))
  (test #t eq? (car s-exp) (cadr s-exp))
  (test #t eq? (car s-exp) (caddr s-exp)))

(let* ([u (string->unreadable-symbol "unread")])
  (define s-exp (fasl->s-exp (s-exp->fasl (list u u))))
  (test #t eq? u (car s-exp))
  (test #t eq? u (cadr s-exp)))

(let* ([u (string->uninterned-symbol "unread")])
  (define vs-exp (vector-ref (fasl->s-exp (s-exp->fasl (vector (cons u u)))) 0))
  ;; these are not `eq?` to the original symbol, but are `eq? to each other
  (test #t eq? (car vs-exp) (cdr vs-exp))
  (define hs-exp (hash-ref (fasl->s-exp (s-exp->fasl (hasheq 0 (cons u u)))) 0))
  (test #t eq? (car hs-exp) (cdr hs-exp)))

(let ()
  ;; Check that a prefab struct key is not duplicated in fasled form
  (define s (s-exp->fasl (list #s(look-for-this-prefab-key 1)
                               #s(look-for-this-prefab-key 2))))
  (test #f regexp-match? #rx"look-for-this-prefab-key.*look-for-this-prefab-key" s))

;; check uses datum-intern-literal:
(test #t eq? "hello" (fasl->s-exp (s-exp->fasl "hello")))
(test #t eq? #"hello" (fasl->s-exp (s-exp->fasl #"hello")))

(test #f eq? "hello" (fasl->s-exp (s-exp->fasl "hello") #:datum-intern? #f))
(test #f eq? #"hello" (fasl->s-exp (s-exp->fasl #"hello") #:datum-intern? #f))
(test #f eq? #rx"hello" (fasl->s-exp (s-exp->fasl #rx"hello") #:datum-intern? #f))
(test #f eq? #px"hello" (fasl->s-exp (s-exp->fasl #px"hello") #:datum-intern? #f))
(test #f eq? #rx#"hello" (fasl->s-exp (s-exp->fasl #rx#"hello") #:datum-intern? #f))
(test #f eq? #px#"hello" (fasl->s-exp (s-exp->fasl #px#"hello") #:datum-intern? #f))
(test #f eq? #px#"hello" (fasl->s-exp (s-exp->fasl #px#"hello") #:datum-intern? #f))

(test #t equal? (fxvector 1 2 3) (fasl->s-exp (s-exp->fasl (fxvector 1 2 3))))
(test #t equal? (fxvector) (fasl->s-exp (s-exp->fasl (fxvector))))
(test #t equal? (flvector 1. 2. 3.) (fasl->s-exp (s-exp->fasl (flvector 1. 2. 3.))))
(test #t equal? (flvector) (fasl->s-exp (s-exp->fasl (flvector))))

;; pvectors: every representation size, nested, and as a container
;; of shared and lifted values
(let ([pv (pvector 1 2 3)])
  (define rt (fasl->s-exp (s-exp->fasl pv)))
  (test #t pvector? rt)
  (test pv values rt)
  ;; the encoding is part of the forward-compatible format: tag 45,
  ;; length 3, a shape byte for a one-element prefix and a two-element
  ;; suffix with no middle, then the elements
  (test #"racket/fasl:\0\6-\3\1opq" s-exp->fasl pv))
;; the encoding is structural: every shape round-trips to the same shape
(define (check-pvector-shape-round-trip pv)
  (define rt (fasl->s-exp (s-exp->fasl pv)))
  (test pv values rt)
  (test (pvector-shape-stats pv) pvector-shape-stats rt))
(for ([n (in-list '(2 5 17 100 5000))])
  (check-pvector-shape-round-trip (list->pvector (build-list n values)))
  (check-pvector-shape-round-trip (for/fold ([pv (pvector)]) ([i (in-range n)])
                                    (pvector-cons-right pv i)))
  (check-pvector-shape-round-trip (for/fold ([pv (pvector)]) ([i (in-range n)])
                                    (pvector-cons-left pv i)))
  (check-pvector-shape-round-trip (pvector-append (list->pvector (build-list n values))
                                                  (for/fold ([pv (pvector)]) ([i (in-range n)])
                                                    (pvector-cons-right pv i)))))
;; a stream whose middle is a single node tree (a link node under a
;; pvector whose digits hold elements), as internal versions before
;; nested middles wrote, is not read: it could be read only by
;; flattening, and a node shared under many parents makes that an
;; allocation that the input does not bound (see the length checks at
;; the end); twelve elements with a three-element prefix, a level-2 node
;; over a three-leaf and a two-leaf node, and a four-element suffix
(let ([legacy (bytes-append #"racket/fasl:"
                            (bytes 0 21 45 12 27 110 111 112
                                   46 2 46 7 113 114 115 46 6 116 117
                                   118 119 120 121))])
  (err/rt-test (fasl->s-exp legacy) exn:fail:contract? #rx"unsupported pvector encoding"))
;; a node whose children sit at different levels is rejected
(let ([bad (bytes-append #"racket/fasl:"
                         (bytes 0 27 45 14 27 110 111 112
                                46 2 46 7 113 114 115 46 2 46 6 116 117 46 6 118 119
                                120 121 122 123))])
  (err/rt-test (fasl->s-exp bad) exn:fail? #rx"one level"))
;; shared subtrees are written once: slices and self-appends add only
;; their spines to the encoding
(let* ([big (list->pvector (build-list 20000 values))]
       [one (bytes-length (s-exp->fasl big))]
       [with-slices (bytes-length (s-exp->fasl (list big
                                                     (pvector-take big 10000)
                                                     (pvector-drop big 10000)
                                                     (pvector-take big 19000))))]
       [self-append (bytes-length (s-exp->fasl (pvector-append big big)))])
  (test #t < with-slices (+ one 2000))
  (test #t < self-append (+ one 2000))
  (test (list big (pvector-take big 10000) (pvector-drop big 10000) (pvector-take big 19000))
        fasl->s-exp
        (s-exp->fasl (list big (pvector-take big 10000) (pvector-drop big 10000) (pvector-take big 19000))))
  (test (pvector-append big big) fasl->s-exp (s-exp->fasl (pvector-append big big)))
  (test (pvector-shape-stats (pvector-append big big))
        pvector-shape-stats
        (fasl->s-exp (s-exp->fasl (pvector-append big big)))))
;; a node is accepted only inside a pvector: a stream whose top-level
;; value is a leaf node (tag 46, kind 6, two small integers) is rejected
(let ([bad (bytes-append #"racket/fasl:\0\4" (bytes 46 6 101 102))])
  (err/rt-test (fasl->s-exp bad) exn:fail? #rx"outside a pvector"))
;; shared nodes can form a DAG whose measure doubles at each level:
;; definition k is a link node whose children are definition k-1 and a
;; reference to it; a chain that overflows the maximum length is
;; rejected by the link constructor rather than wrapping the measure.
;; As the middle of a pvector, a single node tree is the encoding of
;; internal versions before nested middles, which is not read (the
;; flattening it needed made this DAG an allocation of its measure)
(let ()
  (define (fasl-int n)
    (if (< n 128)
        (bytes n)
        (bytes 128 (bitwise-and n 255) (arithmetic-shift n -8))))
  (define (chain k)
    (if (zero? k)
        (bytes-append (bytes 1) (fasl-int 0) (bytes 46 6 111 111))
        (bytes-append (bytes 1) (fasl-int k) (bytes 46 2)
                      (chain (sub1 k))
                      (bytes 2) (fasl-int (sub1 k)))))
  (define (stream k len)
    ;; tag 45, length, shape byte 16 = one-element digits with a middle,
    ;; prefix element 1, the middle chain, suffix element 1
    (define data (bytes-append (bytes 45) (fasl-int len) (bytes 16 111) (chain k) (bytes 111)))
    (bytes-append #"racket/fasl:" (fasl-int (add1 k)) (fasl-int (bytes-length data)) data))
  (err/rt-test (fasl->s-exp (stream 10 (+ 2 (expt 2 11)))) exn:fail:contract? #rx"unsupported pvector encoding")
  (err/rt-test (fasl->s-exp (stream 57 2)) exn:fail? #rx"too large"))
(for ([n (in-list '(0 1 2 3 4 5 6 17 100 5000))])
  (define pv (list->pvector (build-list n (lambda (i) (- i 20)))))
  (define rt (fasl->s-exp (s-exp->fasl pv)))
  (test #t pvector? rt)
  (test n pvector-length rt)
  (test pv values rt)
  (test (list pv (vector pv) (box pv) (hasheq 'k pv) #s(wrap pv))
        fasl->s-exp (s-exp->fasl (list pv (vector pv) (box pv) (hasheq 'k pv) #s(wrap pv)))))
(let ([pv (pvector (pvector) (pvector "one" 'two #"three" 4.0) (list (pvector 5)))])
  (test pv fasl->s-exp (s-exp->fasl pv)))
(let ([pv (pvector "look-for-this-string" 'look-for-this-symbol
                   "look-for-this-string" 'look-for-this-symbol)])
  (define s (s-exp->fasl pv))
  (test pv fasl->s-exp s)
  ;; sharing detection reaches into pvector elements:
  (test #f regexp-match? #rx"look-for-this-string.*look-for-this-string" s)
  (test #f regexp-match? #rx"look-for-this-symbol.*look-for-this-symbol" s))
(let* ([u (string->uninterned-symbol "unread")]
       [rt (fasl->s-exp (s-exp->fasl (pvector u (list u))))])
  (test #t eq? (pvector-ref rt 0) (car (pvector-ref rt 1))))
(let ([lifts '()]
      [data (pvector 'a (pvector 'b 1) (list 'c))])
  (let ([bstr (s-exp->fasl data
                           #:external-lift? (lambda (v)
                                              (cond
                                                [(memq v '(a b c))
                                                 (set! lifts (cons v lifts))
                                                 #t]
                                                [else #f])))])
    (test '(c b a) values lifts)
    (test data fasl->s-exp bstr #:external-lifts (list->vector (reverse lifts)))))
(test (pvector 1 2 3) fasl->s-exp (s-exp->fasl (pvector 1 2 3) #:skip-prefix? #t) #:skip-prefix? #t)
(test (pvector 1 2 3) fasl->s-exp (s-exp->fasl (pvector 1 2 3)) #:datum-intern? #f)

(let* ([r1 #rx"[/\u5C][. ]+ap"]
       [r2 #px"[/\u5C][. ]+ap"]
       [r3 #px#"[\\][. ]+ap*"])
  (test #t equal? r1 (fasl->s-exp (s-exp->fasl r1) #:datum-intern? #f))
  (test #t equal? r2 (fasl->s-exp (s-exp->fasl r2) #:datum-intern? #f))
  (test #t equal? r3 (fasl->s-exp (s-exp->fasl r3) #:datum-intern? #f)))

(let* ([s (gensym)]
       [c (datum->correlated (list s s)
                             (vector s 1 2 3 4))]
       [c (correlated-property c 'key s)])
  (define c2 (fasl->s-exp (s-exp->fasl c)))
  (test #t correlated? c2)
  (define e (correlated-e c2))
  (test #t pair? e)
  (test #t eq? (car e) (cadr e))
  (test #t eq? (car e) (correlated-property c2 'key)))

(define (check-hash make-hash hash)
  (let ([mut (make-hash)]
        [immut (hash 'one 2 'three 4)])
    (for ([(k v) (in-hash immut)])
      (hash-set! mut k v))
    (test immut fasl->s-exp (s-exp->fasl immut))
    (test #t equal? immut (fasl->s-exp (s-exp->fasl mut)))
    (test #f equal? mut (fasl->s-exp (s-exp->fasl mut)))
    (test #t equal? mut (fasl->s-exp (s-exp->fasl mut #:keep-mutable? #t)))))

(check-hash make-hash hash)
(check-hash make-hasheq hasheq)
(check-hash make-hasheqv hasheqv)
(check-hash make-hashalw hashalw)

(define (check-mutable make-x)
  (test #t immutable? (fasl->s-exp (s-exp->fasl (make-x 3))))
  (test #f immutable? (fasl->s-exp (s-exp->fasl (make-x 3) #:keep-mutable? #t))))
(check-mutable make-vector)
(check-mutable make-string)
(check-mutable make-bytes)

(test (current-directory) fasl->s-exp (s-exp->fasl (current-directory)))
(parameterize ([current-write-relative-directory #f])
  (let ([unix-path (bytes->path #"here" 'unix)]
        [windows-path (bytes->path #"there" 'windows)])
    (test unix-path fasl->s-exp (s-exp->fasl unix-path))
    (test windows-path fasl->s-exp (s-exp->fasl windows-path))
    (if (eq? (system-path-convention-type) 'unix)
        (test (srcloc "here" 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc unix-path 1 2 3 4)))
        (test (srcloc "there" 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc windows-path 1 2 3 4))))
    (let ([root (car (filesystem-root-list))])
      (test (srcloc (path->string root) 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc root 1 2 3 4)))
      (test (srcloc (path->string (build-path root "x")) 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path root "x") 1 2 3 4)))
      (test (srcloc (path->string (build-path root 'up)) 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path root 'up) 1 2 3 4)))
      (test (srcloc (path->string (build-path root 'same)) 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path root 'same) 1 2 3 4))))
    (test (srcloc ".../a/b" 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path (current-directory) "a" "b") 1 2 3 4)))))

(let* ([file-p (build-path "data.rktd")]
       [dir-p (build-path "nested")]
       [rel-p (build-path dir-p file-p)]
       [p (build-path (current-directory) rel-p)]
       [unnested-p (build-path (current-directory) file-p)])
  (define-values (bstr srcloc-bstr)
    (parameterize ([current-write-relative-directory (current-directory)])
      (values
       (s-exp->fasl p)
       (s-exp->fasl (srcloc p 10 20 30 40)))))
  (parameterize ([current-load-relative-directory #f])
    (test p fasl->s-exp bstr)
    (test (srcloc p 10 20 30 40) fasl->s-exp srcloc-bstr))
  (parameterize ([current-load-relative-directory (current-directory)])
    (test p fasl->s-exp bstr)
    (test (srcloc p 10 20 30 40) fasl->s-exp srcloc-bstr))

  ;; Try a pair for `current-write-relative-directory`
  (let* ([alt-rel-p (build-path "alternate" "bytes.rktd")]
         [alt-p (build-path (current-directory) alt-rel-p)])
    (define-values (bstr srcloc-bstr bstr2 srcloc-bstr2)
      (parameterize ([current-write-relative-directory (cons (build-path (current-directory) dir-p)
                                                             (current-directory))])
        (values
         (s-exp->fasl p)
         (s-exp->fasl (srcloc p 10 20 30 40))
         (s-exp->fasl alt-p)
         (s-exp->fasl (srcloc alt-p 10 20 30 40)))))
    (parameterize ([current-load-relative-directory #f])
      (test unnested-p fasl->s-exp bstr)
      (test (srcloc unnested-p 10 20 30 40) fasl->s-exp srcloc-bstr)
      (test (build-path (current-directory) 'up alt-rel-p) fasl->s-exp bstr2)
      (test (srcloc (build-path (current-directory) 'up alt-rel-p) 10 20 30 40) fasl->s-exp srcloc-bstr2))
    (parameterize ([current-load-relative-directory (build-path (current-directory) dir-p)])
      (test p fasl->s-exp bstr)
      (test (srcloc p 10 20 30 40) fasl->s-exp srcloc-bstr)
      (let ([up-alt-p (build-path (current-directory) dir-p 'up alt-rel-p)])
        (test up-alt-p fasl->s-exp bstr2)
        (test (srcloc up-alt-p 10 20 30 40) fasl->s-exp srcloc-bstr2)))))

(test (srcloc ".../a" 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path 'up "a") 1 2 3 4)))
(test (srcloc ".../a" 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path 'same "a") 1 2 3 4)))
(test (srcloc ".../a/.." 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path "a" 'up) 1 2 3 4)))
(test (srcloc ".../a/." 1 2 3 4) fasl->s-exp (s-exp->fasl (srcloc (build-path "a" 'same) 1 2 3 4)))

(let ([root (car (filesystem-root-list))])
  (test
   root
   'longer-relative
   (parameterize ([current-write-relative-directory (build-path root "a")])
     (fasl->s-exp (s-exp->fasl root))))

  (test
   (build-path (current-directory) 'same)
   'this-dir-path
   (parameterize ([current-write-relative-directory root]
                  [current-load-relative-directory #f])
     (fasl->s-exp (s-exp->fasl (build-path root 'same))))))

(test (list (dynamic-require 'racket/unsafe/undefined 'unsafe-undefined))
      fasl->s-exp (s-exp->fasl (list (dynamic-require 'racket/unsafe/undefined 'unsafe-undefined))))

;; Check external-lift support:
(let ([lifts '()]
      [data '(a #(b) #s(posn c d a a) #&c)])
  (let ([bstr (s-exp->fasl data
                           #:external-lift? (lambda (v)
                                              (cond
                                                [(memq v '(a b c d))
                                                 (set! lifts (cons v lifts))
                                                 #t]
                                                [else #f])))])
    (test data fasl->s-exp bstr #:external-lifts (list->vector (reverse lifts)))))

;; ----------------------------------------
;; Lengths in the input are checked against the input's size before
;; anything is allocated for them, so that a few bytes cannot ask for
;; an unbounded allocation. Each case runs in its own process: with a
;; length of 2^50, a reader that allocates first aborts the process
;; (out of memory) at once, without using the memory.

(let ()
  (define (int n)
    (if (<= 0 n 127)
        (bytes n)
        (bytes-append (bytes 130) (integer->integer-bytes n 8 #t #f))))
  (define prefix #"racket/fasl:")
  (define (wrap shared-count payload)
    (bytes-append prefix (int shared-count) (int (bytes-length payload)) payload))
  (define big (expt 2 50))
  ;; a pvector whose middle is a single node tree shared at every level
  ;; (an encoding that only internal versions before the structure
  ;; table wrote): read through flattening, 12 levels stand for 1.6e6
  ;; elements
  (define legacy
    (let* ([depth 12]
           [level (let level ([k 0])
                    (if (= k depth)
                        (bytes-append (bytes 1) (int k) (bytes 46 7 3 3 3))
                        (bytes-append (bytes 1) (int k) (bytes 46 3) (level (add1 k))
                                      (bytes 2) (int (add1 k)) (bytes 2) (int (add1 k)))))]
           [measure (* 3 (expt 3 depth))])
      (wrap (add1 depth) (bytes-append (bytes 45) (int (+ 2 measure)) (bytes 16) (bytes 3) level (bytes 3)))))
  (define cases
    (list (list 'shared-count (bytes-append prefix (int big) (int 1) (bytes 3)) 'bytes)
          (list 'vector (wrap 0 (bytes-append (bytes 31) (int big) (bytes 3))) 'bytes)
          (list 'flvector (wrap 0 (bytes-append (bytes 44) (int big))) 'bytes)
          (list 'fxvector (wrap 0 (bytes-append (bytes 43) (int big) (bytes 1))) 'bytes)
          (list 'payload-from-port (bytes-append prefix (int 0) (int big) (bytes 3)) 'port)
          (list 'legacy-pvector legacy 'bytes)
          ;; a prefab structure type with 10^9 fields: the count is not a
          ;; length of input, but `prefab-key->struct-type` allows at most
          ;; 32768 fields, and CS allocated for the count before checking
          (list 'prefab-type-field-count
                (let ([int (let ([b (s-exp->fasl (expt 10 9))])
                             (subbytes b (+ (bytes-length prefix) 2)))])
                  (wrap 0 (bytes-append (bytes 42 14 1 97) int)))
                'bytes)))
  (define dir (make-temporary-directory "fasl-len-~a"))
  (for ([c (in-list cases)])
    (define name (car c))
    (define file (build-path dir (format "~a.bin" name)))
    (call-with-output-file file (lambda (o) (write-bytes (cadr c) o)))
    (define-values (p out in err)
      (subprocess #f #f #f (find-system-path 'exec-file)
                  "-l" "racket/base" "-l" "racket/fasl" "-l" "racket/port"
                  "-e" (format "~s"
                               `(with-handlers ([(lambda (e)
                                                    (and (exn:fail:contract? e)
                                                         (regexp-match? #rx"error parsing fasl stream" (exn-message e))))
                                                  (lambda (e) (display 'read-error))])
                                  (fasl->s-exp ,(if (eq? (caddr c) 'port)
                                                    `(open-input-file ,(path->string file))
                                                    `(call-with-input-file ,(path->string file) port->bytes)))
                                  (display 'no-error)))))
    (close-output-port in)
    (define o (let ([b (box "")])
                (define t (thread (lambda () (set-box! b (read-string 100 out)))))
                (define t2 (thread (lambda () (let loop () (unless (eof-object? (read-char err)) (loop))))))
                (unless (sync/timeout 120 p) (subprocess-kill p #t))
                (sync p)
                (thread-wait t)
                (thread-wait t2)
                (unbox b)))
    (close-input-port out)
    (close-input-port err)
    (test (list name 0 "read-error") list name (subprocess-status p) o))
  (delete-directory/files dir))

;; ----------------------------------------
;; Nested vectors that each claim all of the input that is left. A
;; vector is allocated before its elements are read, so its length is
;; checked against the input that the enclosing vectors do not need,
;; and the memory in use stays linear in the input size

(let ()
  (define (nested body-len)
    (define o (open-output-bytes))
    (write-bytes #"racket/fasl:" o)
    (write-byte 0 o) ; shared count
    (write-byte 129 o)
    (write-bytes (integer->integer-bytes body-len 4 #t #f) o)
    (for ([j (in-range (quotient body-len 6))])
      (write-byte 31 o) ; mutable vector
      (write-byte 129 o)
      (write-bytes (integer->integer-bytes (- body-len (* 6 (add1 j))) 4 #t #f) o))
    (write-bytes (make-bytes (remainder body-len 6) 0) o)
    (get-output-bytes o))
  (define bstr (nested 60000))
  (collect-garbage)
  (define peak-before (and (eq? 'chez-scheme (system-type 'vm)) (current-memory-use 'peak)))
  (err/rt-test (fasl->s-exp bstr) exn:fail:contract? #rx"length exceeds input")
  ;; 10000 levels: about 2 GB when each level is checked against the same bytes
  (when peak-before
    (test #t < (- (current-memory-use 'peak) peak-before) (* 256 1024 1024))))

(let ([vs (list (vector) (vector 1) (vector (vector) (vector (vector 1 2) 3) "x")
                (vector->immutable-vector (vector (vector 1) (vector-immutable 2 3)))
                (make-vector 5000 'a)
                (for/vector ([i 300]) (make-vector i i))
                ;; elements of one byte, so that a nested vector has
                ;; exactly the bytes that it needs: first, last, each
                (vector (vector 1 2) 3 4)
                (vector 1 2 (vector 3 4 (vector 5 6)))
                (vector (vector (vector 1) 2) 3)
                (vector (vector) (vector) (vector))
                (list (vector 1 (list (vector 2 3) 4) 5))
                (hash 'k (vector (vector 1) (hash 'j (vector 2 3))))
                (for/fold ([v (vector)]) ([i 3000]) (vector v))
                (for/fold ([v (vector 0)]) ([i 3000]) (vector i v i)))])
  (for ([v (in-list vs)])
    ;; both vector tags: immutable by default, mutable when kept
    (test v values (fasl->s-exp (s-exp->fasl v)))
    (test v values (fasl->s-exp (s-exp->fasl v #:keep-mutable? #t)))))

(report-errs)
