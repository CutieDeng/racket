#lang racket/base
;; A growable byte buffer that writers append to and the caller reuses: clear it after its contents
;; are sent instead of allocating a new one per message (README §7 item 3).

(require racket/fixnum)

(provide make-byte-buffer
         byte-buffer?
         byte-buffer-length
         byte-buffer-bytes
         byte-buffer-add!
         byte-buffer-add-byte!
         byte-buffer-add-decimal!
         byte-buffer-add-hex!
         byte-buffer->bytes
         byte-buffer-take!
         byte-buffer-clear!)

;; bytes: storage; only [0, length) holds data
(struct byte-buffer ([bytes #:mutable] [length #:mutable]))

(define (make-byte-buffer [capacity 256]) (byte-buffer (make-bytes (max capacity 16)) 0))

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

(define (byte-buffer-add-byte! b x)
  (reserve! b 1)
  (bytes-set! (byte-buffer-bytes b) (byte-buffer-length b) x)
  (set-byte-buffer-length! b (fx+ (byte-buffer-length b) 1)))

(define (add-digits! b n base)
  (define digits #"0123456789abcdef")
  (let loop ([n n] [acc '()])
    (if (< n base)
        (for ([d (in-list (cons n acc))]) (byte-buffer-add-byte! b (bytes-ref digits d)))
        (loop (quotient n base) (cons (remainder n base) acc)))))

(define (byte-buffer-add-decimal! b n) (add-digits! b n 10))
(define (byte-buffer-add-hex! b n) (add-digits! b n 16))

(define (byte-buffer->bytes b) (subbytes (byte-buffer-bytes b) 0 (byte-buffer-length b)))

;; the contents, and the buffer emptied
(define (byte-buffer-take! b)
  (begin0 (byte-buffer->bytes b) (set-byte-buffer-length! b 0)))

(define (byte-buffer-clear! b) (set-byte-buffer-length! b 0))
