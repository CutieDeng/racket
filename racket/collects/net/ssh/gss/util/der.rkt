#lang racket/base
;; The part of DER that Kerberos needs (RFC 4120 §5): writers return bytes, readers take them apart.

(provide der-value der-seq der-field der-app
         der-int der-octets der-string der-time der-flags
         (struct-out exn:fail:krb5)
         krb5-fail malformed
         der-split
         der-expect der-fields der-items field
         ->int ->octets ->string ->time ->flags)

;; code: Kerberos error number, a symbol, or #f
(struct exn:fail:krb5 exn:fail (code))
(define (krb5-fail code fmt . args) (raise (exn:fail:krb5 (string-append "Kerberos: " (apply format fmt args)) (current-continuation-marks) code)))
(define (malformed) (krb5-fail 'malformed "malformed message"))

;; ---- writers; tag: the whole byte

(define (der-value tag content)
  (define n (bytes-length content))
  (bytes-append (bytes tag)
                (cond [(< n 128) (bytes n)] [(< n 256) (bytes 129 n)] [(< n 65536) (bytes-append (bytes 130) (integer->integer-bytes n 2 #f #t))]
                      [else (bytes-append (bytes 132) (integer->integer-bytes n 4 #f #t))])
                content))
(define (der-seq . parts) (der-value #x30 (apply bytes-append parts)))
(define (der-field n v) (der-value (+ #xA0 n) v))
(define (der-app n v) (der-value (+ #x60 n) v))
(define (der-int v)
  (define n (add1 (quotient (integer-length v) 8)))
  (der-value 2 (apply bytes (for/list ([i (in-range (sub1 n) -1 -1)]) (bitwise-and 255 (arithmetic-shift v (* -8 i)))))))
(define (der-octets b) (der-value 4 b))
(define (der-string s) (der-value #x1B (string->bytes/latin-1 s)))
(define (two n) (if (< n 10) (format "0~a" n) (number->string n)))
(define (der-time seconds)
  (define d (seconds->date seconds #f))
  (der-value #x18 (string->bytes/latin-1 (format "~a~a~a~a~a~aZ" (date-year d) (two (date-month d)) (two (date-day d)) (two (date-hour d)) (two (date-minute d)) (two (date-second d))))))
(define (der-flags v) (der-value 3 (bytes-append #"\0" (integer->integer-bytes v 4 #f #t))))

;; ---- readers

;; the value at pos -> (values tag content end)
(define (der-split bs [pos 0])
  (define size (bytes-length bs))
  (unless (<= (+ pos 2) size) (malformed))
  (define b (bytes-ref bs (add1 pos)))
  (define k (if (< b 128) 0 (- b 128)))
  (unless (and (not (= b 128)) (<= k 4) (<= (+ pos 2 k) size)) (malformed))
  (define n (if (zero? k) b (for/fold ([n 0]) ([i k]) (+ (* 256 n) (bytes-ref bs (+ pos 2 i))))))
  (define start (+ pos 2 k))
  (unless (<= n (- size start)) (malformed))
  (values (bytes-ref bs pos) (subbytes bs start (+ start n)) (+ start n)))
;; bs is one value with this tag -> its content
(define (der-expect tag bs)
  (define-values (t content end) (der-split bs))
  (unless (and (= t tag) (= end (bytes-length bs))) (malformed))
  content)
;; -> list of (cons tag whole-value)
(define (parts content)
  (let loop ([pos 0] [acc '()])
    (if (= pos (bytes-length content))
        (reverse acc)
        (let-values ([(t c end) (der-split content pos)]) (loop end (cons (cons t (subbytes content pos end)) acc))))))
;; a SEQUENCE OF -> list of values
(define (der-items bs) (map cdr (parts (der-expect #x30 bs))))
;; a SEQUENCE of numbered fields -> hash from numbers to values
(define (der-fields bs)
  (for/fold ([h (hasheqv)]) ([p (parts (der-expect #x30 bs))])
    (define n (- (car p) #xA0))
    (unless (and (<= 0 n 31) (not (hash-ref h n #f))) (malformed))
    (hash-set h n (der-expect (car p) (cdr p)))))
;; read: applied to the field; default: for a field that may be missing
(define (field h n read [default malformed])
  (define v (hash-ref h n #f))
  (cond [v (read v)] [(procedure? default) (default)] [else default]))

(define (->int bs)
  (define c (der-expect 2 bs))
  (unless (<= 1 (bytes-length c) 9) (malformed))
  (for/fold ([n (if (>= (bytes-ref c 0) 128) -1 0)]) ([b (in-bytes c)]) (+ (* 256 n) b)))
(define (->octets bs) (der-expect 4 bs))
(define (->string bs) (bytes->string/latin-1 (der-expect #x1B bs)))
(define (->flags bs)
  (define c (der-expect 3 bs))
  (unless (and (>= (bytes-length c) 5) (zero? (bytes-ref c 0))) (malformed))
  (integer-bytes->integer c #f #t 1 5))
;; -> seconds since 1970
(define (->time bs)
  (define m (regexp-match #px#"^(\\d{4})(\\d\\d)(\\d\\d)(\\d\\d)(\\d\\d)(\\d\\d)Z$" (der-expect #x18 bs)))
  (unless m (malformed))
  (define l (for/list ([b (cdr m)]) (string->number (bytes->string/latin-1 b))))
  (define-values (y mo d h mi s) (apply values l))
  (unless (and (<= 1 mo 12) (<= 1 d 31) (< h 24) (< mi 60) (<= s 60)) (malformed))
  ;; days since 1970 of a date in the civil calendar, years counted from March
  (define y2 (if (<= mo 2) (sub1 y) y))
  (define era (quotient y2 400)) (define yoe (- y2 (* era 400)))
  (define doy (+ (quotient (+ (* 153 (+ mo (if (> mo 2) -3 9))) 2) 5) (sub1 d)))
  (define days (+ (* era 146097) (* yoe 365) (quotient yoe 4) (- (quotient yoe 100)) doy -719468))
  (+ (* 86400 days) (* 3600 h) (* 60 mi) s))
