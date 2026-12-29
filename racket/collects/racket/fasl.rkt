#lang racket/base
(require '#%extfl
         (only-in '#%kernel
                  core-pvector?
                  core-pvector-length
                  core-pvector-empty
                  core-make-single-pvector
                  core-intmap?
                  core-intmap-count
                  core-intmap-empty
                  core-intmap-range->list
                  core-sorted-vector->intmap)
         (only-in '#%unsafe
                  core-unsafe-pvector-first)
         racket/linklet
         (only-in '#%linklet primitive-table)
         racket/unsafe/undefined
         racket/fixnum
         racket/flonum
         (for-syntax racket/base)
         "private/truncate-path.rkt"
         "private/relative-path.rkt"
         (rename-in racket/base
                    [write-byte r:write-byte]
                    [write-bytes r:write-bytes]))

(provide s-exp->fasl
         fasl->s-exp)

;; ----------------------------------------

;; These wrappers are to make it harder to misuse write-byte[s]
;; (e.g. calling without the port)

(define (write-byte byte out)
  (r:write-byte byte out))

(define (write-bytes bstr out [start-pos 0] [end-pos (bytes-length bstr)])
  (r:write-bytes bstr out start-pos end-pos))

;; ----------------------------------------

(define-for-syntax constants (make-hasheq))

(define-syntax (define-constants stx)
  (syntax-case stx ()
    [(_ [id n] ...)
     (begin
       (for ([id (in-list (syntax->list #'(id ...)))]
             [n (in-list (syntax->list #'(n ...)))])
         (hash-set! constants (syntax-e id) (syntax-e n)))
       #'(begin
           (define id n) ...))]))

(define-syntax (constant-case stx)
  (syntax-case stx (else)
    [(_ e [(id ...) rhs ...] ... [else else-rhs ...])
     (with-syntax ([((n ...) ...)
                    (for/list ([ids (in-list (syntax->list #'((id ...) ...)))])
                      (for/list ([id (in-list (syntax->list ids))])
                        (hash-ref constants (syntax-e id))))])
       #'(case e [(n ...) rhs ...] ... [else else-rhs ...]))]))

;; ----------------------------------------

;; There is no versioning of the fasl format, so don't change the
;; numbers below --- only add to the set

(define-constants
  (fasl-graph-def-type 1)
  (fasl-graph-ref-type 2)

  (fasl-false-type 3)
  (fasl-true-type  4)
  (fasl-null-type  5)
  (fasl-void-type  6)
  (fasl-eof-type   7)

  (fasl-integer-type  8)
  (fasl-flonum-type   9)
  (fasl-single-flonum-type 10)
  (fasl-rational-type 11)
  (fasl-complex-type  12)
  (fasl-char-type     13)

  (fasl-symbol-type   14)
  (fasl-unreadable-symbol-type 15)
  (fasl-uninterned-symbol-type 16)
  (fasl-keyword-type  17)
  (fasl-string-type   18)
  (fasl-immutable-string-type  19)
  (fasl-bytes-type    20)
  (fasl-immutable-bytes-type   21)
  (fasl-path-type     22)
  (fasl-relative-path-type 23)

  (fasl-pregexp-type  24)
  (fasl-regexp-type   25)
  (fasl-byte-pregexp-type 26)
  (fasl-byte-regexp-type 27)

  (fasl-list-type     28)
  (fasl-list*-type    29)
  (fasl-pair-type     30)
  (fasl-vector-type   31)
  (fasl-immutable-vector-type 32)
  (fasl-box-type      33)
  (fasl-immutable-box-type 34)
  (fasl-prefab-type   35)
  (fasl-hash-type     36)
  (fasl-immutable-hash-type 37)

  (fasl-srcloc-type 38)
  (fasl-extflonum-type 39)
  (fasl-correlated-type 40)
  (fasl-undefined-type 41)
  (fasl-prefab-type-type 42)

  (fasl-fxvector-type 43)
  (fasl-flvector-type 44)

  (fasl-pvector-type 45)
  (fasl-pvector-node-type 46)
  (fasl-intmap-type 47)

  ;; Unallocated numbers here are for future extensions

  ;; 100 to 255 is used for small integers:
  (fasl-small-integer-start 100))

(define fasl-lowest-small-integer -10)
(define fasl-highest-small-integer (- 255 (- fasl-small-integer-start fasl-lowest-small-integer) 1))
(define fasl-prefix #"racket/fasl:")
(define fasl-prefix-length (bytes-length fasl-prefix))

(define-constants
  (fasl-hash-eq-variant    0)
  (fasl-hash-equal-variant 1)
  (fasl-hash-eqv-variant   2)
  (fasl-hash-equal-always-variant 3))

;; ----------------------------------------

;; The structural primitives come from a primitive table that the
;; runtime registers when its pvector representation can be taken
;; apart and rebuilt node by node.  Without the table, a pvector can be
;; neither written nor read.
(define pvector-structure (primitive-table '#%pvector-structure))
(define (pvector-structure-ref key)
  (and pvector-structure (hash-ref pvector-structure key #f)))
(define pvector-deep-middle (pvector-structure-ref 'pvector-deep-middle))
(define pvector-deep-edge-length (pvector-structure-ref 'pvector-deep-edge-length))
(define pvector-deep-edge-ref (pvector-structure-ref 'pvector-deep-edge-ref))
(define pvector-node? (or (pvector-structure-ref 'pvector-node?) (lambda (v) #f)))
(define pvector-node-kind (pvector-structure-ref 'pvector-node-kind))
(define pvector-node-children (pvector-structure-ref 'pvector-node-children))
(define make-pvector-leaf-node (pvector-structure-ref 'make-pvector-leaf-node))
(define make-pvector-link-node (pvector-structure-ref 'make-pvector-link-node))
(define make-pvector-deep (pvector-structure-ref 'make-pvector-deep))
(define pvector-structure-available? (and make-pvector-deep #t))

;; A pvector is encoded structurally: a single's element, or a deep
;; pvector's edge digits and middle.  The middle is empty, a node, or
;; a deep tree of its own whose digits hold nodes and whose middle
;; holds nodes one level up again, as in a finger tree; a node is
;; encoded by its arity, and a leaf node holds elements.  A decoded
;; pvector has the tree of the original, and an interior subtree
;; shared among pvectors (as after `pvector-take` or `pvector-append`)
;; is written once within a stream through the graph-definition
;; mechanism.  Nodes and inner trees are internal objects that never
;; appear as values: the writer reaches them only through this
;; traversal, and the reader accepts them only as a middle, as a
;; node's child, or as a digit item of an inner tree.

(define (pvector-node-for-each-child v proc)
  (call-with-values (lambda () (pvector-node-children v))
                    (case-lambda
                      [(a b) (proc a) (proc b)]
                      [(a b c) (proc a) (proc b) (proc c)])))

(define (pvector-for-each-part v on-element on-node)
  (define len (core-pvector-length v))
  (cond
    [(eqv? len 0) (void)]
    [(eqv? len 1) (on-element (core-unsafe-pvector-first v))]
    [else
     ;; the digits of an inner tree hold nodes
     (define on-item (if (pvector-inner-deep? v) on-node on-element))
     (for ([j (in-range (pvector-deep-edge-length v #t))])
       (on-item (pvector-deep-edge-ref v #t j)))
     (define middle (pvector-deep-middle v))
     (when middle (on-node middle))
     (for ([j (in-range (pvector-deep-edge-length v #f))])
       (on-item (pvector-deep-edge-ref v #f j)))]))

;; a deep tree whose digits hold nodes is the middle of an enclosing
;; pvector rather than a pvector in its own right
(define (pvector-inner-deep? v)
  (and (core-pvector? v)
       ((core-pvector-length v) . >= . 2)
       (pvector-node? (pvector-deep-edge-ref v #t 0))))

;; ----------------------------------------

(define (s-exp->fasl v
                     [orig-o #f]
                     #:keep-mutable? [keep-mutable? #f]
                     #:handle-fail [handle-fail #f]
                     #:external-lift? [external-lift? #f]
                     #:skip-prefix? [skip-prefix? #f])
  (when orig-o
    (unless (output-port? orig-o)
      (raise-argument-error 's-exp->fasl "(or/c output-port? #f)" orig-o)))
  (when handle-fail
    (unless (and (procedure? handle-fail) (procedure-arity-includes? handle-fail 1))
      (raise-argument-error 's-exp->fasl "(or/c (procedure-arity-includes/c 1) #f)" handle-fail)))
  (when external-lift?
    (unless (and (procedure? external-lift?) (procedure-arity-includes? external-lift? 1))
      (raise-argument-error 's-exp->fasl "(or/c (procedure-arity-includes/c 1) #f)" external-lift?)))
  (define o (or orig-o (open-output-bytes)))
  (define shared (make-hasheq))
  (define external-lift (and external-lift? (make-hasheq)))
  (define shared-counter 0)
  ;; Find shared symbols and similar for compactness. We don't try to
  ;; save general graph structure, leaving that to `serialize`.
  ;; A pvector or interior node is counted so that a shared subtree is
  ;; written once, and traversed only on the first visit, since a
  ;; subtree can be shared many times over.  A leaf node is written
  ;; inline without counting: a leaf shared by two parents is
  ;; duplicated, which is bounded by the spines involved.  Nodes are
  ;; internal objects, visited here and never offered to
  ;; `external-lift?`.
  (define (pre-visit-node v)
    (cond
      [(core-pvector? v)
       ;; an inner tree as a middle
       (define c (hash-ref shared v 0))
       (hash-set! shared v (add1 c))
       (when (zero? c)
         (pvector-for-each-part v pre-visit pre-visit-node))]
      [(fx>= (pvector-node-kind v) 4)
       (pvector-node-for-each-child v pre-visit)]
      [else
       (define c (hash-ref shared v 0))
       (hash-set! shared v (add1 c))
       (when (zero? c)
         (pvector-node-for-each-child v pre-visit-node))]))
  (define (pre-visit v)
    (cond
      [(and external-lift
            (hash-ref external-lift v #f))
       (void)]
      [(and external-lift?
            (external-lift? v))
       (hash-set! external-lift v #t)
       (set! shared-counter (add1 shared-counter))
       (hash-set! shared v (- shared-counter))]
      [(or (symbol? v)
           (keyword? v)
           (string? v)
           (bytes? v)
           (fxvector? v)
           (flvector? v)
           (path? v))
       (hash-update! shared v add1 0)]
      [(pair? v)
       (pre-visit (car v))
       (pre-visit (cdr v))]
      [(vector? v)
       (for ([e (in-vector v)])
         (pre-visit e))]
      [(and pvector-structure-available? (core-pvector? v))
       (define c (hash-ref shared v 0))
       (hash-set! shared v (add1 c))
       (when (zero? c)
         (pvector-for-each-part v pre-visit pre-visit-node))]
      [(core-intmap? v)
       (define c (hash-ref shared v 0))
       (hash-set! shared v (add1 c))
       (when (zero? c)
         (for ([kv (in-list (core-intmap-range->list v #f #f #t #f))])
           (pre-visit (car kv))
           (pre-visit (cdr kv))))]
      [(hash? v)
       (hash-for-each v
                      (lambda (k v)
                        (pre-visit k)
                        (pre-visit v))
                      #t)]
      [(box? v)
       (pre-visit (unbox v))]
      [(prefab-struct-key v)
       => (lambda (k)
            (pre-visit k)
            (for ([e (in-vector (struct->vector v) 1)])
              (pre-visit e)))]      
      [(srcloc? v)
       (pre-visit (srcloc-source v))]
      [(correlated? v)
       (pre-visit (correlated-e v))
       (pre-visit (correlated-source v))
       (for ([k (in-list (correlated-property-symbol-keys v))])
         (pre-visit k)
         (pre-visit (correlated-property v k)))]
      [(and (struct-type? v)
            (prefab-struct-type-key+field-count v))
       => (lambda (k+c)
            (pre-visit (car k+c))
            (pre-visit (cdr k+c)))]
      [else (void)]))
  (pre-visit v)
  (define (treat-immutable? v) (or (not keep-mutable?) (immutable? v)))
  (define path->relative-path-elements (make-path->relative-path-elements))
  ;; The fasl formal prefix:
  (unless skip-prefix?
    (write-bytes fasl-prefix o))
  ;; Write content to a string, so we can measure it
  (define bstr
    (let ([o (open-output-bytes)])
      (let loop ([v v])
        (cond
          [(not (eq? (hash-ref shared v 1) 1))
           (define c (hash-ref shared v))
           (cond
             [(negative? c)
              (write-byte fasl-graph-ref-type o)
              (write-fasl-integer (sub1 (- c)) o)]
             [else
              (define pos shared-counter)
              (set! shared-counter (add1 shared-counter))
              (write-byte fasl-graph-def-type o)
              (write-fasl-integer pos o)
              (hash-remove! shared v)
              (loop v)
              (hash-set! shared v (- (add1 pos)))])]
          [(not v)
           (write-byte fasl-false-type o)]
          [(eq? v #t)
           (write-byte fasl-true-type o)]
          [(null? v)
           (write-byte fasl-null-type o)]
          [(void? v)
           (write-byte fasl-void-type o)]
          [(eof-object? v)
           (write-byte fasl-eof-type o)]
          [(exact-integer? v)
           (cond
             [(<= fasl-lowest-small-integer v fasl-highest-small-integer)
              (write-byte (+ fasl-small-integer-start (- v fasl-lowest-small-integer)) o)]
             [else
              (write-byte fasl-integer-type o)
              (write-fasl-integer v o)])]
          [(flonum? v)
           (write-byte fasl-flonum-type o)
           (write-fasl-flonum v o)]
          [(single-flonum? v)
           (write-byte fasl-single-flonum-type o)
           (write-bytes (if (eqv? v (real->single-flonum +nan.0))
                            ;; use a canonical NaN (0 mantissa)
                            #"\0\0\300\177"
                            (real->floating-point-bytes v 4 #f))
                        o)]
          [(extflonum? v)
           (write-byte fasl-extflonum-type o)
           (define bstr (string->bytes/utf-8 (format "~a" v)))
           (write-fasl-integer (bytes-length bstr) o)
           (write-bytes bstr o)]
          [(rational? v)
           (write-byte fasl-rational-type o)
           (loop (numerator v))
           (loop (denominator v))]
          [(complex? v)
           (write-byte fasl-complex-type o)
           (loop (real-part v))
           (loop (imag-part v))]
          [(char? v)
           (write-byte fasl-char-type o)
           (write-fasl-integer (char->integer v) o)]
          [(symbol? v)
           (cond
             [(symbol-interned? v)
              (write-byte fasl-symbol-type o)]
             [(symbol-unreadable? v)
              (write-byte fasl-unreadable-symbol-type o)]
             [else
              (write-byte fasl-uninterned-symbol-type o)])
           (define bstr (string->bytes/utf-8 (symbol->string v)))
           (write-fasl-integer (bytes-length bstr) o)
           (write-bytes bstr o)]
          [(keyword? v)
           (write-byte fasl-keyword-type o)
           (define bstr (string->bytes/utf-8 (keyword->string v)))
           (write-fasl-integer (bytes-length bstr) o)
           (write-bytes bstr o)]
          [(string? v)
           (write-fasl-integer (if (treat-immutable? v) fasl-immutable-string-type fasl-string-type) o)
           (write-fasl-string v o)]
          [(bytes? v)
           (write-fasl-integer (if (treat-immutable? v) fasl-immutable-bytes-type fasl-bytes-type) o)
           (write-fasl-bytes v o)]
          [(path-for-some-system? v)
           (define rel-elems (path->relative-path-elements v))
           (cond
             [rel-elems
              (write-byte fasl-relative-path-type o)
              (loop rel-elems)]
             [else
              (write-byte fasl-path-type o)
              (write-fasl-bytes (path->bytes v) o)
              (loop (path-convention-type v))])]
          [(and (srcloc? v) (let ([src (srcloc-source v)])
                              (or (not src)
                                  (path-for-some-system? src)
                                  (string? src)
                                  (bytes? src)
                                  (symbol? src))))
           (define src (srcloc-source v))
           (define new-src
             (cond
               [(and (path? src)
                     (not (path->relative-path-elements src)))
                ;; Convert to a string
                (truncate-path src)]
               [else src]))
           (write-fasl-integer fasl-srcloc-type o)
           (loop new-src)
           (loop (srcloc-line v))
           (loop (srcloc-column v))
           (loop (srcloc-position v))
           (loop (srcloc-span v))]
          [(pair? v)
           (cond
             [(pair? (cdr v))
              (define-values (n normal-list?)
                (let loop ([v v] [len 0])
                  (cond
                    [(null? v) (values len #t)]
                    [(pair? v) (loop (cdr v) (add1 len))]
                    [else (values len #f)])))
              (write-byte (if normal-list? fasl-list-type fasl-list*-type) o)
              (write-fasl-integer n o)
              (let ploop ([v v])
                (cond
                  [(pair? v)
                   (loop (car v))
                   (ploop (cdr v))]
                  [else
                   (unless normal-list?
                     (loop v))]))]
             [else
              (write-byte fasl-pair-type o)
              (loop (car v))
              (loop (cdr v))])]
          [(vector? v)
           (write-byte (if (treat-immutable? v) fasl-immutable-vector-type fasl-vector-type) o)
           (write-fasl-integer (vector-length v) o)
           (for ([e (in-vector v)])
             (loop e))]
          [(flvector? v)
           (write-byte fasl-flvector-type o)
           (write-fasl-integer (flvector-length v) o)
           (for ([e (in-flvector v)])
             (write-fasl-flonum e o))]
          [(fxvector? v)
           (write-byte fasl-fxvector-type o)
           (write-fasl-integer (fxvector-length v) o)
           (for ([e (in-fxvector v)])
             (write-fasl-integer e o))]
          [(and pvector-structure-available? (core-pvector? v))
           ;; the length, then for a deep pvector a shape byte (edge
           ;; digit lengths, and whether there is a middle), the prefix
           ;; items, the middle, and the suffix items; the items of an
           ;; inner tree are nodes, and a middle is a node or an inner
           ;; tree, each written through `loop` so that a shared one is
           ;; defined once
           (write-byte fasl-pvector-type o)
           (define len (core-pvector-length v))
           (write-fasl-integer len o)
           (cond
             [(eqv? len 0) (void)]
             [(eqv? len 1) (loop (core-unsafe-pvector-first v))]
             [else
              (define prefix-len (pvector-deep-edge-length v #t))
              (define suffix-len (pvector-deep-edge-length v #f))
              (define middle (pvector-deep-middle v))
              (write-byte (bitwise-ior (if middle 16 0)
                                       (arithmetic-shift (sub1 prefix-len) 2)
                                       (sub1 suffix-len))
                          o)
              (for ([j (in-range prefix-len)])
                (loop (pvector-deep-edge-ref v #t j)))
              (when middle (loop middle))
              (for ([j (in-range suffix-len)])
                (loop (pvector-deep-edge-ref v #f j)))])]
          [(pvector-node? v)
           ;; the kind byte is the arity, plus 4 for a leaf node whose
           ;; children are elements rather than nodes
           (write-byte fasl-pvector-node-type o)
           (write-byte (pvector-node-kind v) o)
           (pvector-node-for-each-child v loop)]
          [(core-intmap? v)
           (write-byte fasl-intmap-type o)
           (define len (core-intmap-count v))
           (write-fasl-integer len o)
           (for ([kv (in-list (core-intmap-range->list v #f #f #t #f))])
             (loop (car kv))
             (loop (cdr kv)))]
          [(box? v)
           (write-byte (if (treat-immutable? v) fasl-immutable-box-type fasl-box-type) o)
           (loop (unbox v))]
          [(prefab-struct-key v)
           => (lambda (k)
                (write-byte fasl-prefab-type o)
                (loop k)
                (define vec (struct->vector v))
                (write-fasl-integer (sub1 (vector-length vec)) o)
                (for ([e (in-vector vec 1)])
                  (loop e)))]
          [(hash? v)
           (write-byte (if (treat-immutable? v) fasl-immutable-hash-type fasl-hash-type) o)
           (write-byte (cond
                         [(hash-eq? v) fasl-hash-eq-variant]
                         [(hash-eqv? v) fasl-hash-eqv-variant]
                         [(hash-equal-always? v) fasl-hash-equal-always-variant]
                         [else fasl-hash-equal-variant])
                       o)
           (write-fasl-integer (hash-count v) o)
           (hash-for-each v (lambda (k v) (loop k) (loop v)) #t)]
          [(regexp? v)
           (write-byte (if (pregexp? v) fasl-pregexp-type fasl-regexp-type) o)
           (write-fasl-string (object-name v) o)]
          [(byte-regexp? v)
           (write-byte (if (byte-pregexp? v) fasl-byte-pregexp-type fasl-byte-regexp-type) o)
           (write-fasl-bytes (object-name v) o)]
          [(correlated? v)
           (write-byte fasl-correlated-type o)
           (loop (correlated-e v))
           (loop (srcloc (correlated-source v)
                         (correlated-line v)
                         (correlated-column v)
                         (correlated-position v)
                         (correlated-span v)))
           (loop (for/list ([k (in-list (correlated-property-symbol-keys v))])
                   (cons k (correlated-property v k))))]
          [(eq? v unsafe-undefined)
           (write-byte fasl-undefined-type o)]
          [(and (struct-type? v)
                (prefab-struct-type-key+field-count v))
           => (lambda (k+c)
                (write-byte fasl-prefab-type-type o)
                (loop (car k+c))
                (loop (cdr k+c)))]
          [else
           (if handle-fail
               (loop (handle-fail v))
               (raise-arguments-error 's-exp->fasl
                                      "cannot write value"
                                      "value" v))]))
      (get-output-bytes o #t)))
  ;; Record the number of entries in the shared-value table that is
  ;; used by `fasl-graph-ref-type` and `fasl-graph-ref-type`:
  (write-fasl-integer shared-counter o)
  ;; Record the byte-string size of the encoded data:
  (write-fasl-integer (bytes-length bstr) o)
  ;; Write the encoded data to `o`
  (write-bytes bstr o)
  (if orig-o
      (void)
      (get-output-bytes o)))

;; ----------------------------------------

;; For input parsing internally, in place of an input port, use a
;; mutable pair containing a byte string and position
(define (fasl->s-exp orig-i
                     #:datum-intern? [intern? #t]
                     #:external-lifts [external-lifts '#()]
                     #:skip-prefix? [skip-prefix? #f])
  (define init-i (cond
                   [(bytes? orig-i) (mcons orig-i 0)]
                   [(input-port? orig-i) orig-i]
                   [else (raise-argument-error 'fasl->s-exp "(or/c bytes? input-port?)" orig-i)]))
  (unless skip-prefix?
    (unless (bytes=? (read-bytes/exactly* fasl-prefix-length init-i) fasl-prefix)
      (read-error "unrecognized prefix")))
  (define shared-count (read-fasl-integer* init-i))
  (define len (read-fasl-integer* init-i))
  (define i (if (mpair? init-i)
                init-i
                ;; Faster to work with a byte string:
                (let ([bstr (read-bytes/exactly* len init-i)])
                  (mcons bstr 0))))
  ;; Every slot that is not an external lift is filled by a graph
  ;; definition of at least two bytes, so the input bounds the count;
  ;; checked before the table is allocated
  (unless (and (exact-nonnegative-integer? shared-count)
               (shared-count . <= . (+ (remaining i)
                                       (if (vector? external-lifts)
                                           (vector-length external-lifts)
                                           0))))
    (read-error "shared count exceeds input"))
  (define shared (make-vector shared-count))
  ;; positions in `shared` that hold pvector nodes, which are valid
  ;; only inside a pvector; allocated at the first node definition.
  ;; This mutable variable is defined before the mutually recursive
  ;; reader procedures: a non-procedure definition among them splits
  ;; their letrec group, and the BC startup image then needs
  ;; `unbox/check-undefined`, which BC lacks.
  (define node-position? #f)
  ;; The number of input bytes that the vectors being read still need
  ;; after the current element: one for each element not yet started.
  ;; A vector is allocated before its elements are read, and its
  ;; length is checked against the input that is left; without this
  ;; count, every level of a nesting is checked against the same
  ;; bytes, and the allocation is quadratic in the input size. With
  ;; it, the lengths of the vectors being read add up to no more than
  ;; the input. Defined here for the same reason as `node-position?`.
  (define reserved 0)

  (unless (and (vector? external-lifts)
               ((vector-length external-lifts) . <= . shared-count))
    (error 'fasl->s-exp "external-lift vector does not match expected size"))
  (for ([v (in-vector external-lifts)]
        [pos (in-naturals)])
    (vector-set! shared pos (vector-ref external-lifts pos)))

  (define (intern v) (if intern? (datum-intern-literal v) v))
  (define (loop)
    (define type (read-byte/no-eof i))
    (constant-case
     type
     [(fasl-graph-def-type)
      (define pos (read-fasl-integer i))
      (define v (loop))
      (unless (pos . < . shared-count)
        (read-error "bad graph index"))
      (vector-set! shared pos v)
      v]
     [(fasl-graph-ref-type)
      (define pos (read-fasl-integer i))
      (unless (pos . < . shared-count)
        (read-error "bad graph index"))
      (when (and node-position? (vector-ref node-position? pos))
        (read-error "pvector node outside a pvector"))
      (vector-ref shared pos)]
     [(fasl-false-type) #f]
     [(fasl-true-type) #t]
     [(fasl-null-type) null]
     [(fasl-void-type) (void)]
     [(fasl-eof-type) eof]
     [(fasl-integer-type) (intern (read-fasl-integer i))]
     [(fasl-flonum-type) (read-fasl-flonum i)]
     [(fasl-single-flonum-type) (real->single-flonum (floating-point-bytes->real (read-bytes/exactly 4 i) #f))]
     [(fasl-extflonum-type)
      (define bstr (read-bytes/exactly (read-fasl-integer i) i))
      (string->number (bytes->string/utf-8 bstr) 10 'read)]
     [(fasl-rational-type) (intern (/ (loop) (loop)))]
     [(fasl-complex-type) (intern (make-rectangular (loop) (loop)))]
     [(fasl-char-type) (intern (integer->char (read-fasl-integer i)))]
     [(fasl-symbol-type) (string->symbol (read-fasl-string i))]
     [(fasl-unreadable-symbol-type) (string->unreadable-symbol (read-fasl-string i))]
     [(fasl-uninterned-symbol-type) (string->uninterned-symbol (read-fasl-string i))]
     [(fasl-keyword-type) (string->keyword (read-fasl-string i))]
     [(fasl-string-type) (read-fasl-string i)]
     [(fasl-immutable-string-type) (intern (string->immutable-string (read-fasl-string i)))]
     [(fasl-bytes-type) (read-fasl-bytes i)]
     [(fasl-immutable-bytes-type) (intern (bytes->immutable-bytes (read-fasl-bytes i)))]
     [(fasl-path-type) (bytes->path (read-fasl-bytes i)
                                    (loop))]
     [(fasl-relative-path-type)
      (define wrt-dir (or (current-load-relative-directory)
                          (current-directory)))
      (define rel-elems (for/list ([p (in-list (loop))])
                          (if (bytes? p) (bytes->path-element p) p)))
      (cond
        [wrt-dir (apply build-path wrt-dir rel-elems)]
        [(null? rel-elems) (build-path 'same)]
        [else (apply build-path rel-elems)])]
     [(fasl-pregexp-type) (intern (pregexp (read-fasl-string i)))]
     [(fasl-regexp-type) (intern (regexp (read-fasl-string i)))]
     [(fasl-byte-pregexp-type) (intern (byte-pregexp (read-fasl-bytes i)))]
     [(fasl-byte-regexp-type) (intern (byte-regexp (read-fasl-bytes i)))]
     [(fasl-list-type)
      (define len (read-fasl-integer i))
      (check-len! len 1 i)
      (for/list ([j (in-range len)])
        (loop))]
     [(fasl-pair-type)
      (cons (loop) (loop))]
     [(fasl-list*-type)
      (define len (read-fasl-integer i))
      (check-len! len 1 i)
      (let ploop ([len len])
        (if (zero? len)
            (loop)
            (cons (loop) (ploop (sub1 len)))))]
     [(fasl-vector-type fasl-immutable-vector-type)
      (define len (read-fasl-integer i))
      (check-len! len 1 i)
      (unless (len . <= . (- (remaining i) reserved))
        (read-error "length exceeds input"))
      (set! reserved (+ reserved len))
      (define vec (for/vector #:length len ([j (in-range len)])
                    (set! reserved (- reserved 1))
                    (loop)))
      (if (eqv? type fasl-immutable-vector-type)
          (vector->immutable-vector vec)
          vec)]
     [(fasl-flvector-type)
      (define len (read-fasl-integer i))
      (check-len! len 8 i)
      (for/flvector #:length len ([j (in-range len)])
        (read-fasl-flonum i))]
     [(fasl-fxvector-type)
      (define len (read-fasl-integer i))
      (check-len! len 1 i)
      (for/fxvector #:length len ([j (in-range len)])
        (read-fasl-integer i))]
     [(fasl-pvector-type) (read-pvector #f)]
     [(fasl-pvector-node-type)
      (read-error "pvector node outside a pvector")]
     [(fasl-intmap-type)
      (define len (read-fasl-integer i))
      (check-len! len 2 i)
      (cond
        [(eqv? len 0) (core-intmap-empty)]
        [else
         ;; Allocate the vector only after the entries are read, so a
         ;; claimed length costs nothing until the entries are present
         ;; (preallocating at every level of nesting is quadratic in the
         ;; input size)
         (define rev-entries
           (let entry-loop ([j 0] [prev #f] [acc '()])
             (cond
               [(fx= j len) acc]
               [else
                (define k (loop))
                (define val (loop))
                (unless (exact-integer? k)
                  (read-error "non-integer intmap key"))
                (when (and prev (not (< prev k)))
                  (read-error "out-of-order intmap key"))
                (entry-loop (fx+ j 1) k (cons (cons k val) acc))])))
         (define vec (make-vector len))
         (for ([kv (in-list rev-entries)]
               [j (in-range (fx- len 1) -1 -1)])
           (vector-set! vec j kv))
         (core-sorted-vector->intmap vec)])]
     [(fasl-box-type) (box (loop))]
     [(fasl-immutable-box-type) (box-immutable (loop))]
     [(fasl-prefab-type)
      (define key (loop))
      (define len (read-fasl-integer i))
      (check-len! len 1 i)
      (apply make-prefab-struct
             key
             (for/list ([j (in-range len)])
               (loop)))]
     [(fasl-hash-type)
      (define ht (constant-case
                  (read-byte/no-eof i)
                  [(fasl-hash-eq-variant) (make-hasheq)]
                  [(fasl-hash-eqv-variant) (make-hasheqv)]
                  [(fasl-hash-equal-always-variant) (make-hashalw)]
                  [else (make-hash)]))
      (define len (read-fasl-integer i))
      (check-len! len 2 i)
      (for ([j (in-range len)])
        (hash-set! ht (loop) (loop)))
      ht]
     [(fasl-immutable-hash-type)
      (define ht (constant-case
                  (read-byte/no-eof i)
                  [(fasl-hash-eq-variant) #hasheq()]
                  [(fasl-hash-eqv-variant) #hasheqv()]
                  [(fasl-hash-equal-always-variant) (hashalw)]
                  [else #hash()]))
      (define len (read-fasl-integer i))
      (check-len! len 2 i)
      (for/fold ([ht ht]) ([j (in-range len)])
        (hash-set ht (loop) (loop)))]
     [(fasl-srcloc-type)
      (srcloc (loop) (loop) (loop) (loop) (loop))]
     [(fasl-correlated-type)
      (define e (loop))
      (define s (loop))
      (define c (datum->correlated e (vector (srcloc-source s)
                                             (srcloc-line s)
                                             (srcloc-column s)
                                             (srcloc-position s)
                                             (srcloc-span s))))
      (for/fold ([c c]) ([p (in-list (loop))])
        (correlated-property c (car p) (cdr p)))]
     [(fasl-undefined-type)
      unsafe-undefined]
     [(fasl-prefab-type-type)
      (define key (loop))
      (define field-count (loop))
      ;; the range that `prefab-key->struct-type` documents; checked here
      ;; because CS allocates by the count before rejecting it
      (unless (and (exact-nonnegative-integer? field-count)
                   (field-count . <= . 32768))
        (read-error "bad prefab field count"))
      (prefab-key->struct-type key field-count)]
     [else
      (cond
        [(type . >= . fasl-small-integer-start)
         (+ (- type fasl-small-integer-start) fasl-lowest-small-integer)]
        [else
         (read-error "unrecognized fasl tag" "tag" type)])]))
  ;; A deep pvector; when it is read as a middle (`inner?`), its
  ;; digits hold nodes. Its declared length is not bounded by the input:
  ;; a shared subtree stands for many elements without taking more space,
  ;; and the length is checked against the tree that is built.
  (define (read-pvector inner?)
    (define len (read-fasl-integer i))
    (cond
      [(and inner? (len . < . 2))
       (read-error "bad inner pvector length" "length" len)]
      [(eqv? len 0) (core-pvector-empty)]
      [(eqv? len 1) (core-make-single-pvector (loop))]
      [(not pvector-structure-available?)
       (read-error "pvector encoding needs the pvector structure table")]
      [else
       (define shape (read-byte/no-eof i))
       (unless (shape . < . 32)
         (read-error "bad pvector shape"))
       (define prefix-len (add1 (bitwise-and (arithmetic-shift shape -2) 3)))
       (define suffix-len (add1 (bitwise-and shape 3)))
       (define read-item (if inner? read-node loop))
       (define prefix (for/vector #:length prefix-len ([j (in-range prefix-len)])
                        (read-item)))
       (define middle (and (bitwise-bit-set? shape 4) (read-structure #t)))
       (define suffix (for/vector #:length suffix-len ([j (in-range suffix-len)])
                        (read-item)))
       (when (and (not inner?)
                  middle
                  (pvector-node? middle)
                  ((pvector-node-kind middle) . < . 4))
         ;; a middle that is a single node tree of any height: written
         ;; only by internal versions before the structure table, and
         ;; read back only by flattening, which a shared node turns into
         ;; an allocation that the input does not bound
         (read-error "unsupported pvector encoding"))
       (define pv (make-pvector-deep prefix middle suffix))
       (unless (eqv? len (core-pvector-length pv))
         (read-error "pvector length mismatch"))
       pv]))
  ;; A node or inner tree is valid only as a pvector's middle, as a
  ;; node's child, or as a digit item of an inner tree, so it is read
  ;; through this function, which also accepts the graph wrappers for
  ;; a shared one; an inner tree is accepted only where `allow-deep?`
  (define (read-node) (read-structure #f))
  (define (read-structure allow-deep?)
    (define type (read-byte/no-eof i))
    (define (check v)
      (when (and (not allow-deep?) (core-pvector? v))
        (read-error "expected a pvector node"))
      v)
    (constant-case
     type
     [(fasl-graph-def-type)
      (define pos (read-fasl-integer i))
      (define v (check (read-structure allow-deep?)))
      (unless (pos . < . shared-count)
        (read-error "bad graph index"))
      (vector-set! shared pos v)
      (unless node-position?
        (set! node-position? (make-vector shared-count #f)))
      (vector-set! node-position? pos #t)
      v]
     [(fasl-graph-ref-type)
      (define pos (read-fasl-integer i))
      (unless (pos . < . shared-count)
        (read-error "bad graph index"))
      (unless (and node-position? (vector-ref node-position? pos))
        (read-error "expected a pvector node"))
      (check (vector-ref shared pos))]
     [(fasl-pvector-type)
      (unless allow-deep?
        (read-error "expected a pvector node"))
      (read-pvector #t)]
     [(fasl-pvector-node-type)
      (define kind (read-byte/no-eof i))
      (case kind
        [(6) (make-pvector-leaf-node (loop) (loop))]
        [(7) (make-pvector-leaf-node (loop) (loop) (loop))]
        [(2) (make-pvector-link-node (read-node) (read-node))]
        [(3) (make-pvector-link-node (read-node) (read-node) (read-node))]
        [else (read-error "bad pvector node kind" "kind" kind)])]
     [else
      (read-error "expected a pvector node" "tag" type)]))
  (loop))

;; ----------------------------------------

;; Integer encoding:
;;  -124 to 127 = direct (as 2's complement)
;;  128 => 2-byte little-endian integer
;;  129 => 4-byte little-endian integer
;;  130 => 8-byte little-endian integer
;;  131 => # of ASCII hex digits followed by digits

(define (write-fasl-integer i o)
  (cond
    [(<= -124 i 127)
     (if (negative? i)
         (write-byte (+ i 256) o)
         (write-byte i o))]
    [(<= -32768 i 32767)
     (write-byte 128 o)
     (write-bytes (integer->integer-bytes i 2 #t #f) o)]
    [(<= -2147483648 i 2147483647)
     (write-byte 129 o)
     (write-bytes (integer->integer-bytes i 4 #t #f) o)]
    [(<= -9223372036854775808 i 9223372036854775807)
     (write-byte 130 o)
     (write-bytes (integer->integer-bytes i 8 #t #f) o)]
    [else
     (write-byte 131 o)
     (define s (format "~x" i)) ; always ASCII
     (write-fasl-integer (string-length s) o)
     (write-string s o)]))

(define (write-fasl-string v o)
  (define bstr (string->bytes/utf-8 v))
  (write-fasl-integer (bytes-length bstr) o)
  (write-bytes bstr o))

(define (write-fasl-bytes v o)
  (write-fasl-integer (bytes-length v) o)
  (write-bytes v o))

(define (write-fasl-flonum v o)
  (write-bytes (if (eqv? v +nan.0)
                   ;; use a canonical NaN (0 mantissa)
                   #"\0\0\0\0\0\0\370\177"
                   (real->floating-point-bytes v 8 #f))
               o))

;; ----------------------------------------

(define (read-error s . args)
  (apply raise-arguments-error
         'fasl-read
         (string-append "error parsing fasl stream;\n"
                        " " s)
         args))

(define (read-byte/no-eof i)
  (define pos (mcdr i))
  (unless (pos . fx< . (bytes-length (mcar i)))
    (read-error "truncated stream"))
  (set-mcdr! i (fx+ pos 1))
  (bytes-ref (mcar i) pos))

(define (read-byte/no-eof* i)
  (cond
    [(mpair? i)
     (read-byte/no-eof i)]
    [else
     (define b (read-byte i))
     (when (eof-object? b)
       (read-error "truncated stream"))
     b]))

(define (read-bytes/exactly n i)
  (define pos (mcdr i))
  (unless ((+ pos n) . <= . (bytes-length (mcar i)))
    (read-error "truncated stream"))
  (set-mcdr! i (fx+ pos n))
  (subbytes (mcar i) pos (fx+ pos n)))

;; bytes left in a byte-string input
(define (remaining i)
  (- (bytes-length (mcar i)) (mcdr i)))

;; A container of `len` items, each taking at least `per-item` bytes of
;; input, must fit in what is left, so that its allocation is bounded by
;; the input's size
(define (check-len! len per-item i)
  (unless (and (exact-nonnegative-integer? len)
               ((* len per-item) . <= . (remaining i)))
    (read-error "length exceeds input")))

(define (read-bytes/exactly* n i)
  (cond
    [(mpair? i)
     (read-bytes/exactly n i)]
    [(not (exact-nonnegative-integer? n))
     (read-error "bad length")]
    [(n . <= . 65536)
     (define bstr (read-bytes n i))
     (unless (and (bytes? bstr) (= n (bytes-length bstr)))
       (read-error "truncated stream"))
     bstr]
    [else
     ;; in pieces, so that the allocation follows the bytes that the port
     ;; delivers instead of the length that the stream declares
     (define o (open-output-bytes))
     (let loop ([n n])
       (unless (zero? n)
         (define bstr (read-bytes (min n 65536) i))
         (unless (bytes? bstr)
           (read-error "truncated stream"))
         (write-bytes bstr o)
         (if (= (bytes-length bstr) (min n 65536))
             (loop (- n (bytes-length bstr)))
             (read-error "truncated stream"))))
     (get-output-bytes o #t)]))

(define-values (read-fasl-integer read-fasl-integer*)
  (let-syntax ([gen
                (syntax-rules ()
                  [(_ read-byte/no-eof read-bytes/exactly)
                   (lambda (i)
                     (define b (read-byte/no-eof i))
                     (cond
                       [(fx<= b 127) b]
                       [(fx>= b 132) (fx- b 256)]
                       [(eqv? b 128)
                        (define lo (read-byte/no-eof i))
                        (define hi (read-byte/no-eof i))
                        (if (hi . fx> . 127)
                            (fxior (fxlshift (fx+ -256 hi) 8) lo)
                            (fxior (fxlshift hi 8) lo))]
                       [(eqv? b 129)
                        (define a (read-byte/no-eof i))
                        (define b (read-byte/no-eof i))
                        (define c (read-byte/no-eof i))
                        (define d (read-byte/no-eof i))
                        (bitwise-ior a
                                     (arithmetic-shift
                                      ;; 24 bits always fit in a fixnum:
                                      (if (d . fx> . 127)
                                          (fxior (fxlshift (fx+ -256 d) 16)
                                                 (fxlshift c 8)
                                                 b)
                                          (fxior (fxlshift d 16)
                                                 (fxlshift c 8)
                                                 b))
                                      8))]
                       [(eqv? b 130)
                        (integer-bytes->integer (read-bytes/exactly 8 i) #t #f)]
                       [(eqv? b 131)
                        (define len (read-fasl-integer i))
                        (define str (read-fasl-string i len))
                        (unless (and (string? str) (= len (string-length str)))
                          (read-error "truncated stream at number"))
                        (string->number str 16)]
                       [else
                        (read-error "internal error on integer mode")]))])])
    (values (gen read-byte/no-eof read-bytes/exactly)
            (gen read-byte/no-eof* read-bytes/exactly*))))

(define (read-fasl-string i [len (read-fasl-integer i)])
  (define pos (mcdr i))
  (define bstr (mcar i))
  (cond
    [((+ pos len) . <= . (bytes-length bstr))
     (set-mcdr! i (fx+ pos len))
     ;; optimistically assume ASCII:
     (define s (make-string len))
     (let loop ([i 0])
       (cond
         [(fx= i len)
          ;; success: all ASCII
          s]
         [else
          (define c (bytes-ref bstr (fx+ i pos)))
          (cond
            [(c . fx<= . 128)
             (string-set! s i (integer->char c))
             (loop (fx+ i 1))]
            [else
             ;; not ASCII, so abandon fast-path string
             (bytes->string/utf-8 bstr #f pos (fx+ pos len))])]))]
    [else
     ;; let read-bytes/exactly complain
     (define bstr (read-bytes/exactly len i))
     ;; don't expect to get here!
     (bytes->string/utf-8 bstr)]))

(define (read-fasl-bytes i)
  (define len (read-fasl-integer i))
  (read-bytes/exactly len i))

(define (read-fasl-flonum i)
  (floating-point-bytes->real (read-bytes/exactly 8 i) #f))
