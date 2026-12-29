#lang racket/base
;; The receiving part of a stream or of a CRYPTO stream: reassembly of data that arrives at any
;; offset, any number of times, and the final size (RFC 9000 §2.2, §4.5). Data at an offset already
;; received keeps the first copy. One buffer per stream, created by make-recv-buffer and changed in
;; place by the caller that owns it.
;;
;; Data in order goes on a queue; data past a gap waits in a balanced tree keyed by offset. An
;; insert costs the logarithm of the chunks waiting (plus the chunks its own range covers), whatever
;; order a peer sends in: one-byte frames at every other offset are no worse than any other data.
;;
;; Flow control limits the stream offsets a peer may use, not what they cost to keep: a chunk costs
;; CHUNK-COST bytes besides its data. So the cost is counted, and when it is more than `factor`
;; times the span of offsets the buffer covers (read-offset to max-offset), the chunks are moved
;; into a ring: one byte string for the span and a bitmap of the offsets received, which costs at
;; most 9/4 of the span however small the pieces are. The chunks come back once everything held is
;; read. No data is refused, so reordering never costs a peer the connection. A buffer's memory is
;; at most factor times its span, or SMALL-COST where that is more; over the streams of a connection
;; the spans add up to at most the connection's flow-control window.

(require "../../wire/util/error.rkt")

(provide DEFAULT-REASSEMBLY-FACTOR
         MIN-REASSEMBLY-FACTOR
         make-recv-buffer
         recv-buffer?
         recv-buffer-insert!
         recv-buffer-set-final-size!
         recv-buffer-readable
         recv-buffer-read!
         recv-buffer-discard!
         recv-buffer-read-offset
         recv-buffer-max-offset
         recv-buffer-final-size
         recv-buffer-buffered
         recv-buffer-cost
         recv-buffer-complete?
         recv-buffer-finished?)

