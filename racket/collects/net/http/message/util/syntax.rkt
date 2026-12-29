#lang racket/base
;; Byte-level syntax of HTTP fields (RFC 9110 §5.5, §5.6): character classes, OWS trimming, list
;; elements, quoted strings, decimal and hex numbers, ASCII case folding. Field names and values stay
;; bytes; nothing is decoded until a caller asks.

(require racket/fixnum)

(provide byte-classes tchar? field-vchar? target-char? ows-byte? hex-digit-value
         token? field-value? target?
         ascii-downcase ascii-downcase/shared ascii-ci=?
         skip-ows trim-ows
         http-list-elements
         parse-decimal parse-hex
         parse-quoted-string)

;; one class byte per octet: 1 tchar, 2 field-vchar (VCHAR or obs-text), 4 request-target char
;; (VCHAR only), 8 a byte of a field value (field-vchar, SP or HTAB), 16 a request-target char other
;; than "?", 32 a letter, digit, "-" or "." (a plain reg-name). Exported as byte-classes for
;; scanners that test a class with one bytes-ref (the whole-head paths, README "H10" and "H18").
(define classes
  (let ([t (make-bytes 256 0)])
    (define tchar-specials (bytes->list #"!#$%&'*+-.^_`|~"))
    (for ([b (in-range 256)])
      (bytes-set! t b
                  (bitwise-ior
                   (if (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (memv b tchar-specials)) 1 0)
                   (if (or (<= #x21 b #x7e) (>= b #x80)) 2 0)
                   (if (<= #x21 b #x7e) 4 0)
                   (if (or (<= #x21 b #x7e) (>= b #x80) (= b 32) (= b 9)) 8 0)
                   (if (and (<= #x21 b #x7e) (not (= b 63))) 16 0)
                   (if (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (= b 45) (= b 46)) 32 0))))
    (bytes->immutable-bytes t)))
(define byte-classes classes)

(define (tchar? b) (fx= 1 (fxand 1 (bytes-ref classes b))))
(define (field-vchar? b) (fx= 2 (fxand 2 (bytes-ref classes b))))
(define (target-char? b) (fx= 4 (fxand 4 (bytes-ref classes b))))
(define (ows-byte? b) (or (fx= b 32) (fx= b 9)))

;; 0-15, or #f for a byte that is not a hex digit
(define (hex-digit-value b)
  (cond
    [(fx<= 48 b 57) (fx- b 48)]
    [(fx<= 97 b 102) (fx- b 87)]
    [(fx<= 65 b 70) (fx- b 55)]
    [else #f]))

;; token = 1*tchar
(define (token? bs [start 0] [end (bytes-length bs)])
  (and (fx< start end)
       (let loop ([i start])
         (or (fx= i end) (and (tchar? (bytes-ref bs i)) (loop (fx+ i 1)))))))

;; field-vchar, SP and HTAB only: no CR, LF, NUL or other controls (RFC 9110 §5.5)
(define (field-value? bs [start 0] [end (bytes-length bs)])
  (let loop ([i start])
    (or (fx= i end)
        (let ([b (bytes-ref bs i)])
          (and (or (field-vchar? b) (ows-byte? b)) (loop (fx+ i 1)))))))

;; a non-empty run of VCHAR: no space, control or non-ASCII byte
(define (target? bs [start 0] [end (bytes-length bs)])
  (and (fx< start end)
       (let loop ([i start])
         (or (fx= i end) (and (target-char? (bytes-ref bs i)) (loop (fx+ i 1)))))))

(define (ascii-downcase bs [start 0] [end (bytes-length bs)])
  (define out (make-bytes (fx- end start)))
  (for ([i (in-range start end)])
    (define b (bytes-ref bs i))
    (bytes-set! out (fx- i start) (if (fx<= 65 b 90) (fx+ b 32) b)))
  out)

;; bs itself when it has no upper-case letter (field names on every lookup; README, "H7" section)
(define (ascii-downcase/shared bs)
  (define n (bytes-length bs))
  (let loop ([i 0])
    (cond
      [(fx= i n) bs]
      [(fx<= 65 (bytes-ref bs i) 90)
       (define out (bytes-copy bs))
       (let fold ([j i])
         (when (fx< j n)
           (define b (bytes-ref out j))
           (when (fx<= 65 b 90) (bytes-set! out j (fx+ b 32)))
           (fold (fx+ j 1))))
       out]
      [else (loop (fx+ i 1))])))

(define (ascii-ci=? a b)
  (define n (bytes-length a))
  (and (fx= n (bytes-length b))
       (let loop ([i 0])
         (or (fx= i n)
             (let ([x (bytes-ref a i)] [y (bytes-ref b i)])
               (and (fx= (if (fx<= 65 x 90) (fx+ x 32) x) (if (fx<= 65 y 90) (fx+ y 32) y))
                    (loop (fx+ i 1))))))))

(define (skip-ows bs i end)
  (if (and (fx< i end) (ows-byte? (bytes-ref bs i))) (skip-ows bs (fx+ i 1) end) i))

;; (values s e): [start, end) without leading and trailing OWS
(define (trim-ows bs start end)
  (define s (skip-ows bs start end))
  (let loop ([e end])
    (if (and (fx> e s) (ows-byte? (bytes-ref bs (fx- e 1)))) (loop (fx- e 1)) (values s e))))

;; The elements of a comma-separated list (RFC 9110 §5.6.1), trimmed, empty elements dropped.
;; Commas inside a quoted string do not split.
(define (http-list-elements bs [start 0] [end (bytes-length bs)])
  (define (element s e acc)
    (define-values (ts te) (trim-ows bs s e))
    (if (fx= ts te) acc (cons (subbytes bs ts te) acc)))
  (let loop ([i start] [s start] [quoted? #f] [acc '()])
    (cond
      [(fx= i end) (reverse (element s i acc))]
      [else
       (define b (bytes-ref bs i))
       (cond
         [quoted?
          (cond
            [(and (fx= b 92) (fx< (fx+ i 1) end)) (loop (fx+ i 2) s #t acc)]
            [(fx= b 34) (loop (fx+ i 1) s #f acc)]
            [else (loop (fx+ i 1) s #t acc)])]
         [(fx= b 34) (loop (fx+ i 1) s #t acc)]
         [(fx= b 44) (loop (fx+ i 1) (fx+ i 1) #f (element s i acc))]
         [else (loop (fx+ i 1) s #f acc)])])))

;; 1*DIGIT with at most max-digits digits, as an exact integer; #f otherwise
(define (parse-decimal bs [start 0] [end (bytes-length bs)] #:max-digits [max-digits 18])
  (and (fx< start end)
       (fx<= (fx- end start) max-digits)
       (let loop ([i start] [n 0])
         (cond
           [(fx= i end) n]
           [else
            (define b (bytes-ref bs i))
            (and (fx<= 48 b 57) (loop (fx+ i 1) (+ (* n 10) (fx- b 48))))]))))

;; (values n next): the longest run of hex digits from start, at most max-digits of them, and the
;; index after it; n is #f when there is no digit or the run is longer than max-digits
(define (parse-hex bs start end #:max-digits [max-digits 16])
  (let loop ([i start] [n 0])
    (define v (and (fx< i end) (hex-digit-value (bytes-ref bs i))))
    (cond
      [v (if (fx= (fx- i start) max-digits)
             (values #f i)
             (loop (fx+ i 1) (+ (* n 16) v)))]
      [(fx= i start) (values #f i)]
      [else (values n i)])))

;; quoted-string at start (RFC 9110 §5.6.4): (values content next) with quoted-pairs undone, or
;; (values #f start) when there is none or it is not closed
(define (parse-quoted-string bs start end)
  (cond
    [(not (and (fx< start end) (fx= (bytes-ref bs start) 34))) (values #f start)]
    [else
     (define out (open-output-bytes))
     (let loop ([i (fx+ start 1)])
       (cond
         [(fx= i end) (values #f start)]
         [else
          (define b (bytes-ref bs i))
          (cond
            [(fx= b 34) (values (get-output-bytes out) (fx+ i 1))]
            [(fx= b 92)
             (cond
               [(and (fx< (fx+ i 1) end)
                     (let ([c (bytes-ref bs (fx+ i 1))]) (or (field-vchar? c) (ows-byte? c))))
                (write-byte (bytes-ref bs (fx+ i 1)) out)
                (loop (fx+ i 2))]
               [else (values #f start)])]
            [(or (field-vchar? b) (ows-byte? b)) (write-byte b out) (loop (fx+ i 1))]
            [else (values #f start)])]))]))
