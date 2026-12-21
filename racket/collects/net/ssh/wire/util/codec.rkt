#lang racket/base
;; The data types of RFC 4251 §5: writers return byte strings; a reader walks over a byte string and
;; fails with a protocol error on anything malformed or truncated.

(require racket/string
         "error.rkt")

(provide u8 u32 u64 bool sstring mpint mpint-bytes name-list
         make-reader reader? reader-left reader-pos
         rd-u8 rd-bool rd-u32 rd-u64 rd-raw rd-string rd-text rd-mpint rd-mpint-bytes rd-names rd-rest rd-end
         strip-zeros left-pad bytes->nat nat->bytes)

;; ---- numbers as big-endian bytes

(define (bytes->nat bs)
  ;; by halves, so that long numbers do not take quadratic time
  (let loop ([s 0] [e (bytes-length bs)])
    (if (<= (- e s) 8)
        (for/fold ([n 0]) ([i (in-range s e)]) (+ (* n 256) (bytes-ref bs i)))
        (let ([m (quotient (+ s e) 2)])
          (bitwise-ior (arithmetic-shift (loop s m) (* 8 (- e m))) (loop m e))))))

;; n >= 0 in `size` bytes, or in the fewest bytes (none for 0)
(define (nat->bytes n [size (quotient (+ (integer-length n) 7) 8)])
  (unless (<= (integer-length n) (* 8 size)) (raise-arguments-error 'nat->bytes "number too large" "size" size))
  (define out (make-bytes size))
  (let loop ([n n] [s 0] [e size])
    (if (<= (- e s) 8)
        (for ([i (in-range (sub1 e) (sub1 s) -1)] [k (in-naturals)])
          (bytes-set! out i (bitwise-and (arithmetic-shift n (* -8 k)) 255)))
        (let* ([m (quotient (+ s e) 2)] [low (* 8 (- e m))])
          (loop (arithmetic-shift n (- low)) s m)
          (loop (bitwise-and n (sub1 (arithmetic-shift 1 low))) m e))))
  out)

(define (strip-zeros bs)
  (let loop ([i 0])
    (if (and (< i (bytes-length bs)) (eq? 0 (bytes-ref bs i))) (loop (add1 i)) (subbytes bs i))))

;; the number in bs as exactly n bytes, or #f if it needs more
(define (left-pad bs n)
  (define s (strip-zeros bs))
  (and (<= (bytes-length s) n) (bytes-append (make-bytes (- n (bytes-length s)) 0) s)))

;; ---- writers

(define (u8 n) (bytes n))
(define (bool b) (if b #"\1" #"\0"))
(define (u32 n) (integer->integer-bytes n 4 #f #t))
(define (u64 n) (integer->integer-bytes n 8 #f #t))
;; bytes, or a string sent as UTF-8
(define (sstring v)
  (define b (if (string? v) (string->bytes/utf-8 v) v))
  (bytes-append (u32 (bytes-length b)) b))
;; a nonnegative number given as big-endian bytes (never made a bignum: it can be a secret)
(define (mpint-bytes bs)
  (define s (strip-zeros bs))
  (if (and (positive? (bytes-length s)) (>= (bytes-ref s 0) 128))
      (bytes-append (u32 (add1 (bytes-length s))) #"\0" s)
      (sstring s)))
(define (mpint n) (mpint-bytes (nat->bytes n)))
(define (name-list names) (sstring (string-join names ",")))

;; ---- reader

(struct reader (bs [pos #:mutable] end))
(define (make-reader bs [start 0] [end (bytes-length bs)]) (reader bs start end))
(define (reader-left r) (- (reader-end r) (reader-pos r)))

(define (take! r n)
  (define p (reader-pos r))
  (when (> n (- (reader-end r) p)) (ssh-fail DISCONNECT-PROTOCOL-ERROR "truncated message"))
  (set-reader-pos! r (+ p n))
  p)

(define (rd-u8 r) (bytes-ref (reader-bs r) (take! r 1)))
(define (rd-bool r) (not (eq? 0 (rd-u8 r))))
(define (rd-u32 r) (let ([p (take! r 4)]) (integer-bytes->integer (reader-bs r) #f #t p (+ p 4))))
(define (rd-u64 r) (let ([p (take! r 8)]) (integer-bytes->integer (reader-bs r) #f #t p (+ p 8))))
(define (rd-raw r n) (let ([p (take! r n)]) (subbytes (reader-bs r) p (+ p n))))
(define (rd-string r) (rd-raw r (rd-u32 r)))
(define (rd-text r)
  ;; text shown to people or compared; invalid UTF-8 is malformed
  (define b (rd-string r))
  (or (bytes->string/utf-8* b) (ssh-fail DISCONNECT-PROTOCOL-ERROR "invalid UTF-8 in a message")))
(define (bytes->string/utf-8* b)
  (and (bytes-utf-8-length b) (bytes->string/utf-8 b)))

;; an mpint that must be nonnegative and minimally encoded, as big-endian bytes without leading zeros
(define (rd-mpint-bytes r)
  (define b (rd-string r))
  (define n (bytes-length b))
  (cond
    [(zero? n) b]
    [(>= (bytes-ref b 0) 128) (ssh-fail DISCONNECT-PROTOCOL-ERROR "negative number in a message")]
    [(and (eq? 0 (bytes-ref b 0)) (or (= n 1) (< (bytes-ref b 1) 128)))
     (ssh-fail DISCONNECT-PROTOCOL-ERROR "number with extra leading zeros in a message")]
    [(eq? 0 (bytes-ref b 0)) (subbytes b 1)]
    [else b]))
(define (rd-mpint r) (bytes->nat (rd-mpint-bytes r)))

;; names are nonempty printable US-ASCII without commas (RFC 4251 §6)
(define (rd-names r)
  (define b (rd-string r))
  (cond
    [(zero? (bytes-length b)) '()]
    [(regexp-match? #px#"^[!-+\\--~]+(?:,[!-+\\--~]+)*$" b)
     (string-split (bytes->string/latin-1 b) "," #:trim? #f)]
    [else (ssh-fail DISCONNECT-PROTOCOL-ERROR "malformed name list")]))

(define (rd-rest r) (rd-raw r (reader-left r)))
(define (rd-end r)
  (unless (zero? (reader-left r)) (ssh-fail DISCONNECT-PROTOCOL-ERROR "extra data at the end of a message")))
