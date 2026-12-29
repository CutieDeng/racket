#lang racket/base
;; HTTP-date (RFC 9110 §5.6.7): seconds since the epoch to IMF-fixdate, and IMF-fixdate, rfc850-date
;; or asctime-date back to seconds. Calendar arithmetic on the proleptic Gregorian calendar in UTC;
;; no clock and no time zone database.

(require racket/fixnum
         "syntax.rkt")

(provide seconds->http-date
         http-date->seconds)

(define day-names #(#"Sun" #"Mon" #"Tue" #"Wed" #"Thu" #"Fri" #"Sat"))
(define long-day-names #(#"Sunday" #"Monday" #"Tuesday" #"Wednesday" #"Thursday" #"Friday" #"Saturday"))
(define month-names #(#"Jan" #"Feb" #"Mar" #"Apr" #"May" #"Jun" #"Jul" #"Aug" #"Sep" #"Oct" #"Nov" #"Dec"))

;; days since 1970-01-01 of a civil date (H. Hinnant's days_from_civil)
(define (days-from-civil y m d)
  (define y* (if (<= m 2) (- y 1) y))
  (define era (floor (/ y* 400)))
  (define yoe (- y* (* era 400)))
  (define doy (+ (quotient (+ (* 153 (if (> m 2) (- m 3) (+ m 9))) 2) 5) (- d 1)))
  (define doe (+ (* yoe 365) (quotient yoe 4) (- (quotient yoe 100)) doy))
  (+ (* era 146097) doe -719468))

;; (values y m d) of days since 1970-01-01
(define (civil-from-days z0)
  (define z (+ z0 719468))
  (define era (floor (/ z 146097)))
  (define doe (- z (* era 146097)))
  (define yoe (quotient (- doe (quotient doe 1460) (- (quotient doe 36524)) (quotient doe 146096)) 365))
  (define doy (- doe (+ (* 365 yoe) (quotient yoe 4) (- (quotient yoe 100)))))
  (define mp (quotient (+ (* 5 doy) 2) 153))
  (define d (+ (- doy (quotient (+ (* 153 mp) 2) 5)) 1))
  (define m (if (< mp 10) (+ mp 3) (- mp 9)))
  (values (+ yoe (* era 400) (if (<= m 2) 1 0)) m d))

(define (pad2 n) (if (< n 10) (bytes-append #"0" (number->bytes n)) (number->bytes n)))
(define (number->bytes n) (string->bytes/latin-1 (number->string n)))

;; IMF-fixdate, e.g. #"Sun, 06 Nov 1994 08:49:37 GMT"; secs: exact integer, years 0 to 9999
(define (seconds->http-date secs)
  (define days (floor (/ secs 86400)))
  (define rem (- secs (* days 86400)))
  (define-values (y m d) (civil-from-days days))
  (unless (<= 0 y 9999) (raise-argument-error 'seconds->http-date "seconds in years 0 to 9999" secs))
  (bytes-append (vector-ref day-names (modulo (+ days 4) 7)) #", " (pad2 d) #" "
                (vector-ref month-names (- m 1)) #" "
                (let ([ys (number->bytes y)]) (bytes-append (make-bytes (- 4 (bytes-length ys)) 48) ys))
                #" " (pad2 (quotient rem 3600)) #":" (pad2 (quotient (remainder rem 3600) 60)) #":"
                (pad2 (remainder rem 60)) #" GMT"))

;; seconds since the epoch, or #f when bs is none of the three formats. A two-digit rfc850 year is
;; taken, as RFC 9110 §5.6.7 says, as the most recent year with those digits that is not more than
;; 50 years after now-secs; without now-secs, 70-99 mean 19xx and 00-69 mean 20xx.
(define (http-date->seconds bs #:now [now-secs #f])
  (or (parse-imf bs) (parse-rfc850 bs now-secs) (parse-asctime bs)))

(define (digits bs s e) (parse-decimal bs s e #:max-digits (fx- e s)))

(define (month-at bs s)
  (for/first ([name (in-vector month-names)] [i (in-naturals 1)]
              #:when (and (<= (+ s 3) (bytes-length bs)) (bytes=? name (subbytes bs s (+ s 3)))))
    i))

(define (time-at bs s)
  (and (<= (+ s 8) (bytes-length bs))
       (fx= (bytes-ref bs (+ s 2)) 58) (fx= (bytes-ref bs (+ s 5)) 58)
       (let ([h (digits bs s (+ s 2))] [mi (digits bs (+ s 3) (+ s 5))] [sec (digits bs (+ s 6) (+ s 8))])
         (and h mi sec (<= h 23) (<= mi 59) (<= sec 60) (+ (* h 3600) (* mi 60) sec)))))

(define (date->seconds y m d tod)
  (and y m d tod (<= 1 d 31)
       (let-values ([(y2 m2 d2) (civil-from-days (days-from-civil y m d))])
         ;; reject days past the end of the month (Feb 30 would roll into March)
         (and (= m2 m) (= d2 d) (+ (* 86400 (days-from-civil y m d)) tod)))))

(define (lit? bs s lit)
  (and (<= (+ s (bytes-length lit)) (bytes-length bs))
       (bytes=? lit (subbytes bs s (+ s (bytes-length lit))))))

;; Sun, 06 Nov 1994 08:49:37 GMT
(define (parse-imf bs)
  (and (= (bytes-length bs) 29)
       (for/or ([n (in-vector day-names)]) (lit? bs 0 n))
       (lit? bs 3 #", ") (fx= (bytes-ref bs 7) 32) (fx= (bytes-ref bs 11) 32) (fx= (bytes-ref bs 16) 32)
       (fx= (bytes-ref bs 25) 32) (lit? bs 26 #"GMT")
       (date->seconds (digits bs 12 16) (month-at bs 8) (digits bs 5 7) (time-at bs 17))))

;; Sunday, 06-Nov-94 08:49:37 GMT
(define (parse-rfc850 bs now-secs)
  (define day (for/first ([n (in-vector long-day-names)] #:when (lit? bs 0 n)) n))
  (define s (and day (+ (bytes-length day) 2)))
  (and s
       (= (bytes-length bs) (+ s 22))
       (lit? bs (- s 2) #", ") (fx= (bytes-ref bs (+ s 2)) 45) (fx= (bytes-ref bs (+ s 6)) 45)
       (fx= (bytes-ref bs (+ s 9)) 32) (fx= (bytes-ref bs (+ s 18)) 32) (lit? bs (+ s 19) #"GMT")
       (let ([yy (digits bs (+ s 7) (+ s 9))])
         (and yy (date->seconds (two-digit-year yy now-secs) (month-at bs (+ s 3)) (digits bs s (+ s 2))
                                (time-at bs (+ s 10)))))))

(define (two-digit-year yy now-secs)
  (cond
    [now-secs
     (define-values (now-y m d) (civil-from-days (floor (/ now-secs 86400))))
     (define y (+ (* 100 (quotient now-y 100)) yy))
     (if (> y (+ now-y 50)) (- y 100) y)]
    [(>= yy 70) (+ 1900 yy)]
    [else (+ 2000 yy)]))

;; Sun Nov  6 08:49:37 1994
(define (parse-asctime bs)
  (and (= (bytes-length bs) 24)
       (for/or ([n (in-vector day-names)]) (lit? bs 0 n))
       (fx= (bytes-ref bs 3) 32) (fx= (bytes-ref bs 7) 32) (fx= (bytes-ref bs 10) 32) (fx= (bytes-ref bs 19) 32)
       (date->seconds (digits bs 20 24) (month-at bs 4)
                      (if (fx= (bytes-ref bs 8) 32) (digits bs 9 10) (digits bs 8 10))
                      (time-at bs 11))))
