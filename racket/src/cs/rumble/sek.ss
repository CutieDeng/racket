;; Sek: catenable, splittable, transient sequences (Charguéraud &
;; Pottier, PACMPL 10 (ICFP) 308, 2026), kernel implementation.
;;
;; This is the Chez side of racket/sek.  The algorithms are those of
;; the pure-Racket modules racket/private/sek-chunk.rkt (chunks),
;; sek-ptree.rkt (persistent tree) and sek-etree.rkt (mutable
;; sequence); the adapter racket/private/sek-runtime-adapter.rkt binds
;; to the `core-sek-*` names below when they exist and to the Racket
;; modules otherwise, so both must keep the same observable behavior.
;;
;; Structure.  A sequence is a tree of levels; a level at depth d has a
;; front chunk, a back chunk and a middle tree at depth d+1 whose items
;; are the depth-d chunks.  A chunk is a view (head, size) on a support
;; (a circular data vector plus the occupied range, packed head<<16|size),
;; tagged with an owner and its weight (number of atoms below it).
;; Invariants per level: (1) a nonempty middle implies nonempty front
;; and back; (2) middle chunks are nonempty; (3) adjacent middle chunks
;; hold more than K items together.
;;
;; Transience.  A mutable sequence carries an owner object; a chunk whose
;; owner is eq? to it is uniquely owned and updated in place.  A push on
;; a shared chunk that is aligned with its support's occupied end claims
;; the next slot with a compare-and-set on the support's range and
;; writes it in place (nobody else's view contains that slot); otherwise
;; the chunk is copied.  Persistent callers pass #f as owner, which never
;; matches.  The top-level ends of a mutable sequence are raw supports
;; held directly in its record (paper, section 3.6).
;;
;; Depth conventions: a depth-d chunk holds atoms when d=0 and depth-(d-1)
;; chunks otherwise; capacity is leaf-cap at depth 0 and node-cap deeper;
;; a chunk whose weight is size*maxw(d) is "packed" and indexes by shift.

(define sek-leaf-cap 128)
(define sek-node-cap 16)
(define sek-short-max 32)
(define sek-leaf-shift 7)
(define sek-node-shift 4)

(define (sek-depth-cap d) (if (fx= d 0) sek-leaf-cap sek-node-cap))

;; maxw-shift[d] = log2 of the largest weight of one item in a depth-d chunk
(define sek-maxw-shift
  (let ([v (#%make-vector 64 0)])
    (let loop ([d 1] [sh sek-leaf-shift])
      (when (fx< d 64)
        (#%vector-set! v d sh)
        (loop (fx+ d 1) (fx+ sh sek-node-shift))))
    v))

;; Vector operations are the #% Chez primitives: inside rumble the plain
;; names are Racket's impersonator-aware wrappers, and every chunk access
;; would pay for that check (pvector.ss does the same).

;; ---------------------------------------------------------------------
;; records

;; an owner is an identity, so it needs a mutable field: cp0 folds a
;; record construction whose fields are all immutable constants (and a
;; record type with no fields) into one shared instance, and then every
;; owner would be eq? to every other
(define-record-type (sek-owner make-sek-owner* sek-owner?)
  (fields (mutable tag))
  (nongenerative #{sek-owner cutie-sek-owner-3})
  (sealed #t))
(define (make-sek-owner) (make-sek-owner* 0))

;; chunks created by persistent operations carry this owner, which no
;; live mutable sequence has
(define sek-none (make-sek-owner))

(define-record-type (sek-support make-sek-support sek-support?)
  (fields (immutable data sek-support-data*)
          (mutable range sek-support-range* sek-support-range-set!*))
  (nongenerative #{sek-support cutie-sek-support-1})
  (sealed #t))

;; data caches (sek-support-data support); vhead/vsize are the view
(define-record-type (sek-chunk make-sek-chunk sek-chunk?)
  (fields (immutable support sek-chunk-support*)
          (immutable data sek-chunk-data*)
          (mutable vhead sek-chunk-vhead* sek-chunk-vhead-set!*)
          (mutable vsize sek-chunk-vsize* sek-chunk-vsize-set!*)
          (immutable owner sek-chunk-owner*)
          (mutable weight sek-chunk-weight* sek-chunk-weight-set!*))
  (nongenerative #{sek-chunk cutie-sek-chunk-1})
  (sealed #t))

;; Unsynchronized use of one mutable sek from several threads (Racket
;; threads switch at procedure calls, so this includes green threads)
;; can read the fields of a mutable sek, or of a chunk it owns, from
;; different updates: a head from one, a size from another, a slot
;; that a pop has cleared to #f.  Since this file is compiled unsafe,
;; every vector access below checks its index against the vector it
;; indexes, and every field access on a chunk or a support checks the
;; record type, so that such a read raises exn:fail:contract instead of
;; reading outside an object.  No lock is taken; the result of a racing
;; operation is unspecified, but memory is not corrupted.
(define (sek-concurrent-modification)
  (raise-arguments-error 'mutable-sek
                         "concurrent modification detected;\n the sequence was changed by another thread without synchronization"))

(define-syntax sek-vref
  (syntax-rules ()
    [(_ v i) (let ([v* v] [i* i])
               (if (#3%$fxu< i* (#3%vector-length v*))
                   (#3%vector-ref v* i*)
                   (pariah (sek-concurrent-modification))))]))

(define-syntax sek-vset!
  (syntax-rules ()
    [(_ v i x) (let ([v* v] [i* i])
                 (if (#3%$fxu< i* (#3%vector-length v*))
                     (#3%vector-set! v* i* x)
                     (pariah (sek-concurrent-modification))))]))

(define-syntax sek-vset/copy
  (syntax-rules ()
    [(_ v i x) (let ([v* v] [i* i])
                 (if (#3%$fxu< i* (#3%vector-length v*))
                     (#3%vector-set/copy v* i* x)
                     (pariah (sek-concurrent-modification))))]))

;; slot j of the ring vector d, where a consistent view has j < 2 * capacity
(define-syntax sek-ring-ref
  (syntax-rules ()
    [(_ d j) (let* ([d* d] [j* j] [cap (#3%vector-length d*)]
                    [k (if (fx>= j* cap) (fx- j* cap) j*)])
               (if (#3%$fxu< k cap)
                   (#3%vector-ref d* k)
                   (pariah (sek-concurrent-modification))))]))

(define-syntax sek-ring-set!
  (syntax-rules ()
    [(_ d j x) (let* ([d* d] [j* j] [cap (#3%vector-length d*)]
                      [k (if (fx>= j* cap) (fx- j* cap) j*)])
                 (if (#3%$fxu< k cap)
                     (#3%vector-set! d* k x)
                     (pariah (sek-concurrent-modification))))]))

;; The field macros below check the record type at every access.  A
;; function that reads several fields of one chunk binding instead
;; tests (sek-chunk? c) once and then uses the unchecked accessors on
;; that binding: the type of a bound value cannot change, only the
;; mutable fields can.
;; a segment [s, e) of v from a cursor, read by index without further
;; checks: one check per segment, since the length of v cannot change
(define-syntax sek-check-segment
  (syntax-rules ()
    [(_ v s e) (unless (or (fx>= s e) (and (fx>= s 0) (fx<= e (#3%vector-length v))))
                 (pariah (sek-concurrent-modification)))]))

;; a vector whose length comes from sizes or weights: those can be
;; negative after a race, and the unsafe make-vector does not check
(define-syntax sek-make-vector
  (syntax-rules ()
    [(_ n) (let ([n* n])
             (if (fx>= n* 0)
                 (#2%make-vector n* #f)
                 (pariah (sek-concurrent-modification))))]))

(define-syntax define-sek-checked-fields
  (syntax-rules ()
    [(_ pred? (name raw) ...)
     (begin
       (define-syntax name
         (syntax-rules ()
           [(_ x . more) (let ([x* x])
                           (if (pred? x*)
                               (raw x* . more)
                               (pariah (sek-concurrent-modification))))]))
       ...)]))

(define-sek-checked-fields sek-chunk?
  (sek-chunk-support sek-chunk-support*)
  (sek-chunk-data sek-chunk-data*)
  (sek-chunk-vhead sek-chunk-vhead*)
  (sek-chunk-vhead-set! sek-chunk-vhead-set!*)
  (sek-chunk-vsize sek-chunk-vsize*)
  (sek-chunk-vsize-set! sek-chunk-vsize-set!*)
  (sek-chunk-owner sek-chunk-owner*)
  (sek-chunk-weight sek-chunk-weight*)
  (sek-chunk-weight-set! sek-chunk-weight-set!*))

(define-sek-checked-fields sek-support?
  (sek-support-data sek-support-data*)
  (sek-support-range sek-support-range*)
  (sek-support-range-set! sek-support-range-set!*))

;; claim slots of a support with a CAS on its range field
(define-syntax sek-support-cas!
  (syntax-rules ()
    [(_ s old new) (let ([s* s])
                     (if (sek-support? s*)
                         (#3%$record-cas! s* 1 old new)
                         (pariah (sek-concurrent-modification))))]))


(define-record-type (sek-level make-sek-level sek-level?)
  (fields (immutable weight) (immutable front) (immutable middle) (immutable back))
  (nongenerative #{sek-level cutie-sek-level-1})
  (sealed #t))

(define-record-type (sek-empty-tree make-sek-empty-tree sek-empty-tree?)
  (fields)
  (nongenerative #{sek-empty-tree cutie-sek-empty-tree-1})
  (sealed #t))

(define sek-the-empty (make-sek-empty-tree))

;; the public persistent value: root is sek-the-empty, a short vector
;; (1..sek-short-max elements) or a depth-0 level
;; the record type is named sek so that struct->vector and error messages
;; show the public name; the accessors keep the core- prefix.  The two
;; public record types are declared with `define-racket-record-type`,
;; because structure-type properties are installed on them
(define-racket-record-type sek
  [fields (immutable root)]
  [nongenerative #{core-sek cutie-sek-root-1}]
  [sealed #t]
  [constructor make-core-sek])
(define core-sek-root sek-root)
(define core-sek? sek?)

;; the public mutable value (paper, section 3.6, with raw ends)
(define-racket-record-type mutable-sek
  [fields (mutable owner)
          (mutable fdata)
          (mutable fhead)
          (mutable fsize)
          (mutable fshared?)
          (mutable fsupport)
          (mutable ifront)
          (mutable middle)
          (mutable iback)
          (mutable bdata)
          (mutable bhead)
          (mutable bsize)
          (mutable bshared?)
          (mutable bsupport)]
  [nongenerative #{core-mutable-sek cutie-sek-mutable-1}]
  [sealed #t]
  [constructor make-core-mutable-sek*])
(define core-mutable-sek-owner mutable-sek-owner)
(define core-mutable-sek-owner-set! set-mutable-sek-owner!)
(define core-mutable-sek-fdata mutable-sek-fdata)
(define core-mutable-sek-fdata-set! set-mutable-sek-fdata!)
(define core-mutable-sek-fhead mutable-sek-fhead)
(define core-mutable-sek-fhead-set! set-mutable-sek-fhead!)
(define core-mutable-sek-fsize mutable-sek-fsize)
(define core-mutable-sek-fsize-set! set-mutable-sek-fsize!)
(define core-mutable-sek-fshared? mutable-sek-fshared?)
(define core-mutable-sek-fshared?-set! set-mutable-sek-fshared?!)
(define core-mutable-sek-fsupport mutable-sek-fsupport)
(define core-mutable-sek-fsupport-set! set-mutable-sek-fsupport!)
(define core-mutable-sek-ifront mutable-sek-ifront)
(define core-mutable-sek-ifront-set! set-mutable-sek-ifront!)
(define core-mutable-sek-middle mutable-sek-middle)
(define core-mutable-sek-middle-set! set-mutable-sek-middle!)
(define core-mutable-sek-iback mutable-sek-iback)
(define core-mutable-sek-iback-set! set-mutable-sek-iback!)
(define core-mutable-sek-bdata mutable-sek-bdata)
(define core-mutable-sek-bdata-set! set-mutable-sek-bdata!)
(define core-mutable-sek-bhead mutable-sek-bhead)
(define core-mutable-sek-bhead-set! set-mutable-sek-bhead!)
(define core-mutable-sek-bsize mutable-sek-bsize)
(define core-mutable-sek-bsize-set! set-mutable-sek-bsize!)
(define core-mutable-sek-bshared? mutable-sek-bshared?)
(define core-mutable-sek-bshared?-set! set-mutable-sek-bshared?!)
(define core-mutable-sek-bsupport mutable-sek-bsupport)
(define core-mutable-sek-bsupport-set! set-mutable-sek-bsupport!)
(define core-mutable-sek? mutable-sek?)

(define core-sek-empty (make-core-sek sek-the-empty))

(define (sek-wrap root) (if (eq? root sek-the-empty) core-sek-empty (make-core-sek root)))

;; ---------------------------------------------------------------------
;; support / chunk primitives

(define (sek-pack head size) (fxior (fxsll head 16) size))
(define (sek-range-head r) (fxsrl r 16))
(define (sek-range-size r) (fxand r #xFFFF))
(define (sek-wrap+ i cap) (if (fx>= i cap) (fx- i cap) i))
(define (sek-wrap- i cap) (if (fx< i 0) (fx+ i cap) i))

(define sek-empty-chunk (make-sek-chunk (make-sek-support (vector) 0) (vector) 0 0 sek-none 0))

(define (sek-own id) (or id sek-none))
(define-syntax sek-item-weight
  (syntax-rules ()
    [(_ x d) (let ([x* x]) (if (fx= d 0) 1 (sek-chunk-weight x*)))]))
(define (sek-chunk-empty? c) (fx= 0 (sek-chunk-vsize c)))
(define (sek-chunk-full? c d) (fx= (sek-chunk-vsize c) (sek-depth-cap d)))
(define (sek-chunk-length c) (sek-chunk-vsize c))

;; macros, not procedures: with the type check, cp0 no longer inlines them
(define-syntax sek-chunk-ref
  (syntax-rules ()
    [(_ c i) (let ([c* c] [i* i])
               (if (sek-chunk? c*)
                   (sek-ring-ref (sek-chunk-data* c*) (fx+ (sek-chunk-vhead* c*) i*))
                   (pariah (sek-concurrent-modification))))]))

(define (sek-chunk-first c) (sek-chunk-ref c 0))
(define (sek-chunk-last c) (sek-chunk-ref c (fx- (sek-chunk-vsize c) 1)))

;; copy n slots of the circular region (data, h) into dest at `at`
(define (sek-copy-view! data h n cap dest at)
  (cond
    [(fx= n 0) (void)]
    ;; h and n come from fields that a race can tear; report that, not
    ;; the vector-copy! range error
    [(not (and (fx> n 0) (fx<= n cap) (fx>= h 0) (fx< h cap)
               (fx>= at 0) (fx<= (fx+ at n) (#%vector-length dest))))
     (pariah (sek-concurrent-modification))]
    [(fx<= (fx+ h n) cap) (vector-copy! dest at data h (fx+ h n))]
    [else
     (let ([k (fx- cap h)])
       (vector-copy! dest at data h cap)
       (vector-copy! dest (fx+ at k) data 0 (fx- n k)))]))

;; fresh owned copy of a chunk: whole-vector copy when the capacity
;; matches (head kept; slots outside the view are not cleared, since the
;; original support keeps those values alive anyway), else a new vector
(define (sek-fresh-from c d id)
  (let ([n (sek-chunk-vsize c)]
        [h (sek-chunk-vhead c)]
        [data (sek-chunk-data c)]
        [cap (sek-depth-cap d)])
    (cond
      [(fx= (#%vector-length data) cap)
       (let ([data* (vector-copy data)])
         (make-sek-chunk (make-sek-support data* (sek-pack h n)) data* h n (sek-own id)
                         (sek-chunk-weight c)))]
      [else
       (let ([data* (#%make-vector cap #f)])
         (sek-copy-view! data h n (#%vector-length data) data* 0)
         (make-sek-chunk (make-sek-support data* (sek-pack 0 n)) data* 0 n (sek-own id)
                         (sek-chunk-weight c)))])))

(define (sek-chunk-singleton id x w d)
  (let ([data (#%make-vector (sek-depth-cap d) #f)])
    (sek-vset! data 0 x)
    (make-sek-chunk (make-sek-support data (sek-pack 0 1)) data 0 1 (sek-own id) w)))

;; fresh chunk from items[s, e) (items of depth d)
(define (sek-chunk-of-items id items s e d)
  (let* ([n (fx- e s)]
         [data (#%make-vector (sek-depth-cap d) #f)])
    (vector-copy! data 0 items s e)
    (let ([w (if (fx= d 0)
                 n
                 (let loop ([i s] [w 0])
                   (if (fx< i e) (loop (fx+ i 1) (fx+ w (sek-chunk-weight (sek-vref items i)))) w)))])
      (make-sek-chunk (make-sek-support data (sek-pack 0 n)) data 0 n (sek-own id) w))))

(define (sek-chunk-of-list id items w d)
  (let ([data (#%make-vector (sek-depth-cap d) #f)])
    (let loop ([items items] [i 0])
      (cond
        [(null? items)
         (make-sek-chunk (make-sek-support data (sek-pack 0 i)) data 0 i (sek-own id) w)]
        [else (sek-vset! data i (car items)) (loop (cdr items) (fx+ i 1))]))))

;; --- push ---

(define (sek-owned-push-back! c x w)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let* ([s (sek-chunk-support* c)]
         [h (sek-chunk-vhead* c)]
         [n (sek-chunk-vsize* c)])
    (sek-ring-set! (sek-chunk-data* c) (fx+ h n) x)
    (sek-support-range-set! s (sek-pack h (fx+ n 1)))
    (sek-chunk-vsize-set!* c (fx+ n 1))
    (sek-chunk-weight-set!* c (fx+ (sek-chunk-weight* c) w))
    c))

(define (sek-owned-push-front! c x w)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let* ([s (sek-chunk-support* c)]
         [data (sek-chunk-data* c)]
         [cap (#3%vector-length data)]
         [h0 (fx- (sek-chunk-vhead* c) 1)]
         [h (if (fx< h0 0) (fx+ h0 cap) h0)]
         [n (sek-chunk-vsize* c)])
    (sek-vset! data h x)
    (sek-support-range-set! s (sek-pack h (fx+ n 1)))
    (sek-chunk-vhead-set!* c h)
    (sek-chunk-vsize-set!* c (fx+ n 1))
    (sek-chunk-weight-set!* c (fx+ (sek-chunk-weight* c) w))
    c))

;; shared chunk: claim the slot with a CAS when aligned, else copy
(define (sek-persistent-push-back id c x w d)
  (let* ([s (sek-chunk-support c)]
         [data (sek-chunk-data c)]
         [cap (#%vector-length data)]
         [h (sek-chunk-vhead c)]
         [n (sek-chunk-vsize c)]
         [back (sek-wrap+ (fx+ h n) cap)])
    (let retry ()
      (let* ([r (sek-support-range s)]
             [rh (sek-range-head r)]
             [rn (sek-range-size r)])
        (cond
          [(and (fx< rn cap) (fx= back (sek-wrap+ (fx+ rh rn) cap)))
           (cond
             [(sek-support-cas! s r (sek-pack rh (fx+ rn 1)))
              (sek-vset! data back x)
              (make-sek-chunk s data h (fx+ n 1) sek-none (fx+ (sek-chunk-weight c) w))]
             [else (retry)])]
          [else (sek-owned-push-back! (sek-fresh-from c d id) x w)])))))

(define (sek-persistent-push-front id c x w d)
  (let* ([s (sek-chunk-support c)]
         [data (sek-chunk-data c)]
         [cap (#%vector-length data)]
         [h (sek-chunk-vhead c)]
         [n (sek-chunk-vsize c)])
    (let retry ()
      (let* ([r (sek-support-range s)]
             [rh (sek-range-head r)]
             [rn (sek-range-size r)])
        (cond
          [(and (fx< rn cap) (fx= h rh))
           (let ([h* (sek-wrap- (fx- rh 1) cap)])
             (cond
               [(sek-support-cas! s r (sek-pack h* (fx+ rn 1)))
                (sek-vset! data h* x)
                (make-sek-chunk s data h* (fx+ n 1) sek-none (fx+ (sek-chunk-weight c) w))]
               [else (retry)]))]
          [else (sek-owned-push-front! (sek-fresh-from c d id) x w)])))))

(define (sek-chunk-push-back id c x w d)
  (if (eq? (sek-chunk-owner c) id)
      (sek-owned-push-back! c x w)
      (sek-persistent-push-back id c x w d)))

(define (sek-chunk-push-front id c x w d)
  (if (eq? (sek-chunk-owner c) id)
      (sek-owned-push-front! c x w)
      (sek-persistent-push-front id c x w d)))

;; --- pop: (values x c') ---

(define (sek-chunk-pop-front id c d)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let* ([data (sek-chunk-data* c)]
         [h (sek-chunk-vhead* c)]
         ;; nonempty, unless another thread popped (size read once)
         [n (let ([n (sek-chunk-vsize* c)]) (if (fx> n 0) n (pariah (sek-concurrent-modification))))]
         [x (sek-vref data h)])
    (cond
      [(eq? (sek-chunk-owner* c) id)
       (sek-vset! data h #f)
       (let ([h* (sek-wrap+ (fx+ h 1) (#3%vector-length data))])
         (sek-support-range-set! (sek-chunk-support* c) (sek-pack h* (fx- n 1)))
         (sek-chunk-vhead-set!* c h*)
         (sek-chunk-vsize-set!* c (fx- n 1))
         (sek-chunk-weight-set!* c (fx- (sek-chunk-weight* c) (sek-item-weight x d)))
         (values x c))]
      [(fx= n 1) (values x sek-empty-chunk)]
      [else
       (values x (make-sek-chunk (sek-chunk-support* c) data (sek-wrap+ (fx+ h 1) (sek-depth-cap d))
                                 (fx- n 1) sek-none
                                 (fx- (sek-chunk-weight* c) (sek-item-weight x d))))])))

(define (sek-chunk-pop-back id c d)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let* ([data (sek-chunk-data* c)]
         [h (sek-chunk-vhead* c)]
         ;; nonempty, unless another thread popped (size read once)
         [n (let ([n (sek-chunk-vsize* c)]) (if (fx> n 0) n (pariah (sek-concurrent-modification))))]
         [i (sek-wrap+ (fx+ h (fx- n 1)) (sek-depth-cap d))]
         [x (sek-vref data i)])
    (cond
      [(eq? (sek-chunk-owner* c) id)
       (sek-vset! data i #f)
       (sek-support-range-set! (sek-chunk-support* c) (sek-pack h (fx- n 1)))
       (sek-chunk-vsize-set!* c (fx- n 1))
       (sek-chunk-weight-set!* c (fx- (sek-chunk-weight* c) (sek-item-weight x d)))
       (values x c)]
      [(fx= n 1) (values x sek-empty-chunk)]
      [else
       (values x (make-sek-chunk (sek-chunk-support* c) data h (fx- n 1) sek-none
                                 (fx- (sek-chunk-weight* c) (sek-item-weight x d))))])))

;; --- set ---

(define (sek-chunk-set id c i x d)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let* ([old (sek-chunk-ref c i)]
         [dw (fx- (sek-item-weight x d) (sek-item-weight old d))])
    (cond
      [(eq? (sek-chunk-owner* c) id)
       (sek-ring-set! (sek-chunk-data* c) (fx+ (sek-chunk-vhead* c) i) x)
       (sek-chunk-weight-set!* c (fx+ (sek-chunk-weight* c) dw))
       c]
      ;; writing back the same value: nothing to copy (reference's set_shared)
      [(and (eq? x old) (fx= dw 0)) c]
      [else
       (let* ([data (sek-chunk-data* c)]
              [n (sek-chunk-vsize* c)]
              [h (sek-chunk-vhead* c)]
              [cap (#3%vector-length data)])
         (cond
           [(fx= cap (sek-depth-cap d))
            (let* ([j (fx+ h i)]
                   [data* (sek-vset/copy data (if (fx>= j cap) (fx- j cap) j) x)])
              (make-sek-chunk (make-sek-support data* (sek-pack h n)) data* h n (sek-own id)
                              (fx+ (sek-chunk-weight* c) dw)))]
           [else
            (let* ([c* (sek-fresh-from c d id)]
                   [d* (sek-chunk-data c*)]
                   [j (fx+ (sek-chunk-vhead c*) i)]
                   [cap* (#3%vector-length d*)])
              (sek-vset! d* (if (fx>= j cap*) (fx- j cap*) j) x)
              (sek-chunk-weight-set! c* (fx+ (sek-chunk-weight* c) dw))
              c*)]))])))

;; --- weighted lookup (d >= 1): (values item-index offset) ---

(define (sek-chunk-locate c i d)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let ([n (sek-chunk-vsize* c)]
        [sh (sek-vref sek-maxw-shift d)])
    (cond
      [(fx= (sek-chunk-weight* c) (fxsll n sh))
       (values (fxsrl i sh) (fxand i (fx- (fxsll 1 sh) 1)))]
      [else
       ;; q is bounded: once vhead + q reaches twice the capacity the
       ;; slot read fails
       (let ([data (sek-chunk-data* c)])
         (let loop ([q 0] [i i])
           (let ([w (sek-chunk-weight (sek-ring-ref data (fx+ (sek-chunk-vhead* c) q)))])
             (if (fx< i w)
                 (values q i)
                 (loop (fx+ q 1) (fx- i w))))))])))

;; atom at weighted index i under chunk c of depth d
(define (sek-chunk-descend c i d)
  (let loop ([c c] [i i] [d d])
    (cond
      [(not (sek-chunk? c)) (pariah (sek-concurrent-modification))]
      [(fx= d 0) (sek-ring-ref (sek-chunk-data* c) (fx+ (sek-chunk-vhead* c) i))]
      [else
       (let ([sh (sek-vref sek-maxw-shift d)])
         (cond
           [(fx= (sek-chunk-weight* c) (fxsll (sek-chunk-vsize* c) sh))
            (loop (sek-ring-ref (sek-chunk-data* c) (fx+ (sek-chunk-vhead* c) (fxsrl i sh)))
                  (fxand i (fx- (fxsll 1 sh) 1)) (fx- d 1))]
           [else
            (let-values ([(q j) (sek-chunk-locate c i d)])
              (loop (sek-chunk-ref c q) j (fx- d 1)))]))])))

;; replace the atom at weighted index i; eq? result when done in place
(define (sek-chunk-descend-set id c i x d)
  (cond
    [(fx= d 0) (sek-chunk-set id c i x 0)]
    [else
     (let-values ([(q j) (sek-chunk-locate c i d)])
       (let* ([sub (sek-chunk-ref c q)]
              [sub* (sek-chunk-descend-set id sub j x (fx- d 1))])
         (if (eq? sub sub*) c (sek-chunk-set id c q sub* d))))]))

;; --- views, split, append, fuse ---

;; a view sharing the support; reads only the chunk record (no cold objects)
(define (sek-chunk-view c start len w d)
  (unless (and (fx>= start 0) (fx>= len 0) (fx<= (fx+ start len) (sek-chunk-vsize c)))
    (pariah (sek-concurrent-modification)))
  (if (fx= len 0)
      sek-empty-chunk
      (make-sek-chunk (sek-chunk-support c) (sek-chunk-data c)
                      (sek-wrap+ (fx+ (sek-chunk-vhead c) start) (sek-depth-cap d))
                      len sek-none w)))

;; (values c1 e c2): items before the one holding weighted index i, that item, the rest
(define (sek-chunk-split3 c i d)
  (let ([n (sek-chunk-vsize c)])
    (cond
      [(fx= d 0)
       (values (sek-chunk-view c 0 i i d)
               (sek-chunk-ref c i)
               (sek-chunk-view c (fx+ i 1) (fx- n (fx+ i 1)) (fx- n (fx+ i 1)) d))]
      [else
       (let-values ([(q j) (sek-chunk-locate c i d)])
         (let* ([e (sek-chunk-ref c q)]
                [w1 (fx- i j)])
           (values (sek-chunk-view c 0 q w1 d)
                   e
                   (sek-chunk-view c (fx+ q 1) (fx- n (fx+ q 1))
                                   (fx- (sek-chunk-weight c) (fx+ w1 (sek-chunk-weight e))) d))))])))

;; depth 0 only: [0, i) and [i, n)
(define (sek-chunk-split2 c i)
  (let ([n (sek-chunk-vsize c)])
    (values (sek-chunk-view c 0 i i 0)
            (sek-chunk-view c i (fx- n i) (fx- n i) 0))))

(define (sek-chunk-append id a b d)
  (let* ([na (sek-chunk-vsize a)]
         [nb (sek-chunk-vsize b)]
         [cap (sek-depth-cap d)]
         [adata (sek-chunk-data a)]
         [data (cond
                 [(and (fx= (sek-chunk-vhead a) 0) (fx= (#%vector-length adata) cap))
                  (let ([v (vector-copy adata)])
                    (let loop ([q (fx+ na nb)])
                      (when (fx< q cap) (sek-vset! v q #f) (loop (fx+ q 1))))
                    v)]
                 [else
                  (let ([v (#%make-vector cap #f)])
                    (sek-copy-view! adata (sek-chunk-vhead a) na (#%vector-length adata) v 0)
                    v)])])
    (sek-copy-view! (sek-chunk-data b) (sek-chunk-vhead b) nb (#%vector-length (sek-chunk-data b)) data na)
    (make-sek-chunk (make-sek-support data (sek-pack 0 (fx+ na nb))) data 0 (fx+ na nb) (sek-own id)
                    (fx+ (sek-chunk-weight a) (sek-chunk-weight b)))))

;; greedy left-to-right fusion; afterwards adjacent results sum to more than cap
(define (sek-chunk-fuse-list id cs d)
  (let ([cap (sek-depth-cap d)])
    (if (null? cs)
        '()
        (let loop ([acc (car cs)] [cs (cdr cs)] [out '()])
          (cond
            [(null? cs) (reverse (cons acc out))]
            [(fx<= (fx+ (sek-chunk-vsize acc) (sek-chunk-vsize (car cs))) cap)
             (loop (sek-chunk-append id acc (car cs) d) (cdr cs) out)]
            [else (loop (car cs) (cdr cs) (cons acc out))])))))

(define (sek-chunk-for-each c proc)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let ([n (sek-chunk-vsize* c)]
        [data (sek-chunk-data* c)])
    (let loop ([q 0])
      (when (fx< q n)
        (proc (sek-ring-ref data (fx+ (sek-chunk-vhead* c) q)))
        (loop (fx+ q 1))))))

(define (sek-chunk-fold c proc acc)
  (unless (sek-chunk? c) (pariah (sek-concurrent-modification)))
  (let ([n (sek-chunk-vsize* c)]
        [data (sek-chunk-data* c)])
    (let loop ([q 0] [acc acc])
      (if (fx< q n)
          (loop (fx+ q 1) (proc (sek-ring-ref data (fx+ (sek-chunk-vhead* c) q)) acc))
          acc))))

;; 1 or 2 contiguous segments (vector 'seg data start end) of the view
(define (sek-raw-segments data h n)
  (let ([cap (#%vector-length data)])
    (cond
      [(fx= n 0) '()]
      ;; the segments are read without index checks by the cursor
      ;; consumers, so a view torn by a race must not reach them
      [(not (and (fx> n 0) (fx<= n cap) (fx>= h 0) (fx< h cap))) (pariah (sek-concurrent-modification))]
      [(fx<= (fx+ h n) cap) (list (vector 'seg data h (fx+ h n)))]
      [else (list (vector 'seg data h cap)
                  (vector 'seg data 0 (fx- n (fx- cap h))))])))

(define (sek-chunk-segments c)
  (sek-raw-segments (sek-chunk-data c) (sek-chunk-vhead c) (sek-chunk-vsize c)))

;; ---------------------------------------------------------------------
;; persistent tree

(define (sek-tree-weight t) (if (eq? t sek-the-empty) 0 (sek-level-weight t)))

(define (sek-mk-level f m b)
  (let ([w (fx+ (sek-chunk-weight f) (fx+ (sek-tree-weight m) (sek-chunk-weight b)))])
    (if (fx= w 0) sek-the-empty (make-sek-level w f m b))))

(define (sek-tree-push-front id t x w d)
  (cond
    [(eq? t sek-the-empty)
     (make-sek-level w (sek-chunk-singleton id x w d) sek-the-empty sek-empty-chunk)]
    [else
     (let* ([f (sek-level-front t)]
            [m (sek-level-middle t)]
            [b (sek-level-back t)]
            [wt (fx+ (sek-level-weight t) w)])
       (cond
         [(not (sek-chunk-full? f d))
          (make-sek-level wt (sek-chunk-push-front id f x w d) m b)]
         [(sek-chunk-empty? b)                 ; then m is empty
          (make-sek-level wt (sek-chunk-singleton id x w d) m f)]
         [else
          (make-sek-level wt (sek-chunk-singleton id x w d)
                          (sek-tree-push-front id m f (sek-chunk-weight f) (fx+ d 1))
                          b)]))]))

(define (sek-tree-push-back id t x w d)
  (cond
    [(eq? t sek-the-empty)
     (make-sek-level w sek-empty-chunk sek-the-empty (sek-chunk-singleton id x w d))]
    [else
     (let* ([f (sek-level-front t)]
            [m (sek-level-middle t)]
            [b (sek-level-back t)]
            [wt (fx+ (sek-level-weight t) w)])
       (cond
         [(not (sek-chunk-full? b d))
          (make-sek-level wt f m (sek-chunk-push-back id b x w d))]
         [(sek-chunk-empty? f)
          (make-sek-level wt b m (sek-chunk-singleton id x w d))]
         [else
          (make-sek-level wt f
                          (sek-tree-push-back id m b (sek-chunk-weight b) (fx+ d 1))
                          (sek-chunk-singleton id x w d))]))]))

;; (values x t'), t nonempty
(define (sek-tree-pop-front id t d)
  (let ([f (sek-level-front t)]
        [m (sek-level-middle t)]
        [b (sek-level-back t)]
        [wt (sek-level-weight t)])
    (cond
      [(sek-chunk-empty? f)
       (let-values ([(x b*) (sek-chunk-pop-front id b d)])
         (let ([w* (fx- wt (sek-item-weight x d))])
           (values x (if (fx= w* 0) sek-the-empty (make-sek-level w* f m b*)))))]
      [else
       (let-values ([(x f*) (sek-chunk-pop-front id f d)])
         (let ([w* (fx- wt (sek-item-weight x d))])
           (cond
             [(fx= w* 0) (values x sek-the-empty)]
             [(and (sek-chunk-empty? f*) (not (eq? m sek-the-empty)))
              (let-values ([(f** m*) (sek-tree-pop-front id m (fx+ d 1))])
                (values x (make-sek-level w* f** m* b)))]
             [else (values x (make-sek-level w* f* m b))])))])))

(define (sek-tree-pop-back id t d)
  (let ([f (sek-level-front t)]
        [m (sek-level-middle t)]
        [b (sek-level-back t)]
        [wt (sek-level-weight t)])
    (cond
      [(sek-chunk-empty? b)
       (let-values ([(x f*) (sek-chunk-pop-back id f d)])
         (let ([w* (fx- wt (sek-item-weight x d))])
           (values x (if (fx= w* 0) sek-the-empty (make-sek-level w* f* m b)))))]
      [else
       (let-values ([(x b*) (sek-chunk-pop-back id b d)])
         (let ([w* (fx- wt (sek-item-weight x d))])
           (cond
             [(fx= w* 0) (values x sek-the-empty)]
             [(and (sek-chunk-empty? b*) (not (eq? m sek-the-empty)))
              (let-values ([(b** m*) (sek-tree-pop-back id m (fx+ d 1))])
                (values x (make-sek-level w* f m* b**)))]
             [else (values x (make-sek-level w* f m b*))])))])))

(define (sek-tree-first t)
  (let ([f (sek-level-front t)])
    (if (sek-chunk-empty? f) (sek-chunk-first (sek-level-back t)) (sek-chunk-first f))))

(define (sek-tree-last t)
  (let ([b (sek-level-back t)])
    (if (sek-chunk-empty? b) (sek-chunk-last (sek-level-front t)) (sek-chunk-last b))))

;; replace the first/last item (O(K)); no level rebuild when the chunk is
;; unchanged, which means the same chunk record with the same weight: an
;; owned chunk is updated in place, and at depth >= 1 the new item can have
;; a different weight, so the level's cached weight has to be recomputed
(define (sek-update-front id t e d)
  (let ([f (sek-level-front t)] [m (sek-level-middle t)] [b (sek-level-back t)])
    (cond
      [(sek-chunk-empty? f)
       (let* ([w0 (sek-chunk-weight b)] [b* (sek-chunk-set id b 0 e d)])
         (if (and (eq? b b*) (fx= w0 (sek-chunk-weight b*))) t (sek-mk-level f m b*)))]
      [else
       (let* ([w0 (sek-chunk-weight f)] [f* (sek-chunk-set id f 0 e d)])
         (if (and (eq? f f*) (fx= w0 (sek-chunk-weight f*))) t (sek-mk-level f* m b)))])))

(define (sek-update-back id t e d)
  (let ([f (sek-level-front t)] [m (sek-level-middle t)] [b (sek-level-back t)])
    (cond
      [(sek-chunk-empty? b)
       (let* ([w0 (sek-chunk-weight f)] [f* (sek-chunk-set id f (fx- (sek-chunk-length f) 1) e d)])
         (if (and (eq? f f*) (fx= w0 (sek-chunk-weight f*))) t (sek-mk-level f* m b)))]
      [else
       (let* ([w0 (sek-chunk-weight b)] [b* (sek-chunk-set id b (fx- (sek-chunk-length b) 1) e d)])
         (if (and (eq? b b*) (fx= w0 (sek-chunk-weight b*))) t (sek-mk-level f m b*)))])))

(define (sek-populate-front id t d)
  (cond
    [(eq? t sek-the-empty) t]
    [else
     (let ([f (sek-level-front t)] [m (sek-level-middle t)])
       (cond
         [(and (sek-chunk-empty? f) (not (eq? m sek-the-empty)))
          (let-values ([(f* m*) (sek-tree-pop-front id m (fx+ d 1))])
            (sek-mk-level f* m* (sek-level-back t)))]
         [else t]))]))

(define (sek-populate-back id t d)
  (cond
    [(eq? t sek-the-empty) t]
    [else
     (let ([b (sek-level-back t)] [m (sek-level-middle t)])
       (cond
         [(and (sek-chunk-empty? b) (not (eq? m sek-the-empty)))
          (let-values ([(b* m*) (sek-tree-pop-back id m (fx+ d 1))])
            (sek-mk-level (sek-level-front t) m* b*))]
         [else t]))]))

;; leaf chunks (d = 0) are indexed here without the call into
;; sek-chunk-descend, which matters for short sequences
(define-syntax sek-descend
  (syntax-rules ()
    [(_ c i d) (let ([c* c] [i* i] [d* d])
                 (if (fx= d* 0) (sek-chunk-ref c* i*) (sek-chunk-descend c* i* d*)))]))

(define (sek-tree-ref t i d)
  (let loop ([t t] [i i] [d d])
    (let* ([f (sek-level-front t)]
           [wf (sek-chunk-weight f)]
           [m (sek-level-middle t)])
      (cond
        [(eq? m sek-the-empty)
         (if (fx< i wf)
             (sek-descend f i d)
             (sek-descend (sek-level-back t) (fx- i wf) d))]
        [(fx< i wf) (sek-descend f i d)]
        [else
         (let ([i* (fx- i wf)]
               [wm (sek-level-weight m)])
           (if (fx< i* wm)
               (loop m i* (fx+ d 1))
               (sek-descend (sek-level-back t) (fx- i* wm) d)))]))))

(define (sek-tree-set id t i x d)
  (let* ([f (sek-level-front t)]
         [m (sek-level-middle t)]
         [b (sek-level-back t)]
         [wf (sek-chunk-weight f)])
    (cond
      [(fx< i wf)
       (let ([f* (sek-chunk-descend-set id f i x d)])
         (if (eq? f f*) t (make-sek-level (sek-level-weight t) f* m b)))]
      [else
       (let* ([i* (fx- i wf)]
              [wm (sek-tree-weight m)])
         (cond
           [(fx< i* wm)
            (let ([m* (sek-tree-set id m i* x (fx+ d 1))])
              (if (eq? m m*) t (make-sek-level (sek-level-weight t) f m* b)))]
           [else
            (let ([b* (sek-chunk-descend-set id b (fx- i* wm) x d)])
              (if (eq? b b*) t (make-sek-level (sek-level-weight t) f m b*)))]))])))

;; three-way split at weighted index i (0 <= i < weight): (values t1 e t2)
(define (sek-tree-split3 id t i d)
  (let* ([f (sek-level-front t)]
         [m (sek-level-middle t)]
         [b (sek-level-back t)]
         [wf (sek-chunk-weight f)]
         [wm (sek-tree-weight m)])
    (cond
      [(fx< i wf)
       (let-values ([(c1 e c2) (sek-chunk-split3 f i d)])
         (values (sek-mk-level c1 sek-the-empty sek-empty-chunk)
                 e
                 (sek-populate-front id (sek-mk-level c2 m b) d)))]
      [(fx>= i (fx+ wf wm))
       (let-values ([(c1 e c2) (sek-chunk-split3 b (fx- i (fx+ wf wm)) d)])
         (values (sek-populate-back id (sek-mk-level f m c1) d)
                 e
                 (sek-mk-level c2 sek-the-empty sek-empty-chunk)))]
      [else
       (let-values ([(m1 c m2) (sek-tree-split3 id m (fx- i wf) (fx+ d 1))])
         (let-values ([(c1 e c2) (sek-chunk-split3 c (fx- i (fx+ wf (sek-tree-weight m1))) d)])
           (values (sek-populate-back id (sek-mk-level f m1 c1) d)
                   e
                   (sek-populate-front id (sek-mk-level c2 m2 b) d))))])))

;; two-way split at the top level: t1 has weight i; the boundary element stays in t2
(define (sek-tree-split id t i d)
  (cond
    [(fx= i 0) (values sek-the-empty t)]
    [(fx= i (sek-tree-weight t)) (values t sek-the-empty)]
    ;; the caller checked i against a length read before another
    ;; thread shrank the sequence (also keeps level accessors off the
    ;; empty tree, which has no fields)
    [(or (eq? t sek-the-empty) (fx< i 0) (fx> i (sek-level-weight t))) (pariah (sek-concurrent-modification))]
    [else
     (let* ([f (sek-level-front t)]
            [m (sek-level-middle t)]
            [b (sek-level-back t)]
            [wf (sek-chunk-weight f)]
            [wm (sek-tree-weight m)])
       (cond
         [(fx< i wf)
          (let-values ([(c1 c2) (sek-chunk-split2 f i)])
            (values (sek-mk-level c1 sek-the-empty sek-empty-chunk)
                    (sek-populate-front id (sek-mk-level c2 m b) d)))]
         [(fx>= i (fx+ wf wm))
          (let-values ([(c1 c2) (sek-chunk-split2 b (fx- i (fx+ wf wm)))])
            (values (sek-populate-back id (sek-mk-level f m c1) d)
                    (sek-mk-level c2 sek-the-empty sek-empty-chunk)))]
         [else
          (let-values ([(m1 c m2) (sek-tree-split3 id m (fx- i wf) (fx+ d 1))])
            (let-values ([(c1 c2) (sek-chunk-split2 c (fx- i (fx+ wf (sek-tree-weight m1))))])
              (values (sek-populate-back id (sek-mk-level f m1 c1) d)
                      (sek-populate-front id (sek-mk-level c2 m2 b) d))))]))]))

;; --- concat / merge ---

(define (sek-nonempty-chunks cs)
  (cond
    [(null? cs) '()]
    [(sek-chunk-empty? (car cs)) (sek-nonempty-chunks (cdr cs))]
    [else (cons (car cs) (sek-nonempty-chunks (cdr cs)))]))

(define (sek-tree-concat id t1 t2 d)
  (cond
    [(eq? t1 sek-the-empty) t2]
    [(eq? t2 sek-the-empty) t1]
    [else
     (let ([f1 (sek-level-front t1)] [b1 (sek-level-back t1)]
           [f2 (sek-level-front t2)] [b2 (sek-level-back t2)])
       ;; make f1 and b2 nonempty (the swapped side's middle is empty)
       (let-values ([(f1* b1*) (if (sek-chunk-empty? f1) (values b1 f1) (values f1 b1))]
                    [(f2* b2*) (if (sek-chunk-empty? b2) (values b2 f2) (values f2 b2))])
         (let ([m (sek-merge id (sek-level-middle t1) (sek-nonempty-chunks (list b1* f2*))
                             (sek-level-middle t2) (fx+ d 1))])
           (sek-mk-level f1* m b2*))))]))

(define (sek-no-fusion? L cap)
  (let loop ([L L])
    (cond
      [(or (null? L) (null? (cdr L))) #t]
      [(fx> (fx+ (sek-chunk-length (car L)) (sek-chunk-length (cadr L))) cap) (loop (cdr L))]
      [else #f])))

(define (sek-last-of L) (if (null? (cdr L)) (car L) (sek-last-of (cdr L))))

(define (sek-split-last xs)
  (let loop ([xs xs] [acc '()])
    (if (null? (cdr xs))
        (values (reverse acc) (car xs))
        (loop (cdr xs) (cons (car xs) acc)))))

(define (sek-sum-weights items d)
  (let loop ([items items] [w 0])
    (if (null? items) w (loop (cdr items) (fx+ w (sek-item-weight (car items) d))))))

(define (sek-take-up-to xs n)
  (let loop ([xs xs] [n n] [acc '()])
    (if (or (null? xs) (fx= n 0))
        (values (reverse acc) xs)
        (loop (cdr xs) (fx- n 1) (cons (car xs) acc)))))

(define (sek-push-all-back id t items d)
  (let loop ([t t] [items items])
    (if (null? items)
        t
        (loop (sek-tree-push-back id t (car items) (sek-item-weight (car items) d) d) (cdr items)))))

(define (sek-push-all-front id t items d)
  (let loop ([t t] [items (reverse items)])
    (if (null? items)
        t
        (loop (sek-tree-push-front id t (car items) (sek-item-weight (car items) d) d) (cdr items)))))

(define (sek-fill-back id c items d)
  (let loop ([c c] [items items])
    (cond
      [(or (null? items) (sek-chunk-full? c d)) (values c items)]
      [else (loop (sek-chunk-push-back id c (car items) (sek-item-weight (car items) d) d) (cdr items))])))

(define (sek-fill-front id c rev-items d)
  (let loop ([c c] [items rev-items])
    (cond
      [(or (null? items) (sek-chunk-full? c d)) (values c (reverse items))]
      [else (loop (sek-chunk-push-front id c (car items) (sek-item-weight (car items) d) d) (cdr items))])))

(define (sek-pack-fresh id items d)
  (let ([cap (sek-depth-cap d)])
    (let loop ([items items])
      (cond
        [(null? items) '()]
        [else
         (let-values ([(now later) (sek-take-up-to items cap)])
           (cons (sek-chunk-of-list id now (sek-sum-weights now d) d) (loop later)))]))))

;; merge: trees m1, m2 at depth d (items = depth d-1 chunks) and a list L
;; (at most 4 nonempty chunks) -> tree for m1 ; L ; m2 with the density invariant
(define (sek-merge id m1 L m2 d)
  (let ([dd (fx- d 1)])
    (cond
      [(and (eq? m1 sek-the-empty) (eq? m2 sek-the-empty))
       (sek-push-all-back id sek-the-empty (sek-chunk-fuse-list id L dd) d)]
      [(eq? m1 sek-the-empty)
       (let* ([q (sek-tree-first m2)]
              [L* (sek-chunk-fuse-list id (append L (list q)) dd)])
         (let-values ([(init last) (sek-split-last L*)])
           (sek-push-all-front id (sek-update-front id m2 last d) init d)))]
      [(eq? m2 sek-the-empty)
       (let* ([p (sek-tree-last m1)]
              [L* (sek-chunk-fuse-list id (cons p L) dd)])
         (sek-push-all-back id (sek-update-back id m1 (car L*) d) (cdr L*) d))]
      [else
       (let ([p (sek-tree-last m1)]
             [q (sek-tree-first m2)]
             [cap (sek-depth-cap dd)])
         (cond
           ;; the usual case: nothing at the seam can fuse, L sinks as it is
           [(and (pair? L)
                 (fx> (fx+ (sek-chunk-length p) (sek-chunk-length (car L))) cap)
                 (sek-no-fusion? L cap)
                 (fx> (fx+ (sek-chunk-length (sek-last-of L)) (sek-chunk-length q)) cap))
            (sek-merge-levels id m1 L m2 d)]
           [else
            (let* ([R (sek-chunk-fuse-list id (cons p (append L (list q))) dd)]
                   [m1* (sek-update-back id m1 (car R) d)])
              (cond
                [(null? (cdr R))
                 (let-values ([(_q m2*) (sek-tree-pop-front id m2 d)])
                   (sek-merge-levels id m1* '() m2* d))]
                [else
                 (let-values ([(mid last) (sek-split-last (cdr R))])
                   (sek-merge-levels id m1* mid (sek-update-front id m2 last d) d))]))]))])))

;; m1 nonempty; L* (at most 4 items) goes between m1 and m2
(define (sek-merge-levels id m1 L* m2 d)
  (cond
    ;; m1 is nonempty unless chunk weights torn by a race summed to 0
    [(eq? m1 sek-the-empty) (pariah (sek-concurrent-modification))]
    [(eq? m2 sek-the-empty) (sek-push-all-back id m1 L* d)]
    [else
     (let ([F1 (sek-level-front m1)] [B1 (sek-level-back m1)]
           [F2 (sek-level-front m2)] [B2 (sek-level-back m2)])
       (let-values ([(F1* B1*) (if (sek-chunk-empty? F1) (values B1 F1) (values F1 B1))]
                    [(F2* B2*) (if (sek-chunk-empty? B2) (values B2 F2) (values F2 B2))])
         (let*-values ([(B1** rest1) (sek-fill-back id B1* L* d)]
                       [(F2** rest2) (sek-fill-front id F2* (reverse rest1) d)])
           (let* ([fresh (sek-pack-fresh id rest2 d)]
                  [L** (sek-nonempty-chunks (append (list B1**) fresh (list F2**)))])
             (sek-mk-level F1*
                           (sek-merge id (sek-level-middle m1) L** (sek-level-middle m2) (fx+ d 1))
                           B2*)))))]))

;; --- segment cursor ---
;; a cursor is a list of frames: (vector 'seg data start end), (vector 'chunk c i d), (vector 'tree t d)

(define (sek-push-chunk c d todo)
  (cond
    [(sek-chunk-empty? c) todo]
    [(fx= d 0) (append (sek-chunk-segments c) todo)]
    [else (cons (vector 'chunk c 0 d) todo)]))

;; (values data start end cursor') or (values #f 0 0 '())
(define (sek-cursor-next todo)
  (cond
    [(null? todo) (values #f 0 0 '())]
    [else
     (let ([top (car todo)] [rest (cdr todo)])
       (case (sek-vref top 0)
         [(seg) (values (sek-vref top 1) (sek-vref top 2) (sek-vref top 3) rest)]
         [(chunk)
          (let ([c (sek-vref top 1)] [i (sek-vref top 2)] [d (sek-vref top 3)])
            (cond
              ;; fx>=, not fx=: a mutable sequence can shrink the chunk
              ;; in place while a cursor is open, and the slots past
              ;; its view are not chunks
              [(fx>= i (sek-chunk-length c)) (sek-cursor-next rest)]
              [else
               (sek-cursor-next
                (sek-push-chunk (sek-chunk-ref c i) (fx- d 1)
                                (cons (vector 'chunk c (fx+ i 1) d) rest)))]))]
         [else
          (let ([t (sek-vref top 1)] [d (sek-vref top 2)])
            (cond
              [(eq? t sek-the-empty) (sek-cursor-next rest)]
              [else
               (sek-cursor-next
                (sek-push-chunk (sek-level-front t) d
                                (cons (vector 'tree (sek-level-middle t) (fx+ d 1))
                                      (sek-push-chunk (sek-level-back t) d rest))))]))]))]))

(define (sek-tree-for-each t d proc)
  (let loop ([cur (list (vector 'tree t d))])
    (let-values ([(v s e cur*) (sek-cursor-next cur)])
      (when v
        (sek-check-segment v s e)
        (let seg ([i s])
          (when (fx< i e)
            (proc (#3%vector-ref v i))
            (seg (fx+ i 1))))
        (loop cur*)))))

(define (sek-tree-fold t d proc acc)
  (let loop ([cur (list (vector 'tree t d))] [acc acc])
    (let-values ([(v s e cur*) (sek-cursor-next cur)])
      (if v
          (loop cur* (begin
                       (sek-check-segment v s e)
                       (let seg ([i s] [acc acc])
                         (if (fx< i e) (seg (fx+ i 1) (proc (#3%vector-ref v i) acc)) acc))))
          acc))))

;; fold over the items of t (one level down from atoms), for the checker
(define (sek-tree-fold-items t proc acc)
  (cond
    [(eq? t sek-the-empty) acc]
    [else
     (let* ([a1 (sek-chunk-fold (sek-level-front t) proc acc)]
            [a2 (sek-tree-fold-items (sek-level-middle t) (lambda (c acc) (sek-chunk-fold c proc acc)) a1)])
       (sek-chunk-fold (sek-level-back t) proc a2))]))

;; --- invariant checker (tests) ---

(define (sek-chunk-check c d who id)
  (let ([n (sek-chunk-vsize c)]
        [cap (#%vector-length (sek-chunk-data c))])
    (unless (or (eq? c sek-empty-chunk) (fx= cap (sek-depth-cap d)))
      (error who "chunk capacity differs from the depth capacity"))
    (unless (fx<= n cap) (error who "view larger than capacity"))
    (let* ([r (sek-support-range (sek-chunk-support c))]
           [rh (sek-range-head r)]
           [rn (sek-range-size r)])
      (unless (fx= n 0)
        (let ([off (sek-wrap- (fx- (sek-chunk-vhead c) rh) cap)])
          (unless (fx<= (fx+ off n) rn)
            (error who "view outside support range"))))
      (when (and id (eq? (sek-chunk-owner c) id))
        (unless (and (fx= (sek-chunk-vhead c) rh) (fx= n rn))
          (error who "owned chunk whose view differs from its support range"))))
    (let ([w (sek-chunk-fold c (lambda (x acc) (fx+ acc (sek-item-weight x d))) 0)])
      (unless (fx= w (sek-chunk-weight c))
        (error who "chunk weight field disagrees with its items")))
    (when (fx> d 0)
      (sek-chunk-for-each c (lambda (sub) (sek-chunk-check sub (fx- d 1) who id))))
    #t))

(define (sek-tree-check t d who id)
  (cond
    [(eq? t sek-the-empty) #t]
    [else
     (let ([f (sek-level-front t)] [m (sek-level-middle t)] [b (sek-level-back t)])
       (unless (fx> (sek-level-weight t) 0) (error who "level with zero weight"))
       (when (or (sek-chunk-empty? f) (sek-chunk-empty? b))
         (unless (eq? m sek-the-empty) (error who "invariant 1 violated: nonempty middle beside an empty end")))
       (sek-chunk-check f d who id)
       (sek-chunk-check b d who id)
       (unless (fx= (sek-level-weight t)
                    (fx+ (sek-chunk-weight f) (fx+ (sek-tree-weight m) (sek-chunk-weight b))))
         (error who "level weight disagrees with its parts"))
       (sek-tree-check m (fx+ d 1) who id)
       (let ([cap (sek-depth-cap d)])
         (sek-tree-fold-items m
                              (lambda (c prev)
                                (when (fx= 0 (sek-chunk-length c))
                                  (error who "invariant 2 violated: empty middle chunk"))
                                (unless (fx> (fx+ prev (sek-chunk-length c)) cap)
                                  (error who "invariant 3 violated: adjacent middle chunks too small"))
                                (sek-chunk-length c))
                              cap))
       #t)]))

;; ---------------------------------------------------------------------
;; roots: sek-the-empty | short vector | level
;; (inside rumble, vector-copy and vector-copy! have Racket's start/end signature)

(define (sek-root-length r)
  (cond
    [(eq? r sek-the-empty) 0]
    [(#%vector? r) (#%vector-length r)]
    [else (sek-level-weight r)]))

(define (sek-chunk-from-vector id v start end w d)
  (let* ([n (fx- end start)]
         [data (#%make-vector (sek-depth-cap d) #f)])
    (vector-copy! data 0 v start end)
    (make-sek-chunk (make-sek-support data (sek-pack 0 n)) data 0 n (sek-own id) w)))

(define (sek-short->level v)
  (let ([n (#%vector-length v)])
    (make-sek-level n (sek-chunk-from-vector sek-none v 0 n n 0) sek-the-empty sek-empty-chunk)))

(define (sek-root->level r) (if (#%vector? r) (sek-short->level r) r))

(define (sek-level->short t)
  (let ([v (sek-make-vector (sek-level-weight t))])
    (sek-tree-fold t 0 (lambda (x i) (sek-vset! v i x) (fx+ i 1)) 0)
    v))

(define (sek-root-normalize t)
  (cond
    [(eq? t sek-the-empty) t]
    [(#%vector? t) (if (fx= 0 (#%vector-length t)) sek-the-empty t)]
    [(fx<= (sek-level-weight t) sek-short-max) (sek-level->short t)]
    [else t]))

(define (sek-root-push-front r x)
  (cond
    [(eq? r sek-the-empty) (vector x)]
    [(#%vector? r)
     (if (fx< (#%vector-length r) sek-short-max)
         (vector-append (vector x) r)
         (sek-tree-push-front #f (sek-short->level r) x 1 0))]
    [else (sek-tree-push-front #f r x 1 0)]))

(define (sek-root-push-back r x)
  (cond
    [(eq? r sek-the-empty) (vector x)]
    [(#%vector? r)
     (if (fx< (#%vector-length r) sek-short-max)
         (vector-append r (vector x))
         (sek-tree-push-back #f (sek-short->level r) x 1 0))]
    [else (sek-tree-push-back #f r x 1 0)]))

;; nonempty root
(define (sek-root-pop-front r)
  (cond
    [(#%vector? r)
     (let ([n (#%vector-length r)])
       (values (sek-vref r 0) (if (fx= 1 n) sek-the-empty (vector-copy r 1 n))))]
    [else
     (let-values ([(x t) (sek-tree-pop-front #f r 0)])
       (values x (sek-root-normalize t)))]))

(define (sek-root-pop-back r)
  (cond
    [(#%vector? r)
     (let ([n (#%vector-length r)])
       (values (sek-vref r (fx- n 1)) (if (fx= 1 n) sek-the-empty (vector-copy r 0 (fx- n 1)))))]
    [else
     (let-values ([(x t) (sek-tree-pop-back #f r 0)])
       (values x (sek-root-normalize t)))]))

(define (sek-root-first r) (if (#%vector? r) (sek-vref r 0) (sek-tree-first r)))
(define (sek-root-last r) (if (#%vector? r) (sek-vref r (fx- (#%vector-length r) 1)) (sek-tree-last r)))

(define (sek-root-set r i x)
  (if (#%vector? r)
      (sek-vset/copy r i x)
      (sek-tree-set #f r i x 0)))

;; (values left right), left has i elements
(define (sek-root-split r i)
  (cond
    [(eq? r sek-the-empty) (values r r)]
    [(#%vector? r)
     (let ([n (#%vector-length r)])
       (values (if (fx= i 0) sek-the-empty (vector-copy r 0 i))
               (if (fx= i n) sek-the-empty (vector-copy r i n))))]
    [else
     (let-values ([(t1 t2) (sek-tree-split #f r i 0)])
       (values (sek-root-normalize t1) (sek-root-normalize t2)))]))

(define (sek-root-concat r1 r2)
  (cond
    [(eq? r1 sek-the-empty) r2]
    [(eq? r2 sek-the-empty) r1]
    [(and (#%vector? r1) (#%vector? r2)
          (fx<= (fx+ (#%vector-length r1) (#%vector-length r2)) sek-short-max))
     (vector-append r1 r2)]
    [else (sek-tree-concat #f (sek-root->level r1) (sek-root->level r2) 0)]))

;; [s, e)
(define (sek-root-sublist r s e)
  (let ([n (sek-root-length r)])
    (cond
      [(and (fx= s 0) (fx= e n)) r]
      [(fx= s e) sek-the-empty]
      [(#%vector? r) (vector-copy r s e)]
      [else
       (let*-values ([(left rest) (if (fx= s 0) (values sek-the-empty r) (sek-tree-split #f r s 0))]
                     [(mid right) (if (fx= e n) (values rest sek-the-empty) (sek-tree-split #f rest (fx- e s) 0))])
         (sek-root-normalize mid))])))

(define (sek-root-cursor r)
  (cond
    [(eq? r sek-the-empty) '()]
    [(#%vector? r) (list (vector 'seg r 0 (#%vector-length r)))]
    [else (list (vector 'tree r 0))]))

(define (sek-cursor-for-each cur proc)
  (let loop ([cur cur])
    (let-values ([(v s e cur*) (sek-cursor-next cur)])
      (when v
        (sek-check-segment v s e)
        (let seg ([i s])
          (when (fx< i e)
            (proc (#3%vector-ref v i))
            (seg (fx+ i 1))))
        (loop cur*)))))

(define (sek-cursor-fold cur proc acc)
  (let loop ([cur cur] [acc acc])
    (let-values ([(v s e cur*) (sek-cursor-next cur)])
      (if v
          (loop cur* (begin
                       (sek-check-segment v s e)
                       (let seg ([i s] [acc acc])
                         (if (fx< i e) (seg (fx+ i 1) (proc (#3%vector-ref v i) acc)) acc))))
          acc))))

(define (sek-root->vector r)
  (cond
    [(#%vector? r) (vector-copy r)]
    [else
     (let ([v (sek-make-vector (sek-root-length r))])
       (sek-cursor-fold (sek-root-cursor r) (lambda (x i) (sek-vset! v i x) (fx+ i 1)) 0)
       v)]))

(define (sek-root->list r)
  (reverse (sek-cursor-fold (sek-root-cursor r) cons '())))

;; bulk build, bottom-up: leaves copied from v, then grouped 16 at a time
(define (sek-build-level id items w d)
  (let ([k (#%vector-length items)])
    (cond
      [(fx= k 1) (make-sek-level w (sek-vref items 0) sek-the-empty sek-empty-chunk)]
      [else
       (let* ([f (sek-vref items 0)]
              [b (sek-vref items (fx- k 1))]
              [inner (fx- k 2)]
              [m (cond
                   [(fx= inner 0) sek-the-empty]
                   [else
                    (let* ([groups (fxquotient (fx+ inner (fx- sek-node-cap 1)) sek-node-cap)]
                           [nodes (#%make-vector groups #f)])
                      (let loop ([g 0])
                        (when (fx< g groups)
                          (let ([s (fx+ 1 (fx* g sek-node-cap))])
                            (sek-vset! nodes g
                                         (sek-chunk-of-items id items s (fxmin (fx- k 1) (fx+ s sek-node-cap)) (fx+ d 1))))
                          (loop (fx+ g 1))))
                      (sek-build-level id nodes (fx- w (fx+ (sek-chunk-weight f) (sek-chunk-weight b))) (fx+ d 1)))])])
         (make-sek-level w f m b))])))

(define (sek-vector->root v start end)
  (let ([n (fx- end start)])
    (cond
      [(fx= n 0) sek-the-empty]
      [(fx<= n sek-short-max) (vector-copy v start end)]
      [else
       (let* ([id (make-sek-owner)]
              [nleaves (fxquotient (fx+ n (fx- sek-leaf-cap 1)) sek-leaf-cap)]
              [leaves (#%make-vector nleaves #f)])
         (let loop ([k 0])
           (when (fx< k nleaves)
             (let ([s (fx+ start (fx* k sek-leaf-cap))])
               (sek-vset! leaves k (sek-chunk-of-items id v s (fxmin end (fx+ s sek-leaf-cap)) 0)))
             (loop (fx+ k 1))))
         (sek-build-level id leaves n 0))])))

(define (sek-list->root lst)
  (let ([n (length lst)])
    (cond
      [(fx= n 0) sek-the-empty]
      [(fx<= n sek-short-max) (list->vector lst)]
      [else
       (let* ([id (make-sek-owner)]
              [nleaves (fxquotient (fx+ n (fx- sek-leaf-cap 1)) sek-leaf-cap)]
              [leaves (#%make-vector nleaves #f)])
         (let loop ([lst lst] [k 0] [left n])
           (when (fx< k nleaves)
             (let* ([m (fxmin left sek-leaf-cap)]
                    [data (#%make-vector sek-leaf-cap #f)]
                    [rest (let fill ([lst lst] [i 0])
                            (if (fx< i m)
                                (begin (sek-vset! data i (car lst)) (fill (cdr lst) (fx+ i 1)))
                                lst))])
               (sek-vset! leaves k (make-sek-chunk (make-sek-support data (sek-pack 0 m)) data 0 m id m))
               (loop rest (fx+ k 1) (fx- left m)))))
         (sek-build-level id leaves n 0))])))

(define (sek-root-check r who id)
  (cond
    [(#%vector? r)
     (unless (and (fx>= (#%vector-length r) 1) (fx<= (#%vector-length r) sek-short-max))
       (error who "short vector of bad length"))
     #t]
    [else (sek-tree-check r 0 who id)]))

;; ---------------------------------------------------------------------
;; mutable sequence (component layer): raw ends + inner chunks + middle

(define sek-no-data (vector))

(define (make-core-mutable-sek)
  (make-core-mutable-sek* (make-sek-owner)
                          sek-no-data 0 0 #t #f
                          sek-empty-chunk sek-the-empty sek-empty-chunk
                          sek-no-data 0 0 #t #f))

(define (sek-esek-length e)
  (fx+ (core-mutable-sek-fsize e)
       (fx+ (sek-chunk-weight (core-mutable-sek-ifront e))
            (fx+ (sek-tree-weight (core-mutable-sek-middle e))
                 (fx+ (sek-chunk-weight (core-mutable-sek-iback e))
                      (core-mutable-sek-bsize e))))))

(define (sek-esek-empty? e)
  (and (fx= 0 (core-mutable-sek-fsize e))
       (fx= 0 (core-mutable-sek-bsize e))
       (sek-chunk-empty? (core-mutable-sek-ifront e))
       (sek-chunk-empty? (core-mutable-sek-iback e))
       (eq? (core-mutable-sek-middle e) sek-the-empty)))

;; copy one end into an owned vector: (values data head)
(define (sek-copy-raw data head size)
  (cond
    [(fx= (#%vector-length data) sek-leaf-cap) (values (vector-copy data) head)]
    [else
     (let ([v (#%make-vector sek-leaf-cap #f)])
       (sek-copy-view! data head size (#%vector-length data) v 0)
       (values v 0))]))

(define (sek-own-front! e)
  (when (core-mutable-sek-fshared? e)
    (let-values ([(v h) (sek-copy-raw (core-mutable-sek-fdata e) (core-mutable-sek-fhead e) (core-mutable-sek-fsize e))])
      (core-mutable-sek-fdata-set! e v)
      (core-mutable-sek-fhead-set! e h)
      (core-mutable-sek-fshared?-set! e #f)
      (core-mutable-sek-fsupport-set! e #f))))

(define (sek-own-back! e)
  (when (core-mutable-sek-bshared? e)
    (let-values ([(v h) (sek-copy-raw (core-mutable-sek-bdata e) (core-mutable-sek-bhead e) (core-mutable-sek-bsize e))])
      (core-mutable-sek-bdata-set! e v)
      (core-mutable-sek-bhead-set! e h)
      (core-mutable-sek-bshared?-set! e #f)
      (core-mutable-sek-bsupport-set! e #f))))

;; monotonic claim on a shared end (paper, section 3.3)
(define (sek-claim-back! e)
  (let ([s (core-mutable-sek-bsupport e)]
        [data (core-mutable-sek-bdata e)])
    (and s
         (let ([cap (#%vector-length data)]
               [h (core-mutable-sek-bhead e)]
               [n (core-mutable-sek-bsize e)])
           (and (fx> cap 0)
                (let* ([r (sek-support-range s)]
                       [rh (sek-range-head r)]
                       [rn (sek-range-size r)])
                  (and (fx< rn cap)
                       (fx= (sek-wrap+ (fx+ h n) cap) (sek-wrap+ (fx+ rh rn) cap))
                       (sek-support-cas! s r (sek-pack rh (fx+ rn 1))))))))))

;; returns the claimed new head, or #f
(define (sek-claim-front! e)
  (let ([s (core-mutable-sek-fsupport e)]
        [data (core-mutable-sek-fdata e)])
    (and s
         (let ([cap (#%vector-length data)]
               [h (core-mutable-sek-fhead e)])
           (and (fx> cap 0)
                (let* ([r (sek-support-range s)]
                       [rh (sek-range-head r)]
                       [rn (sek-range-size r)])
                  (and (fx< rn cap)
                       (fx= h rh)
                       (let ([h* (sek-wrap- (fx- rh 1) cap)])
                         (and (sek-support-cas! s r (sek-pack h* (fx+ rn 1)))
                              h*)))))))))

;; wrap an end into a chunk record; afterwards the end counts as shared
(define (sek-wrap-front e)
  (let ([n (core-mutable-sek-fsize e)])
    (cond
      [(fx= n 0) sek-empty-chunk]
      [else
       (let ([data (core-mutable-sek-fdata e)]
             [h (core-mutable-sek-fhead e)])
         (cond
           [(core-mutable-sek-fshared? e)
            (make-sek-chunk (core-mutable-sek-fsupport e) data h n sek-none n)]
           [else
            (let ([s (make-sek-support data (sek-pack h n))])
              (core-mutable-sek-fshared?-set! e #t)
              (core-mutable-sek-fsupport-set! e s)
              (make-sek-chunk s data h n (core-mutable-sek-owner e) n))]))])))

(define (sek-wrap-back e)
  (let ([n (core-mutable-sek-bsize e)])
    (cond
      [(fx= n 0) sek-empty-chunk]
      [else
       (let ([data (core-mutable-sek-bdata e)]
             [h (core-mutable-sek-bhead e)])
         (cond
           [(core-mutable-sek-bshared? e)
            (make-sek-chunk (core-mutable-sek-bsupport e) data h n sek-none n)]
           [else
            (let ([s (make-sek-support data (sek-pack h n))])
              (core-mutable-sek-bshared?-set! e #t)
              (core-mutable-sek-bsupport-set! e s)
              (make-sek-chunk s data h n (core-mutable-sek-owner e) n))]))])))

;; adopt a chunk (owned by e when its owner matches)
(define (sek-adopt-front! e c)
  (core-mutable-sek-fdata-set! e (sek-chunk-data c))
  (core-mutable-sek-fhead-set! e (sek-chunk-vhead c))
  (core-mutable-sek-fsize-set! e (sek-chunk-vsize c))
  (let ([shared? (not (eq? (sek-chunk-owner c) (core-mutable-sek-owner e)))])
    (core-mutable-sek-fshared?-set! e shared?)
    (core-mutable-sek-fsupport-set! e (and shared? (sek-chunk-support c)))))

(define (sek-adopt-back! e c)
  (core-mutable-sek-bdata-set! e (sek-chunk-data c))
  (core-mutable-sek-bhead-set! e (sek-chunk-vhead c))
  (core-mutable-sek-bsize-set! e (sek-chunk-vsize c))
  (let ([shared? (not (eq? (sek-chunk-owner c) (core-mutable-sek-owner e)))])
    (core-mutable-sek-bshared?-set! e shared?)
    (core-mutable-sek-bsupport-set! e (and shared? (sek-chunk-support c)))))

;; adopt a chunk that already sits in a persistent tree: always shared
(define (sek-adopt-shared-front! e c)
  (core-mutable-sek-fdata-set! e (sek-chunk-data c))
  (core-mutable-sek-fhead-set! e (sek-chunk-vhead c))
  (core-mutable-sek-fsize-set! e (sek-chunk-vsize c))
  (core-mutable-sek-fshared?-set! e #t)
  (core-mutable-sek-fsupport-set! e (sek-chunk-support c)))

(define (sek-adopt-shared-back! e c)
  (core-mutable-sek-bdata-set! e (sek-chunk-data c))
  (core-mutable-sek-bhead-set! e (sek-chunk-vhead c))
  (core-mutable-sek-bsize-set! e (sek-chunk-vsize c))
  (core-mutable-sek-bshared?-set! e #t)
  (core-mutable-sek-bsupport-set! e (sek-chunk-support c)))

(define (sek-clear-front! e)
  (core-mutable-sek-fdata-set! e sek-no-data)
  (core-mutable-sek-fhead-set! e 0)
  (core-mutable-sek-fsize-set! e 0)
  (core-mutable-sek-fshared?-set! e #t)
  (core-mutable-sek-fsupport-set! e #f))

(define (sek-clear-back! e)
  (core-mutable-sek-bdata-set! e sek-no-data)
  (core-mutable-sek-bhead-set! e 0)
  (core-mutable-sek-bsize-set! e 0)
  (core-mutable-sek-bshared?-set! e #t)
  (core-mutable-sek-bsupport-set! e #f))

(define (sek-esek-push-front! e x)
  (let ([n (core-mutable-sek-fsize e)])
    (cond
      [(fx< n sek-leaf-cap)
       (cond
         [(not (core-mutable-sek-fshared? e))
          (let* ([data (core-mutable-sek-fdata e)]
                 [h0 (fx- (core-mutable-sek-fhead e) 1)]
                 [h (if (fx< h0 0) (fx+ h0 sek-leaf-cap) h0)])
            (sek-vset! data h x)
            (core-mutable-sek-fhead-set! e h)
            (core-mutable-sek-fsize-set! e (fx+ n 1)))]
         [(sek-claim-front! e)
          => (lambda (h)
               (sek-vset! (core-mutable-sek-fdata e) h x)
               (core-mutable-sek-fhead-set! e h)
               (core-mutable-sek-fsize-set! e (fx+ n 1)))]
         [else
          (sek-own-front! e)
          (let* ([data (core-mutable-sek-fdata e)]
                 [h0 (fx- (core-mutable-sek-fhead e) 1)]
                 [h (if (fx< h0 0) (fx+ h0 sek-leaf-cap) h0)])
            (sek-vset! data h x)
            (core-mutable-sek-fhead-set! e h)
            (core-mutable-sek-fsize-set! e (fx+ n 1)))])]
      [else
       (let ([i (core-mutable-sek-ifront e)])
         (unless (sek-chunk-empty? i)
           (core-mutable-sek-middle-set!
            e (sek-tree-push-front (core-mutable-sek-owner e) (core-mutable-sek-middle e) i (sek-chunk-weight i) 1)))
         (core-mutable-sek-ifront-set! e (sek-wrap-front e))
         (let ([data (#%make-vector sek-leaf-cap #f)])
           (sek-vset! data (fx- sek-leaf-cap 1) x)
           (core-mutable-sek-fdata-set! e data)
           (core-mutable-sek-fhead-set! e (fx- sek-leaf-cap 1))
           (core-mutable-sek-fsize-set! e 1)
           (core-mutable-sek-fshared?-set! e #f)
           (core-mutable-sek-fsupport-set! e #f)))])))

(define (sek-esek-push-back! e x)
  (let ([n (core-mutable-sek-bsize e)])
    (cond
      [(fx< n sek-leaf-cap)
       (cond
         [(not (core-mutable-sek-bshared? e))
          (let* ([data (core-mutable-sek-bdata e)]
                 [j (fx+ (core-mutable-sek-bhead e) n)])
            (sek-vset! data (if (fx>= j sek-leaf-cap) (fx- j sek-leaf-cap) j) x)
            (core-mutable-sek-bsize-set! e (fx+ n 1)))]
         [(sek-claim-back! e)
          (let* ([data (core-mutable-sek-bdata e)]
                 [j (fx+ (core-mutable-sek-bhead e) n)]
                 [cap (#%vector-length data)])
            (sek-vset! data (if (fx>= j cap) (fx- j cap) j) x)
            (core-mutable-sek-bsize-set! e (fx+ n 1)))]
         [else
          (sek-own-back! e)
          (let* ([data (core-mutable-sek-bdata e)]
                 [j (fx+ (core-mutable-sek-bhead e) n)])
            (sek-vset! data (if (fx>= j sek-leaf-cap) (fx- j sek-leaf-cap) j) x)
            (core-mutable-sek-bsize-set! e (fx+ n 1)))])]
      [else
       (let ([i (core-mutable-sek-iback e)])
         (unless (sek-chunk-empty? i)
           (core-mutable-sek-middle-set!
            e (sek-tree-push-back (core-mutable-sek-owner e) (core-mutable-sek-middle e) i (sek-chunk-weight i) 1)))
         (core-mutable-sek-iback-set! e (sek-wrap-back e))
         (let ([data (#%make-vector sek-leaf-cap #f)])
           (sek-vset! data 0 x)
           (core-mutable-sek-bdata-set! e data)
           (core-mutable-sek-bhead-set! e 0)
           (core-mutable-sek-bsize-set! e 1)
           (core-mutable-sek-bshared?-set! e #f)
           (core-mutable-sek-bsupport-set! e #f)))])))

(define (sek-refill-front! e)
  (when (fx= 0 (core-mutable-sek-fsize e))
    (cond
      [(not (sek-chunk-empty? (core-mutable-sek-ifront e)))
       (sek-adopt-front! e (core-mutable-sek-ifront e))
       (core-mutable-sek-ifront-set! e sek-empty-chunk)]
      ;; middle read once: another thread may empty it between two reads
      [(let ([m (core-mutable-sek-middle e)]) (and (not (eq? m sek-the-empty)) m))
       => (lambda (m0)
            (let-values ([(c m) (sek-tree-pop-front (core-mutable-sek-owner e) m0 1)])
              (core-mutable-sek-middle-set! e m)
              (sek-adopt-front! e c)))]
      [(not (sek-chunk-empty? (core-mutable-sek-iback e)))
       (sek-adopt-front! e (core-mutable-sek-iback e))
       (core-mutable-sek-iback-set! e sek-empty-chunk)]
      [else
       (core-mutable-sek-fdata-set! e (core-mutable-sek-bdata e))
       (core-mutable-sek-fhead-set! e (core-mutable-sek-bhead e))
       (core-mutable-sek-fsize-set! e (core-mutable-sek-bsize e))
       (core-mutable-sek-fshared?-set! e (core-mutable-sek-bshared? e))
       (core-mutable-sek-fsupport-set! e (core-mutable-sek-bsupport e))
       (sek-clear-back! e)])))

(define (sek-refill-back! e)
  (when (fx= 0 (core-mutable-sek-bsize e))
    (cond
      [(not (sek-chunk-empty? (core-mutable-sek-iback e)))
       (sek-adopt-back! e (core-mutable-sek-iback e))
       (core-mutable-sek-iback-set! e sek-empty-chunk)]
      ;; middle read once: another thread may empty it between two reads
      [(let ([m (core-mutable-sek-middle e)]) (and (not (eq? m sek-the-empty)) m))
       => (lambda (m0)
            (let-values ([(c m) (sek-tree-pop-back (core-mutable-sek-owner e) m0 1)])
              (core-mutable-sek-middle-set! e m)
              (sek-adopt-back! e c)))]
      [(not (sek-chunk-empty? (core-mutable-sek-ifront e)))
       (sek-adopt-back! e (core-mutable-sek-ifront e))
       (core-mutable-sek-ifront-set! e sek-empty-chunk)]
      [else
       (core-mutable-sek-bdata-set! e (core-mutable-sek-fdata e))
       (core-mutable-sek-bhead-set! e (core-mutable-sek-fhead e))
       (core-mutable-sek-bsize-set! e (core-mutable-sek-fsize e))
       (core-mutable-sek-bshared?-set! e (core-mutable-sek-fshared? e))
       (core-mutable-sek-bsupport-set! e (core-mutable-sek-fsupport e))
       (sek-clear-front! e)])))

;; nonempty
(define (sek-esek-pop-front! e)
  (when (fx= 0 (core-mutable-sek-fsize e)) (sek-refill-front! e))
  (let* ([data (core-mutable-sek-fdata e)]
         [h (core-mutable-sek-fhead e)]
         [n (core-mutable-sek-fsize e)]
         ;; empty after the refill only when another thread popped
         [x (if (fx> n 0) (sek-vref data h) (pariah (sek-concurrent-modification)))])
    (unless (core-mutable-sek-fshared? e) (sek-vset! data h #f))
    (let ([h1 (fx+ h 1)])
      (core-mutable-sek-fhead-set! e (if (fx>= h1 (#%vector-length data)) 0 h1)))
    (core-mutable-sek-fsize-set! e (fx- n 1))
    x))

(define (sek-esek-pop-back! e)
  (when (fx= 0 (core-mutable-sek-bsize e)) (sek-refill-back! e))
  (let* ([data (core-mutable-sek-bdata e)]
         [h (core-mutable-sek-bhead e)]
         ;; empty after the refill only when another thread popped
         [n (let ([n (core-mutable-sek-bsize e)]) (if (fx> n 0) n (pariah (sek-concurrent-modification))))]
         [j (fx+ h (fx- n 1))]
         [cap (#%vector-length data)]
         [i (if (fx>= j cap) (fx- j cap) j)]
         [x (sek-vref data i)])
    (unless (core-mutable-sek-bshared? e) (sek-vset! data i #f))
    (core-mutable-sek-bsize-set! e (fx- n 1))
    x))

(define (sek-esek-first e)
  (when (fx= 0 (core-mutable-sek-fsize e)) (sek-refill-front! e))
  (sek-vref (core-mutable-sek-fdata e) (core-mutable-sek-fhead e)))

(define (sek-esek-last e)
  (when (fx= 0 (core-mutable-sek-bsize e)) (sek-refill-back! e))
  (let* ([data (core-mutable-sek-bdata e)]
         [j (fx+ (core-mutable-sek-bhead e) (fx- (core-mutable-sek-bsize e) 1))]
         [cap (#%vector-length data)])
    (sek-vref data (if (fx>= j cap) (fx- j cap) j))))

(define-syntax sek-raw-ref
  (syntax-rules ()
    [(_ data h i) (sek-ring-ref data (fx+ h i))]))

(define-syntax sek-raw-set!
  (syntax-rules ()
    [(_ data h i x) (sek-ring-set! data (fx+ h i) x)]))

;; i is a nonnegative fixnum; range failure reported by the caller's who
;; i failed the index test: a non-index gets the contract message, an
;; index gets the range message (same split as sek-index-fail)
(define (sek-esek-range-fail who e i)
  (if (exact-nonnegative-integer? i)
      (raise-range-error who "mutable-sek" "" i e 0 (fx- (sek-esek-length e) 1))
      (raise-argument-error who "exact-nonnegative-integer?" i)))

(define (sek-esek-ref who e i)
  (let ([wf (core-mutable-sek-fsize e)])
    (cond
      [(fx< i wf) (sek-raw-ref (core-mutable-sek-fdata e) (core-mutable-sek-fhead e) i)]
      [else
       (let* ([i1 (fx- i wf)]
              [fi (core-mutable-sek-ifront e)]
              [wfi (sek-chunk-weight fi)])
         (cond
           [(fx< i1 wfi) (sek-chunk-ref fi i1)]
           [else
            (let* ([i2 (fx- i1 wfi)]
                   [m (core-mutable-sek-middle e)]
                   [wm (sek-tree-weight m)])
              (cond
                [(fx< i2 wm) (sek-tree-ref m i2 1)]
                [else
                 (let* ([i3 (fx- i2 wm)]
                        [bi (core-mutable-sek-iback e)]
                        [wbi (sek-chunk-weight bi)])
                   (cond
                     [(fx< i3 wbi) (sek-chunk-ref bi i3)]
                     [else
                      (let ([i4 (fx- i3 wbi)])
                        (if (fx< i4 (core-mutable-sek-bsize e))
                            (sek-raw-ref (core-mutable-sek-bdata e) (core-mutable-sek-bhead e) i4)
                            (sek-esek-range-fail who e i)))]))]))]))])))

(define (sek-esek-set! who e i x)
  (let ([wf (core-mutable-sek-fsize e)])
    (cond
      [(fx< i wf)
       (sek-own-front! e)
       (sek-raw-set! (core-mutable-sek-fdata e) (core-mutable-sek-fhead e) i x)]
      [else
       (let* ([id (core-mutable-sek-owner e)]
              [i1 (fx- i wf)]
              [fi (core-mutable-sek-ifront e)]
              [wfi (sek-chunk-weight fi)])
         (cond
           [(fx< i1 wfi) (core-mutable-sek-ifront-set! e (sek-chunk-set id fi i1 x 0))]
           [else
            (let* ([i2 (fx- i1 wfi)]
                   [m (core-mutable-sek-middle e)]
                   [wm (sek-tree-weight m)])
              (cond
                [(fx< i2 wm) (core-mutable-sek-middle-set! e (sek-tree-set id m i2 x 1))]
                [else
                 (let* ([i3 (fx- i2 wm)]
                        [bi (core-mutable-sek-iback e)]
                        [wbi (sek-chunk-weight bi)])
                   (cond
                     [(fx< i3 wbi) (core-mutable-sek-iback-set! e (sek-chunk-set id bi i3 x 0))]
                     [else
                      (let ([i4 (fx- i3 wbi)])
                        (cond
                          [(fx< i4 (core-mutable-sek-bsize e))
                           (sek-own-back! e)
                           (sek-raw-set! (core-mutable-sek-bdata e) (core-mutable-sek-bhead e) i4 x)]
                          [else (sek-esek-range-fail who e i)]))]))]))]))])))

(define (sek-esek-clear! e)
  (core-mutable-sek-owner-set! e (make-sek-owner))
  (sek-clear-front! e)
  (core-mutable-sek-ifront-set! e sek-empty-chunk)
  (core-mutable-sek-middle-set! e sek-the-empty)
  (core-mutable-sek-iback-set! e sek-empty-chunk)
  (sek-clear-back! e))

;; e's five sections := the three of tree t (ends shared)
(define (sek-sync-from-tree! e t)
  (core-mutable-sek-ifront-set! e sek-empty-chunk)
  (core-mutable-sek-iback-set! e sek-empty-chunk)
  (cond
    [(eq? t sek-the-empty)
     (sek-clear-front! e)
     (core-mutable-sek-middle-set! e sek-the-empty)
     (sek-clear-back! e)]
    [else
     (sek-adopt-shared-front! e (sek-level-front t))
     (core-mutable-sek-middle-set! e (sek-level-middle t))
     (sek-adopt-shared-back! e (sek-level-back t))]))

;; push the inner chunks into the middle, wrap the ends, return a depth-0
;; tree with the level invariants, and keep e in sync with it
(define (sek-esek->tree e)
  (let* ([id (core-mutable-sek-owner e)]
         [fi (core-mutable-sek-ifront e)]
         [bi (core-mutable-sek-iback e)]
         [m0 (core-mutable-sek-middle e)]
         [m1 (if (sek-chunk-empty? fi) m0 (sek-tree-push-front id m0 fi (sek-chunk-weight fi) 1))]
         [m2 (if (sek-chunk-empty? bi) m1 (sek-tree-push-back id m1 bi (sek-chunk-weight bi) 1))])
    (core-mutable-sek-ifront-set! e sek-empty-chunk)
    (core-mutable-sek-iback-set! e sek-empty-chunk)
    (let* ([f0 (sek-wrap-front e)]
           [b0 (sek-wrap-back e)])
      ;; a lone back chunk becomes the front (both are valid levels; ref checks front first)
      (let-values ([(f b) (if (and (sek-chunk-empty? f0) (eq? m2 sek-the-empty)) (values b0 f0) (values f0 b0))])
        (let ([w (fx+ (sek-chunk-weight f) (fx+ (sek-tree-weight m2) (sek-chunk-weight b)))])
          (cond
            [(fx= 0 w)
             (core-mutable-sek-middle-set! e sek-the-empty)
             sek-the-empty]
            [else
             (let* ([t0 (make-sek-level w f m2 b)]
                    [t (sek-populate-back id (sek-populate-front id t0 0) 0)])
               (if (eq? t t0)
                   (core-mutable-sek-middle-set! e m2)
                   (sek-sync-from-tree! e t))
               t)]))))))

(define (sek-tree->esek! e t)
  (core-mutable-sek-owner-set! e (make-sek-owner))
  (sek-sync-from-tree! e t))

(define (sek-esek-snapshot e)
  (let ([t (sek-esek->tree e)])
    (core-mutable-sek-owner-set! e (make-sek-owner))
    (sek-root-normalize t)))

(define (sek-root->esek r)
  (let ([t (sek-root->level r)])
    (cond
      [(eq? t sek-the-empty) (make-core-mutable-sek)]
      [else
       (let ([f (sek-level-front t)] [b (sek-level-back t)])
         (make-core-mutable-sek* (make-sek-owner)
                                 (sek-chunk-data f) (sek-chunk-vhead f) (sek-chunk-vsize f) #t (sek-chunk-support f)
                                 sek-empty-chunk (sek-level-middle t) sek-empty-chunk
                                 (sek-chunk-data b) (sek-chunk-vhead b) (sek-chunk-vsize b) #t (sek-chunk-support b)))])))

(define (sek-esek-append! dst src)
  (cond
    [(eq? dst src)
     ;; append a copy of itself: give up ownership first so that the two
     ;; occurrences of every chunk are shared, then concatenate
     (let ([t (sek-esek->tree dst)])
       (core-mutable-sek-owner-set! dst (make-sek-owner))
       (sek-sync-from-tree! dst (sek-tree-concat (core-mutable-sek-owner dst) t t 0)))]
    [else
     (let* ([t1 (sek-esek->tree dst)]
            [t2 (sek-esek->tree src)])
       (sek-esek-clear! src)
       (sek-sync-from-tree! dst (sek-tree-concat (core-mutable-sek-owner dst) t1 t2 0)))]))

(define (sek-esek-split! e i)
  (let ([t (sek-esek->tree e)])
    (let-values ([(t1 t2) (sek-tree-split (core-mutable-sek-owner e) t i 0)])
      (sek-tree->esek! e t1)
      (let ([e2 (make-core-mutable-sek)])
        (sek-tree->esek! e2 t2)
        e2))))

(define (sek-esek-cursor e)
  (append (sek-raw-segments (core-mutable-sek-fdata e) (core-mutable-sek-fhead e) (core-mutable-sek-fsize e))
          (sek-chunk-segments (core-mutable-sek-ifront e))
          (list (vector 'tree (core-mutable-sek-middle e) 1))
          (sek-chunk-segments (core-mutable-sek-iback e))
          (sek-raw-segments (core-mutable-sek-bdata e) (core-mutable-sek-bhead e) (core-mutable-sek-bsize e))))

(define (sek-esek-check e who)
  (let ([id (core-mutable-sek-owner e)])
    (define (check-raw data h n shared?)
      (let ([cap (#%vector-length data)])
        (unless (fx<= n cap) (error who "raw side larger than its vector"))
        (unless (or (fx= n 0) (fx< h cap)) (error who "raw head out of range"))
        (unless (or shared? (fx= cap sek-leaf-cap)) (error who "owned raw side must have leaf-cap slots"))))
    (check-raw (core-mutable-sek-fdata e) (core-mutable-sek-fhead e) (core-mutable-sek-fsize e) (core-mutable-sek-fshared? e))
    (check-raw (core-mutable-sek-bdata e) (core-mutable-sek-bhead e) (core-mutable-sek-bsize e) (core-mutable-sek-bshared? e))
    (for-each (lambda (c)
                (sek-chunk-check c 0 who id)
                (unless (or (sek-chunk-empty? c) (sek-chunk-full? c 0))
                  (error who "inner chunk neither empty nor full")))
              (list (core-mutable-sek-ifront e) (core-mutable-sek-iback e)))
    (sek-tree-check (core-mutable-sek-middle e) 1 who id)
    #t))

;; ---------------------------------------------------------------------
;; public entry points (`core-sek-*`): argument checks report the public
;; racket/sek names; the adapter adds nothing on top of these

;; argument checks are macros: as procedures they were not inlined, and
;; the call spilled the root pointer to the stack on every operation
(define (sek-check-sek-fail who s) (raise-argument-error who "sek?" s))
(define-syntax sek-check-sek
  (syntax-rules () [(_ who s) (let ([s* s]) (unless (core-sek? s*) (sek-check-sek-fail who s*)))]))

(define (sek-check-esek-fail who e) (raise-argument-error who "mutable-sek?" e))
(define-syntax sek-check-esek
  (syntax-rules () [(_ who e) (let ([e* e]) (unless (core-mutable-sek? e*) (sek-check-esek-fail who e*)))]))

(define (sek-check-proc-fail who p) (raise-argument-error who "procedure?" p))
(define-syntax sek-check-proc
  (syntax-rules () [(_ who p) (let ([p* p]) (unless (procedure? p*) (sek-check-proc-fail who p*)))]))

(define (sek-index-fail who s n i)
  (if (exact-nonnegative-integer? i)
      (raise-range-error who "sek" "" i s 0 (fx- n 1))
      (raise-argument-error who "exact-nonnegative-integer?" i)))

(define (sek-bound-fail who s n i)
  (if (exact-nonnegative-integer? i)
      (raise-range-error who "sek" "" i s 0 n)
      (raise-argument-error who "exact-nonnegative-integer?" i)))

(define-syntax sek-check-index
  (syntax-rules ()
    [(_ who s n i) (let ([n* n] [i* i])
                     (unless (and (fixnum? i*) (fx>= i* 0) (fx< i* n*)) (sek-index-fail who s n* i*)))]))

(define-syntax sek-check-bound
  (syntax-rules ()
    [(_ who s n i) (let ([n* n] [i* i])
                     (unless (and (fixnum? i*) (fx>= i* 0) (fx<= i* n*)) (sek-bound-fail who s n* i*)))]))

(define (sek-check-nonempty-fail who s) (raise-arguments-error who "sek is empty" "sek" s))
(define-syntax sek-check-nonempty
  (syntax-rules ()
    [(_ who s) (let ([s* s]) (when (eq? (core-sek-root s*) sek-the-empty) (sek-check-nonempty-fail who s*)))]))

;; --- persistent ---

(define (sek-length s)
  (sek-check-sek 'sek-length s)
  (sek-root-length (core-sek-root s)))

(define (sek-empty? s)
  (sek-check-sek 'sek-empty? s)
  (eq? (core-sek-root s) sek-the-empty))

(define (sek-ref s i)
  (sek-check-sek 'sek-ref s)
  (let ([r (core-sek-root s)])
    (cond
      [(sek-level? r)
       (sek-check-index 'sek-ref s (sek-level-weight r) i)
       (sek-tree-ref r i 0)]
      [(#%vector? r)
       (sek-check-index 'sek-ref s (#%vector-length r) i)
       (sek-vref r i)]
      [else (sek-check-index 'sek-ref s 0 i)])))

(define (sek-set s i x)
  (sek-check-sek 'sek-set s)
  (let ([r (core-sek-root s)])
    (sek-check-index 'sek-set s (sek-root-length r) i)
    (make-core-sek (sek-root-set r i x))))

(define (sek-first s)
  (sek-check-sek 'sek-first s)
  (sek-check-nonempty 'sek-first s)
  (sek-root-first (core-sek-root s)))

(define (sek-last s)
  (sek-check-sek 'sek-last s)
  (sek-check-nonempty 'sek-last s)
  (sek-root-last (core-sek-root s)))

(define (sek-rest s)
  (sek-check-sek 'sek-rest s)
  (sek-check-nonempty 'sek-rest s)
  (let-values ([(x r) (sek-root-pop-front (core-sek-root s))])
    (sek-wrap r)))

(define (sek-push-front s x)
  (sek-check-sek 'sek-push-front s)
  (make-core-sek (sek-root-push-front (core-sek-root s) x)))

(define (sek-push-back s x)
  (sek-check-sek 'sek-push-back s)
  (make-core-sek (sek-root-push-back (core-sek-root s) x)))

(define (sek-pop-front s)
  (sek-check-sek 'sek-pop-front s)
  (sek-check-nonempty 'sek-pop-front s)
  (let-values ([(x r) (sek-root-pop-front (core-sek-root s))])
    (values x (sek-wrap r))))

(define (sek-pop-back s)
  (sek-check-sek 'sek-pop-back s)
  (sek-check-nonempty 'sek-pop-back s)
  (let-values ([(x r) (sek-root-pop-back (core-sek-root s))])
    (values x (sek-wrap r))))

(define (sek-append a b)
  (sek-check-sek 'sek-append a)
  (sek-check-sek 'sek-append b)
  (sek-wrap (sek-root-concat (core-sek-root a) (core-sek-root b))))

(define (sek-split s i)
  (sek-check-sek 'sek-split s)
  (let ([r (core-sek-root s)])
    (sek-check-bound 'sek-split s (sek-root-length r) i)
    (let-values ([(a b) (sek-root-split r i)])
      (values (sek-wrap a) (sek-wrap b)))))

;; who is sek-sublist, or sek-take / sek-drop (start = 0 / end = n), whose
;; single index is reported without a starting/ending prefix like
;; treelist-take and treelist-drop
(define (sek-sublist who s start end)
  (sek-check-sek who s)
  (let* ([r (core-sek-root s)]
         [n (sek-root-length r)]
         [sublist? (eq? who 'sek-sublist)])
    (unless (and (fixnum? start) (fx>= start 0) (fx<= start n))
      (if (exact-nonnegative-integer? start)
          (raise-range-error who "sek" (if sublist? "starting " "") start s 0 n)
          (raise-argument-error who "exact-nonnegative-integer?" start)))
    (unless (and (fixnum? end) (fx>= end start) (fx<= end n))
      (if (exact-nonnegative-integer? end)
          (raise-range-error who "sek" (if sublist? "ending " "") end s start n)
          (raise-argument-error who "exact-nonnegative-integer?" end)))
    (sek-wrap (sek-root-sublist r start end))))

(define (sek-insert s i x)
  (sek-check-sek 'sek-insert s)
  (let* ([r (core-sek-root s)]
         [n (sek-root-length r)])
    (sek-check-bound 'sek-insert s n i)
    (cond
      [(fx= i 0) (make-core-sek (sek-root-push-front r x))]
      [(fx= i n) (make-core-sek (sek-root-push-back r x))]
      [else
       (let-values ([(a b) (sek-root-split r i)])
         (make-core-sek (sek-root-concat (sek-root-push-back a x) b)))])))

(define (sek-delete s i)
  (sek-check-sek 'sek-delete s)
  (let* ([r (core-sek-root s)]
         [n (sek-root-length r)])
    (sek-check-index 'sek-delete s n i)
    (cond
      [(fx= i 0) (let-values ([(x r*) (sek-root-pop-front r)]) (sek-wrap r*))]
      [(fx= i (fx- n 1)) (let-values ([(x r*) (sek-root-pop-back r)]) (sek-wrap r*))]
      [else
       (let-values ([(a b) (sek-root-split r i)])
         (let-values ([(x b*) (sek-root-pop-front b)])
           (sek-wrap (sek-root-concat a b*))))])))

(define (list->sek lst)
  (unless (list? lst) (raise-argument-error 'list->sek "list?" lst))
  (sek-wrap (sek-list->root lst)))

;; v must be a plain (non-impersonated) vector; the adapter copies otherwise
(define (vector->sek v)
  (unless (#%vector? v) (raise-argument-error 'vector->sek "vector?" v))
  (sek-wrap (sek-vector->root v 0 (#%vector-length v))))

(define (sek->vector s)
  (sek-check-sek 'sek->vector s)
  (sek-root->vector (core-sek-root s)))

(define (sek->list s)
  (sek-check-sek 'sek->list s)
  (sek-root->list (core-sek-root s)))

(define (sek-for-each s proc)
  (sek-check-sek 'sek-for-each s)
  (sek-check-proc 'sek-for-each proc)
  (sek-cursor-for-each (sek-root-cursor (core-sek-root s)) proc))

(define (sek-fold s proc init)
  (sek-check-sek 'sek-fold s)
  (sek-check-proc 'sek-fold proc)
  (sek-cursor-fold (sek-root-cursor (core-sek-root s)) proc init))

;; cursors: start gives a cursor; next gives (values data start end cursor'),
;; with data #f at the end.  The frames of a cursor index chunks without
;; checks, so the public cursor is a record that only the kernel creates.
(define-record-type (sek-cursor make-sek-cursor sek-cursor?)
  (fields (immutable frames))
  (nongenerative #{sek-cursor cutie-sek-cursor-2})
  (sealed #t))

(define (core-sek-cursor-start s)
  (sek-check-sek 'in-sek s)
  (make-sek-cursor (sek-root-cursor (core-sek-root s))))

(define (core-sek-cursor-next cur)
  (unless (sek-cursor? cur)
    (raise-argument-error 'sek-cursor-next "sek-cursor?" cur))
  (let-values ([(v s e rest) (sek-cursor-next (sek-cursor-frames cur))])
    (values v s e (make-sek-cursor rest))))

(define (sek-check s who)
  (sek-check-sek who s)
  (sek-root-check (core-sek-root s) who #f))

;; --- mutable ---

(define (mutable-sek-length e)
  (sek-check-esek 'mutable-sek-length e)
  (sek-esek-length e))

(define (mutable-sek-empty? e)
  (sek-check-esek 'mutable-sek-empty? e)
  (sek-esek-empty? e))

(define (mutable-sek-ref e i)
  (sek-check-esek 'mutable-sek-ref e)
  (unless (and (fixnum? i) (fx>= i 0))
    (sek-esek-range-fail 'mutable-sek-ref e i))
  (let ([wf (core-mutable-sek-fsize e)])
    (if (fx< i wf)
        (sek-raw-ref (core-mutable-sek-fdata e) (core-mutable-sek-fhead e) i)
        (sek-esek-ref 'mutable-sek-ref e i))))

(define (mutable-sek-set! e i x)
  (sek-check-esek 'mutable-sek-set! e)
  (unless (and (fixnum? i) (fx>= i 0))
    (sek-esek-range-fail 'mutable-sek-set! e i))
  (sek-esek-set! 'mutable-sek-set! e i x))

(define (sek-check-enonempty-fail who e) (raise-arguments-error who "mutable-sek is empty" "mutable-sek" e))
(define-syntax sek-check-enonempty
  (syntax-rules ()
    [(_ who e) (let ([e* e]) (when (sek-esek-empty? e*) (sek-check-enonempty-fail who e*)))]))

(define (mutable-sek-first e)
  (sek-check-esek 'mutable-sek-first e)
  (sek-check-enonempty 'mutable-sek-first e)
  (sek-esek-first e))

(define (mutable-sek-last e)
  (sek-check-esek 'mutable-sek-last e)
  (sek-check-enonempty 'mutable-sek-last e)
  (sek-esek-last e))

(define (mutable-sek-push-front! e x)
  (sek-check-esek 'mutable-sek-push-front! e)
  (sek-esek-push-front! e x))

(define (mutable-sek-push-back! e x)
  (sek-check-esek 'mutable-sek-push-back! e)
  (sek-esek-push-back! e x))

(define (mutable-sek-pop-front! e)
  (sek-check-esek 'mutable-sek-pop-front! e)
  (sek-check-enonempty 'mutable-sek-pop-front! e)
  (sek-esek-pop-front! e))

(define (mutable-sek-pop-back! e)
  (sek-check-esek 'mutable-sek-pop-back! e)
  (sek-check-enonempty 'mutable-sek-pop-back! e)
  (sek-esek-pop-back! e))

(define (mutable-sek-append! dst src)
  (sek-check-esek 'mutable-sek-append! dst)
  (sek-check-esek 'mutable-sek-append! src)
  (sek-esek-append! dst src))

(define (mutable-sek-split! e i)
  (sek-check-esek 'mutable-sek-split! e)
  (let ([n (sek-esek-length e)])
    (unless (and (fixnum? i) (fx>= i 0) (fx<= i n))
      (if (exact-nonnegative-integer? i)
          (raise-range-error 'mutable-sek-split! "mutable-sek" "" i e 0 n)
          (raise-argument-error 'mutable-sek-split! "exact-nonnegative-integer?" i)))
    (sek-esek-split! e i)))

(define (mutable-sek-clear! e)
  (sek-check-esek 'mutable-sek-clear! e)
  (sek-esek-clear! e))

(define (mutable-sek-snapshot e)
  (sek-check-esek 'mutable-sek-snapshot e)
  (sek-wrap (sek-esek-snapshot e)))

(define (sek->mutable-sek s)
  (sek-check-sek 'sek->mutable-sek s)
  (sek-root->esek (core-sek-root s)))

(define (mutable-sek-copy e)
  (sek-check-esek 'mutable-sek-copy e)
  (sek-root->esek (sek-esek-snapshot e)))

(define (mutable-sek-for-each e proc)
  (sek-check-esek 'mutable-sek-for-each e)
  (sek-check-proc 'mutable-sek-for-each proc)
  (sek-cursor-for-each (sek-esek-cursor e) proc))

(define (mutable-sek-fold e proc init)
  (sek-check-esek 'mutable-sek-fold e)
  (sek-check-proc 'mutable-sek-fold proc)
  (sek-cursor-fold (sek-esek-cursor e) proc init))

(define (core-mutable-sek-cursor-start e)
  (sek-check-esek 'in-mutable-sek e)
  (make-sek-cursor (sek-esek-cursor e)))

(define (mutable-sek->vector e)
  (sek-check-esek 'mutable-sek->vector e)
  (let ([v (sek-make-vector (sek-esek-length e))])
    (sek-cursor-fold (sek-esek-cursor e) (lambda (x i) (sek-vset! v i x) (fx+ i 1)) 0)
    v))

(define (mutable-sek->list e)
  (sek-check-esek 'mutable-sek->list e)
  (reverse (sek-cursor-fold (sek-esek-cursor e) cons '())))

(define (mutable-sek-check e who)
  (sek-check-esek who e)
  (sek-esek-check e who))

;; struct properties for printing, equality, sequences, serialization are
;; supplied by racket/sek and installed on the two public record types
(define (core-sek-install-struct-property! prop value)
  (let ([rtd rtd:sek])
    (unless (struct-property-ref prop rtd #f)
      (struct-property-set! prop rtd value)))
  (void))

(define (core-mutable-sek-install-struct-property! prop value)
  (let ([rtd rtd:mutable-sek])
    (unless (struct-property-ref prop rtd #f)
      (struct-property-set! prop rtd value)))
  (void))

;; the kernel exports the core- names; the procedures are defined under
;; their public names so that object-name and arity errors show those
(define core-sek-length sek-length)
(define core-sek-empty? sek-empty?)
(define core-sek-ref sek-ref)
(define core-sek-set sek-set)
(define core-sek-first sek-first)
(define core-sek-last sek-last)
(define core-sek-rest sek-rest)
(define core-sek-push-front sek-push-front)
(define core-sek-push-back sek-push-back)
(define core-sek-pop-front sek-pop-front)
(define core-sek-pop-back sek-pop-back)
(define core-sek-append2 sek-append)
(define core-sek-split sek-split)
(define core-sek-sublist sek-sublist)
(define core-sek-insert sek-insert)
(define core-sek-delete sek-delete)
(define core-list->sek list->sek)
(define core-vector->sek vector->sek)
(define core-sek->vector sek->vector)
(define core-sek->list sek->list)
(define core-sek-for-each sek-for-each)
(define core-sek-fold sek-fold)
(define core-sek-check sek-check)
(define core-mutable-sek-length mutable-sek-length)
(define core-mutable-sek-empty? mutable-sek-empty?)
(define core-mutable-sek-ref mutable-sek-ref)
(define core-mutable-sek-set! mutable-sek-set!)
(define core-mutable-sek-first mutable-sek-first)
(define core-mutable-sek-last mutable-sek-last)
(define core-mutable-sek-push-front! mutable-sek-push-front!)
(define core-mutable-sek-push-back! mutable-sek-push-back!)
(define core-mutable-sek-pop-front! mutable-sek-pop-front!)
(define core-mutable-sek-pop-back! mutable-sek-pop-back!)
(define core-mutable-sek-append! mutable-sek-append!)
(define core-mutable-sek-split! mutable-sek-split!)
(define core-mutable-sek-clear! mutable-sek-clear!)
(define core-mutable-sek-snapshot mutable-sek-snapshot)
(define core-sek->mutable-sek sek->mutable-sek)
(define core-mutable-sek-copy mutable-sek-copy)
(define core-mutable-sek-for-each mutable-sek-for-each)
(define core-mutable-sek-fold mutable-sek-fold)
(define core-mutable-sek->vector mutable-sek->vector)
(define core-mutable-sek->list mutable-sek->list)
(define core-mutable-sek-check mutable-sek-check)
