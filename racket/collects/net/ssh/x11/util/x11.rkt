#lang racket/base
;; X11 forwarding (RFC 4254 §6.3): display names, .Xauthority, and the exchange of the cookie in the first
;; bytes of a connection. The server only ever learns a cookie made up for it; the real one is put in here.

(require racket/string)

(provide (struct-out x-display)
         parse-display
         display-address
         COOKIE-PROTOCOL
         xauthority-cookie
         xauthority-entry
         setup-length
         replace-cookie)

;; host: string, or #f for the local machine; path: of a socket named in full, or #f; number, screen
(struct x-display (host path number screen) #:transparent)
(define COOKIE-PROTOCOL "MIT-MAGIC-COOKIE-1")

;; ":0", "unix:0.1", "host:10.0", "/private/tmp/…/org.xquartz:0" -> x-display or #f
(define (parse-display s)
  (define m (regexp-match #px"^(.*):([0-9]{1,5})(?:\\.([0-9]{1,5}))?$" s))
  (and m
       (let ([where (cadr m)] [n (string->number (caddr m))] [screen (if (cadddr m) (string->number (cadddr m)) 0)])
         (cond
           ;; the socket's name includes the ":0"
           [(string-prefix? where "/") (x-display #f (string-append where ":" (caddr m)) n screen)]
           [(member where '("" "unix")) (x-display #f #f n screen)]
           [(> n (- 65535 6000)) #f]
           [else (x-display (regexp-replace #px"^\\[(.*)\\]$" where "\\1") #f n screen)]))))
;; for a dialer: a path, or (cons host port)
(define (display-address d)
  (cond [(x-display-path d) => values]
        [(x-display-host d) => (lambda (h) (cons h (+ 6000 (x-display-number d))))]
        [else (format "/tmp/.X11-unix/X~a" (x-display-number d))]))

;; bs: a .Xauthority file -> the cookie (bytes) for the display, or #f. host-name: this machine's name
(define (xauthority-cookie bs d host-name)
  (define end (bytes-length bs))
  (define (field pos) (and pos (<= (+ pos 2) end) (let* ([n (integer-bytes->integer bs #f #t pos (+ pos 2))] [e (+ pos 2 n)]) (and (<= e end) e))))
  (define name (string->bytes/utf-8 (or (x-display-host d) host-name)))
  (let loop ([pos 0] [any #f])
    (define a (and (< (+ pos 2) end) (field (+ pos 2))))
    (define b (field a)) (define c (field b)) (define e (field c))
    (cond
      [(not e) any]
      [else
       (define family (integer-bytes->integer bs #f #t pos (+ pos 2)))
       (define cookie
         (and (equal? (subbytes bs (+ a 2) b) (string->bytes/latin-1 (number->string (x-display-number d))))
              (equal? (subbytes bs (+ b 2) c) (string->bytes/latin-1 COOKIE-PROTOCOL))
              (subbytes bs (+ c 2) e)))
       (cond [(and cookie (= family 256) (equal? name (subbytes bs (+ pos 4) a))) cookie]
             ;; an entry of another name for the local display: better than none (macOS changes host names)
             [else (loop e (or any (and cookie (not (x-display-host d)) (memv family '(256 65535)) cookie)))])])))

;; an entry for a display on this machine, for a .Xauthority file
(define (xauthority-entry host-name number cookie)
  (define (field b) (bytes-append (integer->integer-bytes (bytes-length b) 2 #f #t) b))
  (bytes-append #"\1\0" (field (string->bytes/utf-8 host-name)) (field (string->bytes/latin-1 (number->string number))) (field (string->bytes/latin-1 COOKIE-PROTOCOL)) (field cookie)))

;; The setup of an X connection: byte order, protocol version, lengths of the authorization's name and data, then
;; both, each padded to 4 bytes.
(define (pad4 n) (* 4 (quotient (+ n 3) 4)))
(define (order bs) (case (bytes-ref bs 0) [(#x42) #t] [(#x6C) #f] [else 'bad]))
(define (lengths bs) (define big? (order bs)) (values (integer-bytes->integer bs #f big? 6 8) (integer-bytes->integer bs #f big? 8 10)))
;; head: the first 12 bytes -> how long the setup is, or #f when it is not one
(define (setup-length head)
  (and (boolean? (order head))
       (let-values ([(n d) (lengths head)])
         (and (<= n 256) (<= d 256) (+ 12 (pad4 n) (pad4 d))))))
;; setup: whole; same?: compares two byte strings without telling by the time how much is equal
;; real: the cookie to put in, or #f for none -> the setup for the display, or #f when the cookie is wrong
(define (replace-cookie setup expected real same?)
  (define-values (n d) (lengths setup))
  (define name (subbytes setup 12 (+ 12 n)))
  (define data (subbytes setup (+ 12 (pad4 n)) (+ 12 (pad4 n) d)))
  (and (equal? name (string->bytes/latin-1 COOKIE-PROTOCOL))
       (= (bytes-length data) (bytes-length expected))
       (same? data expected)
       (let ()
         (define out-name (if real name #""))
         (define out-data (or real #""))
         (define (u16 v) (integer->integer-bytes v 2 #f (order setup)))
         (define (padded b) (bytes-append b (make-bytes (- (pad4 (bytes-length b)) (bytes-length b)) 0)))
         (bytes-append (subbytes setup 0 6) (u16 (bytes-length out-name)) (u16 (bytes-length out-data)) (subbytes setup 10 12)
                       (padded out-name) (padded out-data)))))
