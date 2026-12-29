#lang racket/base
;; A growable byte buffer that writers append to and the caller reuses: clear it after its contents
;; are sent instead of allocating a new one per message (README §7 item 3).
;;
;; byte-buffer-add-ref! appends a byte string by reference: it is not copied, so the caller must not
;; change it until the buffer is taken, written or cleared. Large response content goes out this way
;; without being copied twice. byte-buffer-length is the fill of the storage (what writers index
;; into); byte-buffer-size also counts the referenced bytes. byte-buffer-borrows? says whether some of
;; them can change: those of a byte string that is not immutable.
;;
;; byte-buffer-mark-now and byte-buffer-return! take back what was added since the mark, unless the buffer
;; was emptied in between.

(require racket/fixnum)

(provide make-byte-buffer
         byte-buffer?
         byte-buffer-length
         byte-buffer-size
         byte-buffer-bytes
         byte-buffer-add!
         byte-buffer-add-ref!
         byte-buffer-add-byte!
         byte-buffer-add-field!
         byte-buffer-add-decimal!
         byte-buffer-add-hex!
         byte-buffer->bytes
         byte-buffer-take!
         byte-buffer-write!
         byte-buffer-parted?
         byte-buffer-borrows?
         byte-buffer-mark-now
         byte-buffer-return!
         byte-buffer-copy!
         byte-buffer-clear!)

