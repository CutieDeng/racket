#lang racket/base
;; A growable byte buffer that writers append to and the caller reuses: clear it after its contents
;; are sent instead of allocating a new one per message (README §7 item 3).
;;
;; byte-buffer-add-ref! appends a byte string by reference: it is not copied, so the caller must not
;; change it until the buffer is taken, written or cleared. Large response content goes out this way
;; without being copied twice. byte-buffer-length is the fill of the storage (what writers index
;; into); byte-buffer-size also counts the referenced bytes.

(require racket/fixnum)

(provide make-byte-buffer
         byte-buffer?
         byte-buffer-length
         byte-buffer-size
         byte-buffer-bytes
         byte-buffer-add!
         byte-buffer-add-ref!
         byte-buffer-add-byte!
         byte-buffer-add-decimal!
         byte-buffer-add-hex!
         byte-buffer->bytes
         byte-buffer-take!
         byte-buffer-write!
         byte-buffer-clear!)

;; bytes: storage; only [0, length) holds data. When byte strings were added by reference:
;; segs, newest first, of (vector bytes start end), each a sealed part of the storage or a
;; referenced byte string; mark, where the unsealed part of the storage starts; ext, the referenced
;; byte count. The contents are the segs in order, then the storage from mark.
(struct byte-buffer ([bytes #:mutable] [length #:mutable] [mark #:mutable] [segs #:mutable] [ext #:mutable]))

(define (make-byte-buffer [capacity 256]) (byte-buffer (make-bytes (max capacity 16)) 0 0 '() 0))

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

(define (byte-buffer-add-ref! b bs [start 0] [end (bytes-length bs)])
  (when (fx< start end)
    (define fill (byte-buffer-length b))
    (define sealed (if (fx> fill (byte-buffer-mark b))
                       (cons (vector (byte-buffer-bytes b) (byte-buffer-mark b) fill) (byte-buffer-segs b))
                       (byte-buffer-segs b)))
    (set-byte-buffer-segs! b (cons (vector bs start end) sealed))
    (set-byte-buffer-mark! b fill)
    (set-byte-buffer-ext! b (fx+ (byte-buffer-ext b) (fx- end start)))))

(define (byte-buffer-add-byte! b x)
  (reserve! b 1)
  (bytes-set! (byte-buffer-bytes b) (byte-buffer-length b) x)
  (set-byte-buffer-length! b (fx+ (byte-buffer-length b) 1)))

(define digits #"0123456789abcdef")

;; n's digits written in place, last digit first
(define (add-digits! b n base)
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
        (define at (for/fold ([at 0]) ([v (in-list (reverse (byte-buffer-segs b)))])
                     (bytes-copy! out at (vector-ref v 0) (vector-ref v 1) (vector-ref v 2))
                     (fx+ at (fx- (vector-ref v 2) (vector-ref v 1)))))
        (bytes-copy! out at (byte-buffer-bytes b) (byte-buffer-mark b) (byte-buffer-length b))
        out)))

;; the contents, and the buffer emptied
(define (byte-buffer-take! b)
  (begin0 (byte-buffer->bytes b) (byte-buffer-clear! b)))

;; (write bytes start end) for each part of the contents in order, without copying, then the buffer
;; emptied. When write escapes, the buffer keeps its contents.
(define (byte-buffer-write! b write)
  (for ([v (in-list (reverse (byte-buffer-segs b)))])
    (write (vector-ref v 0) (vector-ref v 1) (vector-ref v 2)))
  (when (fx> (byte-buffer-length b) (byte-buffer-mark b))
    (write (byte-buffer-bytes b) (byte-buffer-mark b) (byte-buffer-length b)))
  (byte-buffer-clear! b))

(define (byte-buffer-clear! b)
  (set-byte-buffer-length! b 0)
  (unless (null? (byte-buffer-segs b))
    (set-byte-buffer-mark! b 0)
    (set-byte-buffer-segs! b '())
    (set-byte-buffer-ext! b 0)))
