#lang racket/base
;; The receiving part of a stream or of a CRYPTO stream: reassembly of data that arrives at any
;; offset, any number of times, and the final size (RFC 9000 §2.2, §4.5). Data at an offset already
;; received keeps the first copy. One buffer per stream, created by make-recv-buffer and changed in
;; place by the caller that owns it.
;;
;; Data in order goes on a queue; data past a gap waits in a balanced tree keyed by offset. An
;; insert costs the logarithm of the chunks waiting (plus the chunks its own range covers), whatever
;; order a peer sends in: one-byte frames at every other offset are no worse than any other data.
;; The number of chunks is not limited here: flow control limits the bytes, a chunk has at least one.

(require "../../wire/util/error.rkt")

(provide make-recv-buffer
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
         recv-buffer-complete?
         recv-buffer-finished?)

;; front, back: the chunks (bytes) in order from read-offset, as a queue: those of front, then those
;;   of back reversed; skip: bytes of the first chunk already read
;; ready-end: the offset after the last chunk of the queue
;; tree: chunks past a gap, disjoint, all after ready-end; held: bytes in the queue and the tree
;; discarding?: the data is not wanted (recv-buffer-discard!): nothing is held, data that arrives is
;;   checked and dropped
(struct recv-buffer ([front #:mutable] [back #:mutable] [skip #:mutable] [ready-end #:mutable]
                     [tree #:mutable] [held #:mutable]
                     [read-offset #:mutable] [max-offset #:mutable] [final-size #:mutable]
                     [discarding? #:mutable]))

(define (make-recv-buffer) (recv-buffer '() '() 0 0 #f 0 0 0 #f #f))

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
    (define (held! n) (set-recv-buffer-held! b (+ (recv-buffer-held b) n)))
    (cond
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
             (loop))))]))
  (max 0 (- end old-max)))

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
         (set-recv-buffer-skip! b 0)]
        [else (set-recv-buffer-skip! b (+ skip k))])
      (loop (- want k))))
  (get-output-bytes out))

;; The data is not wanted any more (the peer reset the stream): drops what is held, in order and
;; past a gap, and keeps nothing of what arrives later. recv-buffer-insert! and
;; recv-buffer-set-final-size! still check the final size and move the highest offset. Nothing is
;; readable afterwards.
(define (recv-buffer-discard! b)
  (set-recv-buffer-front! b '())
  (set-recv-buffer-back! b '())
  (set-recv-buffer-skip! b 0)
  (set-recv-buffer-tree! b #f)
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