;; bytes: storage; only [0, length) holds data. When byte strings were added by reference:
;; segs, newest first, of (vector bytes start end), each a sealed part of the storage or a
;; referenced byte string; mark, where the unsealed part of the storage starts; ext, the referenced
;; byte count; borrows?, whether a referenced one is mutable. The contents are the segs in order, then
;; the storage from mark.
(struct byte-buffer ([bytes #:mutable] [length #:mutable] [mark #:mutable] [segs #:mutable] [ext #:mutable]
                                       [borrows? #:mutable])
  #:sealed)

(define (make-byte-buffer [capacity 256]) (byte-buffer (make-bytes (max capacity 16)) 0 0 '() 0 #f))

;; An emptied buffer keeps its storage for the next contents; storage larger than this only as long as the
;; contents are larger too
(define largest-kept 131072)
(define fresh-capacity 1024)

(define (byte-buffer-size b) (fx+ (byte-buffer-length b) (byte-buffer-ext b)))

(define (reserve! b n)
  (define need (fx+ (byte-buffer-length b) n))
  (define cap (bytes-length (byte-buffer-bytes b)))
  (when (fx> need cap)
    (define nb (make-bytes (let loop ([c (fx* cap 2)]) (if (fx>= c need) c (loop (fx* c 2))))))
    (bytes-copy! nb 0 (byte-buffer-bytes b) 0 (byte-buffer-length b))
    (set-byte-buffer-bytes! b nb)))

(define (byte-buffer-add! b bs [start 0] [end (bytes-length bs)])
  (define n (fx- end start))
  (reserve! b n)
  (bytes-copy! (byte-buffer-bytes b) (byte-buffer-length b) bs start end)
  (set-byte-buffer-length! b (fx+ (byte-buffer-length b) n)))

;; name ": " value CRLF, with one reserve! (a response head is mostly field lines; README, "H12").
;; value: bytes, or an exact nonnegative integer written in decimal.
(define (byte-buffer-add-field! b name value)
  (cond
    [(and (fixnum? value) (fx>= value 0))
     (define vl (fixnum-digit-count value 10))
     (define v (field-start! b name vl))
     (let loop ([n value] [i (fx+ v (fx- vl 1))])
       (bytes-set! (byte-buffer-bytes b) i (bytes-ref digits (fxremainder n 10)))
       (when (fx> i v) (loop (fxquotient n 10) (fx- i 1))))
     (field-end! b (fx+ v vl))]
    [(bytes? value)
     (define v (field-start! b name (bytes-length value)))
     (bytes-copy! (byte-buffer-bytes b) v value)
     (field-end! b (fx+ v (bytes-length value)))]
    [(exact-nonnegative-integer? value)
     (byte-buffer-add! b name)
     (byte-buffer-add! b #": ")
     (add-digits! b value 10)
     (byte-buffer-add! b #"\r\n")]
    [else (raise-argument-error 'byte-buffer-add-field! "(or/c bytes? exact-nonnegative-integer?)" value)]))

;; reserves a whole field line with a value of vl bytes, writes name ": "; the value's start
(define (field-start! b name vl)
  (define nl (bytes-length name))
  (reserve! b (fx+ nl (fx+ vl 4)))
  (define bs (byte-buffer-bytes b))
  (define at (byte-buffer-length b))
  (bytes-copy! bs at name)
  (bytes-set! bs (fx+ at nl) 58)
  (bytes-set! bs (fx+ at (fx+ nl 1)) 32)
  (fx+ at (fx+ nl 2)))

;; CRLF at e, already reserved
(define (field-end! b e)
  (define bs (byte-buffer-bytes b))
  (bytes-set! bs e 13)
  (bytes-set! bs (fx+ e 1) 10)
  (set-byte-buffer-length! b (fx+ e 2)))

(define (byte-buffer-add-ref! b bs [start 0] [end (bytes-length bs)])
  (when (fx< start end)
    (define fill (byte-buffer-length b))
    (define sealed (if (fx> fill (byte-buffer-mark b))
                       (cons (vector (byte-buffer-bytes b) (byte-buffer-mark b) fill) (byte-buffer-segs b))
                       (byte-buffer-segs b)))
    (set-byte-buffer-segs! b (cons (vector bs start end) sealed))
    (set-byte-buffer-mark! b fill)
    (set-byte-buffer-ext! b (fx+ (byte-buffer-ext b) (fx- end start)))
    (unless (immutable? bs) (set-byte-buffer-borrows?! b #t))))

;; The contents now, for byte-buffer-return! while the buffer is not emptied
(define (byte-buffer-mark-now b)
  (vector (byte-buffer-length b) (byte-buffer-mark b) (byte-buffer-segs b) (byte-buffer-ext b) (byte-buffer-borrows? b)))

(define (byte-buffer-return! b m)
  (set-byte-buffer-length! b (vector-ref m 0))
  (set-byte-buffer-mark! b (vector-ref m 1))
  (set-byte-buffer-segs! b (vector-ref m 2))
  (set-byte-buffer-ext! b (vector-ref m 3))
  (set-byte-buffer-borrows?! b (vector-ref m 4)))

(define (byte-buffer-add-byte! b x)
  (reserve! b 1)
  (bytes-set! (byte-buffer-bytes b) (byte-buffer-length b) x)
  (set-byte-buffer-length! b (fx+ (byte-buffer-length b) 1)))

(define digits #"0123456789abcdef")

;; n's digits written in place, last digit first; fixnum division when n is a fixnum
(define (add-digits! b n base)
  (if (fixnum? n) (add-fixnum-digits! b n base) (add-integer-digits! b n base)))

(define (fixnum-digit-count n base)
  (let loop ([n (fxquotient n base)] [k 1]) (if (fx= n 0) k (loop (fxquotient n base) (fx+ k 1)))))

(define (add-fixnum-digits! b n base)
  (define count (fixnum-digit-count n base))
  (reserve! b count)
  (define bs (byte-buffer-bytes b))
  (define at (byte-buffer-length b))
  (let loop ([n n] [i (fx+ at (fx- count 1))])
    (bytes-set! bs i (bytes-ref digits (fxremainder n base)))
    (when (fx> i at) (loop (fxquotient n base) (fx- i 1))))
  (set-byte-buffer-length! b (fx+ at count)))

(define (add-integer-digits! b n base)
  (define count (let loop ([n (quotient n base)] [k 1]) (if (zero? n) k (loop (quotient n base) (fx+ k 1)))))
  (reserve! b count)
  (define bs (byte-buffer-bytes b))
  (define at (byte-buffer-length b))
  (let loop ([n n] [i (fx+ at (fx- count 1))])
    (bytes-set! bs i (bytes-ref digits (remainder n base)))
    (when (fx> i at) (loop (quotient n base) (fx- i 1))))
  (set-byte-buffer-length! b (fx+ at count)))

(define (byte-buffer-add-decimal! b n) (add-digits! b n 10))
(define (byte-buffer-add-hex! b n) (add-digits! b n 16))

(define (byte-buffer->bytes b)
  (if (null? (byte-buffer-segs b))
      (subbytes (byte-buffer-bytes b) 0 (byte-buffer-length b))
      (let ([out (make-bytes (byte-buffer-size b))])
        (byte-buffer-copy! b out)
        out)))

;; whether byte-buffer-write! may call write more than once
(define (byte-buffer-parted? b) (pair? (byte-buffer-segs b)))

;; the contents, copied to the start of out, which has room for byte-buffer-size bytes; less when from,
;; the number of bytes to leave out at the start, is not 0
(define (byte-buffer-copy! b out [from 0])
  ;; at: where in the contents [s, e) of bs is; -> where the next part is
  (define (copy-part! at bs s e)
    (define next (fx+ at (fx- e s)))
    (when (fx> next from)
      (define skip (fxmax 0 (fx- from at)))
      (bytes-copy! out (fx- (fx+ at skip) from) bs (fx+ s skip) e))
    next)
  (define at (for/fold ([at 0]) ([v (in-list (reverse (byte-buffer-segs b)))])
               (copy-part! at (vector-ref v 0) (vector-ref v 1) (vector-ref v 2))))
  (copy-part! at (byte-buffer-bytes b) (byte-buffer-mark b) (byte-buffer-length b))
  (void))

;; the contents, and the buffer emptied
(define (byte-buffer-take! b)
  (begin0 (byte-buffer->bytes b) (byte-buffer-clear! b)))

;; (write bytes start end) for each part of the contents in order, without copying, then the buffer
;; emptied. When write escapes, the buffer keeps its contents.
(define (byte-buffer-write! b write)
  (define segs (byte-buffer-segs b))
  (unless (null? segs)
    (for ([v (in-list (reverse segs))])
      (write (vector-ref v 0) (vector-ref v 1) (vector-ref v 2))))
  (when (fx> (byte-buffer-length b) (byte-buffer-mark b))
    (write (byte-buffer-bytes b) (byte-buffer-mark b) (byte-buffer-length b)))
  (byte-buffer-clear! b))

(define (byte-buffer-clear! b)
  (when (and (fx> (bytes-length (byte-buffer-bytes b)) largest-kept) (fx<= (byte-buffer-length b) largest-kept))
    (set-byte-buffer-bytes! b (make-bytes fresh-capacity)))
  (set-byte-buffer-length! b 0)
  (unless (null? (byte-buffer-segs b))
    (set-byte-buffer-mark! b 0)
    (set-byte-buffer-segs! b '())
    (set-byte-buffer-ext! b 0)
    (set-byte-buffer-borrows?! b #f)))