;; front, back: the chunks (bytes) in order from read-offset, as a queue: those of front, then those
;;   of back reversed; skip: bytes of the first chunk already read
;; ready-end: the offset after the last chunk of the queue
;; tree: chunks past a gap, disjoint, all after ready-end; held: bytes in the queue and the tree, or
;;   in the ring; chunks: how many chunks are in the queue and the tree
;; ring: #f, or a ring that holds everything instead of the queue and the tree (both empty then)
;; discarding?: the data is not wanted (recv-buffer-discard!): nothing is held, data that arrives is
;;   checked and dropped
(struct recv-buffer ([front #:mutable] [back #:mutable] [skip #:mutable] [ready-end #:mutable]
                     [tree #:mutable] [held #:mutable] [chunks #:mutable] [ring #:mutable] factor
                     [read-offset #:mutable] [max-offset #:mutable] [final-size #:mutable]
                     [discarding? #:mutable]))

(define DEFAULT-REASSEMBLY-FACTOR 4)
(define MIN-REASSEMBLY-FACTOR 3)   ; a ring costs up to 9/4 of the span, so moving to it is a gain

(define (make-recv-buffer #:reassembly-factor [factor DEFAULT-REASSEMBLY-FACTOR])
  (recv-buffer '() '() 0 0 #f 0 0 #f factor 0 0 #f #f))

;; what a chunk costs besides its bytes: a tree node or a pair, and the header of the byte string
(define CHUNK-COST 64)
;; below this cost chunks are left alone
(define SMALL-COST 1024)

;; memory the data held takes, in bytes
(define (recv-buffer-cost b)
  (define r (recv-buffer-ring b))
  (if r
      (+ (bytes-length (ring-data r)) (bytes-length (ring-bits r)))
      (+ (recv-buffer-held b) (* CHUNK-COST (recv-buffer-chunks b)))))

(define (span b) (- (recv-buffer-max-offset b) (recv-buffer-read-offset b)))

;; ---- an AVL tree from offset to chunk; #f is the empty tree

(struct node (k v l r h))

(define (height t) (if t (node-h t) 0))
(define (mk k v l r) (node k v l r (add1 (max (height l) (height r)))))

;; a tree of l, (k v), r, where the heights of l and r differ by at most two
(define (balance k v l r)
  (define hl (height l))
  (define hr (height r))
  (cond
    [(> hl (add1 hr))
     (cond
       [(>= (height (node-l l)) (height (node-r l)))
        (mk (node-k l) (node-v l) (node-l l) (mk k v (node-r l) r))]
       [else
        (define lr (node-r l))
        (mk (node-k lr) (node-v lr) (mk (node-k l) (node-v l) (node-l l) (node-l lr)) (mk k v (node-r lr) r))])]
    [(> hr (add1 hl))
     (cond
       [(>= (height (node-r r)) (height (node-l r)))
        (mk (node-k r) (node-v r) (mk k v l (node-l r)) (node-r r))]
       [else
        (define rl (node-l r))
        (mk (node-k rl) (node-v rl) (mk k v l (node-l rl)) (mk (node-k r) (node-v r) (node-r rl) (node-r r)))])]
    [else (mk k v l r)]))

;; k is not in t
(define (tree-insert t k v)
  (cond
    [(not t) (node k v #f #f 1)]
    [(< k (node-k t)) (balance (node-k t) (node-v t) (tree-insert (node-l t) k v) (node-r t))]
    [else (balance (node-k t) (node-v t) (node-l t) (tree-insert (node-r t) k v))]))

(define (tree-min t) (if (node-l t) (tree-min (node-l t)) t))

(define (tree-remove-min t)
  (if (node-l t)
      (balance (node-k t) (node-v t) (tree-remove-min (node-l t)) (node-r t))
      (node-r t)))

;; the node with the greatest key at or below k, or #f
(define (tree-floor t k)
  (let loop ([t t] [best #f])
    (cond
      [(not t) best]
      [(< k (node-k t)) (loop (node-l t) best)]
      [else (loop (node-r t) t)])))

;; the node with the least key at or above k, or #f
(define (tree-ceiling t k)
  (let loop ([t t] [best #f])
    (cond
      [(not t) best]
      [(> k (node-k t)) (loop (node-r t) best)]
      [else (loop (node-l t) t)])))

(define (node-end n) (+ (node-k n) (bytes-length (node-v n))))

;; ---- a ring: the byte at stream offset o is data[o mod cap], received when bit (o mod cap) of
;; `bits` is set. cap is a multiple of 8, so a byte of bits never spans the wrap.

(struct ring (data bits cap))

;; a ring for n bytes, with half as much again to grow
(define (make-ring n)
  (define cap (* 8 (quotient (+ (max 64 (quotient (* 3 n) 2)) 7) 8)))
  (ring (make-bytes cap) (make-bytes (quotient cap 8) 0) cap))

(define (bit-set? bits i)
  (not (eq? 0 (bitwise-and (bytes-ref bits (arithmetic-shift i -3)) (arithmetic-shift 1 (bitwise-and i 7))))))

;; the first index in [i, end) whose bit is set (want-set? #t) or clear, or end
(define (next-bit bits i end want-set?)
  (define skip (if want-set? 0 255))   ; a byte without such a bit
  (let loop ([i i])
    (cond
      [(>= i end) end]
      [(and (eq? 0 (bitwise-and i 7)) (eq? skip (bytes-ref bits (arithmetic-shift i -3)))) (loop (+ i 8))]
      [(eq? want-set? (bit-set? bits i)) i]
      [else (loop (add1 i))])))

(define (change-bits! bits i end set?)
  (define full (if set? 255 0))
  (let loop ([i i])
    (when (< i end)
      (define j (arithmetic-shift i -3))
      (cond
        [(and (eq? 0 (bitwise-and i 7)) (<= (+ i 8) end))
         (bytes-set! bits j full)
         (loop (+ i 8))]
        [else
         (define mask (arithmetic-shift 1 (bitwise-and i 7)))
         (define old (bytes-ref bits j))
         (bytes-set! bits j (if set? (bitwise-ior old mask) (bitwise-and old (- 255 mask))))
         (loop (add1 i))]))))

;; (f i n o) for each run of [from, to) without a wrap: n bytes at index i, stream offset o
(define (for-each-run r from to f)
  (define cap (ring-cap r))
  (let loop ([o from])
    (when (< o to)
      (define i (modulo o cap))
      (define n (min (- to o) (- cap i)))
      (f i n o)
      (loop (+ o n)))))

;; puts src[start, end) at offset, except where a byte was received before; returns how many bytes
;; were new. The ring has room: the span fits its cap.
(define (ring-store! r offset src start end)
  (define bits (ring-bits r))
  (define new 0)
  (for-each-run
   r offset (+ offset (- end start))
   (lambda (i n o)
     (define stop (+ i n))
     (define src-of-i (+ start (- o offset) (- i)))
     (let loop ([j i])
       (define a (next-bit bits j stop #f))
       (when (< a stop)
         (define z (next-bit bits a stop #t))
         (bytes-copy! (ring-data r) a src (+ src-of-i a) (+ src-of-i z))
         (change-bits! bits a z #t)
         (set! new (+ new (- z a)))
         (loop z)))))
  new)

;; the end of the run received from offset `from`, at most `to`
(define (ring-run-end r from to)
  (define cap (ring-cap r))
  (let loop ([o from])
    (cond
      [(>= o to) to]
      [else
       (define i (modulo o cap))
       (define n (min (- to o) (- cap i)))
       (define j (next-bit (ring-bits r) i (+ i n) #f))
       (if (< j (+ i n)) (+ o (- j i)) (loop (+ o n)))])))

;; the n bytes at offset, all received; they leave the ring
(define (ring-take! r offset n)
  (define out (make-bytes n))
  (for-each-run
   r offset (+ offset n)
   (lambda (i k o)
     (bytes-copy! out (- o offset) (ring-data r) i (+ i k))
     (change-bits! (ring-bits r) i (+ i k) #f)))
  out)

;; a ring for [from, from + n) with the contents of r, which are all at or after `from` and within
;; its cap
(define (ring-resize r from n)
  (define new (make-ring n))
  (for-each-run
   r from (+ from (min n (ring-cap r)))
   (lambda (i n o)
     (define stop (+ i n))
     (let loop ([j i])
       (define a (next-bit (ring-bits r) j stop #t))
       (when (< a stop)
         (define z (next-bit (ring-bits r) a stop #f))
         (ring-store! new (+ o (- a i)) (ring-data r) a z)
         (loop z)))))
  new)

;; ---- the buffer

(define (final-size-error fmt . args) (apply raise-quic-error FINAL_SIZE_ERROR #f fmt args))

;; final-size checks shared by STREAM with FIN and RESET_STREAM
(define (check-final! b n)
  (define known (recv-buffer-final-size b))
  (when (and known (not (= known n))) (final-size-error "final size ~a, earlier ~a" n known))
  (when (< n (recv-buffer-max-offset b)) (final-size-error "final size ~a below data received up to ~a" n (recv-buffer-max-offset b)))
  (set-recv-buffer-final-size! b n))

(define (push-ready! b chunk)
  (set-recv-buffer-back! b (cons chunk (recv-buffer-back b)))
  (set-recv-buffer-ready-end! b (+ (recv-buffer-ready-end b) (bytes-length chunk))))

;; Data at offset; fin?: it ends the stream. Returns how far the highest offset received moved (the
;; amount that counts against connection-level flow control). Raises FINAL_SIZE_ERROR.
(define (recv-buffer-insert! b offset data fin?)
  (define end (+ offset (bytes-length data)))
  (if fin?
      (check-final! b end)
      (let ([known (recv-buffer-final-size b)])
        (when (and known (> end known)) (final-size-error "data up to ~a past the final size ~a" end known))))
  (define old-max (recv-buffer-max-offset b))
  (when (> end old-max) (set-recv-buffer-max-offset! b end))
  ;; everything before ready-end has been received
  (define start (max offset (recv-buffer-ready-end b)))
  (when (and (< start end) (not (recv-buffer-discarding? b)))
    (define t0 (recv-buffer-tree b))
    (define (piece from to) (subbytes data (- from offset) (- to offset)))
    (define (held! n)
      (set-recv-buffer-held! b (+ (recv-buffer-held b) n))
      (set-recv-buffer-chunks! b (add1 (recv-buffer-chunks b))))
    (cond
      [(recv-buffer-ring b)
       (when (> (span b) (ring-cap (recv-buffer-ring b)))
         (set-recv-buffer-ring! b (ring-resize (recv-buffer-ring b) (recv-buffer-read-offset b) (span b))))
       (define r (recv-buffer-ring b))
       (set-recv-buffer-held! b (+ (recv-buffer-held b) (ring-store! r start data (- start offset) (bytes-length data))))
       (set-recv-buffer-ready-end! b (ring-run-end r (recv-buffer-ready-end b) (recv-buffer-max-offset b)))]
      [(and (not t0) (= start (recv-buffer-ready-end b)))
       ;; in order, nothing waiting
       (held! (- end start))
       (push-ready! b (piece start end))]
      [else
       ;; the parts of [start, end) that no waiting chunk covers go into the tree
       (define before (and t0 (tree-floor t0 start)))
       (let loop ([pos (if (and before (> (node-end before) start)) (node-end before) start)] [t t0])
         (define next (and t0 (< pos end) (tree-ceiling t0 pos)))
         (cond
           [(>= pos end) (set-recv-buffer-tree! b t)]
           [(or (not next) (>= (node-k next) end))
            (held! (- end pos))
            (set-recv-buffer-tree! b (tree-insert t pos (piece pos end)))]
           [(< pos (node-k next))
            (held! (- (node-k next) pos))
            (loop (node-end next) (tree-insert t pos (piece pos (node-k next))))]
           [else (loop (node-end next) t)]))
       ;; chunks that are in order now move to the queue
       (let loop ()
         (define t (recv-buffer-tree b))
         (when t
           (define m (tree-min t))
           (when (= (node-k m) (recv-buffer-ready-end b))
             (set-recv-buffer-tree! b (tree-remove-min t))
             (push-ready! b (node-v m))
             (loop))))])
    (limit-cost! b))
  (max 0 (- end old-max)))

;; moves the chunks into a ring when they cost too much for the offsets they cover
(define (limit-cost! b)
  (unless (recv-buffer-ring b)
    (define cost (recv-buffer-cost b))
    (when (and (> cost SMALL-COST) (> cost (* (recv-buffer-factor b) (span b))))
      (define r (make-ring (span b)))
      (define (store! o chunk skip) (ring-store! r o chunk skip (bytes-length chunk)))
      (for/fold ([o (recv-buffer-read-offset b)] [skip (recv-buffer-skip b)] #:result (void))
                ([chunk (in-list (append (recv-buffer-front b) (reverse (recv-buffer-back b))))])
        (store! o chunk skip)
        (values (+ o (- (bytes-length chunk) skip)) 0))
      (let loop ([t (recv-buffer-tree b)])
        (when t
          (loop (node-l t))
          (store! (node-k t) (node-v t) 0)
          (loop (node-r t))))
      (drop-chunks! b)
      (set-recv-buffer-ring! b r))))

(define (drop-chunks! b)
  (set-recv-buffer-front! b '())
  (set-recv-buffer-back! b '())
  (set-recv-buffer-skip! b 0)
  (set-recv-buffer-tree! b #f)
  (set-recv-buffer-chunks! b 0))

;; RESET_STREAM: the final size without data. Returns how far the highest offset moved.
(define (recv-buffer-set-final-size! b n)
  (check-final! b n)
  (define old-max (recv-buffer-max-offset b))
  (set-recv-buffer-max-offset! b n)
  (- n old-max))

;; bytes available to read in order
(define (recv-buffer-readable b) (- (recv-buffer-ready-end b) (recv-buffer-read-offset b)))

;; up to n bytes in order (#"" when none)
(define (recv-buffer-read! b n)
  (if (recv-buffer-ring b) (read-ring! b n) (read-chunks! b n)))

(define (read-ring! b n)
  (define r (recv-buffer-ring b))
  (define from (recv-buffer-read-offset b))
  (define k (min n (recv-buffer-readable b)))
  (define bs (ring-take! r from k))
  (set-recv-buffer-read-offset! b (+ from k))
  (set-recv-buffer-held! b (- (recv-buffer-held b) k))
  (cond
    [(zero? (recv-buffer-held b)) (set-recv-buffer-ring! b #f)]
    [(< (* 2 (max 64 (span b))) (ring-cap r))
     (set-recv-buffer-ring! b (ring-resize r (+ from k) (span b)))])
  bs)

(define (read-chunks! b n)
  (define out (open-output-bytes))
  (let loop ([want (min n (recv-buffer-readable b))])
    (when (> want 0)
      (when (null? (recv-buffer-front b))
        (set-recv-buffer-front! b (reverse (recv-buffer-back b)))
        (set-recv-buffer-back! b '()))
      (define data (car (recv-buffer-front b)))
      (define skip (recv-buffer-skip b))
      (define k (min want (- (bytes-length data) skip)))
      (write-bytes data out skip (+ skip k))
      (set-recv-buffer-read-offset! b (+ (recv-buffer-read-offset b) k))
      (set-recv-buffer-held! b (- (recv-buffer-held b) k))
      (cond
        [(= (+ skip k) (bytes-length data))
         (set-recv-buffer-front! b (cdr (recv-buffer-front b)))
         (set-recv-buffer-chunks! b (sub1 (recv-buffer-chunks b)))
         (set-recv-buffer-skip! b 0)]
        [else (set-recv-buffer-skip! b (+ skip k))])
      (loop (- want k))))
  (limit-cost! b)
  (get-output-bytes out))

;; The data is not wanted any more (the peer reset the stream): drops what is held, in order and
;; past a gap, and keeps nothing of what arrives later. recv-buffer-insert! and
;; recv-buffer-set-final-size! still check the final size and move the highest offset. Nothing is
;; readable afterwards.
(define (recv-buffer-discard! b)
  (drop-chunks! b)
  (set-recv-buffer-ring! b #f)
  (set-recv-buffer-held! b 0)
  (set-recv-buffer-read-offset! b (recv-buffer-ready-end b))
  (set-recv-buffer-discarding?! b #t))

;; bytes held: received and not read
(define (recv-buffer-buffered b) (recv-buffer-held b))

;; all data up to the final size received (RFC 9000 §3.2 "Data Recvd")
(define (recv-buffer-complete? b)
  (define n (recv-buffer-final-size b))
  (and n (= (recv-buffer-ready-end b) n)))

;; all of it read
(define (recv-buffer-finished? b)
  (define n (recv-buffer-final-size b))
  (and n (= (recv-buffer-read-offset b) n)))
