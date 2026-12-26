#lang racket/base
;; net/http/conn/util: the server connection engine run against a client made of the wire writer
;; and a response parser, without a network: keep-alive, pipelining and its limit, request content,
;; response framing, HEAD/204/304, 100-continue, Upgrade, errors answered by the engine, content
;; errors, timeouts, end of input, shutdown, informational responses, random splits.
(require rackunit
         racket/list
         net/http/message/util/headers
         net/http/message/util/message
         net/http/wire/util/limits
         net/http/wire/util/parser
         net/http/wire/util/writer
         net/http/conn/util/config
         net/http/conn/util/conn)

;; ---- client side

(define (rq method target [headers '()] [body #""] #:version [version 'http/1.1])
  (bytes-append (http1-request-head->bytes method target (if (eq? version 'http/1.1) (cons '(#"Host" . #"h") headers) headers)
                                           #:version version)
                body))

;; Responses in bs, answering requests with these methods: list of (list status headers body trailers)
(define (responses bs [methods '()] #:eof? [eof? #t])
  (define p (make-http1-parser 'response))
  (let loop ([i 0] [methods methods] [acc '()] [cur #f])
    (when (and (not cur) (pair? methods)) (http1-parser-set-request-method! p (car methods)))
    (define-values (evs next) (http1-parser-feed! p bs i))
    (define at-end? (= next (bytes-length bs)))
    (define evs* (if (and eof? at-end? (null? evs) (not (http1-parser-switched? p))) (http1-parser-eof! p) evs))
    (define-values (acc* cur* methods*)
      (for/fold ([acc acc] [cur cur] [methods methods]) ([e (in-list evs*)])
        (cond
          [(http-response-head? e)
           (values acc (list (http-response-head-status e) (http-headers->list (http-response-head-headers e)) #"" '()) methods)]
          [(http-body-data? e) (values acc (list-set cur 2 (bytes-append (list-ref cur 2) (http-body-data-bytes e))) methods)]
          [else
           (define done (list-set cur 3 (http-headers->list (http-message-end-trailers e))))
           (values (cons done acc) #f (if (and (>= (car done) 200) (pair? methods)) (cdr methods) methods))])))
    (cond
      [(or (http1-parser-switched? p) (and at-end? (null? evs*))) (reverse (if cur* (cons cur* acc*) acc*))]
      [else (loop next methods* acc* cur*)])))

(define (status-of r) (first r))
(define (field r name) (for/first ([pr (in-list (second r))] #:when (equal? (car pr) name)) (cdr pr)))
(define (body-of r) (third r))

;; ---- server side

;; Offer all of bs, re-offering what is left until the engine takes nothing more; (values events used)
(define (feed c bs [now 0])
  (let loop ([i 0] [acc '()])
    (define-values (evs used) (http1-conn-receive! c bs i (bytes-length bs) now))
    (if (or (= used i) (= used (bytes-length bs)))
        (values (append acc evs) used)
        (loop used (append acc evs)))))

(define (kinds evs)
  (for/list ([e (in-list evs)])
    (cond
      [(http-conn-request? e) (list 'req (http-conn-request-id e) (http-request-head-target (http-conn-request-head e)))]
      [(http-conn-body? e) (list 'body (http-conn-body-id e) (http-conn-body-bytes e))]
      [(http-conn-request-end? e) (list 'end (http-conn-request-end-id e))]
      [(http-conn-body-error? e) (list 'body-error (http-conn-body-error-id e) (http-conn-body-error-status e) (http-conn-body-error-kind e))]
      [(http-conn-error? e) (list 'error (http-conn-error-status e) (http-conn-error-kind e))])))

(define (merge evs)
  (let loop ([es (kinds evs)] [acc '()])
    (cond
      [(null? es) (reverse acc)]
      [(and (eq? (car (car es)) 'body) (pair? acc) (eq? (car (car acc)) 'body))
       (loop (cdr es) (cons (list 'body (cadr (car acc)) (bytes-append (caddr (car acc)) (caddr (car es)))) (cdr acc)))]
      [else (loop (cdr es) (cons (car es) acc))])))

(define (conn [cfg default-http-conn-config] [now 0]) (make-http1-server-conn cfg now))

;; ---- tests

(test-case "keep-alive GET: Content-Length from #:body, the idle timers"
  (define c (conn))
  (check-equal? (http1-conn-next-deadline c 0) 10000)   ; a new connection gets the header timeout
  (define-values (evs used) (feed c (rq #"GET" #"/a")))
  (check-equal? (kinds evs) '((req 0 #"/a") (end 0)))
  (check-equal? (http1-conn-current-request c) 0)
  (check-false (http1-conn-next-deadline c 100))          ; the application has the request
  (http1-conn-respond! c 0 200 '((#"Content-Type" . #"text/plain")) #:body #"ok")
  (define rs (responses (http1-conn-take-output! c) '(#"GET")))
  (check-equal? rs '((200 ((#"Content-Type" . #"text/plain") (#"Content-Length" . #"2")) #"ok" ())))
  (check-equal? (http1-conn-state c) 'open)
  (check-equal? (http1-conn-next-deadline c 5000) 65000)
  (check-equal? (http1-conn-next-deadline c 9000) 65000))

(test-case "pipelining: requests in order, responses only to the oldest, output in order"
  (define c (conn))
  (define-values (evs used) (feed c (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2") (rq #"GET" #"/3"))))
  (check-equal? (kinds evs) '((req 0 #"/1") (end 0) (req 1 #"/2") (end 1) (req 2 #"/3") (end 2)))
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 1 200 '() #:body #"x")))
  (for ([id 3]) (http1-conn-respond! c id 200 '() #:body (string->bytes/utf-8 (format "r~a" id))))
  (check-equal? (map body-of (responses (http1-conn-take-output! c) '(#"GET" #"GET" #"GET"))) '(#"r0" #"r1" #"r2")))

(test-case "pipelining: the limit stops reading at a message boundary"
  (define c (conn (make-http-conn-config #:limits (make-http-limits #:pipeline 2))))
  (define bs (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2") (rq #"GET" #"/3")))
  (define-values (evs used) (feed c bs))
  (check-equal? (map car (kinds evs)) '(req end req end))
  (check-false (http1-conn-reading? c))
  (http1-conn-respond! c 0 204 '())
  (http1-conn-finish! c)
  (check-true (http1-conn-reading? c))
  (define-values (evs2 used2) (http1-conn-receive! c bs used (bytes-length bs) 0))
  (check-equal? (kinds evs2) '((req 2 #"/3") (end 2)))
  (check-equal? used2 (bytes-length bs)))

(test-case "request content: Content-Length and chunked with trailers"
  (define c (conn))
  (define-values (evs used)
    (feed c (bytes-append (rq #"POST" #"/p" '((#"Content-Length" . #"5")) #"hello")
                          (rq #"PUT" #"/q" '((#"Transfer-Encoding" . #"chunked")) #"3\r\nabc\r\n0\r\nT: 1\r\n\r\n"))))
  (check-equal? (merge evs) '((req 0 #"/p") (body 0 #"hello") (end 0) (req 1 #"/q") (body 1 #"abc") (end 1)))
  (check-equal? (http-conn-request-framing (first evs)) 5)
  (check-equal? (http-headers->list (http-conn-request-end-trailers (last evs))) '((#"T" . #"1"))))

(test-case "response framing: chunked when the length is unknown, trailers"
  (define c (conn))
  (feed c (rq #"GET" #"/s"))
  (http1-conn-respond! c 0 200 '())
  (http1-conn-send-body! c #"abc")
  (http1-conn-send-body! c #"")
  (http1-conn-send-body! c #"defg" 1 3)
  (http1-conn-finish! c (make-http-headers '((#"X-Sum" . #"5"))))
  (check-equal? (responses (http1-conn-take-output! c) '(#"GET"))
                '((200 ((#"Transfer-Encoding" . #"chunked")) #"abcef" ((#"X-Sum" . #"5")))))
  (check-equal? (http1-conn-state c) 'open))

(test-case "HTTP/1.0: content until close without a length; keep-alive with one"
  (define c (conn))
  (feed c (rq #"GET" #"/" #:version 'http/1.0))
  (http1-conn-respond! c 0 200 '())
  (http1-conn-send-body! c #"until close")
  (http1-conn-finish! c)
  (check-equal? (http1-conn-state c) 'closing)
  (define out (http1-conn-take-output! c))
  (check-equal? (http1-conn-state c) 'closed)
  (check-equal? (responses out '(#"GET")) '((200 ((#"Connection" . #"close")) #"until close" ())))
  (define d (conn))
  (feed d (rq #"GET" #"/" '((#"Connection" . #"keep-alive")) #:version 'http/1.0))
  (http1-conn-respond! d 0 200 '() #:body #"k")
  (check-equal? (responses (http1-conn-take-output! d) '(#"GET"))
                '((200 ((#"Content-Length" . #"1") (#"Connection" . #"keep-alive")) #"k" ())))
  (check-equal? (http1-conn-state d) 'open))

(test-case "HTTP/1.1 Connection: keep-alive: persists, no Connection in the answer; with close it closes"
  (define c (conn))
  (feed c (bytes-append (rq #"GET" #"/1" '((#"Connection" . #"keep-alive")))
                        (rq #"GET" #"/2" '((#"Connection" . #"Keep-Alive")))))
  (http1-conn-respond! c 0 200 '() #:body #"1")
  (http1-conn-respond! c 1 200 '() #:body #"2")
  (check-equal? (responses (http1-conn-take-output! c) '(#"GET" #"GET"))
                '((200 ((#"Content-Length" . #"1")) #"1" ()) (200 ((#"Content-Length" . #"1")) #"2" ())))
  (check-equal? (http1-conn-state c) 'open)
  (define d (conn))
  (feed d (rq #"GET" #"/" '((#"Connection" . #"keep-alive") (#"Connection" . #"close"))))
  (http1-conn-respond! d 0 200 '() #:body #"x")
  (check-equal? (field (car (responses (http1-conn-take-output! d) '(#"GET"))) #"Connection") #"close")
  (check-equal? (http1-conn-state d) 'closed))

(test-case "Connection: close in a request: answered with close, nothing after it is read"
  (define c (conn))
  (define bs (bytes-append (rq #"GET" #"/1" '((#"Connection" . #"close"))) (rq #"GET" #"/2")))
  (define-values (evs used) (feed c bs))
  (check-equal? (kinds evs) '((req 0 #"/1") (end 0)))
  (check-equal? used (- (bytes-length bs) (bytes-length (rq #"GET" #"/2"))))
  (http1-conn-respond! c 0 200 '() #:body #"x")
  (check-equal? (field (car (responses (http1-conn-take-output! c) '(#"GET"))) #"Connection") #"close")
  (check-equal? (http1-conn-state c) 'closed)
  ;; the caller's own Connection: close is not doubled
  (define d (conn))
  (feed d (rq #"GET" #"/"))
  (http1-conn-respond! d 0 200 '((#"Connection" . #"close")) #:body #"")
  (check-equal? (second (car (responses (http1-conn-take-output! d) '(#"GET"))))
                '((#"Connection" . #"close") (#"Content-Length" . #"0")))
  (check-equal? (http1-conn-state d) 'closed)
  ;; pipelined behind a keep-alive request: the queue's last request decides, not its first
  (define e (conn))
  (define third (rq #"GET" #"/3"))
  (define bs3 (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2" '((#"Connection" . #"close"))) third))
  (define-values (evs3 used3) (feed e bs3))
  (check-equal? (kinds evs3) '((req 0 #"/1") (end 0) (req 1 #"/2") (end 1)))
  (check-equal? used3 (- (bytes-length bs3) (bytes-length third))))

(test-case "no content for HEAD, 204, 304; data given is dropped"
  (define c (conn))
  (feed c (bytes-append (rq #"HEAD" #"/h") (rq #"GET" #"/n") (rq #"GET" #"/m")))
  (http1-conn-respond! c 0 200 '() #:body #"not sent")
  (http1-conn-respond! c 1 204 '())
  (http1-conn-send-body! c #"dropped")
  (http1-conn-finish! c)
  (http1-conn-respond! c 2 304 '() #:length 42)
  (http1-conn-finish! c)
  (check-equal? (responses (http1-conn-take-output! c) '(#"HEAD" #"GET" #"GET"))
                '((200 ((#"Content-Length" . #"8")) #"" ()) (204 () #"" ()) (304 ((#"Content-Length" . #"42")) #"" ())))
  (check-equal? (http1-conn-state c) 'open))

(test-case "contract: framing fields, length checks, order of calls"
  (define c (conn))
  (feed c (rq #"GET" #"/"))
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 0 200 '((#"Content-Length" . #"1")))))
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 0 200 '((#"Transfer-Encoding" . #"chunked")))))
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 0 200 '() #:length 3 #:body #"ab")))
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 0 100 '())))
  (check-exn exn:fail:contract? (λ () (http1-conn-send-body! c #"x")))
  (check-exn exn:fail:contract? (λ () (http1-conn-finish! c)))
  (http1-conn-respond! c 0 200 '() #:length 3)
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 0 200 '())))
  (http1-conn-send-body! c #"ab")
  (check-exn exn:fail:contract? (λ () (http1-conn-send-body! c #"cd")))
  (check-exn exn:fail:contract? (λ () (http1-conn-finish! c)))
  (http1-conn-send-body! c #"c")
  (http1-conn-finish! c)
  (check-equal? (map body-of (responses (http1-conn-take-output! c) '(#"GET"))) '(#"abc")))

(test-case "100-continue: sent on request, no content timeout while waiting"
  (define c (conn))
  (define-values (evs used) (feed c (rq #"PUT" #"/u" '((#"Expect" . #"100-continue") (#"Content-Length" . #"4"))) 1000))
  (check-equal? (kinds evs) '((req 0 #"/u")))
  (check-false (http1-conn-next-deadline c 1000))
  (check-true (http1-conn-continue! c 0))
  (check-false (http1-conn-continue! c 0))
  (check-equal? (http1-conn-take-output! c) #"HTTP/1.1 100 Continue\r\n\r\n")
  (check-equal? (http1-conn-next-deadline c 2000) 31000)
  (define-values (evs2 used2) (feed c #"data" 2000))
  (check-equal? (kinds evs2) '((body 0 #"data") (end 0)))
  (http1-conn-respond! c 0 201 '() #:body #"")
  (check-equal? (http1-conn-state c) 'open))

(test-case "100-continue: no longer to come once the response has started, so the content's timeout runs"
  (define c (conn))
  (feed c (rq #"PUT" #"/u" '((#"Expect" . #"100-continue") (#"Content-Length" . #"4"))) 1000)
  (check-false (http1-conn-next-deadline c 1000))
  (http1-conn-respond! c 0 200 '())
  (check-false (http1-conn-continue! c 0))
  (check-equal? (http1-conn-next-deadline c 1000) 31000)
  (check-equal? (kinds (http1-conn-timeout! c 31000)) '((body-error 0 408 body-timeout))))

(test-case "100-continue: a final answer without reading the content closes the connection"
  (define c (conn))
  (feed c (rq #"PUT" #"/u" '((#"Expect" . #"100-continue") (#"Content-Length" . #"4"))))
  (http1-conn-respond! c 0 417 '() #:body #"")
  (check-exn exn:fail:contract? (λ () (http1-conn-continue! c 0)))
  (check-equal? (field (car (responses (http1-conn-take-output! c) '(#"PUT"))) #"Connection") #"close")
  (check-equal? (http1-conn-state c) 'closed)
  ;; HTTP/1.0 ignores Expect
  (define d (conn))
  (feed d (rq #"PUT" #"/u" '((#"Expect" . #"100-continue") (#"Content-Length" . #"1")) #:version 'http/1.0))
  (check-false (http1-conn-continue! d 0)))

(test-case "Upgrade: parsing waits for the answer; 101 switches and leaves the rest to the caller"
  (define c (conn))
  (define bs (bytes-append (rq #"GET" #"/ws" '((#"Upgrade" . #"websocket") (#"Connection" . #"Upgrade"))) #"\x81\x00"))
  (define-values (evs used) (feed c bs))
  (check-equal? (kinds evs) '((req 0 #"/ws") (end 0)))
  (check-equal? (subbytes bs used) #"\x81\x00")
  (check-false (http1-conn-reading? c))
  (http1-conn-respond! c 0 101 '((#"Upgrade" . #"websocket") (#"Connection" . #"Upgrade")))
  (check-equal? (http1-conn-state c) 'upgraded)
  (check-equal? (responses (http1-conn-take-output! c) '(#"GET"))
                '((101 ((#"Upgrade" . #"websocket") (#"Connection" . #"Upgrade")) #"" ())))
  (check-false (http1-conn-reading? c))
  (check-false (http1-conn-next-deadline c 0)))

(test-case "Upgrade declined: parsing goes on with the bytes after it"
  (define c (conn))
  (define bs (bytes-append (rq #"GET" #"/ws" '((#"Upgrade" . #"h2c") (#"Connection" . #"Upgrade"))) (rq #"GET" #"/next")))
  (define-values (evs used) (feed c bs))
  (check-equal? (length evs) 2)
  (http1-conn-respond! c 0 200 '() #:body #"no")
  (define-values (evs2 used2) (http1-conn-receive! c bs used (bytes-length bs) 0))
  (check-equal? (kinds evs2) '((req 1 #"/next") (end 1)))
  ;; 101 to a request without Upgrade is refused; CONNECT 2xx switches
  (check-exn exn:fail:contract? (λ () (http1-conn-respond! c 1 101 '())))
  (define d (conn))
  (feed d (rq #"CONNECT" #"example.com:443" '() #"tunnel bytes"))
  (http1-conn-respond! d 0 200 '())
  (check-equal? (http1-conn-state d) 'upgraded))

(test-case "head errors: the engine answers after the earlier responses and closes"
  (define c (conn))
  (define-values (evs used) (feed c (bytes-append (rq #"GET" #"/ok") #"GET /bad HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")))
  (check-equal? (kinds evs) '((req 0 #"/ok") (end 0) (error 400 bad-host)))
  (check-false (http1-conn-reading? c))
  (check-equal? (http1-conn-take-output! c) #"")
  (http1-conn-respond! c 0 200 '() #:body #"fine")
  (check-equal? (map (λ (r) (list (status-of r) (field r #"Connection"))) (responses (http1-conn-take-output! c) '(#"GET" #"GET")))
                '((200 #f) (400 #"close")))
  (check-equal? (http1-conn-state c) 'closed)
  ;; with nothing owed the answer is immediate
  (define d (conn (make-http-conn-config #:limits (make-http-limits #:field-count 2))))
  (define-values (evs2 used2) (feed d (rq #"GET" #"/" '((#"A" . #"1") (#"B" . #"2")))))
  (check-equal? (kinds evs2) '((error 431 too-many-fields)))
  (check-equal? (map status-of (responses (http1-conn-take-output! d))) '(431))
  (check-equal? (http1-conn-state d) 'closed))

(test-case "content bounds: Content-Length past the bound is answered 413 before the request is delivered"
  (define cfg (make-http-conn-config
               #:body-limit (λ (head) (if (equal? (http-request-head-target head) #"/big") 100 10))))
  (define c (conn cfg))
  (define-values (evs used) (feed c (rq #"POST" #"/small" '((#"Content-Length" . #"11")))))
  (check-equal? (kinds evs) '((error 413 body-too-large)))
  (check-equal? (map status-of (responses (http1-conn-take-output! c))) '(413))
  (define d (conn cfg))
  (define-values (evs2 used2) (feed d (rq #"POST" #"/big" '((#"Content-Length" . #"50")) (make-bytes 50 65))))
  (check-equal? (map car (kinds evs2)) '(req body end)))

(test-case "content errors: chunked past the bound fails the request; its answer closes"
  (define c (conn (make-http-conn-config #:limits (make-http-limits #:body 4))))
  (define-values (evs used) (feed c (rq #"POST" #"/c" '((#"Transfer-Encoding" . #"chunked")) #"3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n")))
  ;; content parsed in the same feed as the error is not delivered: the content has failed
  (check-equal? (first (kinds evs)) '(req 0 #"/c"))
  (check-equal? (last (kinds evs)) '(body-error 0 413 body-too-large))
  (check-false (http1-conn-reading? c))
  (http1-conn-respond! c 0 413 '() #:body #"")
  (check-equal? (field (car (responses (http1-conn-take-output! c) '(#"POST"))) #"Connection") #"close")
  (check-equal? (http1-conn-state c) 'closed)
  ;; malformed chunk
  (define d (conn))
  (define-values (evs2 used2) (feed d (rq #"POST" #"/c" '((#"Transfer-Encoding" . #"chunked")) #"zz\r\n")))
  (check-equal? (kinds evs2) '((req 0 #"/c") (body-error 0 400 bad-chunk))))

(test-case "timeouts: header, keep-alive, content idle; none while the application works"
  ;; header: from the first byte of the head
  (define c (conn))
  (feed c #"GET / HTTP/1.1\r\nHo" 3000)
  (check-equal? (http1-conn-next-deadline c 3000) 13000)
  (check-equal? (http1-conn-timeout! c 12999) '())
  (check-equal? (kinds (http1-conn-timeout! c 13000)) '((error 408 header-timeout)))
  (check-equal? (map status-of (responses (http1-conn-take-output! c))) '(408))
  (check-equal? (http1-conn-state c) 'closed)
  ;; keep-alive: closes without an answer
  (define d (conn))
  (feed d (rq #"GET" #"/"))
  (check-false (http1-conn-next-deadline d 1000))
  (check-equal? (http1-conn-timeout! d 999999) '())
  (http1-conn-respond! d 0 200 '() #:body #"")
  (http1-conn-take-output! d)
  (check-equal? (http1-conn-next-deadline d 2000) 62000)
  (check-equal? (kinds (http1-conn-timeout! d 62000)) '((error #f idle-timeout)))
  (check-equal? (http1-conn-take-output! d) #"")
  (check-equal? (http1-conn-state d) 'closed)
  ;; a new connection that never speaks
  (define e (conn default-http-conn-config 500))
  (check-equal? (kinds (http1-conn-timeout! e 10500)) '((error #f idle-timeout)))
  ;; content idle: each content byte restarts the timer
  (define f (conn))
  (feed f (rq #"POST" #"/" '((#"Content-Length" . #"10")) #"abc") 0)
  (check-equal? (http1-conn-next-deadline f 0) 30000)
  (feed f #"de" 20000)
  (check-equal? (http1-conn-next-deadline f 20000) 50000)
  (check-equal? (kinds (http1-conn-timeout! f 50000)) '((body-error 0 408 body-timeout)))
  (http1-conn-respond! f 0 408 '() #:body #"")
  (check-equal? (field (car (responses (http1-conn-take-output! f) '(#"POST"))) #"Connection") #"close"))

;; the application answers the first request long after half of the next one came
(test-case "timeouts: a head received in part while a request is unanswered is timed from the answer"
  (define c (conn))
  (feed c (bytes-append (rq #"GET" #"/one") #"GET /two HTTP/1.1\r\nHo") 0)
  (check-false (http1-conn-next-deadline c 0))
  (check-equal? (http1-conn-timeout! c 15000) '())
  (http1-conn-respond! c 0 200 '() #:body #"one")
  (check-equal? (http1-conn-next-deadline c 15000) 25000)
  (check-equal? (http1-conn-next-deadline c 16000) 25000)
  (check-equal? (http1-conn-timeout! c 24999) '())
  (check-equal? (kinds (http1-conn-timeout! c 25000)) '((error 408 header-timeout)))
  ;; the rest in time: the request is read as usual, and the next head has its own time
  (define d (conn))
  (feed d (bytes-append (rq #"GET" #"/one") #"GET /two HTTP/1.1\r\nHo") 0)
  (http1-conn-respond! d 0 200 '() #:body #"one")
  (check-equal? (http1-conn-next-deadline d 15000) 25000)
  (define-values (evs used) (feed d #"st: h\r\n\r\n" 20000))
  (check-equal? (kinds evs) '((req 1 #"/two") (end 1)))
  (http1-conn-respond! d 1 200 '() #:body #"two")
  (feed d #"GET" 30000)
  (check-equal? (http1-conn-next-deadline d 30000) 40000))

(test-case "timeouts: content idle counts the time in which the application waits for the content"
  (define c (conn))
  (feed c (rq #"POST" #"/" '((#"Content-Length" . #"10")) #"abc") 0)
  (http1-conn-content-wanted! c -inf.0 40000)
  (check-equal? (http1-conn-timeout! c 40000) '())
  (check-equal? (http1-conn-next-deadline c 40000) 70000)
  ;; the wait ended after 10 s; the next one, much later, has 20 s left, and the one after it, begun as
  ;; that one ended, no more
  (http1-conn-content-wanted! c 50000 100000)
  (check-equal? (http1-conn-next-deadline c 100000) 120000)
  (http1-conn-content-wanted! c 110000 110000)
  (check-equal? (http1-conn-next-deadline c 110000) 120000)
  ;; content came after the last wait ended: the time starts again
  (feed c #"d" 115000)
  (http1-conn-content-wanted! c 112000 200000)
  (check-equal? (http1-conn-next-deadline c 200000) 230000)
  (check-equal? (kinds (http1-conn-timeout! c 230000)) '((body-error 0 408 body-timeout)))
  ;; no content is being received: nothing to time
  (define d (conn))
  (http1-conn-content-wanted! d -inf.0 5000)
  (check-equal? (http1-conn-next-deadline d 5000) 10000))

(test-case "body-limit that raises, or returns no bound: that request is answered 500, the ones before it as usual"
  (for ([bad (list (λ (head) (error "no limit")) (λ (head) (raise 'odd)) (λ (head) -1) (λ (head) #f) (λ (head) "1"))])
    (define c (conn (make-http-conn-config #:body-limit (λ (head) (if (equal? (http-request-head-target head) #"/ok") 10 (bad head))))))
    (define-values (evs used) (feed c (bytes-append (rq #"GET" #"/ok") (rq #"GET" #"/bad"))))
    (check-equal? (kinds evs) '((req 0 #"/ok") (end 0) (error 500 body-limit)))
    (http1-conn-respond! c 0 200 '() #:body #"fine")
    (check-equal? (map status-of (responses (http1-conn-take-output! c) '(#"GET" #"GET"))) '(200 500))
    (check-equal? (http1-conn-state c) 'closed)))

(test-case "content: a range that is not one of the bytes is refused with every framing, and nothing is added"
  (for* ([status+length '((200 #f) (200 40000) (204 #f))] [size '(100 20000)])
    (define c (conn))
    (feed c (rq #"GET" #"/"))
    (http1-conn-respond! c 0 (car status+length) '() #:length (cadr status+length))
    (define before (http1-conn-output-size c))
    (define bs (make-bytes size 97))
    (for ([range (list (list 2 (add1 size)) (list 3 2) (list -1 5) (list 0.0 5) (list 0 5.0) (list (add1 size)))])
      (check-exn exn:fail:contract? (λ () (apply http1-conn-send-body! c bs range)) (format "~a ~a ~a" status+length size range)))
    (check-exn exn:fail:contract? (λ () (http1-conn-send-body! c "text" 0 4)))
    (check-equal? (http1-conn-output-size c) before)
    (http1-conn-send-body! c bs size)
    (http1-conn-send-body! c bs 0 size)))

(test-case "a response that is refused leaves nothing in the output; one in progress can be taken back"
  (define c (conn))
  (feed c (rq #"GET" #"/"))
  (for ([refused (list (λ () (http1-conn-respond! c 0 200 '() #:reason "OK\r\nX: y" #:body #""))
                       (λ () (http1-conn-respond! c 0 200 '() #:date 'today #:body #""))
                       (λ () (http1-conn-respond! c 0 200 '((#"X" . #"a\r\nb")) #:body #""))
                       (λ () (http1-conn-informational! c 0 103 '((#"X" . #"a\r\nb")))))])
    (check-exn exn:fail:contract? refused)
    (check-equal? (http1-conn-output-size c) 0)
    (check-false (http1-conn-responding? c)))
  (check-false (http1-conn-retract! c))
  (http1-conn-continue! c 0)
  (http1-conn-informational! c 0 103 '())
  (define before (http1-conn-output-size c))
  (http1-conn-respond! c 0 200 '() #:length 40000)
  (check-true (http1-conn-responding? c))
  (http1-conn-send-body! c (make-bytes 20000 1))
  (check-exn exn:fail:contract? (λ () (http1-conn-send-body! c (make-bytes 30000 1))))
  (check-true (http1-conn-retract! c))
  (check-equal? (http1-conn-output-size c) before)
  (check-false (http1-conn-output-borrowed? c))
  (check-equal? (http1-conn-current-request c) 0)
  ;; not once some of the output was taken
  (http1-conn-respond! c 0 200 '())
  (http1-conn-send-body! c #"ab")
  (http1-conn-take-output! c)
  (check-false (http1-conn-retract! c))
  (check-exn exn:fail:contract? (λ () (http1-conn-finish! c '((#"X" . #"a\r\nb")))))
  (check-equal? (http1-conn-output-size c) 0)
  (http1-conn-finish! c)
  (check-equal? (http1-conn-take-output! c) #"0\r\n\r\n"))

(test-case "output: its size, the part after some bytes, and whether its content can change"
  (define c (conn))
  (feed c (apply bytes-append (for/list ([k 3]) (rq #"GET" #"/"))))
  (http1-conn-respond! c 0 200 '() #:body (make-bytes 16383 1))
  (http1-conn-respond! c 1 200 '() #:body (bytes->immutable-bytes (make-bytes 20000 2)))
  (check-false (http1-conn-output-borrowed? c))
  (http1-conn-respond! c 2 200 '() #:body (make-bytes 20000 3))
  (check-true (http1-conn-output-borrowed? c))
  (define n (http1-conn-output-size c))
  (define parts (for/list ([k '(0 5 16400 16500 40000 56000)]) (http1-conn-output-from c k)))
  (define all (http1-conn-take-output! c))
  (check-equal? (bytes-length all) n)
  (for ([p parts] [k '(0 5 16400 16500 40000 56000)]) (check-true (equal? p (subbytes all k))))
  (check-false (http1-conn-output-borrowed? c)))

(test-case "end of input: idle closes; owed responses go out with close; cut-short requests"
  (define c (conn))
  (check-equal? (http1-conn-eof! c 0) '())
  (check-equal? (http1-conn-state c) 'closing)
  (define d (conn))
  (feed d (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2")))
  (http1-conn-eof! d 0)
  (http1-conn-respond! d 0 200 '() #:body #"a")
  (http1-conn-respond! d 1 200 '() #:body #"b")
  (check-equal? (map (λ (r) (field r #"Connection")) (responses (http1-conn-take-output! d) '(#"GET" #"GET"))) '(#f #"close"))
  (check-equal? (http1-conn-state d) 'closed)
  (define e (conn))
  (feed e (rq #"POST" #"/" '((#"Content-Length" . #"10")) #"abc"))
  (check-equal? (kinds (http1-conn-eof! e 0)) '((body-error 0 400 incomplete)))
  (define f (conn))
  (feed f #"GET / HT")
  (check-equal? (kinds (http1-conn-eof! f 0)) '((error #f incomplete)))
  (check-equal? (http1-conn-take-output! f) #"")
  (check-equal? (http1-conn-state f) 'closed))

(test-case "shutdown: idle closes at once; received requests are answered, the last with close"
  (define c (conn))
  (http1-conn-shutdown! c)
  (check-equal? (http1-conn-state c) 'closing)
  (define d (conn))
  (define bs (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2")))
  (define-values (evs used) (http1-conn-receive! d bs 0 (bytes-length (rq #"GET" #"/1")) 0))
  (http1-conn-shutdown! d)
  (define-values (evs2 used2) (http1-conn-receive! d bs used (bytes-length bs) 0))
  (check-equal? evs2 '())
  (http1-conn-respond! d 0 200 '() #:body #"")
  (check-equal? (field (car (responses (http1-conn-take-output! d) '(#"GET"))) #"Connection") #"close")
  (check-equal? (http1-conn-state d) 'closed))

(test-case "shutdown inside request content: the content is read, nothing after it"
  (define c (conn))
  (define bs (bytes-append (rq #"POST" #"/p" '((#"Content-Length" . #"6")) #"abcdef") (rq #"GET" #"/next")))
  (define-values (evs used) (http1-conn-receive! c bs 0 (- (bytes-length bs) (bytes-length (rq #"GET" #"/next")) 3) 0))
  (check-equal? (merge evs) '((req 0 #"/p") (body 0 #"abc")))
  (http1-conn-shutdown! c)
  (check-true (http1-conn-reading? c))
  (define-values (evs2 used2) (feed c (subbytes bs used)))
  (check-equal? (merge evs2) '((body 0 #"def") (end 0)))
  (check-false (http1-conn-reading? c))
  (http1-conn-respond! c 0 200 '() #:body #"")
  (check-equal? (field (car (responses (http1-conn-take-output! c) '(#"POST"))) #"Connection") #"close")
  (check-equal? (http1-conn-state c) 'closed))

(test-case "Date, informational responses, reason phrases"
  (define c (conn))
  (feed c (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2")))
  (check-true (http1-conn-informational! c 0 103 '((#"Link" . #"</s.css>; rel=preload"))))
  (http1-conn-respond! c 0 200 '() #:body #"" #:date #"Sun, 06 Nov 1994 08:49:37 GMT" #:reason "Fine")
  (http1-conn-respond! c 1 200 '((#"Date" . #"x")) #:body #"" #:date #"Sun, 06 Nov 1994 08:49:37 GMT")
  (define out (http1-conn-take-output! c))
  (check-true (regexp-match? #rx#"^HTTP/1.1 103 Early Hints\r\nLink: </s.css>; rel=preload\r\n\r\nHTTP/1.1 200 Fine\r\n" out))
  (check-equal? (map second (responses out '(#"GET" #"GET" #"GET")))
                '(((#"Link" . #"</s.css>; rel=preload"))
                  ((#"Date" . #"Sun, 06 Nov 1994 08:49:37 GMT") (#"Content-Length" . #"0"))
                  ((#"Date" . #"x") (#"Content-Length" . #"0"))))
  (define d (conn))
  (feed d (rq #"GET" #"/" #:version 'http/1.0))
  (check-false (http1-conn-informational! d 0 103 '())))

(test-case "splits: random pieces give the events of one whole offer (fixed seed)"
  (define stream (bytes-append (rq #"GET" #"/1")
                               (rq #"POST" #"/2" '((#"Content-Length" . #"11")) #"hello world")
                               (rq #"PUT" #"/3" '((#"Transfer-Encoding" . #"chunked")) #"5\r\n01234\r\n3;x\r\nabc\r\n0\r\n\r\n")
                               (rq #"GET" #"/4")))
  (define (run pieces)
    (define c (conn))
    (define-values (evs left)
      (for/fold ([evs '()] [left #""]) ([piece pieces])
        (define buf (bytes-append left piece))
        (define-values (e used) (feed c buf))
        (values (append evs e) (subbytes buf used))))
    (list (merge evs) left))
  (define whole (run (list stream)))
  (check-equal? (map car (car whole)) '(req end req body end req body end req end))
  (random-seed 1217)
  (for ([round 300])
    (define cuts (sort (remove-duplicates (for/list ([i (random 8)]) (random (add1 (bytes-length stream))))) <))
    (define pieces (for/list ([a (cons 0 cuts)] [b (append cuts (list (bytes-length stream)))]) (subbytes stream a b)))
    (check-equal? (run pieces) whole (format "cuts ~a" cuts))))

;; ---- the kept head of a repeated response (README, "H24")

;; the same table with another identity, which keeps no head
(define (again h) (fields->http-headers (http-headers-fields h)))

(test-case "a repeated response head is the one written anew: random responses (fixed seed)"
  (define tables
    (list (make-http-headers '((#"Content-Type" . #"text/plain")))
          (make-http-headers '((#"Content-Type" . #"text/html") ("X-A" . "b") (x-n . 12)))
          empty-http-headers
          (make-http-headers '((#"Date" . #"its own") (#"X-Digits" . #"123")))
          (make-http-headers '((#"Connection" . #"close")))
          (make-http-headers (list (cons 'x-long (make-string 1100 #\l))))
          (make-http-headers (list (cons #"X-Mutable" (bytes-copy #"value"))))))
  (define dates (list #f #"Sun, 06 Nov 1994 08:49:37 GMT" #"Sun, 06 Nov 1994 08:49:38 GMT" (bytes-copy #"mutable")))
  (define sizes '(0 1 9 10 1024 1024 16383 16384 70000))
  (define (pick l) (list-ref l (random (length l))))
  ;; most of the time the last choice again, so that heads repeat
  (define (often old l) (if (and old (< (random 10) 8)) old (pick l)))
  (random-seed 1225)
  (for ([round 400])
    (define a (conn))
    (define b (conn))
    (for/fold ([h #f] [date (void)] [status #f] [size #f] [method #f])
              ([i 25] #:break (not (http1-conn-reading? a)))
      (define h* (often h tables))
      (define date* (if (or (void? date) (zero? (random 10))) (pick dates) date))
      (define status* (often status '(200 200 200 404 204 304 777)))
      (define size* (often size sizes))
      (define method* (often method '(#"GET" #"GET" #"POST" #"HEAD" #"BREW")))
      (define version (if (zero? (random 40)) 'http/1.0 'http/1.1))
      (define extra (case (random 60) [(0) '((#"Connection" . #"close"))] [(1) '((#"Connection" . #"keep-alive"))] [else '()]))
      (define in (apply bytes-append (for/list ([k (add1 (random 2))]) (rq method* #"/" extra #:version version))))
      (define reason (and (zero? (random 20)) #"Because"))
      (define len? (zero? (random 3)))
      (define body (make-bytes size* (+ 97 (random 26))))
      (define stop? (zero? (random 100)))
      (define take? (positive? (random 4)))
      (define (step c h)
        (feed c in i)
        (when stop? (http1-conn-shutdown! c))
        (let loop ()
          (define id (http1-conn-current-request c))
          (when id
            (http1-conn-respond! c id status* h #:date date* #:reason reason #:body body #:length (and len? size*))
            (loop)))
        (list (if take? (http1-conn-take-output! c) (http1-conn-output-from c 0))
              (http1-conn-state c) (http1-conn-reading? c) (http1-conn-idle? c)
              (http1-conn-responding? c) (http1-conn-pending-requests c)
              (http1-conn-next-deadline c (+ i 1)) (http1-conn-output-borrowed? c)))
      (check-equal? (step a h*) (step b (again h*)) (format "round ~a step ~a" round i))
      (values h* date* status* size* method*))))

(test-case "a repeated response head: bytes that the application changes are sent as they are then"
  (define value (bytes-copy #"one"))
  (define date (bytes-copy #"now"))
  (define h (make-http-headers (list (cons #"X" value))))
  (define c (conn))
  (define (respond! h date)
    (feed c (rq #"GET" #"/"))
    (http1-conn-respond! c (http1-conn-current-request c) 200 h #:date date #:body #"b")
    (second (first (responses (http1-conn-take-output! c) '(#"GET")))))
  (for ([i 4]) (respond! h #"d"))
  (bytes-copy! value 0 #"two")
  (check-equal? (respond! h #"d") '((#"X" . #"two") (#"Date" . #"d") (#"Content-Length" . #"1")))
  (define fixed (make-http-headers '((#"X" . #"one"))))
  (for ([i 4]) (respond! fixed date))
  (bytes-copy! date 0 #"two")
  (check-equal? (respond! fixed date) '((#"X" . #"one") (#"Date" . #"two") (#"Content-Length" . #"1"))))

(test-case "a repeated response head: a table that was used once is not held"
  (define c (conn))
  (define (respond! h)
    (feed c (rq #"GET" #"/"))
    (http1-conn-respond! c (http1-conn-current-request c) 200 h #:body #"b")
    (http1-conn-take-output! c)
    (make-weak-box h))
  (define held (for/list ([i 5]) (respond! (make-http-headers (list (cons 'etag i))))))
  (collect-garbage)
  (check-equal? (map weak-box-value held) '(#f #f #f #f #f))
  (check-true (http1-conn-idle? c)))

(test-case "a repeated response head: not where the connection does not simply stay open"
  (define h (make-http-headers '((#"X" . #"one"))))
  ;; the fields of the response after three with the same head; in: the request, then: what happens before it
  (define (after in [then void])
    (define c (conn))
    (define (respond!) (http1-conn-respond! c (http1-conn-current-request c) 200 h #:body #"b"))
    (for ([i 3]) (feed c (rq #"GET" #"/")) (respond!))
    (http1-conn-take-output! c)
    (feed c in)
    (then c)
    (respond!)
    (list (cdr (second (first (responses (http1-conn-take-output! c))))) (http1-conn-state c)))
  (define (closes) '(((#"Content-Length" . #"1") (#"Connection" . #"close")) closed))
  (check-equal? (after (rq #"GET" #"/")) '(((#"Content-Length" . #"1")) open))
  (check-equal? (after (rq #"GET" #"/" '((#"Connection" . #"close")))) (closes))
  (check-equal? (after (rq #"GET" #"/" #:version 'http/1.0)) (closes))
  (check-equal? (after (rq #"GET" #"/" '((#"Host" . #"h") (#"Connection" . #"keep-alive")) #:version 'http/1.0))
                '(((#"Content-Length" . #"1") (#"Connection" . #"keep-alive")) open))
  ;; content that has not come
  (check-equal? (after (rq #"GET" #"/" '((#"Content-Length" . #"3")))) (closes))
  (check-equal? (after (rq #"GET" #"/") (λ (c) (http1-conn-eof! c 0))) (closes))
  ;; a request in progress when the server stops
  (check-equal? (after (rq #"GET" #"/" '((#"Content-Length" . #"3")) #"a")
                       (λ (c) (http1-conn-shutdown! c) (feed c #"bc")))
                (closes)))

(test-case "a repeated response head: what is kept"
  (define h (make-http-headers '((#"X" . #"one"))))
  ;; the response to an HTTP/1.0 request has a Connection field, so its head is not kept
  (define c (conn))
  (define (answer! version body)
    (feed c (rq #"GET" #"/" (if (eq? version 'http/1.0) '((#"Host" . #"h") (#"Connection" . #"keep-alive")) '()) #:version version))
    (http1-conn-respond! c (http1-conn-current-request c) 200 h #:body body)
    (first (responses (http1-conn-take-output! c))))
  (for ([i 3]) (answer! 'http/1.0 #"b"))
  (check-equal? (answer! 'http/1.1 #"0123456789") '(200 ((#"X" . #"one") (#"Content-Length" . #"10")) #"0123456789" ()))
  ;; nor when the application can change a name
  (define name (bytes-copy #"Xone"))
  (define changing (fields->http-headers (list (http-field #"xone" name #"v"))))
  (define (head!)
    (feed c (rq #"GET" #"/"))
    (http1-conn-respond! c (http1-conn-current-request c) 200 changing #:body #"b")
    (http1-conn-take-output! c))
  (for ([i 3]) (head!))
  (bytes-copy! name 0 #"Xtwo")
  (check-regexp-match #rx#"\r\nXtwo: v\r\n" (head!)))

(test-case "a repeated response head: a long one takes no memory"
  (define h (make-http-headers (list (cons 'x (make-string 7000 #\l)))))
  ;; bytes for each idle connection after n responses
  (define (bytes-after n)
    (collect-garbage)
    (define before (current-memory-use))
    (define cs
      (for/list ([k 500])
        (define c (conn))
        (for ([i n])
          (feed c (rq #"GET" #"/"))
          (http1-conn-respond! c i 200 h #:body #"b")
          (http1-conn-take-output! c))
        c))
    (collect-garbage)
    (begin0 (/ (- (current-memory-use) before) 500)
            (check-true (andmap http1-conn-idle? cs))))
  (check-true (< (- (bytes-after 3) (bytes-after 1)) 3500)))

(test-case "a repeated response head: the checks of the arguments stay"
  (define h (make-http-headers '((#"X" . #"one"))))
  (define c (conn))
  (for ([i 3])
    (feed c (rq #"GET" #"/"))
    (http1-conn-respond! c i 200 h #:body #"b"))
  (feed c (rq #"GET" #"/"))
  (check-exn #rx"not the oldest" (λ () (http1-conn-respond! c 2 200 h #:body #"b")))
  (check-exn #rx"length differs" (λ () (http1-conn-respond! c 3 200 h #:body #"b" #:length 2)))
  (check-exn #rx"bytes" (λ () (http1-conn-respond! c 3 200 h #:body "b")))
  (http1-conn-respond! c 3 200 h)
  (check-exn #rx"already started" (λ () (http1-conn-respond! c 3 200 h #:body #"b"))))

;; ---- http1-conn-receive/plain! (README, "H24")

;; as feed, with the short way: a request that came alone gets its end
(define (feed/plain c bs [now 0])
  (let loop ([i 0] [acc '()])
    (define-values (evs used) (http1-conn-receive/plain! c bs i (bytes-length bs) (λ () now)))
    (define all (append acc (if (http-conn-request? evs)
                                (list evs (http-conn-request-end (http-conn-request-id evs) empty-http-headers))
                                evs)))
    (if (or (= used i) (= used (bytes-length bs))) (values all used) (loop used all))))

(test-case "the short way for a plain request: the events and the state of http1-conn-receive! (fixed seed)"
  (define heads
    (list (rq #"GET" #"/1") (rq #"GET" #"/2") (rq #"HEAD" #"/3" '((#"Accept" . #"*/*") (#"connection" . #"keep-alive")))
          (rq #"GET" #"/4" '((#"Connection" . #"close"))) (rq #"GET" #"/5" '((#"Host" . #"h")) #:version 'http/1.0)
          (rq #"GET" #"/5k" '((#"Host" . #"h") (#"Connection" . #"keep-alive")) #:version 'http/1.0)
          (rq #"POST" #"/6" '((#"Content-Length" . #"3")) #"abc")
          (rq #"PUT" #"/7" '((#"Transfer-Encoding" . #"chunked")) #"1\r\na\r\n0\r\n\r\n")
          (rq #"GET" #"/8" '((#"Upgrade" . #"websocket") (#"Connection" . #"upgrade")))
          (rq #"POST" #"/9" '((#"Content-Length" . #"0") (#"Expect" . #"100-continue")))
          (rq #"CONNECT" #"h:80") #"GET /10 HTTP/1.0\r\nBad Name: x\r\n\r\n"
          (bytes-append #"\r\n\r\n" (rq #"GET" #"/11"))
          #"GET /12 HTTP/1.1\r\n\r\n" #"GET /13 HTTP/1.1\r\nHost: h\nX: y\r\n\r\n" #"GET /14 HTTP/3.1\r\nHost: h\r\n\r\n"))
  (random-seed 1226)
  (define short 0)
  (for ([round 3000])
    (define cfg (case (random 4)
                  [(0) (make-http-conn-config #:limits (make-http-limits #:pipeline (add1 (random 2))))]
                  [(1) (make-http-conn-config #:body-limit (λ (head) (if (equal? (http-request-head-target head) #"/2") 'none 2)))]
                  [else default-http-conn-config]))
    (define a (conn cfg))
    (define b (conn cfg))
    (for/fold ([left #""]) ([i 8] #:break (not (eq? (http1-conn-state a) 'open)))
      (define more (apply bytes-append (for/list ([k (random 3)])
                                         (define h (list-ref heads (if (zero? (random 2)) (random 3) (random (length heads)))))
                                         (if (zero? (random 6)) (subbytes h 0 (random (bytes-length h))) h))))
      (define in (bytes-append left more))
      (define t (* 100 i))
      (when (and (http1-conn-idle? b) (positive? (bytes-length in)))
        (define-values (evs used) (http1-conn-receive/plain! (conn cfg) in 0 (bytes-length in) (λ () t)))
        (when (http-conn-request? evs) (set! short (add1 short))))
      (define-values (ea ua) (feed a in t))
      (define-values (eb ub) (feed/plain b in t))
      (define (state c) (list (http1-conn-state c) (http1-conn-reading? c) (http1-conn-idle? c) (http1-conn-current-request c)
                              (http1-conn-pending-requests c) (http1-conn-next-deadline c t)))
      (check-equal? (list (map (λ (e) (if (http-conn-request? e) (list (http-conn-request-framing e) (http-conn-request-head e)) e)) eb)
                          (merge eb) ub (state b))
                    (list (map (λ (e) (if (http-conn-request? e) (list (http-conn-request-framing e) (http-conn-request-head e)) e)) ea)
                          (merge ea) ua (state a))
                    (format "round ~a step ~a: ~s" round i in))
      (define answers (random 4))
      (define (answer c)
        (for ([k answers])
          (define id (http1-conn-current-request c))
          (when id (http1-conn-respond! c id 200 '() #:body #"ok")))
        (list (http1-conn-take-output! c) (state c)))
      (check-equal? (answer b) (answer a))
      (subbytes in ua)))
  (check-true (> short 1000)))

(test-case "the short way for a plain request: empty lines are counted for each request"
  (define c (conn (make-http-conn-config #:limits (make-http-limits #:request-line 30))))
  (define h (make-http-headers '()))
  (for ([i 40])
    (define-values (none n) (feed/plain c #"\r\n"))
    (check-equal? (list none n) '(() 2))
    (define-values (evs used) (http1-conn-receive/plain! c (rq #"GET" #"/") 0 (bytes-length (rq #"GET" #"/")) (λ () 0)))
    (check-true (http-conn-request? evs))
    (http1-conn-respond! c (http1-conn-current-request c) 200 h #:body #"b")))

(test-case "http1-conn-respond!: the status"
  (for ([status (list 100 102 199 1000 200.0 (expt 10 30) #f)])
    (define c (conn))
    (feed c (rq #"GET" #"/"))
    (check-exn #rx"status 101 or in 200-999" (lambda () (http1-conn-respond! c 0 status '() #:body #"x"))))
  (define c (conn))
  (feed c (rq #"GET" #"/"))
  (http1-conn-respond! c 0 999 '() #:body #"x")
  (check-equal? (map status-of (responses (http1-conn-take-output! c) '(#"GET"))) '(999)))

(test-case "http1-conn-output-pending?: also when there is only content by reference"
  (define c (conn))
  (feed c (rq #"GET" #"/"))
  (check-false (http1-conn-output-pending? c))
  (http1-conn-respond! c 0 200 '() #:length 40000)
  (check-true (http1-conn-output-pending? c))
  (http1-conn-take-output! c)
  (check-false (http1-conn-output-pending? c))
  (for ([i 2])
    (http1-conn-send-body! c (make-bytes 20000 65))
    (check-true (http1-conn-output-pending? c))
    (check-equal? (http1-conn-take-output! c) (make-bytes 20000 65)))
  (http1-conn-finish! c)
  (check-false (http1-conn-output-pending? c)))
