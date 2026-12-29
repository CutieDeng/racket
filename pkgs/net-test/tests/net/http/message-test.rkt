#lang racket/base
;; net/http/message/util: field syntax (RFC 9110 §5.5, §5.6), the header table, request targets
;; (RFC 9112 §3.2), persistence (RFC 9112 §9.3), Expect, Upgrade, Host, Content-Type, HTTP-date
;; (RFC 9110 §5.6.7), status codes.
(require rackunit
         net/http/message/util/syntax
         net/http/message/util/headers
         net/http/message/util/message
         net/http/message/util/date
         net/http/message/util/status
         net/http/server/util/message)

(define (req method target [headers '()] #:version [version 'http/1.1])
  (http-request-head method target version (make-http-headers headers)))

;; ---- syntax

(test-case "syntax: tokens, field values, targets"
  (check-true (token? #"Content-Type"))
  (check-true (token? #"!#$%&'*+-.^_`|~09azAZ"))
  (for ([bad (list #"" #"a b" #"a:" #"a\"" #"(x)" #"a\r" #"\x80")])
    (check-false (token? bad) (format "~s" bad)))
  (check-true (field-value? #"text/html; charset=\"utf-8\"\t \x80\xff"))
  (for ([bad (list #"a\rb" #"a\nb" #"a\0b" #"a\x7fb" #"\x01")])
    (check-false (field-value? bad) (format "~s" bad)))
  (check-true (target? #"/a?b=c%20d"))
  (check-false (target? #"/a b"))
  (check-false (target? #"/\x80"))
  (check-false (target? #"")))

(test-case "syntax: case folding, OWS, list elements, numbers, quoted strings"
  (check-equal? (ascii-downcase #"Content-TYPE") #"content-type")
  (define lower #"host")
  (check-eq? (ascii-downcase/shared lower) lower)
  (check-true (ascii-ci=? #"Keep-Alive" #"keep-alive"))
  (check-false (ascii-ci=? #"keep-alive" #"keep-alivf"))
  (define-values (s e) (trim-ows #" \t abc \t" 0 8))
  (check-equal? (list s e) '(3 6))
  (check-equal? (http-list-elements #"a, b ,,c,  ") '(#"a" #"b" #"c"))
  (check-equal? (http-list-elements #"x;q=\"a,b\", y") '(#"x;q=\"a,b\"" #"y"))
  (check-equal? (http-list-elements #"x;q=\"a\\\",b\", y") '(#"x;q=\"a\\\",b\"" #"y"))
  (check-equal? (http-list-elements #" , ") '())
  (check-equal? (parse-decimal #"0042") 42)
  (check-false (parse-decimal #""))
  (check-false (parse-decimal #"+1"))
  (check-false (parse-decimal #"1 "))
  (check-false (parse-decimal #"1234567890123456789"))
  (let-values ([(n next) (parse-hex #"1aF;x" 0 5)]) (check-equal? (list n next) '(431 3)))
  (let-values ([(n next) (parse-hex #"x" 0 1)]) (check-false n))
  (let-values ([(n next) (parse-hex #"11111111111111111" 0 17)]) (check-false n))
  (let-values ([(q next) (parse-quoted-string #"\"a\\\"b\" rest" 0 11)])
    (check-equal? (list q next) '(#"a\"b" 6)))
  (let-values ([(q next) (parse-quoted-string #"\"open" 0 5)]) (check-false q)))

;; ---- header table

(test-case "headers: order, case-insensitive lookup, repeated names"
  (define h (make-http-headers '((#"Host" . #"example.com") ("Accept" . "a/b") (set-cookie . #"x=1")
                                 (#"Set-Cookie" . #"y=2") (#"Content-Length" . 12))))
  (check-equal? (http-headers-count h) 5)
  (check-equal? (http-headers-ref h #"HOST") #"example.com")
  (check-equal? (http-headers-ref h "host") #"example.com")
  (check-equal? (http-headers-ref h 'Host) #"example.com")
  (check-equal? (http-headers-ref h #"missing" 'none) 'none)
  (check-equal? (http-headers-ref* h #"set-cookie") '(#"x=1" #"y=2"))
  (check-equal? (http-headers-ref h #"content-length") #"12")
  (check-true (http-headers-has? h #"ACCEPT"))
  (check-equal? (http-headers->list h)
                '((#"Host" . #"example.com") (#"Accept" . #"a/b") (#"set-cookie" . #"x=1")
                  (#"Set-Cookie" . #"y=2") (#"Content-Length" . #"12")))
  (check-equal? (http-headers-join h #"set-cookie") #"x=1, y=2")
  (check-false (http-headers-join h #"nope")))

(test-case "headers: functional updates"
  (define h (make-http-headers '((#"A" . #"1") (#"B" . #"2") (#"a" . #"3"))))
  (check-equal? (http-headers->list (http-headers-add h #"C" #"4"))
                '((#"A" . #"1") (#"B" . #"2") (#"a" . #"3") (#"C" . #"4")))
  (check-equal? (http-headers->list (http-headers-set h #"a" #"9")) '((#"B" . #"2") (#"a" . #"9")))
  (check-equal? (http-headers->list (http-headers-remove h #"A")) '((#"B" . #"2")))
  (check-equal? (http-headers->list (http-headers-append h (make-http-headers '((#"Z" . #"z")))))
                '((#"A" . #"1") (#"B" . #"2") (#"a" . #"3") (#"Z" . #"z")))
  ;; the original is unchanged
  (check-equal? (http-headers-count h) 3))

(test-case "headers: values are trimmed; names and values that could split a message are refused"
  (check-equal? (http-headers-ref (make-http-headers '((#"A" . #"  x y \t"))) #"a") #"x y")
  (for ([bad (list (cons #"X-A" #"1\r\nInjected: yes") (cons #"X-A" #"1\nx") (cons #"X-A" #"1\0")
                   (cons #"X A" #"1") (cons #"X-A:" #"1") (cons #"" #"1") (cons "X-λ" #"1"))])
    (check-exn exn:fail:contract? (λ () (make-http-headers (list bad))) (format "~s" bad)))
  (check-exn exn:fail:contract? (λ () (http-headers-add empty-http-headers #"a" #"b\r\n")))
  (check-exn exn:fail:contract? (λ () (http-headers-set empty-http-headers #"a b" #"c"))))

(test-case "headers: fields->http-headers checks the fields, which anyone can make"
  (check-equal? (http-headers->list (fields->http-headers (list (http-field #"x-a" #"X-A" #"1") (http-field #"b" #"b" #""))))
                '((#"X-A" . #"1") (#"b" . #"")))
  (for ([bad (list (http-field #"x-a" #"X-A" #"1\r\nInjected: yes") (http-field #"x-a" #"X-A\r\nY" #"1")
                   (http-field #"x-a" #"X-B" #"1") (http-field #"X-A" #"X-A" #"1") (http-field #"x-a" #"X-A" "1")
                   (http-field #"" #"" #"1") (http-field "a" "a" #"1") 'not-a-field)])
    (check-exn exn:fail:contract? (λ () (fields->http-headers (list bad))) (format "~s" bad)))
  (check-exn exn:fail:contract? (λ () (fields->http-headers (http-field #"a" #"a" #"1")))))

(test-case "headers: a literal name is lower-cased at expansion; other names at run time"
  (define h (make-http-headers '((#"Content-Type" . #"a") (#"X-Two" . #"1") (#"x-two" . #"2") (#"Connection" . #"Keep-Alive, CLOSE"))))
  (define name #"CONTENT-TYPE")
  (check-equal? (http-headers-ref h #"CONTENT-type") #"a")
  (check-equal? (http-headers-ref h name) #"a")
  (check-equal? (http-headers-ref h "content-type") #"a")
  (check-equal? (http-headers-ref h #"missing") #f)
  (check-equal? (http-headers-ref h #"missing" 'none) 'none)
  (check-equal? (http-headers-ref* h #"X-TWO") '(#"1" #"2"))
  (check-true (http-headers-has? h #"x-Two"))
  (check-false (http-headers-has? h #"x-three"))
  (check-equal? (http-headers-tokens h #"CONNECTION") '(#"keep-alive" #"close"))
  ;; as values
  (check-equal? (map (lambda (f) (f h 'connection)) (list http-headers-ref* http-headers-tokens))
                '((#"Keep-Alive, CLOSE") (#"keep-alive" #"close")))
  (check-equal? (object-name http-headers-has?) 'http-headers-has?)
  (check-exn exn:fail:contract? (lambda () (http-headers-ref h 42))))

(test-case "headers: token lists"
  (define h (make-http-headers '((#"Connection" . #"Keep-Alive, Upgrade") (#"connection" . #" ,TE"))))
  (check-equal? (http-headers-tokens h #"connection") '(#"keep-alive" #"upgrade" #"te")))

;; ---- request targets

(test-case "message: request-target forms (RFC 9112 §3.2)"
  (check-equal? (request-target-form #"GET" #"/where?q=now") 'origin)
  (check-equal? (request-target-form #"GET" #"http://www.example.org/pub/WWW/TheProject.html") 'absolute)
  (check-equal? (request-target-form #"CONNECT" #"www.example.com:80") 'authority)
  (check-equal? (request-target-form #"OPTIONS" #"*") 'asterisk)
  (check-false (request-target-form #"GET" #"*"))
  (check-false (request-target-form #"CONNECT" #"/x"))
  (check-false (request-target-form #"CONNECT" #"www.example.com"))
  (check-false (request-target-form #"GET" #"where"))
  (check-false (request-target-form #"GET" #"1http://x/"))
  (check-false (request-target-form #"GET" #"")))

(test-case "message: path and query"
  (define (pq t [m #"GET"]) (let ([h (req m t)]) (list (http-request-head-path h) (http-request-head-query h))))
  (check-equal? (pq #"/where?q=now") '(#"/where" #"q=now"))
  (check-equal? (pq #"/a/b") '(#"/a/b" #f))
  (check-equal? (pq #"/a?") '(#"/a" #""))
  (check-equal? (pq #"/a?b?c") '(#"/a" #"b?c"))
  (check-equal? (pq #"http://www.example.org/pub/x.html?y=1") '(#"/pub/x.html" #"y=1"))
  (check-equal? (pq #"http://www.example.org") '(#"/" #f))
  (check-equal? (pq #"http://www.example.org?q") '(#"/" #"q"))
  (check-equal? (pq #"urn:isbn:1") '(#"isbn:1" #f))
  (check-equal? (pq #"*" #"OPTIONS") '(#"*" #f))
  (check-equal? (pq #"example.com:443" #"CONNECT") '(#"example.com:443" #f)))

(test-case "message: the shared path is the path; the target itself only for an origin form without a query"
  (for ([mt (in-list '((#"GET" #"/where?q=now") (#"GET" #"/a/b") (#"GET" #"/a?") (#"GET" #"/")
                       (#"GET" #"http://www.example.org/pub/x.html?y=1") (#"GET" #"http://www.example.org")
                       (#"GET" #"urn:isbn:1") (#"OPTIONS" #"*") (#"CONNECT" #"example.com:443")
                       (#"CONNECT" #"/x") (#"GET" #"")))])
    (define h (req (car mt) (cadr mt)))
    (check-equal? (http-request-head-path/shared h) (http-request-head-path h) (format "~s" mt)))
  (define h (req #"GET" #"/a/b"))
  (check-eq? (http-request-head-path/shared h) (http-request-head-target h))
  (check-not-eq? (http-request-head-path h) (http-request-head-target h)))

(test-case "response headers: a constant list is checked once; a list that can change is checked every time"
  (define constant '((#"Content-Type" . #"text/plain") (#"X-N" . 7) (x-sym . "s")))
  (check-eq? (http-response-headers (http-response 200 constant #""))
             (http-response-headers (http-response 200 constant #"")))
  (check-equal? (http-headers->list (http-response-headers (http-response 200 constant #"")))
                '((#"Content-Type" . #"text/plain") (#"X-N" . #"7") (#"x-sym" . #"s")))
  ;; names and string values are copied into the table: a mutable one must not be remembered
  (define n (bytes-copy #"X-One"))
  (define s (string-copy "one"))
  (define changing (list (cons n s)))
  (check-equal? (http-headers->list (http-response-headers (http-response 200 changing #""))) '((#"X-One" . #"one")))
  (bytes-copy! n 2 #"Two")
  (string-copy! s 0 "two")
  (check-equal? (http-headers->list (http-response-headers (http-response 200 changing #""))) '((#"X-Two" . #"two")))
  ;; a bad list is refused every time, not remembered
  (define bad '((#"Bad Name" . #"x")))
  (check-exn exn:fail:contract? (lambda () (http-response 200 bad #"")))
  (check-exn exn:fail:contract? (lambda () (http-response 200 bad #""))))

(test-case "response: a reason phrase that could split the head is refused"
  (check-equal? (http-response-reason (http-response 200 '() #"" #:reason "Fine")) "Fine")
  (check-equal? (http-response-reason (http-response 200 '() #"" #:reason #"Fine")) #"Fine")
  (for ([bad (list "a\r\nX: y" #"a\nb" "\0" 'OK 7)])
    (check-exn exn:fail:contract? (lambda () (http-response 200 '() #"" #:reason bad)) (format "~s" bad))))

;; ---- persistence, Expect, Upgrade

(test-case "message: keep-alive (RFC 9112 §9.3)"
  (check-true (http-keep-alive? (req #"GET" #"/")))
  (check-false (http-keep-alive? (req #"GET" #"/" '((#"Connection" . #"close")))))
  (check-false (http-keep-alive? (req #"GET" #"/" '((#"Connection" . #"Upgrade, Close")))))
  (check-false (http-keep-alive? (req #"GET" #"/" #:version 'http/1.0)))
  (check-true (http-keep-alive? (req #"GET" #"/" '((#"Connection" . #"Keep-Alive")) #:version 'http/1.0)))
  (check-false (http-keep-alive? (req #"GET" #"/" '((#"Connection" . #"keep-alive, close")) #:version 'http/1.0)))
  (check-true (http-keep-alive? (http-response-head 'http/1.1 200 #"OK" empty-http-headers)))
  (check-false (http-keep-alive? (http-response-head 'http/1.0 200 #"OK" empty-http-headers))))

(test-case "message: Expect and Upgrade"
  (check-true (http-expect-continue? (req #"PUT" #"/" '((#"Expect" . #"100-Continue")))))
  (check-false (http-expect-continue? (req #"PUT" #"/" '((#"Expect" . #"100-continue")) #:version 'http/1.0)))
  (check-false (http-expect-continue? (req #"PUT" #"/")))
  (check-equal? (http-expectations (req #"PUT" #"/" '((#"Expect" . #"foo, 100-continue")))) '(#"foo" #"100-continue"))
  (check-equal? (http-upgrade-protocols (make-http-headers '((#"Upgrade" . #"WebSocket, h2c")))) '(#"websocket" #"h2c")))

;; ---- Host

(test-case "message: Host (RFC 9110 §7.2)"
  (define (host bs) (call-with-values (λ () (parse-host bs)) list))
  (check-equal? (host #"www.example.org") '(#"www.example.org" #f))
  (check-equal? (host #"www.example.org:8080") '(#"www.example.org" 8080))
  (check-equal? (host #"[::1]:443") '(#"[::1]" 443))
  (check-equal? (host #"[2001:db8::7]") '(#"[2001:db8::7]" #f))
  (check-equal? (host #"192.0.2.16") '(#"192.0.2.16" #f))
  (check-equal? (host #"") '(#"" #f))
  (for ([bad (list #"a b" #"a:b" #"a:65536" #"a:123456" #"[::1" #"[]" #"[::1]x" #"user@host" #"a/b" #"a:")])
    (check-equal? (host bad) '(#f #f) (format "~s" bad)))
  (define-values (h p) (http-request-head-host (req #"GET" #"/" '((#"Host" . #"x:1")))))
  (check-equal? (list h p) '(#"x" 1)))

;; RFC 9112 §3.2.2: an origin server ignores Host when the target is in absolute-form
(test-case "message: the host of a request comes from the target when it has one"
  (define (host-of method target) (call-with-values (λ () (http-request-head-host (req method target '((#"Host" . #"b.example:2"))))) list))
  (check-equal? (host-of #"GET" #"/x") '(#"b.example" 2))
  (check-equal? (host-of #"OPTIONS" #"*") '(#"b.example" 2))
  (check-equal? (host-of #"GET" #"http://a.example/x") '(#"a.example" #f))
  (check-equal? (host-of #"GET" #"http://a.example:81?q=/") '(#"a.example" 81))
  (check-equal? (host-of #"GET" #"HTTP://[::1]:8080") '(#"[::1]" 8080))
  (check-equal? (host-of #"CONNECT" #"c.example:443") '(#"c.example" 443))
  (check-equal? (host-of #"GET" #"http://user@a.example/") '(#f #f))
  (check-equal? (host-of #"GET" #"urn:x") '(#f #f)))

;; ---- Content-Type

(test-case "message: media types (RFC 9110 §8.3.1)"
  (check-equal? (parse-media-type #"text/html;charset=utf-8") (media-type #"text" #"html" '((#"charset" . #"utf-8"))))
  (check-equal? (parse-media-type #"Text/HTML; Charset=\"utf-8\"") (media-type #"text" #"html" '((#"charset" . #"utf-8"))))
  (check-equal? (parse-media-type #"text/html ; charset=\"a\\\"b\" ; x=y")
                (media-type #"text" #"html" '((#"charset" . #"a\"b") (#"x" . #"y"))))
  (check-equal? (parse-media-type #"application/json") (media-type #"application" #"json" '()))
  (check-equal? (parse-media-type #"application/json;") (media-type #"application" #"json" '()))
  (for ([bad (list #"text" #"text/" #"/html" #"text/html; charset" #"text/html; =x" #"text/html x" #"text/html; a=\"open")])
    (check-false (parse-media-type bad) (format "~s" bad)))
  (check-equal? (http-content-type (make-http-headers '((#"Content-Type" . #"a/b"))))
                (media-type #"a" #"b" '())))

;; ---- HTTP-date

(test-case "date: the three formats of RFC 9110 §5.6.7"
  (check-equal? (seconds->http-date 784111777) #"Sun, 06 Nov 1994 08:49:37 GMT")
  (check-equal? (http-date->seconds #"Sun, 06 Nov 1994 08:49:37 GMT") 784111777)
  (check-equal? (http-date->seconds #"Sunday, 06-Nov-94 08:49:37 GMT") 784111777)
  (check-equal? (http-date->seconds #"Sun Nov  6 08:49:37 1994") 784111777)
  (check-equal? (seconds->http-date 0) #"Thu, 01 Jan 1970 00:00:00 GMT")
  (check-equal? (seconds->http-date 951782400) #"Tue, 29 Feb 2000 00:00:00 GMT")
  (check-equal? (seconds->http-date -1) #"Wed, 31 Dec 1969 23:59:59 GMT"))

(test-case "date: round trip, invalid dates, two-digit years"
  (for ([s (in-range -2000000000 4000000000 7777777)])
    (check-equal? (http-date->seconds (seconds->http-date s)) s))
  (for ([bad (list #"Sun, 30 Feb 1994 08:49:37 GMT" #"Sun, 06 Nov 1994 24:00:00 GMT"
                   #"Sun, 06 Nov 1994 08:49:37 UTC" #"Sun, 6 Nov 1994 08:49:37 GMT"
                   #"Xyz, 06 Nov 1994 08:49:37 GMT" #"Sun, 06 Nox 1994 08:49:37 GMT" #"" #"garbage")])
    (check-false (http-date->seconds bad) (format "~s" bad)))
  ;; now = 2026: 94 is 1994 (2094 would be more than 50 years ahead), 30 is 2030
  (define now (http-date->seconds #"Thu, 17 Dec 2026 00:00:00 GMT"))
  (check-equal? (seconds->http-date (http-date->seconds #"Sunday, 06-Nov-94 08:49:37 GMT" #:now now))
                #"Sun, 06 Nov 1994 08:49:37 GMT")
  (check-equal? (seconds->http-date (http-date->seconds #"Wednesday, 06-Nov-30 08:49:37 GMT" #:now now))
                #"Wed, 06 Nov 2030 08:49:37 GMT"))

;; ---- status

(test-case "status: reasons and which responses have content"
  (check-equal? (http-status-reason 404) #"Not Found")
  (check-equal? (http-status-reason 431) #"Request Header Fields Too Large")
  (check-equal? (http-status-reason 299) #"")
  (check-true (http-status-has-body? #"GET" 200))
  (check-false (http-status-has-body? #"HEAD" 200))
  (check-false (http-status-has-body? #"GET" 204))
  (check-false (http-status-has-body? #"GET" 304))
  (check-false (http-status-has-body? #"GET" 100))
  (check-false (http-status-has-body? #"CONNECT" 200))
  (check-true (http-status-has-body? #"CONNECT" 407)))

(test-case "status: which responses end HTTP on the connection"
  (for ([c '((#"GET" 101 #t) (#"GET" 200 #f) (#"CONNECT" 200 #t) (#"CONNECT" 299 #t) (#"CONNECT" 300 #f) (#"CONNECT" 101 #t))])
    (check-equal? (http-status-switches? (car c) (cadr c)) (caddr c) (format "~s" c))))

;; ---- http-response

(test-case "http-response: the server's own fields are refused, however the headers are given"
  (define constant '((#"X" . #"y") (#"Content-Length" . #"5")))
  (define constant-te '((#"transfer-ENCODING" . #"chunked")))
  (for ([headers (list constant constant constant-te constant-te          ; again: nothing is remembered of them
                       (list (cons "Content-Length" (bytes-copy #"5"))) '((Transfer-Encoding . "gzip"))
                       (make-http-headers constant) (make-http-headers constant-te))])
    (check-exn #rx"set by the server" (lambda () (http-response 200 headers #"x"))))
  (define good '((#"X" . #"y")))
  (check-eq? (http-response-headers (http-response 200 good)) (http-response-headers (http-response 200 good))))

(test-case "http-response: the status"
  (for ([status '(200 999)]) (check-equal? (http-response-status (http-response status)) status))
  (for ([status (list 100 199 1000 -200 200.0 (expt 10 30) "200" #f)])
    (check-exn #rx"status in 200-999" (lambda () (http-response status)))))

(test-case "http-response: headers that are no list, also as the first call of all"
  (define new-response
    (parameterize ([current-namespace (make-base-empty-namespace)]) (dynamic-require 'net/http/server/util/message 'http-response)))
  (for ([i 2])
    (check-exn exn:fail:contract? (lambda () (new-response 200 #f #"x")))
    (new-response 200)))
