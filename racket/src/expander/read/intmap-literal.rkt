#lang racket/base

(require "config.rkt"
         "special.rkt"
         "wrap.rkt"
         "error.rkt"
         "parameter.rkt"
         racket/private/primitive-table
         (only-in '#%kernel
                  core-intmap?
                  core-intmap-count
                  core-intmap-empty
                  core-intmap-range->list
                  core-sorted-vector->intmap
                  core-pvector?
                  core-pvector-map))

(provide read-intmap)

(import-from-primitive-table
 #%kernel
 [core-intmap-literal->intmap core-intmap-literal->intmap])

(define (read-core-intmap-literal->intmap datum accept-unordered? accept-duplicate-keys?)
  (unless (and core-intmap-literal->intmap
               (procedure-arity-includes? core-intmap-literal->intmap 3))
    (error 'core-intmap-literal->intmap
           "native intmap literal input is not available"))
  (core-intmap-literal->intmap datum
                               accept-unordered?
                               accept-duplicate-keys?))

;; In `read-syntax` mode, the entries are read as one datum and checked by
;; the runtime, then each value is converted to syntax as `read-syntax`
;; would produce it: pairs, vectors, boxes, hash tables (values only),
;; prefab structures, pvectors, and nested intmaps have syntax objects
;; inside. As for the escape forms of `#pvector`, every syntax object made
;; here has the location of the whole literal.
(define (wrap-syntax-datum v in config)
  (cond
    [(pair? v)
     (wrap (cons (wrap-syntax-datum (car v) in config)
                 (let loop ([d (cdr v)])
                   (cond
                     [(null? d) null]
                     [(pair? d) (cons (wrap-syntax-datum (car d) in config) (loop (cdr d)))]
                     [else (wrap-syntax-datum d in config)])))
           in
           config
           #f)]
    [(vector? v)
     (wrap (vector->immutable-vector
            (for/vector #:length (vector-length v) ([e (in-vector v)])
              (wrap-syntax-datum e in config)))
           in
           config
           #f)]
    [(box? v)
     (wrap (box-immutable (wrap-syntax-datum (unbox v) in config))
           in
           config
           #f)]
    [(core-intmap? v)
     (wrap (wrap-intmap-values v in config)
           in
           config
           #f)]
    [(hash? v)
     ;; as for a `#hash` literal: keys stay datums, values are wrapped
     ;; constructor calls, not literals: the CS schemify pass lifts a
     ;; `#hashalw()` literal as an `eq?`-based table
     (define empty
       (cond
         [(hash-eq? v) (hasheq)]
         [(hash-eqv? v) (hasheqv)]
         [(hash-equal-always? v) (hashalw)]
         [else (hash)]))
     (wrap (for/fold ([h empty]) ([(k e) (in-hash v)])
             (hash-set h k (wrap-syntax-datum e in config)))
           in
           config
           #f)]
    [(prefab-struct-key v)
     => (lambda (key)
          (define fields (cdr (vector->list (struct->vector v))))
          (wrap (apply make-prefab-struct key
                       (for/list ([e (in-list fields)])
                         (wrap-syntax-datum e in config)))
                in
                config
                #f))]
    [(core-pvector? v)
     (wrap (core-pvector-map v (lambda (e) (wrap-syntax-datum e in config)))
           in
           config
           #f)]
    [else
     (wrap v in config #f)]))

;; A key can be a graph definition or reference, as in `#hash`. Keys are
;; needed to build the intmap, so they are resolved here; values are left
;; for `make-reader-graph`. A key that is not an integer, or not known yet
;; because its definition is still being read, stays as it is and is
;; reported by the constructor.
(define (resolve-graph-keys datum)
  (if (list? datum)
      (for/list ([entry (in-list datum)])
        (cond
          [(and (pair? entry) (placeholder? (car entry)))
           (define key
             (let loop ([k (car entry)] [seen '()])
               (cond
                 [(not (placeholder? k)) k]
                 [(memq k seen) #f] ; as in `#0=#1=#0#`
                 [else (loop (placeholder-get k) (cons k seen))])))
           (if (exact-integer? key)
               (cons key (cdr entry))
               entry)]
          [else entry]))
      datum))

(define (wrap-intmap-values im in config)
  (define n (core-intmap-count im))
  (if (zero? n)
      (core-intmap-empty)
      (let ([vec (make-vector n)])
        (for ([kv (in-list (core-intmap-range->list im #f #f #t #f))]
              [i (in-naturals)])
          (vector-set! vec i (cons (car kv) (wrap-syntax-datum (cdr kv) in config))))
        (core-sorted-vector->intmap vec))))

(define (discard-current-line in config)
  (let loop ()
    (define c (peek-char/special in config))
    (unless (or (eof-object? c)
                (eqv? c #\newline))
      (read-char/special in config)
      (loop))))

(define (read-expect-char expected accum-str in config)
  (define c (read-char/special in config))
  (unless (eqv? c expected)
    (discard-current-line in config)
    (reader-error in config
                  #:due-to c
                  "expected `~a` to continue `#intmap` after `~a`"
                  expected
                  accum-str))
  c)

;; `#in` has been read.
(define (read-intmap read-one dispatch-c init-c second-c accum-str in config)
  (unless (check-parameter read-accept-intmap config)
    (discard-current-line in config)
    (reader-error in config "`#intmap` forms not enabled"))
  (define chars (list #\t #\m #\a #\p))
  (let loop ([chars chars] [accum-str accum-str])
    (cond
      [(null? chars)
       (define datum
         (let ([datum (read-one #f in (disable-wrapping config))])
           (if (read-config-state-graph (read-config-st config))
               (resolve-graph-keys datum)
               datum)))
       (define im
         (catch-and-reraise-as-reader
          in
          config
          (read-core-intmap-literal->intmap
           datum
           (check-parameter read-accept-intmap-unordered config)
           (check-parameter read-accept-intmap-duplicate-keys config))))
       (wrap (if (read-config-for-syntax? config)
                 (wrap-intmap-values im in config)
                 im)
             in
             config
             init-c)]
      [else
       (define c (read-expect-char (car chars) accum-str in config))
       (loop (cdr chars) (string-append accum-str (string c)))])))
