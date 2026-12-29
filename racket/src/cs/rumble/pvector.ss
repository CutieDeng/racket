;; Persistent vector core: a size-measured 2-3 finger tree in the
;; shape of Hinze and Paterson's "Finger trees: a simple general-purpose
;; data structure".
;;
;; A tree at level L holds items: elements when L is 0, level-L nodes
;; otherwise.  Its three forms are
;;   Empty   -- the empty record at level 0, #f at deeper levels;
;;   Single  -- an inline record at level 0, the bare node otherwise;
;;   Deep    -- a large-finger record with one to four items in each
;;              edge digit and a level-(L+1) tree as its middle.
;; A level-L node has two or three level-(L-1) children (elements when
;; L is 1), all at the same level, and caches the number of elements
;; below it as its measure.  Every operation takes the level, so one
;; body of code serves the element level and the node levels.

(define core-pvector-digit-max 4)

;; The record types that a pvector value can be an instance of are
;; declared with `define-racket-record-type`, because structure-type
;; properties are installed on them.

(define-racket-record-type core-pvector-empty-record
  [fields]
  [nongenerative #{core-pvector-empty-record cutie-pvector-runtime-native-1}]
  [sealed #t])

(define-racket-record-type core-pvector-inline
  [fields (immutable length)
          (immutable e0)
          (immutable e1)
          (immutable e2)
          (immutable e3)]
  [nongenerative #{core-pvector-inline cutie-pvector-runtime-native-2}]
  [sealed #t])

;; The measure (element count) and level (height) of a node share one
;; fixnum field: (measure << 6) | level.  A level-L node has measure
;; >= 2^L, and the measure is capped by the fixnum width (checked where
;; lengths grow), so the level fits in 6 bits and the packed value
;; peaks at 2^60-64+63, within the 60-bit fixnum range.  This layout is
;; mirrored by the hand-coded `$apply-pvector` entry in "cpnanopass.ss":
;; field 0 is the packed word and the children start at field 1.
(define-record-type (core-pvector-node2 %make-core-pvector-node2-packed core-pvector-node2?)
  [fields (immutable packed)
          (immutable a)
          (immutable b)]
  [nongenerative #{core-pvector-node2 cutie-pvector-packed-node-1}]
  [sealed #t])

(define-record-type (core-pvector-node3 %make-core-pvector-node3-packed core-pvector-node3?)
  [fields (immutable packed)
          (immutable a)
          (immutable b)
          (immutable c)]
  [nongenerative #{core-pvector-node3 cutie-pvector-packed-node-2}]
  [sealed #t])

;; The packed node word holds (measure<<6)|level, so with one sign
;; bit and six level bits the measure gets (fixnum-width)-7 bits:
;; 2^54-1 on 64-bit targets, 2^23-1 on 32-bit targets.
(define core-pvector-max-length (- (fxsll 1 (fx- (fixnum-width) 7)) 1))

(define (core-pvector-node-pack measure level)
  ;; the level is exact: a node's children all sit one level below
  ;; it, so the level never exceeds log2 of the measure bound and the
  ;; clamp is only a guard against a corrupt input
  (fxior (fxsll measure 6) (fxmin level 63)))

(define (make-core-pvector-node2 measure level a b)
  (%make-core-pvector-node2-packed (core-pvector-node-pack measure level) a b))

(define (make-core-pvector-node3 measure level a b c)
  (%make-core-pvector-node3-packed (core-pvector-node-pack measure level) a b c))

;; A Deep tree: `length` is the measure (element count) of the whole
;; tree, the digits are inline in p0..p3 and s0..s3 with their lengths
;; alongside, and `middle` is the tree one level up (#f when empty, a
;; bare node when Single, a large-finger record when Deep).  The same
;; record type is used at every level; the hand-coded `$apply-pvector`
;; entry reads fields 0 to 11 by position.
(define-racket-record-type core-pvector-large-finger
  [fields (immutable length)
          (immutable prefix-length)
          (immutable middle)
          (immutable suffix-length)
          (immutable p0)
          (immutable p1)
          (immutable p2)
          (immutable p3)
          (immutable s0)
          (immutable s1)
          (immutable s2)
          (immutable s3)]
  [nongenerative #{core-pvector-large-finger cutie-pvector-finger-tree-deep-1}]
  [sealed #t]
  [constructor %make-core-pvector-large-finger])

(define (make-core-pvector-large-finger/inline
         len prefix-len middle suffix-len p0 p1 p2 p3 s0 s1 s2 s3)
  (%make-core-pvector-large-finger
   len prefix-len middle suffix-len p0 p1 p2 p3 s0 s1 s2 s3))

(define-record-type core-pvector-cursor
  [fields (mutable value core-pvector-cursor-value/unchecked core-pvector-cursor-value-set!)
          (mutable stack)]
  [nongenerative #{core-pvector-cursor cutie-pvector-runtime-native-cursor-1}]
  [sealed #t])

;; a digit frame walks one edge digit of a Deep tree at `level`: its
;; items are elements at level 0 and nodes to descend into otherwise
(define-record-type core-pvector-cursor-digit-frame
  [fields (immutable pv)
          (immutable prefix?)
          (mutable index)
          (immutable end)
          (immutable step)
          (immutable level)]
  [nongenerative #{core-pvector-cursor-digit-frame cutie-pvector-finger-tree-cursor-digit-1}]
  [sealed #t])

(define-record-type core-pvector-cursor-node-frame
  [fields (immutable node)
          (immutable reverse?)
          (mutable index)
          (immutable end)
          (immutable step)]
  [nongenerative #{core-pvector-cursor-node-frame cutie-pvector-runtime-native-cursor-3}]
  [sealed #t])

;; (define/public-name (id public-name arg ...) body ...) defines `id` as a procedure
;; whose object name is `public-name`. `racket/pvector` exports these primitives as
;; they are, under the public name; with the kernel name as object name, an arity
;; error or a printed procedure showed `core-pvector-append` to a caller of
;; `pvector-append`.
(define-syntax define/public-name
  (syntax-rules ()
    [(_ (id public-name . args) body ...)
     (define id (|#%name| public-name (lambda args body ...)))]))

(define empty-core-pvector (make-core-pvector-empty-record))

(define/public-name (core-pvector? pvector? v)
  (or (core-pvector-empty-record? v)
      (core-pvector-inline? v)
      (core-pvector-large-finger? v)))

(define/public-name (core-pvector-empty pvector-empty)
  empty-core-pvector)

(define (core-pvector-empty? pv)
  ;; by record type, not identity: an empty pvector can also arrive
  ;; as a fresh record from a fasl stream or a boot image
  (core-pvector-empty-record? pv))

(define (core-check-pvector who pv)
  (unless (core-pvector? pv)
    (raise-argument-error who "pvector?" pv))
  pv)

(define (core-pvector-length/unchecked pv)
  (cond
   [(core-pvector-empty-record? pv) 0]
   [(core-pvector-inline? pv) (core-pvector-inline-length pv)]
   [else (core-pvector-large-finger-length pv)]))

(define/public-name (core-pvector-length pvector-length pv)
  (core-pvector-length/unchecked
   (core-check-pvector 'pvector-length pv)))


(define (make-core-pvector-large-finger len prefix middle suffix)
  (let ([prefix-len (#%vector-length prefix)]
        [suffix-len (#%vector-length suffix)])
    (make-core-pvector-large-finger/inline
     len
     prefix-len
     middle
     suffix-len
     (if (fx< 0 prefix-len) (#3%vector-ref prefix 0) #f)
     (if (fx< 1 prefix-len) (#3%vector-ref prefix 1) #f)
     (if (fx< 2 prefix-len) (#3%vector-ref prefix 2) #f)
     (if (fx< 3 prefix-len) (#3%vector-ref prefix 3) #f)
     (if (fx< 0 suffix-len) (#3%vector-ref suffix 0) #f)
     (if (fx< 1 suffix-len) (#3%vector-ref suffix 1) #f)
     (if (fx< 2 suffix-len) (#3%vector-ref suffix 2) #f)
     (if (fx< 3 suffix-len) (#3%vector-ref suffix 3) #f))))

(define (make-core-pvector-large-finger/from-vector-ranges
         len vec prefix-start prefix-len middle suffix-start suffix-len)
  (make-core-pvector-large-finger/inline
   len
   prefix-len
   middle
   suffix-len
   (if (fx< 0 prefix-len) (#3%vector-ref vec prefix-start) #f)
   (if (fx< 1 prefix-len) (#3%vector-ref vec (fx+ prefix-start 1)) #f)
   (if (fx< 2 prefix-len) (#3%vector-ref vec (fx+ prefix-start 2)) #f)
   (if (fx< 3 prefix-len) (#3%vector-ref vec (fx+ prefix-start 3)) #f)
   (if (fx< 0 suffix-len) (#3%vector-ref vec suffix-start) #f)
   (if (fx< 1 suffix-len) (#3%vector-ref vec (fx+ suffix-start 1)) #f)
   (if (fx< 2 suffix-len) (#3%vector-ref vec (fx+ suffix-start 2)) #f)
   (if (fx< 3 suffix-len) (#3%vector-ref vec (fx+ suffix-start 3)) #f)))

(define (core-pvector-large-finger-prefix-ref pv index)
  (cond
   [(fx= index 0) (core-pvector-large-finger-p0 pv)]
   [(fx= index 1) (core-pvector-large-finger-p1 pv)]
   [(fx= index 2) (core-pvector-large-finger-p2 pv)]
   [else (core-pvector-large-finger-p3 pv)]))

(define (core-pvector-large-finger-suffix-ref pv index)
  (cond
   [(fx= index 0) (core-pvector-large-finger-s0 pv)]
   [(fx= index 1) (core-pvector-large-finger-s1 pv)]
   [(fx= index 2) (core-pvector-large-finger-s2 pv)]
   [else (core-pvector-large-finger-s3 pv)]))

(define (core-pvector-large-finger-prefix pv)
  (let ([len (core-pvector-large-finger-prefix-length pv)])
    (cond
     [(fx= len 1)
      (core-immutable-vector1 (core-pvector-large-finger-p0 pv))]
     [(fx= len 2)
      (core-immutable-vector2 (core-pvector-large-finger-p0 pv)
                              (core-pvector-large-finger-p1 pv))]
     [(fx= len 3)
      (core-immutable-vector3 (core-pvector-large-finger-p0 pv)
                              (core-pvector-large-finger-p1 pv)
                              (core-pvector-large-finger-p2 pv))]
     [else
      (core-immutable-vector4 (core-pvector-large-finger-p0 pv)
                              (core-pvector-large-finger-p1 pv)
                              (core-pvector-large-finger-p2 pv)
                              (core-pvector-large-finger-p3 pv))])))

(define (core-pvector-large-finger-suffix pv)
  (let ([len (core-pvector-large-finger-suffix-length pv)])
    (cond
     [(fx= len 1)
      (core-immutable-vector1 (core-pvector-large-finger-s0 pv))]
     [(fx= len 2)
      (core-immutable-vector2 (core-pvector-large-finger-s0 pv)
                              (core-pvector-large-finger-s1 pv))]
     [(fx= len 3)
      (core-immutable-vector3 (core-pvector-large-finger-s0 pv)
                              (core-pvector-large-finger-s1 pv)
                              (core-pvector-large-finger-s2 pv))]
     [else
      (core-immutable-vector4 (core-pvector-large-finger-s0 pv)
                              (core-pvector-large-finger-s1 pv)
                              (core-pvector-large-finger-s2 pv)
                              (core-pvector-large-finger-s3 pv))])))

(define (core-pvector-large-finger-edge-length pv prefix?)
  (if prefix?
      (core-pvector-large-finger-prefix-length pv)
      (core-pvector-large-finger-suffix-length pv)))

(define (core-pvector-large-finger-edge-ref pv prefix? index)
  (if prefix?
      (core-pvector-large-finger-prefix-ref pv index)
      (core-pvector-large-finger-suffix-ref pv index)))

(define (core-pvector-large-finger-with-prefix-vector pv len prefix middle)
  (let ([prefix-len (#%vector-length prefix)]
        [suffix-len (core-pvector-large-finger-suffix-length pv)])
    (make-core-pvector-large-finger/inline
     len
     prefix-len
     middle
     suffix-len
     (if (fx< 0 prefix-len) (#3%vector-ref prefix 0) #f)
     (if (fx< 1 prefix-len) (#3%vector-ref prefix 1) #f)
     (if (fx< 2 prefix-len) (#3%vector-ref prefix 2) #f)
     (if (fx< 3 prefix-len) (#3%vector-ref prefix 3) #f)
     (core-pvector-large-finger-s0 pv)
     (core-pvector-large-finger-s1 pv)
     (core-pvector-large-finger-s2 pv)
     (core-pvector-large-finger-s3 pv))))

(define (core-pvector-large-finger-with-suffix-vector pv len middle suffix)
  (let ([prefix-len (core-pvector-large-finger-prefix-length pv)]
        [suffix-len (#%vector-length suffix)])
    (make-core-pvector-large-finger/inline
     len
     prefix-len
     middle
     suffix-len
     (core-pvector-large-finger-p0 pv)
     (core-pvector-large-finger-p1 pv)
     (core-pvector-large-finger-p2 pv)
     (core-pvector-large-finger-p3 pv)
     (if (fx< 0 suffix-len) (#3%vector-ref suffix 0) #f)
     (if (fx< 1 suffix-len) (#3%vector-ref suffix 1) #f)
     (if (fx< 2 suffix-len) (#3%vector-ref suffix 2) #f)
     (if (fx< 3 suffix-len) (#3%vector-ref suffix 3) #f))))

(define (core-pvector-large-finger-with-middle pv len middle)
  (make-core-pvector-large-finger/inline
   len
   (core-pvector-large-finger-prefix-length pv)
   middle
   (core-pvector-large-finger-suffix-length pv)
   (core-pvector-large-finger-p0 pv)
   (core-pvector-large-finger-p1 pv)
   (core-pvector-large-finger-p2 pv)
   (core-pvector-large-finger-p3 pv)
   (core-pvector-large-finger-s0 pv)
   (core-pvector-large-finger-s1 pv)
   (core-pvector-large-finger-s2 pv)
   (core-pvector-large-finger-s3 pv)))

(define (core-vector-copy-range vec start end)
  (let* ([len (fx- end start)]
         [copy
          (cond
           [(fx= len 1)
            (vector (#3%vector-ref vec start))]
           [(fx= len 2)
            (vector (#3%vector-ref vec start)
                    (#3%vector-ref vec (fx+ start 1)))]
           [(fx= len 3)
            (vector (#3%vector-ref vec start)
                    (#3%vector-ref vec (fx+ start 1))
                    (#3%vector-ref vec (fx+ start 2)))]
           [(fx= len 4)
            (vector (#3%vector-ref vec start)
                    (#3%vector-ref vec (fx+ start 1))
                    (#3%vector-ref vec (fx+ start 2))
                    (#3%vector-ref vec (fx+ start 3)))]
           [else
            (let ([copy (make-vector len)])
              (let loop ([i 0])
                (unless (fx= i len)
                  (#3%vector-set! copy i (#3%vector-ref vec (fx+ start i)))
                  (loop (fx+ i 1))))
              copy)])])
    copy))

(define (core-vector-copy-range/immutable vec start end)
  (let ([len (fx- end start)])
    (cond
     [(fx= len 0)
      (inline:vector-immutable)]
     [(fx= len 1)
      (core-immutable-vector1
       (#3%vector-ref vec start))]
     [(fx= len 2)
      (core-immutable-vector2
       (#3%vector-ref vec start)
       (#3%vector-ref vec (fx+ start 1)))]
     [(fx= len 3)
      (core-immutable-vector3
       (#3%vector-ref vec start)
       (#3%vector-ref vec (fx+ start 1))
       (#3%vector-ref vec (fx+ start 2)))]
     [(fx= len 4)
      (core-immutable-vector4
       (#3%vector-ref vec start)
       (#3%vector-ref vec (fx+ start 1))
       (#3%vector-ref vec (fx+ start 2))
       (#3%vector-ref vec (fx+ start 3)))]
     [else
      (#3%vector->immutable-vector
       (core-vector-copy-range vec start end))])))

(define (core-vector-copy/immutable vec)
  (core-vector-copy-range/immutable vec 0 (#%vector-length vec)))

(define (core-vector-set/immutable vec len index value)
  (cond
   [(fx= len 1)
    (core-immutable-vector1 value)]
   [(fx= len 2)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)])
      (if (fx= index 0)
          (core-immutable-vector2 value b)
          (core-immutable-vector2 a value)))]
   [(fx= len 3)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)]
          [c (#3%vector-ref vec 2)])
      (cond
       [(fx= index 0) (core-immutable-vector3 value b c)]
       [(fx= index 1) (core-immutable-vector3 a value c)]
       [else (core-immutable-vector3 a b value)]))]
   [(fx= len 4)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)]
          [c (#3%vector-ref vec 2)]
          [d (#3%vector-ref vec 3)])
      (cond
       [(fx= index 0) (core-immutable-vector4 value b c d)]
       [(fx= index 1) (core-immutable-vector4 a value c d)]
       [(fx= index 2) (core-immutable-vector4 a b value d)]
       [else (core-immutable-vector4 a b c value)]))]
   [else
    (let ([new-vec (core-vector-copy-range vec 0 len)])
      (#3%vector-set! new-vec index value)
      (#3%vector->immutable-vector new-vec))]))

(define (core-vector-insert/immutable vec len index value)
  (cond
   [(fx= len 1)
    (let ([a (#3%vector-ref vec 0)])
      (if (fx= index 0)
          (core-immutable-vector2 value a)
          (core-immutable-vector2 a value)))]
   [(fx= len 2)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)])
      (cond
       [(fx= index 0) (core-immutable-vector3 value a b)]
       [(fx= index 1) (core-immutable-vector3 a value b)]
       [else (core-immutable-vector3 a b value)]))]
   [(fx= len 3)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)]
          [c (#3%vector-ref vec 2)])
      (cond
       [(fx= index 0) (core-immutable-vector4 value a b c)]
       [(fx= index 1) (core-immutable-vector4 a value b c)]
       [(fx= index 2) (core-immutable-vector4 a b value c)]
       [else (core-immutable-vector4 a b c value)]))]
   [else
    (let ([new-vec (make-vector (fx+ len 1))])
      (let loop ([i 0])
        (unless (fx= i index)
          (#3%vector-set! new-vec i (#3%vector-ref vec i))
          (loop (fx+ i 1))))
      (#3%vector-set! new-vec index value)
      (let loop ([i index])
        (unless (fx= i len)
          (#3%vector-set! new-vec (fx+ i 1) (#3%vector-ref vec i))
          (loop (fx+ i 1))))
      (#3%vector->immutable-vector new-vec))]))

(define (core-vector-remove/immutable vec len index)
  (cond
   [(fx= len 2)
    (core-immutable-vector1
     (#3%vector-ref vec (if (fx= index 0) 1 0)))]
   [(fx= len 3)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)]
          [c (#3%vector-ref vec 2)])
      (cond
       [(fx= index 0) (core-immutable-vector2 b c)]
       [(fx= index 1) (core-immutable-vector2 a c)]
       [else (core-immutable-vector2 a b)]))]
   [(fx= len 4)
    (let ([a (#3%vector-ref vec 0)]
          [b (#3%vector-ref vec 1)]
          [c (#3%vector-ref vec 2)]
          [d (#3%vector-ref vec 3)])
      (cond
       [(fx= index 0) (core-immutable-vector3 b c d)]
       [(fx= index 1) (core-immutable-vector3 a c d)]
       [(fx= index 2) (core-immutable-vector3 a b d)]
       [else (core-immutable-vector3 a b c)]))]
   [else
    (let ([new-vec (make-vector (fx- len 1))])
      (let loop ([i 0])
        (unless (fx= i index)
          (#3%vector-set! new-vec i (#3%vector-ref vec i))
          (loop (fx+ i 1))))
      (let loop ([i (fx+ index 1)])
        (unless (fx= i len)
          (#3%vector-set! new-vec (fx- i 1) (#3%vector-ref vec i))
          (loop (fx+ i 1))))
      (#3%vector->immutable-vector new-vec))]))

(define (core-list-length lst)
  (let loop ([lst lst] [len 0])
    (if (null? lst)
        len
        (loop (cdr lst) (fx+ len 1)))))

(define (core-make-leaf-node2 a b)
  (make-core-pvector-node2 2 1 a b))

(define (core-make-leaf-node3 a b c)
  (make-core-pvector-node3 3 1 a b c))

(define (core-make-node2 node-level a b)
  (if (fx= node-level 1)
      (core-make-leaf-node2 a b)
      (make-core-pvector-node2
       (fx+ (core-pvector-node-measure a)
            (core-pvector-node-measure b))
       node-level
       a
       b)))

(define (core-make-node3 node-level a b c)
  (if (fx= node-level 1)
      (core-make-leaf-node3 a b c)
      (make-core-pvector-node3
       (fx+ (core-pvector-node-measure a)
            (fx+ (core-pvector-node-measure b)
                 (core-pvector-node-measure c)))
       node-level
       a
       b
       c)))

(define (core-pvector-node-packed node)
  (if (core-pvector-node2? node)
      (core-pvector-node2-packed node)
      (core-pvector-node3-packed node)))

(define (core-pvector-node-measure node)
  (fxsrl (core-pvector-node-packed node) 6))

(define (core-pvector-node-level node)
  (fxand (core-pvector-node-packed node) #x3F))

(define (core-pvector-node-link2 a b)
  (core-make-node2
   (fx+ (fxmax (core-pvector-node-level a)
               (core-pvector-node-level b))
        1)
   a
   b))

(define (core-pvector-node-link3 a b c)
  (core-make-node3
   (fx+ (fxmax (core-pvector-node-level a)
               (fxmax (core-pvector-node-level b)
                      (core-pvector-node-level c)))
        1)
   a
   b
   c))

(define (core-pvector-node-ref node index)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (if (core-pvector-node2? node)
            (if (fx= index 0)
                (core-pvector-node2-a node)
                (core-pvector-node2-b node))
            (cond
             [(fx= index 0) (core-pvector-node3-a node)]
             [(fx= index 1) (core-pvector-node3-b node)]
             [else (core-pvector-node3-c node)]))
        (if (core-pvector-node2? node)
            (let* ([a (core-pvector-node2-a node)]
                   [a-measure (core-pvector-node-measure a)])
              (if (fx< index a-measure)
                  (core-pvector-node-ref a index)
                  (core-pvector-node-ref
                   (core-pvector-node2-b node)
                   (fx- index a-measure))))
            (let* ([a (core-pvector-node3-a node)]
                   [b (core-pvector-node3-b node)]
                   [a-measure (core-pvector-node-measure a)]
                   [b-measure (core-pvector-node-measure b)]
                   [ab-measure (fx+ a-measure b-measure)])
              (cond
               [(fx< index a-measure)
                (core-pvector-node-ref a index)]
               [(fx< index ab-measure)
                (core-pvector-node-ref b (fx- index a-measure))]
               [else
                (core-pvector-node-ref
                 (core-pvector-node3-c node)
                 (fx- index ab-measure))]))))))

(define (core-next-node-count entry-count)
  (let loop ([remaining entry-count] [count 0])
    (cond
     [(fx= remaining 0) count]
     [(fx= remaining 1) (fx+ count 1)]
     [(fx= remaining 2) (fx+ count 1)]
     [(fx= remaining 3) (fx+ count 1)]
     [(fx= remaining 4) (fx+ count 2)]
     [else (loop (fx- remaining 3) (fx+ count 1))])))

(define (core-pvector-deep-edge-lengths len)
  (if (fx<= len (fx* 2 core-pvector-digit-max))
      (let ([prefix-len (fxquotient len 2)])
        (values prefix-len (fx- len prefix-len)))
      (let ([remainder (fx- len (fx* 3 (fxquotient len 3)))])
        (cond
         [(fx= remainder 1) (values 2 2)]
         [(fx= remainder 2) (values 3 2)]
         [else (values 3 3)]))))

;; ----------------------------------------
;; Finger tree core.  Items at level 0 are elements; at level L >= 1
;; they are level-L nodes.  The tree forms are described at the top of
;; this file.

(define (core-item-measure item level)
  (if (fx= level 0) 1 (core-pvector-node-measure item)))

(define (core-ft-node2 a b level)
  (if (fx= level 0)
      (core-make-leaf-node2 a b)
      (core-pvector-node-link2 a b)))

(define (core-ft-node3 a b c level)
  (if (fx= level 0)
      (core-make-leaf-node3 a b c)
      (core-pvector-node-link3 a b c)))

(define (core-ft-node? v)
  (or (core-pvector-node2? v) (core-pvector-node3? v)))

(define (core-ft-empty? ft)
  (or (not ft) (core-pvector-empty-record? ft)))

(define (core-ft-single? ft)
  (or (core-pvector-inline? ft) (core-ft-node? ft)))

(define (core-ft-single-item ft)
  (if (core-pvector-inline? ft) (core-pvector-inline-e0 ft) ft))

(define (core-ft-make-empty level)
  (if (fx= level 0) empty-core-pvector #f))

(define (core-ft-make-single item level)
  (if (fx= level 0) (core-make-single-pvector item) item))

(define (core-ft-measure ft)
  (cond
   [(not ft) 0]
   [(core-pvector-large-finger? ft) (core-pvector-large-finger-length ft)]
   [(core-ft-node? ft) (core-pvector-node-measure ft)]
   [(core-pvector-inline? ft) 1]
   [else 0]))

;; the level of the items of a non-empty tree whose items are nodes
(define (core-ft-item-level ft)
  (if (core-pvector-large-finger? ft)
      (core-pvector-node-level (core-pvector-large-finger-p0 ft))
      (core-pvector-node-level ft)))

(define (core-ft-list-ref lst index)
  (cond
   [(null? lst) #f]
   [(fx= index 0) (car lst)]
   [else (core-ft-list-ref (cdr lst) (fx- index 1))]))

(define (core-ft-items-measure items level)
  (let loop ([items items] [m 0])
    (if (null? items)
        m
        (loop (cdr items) (fx+ m (core-item-measure (car items) level))))))

(define (core-ft-digit-measure pv prefix? level)
  (let ([len (core-pvector-large-finger-edge-length pv prefix?)])
    (if (fx= level 0)
        len
        (let loop ([i 0] [m 0])
          (if (fx= i len)
              m
              (loop (fx+ i 1)
                    (fx+ m (core-pvector-node-measure
                            (core-pvector-large-finger-edge-ref pv prefix? i)))))))))

;; Deep constructors from pieces: a digit given as a list of one to
;; four items, with the other digit copied from an existing Deep.
(define (core-ft-deep/prefix-list len items middle pv)
  (make-core-pvector-large-finger/inline
   len
   (core-list-length items)
   middle
   (core-pvector-large-finger-suffix-length pv)
   (core-ft-list-ref items 0)
   (core-ft-list-ref items 1)
   (core-ft-list-ref items 2)
   (core-ft-list-ref items 3)
   (core-pvector-large-finger-s0 pv)
   (core-pvector-large-finger-s1 pv)
   (core-pvector-large-finger-s2 pv)
   (core-pvector-large-finger-s3 pv)))

(define (core-ft-deep/suffix-list len pv middle items)
  (make-core-pvector-large-finger/inline
   len
   (core-pvector-large-finger-prefix-length pv)
   middle
   (core-list-length items)
   (core-pvector-large-finger-p0 pv)
   (core-pvector-large-finger-p1 pv)
   (core-pvector-large-finger-p2 pv)
   (core-pvector-large-finger-p3 pv)
   (core-ft-list-ref items 0)
   (core-ft-list-ref items 1)
   (core-ft-list-ref items 2)
   (core-ft-list-ref items 3)))

;; a node's children become a digit
(define (core-ft-deep/prefix-node len node middle pv)
  (if (core-pvector-node2? node)
      (make-core-pvector-large-finger/inline
       len 2 middle (core-pvector-large-finger-suffix-length pv)
       (core-pvector-node2-a node) (core-pvector-node2-b node) #f #f
       (core-pvector-large-finger-s0 pv) (core-pvector-large-finger-s1 pv)
       (core-pvector-large-finger-s2 pv) (core-pvector-large-finger-s3 pv))
      (make-core-pvector-large-finger/inline
       len 3 middle (core-pvector-large-finger-suffix-length pv)
       (core-pvector-node3-a node) (core-pvector-node3-b node) (core-pvector-node3-c node) #f
       (core-pvector-large-finger-s0 pv) (core-pvector-large-finger-s1 pv)
       (core-pvector-large-finger-s2 pv) (core-pvector-large-finger-s3 pv))))

(define (core-ft-deep/suffix-node len pv middle node)
  (if (core-pvector-node2? node)
      (make-core-pvector-large-finger/inline
       len (core-pvector-large-finger-prefix-length pv) middle 2
       (core-pvector-large-finger-p0 pv) (core-pvector-large-finger-p1 pv)
       (core-pvector-large-finger-p2 pv) (core-pvector-large-finger-p3 pv)
       (core-pvector-node2-a node) (core-pvector-node2-b node) #f #f)
      (make-core-pvector-large-finger/inline
       len (core-pvector-large-finger-prefix-length pv) middle 3
       (core-pvector-large-finger-p0 pv) (core-pvector-large-finger-p1 pv)
       (core-pvector-large-finger-p2 pv) (core-pvector-large-finger-p3 pv)
       (core-pvector-node3-a node) (core-pvector-node3-b node) (core-pvector-node3-c node) #f)))

;; one edge digit of `pv` (one to four items) as a tree of measure `len`
(define (core-ft-from-edge pv prefix? len level)
  (let ([n (core-pvector-large-finger-edge-length pv prefix?)])
    (cond
     [(fx= n 1)
      (core-ft-make-single (core-pvector-large-finger-edge-ref pv prefix? 0) level)]
     [(fx= n 2)
      (make-core-pvector-large-finger/inline
       len 1 #f 1
       (core-pvector-large-finger-edge-ref pv prefix? 0) #f #f #f
       (core-pvector-large-finger-edge-ref pv prefix? 1) #f #f #f)]
     [(fx= n 3)
      (make-core-pvector-large-finger/inline
       len 1 #f 2
       (core-pvector-large-finger-edge-ref pv prefix? 0) #f #f #f
       (core-pvector-large-finger-edge-ref pv prefix? 1)
       (core-pvector-large-finger-edge-ref pv prefix? 2) #f #f)]
     [else
      (make-core-pvector-large-finger/inline
       len 2 #f 2
       (core-pvector-large-finger-edge-ref pv prefix? 0)
       (core-pvector-large-finger-edge-ref pv prefix? 1) #f #f
       (core-pvector-large-finger-edge-ref pv prefix? 2)
       (core-pvector-large-finger-edge-ref pv prefix? 3) #f #f)])))

;; a list of up to eight items as a tree
(define (core-ft-from-list items level)
  (let ([n (core-list-length items)])
    (cond
     [(fx= n 0) (core-ft-make-empty level)]
     [(fx= n 1) (core-ft-make-single (car items) level)]
     [else
      (let* ([len (core-ft-items-measure items level)]
             [plen (fxquotient n 2)]
             [suffix (list-tail items plen)])
        (make-core-pvector-large-finger/inline
         len plen #f (fx- n plen)
         (core-ft-list-ref items 0)
         (if (fx> plen 1) (core-ft-list-ref items 1) #f)
         (if (fx> plen 2) (core-ft-list-ref items 2) #f)
         (if (fx> plen 3) (core-ft-list-ref items 3) #f)
         (core-ft-list-ref suffix 0)
         (core-ft-list-ref suffix 1)
         (core-ft-list-ref suffix 2)
         (core-ft-list-ref suffix 3)))])))

;; ---- cons at either end

(define (core-ft-cons-left ft item level)
  (cond
   [(core-ft-empty? ft) (core-ft-make-single item level)]
   [(core-ft-single? ft)
    (let ([a (core-ft-single-item ft)])
      (make-core-pvector-large-finger/inline
       (fx+ (core-item-measure item level) (core-item-measure a level))
       1 #f 1
       item #f #f #f
       a #f #f #f))]
   [else
    (let* ([plen (core-pvector-large-finger-prefix-length ft)]
           [len (fx+ (core-pvector-large-finger-length ft)
                     (core-item-measure item level))]
           [p0 (core-pvector-large-finger-p0 ft)]
           [p1 (core-pvector-large-finger-p1 ft)]
           [p2 (core-pvector-large-finger-p2 ft)])
      (if (fx< plen core-pvector-digit-max)
          (make-core-pvector-large-finger/inline
           len (fx+ plen 1)
           (core-pvector-large-finger-middle ft)
           (core-pvector-large-finger-suffix-length ft)
           item p0 (if (fx> plen 1) p1 #f) (if (fx> plen 2) p2 #f)
           (core-pvector-large-finger-s0 ft) (core-pvector-large-finger-s1 ft)
           (core-pvector-large-finger-s2 ft) (core-pvector-large-finger-s3 ft))
          ;; a full digit [a b c d] becomes [item a] with a node of
          ;; [b c d] pushed onto the middle
          (make-core-pvector-large-finger/inline
           len 2
           (core-ft-cons-left (core-pvector-large-finger-middle ft)
                              (core-ft-node3 p1 p2 (core-pvector-large-finger-p3 ft) level)
                              (fx+ level 1))
           (core-pvector-large-finger-suffix-length ft)
           item p0 #f #f
           (core-pvector-large-finger-s0 ft) (core-pvector-large-finger-s1 ft)
           (core-pvector-large-finger-s2 ft) (core-pvector-large-finger-s3 ft))))]))

(define (core-ft-cons-right ft item level)
  (cond
   [(core-ft-empty? ft) (core-ft-make-single item level)]
   [(core-ft-single? ft)
    (let ([a (core-ft-single-item ft)])
      (make-core-pvector-large-finger/inline
       (fx+ (core-item-measure a level) (core-item-measure item level))
       1 #f 1
       a #f #f #f
       item #f #f #f))]
   [else
    (let* ([slen (core-pvector-large-finger-suffix-length ft)]
           [len (fx+ (core-pvector-large-finger-length ft)
                     (core-item-measure item level))]
           [s0 (core-pvector-large-finger-s0 ft)]
           [s1 (core-pvector-large-finger-s1 ft)]
           [s2 (core-pvector-large-finger-s2 ft)]
           [s3 (core-pvector-large-finger-s3 ft)])
      (cond
       [(fx= slen 1)
        (make-core-pvector-large-finger/inline
         len (core-pvector-large-finger-prefix-length ft)
         (core-pvector-large-finger-middle ft) 2
         (core-pvector-large-finger-p0 ft) (core-pvector-large-finger-p1 ft)
         (core-pvector-large-finger-p2 ft) (core-pvector-large-finger-p3 ft)
         s0 item #f #f)]
       [(fx= slen 2)
        (make-core-pvector-large-finger/inline
         len (core-pvector-large-finger-prefix-length ft)
         (core-pvector-large-finger-middle ft) 3
         (core-pvector-large-finger-p0 ft) (core-pvector-large-finger-p1 ft)
         (core-pvector-large-finger-p2 ft) (core-pvector-large-finger-p3 ft)
         s0 s1 item #f)]
       [(fx= slen 3)
        (make-core-pvector-large-finger/inline
         len (core-pvector-large-finger-prefix-length ft)
         (core-pvector-large-finger-middle ft) 4
         (core-pvector-large-finger-p0 ft) (core-pvector-large-finger-p1 ft)
         (core-pvector-large-finger-p2 ft) (core-pvector-large-finger-p3 ft)
         s0 s1 s2 item)]
       [else
        ;; a full digit [a b c d] becomes [d item] with a node of
        ;; [a b c] pushed onto the middle
        (make-core-pvector-large-finger/inline
         len (core-pvector-large-finger-prefix-length ft)
         (core-ft-cons-right (core-pvector-large-finger-middle ft)
                             (core-ft-node3 s0 s1 s2 level)
                             (fx+ level 1))
         2
         (core-pvector-large-finger-p0 ft) (core-pvector-large-finger-p1 ft)
         (core-pvector-large-finger-p2 ft) (core-pvector-large-finger-p3 ft)
         s3 item #f #f)]))]))

(define (core-ft-cons-list-left items ft level)
  (if (null? items)
      ft
      (core-ft-cons-left (core-ft-cons-list-left (cdr items) ft level)
                         (car items)
                         level)))

(define (core-ft-cons-list-right ft items level)
  (if (null? items)
      ft
      (core-ft-cons-list-right (core-ft-cons-right ft (car items) level)
                               (cdr items)
                               level)))

;; ---- views: remove the item at either end of a non-empty tree

(define (core-ft-view-left ft level)
  (cond
   [(core-ft-single? ft)
    (values (core-ft-single-item ft) (core-ft-make-empty level))]
   [else
    (let* ([plen (core-pvector-large-finger-prefix-length ft)]
           [a (core-pvector-large-finger-p0 ft)]
           [len (fx- (core-pvector-large-finger-length ft)
                     (core-item-measure a level))])
      (if (fx> plen 1)
          (values a
                  (make-core-pvector-large-finger/inline
                   len (fx- plen 1)
                   (core-pvector-large-finger-middle ft)
                   (core-pvector-large-finger-suffix-length ft)
                   (core-pvector-large-finger-p1 ft)
                   (if (fx> plen 2) (core-pvector-large-finger-p2 ft) #f)
                   (if (fx> plen 3) (core-pvector-large-finger-p3 ft) #f)
                   #f
                   (core-pvector-large-finger-s0 ft) (core-pvector-large-finger-s1 ft)
                   (core-pvector-large-finger-s2 ft) (core-pvector-large-finger-s3 ft)))
          (let ([middle (core-pvector-large-finger-middle ft)])
            (if (core-ft-empty? middle)
                (values a (core-ft-from-edge ft #f len level))
                ;; reload the prefix from the middle's first node
                (let-values ([(node middle) (core-ft-view-left middle (fx+ level 1))])
                  (values a (core-ft-deep/prefix-node len node middle ft)))))))]))

(define (core-ft-view-right ft level)
  (cond
   [(core-ft-single? ft)
    (values (core-ft-make-empty level) (core-ft-single-item ft))]
   [else
    (let* ([slen (core-pvector-large-finger-suffix-length ft)]
           [a (core-pvector-large-finger-suffix-ref ft (fx- slen 1))]
           [len (fx- (core-pvector-large-finger-length ft)
                     (core-item-measure a level))])
      (if (fx> slen 1)
          (values (make-core-pvector-large-finger/inline
                   len (core-pvector-large-finger-prefix-length ft)
                   (core-pvector-large-finger-middle ft)
                   (fx- slen 1)
                   (core-pvector-large-finger-p0 ft) (core-pvector-large-finger-p1 ft)
                   (core-pvector-large-finger-p2 ft) (core-pvector-large-finger-p3 ft)
                   (core-pvector-large-finger-s0 ft)
                   (if (fx> slen 2) (core-pvector-large-finger-s1 ft) #f)
                   (if (fx> slen 3) (core-pvector-large-finger-s2 ft) #f)
                   #f)
                  a)
          (let ([middle (core-pvector-large-finger-middle ft)])
            (if (core-ft-empty? middle)
                (values (core-ft-from-edge ft #t len level) a)
                (let-values ([(middle node) (core-ft-view-right middle (fx+ level 1))])
                  (values (core-ft-deep/suffix-node len ft middle node) a))))))]))

;; deepL/deepR: a Deep from a possibly empty prefix (suffix) list, a
;; middle, and the other digit of `pv`; `len` is the result's measure
(define (core-ft-deep-l items middle pv len level)
  (cond
   [(pair? items) (core-ft-deep/prefix-list len items middle pv)]
   [(core-ft-empty? middle) (core-ft-from-edge pv #f len level)]
   [else
    (let-values ([(node middle) (core-ft-view-left middle (fx+ level 1))])
      (core-ft-deep/prefix-node len node middle pv))]))

(define (core-ft-deep-r pv middle items len level)
  (cond
   [(pair? items) (core-ft-deep/suffix-list len pv middle items)]
   [(core-ft-empty? middle) (core-ft-from-edge pv #t len level)]
   [else
    (let-values ([(middle node) (core-ft-view-right middle (fx+ level 1))])
      (core-ft-deep/suffix-node len pv middle node))]))

;; ---- concatenation

;; The two to twelve items between two Deep trees being concatenated --
;; the left suffix digit, the carried items, and the right prefix
;; digit -- grouped into nodes one level up, read in place rather than
;; through an intermediate list: n items become 3,3,...,3 nodes with a
;; final 2 or 2,2 when n is not a multiple of three.
(define (core-ft-app3-nodes ft1 items ft2 level)
  (let* ([slen (core-pvector-large-finger-suffix-length ft1)]
         [k (core-list-length items)]
         [sk (fx+ slen k)]
         [n (fx+ sk (core-pvector-large-finger-prefix-length ft2))])
    (define (item i)
      (cond
       [(fx< i slen) (core-pvector-large-finger-suffix-ref ft1 i)]
       [(fx< i sk) (core-ft-list-ref items (fx- i slen))]
       [else (core-pvector-large-finger-prefix-ref ft2 (fx- i sk))]))
    (let loop ([i 0])
      (let ([remaining (fx- n i)])
        (cond
         [(fx= remaining 2)
          (list (core-ft-node2 (item i) (item (fx+ i 1)) level))]
         [(fx= remaining 3)
          (list (core-ft-node3 (item i) (item (fx+ i 1)) (item (fx+ i 2)) level))]
         [(fx= remaining 4)
          (list (core-ft-node2 (item i) (item (fx+ i 1)) level)
                (core-ft-node2 (item (fx+ i 2)) (item (fx+ i 3)) level))]
         [else
          (cons (core-ft-node3 (item i) (item (fx+ i 1)) (item (fx+ i 2)) level)
                (loop (fx+ i 3)))])))))

;; the elements of ft1, then the items, then the elements of ft2
(define (core-ft-app3 ft1 items ft2 level)
  (cond
   [(core-ft-empty? ft1) (core-ft-cons-list-left items ft2 level)]
   [(core-ft-empty? ft2) (core-ft-cons-list-right ft1 items level)]
   [(core-ft-single? ft1)
    (core-ft-cons-left (core-ft-cons-list-left items ft2 level)
                       (core-ft-single-item ft1)
                       level)]
   [(core-ft-single? ft2)
    (core-ft-cons-right (core-ft-cons-list-right ft1 items level)
                        (core-ft-single-item ft2)
                        level)]
   [else
    (make-core-pvector-large-finger/inline
     (fx+ (core-pvector-large-finger-length ft1)
          (fx+ (core-ft-items-measure items level)
               (core-pvector-large-finger-length ft2)))
     (core-pvector-large-finger-prefix-length ft1)
     (core-ft-app3 (core-pvector-large-finger-middle ft1)
                   (core-ft-app3-nodes ft1 items ft2 level)
                   (core-pvector-large-finger-middle ft2)
                   (fx+ level 1))
     (core-pvector-large-finger-suffix-length ft2)
     (core-pvector-large-finger-p0 ft1) (core-pvector-large-finger-p1 ft1)
     (core-pvector-large-finger-p2 ft1) (core-pvector-large-finger-p3 ft1)
     (core-pvector-large-finger-s0 ft2) (core-pvector-large-finger-s1 ft2)
     (core-pvector-large-finger-s2 ft2) (core-pvector-large-finger-s3 ft2))]))

(define (core-ft-append ft1 ft2 level)
  (core-ft-app3 ft1 '() ft2 level))

;; ---- splitting by element index

;; the digit's items around the one holding `index`: the offset within
;; that item, the items before it, the item, and the items after it
(define (core-ft-split-digit pv prefix? index level)
  (let ([n (core-pvector-large-finger-edge-length pv prefix?)])
    (let loop ([i 0] [index index] [before '()])
      (let* ([item (core-pvector-large-finger-edge-ref pv prefix? i)]
             [m (core-item-measure item level)])
        (if (or (fx< index m) (fx= (fx+ i 1) n))
            (values index
                    (reverse before)
                    item
                    (let after ([j (fx+ i 1)])
                      (if (fx= j n)
                          '()
                          (cons (core-pvector-large-finger-edge-ref pv prefix? j)
                                (after (fx+ j 1))))))
            (loop (fx+ i 1) (fx- index m) (cons item before)))))))

;; the children of a node around the one holding `index`; the children
;; are items at `level`
(define (core-ft-split-node node index level)
  (let* ([a (if (core-pvector-node2? node) (core-pvector-node2-a node) (core-pvector-node3-a node))]
         [b (if (core-pvector-node2? node) (core-pvector-node2-b node) (core-pvector-node3-b node))]
         [am (core-item-measure a level)])
    (cond
     [(fx< index am) (values index '() a (if (core-pvector-node2? node) (list b) (list b (core-pvector-node3-c node))))]
     [(core-pvector-node2? node) (values (fx- index am) (list a) b '())]
     [else
      (let* ([index (fx- index am)]
             [bm (core-item-measure b level)])
        (if (fx< index bm)
            (values index (list a) b (list (core-pvector-node3-c node)))
            (values (fx- index bm) (list a b) (core-pvector-node3-c node) '())))])))

;; the tree split around the item holding element `index`: the items
;; before it, the item, the index within the item, and the items after
;; it; the tree is non-empty and the index is within its measure
(define (core-ft-split ft index level)
  (cond
   [(core-ft-single? ft)
    (values (core-ft-make-empty level) (core-ft-single-item ft) index (core-ft-make-empty level))]
   [else
    (let* ([len (core-pvector-large-finger-length ft)]
           [pm (core-ft-digit-measure ft #t level)])
      (cond
       [(fx< index pm)
        (let-values ([(sub before item after) (core-ft-split-digit ft #t index level)])
          (values (core-ft-from-list before level)
                  item
                  sub
                  (core-ft-deep-l after
                                  (core-pvector-large-finger-middle ft)
                                  ft
                                  (fx- len (fx+ (core-ft-items-measure before level)
                                                (core-item-measure item level)))
                                  level)))]
       [else
        (let* ([index (fx- index pm)]
               [middle (core-pvector-large-finger-middle ft)]
               [mm (core-ft-measure middle)])
          (cond
           [(fx< index mm)
            (let-values ([(ml node sub mr) (core-ft-split middle index (fx+ level 1))])
              (let-values ([(sub before item after) (core-ft-split-node node sub level)])
                (values (core-ft-deep-r ft ml before
                                        (fx+ pm (fx+ (core-ft-measure ml)
                                                     (core-ft-items-measure before level)))
                                        level)
                        item
                        sub
                        (core-ft-deep-l after mr ft
                                        (fx+ (core-ft-items-measure after level)
                                             (fx+ (core-ft-measure mr)
                                                  (core-ft-digit-measure ft #f level)))
                                        level))))]
           [else
            (let-values ([(sub before item after) (core-ft-split-digit ft #f (fx- index mm) level)])
              (values (core-ft-deep-r ft middle before
                                      (fx+ pm (fx+ mm (core-ft-items-measure before level)))
                                      level)
                      item
                      sub
                      (core-ft-from-list after level)))]))]))]))

;; ---- indexed access at node levels (level >= 1; items are nodes)

;; Indexing at a node level walks the digits with each item's measure
;; read once; the digit slots are unrolled so that no per-item slot
;; dispatch is paid.
(define (core-ft-ref-suffix ft index)
  (let* ([s0 (core-pvector-large-finger-s0 ft)]
         [m (core-pvector-node-measure s0)])
    (if (fx< index m)
        (core-pvector-node-ref s0 index)
        (let* ([index (fx- index m)]
               [s1 (core-pvector-large-finger-s1 ft)]
               [m (core-pvector-node-measure s1)])
          (if (fx< index m)
              (core-pvector-node-ref s1 index)
              (let* ([index (fx- index m)]
                     [s2 (core-pvector-large-finger-s2 ft)]
                     [m (core-pvector-node-measure s2)])
                (if (fx< index m)
                    (core-pvector-node-ref s2 index)
                    (core-pvector-node-ref (core-pvector-large-finger-s3 ft)
                                           (fx- index m)))))))))

(define (core-ft-ref-middle ft index level)
  (let* ([middle (core-pvector-large-finger-middle ft)]
         [mm (core-ft-measure middle)])
    (if (fx< index mm)
        (core-ft-ref middle index (fx+ level 1))
        (core-ft-ref-suffix ft (fx- index mm)))))

(define (core-ft-ref ft index level)
  (if (core-pvector-large-finger? ft)
      (let* ([plen (core-pvector-large-finger-prefix-length ft)]
             [p0 (core-pvector-large-finger-p0 ft)]
             [m (core-pvector-node-measure p0)])
        (if (fx< index m)
            (core-pvector-node-ref p0 index)
            (let ([index (fx- index m)])
              (if (fx= plen 1)
                  (core-ft-ref-middle ft index level)
                  (let* ([p1 (core-pvector-large-finger-p1 ft)]
                         [m (core-pvector-node-measure p1)])
                    (if (fx< index m)
                        (core-pvector-node-ref p1 index)
                        (let ([index (fx- index m)])
                          (if (fx= plen 2)
                              (core-ft-ref-middle ft index level)
                              (let* ([p2 (core-pvector-large-finger-p2 ft)]
                                     [m (core-pvector-node-measure p2)])
                                (if (fx< index m)
                                    (core-pvector-node-ref p2 index)
                                    (let ([index (fx- index m)])
                                      (if (fx= plen 3)
                                          (core-ft-ref-middle ft index level)
                                          (let* ([p3 (core-pvector-large-finger-p3 ft)]
                                                 [m (core-pvector-node-measure p3)])
                                            (if (fx< index m)
                                                (core-pvector-node-ref p3 index)
                                                (core-ft-ref-middle ft (fx- index m) level)))))))))))))))
      (core-pvector-node-ref ft index)))

(define (core-ft-digit-set pv prefix? index value len)
  (let loop ([i 0] [index index])
    (let* ([item (core-pvector-large-finger-edge-ref pv prefix? i)]
           [m (core-pvector-node-measure item)])
      (if (fx< index m)
          (let ([item (core-pvector-node-set item index value)]
                [elen (core-pvector-large-finger-edge-length pv prefix?)])
            (if prefix?
                (core-pvector-large-finger-with-prefix-vector
                 pv len
                 (core-vector-set/immutable (core-pvector-large-finger-prefix pv) elen i item)
                 (core-pvector-large-finger-middle pv))
                (core-pvector-large-finger-with-suffix-vector
                 pv len
                 (core-pvector-large-finger-middle pv)
                 (core-vector-set/immutable (core-pvector-large-finger-suffix pv) elen i item))))
          (loop (fx+ i 1) (fx- index m))))))

(define (core-ft-set ft index value level)
  (if (core-pvector-large-finger? ft)
      (let ([pm (core-ft-digit-measure ft #t level)]
            [len (core-pvector-large-finger-length ft)])
        (if (fx< index pm)
            (core-ft-digit-set ft #t index value len)
            (let* ([index (fx- index pm)]
                   [middle (core-pvector-large-finger-middle ft)]
                   [mm (core-ft-measure middle)])
              (if (fx< index mm)
                  (core-pvector-large-finger-with-middle
                   ft len
                   (core-ft-set middle index value (fx+ level 1)))
                  (core-ft-digit-set ft #f (fx- index mm) value len)))))
      (core-pvector-node-set ft index value)))

;; ---- traversal
;; `f` receives the accumulator, an item, and the item's level; items
;; arrive in element order (or reverse element order).

(define (core-ft-fold-edge pv prefix? acc f level)
  (let ([n (core-pvector-large-finger-edge-length pv prefix?)])
    (let loop ([i 0] [acc acc])
      (if (fx= i n)
          acc
          (loop (fx+ i 1)
                (f acc (core-pvector-large-finger-edge-ref pv prefix? i) level))))))

(define (core-ft-fold-edge/reverse pv prefix? acc f level)
  (let loop ([i (fx- (core-pvector-large-finger-edge-length pv prefix?) 1)] [acc acc])
    (if (fx< i 0)
        acc
        (loop (fx- i 1)
              (f acc (core-pvector-large-finger-edge-ref pv prefix? i) level)))))

(define (core-ft-fold-items ft acc f level)
  (cond
   [(core-ft-empty? ft) acc]
   [(core-ft-single? ft) (f acc (core-ft-single-item ft) level)]
   [else
    (let* ([acc (core-ft-fold-edge ft #t acc f level)]
           [acc (core-ft-fold-items (core-pvector-large-finger-middle ft) acc f (fx+ level 1))])
      (core-ft-fold-edge ft #f acc f level))]))

(define (core-ft-fold-items/reverse ft acc f level)
  (cond
   [(core-ft-empty? ft) acc]
   [(core-ft-single? ft) (f acc (core-ft-single-item ft) level)]
   [else
    (let* ([acc (core-ft-fold-edge/reverse ft #f acc f level)]
           [acc (core-ft-fold-items/reverse (core-pvector-large-finger-middle ft) acc f (fx+ level 1))])
      (core-ft-fold-edge/reverse ft #t acc f level))]))

;; Range traversal in absolute element coordinates: `base` is the
;; position of the tree's first element, and `f` receives the
;; accumulator, an item overlapping [start, end), the item's absolute
;; start, and its level.

(define (core-ft-fold-edge-range pv prefix? base start end acc f level)
  (let ([n (core-pvector-large-finger-edge-length pv prefix?)])
    (let loop ([i 0] [pos base] [acc acc])
      (if (or (fx= i n) (fx>= pos end))
          acc
          (let* ([item (core-pvector-large-finger-edge-ref pv prefix? i)]
                 [m (core-item-measure item level)]
                 [next (fx+ pos m)])
            (loop (fx+ i 1)
                  next
                  (if (fx> next start) (f acc item pos level) acc)))))))

(define (core-ft-fold-edge-range/reverse pv prefix? end-pos start end acc f level)
  ;; `end-pos` is the absolute end of the digit
  (let loop ([i (fx- (core-pvector-large-finger-edge-length pv prefix?) 1)] [pos end-pos] [acc acc])
    (if (or (fx< i 0) (fx<= pos start))
        acc
        (let* ([item (core-pvector-large-finger-edge-ref pv prefix? i)]
               [m (core-item-measure item level)]
               [item-start (fx- pos m)])
          (loop (fx- i 1)
                item-start
                (if (fx< item-start end) (f acc item item-start level) acc))))))

(define (core-ft-fold-items-range ft base start end acc f level)
  (cond
   [(core-ft-empty? ft) acc]
   [(core-ft-single? ft)
    (let ([item (core-ft-single-item ft)])
      (if (and (fx< base end) (fx> (fx+ base (core-item-measure item level)) start))
          (f acc item base level)
          acc))]
   [else
    (let* ([acc (core-ft-fold-edge-range ft #t base start end acc f level)]
           [pm (core-ft-digit-measure ft #t level)]
           [middle (core-pvector-large-finger-middle ft)]
           [mbase (fx+ base pm)]
           [sbase (fx+ mbase (core-ft-measure middle))]
           [acc (if (and (fx< mbase end) (fx> sbase start))
                    (core-ft-fold-items-range middle mbase start end acc f (fx+ level 1))
                    acc)])
      (if (fx< sbase end)
          (core-ft-fold-edge-range ft #f sbase start end acc f level)
          acc))]))

(define (core-ft-fold-items-range/reverse ft base start end acc f level)
  (cond
   [(core-ft-empty? ft) acc]
   [(core-ft-single? ft)
    (let ([item (core-ft-single-item ft)])
      (if (and (fx< base end) (fx> (fx+ base (core-item-measure item level)) start))
          (f acc item base level)
          acc))]
   [else
    (let* ([pm (core-ft-digit-measure ft #t level)]
           [middle (core-pvector-large-finger-middle ft)]
           [mbase (fx+ base pm)]
           [sbase (fx+ mbase (core-ft-measure middle))]
           [total (fx+ base (core-pvector-large-finger-length ft))]
           [acc (if (fx< sbase end)
                    (core-ft-fold-edge-range/reverse ft #f total start end acc f level)
                    acc)]
           [acc (if (and (fx< mbase end) (fx> sbase start))
                    (core-ft-fold-items-range/reverse middle mbase start end acc f (fx+ level 1))
                    acc)])
      (if (fx> mbase start)
          (core-ft-fold-edge-range/reverse ft #t mbase start end acc f level)
          acc))]))

;; ---- shape-preserving map and mirror reversal

(define (core-item-map item proc level)
  (if (fx= level 0) (proc item) (core-pvector-node-map-all item proc)))

(define (core-ft-map-all ft proc level)
  (cond
   [(core-ft-empty? ft) ft]
   [(core-ft-single? ft)
    (core-ft-make-single (core-item-map (core-ft-single-item ft) proc level) level)]
   [else
    ;; the explicit let* sequencing keeps the procedure's call order
    ;; left-to-right, which is observable and guaranteed
    (let* ([plen (core-pvector-large-finger-prefix-length ft)]
           [slen (core-pvector-large-finger-suffix-length ft)]
           [p0 (core-item-map (core-pvector-large-finger-p0 ft) proc level)]
           [p1 (if (fx> plen 1) (core-item-map (core-pvector-large-finger-p1 ft) proc level) #f)]
           [p2 (if (fx> plen 2) (core-item-map (core-pvector-large-finger-p2 ft) proc level) #f)]
           [p3 (if (fx> plen 3) (core-item-map (core-pvector-large-finger-p3 ft) proc level) #f)]
           [middle (core-ft-map-all (core-pvector-large-finger-middle ft) proc (fx+ level 1))]
           [s0 (core-item-map (core-pvector-large-finger-s0 ft) proc level)]
           [s1 (if (fx> slen 1) (core-item-map (core-pvector-large-finger-s1 ft) proc level) #f)]
           [s2 (if (fx> slen 2) (core-item-map (core-pvector-large-finger-s2 ft) proc level) #f)]
           [s3 (if (fx> slen 3) (core-item-map (core-pvector-large-finger-s3 ft) proc level) #f)])
      (%make-core-pvector-large-finger
       (core-pvector-large-finger-length ft) plen middle slen
       p0 p1 p2 p3 s0 s1 s2 s3))]))

;; ---- shape-preserving map for `make-reader-graph`
;;
;; Like `core-ft-map-all`, except that a node or tree whose elements all
;; map to themselves (by `eq?`) is returned as it is, and that `memo`,
;; an eq-hashtable, records the result for each node and each middle
;; tree, so one that is shared, within a pvector or among the pvectors
;; mapped with the same `memo`, is mapped once. The work is then
;; proportional to the number of distinct nodes and not to the length: a
;; pvector appended to itself k times has 2^k times the length and O(k)
;; more nodes.
;;
;; `proc` can come back to a node that is being mapped, through an
;; element that reaches another pvector with that node; the node is then
;; mapped again from there, and either result stands for it.

(define (core-item-map/shared item proc memo level)
  (if (fx= level 0)
      (proc item)
      (core-pvector-node-map/shared item proc memo)))

(define (core-pvector-node-map/shared node proc memo)
  (or (eq-hashtable-ref memo node #f)
      (let* ([child-level (fx- (core-pvector-node-level node) 1)]
             [new-node
              (if (core-pvector-node2? node)
                  (let* ([a (core-pvector-node2-a node)]
                         [b (core-pvector-node2-b node)]
                         [new-a (core-item-map/shared a proc memo child-level)]
                         [new-b (core-item-map/shared b proc memo child-level)])
                    (if (and (eq? a new-a) (eq? b new-b))
                        node
                        (%make-core-pvector-node2-packed
                         (core-pvector-node2-packed node) new-a new-b)))
                  (let* ([a (core-pvector-node3-a node)]
                         [b (core-pvector-node3-b node)]
                         [c (core-pvector-node3-c node)]
                         [new-a (core-item-map/shared a proc memo child-level)]
                         [new-b (core-item-map/shared b proc memo child-level)]
                         [new-c (core-item-map/shared c proc memo child-level)])
                    (if (and (eq? a new-a) (eq? b new-b) (eq? c new-c))
                        node
                        (%make-core-pvector-node3-packed
                         (core-pvector-node3-packed node) new-a new-b new-c))))])
        (eq-hashtable-set! memo node new-node)
        new-node)))

(define (core-ft-map/shared ft proc memo level)
  (cond
   [(core-ft-empty? ft) ft]
   [(core-ft-single? ft)
    (let* ([item (core-ft-single-item ft)]
           [new-item (core-item-map/shared item proc memo level)])
      (if (eq? item new-item)
          ft
          (core-ft-make-single new-item level)))]
   ;; the level-0 tree is the pvector itself, which the caller tracks
   [(and (fx> level 0) (eq-hashtable-ref memo ft #f))
    => (lambda (new-ft) new-ft)]
   [else
    ;; an unused digit slot keeps its content, so only the items count
    ;; for "unchanged"
    (let* ([plen (core-pvector-large-finger-prefix-length ft)]
           [slen (core-pvector-large-finger-suffix-length ft)]
           [p0 (core-pvector-large-finger-p0 ft)]
           [p1 (core-pvector-large-finger-p1 ft)]
           [p2 (core-pvector-large-finger-p2 ft)]
           [p3 (core-pvector-large-finger-p3 ft)]
           [middle (core-pvector-large-finger-middle ft)]
           [s0 (core-pvector-large-finger-s0 ft)]
           [s1 (core-pvector-large-finger-s1 ft)]
           [s2 (core-pvector-large-finger-s2 ft)]
           [s3 (core-pvector-large-finger-s3 ft)]
           [new-p0 (core-item-map/shared p0 proc memo level)]
           [new-p1 (if (fx> plen 1) (core-item-map/shared p1 proc memo level) p1)]
           [new-p2 (if (fx> plen 2) (core-item-map/shared p2 proc memo level) p2)]
           [new-p3 (if (fx> plen 3) (core-item-map/shared p3 proc memo level) p3)]
           [new-middle (core-ft-map/shared middle proc memo (fx+ level 1))]
           [new-s0 (core-item-map/shared s0 proc memo level)]
           [new-s1 (if (fx> slen 1) (core-item-map/shared s1 proc memo level) s1)]
           [new-s2 (if (fx> slen 2) (core-item-map/shared s2 proc memo level) s2)]
           [new-s3 (if (fx> slen 3) (core-item-map/shared s3 proc memo level) s3)]
           [new-ft (if (and (eq? p0 new-p0) (eq? p1 new-p1) (eq? p2 new-p2) (eq? p3 new-p3)
                            (eq? middle new-middle)
                            (eq? s0 new-s0) (eq? s1 new-s1) (eq? s2 new-s2) (eq? s3 new-s3))
                       ft
                       (%make-core-pvector-large-finger
                        (core-pvector-large-finger-length ft) plen new-middle slen
                        new-p0 new-p1 new-p2 new-p3 new-s0 new-s1 new-s2 new-s3))])
      (when (fx> level 0)
        (eq-hashtable-set! memo ft new-ft))
      new-ft)]))

;; For `make-reader-graph`: the pvector with each element replaced by
;; `(proc element)`, in the same shape, or `pv` itself when every
;; element maps to itself.
(define (core-pvector-map/shared pv proc memo)
  (core-ft-map/shared pv proc memo 0))

(define (core-item-reverse item level)
  (if (fx= level 0) item (core-pvector-node-reverse-all item)))

(define (core-ft-reverse ft level)
  (cond
   [(core-ft-empty? ft) ft]
   [(core-ft-single? ft)
    (core-ft-make-single (core-item-reverse (core-ft-single-item ft) level) level)]
   [else
    (let* ([plen (core-pvector-large-finger-prefix-length ft)]
           [slen (core-pvector-large-finger-suffix-length ft)]
           ;; new prefix = suffix reversed; new suffix = prefix reversed
           [rev-s (lambda (i)
                    (if (fx< i slen)
                        (core-item-reverse
                         (core-pvector-large-finger-suffix-ref ft (fx- slen (fx+ i 1)))
                         level)
                        #f))]
           [rev-p (lambda (i)
                    (if (fx< i plen)
                        (core-item-reverse
                         (core-pvector-large-finger-prefix-ref ft (fx- plen (fx+ i 1)))
                         level)
                        #f))])
      (%make-core-pvector-large-finger
       (core-pvector-large-finger-length ft) slen
       (core-ft-reverse (core-pvector-large-finger-middle ft) (fx+ level 1))
       plen
       (rev-s 0) (rev-s 1) (rev-s 2) (rev-s 3)
       (rev-p 0) (rev-p 1) (rev-p 2) (rev-p 3)))]))

;; ---- bulk construction from a vector of items

(define (core-vector-items-measure vec start end level)
  (if (fx= level 0)
      (fx- end start)
      (let loop ([i start] [m 0])
        (if (fx= i end)
            m
            (loop (fx+ i 1) (fx+ m (core-pvector-node-measure (#3%vector-ref vec i))))))))

;; the items in vec[start, end) grouped into nodes of level `node-level`
(define (core-build-next-node-level/range entries start end node-level)
  (let* ([entry-count (fx- end start)]
         [nodes (make-vector (core-next-node-count entry-count))])
    (let loop ([entry-index start] [node-index 0])
      (let ([remaining (fx- end entry-index)])
        (cond
         [(fx= remaining 0)
          nodes]
         [(fx= remaining 1)
          (#3%vector-set! nodes node-index (#3%vector-ref entries entry-index))
          nodes]
         [(fx= remaining 2)
          (#3%vector-set!
           nodes node-index
           (core-make-node2 node-level
                            (#3%vector-ref entries entry-index)
                            (#3%vector-ref entries (fx+ entry-index 1))))
          nodes]
         [(fx= remaining 3)
          (#3%vector-set!
           nodes node-index
           (core-make-node3 node-level
                            (#3%vector-ref entries entry-index)
                            (#3%vector-ref entries (fx+ entry-index 1))
                            (#3%vector-ref entries (fx+ entry-index 2))))
          nodes]
         [(fx= remaining 4)
          (#3%vector-set!
           nodes node-index
           (core-make-node2 node-level
                            (#3%vector-ref entries entry-index)
                            (#3%vector-ref entries (fx+ entry-index 1))))
          (#3%vector-set!
           nodes (fx+ node-index 1)
           (core-make-node2 node-level
                            (#3%vector-ref entries (fx+ entry-index 2))
                            (#3%vector-ref entries (fx+ entry-index 3))))
          nodes]
         [else
          (#3%vector-set!
           nodes node-index
           (core-make-node3 node-level
                            (#3%vector-ref entries entry-index)
                            (#3%vector-ref entries (fx+ entry-index 1))
                            (#3%vector-ref entries (fx+ entry-index 2))))
          (loop (fx+ entry-index 3) (fx+ node-index 1))])))))

;; a tree over the items in vec[start, end) at `level`, two or more of
;; them, with total measure `total`
(define (core-build-ft/vector vec start end total level)
  (let ([count (fx- end start)])
    (let-values ([(plen slen) (core-pvector-deep-edge-lengths count)])
      (if (fx<= count (fx* 2 core-pvector-digit-max))
          (make-core-pvector-large-finger/from-vector-ranges
           total vec start plen #f (fx- end slen) slen)
          (let* ([mid-start (fx+ start plen)]
                 [mid-end (fx- end slen)]
                 [mid-total (fx- total
                                 (fx+ (core-vector-items-measure vec start mid-start level)
                                      (core-vector-items-measure vec mid-end end level)))]
                 [nodes (core-build-next-node-level/range vec mid-start mid-end (fx+ level 1))]
                 [node-count (#%vector-length nodes)]
                 [middle (if (fx= node-count 1)
                             (#3%vector-ref nodes 0)
                             (core-build-ft/vector nodes 0 node-count mid-total (fx+ level 1)))])
            (make-core-pvector-large-finger/from-vector-ranges
             total vec start plen middle mid-end slen))))))

(define (core-vector->large-finger vec len)
  (core-build-ft/vector vec 0 len len 0))

;; ---- the element level

(define (core-pvector-large-finger-ref/known-length pv len index)
  (let ([prefix-len (core-pvector-large-finger-prefix-length pv)])
    (if (fx< index prefix-len)
        (core-pvector-large-finger-prefix-ref pv index)
        (let* ([suffix-len (core-pvector-large-finger-suffix-length pv)]
               [suffix-start (fx- len suffix-len)])
          (if (fx< index suffix-start)
              (core-ft-ref (core-pvector-large-finger-middle pv) (fx- index prefix-len) 1)
              (core-pvector-large-finger-suffix-ref pv (fx- index suffix-start)))))))

(define (core-pvector-large-finger-cons-left/known-length pv len value)
  (core-ft-cons-left pv value 0))

(define (core-pvector-large-finger-cons-left pv value)
  (core-ft-cons-left pv value 0))

(define (core-pvector-large-finger-cons-right/known-length pv len value)
  (core-ft-cons-right pv value 0))

(define (core-pvector-large-finger-cons-right pv value)
  (core-ft-cons-right pv value 0))

(define (core-pvector-node-set node index value)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (if (core-pvector-node2? node)
            (if (fx= index 0)
                (core-make-leaf-node2 value (core-pvector-node2-b node))
                (core-make-leaf-node2 (core-pvector-node2-a node) value))
            (let ([a (core-pvector-node3-a node)]
                  [b (core-pvector-node3-b node)]
                  [c (core-pvector-node3-c node)])
              (cond
               [(fx= index 0) (core-make-leaf-node3 value b c)]
               [(fx= index 1) (core-make-leaf-node3 a value c)]
               [else (core-make-leaf-node3 a b value)])))
        (if (core-pvector-node2? node)
            (let* ([a (core-pvector-node2-a node)]
                   [b (core-pvector-node2-b node)]
                   [a-measure (core-pvector-node-measure a)])
              (if (fx< index a-measure)
                  (core-make-node2
                   level
                   (core-pvector-node-set a index value)
                   b)
                  (core-make-node2 level
                                   a
                                   (core-pvector-node-set
                                    b (fx- index a-measure) value))))
            (let* ([a (core-pvector-node3-a node)]
                   [b (core-pvector-node3-b node)]
                   [c (core-pvector-node3-c node)]
                   [a-measure (core-pvector-node-measure a)]
                   [b-measure (core-pvector-node-measure b)]
                   [ab-measure (fx+ a-measure b-measure)])
              (cond
               [(fx< index a-measure)
                (core-make-node3
                 level
                 (core-pvector-node-set a index value)
                 b
                 c)]
               [(fx< index ab-measure)
                (core-make-node3 level
                                 a
                                 (core-pvector-node-set
                                  b (fx- index a-measure) value)
                                 c)]
               [else
                (core-make-node3 level
                                 a
                                 b
                                 (core-pvector-node-set
                                  c (fx- index ab-measure) value))]))))))

(define (core-pvector-large-finger-set/known-length pv len index value)
  (let ([prefix-len (core-pvector-large-finger-prefix-length pv)])
    (if (fx< index prefix-len)
        (if (eq? (core-pvector-large-finger-prefix-ref pv index) value)
            pv
            (core-pvector-large-finger-with-prefix-vector
             pv
             len
             (core-vector-set/immutable
              (core-pvector-large-finger-prefix pv)
              prefix-len
              index
              value)
             (core-pvector-large-finger-middle pv)))
        (let* ([suffix-len (core-pvector-large-finger-suffix-length pv)]
               [suffix-start (fx- len suffix-len)])
          (if (fx>= index suffix-start)
              (let ([suffix-index (fx- index suffix-start)])
                (if (eq? (core-pvector-large-finger-suffix-ref pv suffix-index) value)
                    pv
                    (core-pvector-large-finger-with-suffix-vector
                     pv
                     len
                     (core-pvector-large-finger-middle pv)
                     (core-vector-set/immutable
                      (core-pvector-large-finger-suffix pv)
                      suffix-len
                      suffix-index
                      value))))
              (let* ([middle (core-pvector-large-finger-middle pv)]
                     [middle-index (fx- index prefix-len)])
                (if (eq? (core-ft-ref middle middle-index 1) value)
                    pv
                    (core-pvector-large-finger-with-middle
                     pv
                     len
                     (core-ft-set middle middle-index value 1)))))))))

(define (core-pvector-node-count node)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        1
        (if (core-pvector-node2? node)
            (fx+ 1
                 (fx+ (core-pvector-node-count (core-pvector-node2-a node))
                      (core-pvector-node-count (core-pvector-node2-b node))))
            (fx+ 1
                 (fx+ (core-pvector-node-count (core-pvector-node3-a node))
                      (fx+ (core-pvector-node-count (core-pvector-node3-b node))
                           (core-pvector-node-count
                            (core-pvector-node3-c node)))))))))

(define (core-pvector-node2-count node)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (if (core-pvector-node2? node) 1 0)
        (if (core-pvector-node2? node)
            (fx+ 1
                 (fx+ (core-pvector-node2-count (core-pvector-node2-a node))
                      (core-pvector-node2-count (core-pvector-node2-b node))))
            (fx+ (core-pvector-node2-count (core-pvector-node3-a node))
                 (fx+ (core-pvector-node2-count (core-pvector-node3-b node))
                      (core-pvector-node2-count
                       (core-pvector-node3-c node))))))))

(define (core-pvector-node3-count node)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (if (core-pvector-node3? node) 1 0)
        (if (core-pvector-node2? node)
            (fx+ (core-pvector-node3-count (core-pvector-node2-a node))
                 (core-pvector-node3-count (core-pvector-node2-b node)))
            (fx+ 1
                 (fx+ (core-pvector-node3-count (core-pvector-node3-a node))
                      (fx+ (core-pvector-node3-count (core-pvector-node3-b node))
                           (core-pvector-node3-count
                            (core-pvector-node3-c node)))))))))

(define (core-make-single-pvector value)
  (make-core-pvector-inline 1 value #f #f #f))

(define (core-immutable-vector1 value)
  (inline:vector-immutable value))

(define (core-immutable-vector2 a b)
  (inline:vector-immutable a b))

(define (core-immutable-vector3 a b c)
  (inline:vector-immutable a b c))

(define (core-immutable-vector4 a b c d)
  (inline:vector-immutable a b c d))

(define (core-make-deep2-pvector left-value right-value)
  (make-core-pvector-large-finger/inline
   2
   1
   #f
   1
   left-value
   #f
   #f
   #f
   right-value
   #f
   #f
   #f))

(define (core-make-deep3-pvector a b c)
  (make-core-pvector-large-finger/inline
   3
   1
   #f
   2
   a
   #f
   #f
   #f
   b
   c
   #f
   #f))

(define (core-make-deep4-pvector a b c d)
  (make-core-pvector-large-finger/inline
   4
   2
   #f
   2
   a
   b
   #f
   #f
   c
   d
   #f
   #f))

(define (core-vector->pvector/no-copy immutable-vec)
  (let ([len (#%vector-length immutable-vec)])
    (cond
     [(fx= len 0)
      empty-core-pvector]
     [(fx= len 1)
      (core-make-single-pvector (#3%vector-ref immutable-vec 0))]
     [(fx= len 2)
      (core-make-deep2-pvector
       (#3%vector-ref immutable-vec 0)
       (#3%vector-ref immutable-vec 1))]
     [(fx= len 3)
      (core-make-deep3-pvector
       (#3%vector-ref immutable-vec 0)
       (#3%vector-ref immutable-vec 1)
       (#3%vector-ref immutable-vec 2))]
     [(fx= len 4)
      (core-make-deep4-pvector
       (#3%vector-ref immutable-vec 0)
       (#3%vector-ref immutable-vec 1)
       (#3%vector-ref immutable-vec 2)
       (#3%vector-ref immutable-vec 3))]
     [else
      (core-vector->large-finger immutable-vec len)])))

(define (core-immutable-vector->pvector immutable-vec)
  (core-vector->pvector/no-copy immutable-vec))

(define (core-fresh-vector->pvector vec)
  (core-vector->pvector/no-copy vec))

(define (core-vector->pvector vec)
  (cond
   [(#%vector? vec)
    (core-vector->pvector/no-copy (core-vector-copy/immutable vec))]
   [(vector? vec)
    ;; an impersonator: copy through it; `vector->immutable-vector` would
    ;; return an impersonator of an immutable vector unchanged
    (core-vector->pvector/no-copy (#3%vector->immutable-vector (vector-copy vec)))]
   [else
    (raise-argument-error 'vector->pvector "vector?" vec)]))

;; Makes the pvector `dest` the same as `src` by replacing its
;; top-level fields; both must have the same length, so that they have
;; the same top-level record type. Used by `make-reader-graph` to tie
;; a pvector that reaches itself. The fields are declared immutable,
;; so this is only for a `dest` that no one has inspected yet.
;; `core-pvector-shell` makes such a `dest` for a non-empty `src`-to-be
;; that has the shape of `pv`: a new top-level record with the fields of
;; `pv`, in time proportional to nothing but the record's size.
;; writes a field of a shell that a collection may have copied into an
;; older generation, possibly into a space whose dirty cards cannot be
;; swept, so without a write barrier (see "alloc.c")
(define record-init-old! (foreign-procedure "(cs)record_init_old" (scheme-object iptr scheme-object) void))

(define (core-pvector-shell pv)
  (if (core-pvector-inline? pv)
      (make-core-pvector-inline (core-pvector-inline-length pv)
                                (core-pvector-inline-e0 pv)
                                (core-pvector-inline-e1 pv)
                                (core-pvector-inline-e2 pv)
                                (core-pvector-inline-e3 pv))
      (core-pvector-large-finger-with-middle
       pv
       (core-pvector-large-finger-length pv)
       (core-pvector-large-finger-middle pv))))

(define (core-pvector-shell-sync! dest src)
  (let ([n (cond
            [(and (core-pvector-inline? src) (core-pvector-inline? dest)) 5]
            [(and (core-pvector-large-finger? src) (core-pvector-large-finger? dest)) 12]
            [else (raise-arguments-error 'make-reader-graph
                                         "internal error: pvector shell mismatch")])])
    (let loop ([i 0])
      (when (fx< i n)
        (record-init-old! dest i (#%$record-ref src i))
        (loop (fx+ i 1))))))

(define (core-list->pvector lst)
  (unless (list? lst)
    (raise-argument-error 'list->pvector "list?" lst))
  (let ([len (core-list-length lst)])
    (cond
     [(fx= len 0) empty-core-pvector]
     [(fx= len 1) (core-make-single-pvector (car lst))]
     [(fx= len 2) (core-make-deep2-pvector (car lst) (cadr lst))]
     [(fx= len 3)
      (core-make-deep3-pvector
       (car lst)
       (cadr lst)
       (car (cddr lst)))]
     [(fx= len 4)
      (core-make-deep4-pvector
       (car lst)
       (cadr lst)
       (car (cddr lst))
       (car (cdddr lst)))]
     [else
      (let ([vec (make-vector len)])
        (let loop ([lst lst] [i 0])
          (unless (null? lst)
            (#3%vector-set! vec i (car lst))
            (loop (cdr lst) (fx+ i 1))))
        (core-vector->pvector/no-copy vec))])))

(define (core-make-pvector len value)
  (unless (or (and (fixnum? len) (fx>= len 0))
              (and (bignum? len) (positive? len)))
    (raise-argument-error 'make-pvector "exact-nonnegative-integer?" len))
  (when (or (bignum? len) (fx> len core-pvector-max-length))
    (raise-arguments-error 'make-pvector
                           "length exceeds the maximum pvector length"
                           "length" len
                           "maximum" core-pvector-max-length))
  (cond
   [(fx= len 0)
    empty-core-pvector]
   [(fx= len 1)
    (core-make-single-pvector value)]
   [(fx= len 2)
    (core-make-deep2-pvector value value)]
   [(fx= len 3)
    (core-make-deep3-pvector value value value)]
   [(fx= len 4)
    (core-make-deep4-pvector value value value value)]
   [else
    (core-vector->pvector/no-copy (make-vector len value))]))

(define (core-pvector-inline-ref pv index)
  (cond
   [(fx= index 0) (core-pvector-inline-e0 pv)]
   [(fx= index 1) (core-pvector-inline-e1 pv)]
   [(fx= index 2) (core-pvector-inline-e2 pv)]
   [else (core-pvector-inline-e3 pv)]))

(define (core-pvector-ref/unchecked pv index)
  (cond
   [(core-pvector-inline? pv)
    (core-pvector-inline-ref pv index)]
   [(core-pvector-large-finger? pv)
    (core-pvector-large-finger-ref pv index)]
   [else
    (error 'pvector-ref "index out of bounds")]))

(define (core-pvector-large-finger-ref pv index)
  (core-pvector-large-finger-ref/known-length
   pv
   (core-pvector-large-finger-length pv)
   index))

(define (core-pvector-ref/unchecked/known-length pv len index)
  (cond
   [(core-pvector-inline? pv)
    (core-pvector-inline-ref pv index)]
   [(core-pvector-large-finger? pv)
    (core-pvector-large-finger-ref/known-length pv len index)]
   [else
    (error 'pvector-ref "index out of bounds")]))

(define (core-pvector-node-leaf-fill-range! dest offset node start end)
  (if (core-pvector-node2? node)
      (let ([offset (if (and (fx< start 1) (fx< 0 end))
                        (begin
                          (#3%vector-set! dest offset (core-pvector-node2-a node))
                          (fx+ offset 1))
                        offset)])
        (if (and (fx< start 2) (fx< 1 end))
            (begin
              (#3%vector-set! dest offset (core-pvector-node2-b node))
              (fx+ offset 1))
            offset))
      (let* ([offset (if (and (fx< start 1) (fx< 0 end))
                         (begin
                           (#3%vector-set! dest offset (core-pvector-node3-a node))
                           (fx+ offset 1))
                         offset)]
             [offset (if (and (fx< start 2) (fx< 1 end))
                         (begin
                           (#3%vector-set! dest offset (core-pvector-node3-b node))
                           (fx+ offset 1))
                         offset)])
        (if (and (fx< start 3) (fx< 2 end))
            (begin
              (#3%vector-set! dest offset (core-pvector-node3-c node))
              (fx+ offset 1))
            offset))))

(define (core-pvector-node-leaf-map-range! dest offset node start end proc)
  (if (core-pvector-node2? node)
      (let ([offset (if (and (fx< start 1) (fx< 0 end))
                        (begin
                          (#3%vector-set!
                           dest
                           offset
                           (proc (core-pvector-node2-a node)))
                          (fx+ offset 1))
                        offset)])
        (if (and (fx< start 2) (fx< 1 end))
            (begin
              (#3%vector-set!
               dest
               offset
               (proc (core-pvector-node2-b node)))
              (fx+ offset 1))
            offset))
      (let* ([offset (if (and (fx< start 1) (fx< 0 end))
                         (begin
                           (#3%vector-set!
                            dest
                            offset
                            (proc (core-pvector-node3-a node)))
                           (fx+ offset 1))
                         offset)]
             [offset (if (and (fx< start 2) (fx< 1 end))
                         (begin
                           (#3%vector-set!
                            dest
                            offset
                            (proc (core-pvector-node3-b node)))
                           (fx+ offset 1))
                         offset)])
        (if (and (fx< start 3) (fx< 2 end))
            (begin
              (#3%vector-set!
               dest
               offset
               (proc (core-pvector-node3-c node)))
              (fx+ offset 1))
            offset))))

(define (core-pvector-node-leaf-for-each-range node start end proc)
  (if (core-pvector-node2? node)
      (begin
        (when (and (fx< start 1) (fx< 0 end))
          (proc (core-pvector-node2-a node)))
        (when (and (fx< start 2) (fx< 1 end))
          (proc (core-pvector-node2-b node))))
      (begin
        (when (and (fx< start 1) (fx< 0 end))
          (proc (core-pvector-node3-a node)))
        (when (and (fx< start 2) (fx< 1 end))
          (proc (core-pvector-node3-b node)))
        (when (and (fx< start 3) (fx< 2 end))
          (proc (core-pvector-node3-c node))))))

(define (core-pvector-node-leaf->list-range node start end acc)
  (if (core-pvector-node2? node)
      (let* ([acc (if (and (fx< start 2) (fx< 1 end))
                      (cons (core-pvector-node2-b node) acc)
                      acc)]
             [acc (if (and (fx< start 1) (fx< 0 end))
                      (cons (core-pvector-node2-a node) acc)
                      acc)])
        acc)
      (let* ([acc (if (and (fx< start 3) (fx< 2 end))
                      (cons (core-pvector-node3-c node) acc)
                      acc)]
             [acc (if (and (fx< start 2) (fx< 1 end))
                      (cons (core-pvector-node3-b node) acc)
                      acc)]
             [acc (if (and (fx< start 1) (fx< 0 end))
                      (cons (core-pvector-node3-a node) acc)
                      acc)])
        acc)))

(define (core-pvector-node-leaf-fill-all! dest offset node)
  (if (core-pvector-node2? node)
      (begin
        (#3%vector-set! dest offset (core-pvector-node2-a node))
        (#3%vector-set! dest (fx+ offset 1) (core-pvector-node2-b node))
        (fx+ offset 2))
      (begin
        (#3%vector-set! dest offset (core-pvector-node3-a node))
        (#3%vector-set! dest (fx+ offset 1) (core-pvector-node3-b node))
        (#3%vector-set! dest (fx+ offset 2) (core-pvector-node3-c node))
        (fx+ offset 3))))

(define (core-pvector-node-leaf-map-all! dest offset node proc)
  (if (core-pvector-node2? node)
      (begin
        (#3%vector-set! dest offset (proc (core-pvector-node2-a node)))
        (#3%vector-set! dest (fx+ offset 1) (proc (core-pvector-node2-b node)))
        (fx+ offset 2))
      (begin
        (#3%vector-set! dest offset (proc (core-pvector-node3-a node)))
        (#3%vector-set! dest (fx+ offset 1) (proc (core-pvector-node3-b node)))
        (#3%vector-set! dest (fx+ offset 2) (proc (core-pvector-node3-c node)))
        (fx+ offset 3))))

(define (core-pvector-node-leaf-for-each-all node proc)
  (if (core-pvector-node2? node)
      (begin
        (proc (core-pvector-node2-a node))
        (proc (core-pvector-node2-b node)))
      (begin
        (proc (core-pvector-node3-a node))
        (proc (core-pvector-node3-b node))
        (proc (core-pvector-node3-c node)))))

(define (core-pvector-node-leaf->list-all node acc)
  (if (core-pvector-node2? node)
      (cons (core-pvector-node2-a node)
            (cons (core-pvector-node2-b node) acc))
      (cons (core-pvector-node3-a node)
            (cons (core-pvector-node3-b node)
                  (cons (core-pvector-node3-c node) acc)))))

(define (core-pvector-node-fill-all! dest offset node)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (core-pvector-node-leaf-fill-all! dest offset node)
        (if (core-pvector-node2? node)
            (let ([offset (core-pvector-node-fill-all!
                           dest
                           offset
                           (core-pvector-node2-a node))])
              (core-pvector-node-fill-all!
               dest
               offset
               (core-pvector-node2-b node)))
            (let* ([offset (core-pvector-node-fill-all!
                            dest
                            offset
                            (core-pvector-node3-a node))]
                   [offset (core-pvector-node-fill-all!
                            dest
                            offset
                            (core-pvector-node3-b node))])
              (core-pvector-node-fill-all!
               dest
               offset
               (core-pvector-node3-c node)))))))

(define (core-pvector-node-map-all! dest offset node proc)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (core-pvector-node-leaf-map-all! dest offset node proc)
        (if (core-pvector-node2? node)
            (let ([offset (core-pvector-node-map-all!
                           dest
                           offset
                           (core-pvector-node2-a node)
                           proc)])
              (core-pvector-node-map-all!
               dest
               offset
               (core-pvector-node2-b node)
               proc))
            (let* ([offset (core-pvector-node-map-all!
                            dest
                            offset
                            (core-pvector-node3-a node)
                            proc)]
                   [offset (core-pvector-node-map-all!
                            dest
                            offset
                            (core-pvector-node3-b node)
                            proc)])
              (core-pvector-node-map-all!
               dest
               offset
               (core-pvector-node3-c node)
               proc))))))

(define (core-pvector-node-for-each-all node proc)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (core-pvector-node-leaf-for-each-all node proc)
        (if (core-pvector-node2? node)
            (begin
              (core-pvector-node-for-each-all (core-pvector-node2-a node) proc)
              (core-pvector-node-for-each-all (core-pvector-node2-b node) proc))
            (begin
              (core-pvector-node-for-each-all (core-pvector-node3-a node) proc)
              (core-pvector-node-for-each-all (core-pvector-node3-b node) proc)
              (core-pvector-node-for-each-all (core-pvector-node3-c node) proc))))))

(define (core-pvector-node->list-all node acc)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (core-pvector-node-leaf->list-all node acc)
        (if (core-pvector-node2? node)
            (let ([acc (core-pvector-node->list-all
                        (core-pvector-node2-b node)
                        acc)])
              (core-pvector-node->list-all
               (core-pvector-node2-a node)
               acc))
            (let* ([acc (core-pvector-node->list-all
                         (core-pvector-node3-c node)
                         acc)]
                   [acc (core-pvector-node->list-all
                         (core-pvector-node3-b node)
                         acc)])
              (core-pvector-node->list-all
               (core-pvector-node3-a node)
               acc))))))

(define (core-pvector-node-fill-entry! dest offset entry entry-start start end)
  (let* ([entry-measure (core-pvector-node-measure entry)]
         [entry-end (fx+ entry-start entry-measure)]
         [copy-start (fxmax start entry-start)]
         [copy-end (fxmin end entry-end)])
    (if (fx< copy-start copy-end)
        (core-pvector-node-fill-range!
         dest
         offset
         entry
         (fx- copy-start entry-start)
         (fx- copy-end entry-start))
        offset)))

(define (core-pvector-node-map-entry! dest offset entry entry-start start end proc)
  (let* ([entry-measure (core-pvector-node-measure entry)]
         [entry-end (fx+ entry-start entry-measure)]
         [map-start (fxmax start entry-start)]
         [map-end (fxmin end entry-end)])
    (if (fx< map-start map-end)
        (core-pvector-node-map-range!
         dest
         offset
         entry
         (fx- map-start entry-start)
         (fx- map-end entry-start)
         proc)
        offset)))

(define (core-pvector-node-fill-range! dest dest-offset node start end)
  (if (and (fx= start 0)
           (fx= end (core-pvector-node-measure node)))
      (core-pvector-node-fill-all! dest dest-offset node)
      (let ([level (core-pvector-node-level node)])
        (if (fx= level 1)
            (core-pvector-node-leaf-fill-range! dest dest-offset node start end)
            (if (core-pvector-node2? node)
                (let* ([a (core-pvector-node2-a node)]
                       [a-measure (core-pvector-node-measure a)]
                       [offset (core-pvector-node-fill-entry!
                                dest dest-offset a 0 start end)])
                  (core-pvector-node-fill-entry!
                   dest offset (core-pvector-node2-b node) a-measure start end))
                (let* ([a (core-pvector-node3-a node)]
                       [b (core-pvector-node3-b node)]
                       [a-measure (core-pvector-node-measure a)]
                       [b-start a-measure]
                       [c-start (fx+ a-measure (core-pvector-node-measure b))]
                       [offset (core-pvector-node-fill-entry!
                                dest dest-offset a 0 start end)]
                       [offset (core-pvector-node-fill-entry!
                                dest offset b b-start start end)])
                  (core-pvector-node-fill-entry!
                   dest offset (core-pvector-node3-c node) c-start start end)))))))

(define (core-pvector-node-map-range! dest dest-offset node start end proc)
  (if (and (fx= start 0)
           (fx= end (core-pvector-node-measure node)))
      (core-pvector-node-map-all! dest dest-offset node proc)
      (let ([level (core-pvector-node-level node)])
        (if (fx= level 1)
            (core-pvector-node-leaf-map-range! dest dest-offset node start end proc)
            (if (core-pvector-node2? node)
                (let* ([a (core-pvector-node2-a node)]
                       [a-measure (core-pvector-node-measure a)]
                       [offset (core-pvector-node-map-entry!
                                dest dest-offset a 0 start end proc)])
                  (core-pvector-node-map-entry!
                   dest offset (core-pvector-node2-b node) a-measure start end proc))
                (let* ([a (core-pvector-node3-a node)]
                       [b (core-pvector-node3-b node)]
                       [a-measure (core-pvector-node-measure a)]
                       [b-start a-measure]
                       [c-start (fx+ a-measure (core-pvector-node-measure b))]
                       [offset (core-pvector-node-map-entry!
                                dest dest-offset a 0 start end proc)]
                       [offset (core-pvector-node-map-entry!
                                dest offset b b-start start end proc)])
                  (core-pvector-node-map-entry!
                   dest offset (core-pvector-node3-c node) c-start start end proc)))))))

(define (core-pvector-large-finger-fill-range!/known-length dest dest-offset pv len start end)
  (cond
   [(fx= start end) dest-offset]
   [(and (fx= start 0) (fx= end len))
    (core-ft-fold-items
     pv dest-offset
     (lambda (offset item level)
       (if (fx= level 0)
           (begin (#3%vector-set! dest offset item) (fx+ offset 1))
           (core-pvector-node-fill-all! dest offset item)))
     0)]
   [else
    (core-ft-fold-items-range
     pv 0 start end dest-offset
     (lambda (offset item item-start level)
       (if (fx= level 0)
           (begin (#3%vector-set! dest offset item) (fx+ offset 1))
           (core-pvector-node-fill-entry! dest offset item item-start start end)))
     0)]))

(define (core-pvector-fill-range!/known-length vec offset pv len start end)
  (cond
   [(fx= start end)
    offset]
   [(core-pvector-inline? pv)
    (let loop ([i start] [offset offset])
      (if (fx= i end)
          offset
          (begin
            (#3%vector-set! vec offset (core-pvector-inline-ref pv i))
            (loop (fx+ i 1) (fx+ offset 1)))))]
   [(core-pvector-large-finger? pv)
    (core-pvector-large-finger-fill-range!/known-length vec offset pv len start end)]
   [else offset]))

(define (core-pvector-node-for-each-entry entry entry-start start end proc)
  (let* ([entry-measure (core-pvector-node-measure entry)]
         [entry-end (fx+ entry-start entry-measure)]
         [visit-start (fxmax start entry-start)]
         [visit-end (fxmin end entry-end)])
    (when (fx< visit-start visit-end)
      (core-pvector-node-for-each-range
       entry
       (fx- visit-start entry-start)
       (fx- visit-end entry-start)
       proc))))

(define (core-pvector-node->list-entry entry entry-start start end acc)
  (let* ([entry-measure (core-pvector-node-measure entry)]
         [entry-end (fx+ entry-start entry-measure)]
         [copy-start (fxmax start entry-start)]
         [copy-end (fxmin end entry-end)])
    (if (fx< copy-start copy-end)
        (core-pvector-node->list-range
         entry
         (fx- copy-start entry-start)
         (fx- copy-end entry-start)
         acc)
        acc)))

(define (core-pvector-node-for-each-range node start end proc)
  (if (and (fx= start 0)
           (fx= end (core-pvector-node-measure node)))
      (core-pvector-node-for-each-all node proc)
      (let ([level (core-pvector-node-level node)])
        (if (fx= level 1)
            (core-pvector-node-leaf-for-each-range node start end proc)
            (if (core-pvector-node2? node)
                (let* ([a (core-pvector-node2-a node)]
                       [a-measure (core-pvector-node-measure a)])
                  (core-pvector-node-for-each-entry a 0 start end proc)
                  (core-pvector-node-for-each-entry
                   (core-pvector-node2-b node) a-measure start end proc))
                (let* ([a (core-pvector-node3-a node)]
                       [b (core-pvector-node3-b node)]
                       [a-measure (core-pvector-node-measure a)]
                       [b-start a-measure]
                       [c-start (fx+ a-measure (core-pvector-node-measure b))])
                  (core-pvector-node-for-each-entry a 0 start end proc)
                  (core-pvector-node-for-each-entry b b-start start end proc)
                  (core-pvector-node-for-each-entry
                   (core-pvector-node3-c node) c-start start end proc)))))))

(define (core-pvector-node->list-range node start end acc)
  (if (and (fx= start 0)
           (fx= end (core-pvector-node-measure node)))
      (core-pvector-node->list-all node acc)
      (let ([level (core-pvector-node-level node)])
        (if (fx= level 1)
            (core-pvector-node-leaf->list-range node start end acc)
            (if (core-pvector-node2? node)
                (let* ([a (core-pvector-node2-a node)]
                       [a-measure (core-pvector-node-measure a)]
                       [acc (core-pvector-node->list-entry
                             (core-pvector-node2-b node) a-measure start end acc)])
                  (core-pvector-node->list-entry a 0 start end acc))
                (let* ([a (core-pvector-node3-a node)]
                       [b (core-pvector-node3-b node)]
                       [a-measure (core-pvector-node-measure a)]
                       [b-start a-measure]
                       [c-start (fx+ a-measure (core-pvector-node-measure b))]
                       [acc (core-pvector-node->list-entry
                             (core-pvector-node3-c node) c-start start end acc)]
                       [acc (core-pvector-node->list-entry
                             b b-start start end acc)])
                  (core-pvector-node->list-entry a 0 start end acc)))))))

(define (core-pvector-large-finger-for-each-range/known-length pv len start end proc)
  (cond
   [(fx= start end) (void)]
   [(and (fx= start 0) (fx= end len))
    (core-ft-fold-items
     pv #f
     (lambda (acc item level)
       (if (fx= level 0)
           (proc item)
           (core-pvector-node-for-each-all item proc))
       #f)
     0)
    (void)]
   [else
    (core-ft-fold-items-range
     pv 0 start end #f
     (lambda (acc item item-start level)
       (if (fx= level 0)
           (proc item)
           (core-pvector-node-for-each-entry item item-start start end proc))
       #f)
     0)
    (void)]))

(define (core-pvector-node-leaf-fold-left-all node acc proc)
  (if (core-pvector-node2? node)
      (let ([acc (proc acc (core-pvector-node2-a node))])
        (proc acc (core-pvector-node2-b node)))
      (let* ([acc (proc acc (core-pvector-node3-a node))]
             [acc (proc acc (core-pvector-node3-b node))])
        (proc acc (core-pvector-node3-c node)))))

(define (core-pvector-node-fold-left-all node acc proc)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (core-pvector-node-leaf-fold-left-all node acc proc)
        (if (core-pvector-node2? node)
            (let ([acc
                   (core-pvector-node-fold-left-all
                    (core-pvector-node2-a node)
                    acc
                    proc)])
              (core-pvector-node-fold-left-all
               (core-pvector-node2-b node)
               acc
               proc))
            (let* ([acc
                    (core-pvector-node-fold-left-all
                     (core-pvector-node3-a node)
                     acc
                     proc)]
                   [acc
                    (core-pvector-node-fold-left-all
                     (core-pvector-node3-b node)
                     acc
                     proc)])
              (core-pvector-node-fold-left-all
               (core-pvector-node3-c node)
               acc
               proc))))))

(define (core-pvector-large-finger-fold-left-all/known-length pv len acc proc)
  (core-ft-fold-items
   pv acc
   (lambda (acc item level)
     (if (fx= level 0)
         (proc acc item)
         (core-pvector-node-fold-left-all item acc proc)))
   0))

(define (core-pvector-large-finger->list-range/known-length pv len start end acc)
  (cond
   [(fx= start end) acc]
   [(and (fx= start 0) (fx= end len))
    (core-ft-fold-items/reverse
     pv acc
     (lambda (acc item level)
       (if (fx= level 0)
           (cons item acc)
           (core-pvector-node->list-all item acc)))
     0)]
   [else
    (core-ft-fold-items-range/reverse
     pv 0 start end acc
     (lambda (acc item item-start level)
       (if (fx= level 0)
           (cons item acc)
           (core-pvector-node->list-entry item item-start start end acc)))
     0)]))

(define (core-pvector-for-each-range/known-length pv len start end proc)
  (cond
   [(fx= start end) (void)]
   [(core-pvector-inline? pv)
    (let loop ([i start])
      (unless (fx= i end)
        (proc (core-pvector-inline-ref pv i))
        (loop (fx+ i 1))))]
   [(core-pvector-large-finger? pv)
    (core-pvector-large-finger-for-each-range/known-length pv len start end proc)]
   [else (void)]))

(define (core-pvector->list-range/known-length pv len start end acc)
  (cond
   [(fx= start end) acc]
   [(core-pvector-inline? pv)
    (let loop ([i (fx- end 1)] [acc acc])
      (if (fx< i start)
          acc
          (loop (fx- i 1)
                (cons (core-pvector-inline-ref pv i) acc))))]
   [(core-pvector-large-finger? pv)
    (core-pvector-large-finger->list-range/known-length pv len start end acc)]
   [else acc]))

(define (core-check-index who pv index)
  (unless (and (fixnum? index)
               (fx>= index 0))
    (if (exact-nonnegative-integer? index)
        (error who "index out of bounds")
        (raise-argument-error who "exact-nonnegative-integer?" index)))
  (let ([len (core-pvector-length/unchecked (core-check-pvector who pv))])
    (unless (and (fixnum? index)
                 (fx< index len))
      (error who "index out of bounds"))
    len))

(define (core-check-end-index who pv index)
  (unless (and (fixnum? index)
               (fx>= index 0))
    (if (exact-nonnegative-integer? index)
        (error who "index out of bounds")
        (raise-argument-error who "exact-nonnegative-integer?" index)))
  (let ([len (core-pvector-length/unchecked (core-check-pvector who pv))])
    (core-check-end-index/known-length who index len)
    len))

(define (core-check-end-index/known-length who index len)
  (unless (and (fixnum? index)
               (fx>= index 0)
               (fx<= index len))
    (error who "index out of bounds")))

(define/public-name (core-pvector-ref pvector-ref pv index)
  (let ([len (core-check-index 'pvector-ref pv index)])
    (core-pvector-ref-edge/unchecked pv len index)))

(define/public-name (core-pvector-view-left pvector-first pv)
  (cond
   [(core-pvector-inline? pv)
    (core-pvector-inline-e0 pv)]
   [(core-pvector-large-finger? pv)
    (core-pvector-large-finger-p0 pv)]
   [(not (core-pvector-empty-record? pv))
    (raise-argument-error 'pvector-first "pvector?" pv)]
   [else
    (error 'pvector-first "empty pvector")]))

(define/public-name (core-pvector-view-right pvector-last pv)
  (cond
   [(core-pvector-inline? pv)
    (core-pvector-inline-e0 pv)]
   [(core-pvector-large-finger? pv)
    (let ([suffix-len (core-pvector-large-finger-suffix-length pv)])
      (core-pvector-large-finger-suffix-ref pv (fx- suffix-len 1)))]
   [(not (core-pvector-empty-record? pv))
    (raise-argument-error 'pvector-last "pvector?" pv)]
   [else
    (error 'pvector-last "empty pvector")]))

(define (core-pvector-ref-edge/unchecked pv len index)
  (cond
   [(fx= index 0) (core-pvector-view-left pv)]
   [(fx= index (fx- len 1)) (core-pvector-view-right pv)]
   [else (core-pvector-ref/unchecked/known-length pv len index)]))

(define core-unsafe-pvector-length core-pvector-length/unchecked)
(define core-unsafe-pvector-ref core-pvector-ref/unchecked)
;; Each primitive is its own procedure so that its `object-name` is the
;; name it is bound to (the namespace test checks every primitive).
(define (core-unsafe-pvector-view-left pv) (core-pvector-view-left pv))
(define (core-unsafe-pvector-view-right pv) (core-pvector-view-right pv))
(define (core-unsafe-pvector-first pv) (core-pvector-view-left pv))
(define (core-unsafe-pvector-last pv) (core-pvector-view-right pv))

(define (core-pvector-node-arity node)
  (if (core-pvector-node2? node) 2 3))

(define (core-pvector-node-leaf-ref node index)
  (if (core-pvector-node2? node)
      (if (fx= index 0)
          (core-pvector-node2-a node)
          (core-pvector-node2-b node))
      (cond
       [(fx= index 0) (core-pvector-node3-a node)]
       [(fx= index 1) (core-pvector-node3-b node)]
       [else (core-pvector-node3-c node)])))

(define (core-pvector-make-node-cursor-frame node reverse?)
  (let ([arity (core-pvector-node-arity node)])
    (if reverse?
        (make-core-pvector-cursor-node-frame node #t (fx- arity 1) -1 -1)
        (make-core-pvector-cursor-node-frame node #f 0 arity 1))))

(define (core-pvector-push-digit-cursor-frame pv prefix? reverse? stack level)
  (let ([len (if prefix?
                 (core-pvector-large-finger-prefix-length pv)
                 (core-pvector-large-finger-suffix-length pv))])
    (cond
     [(fx= len 0) stack]
     [reverse?
      (cons (make-core-pvector-cursor-digit-frame pv prefix? (fx- len 1) -1 -1 level)
            stack)]
     [else
      (cons (make-core-pvector-cursor-digit-frame pv prefix? 0 len 1 level)
            stack)])))

(define (core-pvector-push-node-cursor-frame node reverse? stack)
  (if node
      (cons (core-pvector-make-node-cursor-frame node reverse?) stack)
      stack))

(define (core-pvector-push-node-children-cursor-frames node reverse? stack)
  (cond
   [(core-pvector-node2? node)
    (if reverse?
        (core-pvector-push-node-cursor-frame
         (core-pvector-node2-b node)
         reverse?
         (core-pvector-push-node-cursor-frame
          (core-pvector-node2-a node)
          reverse?
          stack))
        (core-pvector-push-node-cursor-frame
         (core-pvector-node2-a node)
         reverse?
         (core-pvector-push-node-cursor-frame
          (core-pvector-node2-b node)
          reverse?
          stack)))]
   [reverse?
    (core-pvector-push-node-cursor-frame
     (core-pvector-node3-c node)
     reverse?
     (core-pvector-push-node-cursor-frame
      (core-pvector-node3-b node)
      reverse?
      (core-pvector-push-node-cursor-frame
       (core-pvector-node3-a node)
       reverse?
       stack)))]
   [else
    (core-pvector-push-node-cursor-frame
     (core-pvector-node3-a node)
     reverse?
     (core-pvector-push-node-cursor-frame
      (core-pvector-node3-b node)
      reverse?
      (core-pvector-push-node-cursor-frame
       (core-pvector-node3-c node)
       reverse?
       stack)))]))

;; frames for a tree at `level`: the empty tree adds nothing, a Single
;; node adds a node frame, and a Deep adds its digits around its middle
(define (core-pvector-push-ft-cursor-frames ft reverse? stack level)
  (cond
   [(core-ft-empty? ft) stack]
   [(core-pvector-large-finger? ft)
    (core-pvector-push-large-finger-cursor-frames ft reverse? stack level)]
   [else
    (core-pvector-push-node-cursor-frame ft reverse? stack)]))

(define (core-pvector-push-large-finger-cursor-frames pv reverse? stack level)
  (let ([middle (core-pvector-large-finger-middle pv)])
    (if reverse?
        (core-pvector-push-digit-cursor-frame
         pv
         #f
         reverse?
         (core-pvector-push-ft-cursor-frames
          middle
          reverse?
          (core-pvector-push-digit-cursor-frame pv #t reverse? stack level)
          (fx+ level 1))
         level)
        (core-pvector-push-digit-cursor-frame
         pv
         #t
         reverse?
         (core-pvector-push-ft-cursor-frames
          middle
          reverse?
          (core-pvector-push-digit-cursor-frame pv #f reverse? stack level)
          (fx+ level 1))
         level))))

(define (core-pvector-cursor-pop! cursor rest)
  (core-pvector-cursor-stack-set! cursor rest)
  (core-pvector-cursor-advance! cursor))

(define (core-pvector-cursor-digit-next! cursor frame rest)
  (let ([index (core-pvector-cursor-digit-frame-index frame)])
    (if (fx= index (core-pvector-cursor-digit-frame-end frame))
        (core-pvector-cursor-pop! cursor rest)
        (let* ([next-index
                (fx+ index (core-pvector-cursor-digit-frame-step frame))]
               [item
                (if (core-pvector-cursor-digit-frame-prefix? frame)
                    (core-pvector-large-finger-prefix-ref
                     (core-pvector-cursor-digit-frame-pv frame)
                     index)
                    (core-pvector-large-finger-suffix-ref
                     (core-pvector-cursor-digit-frame-pv frame)
                     index))]
               [rest (if (fx= next-index (core-pvector-cursor-digit-frame-end frame))
                         rest
                         (begin
                           (core-pvector-cursor-digit-frame-index-set! frame next-index)
                           (cons frame rest)))])
          (if (fx= (core-pvector-cursor-digit-frame-level frame) 0)
              (begin
                (core-pvector-cursor-value-set! cursor item)
                (core-pvector-cursor-stack-set! cursor rest)
                cursor)
              ;; the item is a node: descend into it
              (begin
                (core-pvector-cursor-stack-set!
                 cursor
                 (core-pvector-push-node-cursor-frame
                  item
                  (fx< (core-pvector-cursor-digit-frame-step frame) 0)
                  rest))
                (core-pvector-cursor-advance! cursor)))))))

(define (core-pvector-cursor-node-leaf-next! cursor frame rest)
  (let ([index (core-pvector-cursor-node-frame-index frame)])
    (if (fx= index (core-pvector-cursor-node-frame-end frame))
        (core-pvector-cursor-pop! cursor rest)
        (let ([next-index
               (fx+ index (core-pvector-cursor-node-frame-step frame))])
          (core-pvector-cursor-value-set!
           cursor
           (core-pvector-node-leaf-ref
            (core-pvector-cursor-node-frame-node frame)
            index))
          (if (fx= next-index (core-pvector-cursor-node-frame-end frame))
              (core-pvector-cursor-stack-set! cursor rest)
              (core-pvector-cursor-node-frame-index-set! frame next-index))
          cursor))))

(define (core-pvector-cursor-node-next! cursor frame rest)
  (let ([node (core-pvector-cursor-node-frame-node frame)])
    (cond
     [(fx= (core-pvector-node-level node) 1)
      (core-pvector-cursor-node-leaf-next! cursor frame rest)]
     [else
      (core-pvector-cursor-stack-set!
       cursor
       (core-pvector-push-node-children-cursor-frames
        node
        (core-pvector-cursor-node-frame-reverse? frame)
        rest))
      (core-pvector-cursor-advance! cursor)])))

(define (core-pvector-cursor-advance! cursor)
  (let loop ()
    (let ([stack (core-pvector-cursor-stack cursor)])
      (cond
       [(null? stack) #f]
       [else
        (let ([frame (car stack)]
              [rest (cdr stack)])
          (cond
           [(core-pvector-cursor-digit-frame? frame)
            (core-pvector-cursor-digit-next! cursor frame rest)]
           [else
            (core-pvector-cursor-node-next! cursor frame rest)]))]))))

(define (core-pvector-cursor-start pv reverse?)
  (cond
   [(core-pvector-empty-record? pv) #f]
   [(core-pvector-inline? pv)
    (make-core-pvector-cursor (core-pvector-inline-e0 pv) '())]
   [(not (core-pvector-large-finger? pv))
    (error 'pvector-cursor-start "expected a pvector")]
   [else
    (core-pvector-cursor-advance!
     (make-core-pvector-cursor
      #f
      (core-pvector-push-large-finger-cursor-frames pv reverse? '() 0)))]))

(define (core-check-pvector-cursor who cursor)
  (unless (core-pvector-cursor? cursor)
    (raise-argument-error who "pvector-cursor?" cursor)))

(define (core-pvector-cursor-value cursor)
  (core-check-pvector-cursor 'pvector-cursor-value cursor)
  (core-pvector-cursor-value/unchecked cursor))

(define (core-pvector-cursor-next cursor)
  (core-check-pvector-cursor 'pvector-cursor-next cursor)
  (core-pvector-cursor-advance! cursor))

(define (core-pvector-cursor-value+next cursor)
  (core-check-pvector-cursor 'pvector-cursor-value+next cursor)
  (let ([value (core-pvector-cursor-value/unchecked cursor)])
    (values value
            (core-pvector-cursor-advance! cursor))))

(define/public-name (core-pvector->vector pvector->vector pv)
  (let ([len (core-pvector-length/unchecked
              (core-check-pvector 'pvector->vector pv))])
    (cond
     [(fx= len 0)
      (make-vector 0)]
     [(fx= len 1)
      (vector (core-pvector-view-left pv))]
     [(fx= len 2)
      (vector
       (core-pvector-large-finger-ref/known-length pv len 0)
       (core-pvector-large-finger-ref/known-length pv len 1))]
     [(fx= len 3)
      (vector
       (core-pvector-large-finger-ref/known-length pv len 0)
       (core-pvector-large-finger-ref/known-length pv len 1)
       (core-pvector-large-finger-ref/known-length pv len 2))]
     [(fx= len 4)
      (vector
       (core-pvector-large-finger-ref/known-length pv len 0)
       (core-pvector-large-finger-ref/known-length pv len 1)
       (core-pvector-large-finger-ref/known-length pv len 2)
       (core-pvector-large-finger-ref/known-length pv len 3))]
     [else
      (let ([vec (make-vector len)])
        (core-pvector-fill-range!/known-length vec 0 pv len 0 len)
        vec)])))

(define/public-name (core-pvector-set pvector-set pv index value)
  (let ([len (core-check-index 'pvector-set pv index)])
    (cond
     [(fx= len 1)
      (let ([current (core-pvector-view-left pv)])
        (if (eq? current value)
            pv
            (core-make-single-pvector value)))]
     [(fx= len 2)
      (let ([left (core-pvector-view-left pv)]
            [right (core-pvector-view-right pv)])
        (if (fx= index 0)
            (if (eq? left value)
                pv
                (core-make-deep2-pvector value right))
            (if (eq? right value)
                pv
                (core-make-deep2-pvector left value))))]
     [(core-pvector-large-finger? pv)
      (core-pvector-large-finger-set/known-length pv len index value)]
     [(eq? (core-pvector-ref-edge/unchecked pv len index) value)
      pv]
     [(core-pvector-inline? pv)
      (core-make-single-pvector value)]
     [else
      (let ([vec (core-pvector->vector pv)])
        (#3%vector-set! vec index value)
        (core-vector->pvector/no-copy vec))])))

(define/public-name (core-pvector-cons-left pvector-cons-left pv value)
  (cond
   [(core-pvector-empty-record? pv)
    (core-make-single-pvector value)]
   [(core-pvector-inline? pv)
    (core-make-deep2-pvector value (core-pvector-inline-e0 pv))]
   [(not (core-pvector-large-finger? pv))
    (raise-argument-error 'pvector-cons-left "pvector?" pv)]
   [else
    (core-pvector-check-growth 'pvector-cons-left (core-pvector-large-finger-length pv))
    (core-pvector-large-finger-cons-left pv value)]))

(define (core-pvector-check-growth who len)
  (when (fx>= len core-pvector-max-length)
    (raise-arguments-error who
                           "result length exceeds the maximum pvector length"
                           "maximum" core-pvector-max-length)))

(define (core-pvector-cons-left/known-length pv len value)
  (core-pvector-check-growth 'pvector-cons-left len)
  (cond
   [(fx= len 0)
    (core-make-single-pvector value)]
   [(core-pvector-inline? pv)
    (core-make-deep2-pvector value (core-pvector-inline-e0 pv))]
   [else
    (core-pvector-large-finger-cons-left/known-length pv len value)]))

(define/public-name (core-pvector-cons-right pvector-cons-right pv value)
  (cond
   [(core-pvector-empty-record? pv)
    (core-make-single-pvector value)]
   [(core-pvector-inline? pv)
    (core-make-deep2-pvector (core-pvector-inline-e0 pv) value)]
   [(not (core-pvector-large-finger? pv))
    (raise-argument-error 'pvector-cons-right "pvector?" pv)]
   [else
    (core-pvector-check-growth 'pvector-cons-right (core-pvector-large-finger-length pv))
    (core-pvector-large-finger-cons-right pv value)]))

(define (core-pvector-cons-right/known-length pv len value)
  (core-pvector-check-growth 'pvector-cons-right len)
  (cond
   [(fx= len 0)
    (core-make-single-pvector value)]
   [(core-pvector-inline? pv)
    (core-make-deep2-pvector (core-pvector-inline-e0 pv) value)]
   [else
    (core-pvector-large-finger-cons-right/known-length pv len value)]))

(define/public-name (core-pvector-pop-left pvector-pop-left pv)
  (let ([len (core-check-index 'pvector-pop-left pv 0)])
    (core-ft-view-left pv 0)))

(define/public-name (core-pvector-pop-right pvector-pop-right pv)
  (let ([len (core-pvector-length/unchecked
              (core-check-pvector 'pvector-pop-right pv))])
    (when (fx= len 0)
      (error 'pvector-pop-right "empty pvector"))
    (let-values ([(rest value) (core-ft-view-right pv 0)])
      (values value rest))))

(define (core-pvector-append/known-length left left-len right right-len)
  ;; the packed node word caps the measure (see core-pvector-max-length);
  ;; appending can overshoot the cap by more than one, so it checks the
  ;; sum itself rather than going through core-pvector-check-growth
  (when (fx> (fx+ left-len right-len) core-pvector-max-length)
    (raise-arguments-error 'pvector-append
                           "result length exceeds the maximum pvector length"
                           "result length" (fx+ left-len right-len)
                           "maximum" core-pvector-max-length))
  (cond
   [(fx= left-len 0) right]
   [(fx= right-len 0) left]
   [else (core-ft-append left right 0)]))

(define/public-name (core-pvector-append pvector-append left right)
  (let ([left-len (core-pvector-length/unchecked
                   (core-check-pvector 'pvector-append left))]
        [right-len (core-pvector-length/unchecked
                    (core-check-pvector 'pvector-append right))])
    (core-pvector-append/known-length left left-len right right-len)))

;; the elements before index `pos` (0 < pos < len)
(define (core-pvector-take/unchecked pv pos)
  (let-values ([(left item sub right) (core-ft-split pv pos 0)])
    left))

;; the elements from index `pos` on (0 < pos < len)
(define (core-pvector-drop/unchecked pv pos)
  (let-values ([(left item sub right) (core-ft-split pv pos 0)])
    (core-ft-cons-left right item 0)))

(define (core-pvector-copy/unchecked pv len start end)
  (cond
   [(fx= start end) empty-core-pvector]
   [(and (fx= start 0) (fx= end len)) pv]
   [(fx= start 0) (core-pvector-take/unchecked pv end)]
   [(fx= end len) (core-pvector-drop/unchecked pv start)]
   [else
    (core-pvector-take/unchecked (core-pvector-drop/unchecked pv start)
                                 (fx- end start))]))

(define (core-pvector-copy pv start end)
  (let ([len (core-pvector-length/unchecked
              (core-check-pvector 'pvector-copy pv))])
    (core-check-end-index/known-length 'pvector-copy start len)
    (core-check-end-index/known-length 'pvector-copy end len)
    (when (fx> start end)
      (error 'pvector-copy "starting index is greater than ending index"))
    (core-pvector-copy/unchecked pv len start end)))

(define/public-name (core-pvector-take pvector-take pv pos)
  (let ([len (core-check-end-index 'pvector-take pv pos)])
    (cond
     [(fx= pos 0) empty-core-pvector]
     [(fx= pos len) pv]
     [else (core-pvector-take/unchecked pv pos)])))

(define/public-name (core-pvector-drop pvector-drop pv pos)
  (let ([len (core-check-end-index 'pvector-drop pv pos)])
    (cond
     [(fx= pos 0) pv]
     [(fx= pos len) empty-core-pvector]
     [else (core-pvector-drop/unchecked pv pos)])))

(define/public-name (core-pvector-take-right pvector-take-right pv pos)
  (let ([len (core-check-end-index 'pvector-take-right pv pos)])
    (cond
     [(fx= pos 0) empty-core-pvector]
     [(fx= pos len) pv]
     [else (core-pvector-drop/unchecked pv (fx- len pos))])))

(define/public-name (core-pvector-drop-right pvector-drop-right pv pos)
  (let ([len (core-check-end-index 'pvector-drop-right pv pos)])
    (cond
     [(fx= pos 0) pv]
     [(fx= pos len) empty-core-pvector]
     [else (core-pvector-take/unchecked pv (fx- len pos))])))

(define/public-name (core-pvector-split-at pvector-split-at pv pos)
  (let ([len (core-check-end-index 'pvector-split-at pv pos)])
    (cond
     [(fx= pos 0) (values empty-core-pvector pv)]
     [(fx= pos len) (values pv empty-core-pvector)]
     [else
      (let-values ([(left item sub right) (core-ft-split pv pos 0)])
        (values left (core-ft-cons-left right item 0)))])))

;; the last `pos` elements, then the elements before them
(define (core-pvector-split-at-right pv pos)
  (let ([len (core-check-end-index 'pvector-split-at-right pv pos)])
    (cond
     [(fx= pos 0) (values empty-core-pvector pv)]
     [(fx= pos len) (values pv empty-core-pvector)]
     [else
      (let-values ([(left item sub right) (core-ft-split pv (fx- len pos) 0)])
        (values (core-ft-cons-left right item 0) left))])))

(define/public-name (core-pvector-split pvector-split pv index)
  (let ([len (core-check-index 'pvector-split pv index)])
    (let-values ([(left item sub right) (core-ft-split pv index 0)])
      (values left item right))))

(define/public-name (core-pvector-insert pvector-insert pv index value)
  (let ([len (core-check-end-index 'pvector-insert pv index)])
    (core-pvector-check-growth 'pvector-insert len)
    (cond
     [(fx= index 0) (core-pvector-cons-left/known-length pv len value)]
     [(fx= index len) (core-pvector-cons-right/known-length pv len value)]
     [else
      ;; strictly inside a Deep: a digit with room takes the element
      ;; in place; otherwise split and rejoin
      (let* ([plen (core-pvector-large-finger-prefix-length pv)]
             [slen (core-pvector-large-finger-suffix-length pv)]
             [suffix-start (fx- len slen)])
        (cond
         [(and (fx<= index plen) (fx< plen core-pvector-digit-max))
          (core-pvector-large-finger-with-prefix-vector
           pv (fx+ len 1)
           (core-vector-insert/immutable (core-pvector-large-finger-prefix pv) plen index value)
           (core-pvector-large-finger-middle pv))]
         [(and (fx>= index suffix-start) (fx< slen core-pvector-digit-max))
          (core-pvector-large-finger-with-suffix-vector
           pv (fx+ len 1)
           (core-pvector-large-finger-middle pv)
           (core-vector-insert/immutable (core-pvector-large-finger-suffix pv) slen
                                         (fx- index suffix-start) value))]
         [else
          (let-values ([(left item sub right) (core-ft-split pv index 0)])
            (core-ft-append (core-ft-cons-right left value 0)
                            (core-ft-cons-left right item 0)
                            0))]))])))

(define/public-name (core-pvector-delete pvector-delete pv index)
  (let ([len (core-check-index 'pvector-delete pv index)])
    (cond
     [(core-pvector-inline? pv)
      (values empty-core-pvector (core-pvector-inline-e0 pv))]
     [else
      ;; an element in a digit of two or more leaves the digit in place;
      ;; otherwise split around it and rejoin
      (let* ([plen (core-pvector-large-finger-prefix-length pv)]
             [slen (core-pvector-large-finger-suffix-length pv)]
             [suffix-start (fx- len slen)])
        (cond
         [(and (fx< index plen) (fx> plen 1))
          (values (core-pvector-large-finger-with-prefix-vector
                   pv (fx- len 1)
                   (core-vector-remove/immutable (core-pvector-large-finger-prefix pv) plen index)
                   (core-pvector-large-finger-middle pv))
                  (core-pvector-large-finger-prefix-ref pv index))]
         [(and (fx>= index suffix-start) (fx> slen 1))
          (values (core-pvector-large-finger-with-suffix-vector
                   pv (fx- len 1)
                   (core-pvector-large-finger-middle pv)
                   (core-vector-remove/immutable (core-pvector-large-finger-suffix pv) slen
                                                 (fx- index suffix-start)))
                  (core-pvector-large-finger-suffix-ref pv (fx- index suffix-start)))]
         [else
          (let-values ([(left item sub right) (core-ft-split pv index 0)])
            (values (core-ft-append left right 0) item))]))])))

;; Shape-preserving map: rebuild the node tree directly, copying each
;; node's packed measure/level word verbatim (a map changes no measures),
;; so no intermediate vector and no re-chunking is involved.  The
;; explicit let* sequencing keeps the procedure's call order
;; left-to-right, which is observable and guaranteed.
(define (core-pvector-node-map-all node proc)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (if (core-pvector-node2? node)
            (let* ([a (proc (core-pvector-node2-a node))]
                   [b (proc (core-pvector-node2-b node))])
              (%make-core-pvector-node2-packed
               (core-pvector-node2-packed node) a b))
            (let* ([a (proc (core-pvector-node3-a node))]
                   [b (proc (core-pvector-node3-b node))]
                   [c (proc (core-pvector-node3-c node))])
              (%make-core-pvector-node3-packed
               (core-pvector-node3-packed node) a b c)))
        (if (core-pvector-node2? node)
            (let* ([a (core-pvector-node-map-all (core-pvector-node2-a node) proc)]
                   [b (core-pvector-node-map-all (core-pvector-node2-b node) proc)])
              (%make-core-pvector-node2-packed
               (core-pvector-node2-packed node) a b))
            (let* ([a (core-pvector-node-map-all (core-pvector-node3-a node) proc)]
                   [b (core-pvector-node-map-all (core-pvector-node3-b node) proc)]
                   [c (core-pvector-node-map-all (core-pvector-node3-c node) proc)])
              (%make-core-pvector-node3-packed
               (core-pvector-node3-packed node) a b c))))))

(define (core-pvector-large-finger-map-all pv proc)
  (core-ft-map-all pv proc 0))

;; Mirror reversal: every node carries its own measure, so a node
;; reverses by reallocating with the same packed word and the children
;; in the opposite order, and the tree reverses by swapping the
;; (internally reversed) prefix and suffix digit groups around the
;; mirrored middle.  No intermediate vector is involved.
(define (core-pvector-node-reverse-all node)
  (let ([level (core-pvector-node-level node)])
    (if (fx= level 1)
        (if (core-pvector-node2? node)
            (%make-core-pvector-node2-packed
             (core-pvector-node2-packed node)
             (core-pvector-node2-b node)
             (core-pvector-node2-a node))
            (%make-core-pvector-node3-packed
             (core-pvector-node3-packed node)
             (core-pvector-node3-c node)
             (core-pvector-node3-b node)
             (core-pvector-node3-a node)))
        (if (core-pvector-node2? node)
            (%make-core-pvector-node2-packed
             (core-pvector-node2-packed node)
             (core-pvector-node-reverse-all (core-pvector-node2-b node))
             (core-pvector-node-reverse-all (core-pvector-node2-a node)))
            (%make-core-pvector-node3-packed
             (core-pvector-node3-packed node)
             (core-pvector-node-reverse-all (core-pvector-node3-c node))
             (core-pvector-node-reverse-all (core-pvector-node3-b node))
             (core-pvector-node-reverse-all (core-pvector-node3-a node)))))))

(define (core-pvector-reverse pv)
  (let ([pv (core-check-pvector 'pvector-reverse pv)])
    (cond
     [(core-pvector-empty-record? pv) pv]
     [(core-pvector-inline? pv) pv]
     [else (core-ft-reverse pv 0)])))

(define (core-pvector-map pv proc)
  (unless (procedure? proc)
    (raise-argument-error 'pvector-map "procedure?" proc))
  (unless (procedure-arity-includes? proc 1)
    (error 'pvector-map "procedure does not accept one argument"))
  (let ([len (core-pvector-length/unchecked
              (core-check-pvector 'pvector-map pv))]
        [proc (extract-host-procedure proc 1)])
    (cond
     [(fx= len 0) empty-core-pvector]
     [(eq? proc values) pv]
     [(eq? proc void) (core-make-pvector len (void))]
     [(fx= len 1)
      (core-make-single-pvector
       (proc (core-pvector-view-left pv)))]
     [(fx= len 2)
      (core-make-deep2-pvector
       (proc (core-pvector-large-finger-ref/known-length pv len 0))
       (proc (core-pvector-large-finger-ref/known-length pv len 1)))]
     [(fx= len 3)
      (core-make-deep3-pvector
       (proc (core-pvector-large-finger-ref/known-length pv len 0))
       (proc (core-pvector-large-finger-ref/known-length pv len 1))
       (proc (core-pvector-large-finger-ref/known-length pv len 2)))]
     [(fx= len 4)
      (core-make-deep4-pvector
       (proc (core-pvector-large-finger-ref/known-length pv len 0))
       (proc (core-pvector-large-finger-ref/known-length pv len 1))
       (proc (core-pvector-large-finger-ref/known-length pv len 2))
       (proc (core-pvector-large-finger-ref/known-length pv len 3)))]
     [else
      (core-pvector-large-finger-map-all pv proc)])))

(define (core-unsafe-pvector-for-each pv proc)
  (let ([len (core-pvector-length/unchecked pv)])
    (unless (or (eq? proc values) (eq? proc void))
      (let ([proc (extract-host-procedure proc 1)])
      (cond
       [(fx= len 0) (void)]
       [(fx= len 1)
        (proc (core-pvector-view-left pv))]
       [(fx= len 2)
        (proc (core-pvector-large-finger-ref/known-length pv len 0))
        (proc (core-pvector-large-finger-ref/known-length pv len 1))]
       [(fx= len 3)
        (proc (core-pvector-large-finger-ref/known-length pv len 0))
        (proc (core-pvector-large-finger-ref/known-length pv len 1))
        (proc (core-pvector-large-finger-ref/known-length pv len 2))]
       [(fx= len 4)
        (proc (core-pvector-large-finger-ref/known-length pv len 0))
        (proc (core-pvector-large-finger-ref/known-length pv len 1))
        (proc (core-pvector-large-finger-ref/known-length pv len 2))
        (proc (core-pvector-large-finger-ref/known-length pv len 3))]
       [else
        (core-pvector-for-each-range/known-length pv len 0 len proc)]))))
  (void))

(define/public-name (core-pvector-for-each pvector-for-each pv proc)
  (unless (procedure? proc)
    (raise-argument-error 'pvector-for-each "procedure?" proc))
  (unless (procedure-arity-includes? proc 1)
    (error 'pvector-for-each "procedure does not accept one argument"))
  (core-unsafe-pvector-for-each
   (core-check-pvector 'pvector-for-each pv)
   proc))

(define (core-unsafe-pvector-fold-left pv init proc)
  (let ([len (core-pvector-length/unchecked pv)]
        [proc (extract-host-procedure proc 2)])
    (cond
     [(fx= len 0) init]
     [(fx= len 1)
      (proc init (core-pvector-view-left pv))]
     [(fx= len 2)
      (let ([acc
             (proc init
                   (core-pvector-large-finger-ref/known-length pv len 0))])
        (proc acc
              (core-pvector-large-finger-ref/known-length pv len 1)))]
     [(fx= len 3)
      (let* ([acc
              (proc init
                    (core-pvector-large-finger-ref/known-length pv len 0))]
             [acc
              (proc acc
                    (core-pvector-large-finger-ref/known-length pv len 1))])
        (proc acc
              (core-pvector-large-finger-ref/known-length pv len 2)))]
     [(fx= len 4)
      (let* ([acc
              (proc init
                    (core-pvector-large-finger-ref/known-length pv len 0))]
             [acc
              (proc acc
                    (core-pvector-large-finger-ref/known-length pv len 1))]
             [acc
              (proc acc
                    (core-pvector-large-finger-ref/known-length pv len 2))])
        (proc acc
              (core-pvector-large-finger-ref/known-length pv len 3)))]
     [(core-pvector-large-finger? pv)
      (core-pvector-large-finger-fold-left-all/known-length
       pv len init proc)]
     [else init])))

(define (core-pvector-fold-left pv init proc)
  (unless (procedure? proc)
    (raise-argument-error 'pvector-fold-left "procedure?" proc))
  (unless (procedure-arity-includes? proc 2)
    (error 'pvector-fold-left "procedure does not accept two arguments"))
  (core-unsafe-pvector-fold-left
   (core-check-pvector 'pvector-fold-left pv)
   init
   proc))

(define/public-name (core-pvector->list pvector->list pv)
  (let ([len (core-pvector-length/unchecked
              (core-check-pvector 'pvector->list pv))])
    (cond
     [(fx= len 0) '()]
     [(fx= len 1) (list (core-pvector-view-left pv))]
     [(fx= len 2)
      (list
       (core-pvector-large-finger-ref/known-length pv len 0)
       (core-pvector-large-finger-ref/known-length pv len 1))]
     [(fx= len 3)
      (list
       (core-pvector-large-finger-ref/known-length pv len 0)
       (core-pvector-large-finger-ref/known-length pv len 1)
       (core-pvector-large-finger-ref/known-length pv len 2))]
     [(fx= len 4)
      (list
       (core-pvector-large-finger-ref/known-length pv len 0)
       (core-pvector-large-finger-ref/known-length pv len 1)
       (core-pvector-large-finger-ref/known-length pv len 2)
       (core-pvector-large-finger-ref/known-length pv len 3))]
     [else
      (core-pvector->list-range/known-length pv len 0 len '())])))

(define (core-pvector-record-equal? left right recur)
  (and (core-pvector? right)
       (let ([len (core-pvector-length left)])
         (and (fx= len (core-pvector-length right))
              (let loop ([i 0])
                (or (fx= i len)
                    (let ([a (core-pvector-ref/unchecked/known-length left len i)]
                          [b (core-pvector-ref/unchecked/known-length right len i)])
                      (and (or (eq? a b)
                               (recur a b))
                           (loop (fx+ i 1))))))))))

(define core-pvector-record-hash-edge-count 16)
(define core-pvector-record-hash-total-count 48)

(define (core-pvector-record-hash-range pv len start count recur hc)
  (let loop ([remaining count] [pos start] [hc hc])
    (if (fx= remaining 0)
        hc
        (loop (fx- remaining 1)
              (fx+ pos 1)
              (hash-code-combine
               hc
               (recur (core-pvector-ref/unchecked/known-length pv len pos)))))))

(define (core-pvector-record-hash pv recur seed)
  (let* ([len (core-pvector-length pv)]
         [hc0 (hash-code-combine seed len)])
    (if (fx>= len core-pvector-record-hash-total-count)
        (let* ([hc1 (core-pvector-record-hash-range
                     pv len 0 core-pvector-record-hash-edge-count recur hc0)]
               [middle-len (fx- len (fx* 2 core-pvector-record-hash-edge-count))]
               [hc2
                (let loop ([i 0] [hc hc1])
                  (if (fx= i core-pvector-record-hash-edge-count)
                      hc
                      (let ([pos (fx+ core-pvector-record-hash-edge-count
                                      (fxquotient
                                       (fx* i middle-len)
                                       core-pvector-record-hash-edge-count))])
                        (loop (fx+ i 1)
                              (hash-code-combine
                               hc
                               (recur
                                (core-pvector-ref/unchecked/known-length
                                 pv len pos)))))))])
          (core-pvector-record-hash-range
           pv
           len
           (fx- len core-pvector-record-hash-edge-count)
           core-pvector-record-hash-edge-count
           recur
           hc2))
        (core-pvector-record-hash-range pv len 0 len recur hc0))))

(define (core-pvector-record-hash-code pv recur)
  (core-pvector-record-hash pv recur 16381))

(define (core-pvector-record-secondary-hash-code pv recur)
  (core-pvector-record-hash pv recur 32749))

(define core-pvector-record-equal+hash
  (list core-pvector-record-equal?
        core-pvector-record-hash-code
        core-pvector-record-secondary-hash-code))

(define core-pvector-node2-rtd (record-type-descriptor core-pvector-node2))

;; Call `p` with the elements of `pv` as its last arguments.  A hand-coded
;; entry writes the elements straight into the argument registers and frame
;; slots, so no intermediate list is built.  It needs the 2-child node
;; descriptor to walk the middle tree, since it cannot name the record type
;; itself, and it recognizes a nested Deep middle by the record type of
;; `pv`.
(define pvector-apply*
  (if (#%$apply-entries-available?)
      (lambda (who p args m pv)
        (unless (procedure? p) (raise-argument-error who "procedure?" p))
        (cond
         [(core-pvector-large-finger? pv)
          (let* ([n (fx+ m (core-pvector-large-finger-length pv))]
                 [p (extract-host-procedure p n)])
            (#%$apply-pvector p n args pv core-pvector-node2-rtd))]
         [(core-pvector-empty-record? pv)
          (let ([p (extract-host-procedure p m)])
            (if (null? args) (p) (#%$apply p m args)))]
         [(core-pvector-inline? pv)
          (let* ([k (core-pvector-inline-length pv)]
                 [n (fx+ m k)]
                 [p (extract-host-procedure p n)])
            (if (and (fx= k 1) (null? args))
                (p (core-pvector-inline-e0 pv))
                (#%$apply p n (append args (core-pvector->list pv)))))]
         [else (raise-argument-error who "pvector?" pv)]))
      ;; no hand-coded entry on this target
      (lambda (who p args m pv)
        (unless (procedure? p) (raise-argument-error who "procedure?" p))
        (if (core-pvector? pv)
            (let* ([l (core-pvector->list pv)]
                   [n (fx+ m (length l))]
                   [p (extract-host-procedure p n)])
              (#%$apply p n (append args l)))
            (raise-argument-error who "pvector?" pv)))))


(define core-pvector-apply
  (case-lambda
   [(p pv) (pvector-apply* 'pvector-apply p '() 0 pv)]
   [(p a pv) (pvector-apply* 'pvector-apply p (list a) 1 pv)]
   [(p a b pv) (pvector-apply* 'pvector-apply p (list a b) 2 pv)]
   [(p a b c pv) (pvector-apply* 'pvector-apply p (list a b c) 3 pv)]
   [(p a b c d pv) (pvector-apply* 'pvector-apply p (list a b c d) 4 pv)]
   [(p a b c d e . rest)
    (let loop ([l (list* a b c d e rest)] [m 0] [acc '()])
      (if (null? (cdr l))
          (pvector-apply* 'pvector-apply p (reverse acc) m (car l))
          (loop (cdr l) (fx+ m 1) (cons (car l) acc))))]))

(define core-procedure->pvector-rest
  (if (#%$apply-entries-available?)
      (lambda (proc)
        ;; the wrapper calls the wrapped procedure with one argument,
        ;; so an applicable struct is extracted with that arity
        (#%$make-pvector-rest-procedure (extract-host-procedure proc 1) -1))
      (lambda (proc) #f)))

;; Fast pre-filter for place messages: #t when every element is a value
;; that a place channel can always pass directly -- a number, character,
;; boolean, symbol, keyword, void, null, or an immutable string or byte
;; string.  #f only means the caller must decide with its own, complete
;; rules: elements such as pairs or nested pvectors land there even
;; though they may turn out to be allowed.
(define (core-pvector-place-atomics? pv)
  ;; the tree-recursive walk costs far less per element than a cursor,
  ;; and a one-shot continuation makes it exit at the first miss
  (#%call/1cc
   (lambda (return)
     (core-unsafe-pvector-for-each
      pv
      (lambda (v)
        (unless (or (number? v)
                    (symbol? v)
                    (char? v)
                    (boolean? v)
                    (null? v)
                    (void? v)
                    (keyword? v)
                    (and (string? v) (immutable-string? v))
                    (and (bytevector? v) (immutable-bytevector? v)))
          (return #f))))
     #t)))

;; The `pvector` constructor: hand-coded code collects the arguments into a
;; fresh vector and forwards it here, so the constructor is native for every
;; argument count, including through `apply` and `call-with-values`.
(define core-pvector-args #%$pvector-args)
(define (install-pvector-args-finisher!)
  ;; only reads the elements; the fresh vector is dropped afterwards
  (#%$set-pvector-finisher! core-vector->pvector/no-copy))

(define (set-core-pvector-record-properties!)
  (define (install! rtd)
    (struct-property-set! prop:equal+hash rtd core-pvector-record-equal+hash))
  (install! rtd:core-pvector-empty-record)
  (install! rtd:core-pvector-inline)
  (install! rtd:core-pvector-large-finger))

(define (core-pvector-install-struct-property! prop value)
  (define (install! rtd)
    (unless (struct-property-ref prop rtd #f)
      (struct-property-set! prop rtd value)))
  (install! rtd:core-pvector-empty-record)
  (install! rtd:core-pvector-inline)
  (install! rtd:core-pvector-large-finger)
  (void))

(define (core-pvector-literal-state-ref state index)
  (#3%vector-ref state index))

(define (core-pvector-literal-state-set! state index value)
  (#3%vector-set! state index value))

(define (core-pvector-literal-value-map state)
  (core-pvector-literal-state-ref state 0))

(define (core-pvector-literal-node-map state)
  (core-pvector-literal-state-ref state 1))

(define (core-pvector-literal-node-tree-map state)
  (core-pvector-literal-state-ref state 2))

(define (core-pvector-literal-next-id! state)
  (let ([id (core-pvector-literal-state-ref state 3)])
    (core-pvector-literal-state-set! state 3 (fx+ id 1))
    id))

(define (core-pvector-literal-add-def! state id val)
  (core-pvector-literal-state-set!
   state
   4
   (cons (list id val)
         (core-pvector-literal-state-ref state 4))))

(define (core-pvector-literal-emit-def! state val)
  (let ([id (core-pvector-literal-next-id! state)])
    (core-pvector-literal-add-def! state id val)
    id))

(define (core-pvector-literal-emit-digit/val! state len a b c d)
  (core-pvector-literal-emit-def!
   state
   (cond
    [(fx= len 1) (list 'Digit/val len a)]
    [(fx= len 2) (list 'Digit/val len a b)]
    [(fx= len 3) (list 'Digit/val len a b c)]
    [else (list 'Digit/val len a b c d)])))

(define (core-pvector-literal-emit-edge-digit/val! state pv prefix?)
  (let ([len (core-pvector-large-finger-edge-length pv prefix?)])
    (core-pvector-literal-emit-digit/val!
     state
     len
     (if (fx< 0 len) (core-pvector-large-finger-edge-ref pv prefix? 0) #f)
     (if (fx< 1 len) (core-pvector-large-finger-edge-ref pv prefix? 1) #f)
     (if (fx< 2 len) (core-pvector-large-finger-edge-ref pv prefix? 2) #f)
     (if (fx< 3 len) (core-pvector-large-finger-edge-ref pv prefix? 3) #f))))

;; a digit of nodes: (Digit measure node-id ...)
(define (core-pvector-literal-emit-node-digit! state pv prefix?)
  (let* ([n (core-pvector-large-finger-edge-length pv prefix?)]
         [ids (let loop ([i 0])
                (if (fx= i n)
                    '()
                    (let ([id (core-pvector-literal-emit-node!
                               state
                               (core-pvector-large-finger-edge-ref pv prefix? i))])
                      (cons id (loop (fx+ i 1))))))])
    (core-pvector-literal-emit-def!
     state
     (cons 'Digit (cons (core-ft-digit-measure pv prefix? 1) ids)))))

(define (core-pvector-literal-emit-node/uncached! state node)
  (let ([measure (core-pvector-node-measure node)])
    (cond
     [(fx= (core-pvector-node-level node) 1)
      (if (core-pvector-node2? node)
          (core-pvector-literal-emit-def!
           state
           (list 'Node/val
                 measure
                 (core-pvector-node2-a node)
                 (core-pvector-node2-b node)))
          (core-pvector-literal-emit-def!
           state
           (list 'Node/val
                 measure
                 (core-pvector-node3-a node)
                 (core-pvector-node3-b node)
                 (core-pvector-node3-c node))))]
     [(core-pvector-node2? node)
      (let ([a-id (core-pvector-literal-emit-node!
                   state
                   (core-pvector-node2-a node))]
            [b-id (core-pvector-literal-emit-node!
                   state
                   (core-pvector-node2-b node))])
        (core-pvector-literal-emit-def!
         state
         (list 'Node measure a-id b-id)))]
     [else
      (let ([a-id (core-pvector-literal-emit-node!
                   state
                   (core-pvector-node3-a node))]
            [b-id (core-pvector-literal-emit-node!
                   state
                   (core-pvector-node3-b node))]
            [c-id (core-pvector-literal-emit-node!
                   state
                   (core-pvector-node3-c node))])
        (core-pvector-literal-emit-def!
         state
         (list 'Node measure a-id b-id c-id)))])))

(define (core-pvector-literal-emit-node! state node)
  (let* ([node-map (core-pvector-literal-node-map state)]
         [cached (hash-ref node-map node #f)])
    (if cached
        cached
        (let ([id (core-pvector-literal-emit-node/uncached! state node)])
          (hash-set! node-map node id)
          id))))

;; the middle of a Deep: Empty, (Single node-id), or a nested
;; (Deep measure left-digit-id right-digit-id inner-id); an inner tree
;; shared among pvectors (as after appending) is emitted once
(define (core-pvector-literal-emit-inner! state ft)
  (cond
   [(not ft) 'Empty]
   [else
    (let* ([tree-map (core-pvector-literal-node-tree-map state)]
           [cached (hash-ref tree-map ft #f)])
      (or cached
          (let ([id
                 (if (core-pvector-large-finger? ft)
                     (let* ([left-id (core-pvector-literal-emit-node-digit! state ft #t)]
                            [right-id (core-pvector-literal-emit-node-digit! state ft #f)]
                            [inner-id (core-pvector-literal-emit-inner!
                                       state
                                       (core-pvector-large-finger-middle ft))])
                       (core-pvector-literal-emit-def!
                        state
                        (list 'Deep
                              (core-pvector-large-finger-length ft)
                              left-id
                              right-id
                              inner-id)))
                     (let ([node-id (core-pvector-literal-emit-node! state ft)])
                       (core-pvector-literal-emit-def!
                        state
                        (list 'Single node-id))))])
            (hash-set! tree-map ft id)
            id)))]))

(define (core-pvector-literal-emit! pv state)
  (let ([pv (core-check-pvector 'pvector->literal-datum pv)])
    (cond
     [(core-pvector-empty-record? pv) 'Empty]
     [else
      (let* ([value-map (core-pvector-literal-value-map state)]
             [cached (hash-ref value-map pv #f)])
        (if cached
            cached
            (let ([id
                   (cond
                    [(core-pvector-inline? pv)
                     (core-pvector-literal-emit-def!
                      state
                      (list 'Single/val (core-pvector-inline-e0 pv)))]
                    [else
                     (let* ([left-id
                             (core-pvector-literal-emit-edge-digit/val!
                              state
                              pv
                              #t)]
                            [right-id
                             (core-pvector-literal-emit-edge-digit/val!
                              state
                              pv
                              #f)]
                            [inner-id
                             (core-pvector-literal-emit-inner!
                              state
                              (core-pvector-large-finger-middle pv))])
                       (core-pvector-literal-emit-def!
                        state
                        (list 'Deep/val
                              (core-pvector-large-finger-length pv)
                              left-id
                              right-id
                              inner-id)))])])
              (hash-set! value-map pv id)
              id)))])))

(define (core-pvector-literal-error msg . args)
  (error 'pvector-literal->pvector (apply format msg args)))

(define (core-pvector-literal-proper-list? v)
  (let loop ([v v])
    (cond
     [(null? v) #t]
     [(pair? v) (loop (cdr v))]
     [else #f])))

(define (core-pvector-literal-node? v)
  (or (core-pvector-node2? v)
      (core-pvector-node3? v)))

;; a large-finger record whose digits hold nodes is an inner tree, which
;; is valid only as a middle; one whose digits hold elements is a pvector
(define (core-pvector-literal-object-kind v)
  (cond
   [(core-pvector-large-finger? v)
    (if (core-ft-node? (core-pvector-large-finger-p0 v)) 'inner 'pvector)]
   [(core-pvector? v) 'pvector]
   [(core-pvector-literal-node? v) 'node]
   [(and (pair? v) (eq? (car v) 'Digit/val)) 'digit/val]
   [(and (pair? v) (eq? (car v) 'Digit)) 'digit]
   [else #f]))

(define (core-pvector-literal-check-proper-list who v)
  (unless (core-pvector-literal-proper-list? v)
    (core-pvector-literal-error "~a is not a proper list: ~s" who v))
  v)

(define (core-pvector-literal-check-size variant size expected)
  (unless (and (fixnum? size)
               (fx= size expected))
    (core-pvector-literal-error
     "~a size mismatch: expected ~a, got ~s"
     variant
     expected
     size)))

(define (core-pvector-literal-id? v)
  (and (fixnum? v)
       (fx>= v 0)))

(define core-pvector-literal-missing
  (list 'missing))

(define (core-pvector-literal-forward-option? v)
  (and (keyword? v)
       (string=? (keyword->string v) "allow-forward-refs")))

;; `expected-kind` is a kind symbol or a list of acceptable kinds
(define (core-pvector-literal-kind-ok? kind expected-kind)
  (if (pair? expected-kind)
      (and (memq kind expected-kind) #t)
      (eq? kind expected-kind)))

(define (core-pvector-literal-ref table limit id expected-kind)
  (unless (and (core-pvector-literal-id? id)
               (fx< id limit))
    (core-pvector-literal-error "invalid reference id: ~s" id))
  (let ([v (#3%vector-ref table id)])
    (unless v
      (core-pvector-literal-error
       "reference id is not defined before use: ~s"
       id))
    (let ([kind (core-pvector-literal-object-kind v)])
      (unless (core-pvector-literal-kind-ok? kind expected-kind)
        (core-pvector-literal-error
         "reference id ~a has kind ~s, expected ~s"
         id
         kind
         expected-kind)))
    v))

(define (core-pvector-literal-node-ref table limit id)
  (core-pvector-literal-ref table limit id 'node))

(define (core-pvector-literal-digit/val-ref table limit id)
  (core-pvector-literal-ref table limit id 'digit/val))

(define (core-pvector-literal-digit-ref table limit id)
  (core-pvector-literal-ref table limit id 'digit))

(define core-pvector-literal-inner-kinds '(node inner))

(define (core-pvector-literal-inner-ref table limit id)
  (cond
   [(eq? id 'Empty) #f]
   [else (core-pvector-literal-ref table limit id core-pvector-literal-inner-kinds)]))

(define (core-pvector-literal-pvector-ref table limit id)
  (cond
   [(eq? id 'Empty) empty-core-pvector]
   [else (core-pvector-literal-ref table limit id 'pvector)]))

(define (core-pvector-literal-digit-length digit)
  (core-list-length (cdr digit)))

(define (core-pvector-literal-digit-measure digit)
  (let loop ([nodes (cdr digit)] [measure 0])
    (if (null? nodes)
        measure
        (loop (cdr nodes)
              (fx+ measure (core-pvector-node-measure (car nodes)))))))

(define (core-pvector-literal-node-list-measure nodes)
  (let loop ([nodes nodes] [measure 0])
    (if (null? nodes)
        measure
        (loop (cdr nodes)
              (fx+ measure (core-pvector-node-measure (car nodes)))))))

(define (core-pvector-literal-check-digit-arity variant len)
  (unless (and (fx>= len 1)
               (fx<= len core-pvector-digit-max))
    (core-pvector-literal-error
     "~a expects 1 to 4 elements, got ~a"
     variant
     len)))

(define (core-pvector-literal-check-node-arity variant len)
  (unless (or (fx= len 2)
              (fx= len 3))
    (core-pvector-literal-error
     "~a expects 2 or 3 elements, got ~a"
     variant
     len)))

(define (core-pvector-literal-list-ref/fill lst index)
  (cond
   [(null? lst) #f]
   [(fx= index 0) (car lst)]
   [else (core-pvector-literal-list-ref/fill (cdr lst) (fx- index 1))]))

(define (core-pvector-literal-make-large size left inner right)
  (let ([left-values (cdr left)]
        [right-values (cdr right)])
    (make-core-pvector-large-finger/inline
     size
     (core-list-length left-values)
     inner
     (core-list-length right-values)
     (core-pvector-literal-list-ref/fill left-values 0)
     (core-pvector-literal-list-ref/fill left-values 1)
     (core-pvector-literal-list-ref/fill left-values 2)
     (core-pvector-literal-list-ref/fill left-values 3)
     (core-pvector-literal-list-ref/fill right-values 0)
     (core-pvector-literal-list-ref/fill right-values 1)
     (core-pvector-literal-list-ref/fill right-values 2)
     (core-pvector-literal-list-ref/fill right-values 3))))

;; The finger-tree invariants are checked as a literal is rebuilt: a
;; node's children all sit at one level, a digit's nodes all sit at one
;; level, and a Deep's middle holds nodes one level above its digits.
;; A literal that breaks them, as one written by a runtime whose middle
;; was a single unbalanced tree, is rejected rather than reshaped.

(define (core-pvector-literal-items-level variant nodes)
  (let ([level (core-pvector-node-level (car nodes))])
    (let loop ([rest (cdr nodes)])
      (unless (null? rest)
        (unless (fx= (core-pvector-node-level (car rest)) level)
          (core-pvector-literal-error
           "~a holds nodes at different levels: ~a and ~a"
           variant
           level
           (core-pvector-node-level (car rest))))
        (loop (cdr rest))))
    level))

(define (core-pvector-literal-check-inner variant inner level)
  (when inner
    (let ([inner-level (core-ft-item-level inner)])
      (unless (fx= inner-level (fx+ level 1))
        (core-pvector-literal-error
         "~a middle holds level-~a nodes, expected level ~a"
         variant
         inner-level
         (fx+ level 1))))))

(define (core-pvector-literal-build-node variant size nodes)
  (let ([len (core-list-length nodes)])
    (core-pvector-literal-check-node-arity variant len)
    (core-pvector-literal-check-size
     variant
     size
     (core-pvector-literal-node-list-measure nodes))
    (core-check-pvector-measure 'pvector-literal->pvector size)
    (core-pvector-literal-items-level variant nodes)
    (cond
     [(fx= len 2)
      (core-pvector-node-link2 (car nodes) (cadr nodes))]
     [else
      (core-pvector-node-link3 (car nodes) (cadr nodes) (caddr nodes))])))

(define (core-pvector-literal-parse-def-value
         val node-ref digit/val-ref digit-ref inner-ref)
  (core-pvector-literal-check-proper-list 'definition-value val)
  (unless (pair? val)
    (core-pvector-literal-error "empty definition value"))
  (let ([variant (car val)]
        [args (cdr val)])
    (case variant
      [(Single/val)
       (unless (and (pair? args) (null? (cdr args)))
         (core-pvector-literal-error "Single/val expects one element"))
       (core-make-single-pvector (car args))]
      [(Digit/val)
       (unless (pair? args)
         (core-pvector-literal-error "Digit/val expects a size"))
       (let* ([size (car args)]
              [values (cdr args)]
              [len (core-list-length values)])
         (core-pvector-literal-check-digit-arity 'Digit/val len)
         (core-pvector-literal-check-size 'Digit/val size len)
         (cons 'Digit/val values))]
      [(Node/val)
       (unless (pair? args)
         (core-pvector-literal-error "Node/val expects a size"))
       (let* ([size (car args)]
              [values (cdr args)]
              [len (core-list-length values)])
         (core-pvector-literal-check-node-arity 'Node/val len)
         (core-pvector-literal-check-size 'Node/val size len)
         (cond
          [(fx= len 2) (core-make-leaf-node2 (car values) (cadr values))]
          [else (core-make-leaf-node3
                 (car values)
                 (cadr values)
                 (caddr values))]))]
      [(Single)
       (unless (and (pair? args) (null? (cdr args)))
         (core-pvector-literal-error "Single expects one node id"))
       (node-ref (car args))]
      [(One/val)
       (core-pvector-literal-error
        "obsolete definition variant: One/val; use Single/val")]
      [(One)
       (core-pvector-literal-error
        "obsolete definition variant: One; use Single")]
      [(Digit)
       (unless (pair? args)
         (core-pvector-literal-error "Digit expects a size"))
       (let* ([size (car args)]
              [node-ids (cdr args)]
              [nodes (let loop ([ids node-ids])
                       (if (null? ids)
                           '()
                           (cons (node-ref (car ids))
                                 (loop (cdr ids)))))]
              [len (core-list-length nodes)])
         (core-pvector-literal-check-digit-arity 'Digit len)
         (core-pvector-literal-check-size
          'Digit
          size
          (core-pvector-literal-node-list-measure nodes))
         (core-pvector-literal-items-level 'Digit nodes)
         (cons 'Digit nodes))]
      [(Node)
       (unless (pair? args)
         (core-pvector-literal-error "Node expects a size"))
       (let ([size (car args)]
             [node-ids (cdr args)])
         (core-pvector-literal-build-node
          'Node
          size
          (let loop ([ids node-ids])
            (if (null? ids)
                '()
                (cons (node-ref (car ids))
                      (loop (cdr ids)))))))]
      [(Deep/val)
       (unless (and (pair? args)
                    (pair? (cdr args))
                    (pair? (cddr args))
                    (pair? (cdddr args))
                    (null? (cddddr args)))
         (core-pvector-literal-error
          "Deep/val expects size, left digit id, right digit id, and inner id"))
       (let* ([size (car args)]
              [left (digit/val-ref (cadr args))]
              [right (digit/val-ref (caddr args))]
              [inner (inner-ref (cadddr args))]
              [expected (fx+ (core-pvector-literal-digit-length left)
                             (fx+ (core-ft-measure inner)
                                  (core-pvector-literal-digit-length right)))])
         (core-pvector-literal-check-size 'Deep/val size expected)
         (core-check-pvector-measure 'pvector-literal->pvector size)
         (core-pvector-literal-check-inner 'Deep/val inner 0)
         (core-pvector-literal-make-large size left inner right))]
      [(Deep)
       (unless (and (pair? args)
                    (pair? (cdr args))
                    (pair? (cddr args))
                    (pair? (cdddr args))
                    (null? (cddddr args)))
         (core-pvector-literal-error
          "Deep expects size, left digit id, right digit id, and inner id"))
       (let* ([size (car args)]
              [left (digit-ref (cadr args))]
              [right (digit-ref (caddr args))]
              [inner (inner-ref (cadddr args))]
              [level (core-pvector-literal-items-level
                      'Deep
                      (append (cdr left) (cdr right)))]
              [expected (fx+ (core-pvector-literal-digit-measure left)
                             (fx+ (core-ft-measure inner)
                                  (core-pvector-literal-digit-measure right)))])
         (core-pvector-literal-check-size 'Deep size expected)
         (core-check-pvector-measure 'pvector-literal->pvector size)
         (core-pvector-literal-check-inner 'Deep inner level)
         (core-pvector-literal-make-large size left inner right))]
      [else
       (core-pvector-literal-error
        "unknown definition variant: ~s"
        variant)])))

(define (core-pvector-literal-parse-def! def table expected-id)
  (core-pvector-literal-check-proper-list 'definition def)
  (unless (and (pair? def)
               (pair? (cdr def))
               (null? (cddr def)))
    (core-pvector-literal-error
     "definition must have an id and a value: ~s"
     def))
  (let ([id (car def)])
    (unless (and (core-pvector-literal-id? id)
                 (fx= id expected-id))
      (core-pvector-literal-error
       "definition id must be dense and ascending: expected ~a, got ~s"
       expected-id
       id))
    (#3%vector-set!
     table
     id
     (core-pvector-literal-parse-def-value
      (cadr def)
      (lambda (ref-id) (core-pvector-literal-node-ref table id ref-id))
      (lambda (ref-id) (core-pvector-literal-digit/val-ref table id ref-id))
      (lambda (ref-id) (core-pvector-literal-digit-ref table id ref-id))
      (lambda (ref-id) (core-pvector-literal-inner-ref table id ref-id))))))

(define (core-pvector-literal-forward-ref
         raw-table value-table state limit id expected-kind)
  (unless (and (core-pvector-literal-id? id)
               (fx< id limit))
    (core-pvector-literal-error "invalid reference id: ~s" id))
  (case (#3%vector-ref state id)
    [(done)
     (let ([v (#3%vector-ref value-table id)])
       (let ([kind (core-pvector-literal-object-kind v)])
         (unless (core-pvector-literal-kind-ok? kind expected-kind)
           (core-pvector-literal-error
            "reference id ~a has kind ~s, expected ~s"
            id
            kind
            expected-kind)))
       v)]
    [(visiting)
     (core-pvector-literal-error "cyclic reference id: ~s" id)]
    [else
     (let ([raw (#3%vector-ref raw-table id)])
       (when (eq? raw core-pvector-literal-missing)
         (core-pvector-literal-error "definition id missing: ~s" id))
       (#3%vector-set! state id 'visiting)
       (let ([v (core-pvector-literal-parse-def-value
                 raw
                 (lambda (ref-id)
                   (core-pvector-literal-forward-ref
                    raw-table value-table state limit ref-id 'node))
                 (lambda (ref-id)
                   (core-pvector-literal-forward-ref
                    raw-table value-table state limit ref-id 'digit/val))
                 (lambda (ref-id)
                   (core-pvector-literal-forward-ref
                    raw-table value-table state limit ref-id 'digit))
                 (lambda (ref-id)
                   (core-pvector-literal-forward-inner-ref
                    raw-table value-table state limit ref-id)))])
         (#3%vector-set! value-table id v)
         (#3%vector-set! state id 'done)
         (let ([kind (core-pvector-literal-object-kind v)])
           (unless (core-pvector-literal-kind-ok? kind expected-kind)
             (core-pvector-literal-error
              "reference id ~a has kind ~s, expected ~s"
              id
              kind
              expected-kind)))
         v))]))

(define (core-pvector-literal-forward-inner-ref raw-table value-table state limit id)
  (cond
   [(eq? id 'Empty) #f]
   [else
    (core-pvector-literal-forward-ref
     raw-table value-table state limit id core-pvector-literal-inner-kinds)]))

(define (core-pvector-literal-forward-pvector-ref raw-table value-table state limit id)
  (cond
   [(eq? id 'Empty) empty-core-pvector]
   [else
    (core-pvector-literal-forward-ref
     raw-table value-table state limit id 'pvector)]))

(define (core-pvector-literal-install-forward-def! def raw-table limit)
  (core-pvector-literal-check-proper-list 'definition def)
  (unless (and (pair? def)
               (pair? (cdr def))
               (null? (cddr def)))
    (core-pvector-literal-error
     "definition must have an id and a value: ~s"
     def))
  (let ([id (car def)])
    (unless (and (core-pvector-literal-id? id)
                 (fx< id limit))
      (core-pvector-literal-error "invalid definition id: ~s" id))
    (unless (eq? (#3%vector-ref raw-table id)
                 core-pvector-literal-missing)
      (core-pvector-literal-error "duplicate definition id: ~s" id))
    (#3%vector-set! raw-table id (cadr def))))

(define (core-pvector-literal-check-forward-defs-complete raw-table limit)
  (let loop ([id 0])
    (unless (fx= id limit)
      (when (eq? (#3%vector-ref raw-table id)
                 core-pvector-literal-missing)
        (core-pvector-literal-error "definition id missing: ~s" id))
      (loop (fx+ id 1)))))

(define (core-pvector-literal-forward-raw->pvector root defs)
  (core-pvector-literal-check-proper-list 'definition-list defs)
  (let* ([len (core-list-length defs)]
         [raw-table (make-vector len core-pvector-literal-missing)]
         [value-table (make-vector len #f)]
         [state (make-vector len #f)])
    (let loop ([defs defs])
      (unless (null? defs)
        (core-pvector-literal-install-forward-def! (car defs) raw-table len)
        (loop (cdr defs))))
    (core-pvector-literal-check-forward-defs-complete raw-table len)
    (core-pvector-literal-forward-pvector-ref
     raw-table value-table state len root)))

(define (core-pvector-literal-raw->pvector root defs)
  (core-pvector-literal-check-proper-list 'definition-list defs)
  (let* ([len (core-list-length defs)]
         [table (make-vector len #f)])
    (let loop ([defs defs] [id 0])
      (unless (null? defs)
        (core-pvector-literal-parse-def! (car defs) table id)
        (loop (cdr defs) (fx+ id 1))))
    (core-pvector-literal-pvector-ref table len root)))

;; The literal form that a two-element `#pvector` body `(e1 e2)` reads
;; as: 'elements for `((element ...) #f)`, 'raw for the structural form
;; `(root ((id form) ...))`, `(root (#:allow-forward-refs ((id form)
;; ...)))` or `(Empty ())`, and 'plain for two elements. The reader
;; classifies with this function and the writers escape the two
;; non-plain shapes, so that `write` and `read` agree.
(define (core-pvector-literal-body-shape e1 e2)
  (define (defs-shape? defs)
    (and (pair? defs)
         (list? defs)
         (let loop ([defs defs])
           (or (null? defs)
               (let ([def (car defs)])
                 (and (pair? def)
                      (pair? (cdr def))
                      (null? (cddr def))
                      (loop (cdr defs))))))))
  (cond
    [(and (eq? e2 #f) (list? e1)) 'elements]
    [(or (defs-shape? e2)
         (and (null? e2) (eq? e1 'Empty))
         (and (pair? e2)
              (pair? (cdr e2))
              (null? (cddr e2))
              (keyword? (car e2))
              (string=? (keyword->string (car e2)) "allow-forward-refs")
              (defs-shape? (cadr e2))))
     'raw]
    [else 'plain]))

(define (core-pvector-literal->pvector datum)
  (core-pvector-literal-check-proper-list 'literal datum)
  (unless (and (pair? datum)
               (pair? (cdr datum))
               (null? (cddr datum)))
    (core-pvector-literal-error
     "literal must be ((element ...) #f) or (root-id definitions): ~s"
     datum))
  (let ([head (car datum)]
        [tail (cadr datum)])
    (cond
     [(eq? tail #f)
      (core-pvector-literal-check-proper-list "expanded element list" head)
      (core-list->pvector head)]
     [(and (pair? tail)
           (core-pvector-literal-forward-option? (car tail)))
      (core-pvector-literal-check-proper-list
       'forward-reference-option
       tail)
      (unless (and (pair? (cdr tail))
                   (null? (cddr tail)))
        (core-pvector-literal-error
         "forward-reference option expects one definition list: ~s"
         tail))
      (core-pvector-literal-forward-raw->pvector head (cadr tail))]
     [else
      (core-pvector-literal-raw->pvector head tail)])))

;; Structural access and construction for `racket/fasl`.  A pvector
;; is encoded by its shape (edge digits and middle node tree) and a
;; node by its arity, with leaf nodes holding elements, so a decoded
;; pvector has the shape of the original and shared subtrees stay
;; shared.  Construction validates like the literal parser: a link
;; node's children must be nodes, a deep pvector's edge digits hold
;; one to four elements, and measures and levels are recomputed.

(define (core-check-pvector-deep who pv)
  (unless (core-pvector-large-finger? pv)
    (raise-argument-error who "(and/c pvector? (lambda (pv) (>= (pvector-length pv) 2)))" pv))
  pv)

(define (core-pvector-deep-middle pv)
  (core-pvector-large-finger-middle
   (core-check-pvector-deep 'pvector-deep-middle pv)))

(define (core-pvector-deep-edge-length pv prefix?)
  (core-pvector-large-finger-edge-length
   (core-check-pvector-deep 'pvector-deep-edge-length pv)
   prefix?))

(define (core-pvector-deep-edge-ref pv prefix? index)
  (let ([pv (core-check-pvector-deep 'pvector-deep-edge-ref pv)])
    (unless (and (fixnum? index)
                 (fx>= index 0)
                 (fx< index (core-pvector-large-finger-edge-length pv prefix?)))
      (raise-argument-error 'pvector-deep-edge-ref "index within the edge digit" index))
    (core-pvector-large-finger-edge-ref pv prefix? index)))

(define (core-pvector-node? v)
  (core-pvector-literal-node? v))

(define (core-check-pvector-node who v)
  (unless (core-pvector-literal-node? v)
    (raise-argument-error who "pvector-node?" v))
  v)

;; a node's kind is its arity plus 4 for a leaf node, whose children
;; are elements rather than nodes: 2, 3, 6, or 7
(define (core-pvector-node-kind node)
  (let ([node (core-check-pvector-node 'pvector-node-kind node)])
    (fx+ (if (core-pvector-node3? node) 3 2)
         (if (fx= (core-pvector-node-level node) 1) 4 0))))

(define (core-pvector-node-children node)
  (let ([node (core-check-pvector-node 'pvector-node-children node)])
    (if (core-pvector-node2? node)
        (values (core-pvector-node2-a node)
                (core-pvector-node2-b node))
        (values (core-pvector-node3-a node)
                (core-pvector-node3-b node)
                (core-pvector-node3-c node)))))

;; BC tells elements from nodes by type, so it would expand a node given
;; as an element; reject one here too, so that the table behaves alike
(define (core-check-pvector-leaf-element v)
  (when (core-pvector-node? v)
    (raise-arguments-error 'make-pvector-leaf-node
                           "a pvector node cannot be an element"
                           "element" v))
  v)

(define core-make-pvector-leaf-node
  (case-lambda
   [(a b) (core-make-leaf-node2 (core-check-pvector-leaf-element a)
                                (core-check-pvector-leaf-element b))]
   [(a b c) (core-make-leaf-node3 (core-check-pvector-leaf-element a)
                                  (core-check-pvector-leaf-element b)
                                  (core-check-pvector-leaf-element c))]))

;; every constructor, including the literal parser's, bounds the
;; measure, so by induction a child's measure is below
;; `core-pvector-max-length` and a sum of three stays a fixnum;
;; checking before packing keeps an overflowing stream or literal from
;; wrapping the measure silently
(define (core-check-pvector-measure who measure)
  (unless (fx<= measure core-pvector-max-length)
    (raise-arguments-error who "pvector too large" "length" measure))
  measure)

(define (core-check-pvector-edge-vector who v)
  (unless (and (#%vector? v)
               (fx>= (#%vector-length v) 1)
               (fx<= (#%vector-length v) core-pvector-digit-max))
    (raise-argument-error who "(and/c vector? (lambda (v) (<= 1 (vector-length v) 4)))" v))
  v)

;; the common level of a digit vector's items: 0 for elements, else
;; the level of its nodes, which must all agree
(define (core-pvector-edge-vector-level who vec)
  (let* ([len (#%vector-length vec)]
         [first (#3%vector-ref vec 0)])
    (if (core-ft-node? first)
        (let ([level (core-pvector-node-level first)])
          (let loop ([i 1])
            (unless (fx= i len)
              (let ([v (#3%vector-ref vec i)])
                (unless (and (core-ft-node? v)
                             (fx= (core-pvector-node-level v) level))
                  (raise-arguments-error who "digit nodes must be at one level"
                                         "digit" vec)))
              (loop (fx+ i 1))))
          level)
        (begin
          (let loop ([i 1])
            (unless (fx= i len)
              (when (core-ft-node? (#3%vector-ref vec i))
                (raise-arguments-error who "a node cannot be an element"
                                       "digit" vec))
              (loop (fx+ i 1))))
          0))))

(define (core-make-pvector-deep prefix middle suffix)
  (core-check-pvector-edge-vector 'make-pvector-deep prefix)
  (core-check-pvector-edge-vector 'make-pvector-deep suffix)
  (let ([level (core-pvector-edge-vector-level 'make-pvector-deep prefix)])
    (unless (fx= level (core-pvector-edge-vector-level 'make-pvector-deep suffix))
      (raise-arguments-error 'make-pvector-deep "edge digits must hold items at one level"
                             "prefix" prefix
                             "suffix" suffix))
    (unless (or (not middle)
                (and (or (core-ft-node? middle)
                         (and (core-pvector-large-finger? middle)
                              (core-ft-node? (core-pvector-large-finger-p0 middle))))
                     (fx= (core-ft-item-level middle) (fx+ level 1))))
      (raise-arguments-error 'make-pvector-deep
                             "middle must be #f or a tree of nodes one level above the digits"
                             "middle" middle
                             "digit level" level))
    (make-core-pvector-large-finger
     (core-check-pvector-measure
      'make-pvector-deep
      (fx+ (core-vector-items-measure prefix 0 (#%vector-length prefix) level)
           (fx+ (core-ft-measure middle)
                (core-vector-items-measure suffix 0 (#%vector-length suffix) level))))
     prefix
     middle
     suffix)))


;; a link node's children must be nodes at one level, as the finger
;; tree keeps them; the measure is bounded before packing
(define (core-check-pvector-link-children who a b c)
  (let ([la (core-pvector-node-level a)]
        [lb (core-pvector-node-level b)])
    (unless (and (fx= la lb)
                 (or (not c) (fx= la (core-pvector-node-level c))))
      (raise-arguments-error who "child nodes must be at one level"
                             "children" (if c (list a b c) (list a b))))))

(define core-make-pvector-link-node
  (case-lambda
   [(a b)
    (let ([a (core-check-pvector-node 'make-pvector-link-node a)]
          [b (core-check-pvector-node 'make-pvector-link-node b)])
      (core-check-pvector-link-children 'make-pvector-link-node a b #f)
      (core-check-pvector-measure
       'make-pvector-link-node
       (fx+ (core-pvector-node-measure a) (core-pvector-node-measure b)))
      (core-pvector-node-link2 a b))]
   [(a b c)
    (let ([a (core-check-pvector-node 'make-pvector-link-node a)]
          [b (core-check-pvector-node 'make-pvector-link-node b)]
          [c (core-check-pvector-node 'make-pvector-link-node c)])
      (core-check-pvector-link-children 'make-pvector-link-node a b c)
      (core-check-pvector-measure
       'make-pvector-link-node
       (fx+ (core-pvector-node-measure a)
            (fx+ (core-pvector-node-measure b) (core-pvector-node-measure c))))
      (core-pvector-node-link3 a b c))]))
;; Registered as the `#%pvector-structure` primitive table, through
;; which `racket/fasl` takes a pvector apart and rebuilds it.  A host
;; without the table cannot write pvectors and decodes them flattened.
;; The table is an internal, unsafe interface (`primitive-table` is
;; protected): the constructors check their arguments' kinds, and a
;; leaf node rejects a node as an element, but nodes still come out of
;; it as values, so nothing but a serializer that feeds back what it
;; read should use it.
(define (core-pvector-structure-table)
  (hasheq 'pvector-deep-middle core-pvector-deep-middle
          'pvector-deep-edge-length core-pvector-deep-edge-length
          'pvector-deep-edge-ref core-pvector-deep-edge-ref
          'pvector-node? core-pvector-node?
          'pvector-node-kind core-pvector-node-kind
          'pvector-node-children core-pvector-node-children
          'make-pvector-leaf-node core-make-pvector-leaf-node
          'make-pvector-link-node core-make-pvector-link-node
          'make-pvector-deep core-make-pvector-deep))

(define (core-ft-depth ft)
  (cond
   [(core-ft-empty? ft) 0]
   [(core-pvector-large-finger? ft)
    (fx+ 1 (core-ft-depth (core-pvector-large-finger-middle ft)))]
   [else 1]))

(define (core-ft-count-nodes pv count)
  (core-ft-fold-items
   pv 0
   (lambda (acc item level)
     (if (fx= level 0) acc (fx+ acc (count item))))
   0))

(define (core-pvector-shape-stats pv)
  (let ([h (make-hasheq)]
        [len (core-pvector-length pv)])
    (define (put! k v) (hash-set! h k v))
    (put! 'backend 'core)
    (put! 'chunked-tree? #f)
    (put! 'chunk-index-vectors 0)
    (put! 'chunk-index-slots 0)
    (put! 'ref-cache? #f)
    (put! 'length len)
    (cond
     [(core-pvector-empty-record? pv)
      (put! 'representation 'empty)
      (put! 'empty 1)]
     [(core-pvector-inline? pv)
      (put! 'representation 'single)
      (put! 'single 1)]
     [else
      (let ([middle (core-pvector-large-finger-middle pv)])
        (put! 'representation 'large-finger)
        (put! 'large-finger 1)
        (put! 'digit-storage 'inline)
        (put! 'inline-digits 2)
        (put! 'digit-vectors 0)
        (put! 'prefix-length
              (core-pvector-large-finger-prefix-length pv))
        (put! 'suffix-length
              (core-pvector-large-finger-suffix-length pv))
        (put! 'middle-measure (core-ft-measure middle))
        ;; the number of tree levels, counting the element level
        (put! 'finger-depth (core-ft-depth pv))
        (put! 'finger-nodes (core-ft-count-nodes pv core-pvector-node-count))
        (put! 'node2 (core-ft-count-nodes pv core-pvector-node2-count))
        (put! 'node3 (core-ft-count-nodes pv core-pvector-node3-count))
        (put! 'payload-vectors 0))])
    h))
