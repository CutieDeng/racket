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
