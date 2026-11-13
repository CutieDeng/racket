#lang racket/base
;; QUIC variable-length integers (RFC 9000 §16) and a cursor over received bytes.
;;
;; The cursor is created by the caller for one parse (local mutable state); reading past its end
;; raises exn:fail:quic with the cursor's error code (FRAME_ENCODING_ERROR unless the caller says
;; otherwise, e.g. TRANSPORT_PARAMETER_ERROR while decoding transport parameters).

(require "error.rkt")

(provide MAX-VARINT
         varint-length
         write-varint
         varint->bytes
         (struct-out cursor)
         make-cursor
         cursor-remaining
         cursor-done?
         read-u8
         read-uint
         read-varint
         read-bytes*
         read-rest)

(define MAX-VARINT (sub1 (expt 2 62)))

(define (varint-length n)
  (cond
    [(not (exact-nonnegative-integer? n)) (raise-argument-error 'varint-length "exact-nonnegative-integer?" n)]
    [(< n 64) 1]
    [(< n 16384) 2]
    [(< n 1073741824) 4]
    [(<= n MAX-VARINT) 8]
    [else (raise-argument-error 'varint-length "integer below 2^62" n)]))

;; #:length forces a longer encoding (a Length field written before its value is known)
(define (write-varint n out #:length [len (varint-length n)])
  (unless (memv len '(1 2 4 8)) (raise-argument-error 'write-varint "(or/c 1 2 4 8)" len))
  (when (< len (varint-length n)) (raise-arguments-error 'write-varint "value does not fit" "value" n "length" len))
  (define prefix (case len [(1) 0] [(2) 1] [(4) 2] [(8) 3]))
  (define v (bitwise-ior n (arithmetic-shift prefix (- (* 8 len) 2))))
  (for ([i (in-range (sub1 len) -1 -1)])
    (write-byte (bitwise-and (arithmetic-shift v (* -8 i)) #xff) out)))

(define (varint->bytes n #:length [len (varint-length n)])
  (define out (open-output-bytes))
  (write-varint n out #:length len)
  (get-output-bytes out))

;; ---- cursor
(struct cursor (bytes [pos #:mutable] end code))

(define (make-cursor bs [start 0] [end (bytes-length bs)] #:error-code [code FRAME_ENCODING_ERROR])
  (cursor bs start end code))

(define (cursor-remaining c) (- (cursor-end c) (cursor-pos c)))
(define (cursor-done? c) (= (cursor-pos c) (cursor-end c)))

(define (need c n what)
  (when (> n (cursor-remaining c))
    (raise-quic-error (cursor-code c) #f "~a: need ~a bytes, ~a left" what n (cursor-remaining c))))

(define (read-u8 c [what "byte"])
  (need c 1 what)
  (define b (bytes-ref (cursor-bytes c) (cursor-pos c)))
  (set-cursor-pos! c (add1 (cursor-pos c)))
  b)

;; big-endian unsigned integer of n bytes
(define (read-uint c n [what "integer"])
  (need c n what)
  (define bs (cursor-bytes c))
  (define p (cursor-pos c))
  (set-cursor-pos! c (+ p n))
  (for/fold ([v 0]) ([i (in-range n)]) (bitwise-ior (arithmetic-shift v 8) (bytes-ref bs (+ p i)))))

(define (read-varint c [what "variable-length integer"])
  (need c 1 what)
  (define len (arithmetic-shift 1 (arithmetic-shift (bytes-ref (cursor-bytes c) (cursor-pos c)) -6)))
  (need c len what)
  (define v (read-uint c len what))
  (bitwise-and v (sub1 (arithmetic-shift 1 (- (* 8 len) 2)))))

(define (read-bytes* c n [what "bytes"])
  (need c n what)
  (define p (cursor-pos c))
  (set-cursor-pos! c (+ p n))
  (subbytes (cursor-bytes c) p (+ p n)))

(define (read-rest c)
  (read-bytes* c (cursor-remaining c)))
