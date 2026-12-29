#lang racket/base
;; net/http/wire/util: the incremental parser (RFC 9112), body framing (§6), chunked coding (§7),
;; request smuggling cases (§11.2), the limits of README §5, every-split-point and random-split
;; feeding, response framing for a client, the writer and its round trip through the parser.
(require rackunit
         racket/list
         (only-in racket/port open-output-nowhere)
         net/http/message/util/headers
         net/http/message/util/message
         net/http/wire/util/error
         net/http/wire/util/limits
         net/http/wire/util/buffer
         net/http/wire/util/framing
         net/http/wire/util/parser
         net/http/wire/util/writer)

;; ---- helpers

;; Feed all of bs in the given pieces, calling feed again with what it left until it uses nothing,
;; then once more with nothing new (as a connection engine does after it has looked at a head: that
;; call raises 413 for a Content-Length past the body limit before any content arrives); the events
;; with adjacent body data merged, and the bytes left over (unused when the parser switched).
(define (run p pieces #:eof? [eof? #f])
  (define-values (events0 left)
    (for/fold ([events '()] [left #""]) ([piece (in-list pieces)])
      (let loop ([buf (bytes-append left piece)] [events events])
        (define-values (evs used) (http1-parser-feed! p buf))
        (define rest (subbytes buf used))
        (if (or (= used 0) (= (bytes-length rest) 0))
            (values (append events evs) rest)
            (loop rest (append events evs))))))
  (define-values (last-evs last-used) (http1-parser-feed! p left))
  (define events (append events0 last-evs))
  (values (merge-data (if eof? (append events (http1-parser-eof! p)) events)) left))

(define (merge-data events)
  (let loop ([es events] [acc '()])
    (cond
      [(null? es) (reverse acc)]
      [(and (http-body-data? (car es)) (pair? acc) (http-body-data? (car acc)))
       (loop (cdr es) (cons (http-body-data (bytes-append (http-body-data-bytes (car acc)) (http-body-data-bytes (car es)))) (cdr acc)))]
      [(and (http-body-data? (car es)) (equal? (http-body-data-bytes (car es)) #"")) (loop (cdr es) acc)]
      [else (loop (cdr es) (cons (car es) acc))])))

(define (parse-all bs #:role [role 'request] #:limits [limits default-http-limits] #:method [method #f] #:eof? [eof? #f])
  (define p (make-http1-parser role limits))
  (when method (http1-parser-set-request-method! p method))
  (define-values (events left) (run p (list bs) #:eof? eof?))
  events)

;; the status and kind of the exn:fail:http that parsing raises, or 'ok
(define (error-of bs #:role [role 'request] #:limits [limits default-http-limits] #:eof? [eof? #f])
  (with-handlers ([exn:fail:http? (λ (e) (list (exn:fail:http-status e) (exn:fail:http-kind e)))])
    (parse-all bs #:role role #:limits limits #:eof? eof?)
    'ok))

;; a readable form of events
(define (show events)
  (for/list ([e (in-list events)])
    (cond
      [(http-request-head? e)
       (list 'req (http-request-head-method e) (http-request-head-target e) (http-request-head-version e)
             (http-headers->list (http-request-head-headers e)))]
      [(http-response-head? e)
       (list 'res (http-response-head-status e) (http-response-head-reason e) (http-headers->list (http-response-head-headers e)))]
      [(http-body-data? e) (list 'data (http-body-data-bytes e))]
      [(http-message-end? e) (list 'end (http-headers->list (http-message-end-trailers e)))])))

(define (crlf . lines) (string->bytes/utf-8 (apply string-append (for/list ([l lines]) (string-append l "\r\n")))))

;; ---- requests

(test-case "request: RFC 9112 §3 example, head then end"
  (check-equal? (show (parse-all (crlf "GET /hello.txt HTTP/1.1" "User-Agent: curl/7.64.1" "Host: www.example.com"
                                       "Accept-Language: en, mi" "")))
                '((req #"GET" #"/hello.txt" http/1.1 ((#"User-Agent" . #"curl/7.64.1") (#"Host" . #"www.example.com")
                                                       (#"Accept-Language" . #"en, mi")))
                  (end ()))))

(test-case "request: Content-Length body, stop after head, body limit set between"
  (define p (make-http1-parser 'request))
  (define msg (bytes-append (crlf "POST /x HTTP/1.1" "Host: a" "Content-Length: 5" "") #"hello"))
  (define-values (evs used) (http1-parser-feed! p msg))
  (check-equal? (length evs) 1)
  (check-true (http-request-head? (car evs)))
  (check-equal? (http1-parser-framing p) 5)
  (check-equal? used (- (bytes-length msg) 5))
  (define-values (evs2 used2) (http1-parser-feed! p msg used))
  (check-equal? (show evs2) '((data #"hello") (end ())))
  (check-equal? used2 (bytes-length msg))
  (check-true (http1-parser-idle? p))
  ;; a limit set after the head applies to this message only
  (define q (make-http1-parser 'request))
  (define-values (e3 u3) (http1-parser-feed! q msg))
  (http1-parser-set-body-limit! q 4)
  (check-equal? (with-handlers ([exn:fail:http? exn:fail:http-status]) (http1-parser-feed! q msg u3)) 413))

(test-case "request: chunked body with extensions and trailers (RFC 9112 §7.1)"
  (define msg (bytes-append (crlf "POST /up HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "")
                            (crlf "4;name=value;q=\"x y\"" "Wiki" "5" "pedia" "e" " in\r\n\r\nchunks." "0" "Expires: never" "X-Sum: 1" "")))
  (check-equal? (show (parse-all msg))
                (list (list 'req #"POST" #"/up" 'http/1.1 '((#"Host" . #"a") (#"Transfer-Encoding" . #"chunked")))
                      '(data #"Wikipedia in\r\n\r\nchunks.")
                      '(end ((#"Expires" . #"never") (#"X-Sum" . #"1"))))))

(test-case "request: leading empty lines, HTTP/1.0 without Host, later 1.x as 1.1, target forms"
  (check-equal? (show (parse-all (bytes-append #"\r\n\r\n" (crlf "GET / HTTP/1.0" ""))))
                '((req #"GET" #"/" http/1.0 ()) (end ())))
  (check-equal? (show (parse-all (crlf "GET / HTTP/1.9" "Host: a" "")))
                '((req #"GET" #"/" http/1.1 ((#"Host" . #"a"))) (end ())))
  (check-equal? (show (parse-all (crlf "OPTIONS * HTTP/1.1" "Host: a" "")))
                '((req #"OPTIONS" #"*" http/1.1 ((#"Host" . #"a"))) (end ())))
  (check-equal? (show (parse-all (crlf "CONNECT server.example.com:80 HTTP/1.1" "Host: server.example.com" "")))
                '((req #"CONNECT" #"server.example.com:80" http/1.1 ((#"Host" . #"server.example.com"))) (end ())))
  (check-equal? (show (parse-all (crlf "M-SEARCH http://h/x HTTP/1.1" "Host: h" "")))
                '((req #"M-SEARCH" #"http://h/x" http/1.1 ((#"Host" . #"h"))) (end ())))
  (check-equal? (error-of (crlf "M-SEARCH * HTTP/1.1" "Host: a" "")) '(400 bad-request-target))
  (check-equal? (error-of (crlf "CONNECT /x HTTP/1.1" "Host: a" "")) '(400 bad-request-target)))

(test-case "request: field values trimmed, empty values, obs-text kept"
  (check-equal? (show (parse-all (crlf "GET / HTTP/1.1" "Host:a" "X-Empty:" "X-Pad: \t v w \t" "X-Bin: \x80\xff" "")))
                '((req #"GET" #"/" http/1.1 ((#"Host" . #"a") (#"X-Empty" . #"") (#"X-Pad" . #"v w") (#"X-Bin" . #"\302\200\303\277")))
                  (end ()))))

(test-case "request: pipelined requests come out one message per feed"
  (define msg (bytes-append (crlf "GET /1 HTTP/1.1" "Host: a" "")
                            (crlf "POST /2 HTTP/1.1" "Host: a" "Content-Length: 3" "") #"abc"
                            (crlf "GET /3 HTTP/1.1" "Host: a" "")))
  (define p (make-http1-parser 'request))
  (define-values (e1 u1) (http1-parser-feed! p msg))
  (check-equal? (map car (show e1)) '(req end))
  (define-values (e2 u2) (http1-parser-feed! p msg u1))
  (check-equal? (map car (show e2)) '(req))
  (define-values (e3 u3) (http1-parser-feed! p msg u2))
  (check-equal? (show e3) '((data #"abc") (end ())))
  (define-values (e4 u4) (http1-parser-feed! p msg u3))
  (check-equal? (cadr (car (show e4))) #"GET")
  (check-equal? (caddr (car (show e4))) #"/3")
  (check-equal? u4 (bytes-length msg)))

(test-case "request: Upgrade leaves the bytes after the request with the caller"
  (define msg (bytes-append (crlf "GET /chat HTTP/1.1" "Host: a" "Upgrade: websocket" "Connection: Upgrade" "")
                            #"\x81\x05hello"))
  (define p (make-http1-parser 'request))
  (define-values (evs used) (http1-parser-feed! p msg))
  (check-equal? (map car (show evs)) '(req end))
  (check-equal? (subbytes msg used) #"\x81\x05hello"))

;; ---- request smuggling and malformed requests (RFC 9112 §11.2 and the sections cited)

(define smuggling-cases
  (list
   ;; §6.1: both Transfer-Encoding and Content-Length
   (list "CL.TE" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 6" "Transfer-Encoding: chunked" "" "0" "" "G") '(400 bad-framing))
   (list "TE.CL" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "Content-Length: 3" "" "8" "SMUGGLED" "0" "") '(400 bad-framing))
   ;; §8.6 of RFC 9110: differing Content-Length values
   (list "CL.CL differ" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 3" "Content-Length: 4" "" "abcd") '(400 bad-framing))
   (list "CL list differ" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 3, 4" "" "abcd") '(400 bad-framing))
   (list "CL sign" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: +3" "" "abc") '(400 bad-framing))
   (list "CL hex" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 0x3" "" "abc") '(400 bad-framing))
   (list "CL empty" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length:" "" "") '(400 bad-framing))
   (list "CL huge" (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 99999999999999999999999" "" "") '(413 body-too-large))
   ;; §6.3 item 4, §7: chunked not last, twice; §6.1: unknown coding; HTTP/1.0 with TE
   (list "TE gzip" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: gzip" "" "x") '(400 bad-framing))
   (list "TE chunked, gzip" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked, gzip" "" "") '(400 bad-framing))
   (list "TE chunked twice" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "Transfer-Encoding: chunked" "" "0" "" "") '(400 bad-framing))
   (list "TE gzip, chunked" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: gzip, chunked" "" "0" "" "") '(501 unsupported-coding))
   (list "TE xchunked" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: xchunked" "" "0" "" "") '(400 bad-framing))
   ;; §7.1: chunked has no parameters
   (list "TE chunked;q=1" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked;q=1" "" "0" "" "") '(400 bad-framing))
   (list "TE chunked ;" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: Chunked ;" "" "0" "" "") '(400 bad-framing))
   (list "TE gzip;q=1, chunked" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: gzip;q=1, chunked" "" "0" "" "") '(501 unsupported-coding))
   (list "CONNECT with a path" (crlf "CONNECT /x HTTP/1.1" "Host: a" "") '(400 bad-request-target))
   (list "TE in 1.0" (crlf "POST / HTTP/1.0" "Transfer-Encoding: chunked" "" "0" "" "") '(400 bad-framing))
   (list "TE empty" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding:" "" "") '(400 bad-framing))
   (list "TE vertical tab" (bytes-append (crlf "POST / HTTP/1.1" "Host: a") #"Transfer-Encoding:\vchunked\r\n\r\n0\r\n\r\n") '(400 bad-field))
   ;; §5.1: whitespace between name and colon; §5.2: obs-fold; §5.5: controls in values
   (list "space before colon" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding : chunked" "" "0" "" "") '(400 bad-field))
   (list "tab before colon" (crlf "GET / HTTP/1.1" "Host\t: a" "") '(400 bad-field))
   (list "obs-fold" (crlf "GET / HTTP/1.1" "Host: a" "X: 1" " 2" "") '(400 obs-fold))
   (list "obs-fold first" (crlf "GET / HTTP/1.1" " Host: a" "") '(400 obs-fold))
   (list "no colon" (crlf "GET / HTTP/1.1" "Host: a" "Junk" "") '(400 bad-field))
   (list "empty name" (crlf "GET / HTTP/1.1" "Host: a" ": x" "") '(400 bad-field))
   (list "NUL in value" (bytes-append (crlf "GET / HTTP/1.1" "Host: a") #"X: a\0b\r\n\r\n") '(400 bad-field))
   ;; §2.2: bare LF and bare CR
   (list "bare LF in fields" #"GET / HTTP/1.1\r\nHost: a\nX: y\r\n\r\n" '(400 bad-line-ending))
   (list "bare LF ends head" #"GET / HTTP/1.1\r\nHost: a\r\n\n" '(400 bad-line-ending))
   (list "bare LF request line" #"GET / HTTP/1.1\nHost: a\r\n\r\n" '(400 bad-line-ending))
   (list "bare CR in value" #"GET / HTTP/1.1\r\nHost: a\r\nX: a\rb\r\n\r\n" '(400 bad-line-ending))
   (list "bare CR request line" #"GET /\r HTTP/1.1\r\nHost: a\r\n\r\n" '(400 bad-line-ending))
   (list "bare LF chunk size" (bytes-append (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "") #"3\nabc\r\n0\r\n\r\n") '(400 bad-line-ending))
   (list "bare LF after chunk" (bytes-append (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "") #"3\r\nabc\n0\r\n\r\n") '(400 bad-line-ending))
   ;; §7.1: chunk syntax
   (list "chunk no size" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "" "") '(400 bad-chunk))
   (list "chunk size junk" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "3x" "abc" "0" "") '(400 bad-chunk))
   (list "chunk size sign" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "-3" "abc" "0" "") '(400 bad-chunk))
   (list "chunk size 0x" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "0x3" "abc" "0" "") '(400 bad-chunk))
   (list "chunk size overflow" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "10000000000000003" "abc" "0" "") '(400 bad-chunk))
   (list "chunk data too long" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "3" "abcd" "0" "") '(400 bad-chunk))
   (list "chunk ext ctl" (bytes-append (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "") #"3;a=\x01\r\nabc\r\n0\r\n\r\n") '(400 bad-chunk))
   (list "chunk ext bare CR" (bytes-append (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "") #"3;a\rb\r\nabc\r\n0\r\n\r\n") '(400 bad-line-ending))
   (list "trailer obs-fold" (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "0" "X: 1" " 2" "") '(400 obs-fold))
   ;; §3: request line
   (list "two spaces" (crlf "GET  / HTTP/1.1" "Host: a" "") '(400 bad-request-line))
   (list "tab separator" (crlf "GET\t/ HTTP/1.1" "Host: a" "") '(400 bad-request-line))
   (list "no version" (crlf "GET /" "Host: a" "") '(400 bad-request-line))
   (list "lower-case version" (crlf "GET / http/1.1" "Host: a" "") '(400 bad-request-line))
   (list "trailing space" (crlf "GET / HTTP/1.1 " "Host: a" "") '(400 bad-request-line))
   (list "space in target" (crlf "GET /a b HTTP/1.1" "Host: a" "") '(400 bad-request-line))
   (list "non-ASCII target" (bytes-append #"GET /\xc3\xa9 HTTP/1.1\r\n" (crlf "Host: a" "")) '(400 bad-request-line))
   (list "bad method" (crlf "G(T / HTTP/1.1" "Host: a" "") '(400 bad-request-line))
   (list "HTTP/2.0" (crlf "GET / HTTP/2.0" "Host: a" "") '(505 unsupported-version))
   (list "HTTP/0.9" (crlf "GET / HTTP/0.9" "") '(505 unsupported-version))
   ;; §3.2: Host
   (list "no Host" (crlf "GET / HTTP/1.1" "") '(400 missing-host))
   (list "two Hosts" (crlf "GET / HTTP/1.1" "Host: a" "Host: b" "") '(400 bad-host))
   (list "two Hosts 1.0" (crlf "GET / HTTP/1.0" "Host: a" "Host: a" "") '(400 bad-host))
   (list "bad Host" (crlf "GET / HTTP/1.1" "Host: a b" "") '(400 bad-host))
   (list "Host userinfo" (crlf "GET / HTTP/1.1" "Host: u@a" "") '(400 bad-host))))

(test-case "smuggling: every case is refused with the expected status and kind"
  (for ([c (in-list smuggling-cases)])
    (check-equal? (error-of (cadr c)) (caddr c) (car c))))

(test-case "smuggling: the same cases fed one byte at a time give the same error"
  (for ([c (in-list smuggling-cases)])
    (define p (make-http1-parser 'request))
    (define bs (cadr c))
    (define got
      (with-handlers ([exn:fail:http? (λ (e) (list (exn:fail:http-status e) (exn:fail:http-kind e)))])
        (run p (for/list ([b (in-bytes bs)]) (bytes b)))
        'ok))
    (check-equal? got (caddr c) (car c))))

(test-case "accepted: equal repeated Content-Length values are one value (RFC 9110 §8.6)"
  (check-equal? (show (parse-all (bytes-append (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 3" "content-length: 3, 3" "") #"abc")))
                '((req #"POST" #"/" http/1.1 ((#"Host" . #"a") (#"Content-Length" . #"3") (#"content-length" . #"3, 3")))
                  (data #"abc") (end ()))))

(test-case "failed parser stays failed"
  (define p (make-http1-parser 'request))
  (check-exn exn:fail:http? (λ () (http1-parser-feed! p (crlf "GET / HTTP/1.1" "Host: a" "Host: b" ""))))
  (check-exn exn:fail:http? (λ () (http1-parser-feed! p (crlf "GET / HTTP/1.1" "Host: a" ""))))
  (check-exn exn:fail:http? (λ () (http1-parser-eof! p))))

;; ---- limits (README §5)

(test-case "limits: each bound at its value passes and one past it fails"
  (define l (make-http-limits #:request-line 30 #:field-line 20 #:header-bytes 60 #:field-count 3 #:body 10 #:chunk-line 8))
  (define (err bs) (error-of bs #:limits l))
  (define lb (make-http-limits #:body 10 #:chunk-line 8))
  ;; request line: 30 bytes ok, 31 -> 414
  (define (target n) (string-append "/" (make-string (- n 1) #\a)))
  (check-equal? (err (crlf (string-append "GET " (target 17) " HTTP/1.1") "Host: a" "")) 'ok)
  (check-equal? (err (crlf (string-append "GET " (target 18) " HTTP/1.1") "Host: a" "")) '(414 request-line-too-long))
  ;; field line: 20 bytes ok, 21 -> 431
  (check-equal? (err (crlf "GET / HTTP/1.1" "Host: a" (string-append "X: " (make-string 17 #\v)) "")) 'ok)
  (check-equal? (err (crlf "GET / HTTP/1.1" "Host: a" (string-append "X: " (make-string 18 #\v)) "")) '(431 field-line-too-long))
  ;; field count: 3 ok, 4 -> 431
  (check-equal? (err (crlf "GET / HTTP/1.1" "Host: a" "B: 1" "C: 1" "")) 'ok)
  (check-equal? (err (crlf "GET / HTTP/1.1" "Host: a" "B: 1" "C: 1" "D: 1" "")) '(431 too-many-fields))
  ;; header bytes, CRLFs included: 9 + 19 + 19 + 13 = 60 ok; one more byte -> 431
  (define l4 (make-http-limits #:field-line 20 #:header-bytes 60 #:field-count 10))
  (check-equal? (error-of (crlf "GET / HTTP/1.1" "Host: a" "B: 0123456789abcd" "C: 0123456789abcd" "D: 01234567" "") #:limits l4) 'ok)
  (check-equal? (error-of (crlf "GET / HTTP/1.1" "Host: a" "B: 0123456789abcd" "C: 0123456789abcd" "D: 012345678" "") #:limits l4)
                '(431 header-too-large))
  ;; trailers count toward the same bounds
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "0" "T: 1" "")
                          #:limits (make-http-limits #:field-count 3))
                'ok)
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "0" "T: 1" "U: 1" "")
                          #:limits (make-http-limits #:field-count 3))
                '(431 too-many-fields))
  ;; body: Content-Length 10 ok, 11 -> 413 before any content arrives
  (check-equal? (error-of (bytes-append (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 10" "") #"0123456789") #:limits lb) 'ok)
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Content-Length: 11" "") #:limits lb) '(413 body-too-large))
  ;; chunked total: 10 ok, 11 -> 413 at the chunk size, before its data
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "5" "01234" "5" "56789" "0" "") #:limits lb) 'ok)
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "5" "01234" "6" "") #:limits lb) '(413 body-too-large))
  ;; chunk-size line: 8 ok, 9 -> 400
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "1;abcdef" "x" "0" "") #:limits lb) 'ok)
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "1;abcdefg" "x" "0" "") #:limits lb) '(400 chunk-line-too-long)))

(test-case "limits: header bytes and field count start again at every message"
  (define l (make-http-limits #:header-bytes 60 #:field-count 3))
  (define one (crlf "GET / HTTP/1.1" "Host: a" "B: 0123456789abcd" "C: 0123456789abcd" ""))
  (check-equal? (error-of (bytes-append one one one) #:limits l) 'ok))

(test-case "limits: an over-long line fails before its end arrives"
  (define l (make-http-limits #:request-line 30 #:field-line 20))
  (define (partial bs)
    (with-handlers ([exn:fail:http? exn:fail:http-status])
      (http1-parser-feed! (make-http1-parser 'request l) bs)
      'need-more))
  (check-equal? (partial (make-bytes 31 65)) 'need-more)  ; 30 + a CR still fits
  (check-equal? (partial (make-bytes 32 65)) 414)
  (check-equal? (partial (bytes-append (crlf "GET / HTTP/1.1") (make-bytes 22 65))) 431)
  (check-equal? (partial (bytes-append (crlf "GET / HTTP/1.1") (make-bytes 21 65))) 'need-more))

(test-case "limits: empty lines before the request line are bounded"
  (define l (make-http-limits #:request-line 30))
  (check-equal? (error-of (bytes-append (apply bytes-append (for/list ([i 15]) #"\r\n")) (crlf "GET / HTTP/1.0" "")) #:limits l) 'ok)
  (check-equal? (error-of (bytes-append (apply bytes-append (for/list ([i 16]) #"\r\n")) (crlf "GET / HTTP/1.0" "")) #:limits l)
                '(400 bad-request-line)))

;; ---- every split point and random splits

(define split-messages
  (list
   (crlf "GET /a?b HTTP/1.1" "Host: example.com" "Accept: */*" "")
   (bytes-append (crlf "POST /p HTTP/1.1" "Host: a" "Content-Length: 11" "") #"hello world"
                 (crlf "GET /next HTTP/1.1" "Host: a" ""))
   (bytes-append #"\r\n" (crlf "PUT /c HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "3;x=y" "abc" "10" "0123456789abcdef" "0" "T: v" ""))
   (bytes-append (crlf "GET /u HTTP/1.1" "Host: a" "Upgrade: websocket" "Connection: Upgrade" "") #"after")))

(define (whole-run bs)
  (define-values (events left) (run (make-http1-parser 'request) (list bs)))
  (list (show events) left))

(test-case "split: every split point gives the events of one whole feed"
  (for ([bs (in-list split-messages)])
    (define expected (whole-run bs))
    (for ([k (in-range 0 (add1 (bytes-length bs)))])
      (define-values (events left) (run (make-http1-parser 'request) (list (subbytes bs 0 k) (subbytes bs k))))
      (check-equal? (list (show events) left) expected (format "split at ~a of ~s" k bs)))
    ;; and one byte at a time
    (define-values (events left) (run (make-http1-parser 'request) (for/list ([b (in-bytes bs)]) (bytes b))))
    (check-equal? (list (show events) left) expected)))

(test-case "split: random splits (fixed seed)"
  (random-seed 20261217)
  (for* ([bs (in-list split-messages)] [round (in-range 200)])
    (define cuts (sort (remove-duplicates (for/list ([i (in-range (random 6))]) (random (add1 (bytes-length bs))))) <))
    (define pieces (for/list ([a (in-list (cons 0 cuts))] [b (in-list (append cuts (list (bytes-length bs))))]) (subbytes bs a b)))
    (define-values (events left) (run (make-http1-parser 'request) pieces))
    (check-equal? (list (show events) left) (whole-run bs) (format "cuts ~a" cuts))))

;; ---- responses (a client)

(test-case "response: Content-Length, chunked, close-delimited"
  (check-equal? (show (parse-all (bytes-append (crlf "HTTP/1.1 200 OK" "Content-Length: 2" "") #"hi") #:role 'response))
                '((res 200 #"OK" ((#"Content-Length" . #"2"))) (data #"hi") (end ())))
  (check-equal? (show (parse-all (crlf "HTTP/1.1 200 OK" "Transfer-Encoding: chunked" "" "2" "hi" "0" "") #:role 'response))
                '((res 200 #"OK" ((#"Transfer-Encoding" . #"chunked"))) (data #"hi") (end ())))
  (check-equal? (show (parse-all (bytes-append (crlf "HTTP/1.0 200 OK" "") #"until close") #:role 'response #:eof? #t))
                '((res 200 #"OK" ()) (data #"until close") (end ())))
  (check-equal? (show (parse-all (bytes-append (crlf "HTTP/1.1 200 OK" "Transfer-Encoding: gzip" "") #"zz") #:role 'response #:eof? #t))
                '((res 200 #"OK" ((#"Transfer-Encoding" . #"gzip"))) (data #"zz") (end ()))))

(test-case "response: no content for HEAD, 204, 304, 1xx; 100 then the final response"
  (check-equal? (map car (show (parse-all (crlf "HTTP/1.1 200 OK" "Content-Length: 10" "") #:role 'response #:method #"HEAD")))
                '(res end))
  (check-equal? (map car (show (parse-all (crlf "HTTP/1.1 204 No Content" "Content-Length: 10" "") #:role 'response))) '(res end))
  (check-equal? (map car (show (parse-all (crlf "HTTP/1.1 304 Not Modified" "Transfer-Encoding: chunked" "") #:role 'response))) '(res end))
  ;; the method of the request stays for the final response after a 100
  (define p (make-http1-parser 'response))
  (http1-parser-set-request-method! p #"HEAD")
  (define-values (evs left) (run p (list (bytes-append (crlf "HTTP/1.1 100 Continue" "") (crlf "HTTP/1.1 200 OK" "Content-Length: 5" "")))))
  (check-equal? (map car (show evs)) '(res end res end)))

(test-case "response: 101 and 2xx to CONNECT switch; the rest stays with the caller"
  (define p (make-http1-parser 'response))
  (define-values (evs left) (run p (list (bytes-append (crlf "HTTP/1.1 101 Switching Protocols" "Upgrade: websocket" "") #"\x81\x00"))))
  (check-equal? (map car (show evs)) '(res))
  (check-true (http1-parser-switched? p))
  (check-equal? left #"\x81\x00")
  (check-equal? (http1-parser-eof! p) '())
  (define q (make-http1-parser 'response))
  (http1-parser-set-request-method! q #"CONNECT")
  (define-values (evs2 left2) (run q (list (bytes-append (crlf "HTTP/1.1 200 Connection established" "") #"tunnel"))))
  (check-equal? left2 #"tunnel"))

(test-case "response: obs-fold becomes SP; status line forms; errors"
  (check-equal? (show (parse-all (crlf "HTTP/1.1 200 OK" "X: a" " \t b" "Content-Length: 0" "") #:role 'response))
                '((res 200 #"OK" ((#"X" . #"a b") (#"Content-Length" . #"0"))) (end ())))
  (check-equal? (show (parse-all (crlf "HTTP/1.1 404" "Content-Length: 0" "") #:role 'response))
                '((res 404 #"" ((#"Content-Length" . #"0"))) (end ())))
  (check-equal? (show (parse-all (crlf "HTTP/1.1 200 " "Content-Length: 0" "") #:role 'response))
                '((res 200 #"" ((#"Content-Length" . #"0"))) (end ())))
  (check-equal? (error-of (crlf "HTTP/1.1 20 OK" "") #:role 'response) '(400 bad-status-line))
  (check-equal? (error-of (crlf "HTTP/1.1 099 OK" "") #:role 'response) '(400 bad-status-line))
  (check-equal? (error-of (crlf "HTTP/1.1 200OK" "") #:role 'response) '(400 bad-status-line))
  (check-equal? (error-of (crlf "" "HTTP/1.1 200 OK" "") #:role 'response) '(400 bad-status-line))
  (check-equal? (error-of (bytes-append (crlf "HTTP/1.1 200 OK" "Content-Length: 5" "") #"abc") #:role 'response #:eof? #t)
                '(400 incomplete)))

(test-case "eof: clean between messages, an error inside one"
  (check-equal? (error-of (crlf "GET / HTTP/1.1" "Host: a" "") #:eof? #t) 'ok)
  (check-equal? (error-of #"GET / HTTP/1.1\r\nHo" #:eof? #t) '(400 incomplete))
  (check-equal? (error-of (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "3" "abc") #:eof? #t) '(400 incomplete))
  (check-equal? (error-of #"\r\n\r\n" #:eof? #t) 'ok))

;; ---- framing as functions

(test-case "framing: request and response decisions"
  (define (rq hs #:version [v 'http/1.1]) (http-request-head #"POST" #"/" v (make-http-headers (cons '(#"Host" . #"a") hs))))
  (check-equal? (http1-request-framing (rq '())) 0)
  (check-equal? (http1-request-framing (rq '((#"Content-Length" . #"7")))) 7)
  (check-equal? (http1-request-framing (rq '((#"Transfer-Encoding" . #"Chunked")))) 'chunked)
  (define (rs status hs [method #"GET"] #:version [v 'http/1.1])
    (http1-response-framing method (http-response-head v status #"" (make-http-headers hs))))
  (check-equal? (rs 101 '()) 'switch)
  (check-equal? (rs 200 '() #"CONNECT") 'switch)
  (check-equal? (rs 200 '()) 'close)
  (check-equal? (rs 200 '((#"Content-Length" . #"0"))) 0)
  (check-equal? (rs 200 '((#"Transfer-Encoding" . #"chunked") (#"Content-Length" . #"5"))) 'chunked)
  (check-equal? (rs 200 '((#"Transfer-Encoding" . #"chunked")) #:version 'http/1.0) 'close)
  (check-equal? (content-length (make-http-headers '((#"Content-Length" . #"0042")))) 42)
  (check-false (content-length empty-http-headers)))

;; ---- L0 entry points

(test-case "L0: one head from a buffer"
  (define bs (bytes-append #"\r\n" (crlf "POST /x HTTP/1.1" "Host: a" "Content-Length: 3" "") #"abc"))
  (define-values (head used) (http1-parse-request-head bs))
  (check-equal? (http-request-head-target head) #"/x")
  (check-equal? used (- (bytes-length bs) 3))
  (define-values (h2 u2) (http1-parse-request-head bs 0 10))
  (check-equal? (list h2 u2) '(#f 0))
  (define-values (h3 u3) (http1-parse-response-head (crlf "HTTP/1.1 200 OK" "Content-Length: 9" "") #:request-method #"HEAD"))
  (check-equal? (http-response-head-status h3) 200)
  (check-exn exn:fail:http? (λ () (http1-parse-request-head (crlf "GET / HTTP/1.1" "")))))

;; ---- writer

(test-case "writer: response and request heads"
  (check-equal? (http1-response-head->bytes 200 '((#"Content-Type" . #"text/plain") (#"Content-Length" . 2)))
                #"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n")
  (check-equal? (http1-response-head->bytes 299 '()) #"HTTP/1.1 299 \r\n\r\n")
  (check-equal? (http1-response-head->bytes 404 (make-http-headers '((x . "y"))) #:reason "Nope" #:version 'http/1.0)
                #"HTTP/1.0 404 Nope\r\nx: y\r\n\r\n")
  (check-equal? (http1-request-head->bytes #"GET" #"/a?b" '((#"Host" . #"h")))
                #"GET /a?b HTTP/1.1\r\nHost: h\r\n\r\n"))

(test-case "writer: nothing from an argument can split the message"
  (for ([thunk (list (λ () (http1-response-head->bytes 200 '((#"X" . #"a\r\nSet-Cookie: x"))))
                     (λ () (http1-response-head->bytes 200 '((#"X\r\nY" . #"a"))))
                     (λ () (http1-response-head->bytes 200 '() #:reason "OK\r\nX: y"))
                     (λ () (http1-response-head->bytes 99 '()))
                     (λ () (http1-response-head->bytes 1000 '()))
                     (λ () (http1-response-head->bytes 200 '() #:version 'http/2))
                     (λ () (http1-request-head->bytes #"GET /" #"/" '()))
                     (λ () (http1-request-head->bytes #"GET" #"/ HTTP/1.1\r\nX: y\r\n\r\nGET /" '()))
                     (λ () (http1-request-head->bytes #"GET" #"" '())))])
    (check-exn exn:fail:contract? thunk)))

(test-case "writer: chunks and trailers round trip through the parser"
  (define buf (make-byte-buffer 8))
  (http1-write-request-head! buf #"POST" #"/c" '((#"Host" . #"a") (#"Transfer-Encoding" . #"chunked")))
  (http1-write-chunk! buf #"hello")
  (http1-write-chunk! buf #"")
  (http1-write-chunk! buf (make-bytes 300 120) 10 290)
  (http1-write-last-chunk! buf (make-http-headers '((#"X-Done" . #"1"))))
  (define bs (byte-buffer-take! buf))
  (check-equal? (byte-buffer-length buf) 0)
  (check-equal? (show (parse-all bs))
                (list (list 'req #"POST" #"/c" 'http/1.1 '((#"Host" . #"a") (#"Transfer-Encoding" . #"chunked")))
                      (list 'data (bytes-append #"hello" (make-bytes 280 120)))
                      '(end ((#"X-Done" . #"1"))))))

(test-case "writer: written heads parse back to the same heads"
  (random-seed 17)
  (define names '(#"Host" #"Accept" #"X-A" #"x-b" #"Cache-Control" #"Set-Cookie"))
  (for ([i (in-range 200)])
    (define hs (cons (cons #"Host" #"h")
                     (for/list ([j (in-range (random 8))])
                       (cons (list-ref names (add1 (random (sub1 (length names)))))
                             (apply bytes (for/list ([k (in-range (random 12))]) (+ 33 (random 94))))))))
    (define target (bytes-append #"/" (apply bytes (for/list ([k (in-range (random 20))]) (+ 33 (random 94))))))
    (define-values (head used) (http1-parse-request-head (http1-request-head->bytes #"GET" target hs)))
    (check-equal? (http-request-head-target head) target)
    (check-equal? (http-headers->list (http-request-head-headers head)) hs))
  (for ([status (list 100 200 204 301 404 500 599 999)])
    (define-values (head used) (http1-parse-response-head (http1-response-head->bytes status '((#"A" . #"b")))))
    (check-equal? (http-response-head-status head) status)))

(test-case "buffer: byte strings added by reference keep their order, without being copied"
  (random-seed 23)
  (for ([round (in-range 200)])
    (define b (make-byte-buffer 4))
    (define parts
      (for/list ([i (in-range (random 8))])
        (define bs (apply bytes (for/list ([k (in-range (random 40))]) (random 256))))
        (if (zero? (random 2))
            (begin (byte-buffer-add! b bs) bs)
            (begin (byte-buffer-add-ref! b bs) bs))))
    (define all (apply bytes-append #"" parts))
    (check-equal? (byte-buffer-size b) (bytes-length all))
    (check-equal? (byte-buffer->bytes b) all)
    (define copy (make-bytes (+ (bytes-length all) 3) 1))
    (byte-buffer-copy! b copy)
    (check-equal? copy (bytes-append all (bytes 1 1 1)))
    (define from (random (add1 (bytes-length all))))
    (define end (make-bytes (- (bytes-length all) from)))
    (byte-buffer-copy! b end from)
    (check-equal? end (subbytes all from))
    ;; what is added after the mark is taken back, also when the storage was replaced meanwhile
    (define mark (byte-buffer-mark-now b))
    (for ([i (in-range (random 4))])
      (byte-buffer-add! b (make-bytes (random 100) 9))
      (byte-buffer-add-ref! b (make-bytes (random 100) 9)))
    (byte-buffer-return! b mark)
    (check-equal? (byte-buffer->bytes b) all)
    (define written '())
    (byte-buffer-write! b (lambda (bs s e) (set! written (cons (subbytes bs s e) written))))
    (check-equal? (apply bytes-append #"" (reverse written)) all)
    (check-equal? (byte-buffer-size b) 0)
    ;; reused after write!
    (byte-buffer-add! b #"x")
    (check-equal? (byte-buffer-take! b) #"x"))
  ;; a referenced string is the same object, not a copy
  (define b (make-byte-buffer))
  (define big (make-bytes 100 65))
  (byte-buffer-add! b #"head")
  (check-false (byte-buffer-parted? b))
  (byte-buffer-add-ref! b big)
  (check-true (byte-buffer-parted? b))
  (byte-buffer-add! b #"tail")
  (define seen '())
  (byte-buffer-write! b (lambda (bs s e) (set! seen (cons (list bs s e) seen))))
  (check-eq? (car (cadr seen)) big)
  (check-equal? (for/list ([x (in-list (reverse seen))]) (subbytes (car x) (cadr x) (caddr x)))
                (list #"head" big #"tail")))

(test-case "buffer: storage for large contents is kept as long as the contents are large"
  (define b (make-byte-buffer))
  (define (storage-after n)
    (byte-buffer-add! b (make-bytes n))
    (byte-buffer-clear! b)
    (check-equal? (byte-buffer-size b) 0)
    (bytes-length (byte-buffer-bytes b)))
  (check-true (>= (storage-after 300000) 300000))
  (check-true (>= (storage-after 200000) 300000))
  (check-true (<= (storage-after 100) 131072))
  (define kept (storage-after 100000))
  (check-true (<= 100000 kept 262144))
  (check-equal? (storage-after 100) (if (<= kept 131072) kept (storage-after 100))))

(test-case "buffer: growth, decimal and hex"
  (define b (make-byte-buffer 1))
  (for ([i 100]) (byte-buffer-add! b #"abc"))
  (check-equal? (byte-buffer-length b) 300)
  (byte-buffer-clear! b)
  (byte-buffer-add-decimal! b 0)
  (byte-buffer-add-byte! b 32)
  (byte-buffer-add-decimal! b 1234567890123)
  (byte-buffer-add-byte! b 32)
  (byte-buffer-add-hex! b 255)
  (byte-buffer-add-hex! b 0)
  (check-equal? (byte-buffer->bytes b) #"0 1234567890123 ff0"))

(test-case "buffer: field lines with one reserve, bytes or decimal values"
  (define b (make-byte-buffer 1))
  (byte-buffer-add-field! b #"A" #"x y")
  (byte-buffer-add-field! b #"Content-Length" 0)
  (byte-buffer-add-field! b #"N" 1234567890123)
  (byte-buffer-add-field! b #"Big" (expt 10 30))
  (byte-buffer-add-field! b #"E" #"")
  (check-equal? (byte-buffer->bytes b)
                (bytes-append #"A: x y\r\nContent-Length: 0\r\nN: 1234567890123\r\n"
                              #"Big: 1000000000000000000000000000000\r\nE: \r\n"))
  (check-exn #rx"byte-buffer-add-field!" (lambda () (byte-buffer-add-field! b #"N" -1)))
  (check-exn #rx"byte-buffer-add-field!" (lambda () (byte-buffer-add-field! b #"N" 1.5))))

;; ---- plain heads (README, "H10", "H12")

(test-case "plain heads: an HTTP/1.1 keep-alive Connection stays plain; other Connection values do not"
  (define (plain? bs)
    (define p (make-http1-parser 'request))
    (define-values (evs next) (http1-parser-feed! p bs 0))
    (check-equal? next (bytes-length bs))
    (http1-parser-plain? p))
  (define (head v . fields) (apply crlf (format "GET / HTTP/~a" v) (append fields (list ""))))
  (check-true (plain? (head "1.1" "Host: a")))
  (check-true (plain? (head "1.1" "Host: a" "Connection: keep-alive")))
  (check-true (plain? (head "1.1" "connection:KEEP-ALIVE  " "Host: a")))
  (check-false (plain? (head "1.0" "Host: a" "Connection: keep-alive")))
  (check-false (plain? (head "1.1" "Host: a" "Connection: close")))
  (check-false (plain? (head "1.1" "Host: a" "Connection: keep-alive, close")))
  (check-false (plain? (head "1.1" "Host: a" "Connection: keep-alive" "Connection: close")))
  (check-false (plain? (head "1.1" "Host: a" "Connection: keep-alive" "Upgrade: websocket")))
  (check-false (plain? (head "1.1" "Host: a" "Connection: keepalive"))))

;; ---- the whole-head path against the line-by-line path (README, "H10")

;; A request head that arrives whole in one feed takes the one-pass scan. With its first byte fed
;; alone, the rest goes line by line with the lines whole as before: the events, or the error, must
;; be the same, for valid heads and for mutations of them. Fed one byte at a time the line path may
;; name another error first (a line past its bound before its bad ending is seen), so there only
;; accepting and refusing must agree.
(define (outcome bs pieces limits)
  (with-handlers ([exn:fail:http? (λ (e) (list 'error (exn:fail:http-status e) (exn:fail:http-kind e)))])
    (define p (make-http1-parser 'request limits))
    (define-values (events left) (run p pieces))
    (list events left (http1-parser-phase p))))

(define (bytewise bs) (for/list ([b (in-bytes bs)]) (bytes b)))

(define fast-path-bases
  (list #"GET / HTTP/1.1\r\nHost: a\r\n\r\n"
        #"GET /b/1024 HTTP/1.1\r\nHost: localhost\r\nUser-Agent: bench\r\nAccept: */*\r\n\r\n"
        #"POST /p HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello"
        #"POST /p HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        #"GET / HTTP/1.0\r\n\r\n"
        #"GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive\r\n\r\n"
        #"GET / HTTP/1.1\r\nConnection: Keep-Alive \r\nHost: a\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive, Upgrade\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive\r\nConnection: close\r\n\r\n"
        #"GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        #"PUT /x HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\nx"
        #"GET / HTTP/1.1\r\nHost: a.b-c:8080\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: [::1]:80\r\n\r\n"
        #"GET / HTTP/1.1\r\nhOsT: a\r\nuSER-agent: x\r\nACCEPT: y\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost:  \ta \t\r\nX-Empty:\r\nX-Sp: a b\r\n\r\n"
        #"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"
        #"OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n"
        #"GET http://a/b?c HTTP/1.1\r\nHost: a\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nX-Obs: \200\377\r\n\r\n"
        #"\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n"
        #"GET / HTTP/1.9\r\nHost: a\r\n\r\n"
        #"GET / HTTP/2.0\r\nHost: a\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxy"
        #"GET / HTTP/1.1\r\nHost: a:99999\r\n\r\n"
        #"FOO /%41 HTTP/1.1\r\nHost: a\r\nX-Folded: a\r\n b\r\n\r\n"
        #"GET / HTTP/1.1\r\nHost: a\r\n\r\nGET /2 HTTP/1.1\r\nHost: b\r\n\r\n"))

(define mutation-bytes (bytes->list #"\r\n \t:\0\177\200A/%[]0"))

(define (mutate bs)
  (define n (bytes-length bs))
  (define i (random (max 1 n)))
  (define b (list-ref mutation-bytes (random (length mutation-bytes))))
  (case (random 3)
    [(0) (bytes-append (subbytes bs 0 i) (bytes b) (subbytes bs i))]
    [(1) (if (< i n) (bytes-append (subbytes bs 0 i) (bytes b) (subbytes bs (add1 i))) bs)]
    [else (if (< i n) (bytes-append (subbytes bs 0 i) (subbytes bs (add1 i))) bs)]))

(test-case "whole-head path and line-by-line path agree"
  (define small (make-http-limits #:request-line 24 #:field-line 20 #:header-bytes 60 #:field-count 3))
  (define g (make-pseudo-random-generator))
  (define checked
    (parameterize ([current-pseudo-random-generator g])
      (random-seed 20261221)
      (for*/sum ([base (in-list fast-path-bases)]
                 [k (in-range 300)]
                 [limits (in-list (list default-http-limits small))])
        (define bs (for/fold ([bs base]) ([j (in-range (if (zero? k) 0 (add1 (random 3))))]) (mutate bs)))
        (define whole (outcome bs (list bs) limits))
        (define lines (outcome bs (if (zero? (bytes-length bs)) '() (list (subbytes bs 0 1) (subbytes bs 1))) limits))
        (define split (outcome bs (bytewise bs) limits))
        (define (error? o) (eq? (car o) 'error))
        (unless (equal? whole lines)
          (fail (format "~s:\n whole ~s\n lines ~s" bs whole lines)))
        (unless (if (error? whole) (error? split) (equal? whole split))
          (fail (format "~s:\n whole ~s\n bytewise ~s" bs whole split)))
        1)))
  (check-equal? checked (* 2 300 (length fast-path-bases))))

(test-case "whole-head path: bytes past the end it is given are never read"
  ;; the bytes after end complete the head, so a scan past end would finish it early
  (for* ([bs (in-list fast-path-bases)] [cut (in-range 1 (bytes-length bs))])
    (define (feed-range buf)
      (with-handlers ([exn:fail:http? (λ (e) (list 'error (exn:fail:http-status e)))])
        (define p (make-http1-parser 'request))
        (define-values (evs next) (http1-parser-feed! p buf 0 cut))
        (list (show evs) next (http1-parser-phase p))))
    (check-equal? (feed-range bs) (feed-range (subbytes bs 0 cut)) (format "~s cut at ~a" bs cut))))
;; the names that the one-pass reader knows by a table (README, "H10", "H24"): a field that changes framing must
;; not be taken for an ordinary one in any spelling
(test-case "whole-head path: fields that change framing, in any spelling"
  (define (spellings s) (list s (string-upcase s) (string-downcase s)))
  (define (post . fields) (apply crlf "POST / HTTP/1.1" "Host: h" (append fields '(""))))
  (define (with-values . args) (call-with-values (λ () (run (make-http1-parser 'request) args)) (λ (evs left) (map car (show evs)))))
  (for ([n (spellings "Content-Length")])
    (check-equal? (with-values (post (string-append n ": 3")) #"abc") '(req data end) n)
    (check-equal? (error-of (post (string-append n ": 3") "Content-Length: 4")) '(400 bad-framing) n))
  (for ([n (spellings "Transfer-Encoding")])
    (check-equal? (with-values (post (string-append n ": chunked")) #"3\r\nabc\r\n0\r\n\r\n") '(req data end) n))
  (for ([n (spellings "Host")])
    (check-equal? (error-of (crlf "GET / HTTP/1.1" "Host: h" (string-append n ": i") "")) '(400 bad-host) n))
  (for* ([n (append (spellings "Upgrade") (spellings "Expect"))])
    (define p (make-http1-parser 'request))
    (run p (list (crlf "GET / HTTP/1.1" "Host: h" (string-append n ": x") "")))
    (check-false (http1-parser-plain? p) n)))

(test-case "whole-head path: what the parser counts"
  ;; the header and the trailer section share header-bytes: 9 + 28 and 37 bytes
  (define chunked (crlf "POST / HTTP/1.1" "Host: a" "Transfer-Encoding: chunked" "" "0" "T: 0123456789012345678901234567890123" ""))
  (define (with bound) (error-of chunked #:limits (make-http-limits #:header-bytes bound)))
  (define total (+ 9 28 (bytes-length #"T: 0123456789012345678901234567890123\r\n")))
  (check-equal? (with total) 'ok)
  (check-equal? (car (with (sub1 total))) 431)
  ;; empty lines are counted for each request, not for the connection
  (define one (bytes-append (apply bytes-append (for/list ([i 10]) #"\r\n")) (crlf "GET / HTTP/1.1" "Host: a" "")))
  (check-equal? (error-of (bytes-append one one one) #:limits (make-http-limits #:request-line 30)) 'ok))

(test-case "whole-head path: the body limit is reset for every message"
  (define p (make-http1-parser 'request))
  (define start (http1-parser-body-limit p))
  (http1-parser-feed! p (crlf "POST / HTTP/1.1" "Host: h" "Content-Length: 1" ""))
  (http1-parser-set-body-limit! p 7)
  (http1-parser-feed! p #"x")
  (http1-parser-feed! p (crlf "GET / HTTP/1.1" "Host: h" ""))
  (check-equal? (http1-parser-body-limit p) start))

;; ---- attempt

(test-case "attempt: a value; what is raised; an escape to the default prompt"
  (define (escape) (abort-current-continuation (default-continuation-prompt-tag) void))
  (define (tried thunk) (attempt (λ (x) (list 'failed (if (exn? x) (exn-message x) x))) (thunk)))
  (check-equal? (tried (λ () 5)) 5)
  (check-equal? (tried (λ () #f)) #f)
  (check-equal? (tried (λ () (raise #f))) '(failed #f))
  (check-equal? (tried (λ () (error "no"))) '(failed "no"))
  (check-equal? (tried escape) '(failed "escaped to the default continuation prompt"))
  (check-equal? (tried (λ () ((error-escape-handler)))) '(failed "escaped to the default continuation prompt"))
  (check-pred pair? (tried (λ () (values 1 2))))
  ;; what the code handles itself is not a failure
  (check-equal? (tried (λ () (call-with-continuation-prompt escape) 6)) 6)
  (check-equal? (tried (λ () (with-handlers ([exn:fail? (λ (x) 7)]) (error "no")))) 7)
  (check-equal? (tried (λ () (with-handlers ([exn:break? (λ (x) 8)]) (break-thread (current-thread)) (sleep 5)))) 8)
  ;; one in another
  (check-equal? (tried (λ () (list (tried escape) (tried (λ () 1))))) '((failed "escaped to the default continuation prompt") 1))
  (define p (make-parameter 1))
  (check-equal? (parameterize ([p 2]) (tried p)) 2))

(test-case "attempt: a break goes on, to a handler outside or to the end of the thread"
  (define (break-here) (break-thread (current-thread)) (sleep 5))
  (check-equal? (with-handlers ([exn:break? (λ (x) 'outside)]) (attempt list (attempt list (break-here)))) 'outside)
  (define went-on? #f)
  (define t (parameterize ([current-error-port (open-output-nowhere)])
              (thread (λ () (attempt list (attempt list (break-here))) (set! went-on? #t)))))
  (check-true (and (sync/timeout 4 t) #t))
  (check-false went-on?))
