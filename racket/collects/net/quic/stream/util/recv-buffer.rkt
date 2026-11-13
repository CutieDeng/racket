#lang racket/base
;; The receiving part of a stream or of a CRYPTO stream: reassembly of data that arrives at any
;; offset, any number of times, and the final size (RFC 9000 §2.2, §4.5). Data at an offset already
;; received keeps the first copy. One buffer per stream, created by make-recv-buffer and changed in
;; place by the caller that owns it.

(require "../../wire/util/error.rkt")

(provide make-recv-buffer
         recv-buffer?
         recv-buffer-insert!
         recv-buffer-set-final-size!
         recv-buffer-readable
         recv-buffer-read!
         recv-buffer-read-offset
         recv-buffer-max-offset
         recv-buffer-final-size
         recv-buffer-buffered
         recv-buffer-complete?
         recv-buffer-finished?)

;; chunks: sorted list of (offset . bytes), disjoint, all at or after read-offset
(struct recv-buffer ([chunks #:mutable] [read-offset #:mutable] [max-offset #:mutable] [final-size #:mutable]))

(define (make-recv-buffer) (recv-buffer '() 0 0 #f))

(define (final-size-error fmt . args) (apply raise-quic-error FINAL_SIZE_ERROR #f fmt args))

;; final-size checks shared by STREAM with FIN and RESET_STREAM
(define (check-final! b n)
  (define known (recv-buffer-final-size b))
  (when (and known (not (= known n))) (final-size-error "final size ~a, earlier ~a" n known))
  (when (< n (recv-buffer-max-offset b)) (final-size-error "final size ~a below data received up to ~a" n (recv-buffer-max-offset b)))
  (set-recv-buffer-final-size! b n))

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
  (define start (max offset (recv-buffer-read-offset b)))
  (when (< start end)
    (define pieces
      (let loop ([cs (recv-buffer-chunks b)] [pos start] [acc '()])
        (cond
          [(>= pos end) acc]
          [(or (null? cs) (>= (car (car cs)) end)) (cons (cons pos end) acc)]
          [else
           (define cs0 (car (car cs)))
           (define ce (+ cs0 (bytes-length (cdr (car cs)))))
           (cond
             [(<= ce pos) (loop (cdr cs) pos acc)]
             [(< pos cs0) (loop (cdr cs) ce (cons (cons pos cs0) acc))]
             [else (loop (cdr cs) ce acc)])])))
    (unless (null? pieces)
      (set-recv-buffer-chunks!
       b (sort (append (for/list ([p (in-list pieces)])
                         (cons (car p) (subbytes data (- (car p) offset) (- (cdr p) offset))))
                       (recv-buffer-chunks b))
               < #:key car))))
  (max 0 (- end old-max)))

;; RESET_STREAM: the final size without data. Returns how far the highest offset moved.
(define (recv-buffer-set-final-size! b n)
  (check-final! b n)
  (define old-max (recv-buffer-max-offset b))
  (set-recv-buffer-max-offset! b n)
  (- n old-max))

;; bytes available to read in order
(define (recv-buffer-readable b)
  (let loop ([cs (recv-buffer-chunks b)] [pos (recv-buffer-read-offset b)])
    (if (and (pair? cs) (= (car (car cs)) pos))
        (loop (cdr cs) (+ pos (bytes-length (cdr (car cs)))))
        (- pos (recv-buffer-read-offset b)))))

;; up to n bytes in order (#"" when none)
(define (recv-buffer-read! b n)
  (define out (open-output-bytes))
  (let loop ([cs (recv-buffer-chunks b)] [want n])
    (cond
      [(and (pair? cs) (> want 0) (= (car (car cs)) (recv-buffer-read-offset b)))
       (define data (cdr (car cs)))
       (define k (min want (bytes-length data)))
       (write-bytes data out 0 k)
       (set-recv-buffer-read-offset! b (+ (recv-buffer-read-offset b) k))
       (cond
         [(= k (bytes-length data)) (loop (cdr cs) (- want k))]
         [else (set-recv-buffer-chunks! b (cons (cons (recv-buffer-read-offset b) (subbytes data k)) (cdr cs)))])]
      [else (set-recv-buffer-chunks! b cs)]))
  (get-output-bytes out))

;; bytes held: received and not read
(define (recv-buffer-buffered b)
  (for/sum ([c (in-list (recv-buffer-chunks b))]) (bytes-length (cdr c))))

;; all data up to the final size received (RFC 9000 §3.2 "Data Recvd")
(define (recv-buffer-complete? b)
  (define n (recv-buffer-final-size b))
  (and n (= (+ (recv-buffer-read-offset b) (recv-buffer-readable b)) n)))

;; all of it read
(define (recv-buffer-finished? b)
  (define n (recv-buffer-final-size b))
  (and n (= (recv-buffer-read-offset b) n)))
