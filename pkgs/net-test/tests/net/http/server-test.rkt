#lang racket/base
;; net/http/transport and net/http/server components over loopback TCP, rkttls and pipes: requests
;; and responses of every body kind, keep-alive and pipelining, request content through the body port,
;; 100-continue, errors from handlers and content, Upgrade, connection limits, timeouts, the idle
;; read between requests and its reaper, the write timeout, graceful stop, statistics.
;; Every test runs three times: with a thread per connection, and with an event loop, and 2 in parallel
;; threads, whose router declines every request, so that each connection goes to a loop when it waits
;; for a request and comes back to a thread with it (README "H19", "H20"). TLS connections and L2 have
;; no loop.
(require rackunit
         racket/tcp
         racket/port
         racket/runtime-path
         openssl/rkttls
         net/http/message/util/headers
         net/http/message/util/message
         net/http/wire/util/error
         net/http/wire/util/limits
         net/http/wire/util/parser
         net/http/wire/util/writer
         net/http/conn/util/config
         net/http/transport/util/interface
         net/http/transport/component/tcp
         net/http/transport/component/poll-set
         net/http/fast/util/fast
         net/http/server/component/loop
         net/http/transport/component/rkttls
         net/http/server/util/config
         net/http/server/util/message
         net/http/server/util/stats
         net/http/server/component/server
         net/http/server/component/clock)

(define-runtime-path certs "certs")
;; prints each test's name to stderr when PLT_HTTP_TEST_TRACE is set, to find one that hangs
(define trace? (getenv "PLT_HTTP_TEST_TRACE"))
;; #f, 1 for the loop in an ordinary thread, or the number of loops in parallel threads
(define loops (make-parameter #f))
(define-syntax-rule (test-case* name body ...)
  (for ([mode '(#f 1 2)])
    (define full-name (case mode [(#f) name] [(1) (string-append name " [loop]")] [else (string-append name " [loops]")]))
    (when trace? (eprintf "start ~a\n" full-name))
    (parameterize ([loops mode]) (test-case full-name body ...))))
(define (cert f) (build-path certs f))

;; ---- helpers

(define clock (make-system-http-clock))

(define (start handler #:config [config default-http-server-config] #:listener [listener (make-tcp-http-listener #:host "127.0.0.1")]
               #:clock [clock clock] #:fast [fast (and (loops) (fast-router))])
  (define srv (make-http-server config #:listener listener #:handler handler #:clock clock
                                #:fast fast
                                #:loop (and (loops) (make-http-loop-maker make-tcp-http-poll-set #:after 0
                                                                          #:loops (and (> (loops) 1) (loops))))))
  (http-server-start! srv)
  srv)

(define (with-server handler proc #:config [config default-http-server-config] #:listener [listener #f])
  (define srv (start handler #:config config #:listener (or listener (make-tcp-http-listener #:host "127.0.0.1"))))
  (dynamic-wind void (lambda () (proc srv (http-server-port srv))) (lambda () (http-server-stop! srv #:grace 1))))

(define (rq method target [headers '()] [body #""] #:version [version 'http/1.1])
  (bytes-append (http1-request-head->bytes method target (if (eq? version 'http/1.1) (cons '(#"Host" . #"h") headers) headers)
                                           #:version version)
                body))

;; Read n responses (to requests with these methods) from in: list of (list status headers body),
;; or fewer when the connection ends first
(define (read-responses in methods #:timeout [timeout 10])
  (define p (make-http1-parser 'response))
  (define buf (make-bytes 65536))
  (let loop ([methods methods] [acc '()] [cur #f] [pending #""])
    (cond
      [(null? methods) (reverse acc)]
      [else
       (unless cur (http1-parser-set-request-method! p (car methods)))
       (define-values (evs next) (http1-parser-feed! p pending))
       (define rest (subbytes pending next))
       (define-values (acc* cur* methods*)
         (for/fold ([acc acc] [cur cur] [methods methods]) ([e (in-list evs)])
           (cond
             [(http-response-head? e) (values acc (list (http-response-head-status e) (http-headers->list (http-response-head-headers e)) #"") methods)]
             [(http-body-data? e) (values acc (list (car cur) (cadr cur) (bytes-append (caddr cur) (http-body-data-bytes e))) methods)]
             [else (if (>= (car cur) 200) (values (cons cur acc) #f (cdr methods)) (values acc #f methods))])))
       (cond
         [(and cur* (http1-parser-switched? p)) (reverse (cons cur* acc*))]
         [(or (pair? evs) (and (> (bytes-length pending) 0) (< next (bytes-length pending)))) (loop methods* acc* cur* rest)]
         [(not (sync/timeout timeout in)) (reverse acc*)]
         [else
          (define n (read-bytes-avail!* buf in))
          (cond
            [(eof-object? n)
             (define tail (with-handlers ([exn:fail? (lambda (e) '())]) (http1-parser-eof! p)))
             (reverse (if (and cur* (pair? tail)) (cons cur* acc*) acc*))]
            [else (loop methods* acc* cur* (bytes-append rest (subbytes buf 0 n)))])])])))

(define (status-of r) (car r))
(define (field r name) (for/first ([pr (in-list (cadr r))] #:when (equal? (car pr) name)) (cdr pr)))
(define (body-of r) (caddr r))

(define (connect port)
  (define-values (in out) (tcp-connect "127.0.0.1" port))
  (values in out))

(define (send! out bs) (write-bytes bs out) (flush-output out))

;; Reads that give up after 5 s, so that a server that stops answering fails the test instead of
;; hanging it
(define read-deadline-secs 5)

;; up to n bytes: fewer when input ends or the time runs out
(define (read-n n in)
  (define deadline (+ (current-inexact-milliseconds) (* 1000 read-deadline-secs)))
  (let loop ([acc #""])
    (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
    (cond
      [(or (= (bytes-length acc) n) (<= left 0) (not (sync/timeout left in))) acc]
      [else
       (define bs (read-available in (- n (bytes-length acc))))
       (if (eof-object? bs) acc (loop (bytes-append acc bs)))])))

(define (read-available in k)
  (define buf (make-bytes k))
  (define r (read-bytes-avail!* buf in))
  (cond
    [(eof-object? r) r]
    [else (subbytes buf 0 r)]))

;; the next byte, eof, 'timeout, or reset (default 'reset) when the connection was reset
(define (next-byte in #:reset [reset 'reset])
  (cond
    [(sync/timeout read-deadline-secs in)
     (with-handlers ([exn:fail:network? (lambda (e) reset)]) (read-byte in))]
    [else 'timeout]))

;; a response head, read a byte at a time so that nothing after it is taken
(define (read-head in)
  (let loop ([acc #""])
    (cond
      [(regexp-match? #rx#"\r\n\r\n$" acc) acc]
      [else
       (define b (read-n 1 in))
       (if (equal? b #"") acc (loop (bytes-append acc b)))])))

;; one request over a new connection
(define (fetch port bs [method #"GET"])
  (define-values (in out) (connect port))
  (send! out bs)
  (begin0 (car (read-responses in (list method)))
          (close-output-port out)
          (close-input-port in)))

(define (wait-until thunk [secs 5])
  (define deadline (+ (current-inexact-milliseconds) (* 1000 secs)))
  (let loop ()
    (cond
      [(thunk) #t]
      [(> (current-inexact-milliseconds) deadline) #f]
      [else (sync/timeout 0.01 never-evt) (loop)])))

(define echo
  (lambda (req)
    (define body (port->bytes (http-request-body req)))
    (http-response 200 `((#"X-Method" . ,(http-request-method req)) (#"X-Path" . ,(http-request-path req))) body)))

;; ---- tests

(test-case* "GET and POST over TCP; keep-alive; Date; Server"
  (with-server
   echo
   #:config (make-http-server-config #:server-header #"net-http-test")
   (lambda (srv port)
     (define-values (in out) (connect port))
     (send! out (rq #"GET" #"/a?q=1"))
     (define r1 (car (read-responses in '(#"GET"))))
     (check-equal? (status-of r1) 200)
     (check-equal? (field r1 #"X-Path") #"/a")
     (check-equal? (field r1 #"Server") #"net-http-test")
     (check-true (regexp-match? #rx#"^[A-Z][a-z][a-z], [0-9][0-9] [A-Z][a-z][a-z] [0-9]+ [0-9:]+ GMT$" (field r1 #"Date")))
     (send! out (rq #"POST" #"/p" '((#"Content-Length" . #"5")) #"hello"))
     (define r2 (car (read-responses in '(#"POST"))))
     (check-equal? (body-of r2) #"hello")
     (close-output-port out)
     (close-input-port in)
     (check-true (wait-until (lambda () (= 0 (http-stats-active (http-server-stats srv))))))
     (define s (http-server-stats srv))
     (check-equal? (http-stats-requests s) 2)
     (check-equal? (http-stats-responses s) 2))))

;; the size of the requests divides that of the read buffer, so a buffer that were not used from its start again
;; would be full at the end of a request
(test-case* "one request after the other, more than the read buffer holds"
  (with-server (lambda (r) (http-response 200 '() #"ok"))
    (lambda (srv port)
      (define-values (in out) (connect port))
      (define request (rq #"GET" #"/12345"))
      (check-equal? (bytes-length request) 32)
      (define answered
        (let loop ([i 0])
          (cond
            [(= i 100) i]
            [else (send! out request) (if (equal? (read-responses in '(#"GET") #:timeout 5) '()) i (loop (add1 i)))])))
      (check-equal? answered 100)
      (close-output-port out)
      (close-input-port in))
    #:config (make-http-server-config #:read-buffer 1024)))

(test-case* "pipelined requests, chunked upload, every body kind of response"
  (with-server
   (lambda (req)
     (case (http-request-path req)
       [(#"/bytes") (http-response 200 '() #"b")]
       [(#"/string") (http-response 200 '() "s→")]
       [(#"/port") (http-response 200 '() (open-input-bytes (make-bytes 100000 120)))]
       [(#"/port-length") (http-response 200 '() (open-input-bytes #"0123456789") #:length 10)]
       [(#"/proc") (http-response 200 '() (lambda (send) (send #"ab") (send #"xcdx" 1 3)))]
       [(#"/none") (http-response 204 '() #f)]
       [else (echo req)]))
   (lambda (srv port)
     (define-values (in out) (connect port))
     (send! out (bytes-append (rq #"GET" #"/bytes") (rq #"GET" #"/string") (rq #"GET" #"/port") (rq #"GET" #"/port-length")
                              (rq #"GET" #"/proc") (rq #"GET" #"/none")
                              (rq #"PUT" #"/echo" '((#"Transfer-Encoding" . #"chunked")) #"3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n")))
     (define rs (read-responses in '(#"GET" #"GET" #"GET" #"GET" #"GET" #"GET" #"PUT")))
     (check-equal? (map status-of rs) '(200 200 200 200 200 204 200))
     (check-equal? (map body-of rs) (list #"b" (string->bytes/utf-8 "s→") (make-bytes 100000 120) #"0123456789" #"abcd" #"" #"abcde"))
     (check-equal? (field (list-ref rs 2) #"Transfer-Encoding") #"chunked")
     (check-equal? (field (list-ref rs 3) #"Content-Length") #"10")
     (close-output-port out)
     (close-input-port in))))

(test-case* "100-continue: sent at the first read of the content; not sent when the handler does not read"
  (with-server
   (lambda (req)
     (if (equal? (http-request-path req) #"/read")
         (echo req)
         (http-response 413 '() #"no")))
   (lambda (srv port)
     (define-values (in out) (connect port))
     (send! out (rq #"PUT" #"/read" '((#"Expect" . #"100-continue") (#"Content-Length" . #"4"))))
     (check-equal? (read-n 25 in) #"HTTP/1.1 100 Continue\r\n\r\n")
     (send! out #"data")
     (check-equal? (body-of (car (read-responses in '(#"PUT")))) #"data")
     (send! out (rq #"PUT" #"/refuse" '((#"Expect" . #"100-continue") (#"Content-Length" . #"4"))))
     (define r (car (read-responses in '(#"PUT"))))
     (check-equal? (status-of r) 413)
     (check-equal? (field r #"Connection") #"close")
     (check-true (eof-object? (next-byte in)))
     (close-output-port out))))

(test-case* "errors: handler raises -> 500; content past its bound -> 413; bad head -> 400; bad result -> 500"
  (define logged '())
  (with-server
   (lambda (req)
     (case (http-request-path req)
       [(#"/raise") (error 'handler "boom")]
       [(#"/odd") 'not-a-response]
       [else (echo req)]))
   #:config (make-http-server-config #:limits (make-http-limits #:body 8)
                                     #:log (lambda (level msg e) (set! logged (cons level logged))))
   (lambda (srv port)
     (check-equal? (status-of (fetch port (rq #"GET" #"/raise"))) 500)
     (check-equal? (status-of (fetch port (rq #"GET" #"/odd"))) 500)
     (check-equal? (status-of (fetch port (rq #"POST" #"/c" '((#"Transfer-Encoding" . #"chunked")) #"5\r\n01234\r\n5\r\n56789\r\n0\r\n\r\n") #"POST")) 413)
     (check-equal? (status-of (fetch port (rq #"POST" #"/c" '((#"Content-Length" . #"9")) #"012345678") #"POST")) 413)
     (check-equal? (status-of (fetch port #"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")) 400)
     (check-true (wait-until (lambda () (= 0 (http-stats-active (http-server-stats srv))))))
     (define errs (http-stats-errors (http-server-stats srv)))
     (check-equal? (hash-ref errs 'handler) 3)
     (check-equal? (hash-ref errs 'body-too-large) 2)
     (check-equal? (hash-ref errs 'bad-host) 1)
     (check-not-false (memq 'error logged)))))

(define (escape) (abort-current-continuation (default-continuation-prompt-tag) void))

;; whatever goes wrong before a byte of the response is sent, the peer gets an answer and the connection
;; goes on
(test-case* "errors: 500 for every response that cannot be sent, as long as none of it was"
  (define logged 0)
  (define (http-exn status) (exn:fail:http "m" (current-continuation-marks) status 'kind))
  (define failures
    (hash #"/reason" (lambda () (http-response 200 '() #"x" #:reason "a\r\nb"))
          #"/status-99" (lambda () (raise (http-exn 99)))
          #"/status-101" (lambda () (raise (http-exn 101)))
          #"/status-150" (lambda () (raise (http-exn 150)))
          #"/status-200" (lambda () (raise (http-exn 200)))
          #"/status-700" (lambda () (raise (http-exn 700)))
          #"/status-none" (lambda () (raise (http-exn #f)))
          #"/unprintable" (lambda () (unprintable))
          #"/raise-unprintable" (lambda () (raise (unprintable)))
          #"/content" (lambda () (http-response 200 '() (lambda (send) (error "no content"))))
          #"/content-value" (lambda () (http-response 200 '() (lambda (send) (raise 'odd))))
          #"/content-not-bytes" (lambda () (http-response 200 '() (lambda (send) (send "text"))))
          #"/content-too-short" (lambda () (http-response 200 '() void #:length 5))
          #"/content-too-long" (lambda () (http-response 200 '() (lambda (send) (send #"123456")) #:length 5))
          ;; a range outside of the bytes, as content that is copied and content that is sent by reference
          #"/content-range" (lambda () (http-response 200 '() (lambda (send) (send (make-bytes 100) 2 200)) #:length 198))
          #"/content-range-large" (lambda () (http-response 200 '() (lambda (send) (send (make-bytes 20000) 2 30000)) #:length 29998))
          #"/content-range-chunked" (lambda () (http-response 200 '() (lambda (send) (send (make-bytes 20000) 2 300000))))
          #"/content-range-down" (lambda () (http-response 200 '() (lambda (send) (send (make-bytes 20000) 19000 1)) #:length 5))
          #"/content-range-odd" (lambda () (http-response 200 '() (lambda (send) (send (make-bytes 20000) 0.0 20000)) #:length 20000))
          #"/port" (lambda () (http-response 200 '() (failing-port)))
          ;; code that does not return either, but raises nothing
          #"/escape" escape
          #"/escape-error" (lambda () ((error-escape-handler)))
          #"/escape-own-prompt" (lambda () (call-with-continuation-prompt escape) (escape))
          #"/content-escape" (lambda () (http-response 200 '() (lambda (send) (escape))))
          #"/port-escape" (lambda () (http-response 200 '() (make-input-port 'escaping (lambda (bs) (escape)) #f void)))
          #"/two-values" (lambda () (values 1 2))
          #"/upgrade-200" (lambda () (http-upgrade (lambda (t leftover) (write-bytes #"not http" (http-transport-out t))) #:status 200))))
  (with-server
   (lambda (req) ((hash-ref failures (http-request-path req) (lambda () (lambda () (http-response 200 '() #"fine"))))))
   ;; a log procedure that fails must not matter either
   #:config (make-http-server-config #:log (lambda (level msg e) (set! logged (add1 logged)) (if (odd? logged) (error "log full") (escape))))
   (lambda (srv port)
     (define-values (in out) (connect port))
     (for ([path (in-hash-keys failures)])
       (send! out (rq #"GET" path))
       (define rs (read-responses in '(#"GET") #:timeout 3))
       (check-equal? (map (lambda (r) (list (status-of r) (body-of r) (field r #"Connection"))) rs) '((500 #"" #f)) (format "~a" path)))
     ;; behind each other, with good ones between them
     (send! out (apply bytes-append (for/list ([p '(#"/a" #"/content" #"/b" #"/port" #"/c")]) (rq #"GET" p))))
     (check-equal? (map status-of (read-responses in '(#"GET" #"GET" #"GET" #"GET" #"GET") #:timeout 3)) '(200 500 200 500 200))
     (define n (+ (hash-count failures) 2))
     (check-equal? (hash-ref (http-stats-errors (http-server-stats srv)) 'handler) n)
     (check-equal? logged n)
     (check-equal? (http-stats-requests (http-server-stats srv)) (+ n 3))
     (check-equal? (http-stats-responses (http-server-stats srv)) (+ n 3))
     (close-output-port out)
     (close-input-port in))))
(struct unprintable () #:property prop:custom-write (lambda (v port mode) (error "cannot print")))
(define (failing-port) (make-input-port 'failing (lambda (bs) (error "disk error")) #f void))

(test-case* "content in large pieces from a procedure arrives as a whole"
  (with-server
   (lambda (req) (http-response 200 '() (lambda (send) (for ([i 2]) (send (make-bytes 20000 (+ 65 i))))) #:length 40000))
   (lambda (srv port)
     (check-equal? (body-of (fetch port (rq #"GET" #"/"))) (bytes-append (make-bytes 20000 65) (make-bytes 20000 66))))))

(test-case* "errors: what a handler raised does not stay in memory while its connection does"
  (define raised '())
  (define current (make-parameter #f))
  (define (big!) (define v (make-bytes 100000)) (set! raised (cons (make-weak-box v) raised)) v)
  (with-server
   (lambda (req)
     (case (http-request-path req)
       [(#"/value") (raise (big!))]
       [(#"/parameter") (parameterize ([current (big!)]) (car (error "no")))]
       [else (http-response 200 '() #"fine")]))
   #:config (make-http-server-config #:log void)
   (lambda (srv port)
     (define conns
       (for/list ([paths '((#"/value") (#"/parameter") (#"/value" #"/") (#"/parameter" #"/"))])
         (define-values (in out) (connect port))
         (for ([p paths])
           (send! out (rq #"GET" p))
           (check-equal? (map status-of (read-responses in '(#"GET") #:timeout 3)) (if (equal? p #"/") '(200) '(500))))
         (cons in out)))
     (check-equal? (length raised) 4)
     ;; the threads reach their next read at some time after the response
     (define (alive) (collect-garbage) (for/sum ([b raised]) (if (weak-box-value b) 1 0)))
     (check-equal? (for/fold ([n (alive)]) ([i 20] #:break (= n 0)) (sleep 0.05) (alive)) 0)
     (for ([c conns]) (close-output-port (cdr c)) (close-input-port (car c))))))

(test-case "errors: a failure after an idle read is not taken for the end of the input"
  (define logged '())
  (define fail-in #f)
  (define (now)
    (when (and fail-in (eq? (current-thread) fail-in)) (set! fail-in #f) (error "no time"))
    ((http-clock-now clock)))
  (define srv
    (start (lambda (req)
             (when (equal? (http-request-path req) #"/2") (set! fail-in (current-thread)))
             (http-response 200 '() #"ok"))
           #:config (make-http-server-config #:log (lambda (level message e) (set! logged (cons message logged))))
           #:clock (http-clock now (http-clock-date clock))))
  (define-values (in out) (connect (http-server-port srv)))
  (send! out (rq #"GET" #"/1"))
  (check-equal? (map status-of (read-responses in '(#"GET") #:timeout 3)) '(200))
  (sleep 0.1) ; the thread is in the idle read
  (send! out (rq #"GET" #"/2"))
  (check-not-false (sync/timeout 5 (thread (lambda () (with-handlers ([exn:fail? void]) (port->bytes in)))))) ; it ends
  (check-equal? logged '("connection failed"))
  (check-equal? (hash-ref (http-stats-errors (http-server-stats srv)) 'connection 0) 1)
  (http-server-stop! srv #:grace 1))

;; All requests of a connection run under one exception handler, each handler in a prompt of its own.
(test-case* "handlers: escapes, breaks and continuations of one request do not reach the next one"
  (define again #f)
  (define logged '())
  (define (ok bs) (http-response 200 '() bs))
  (define handlers
    (hash #"/own-prompt" (lambda () (call-with-continuation-prompt escape) (ok #"own"))
          ;; a break that the handler takes is over: the escape is not the break's
          #"/break" (lambda ()
                      (with-handlers ([exn:break? void]) (break-thread (current-thread)) (sync never-evt))
                      (ok #"break"))
          #"/break-escape" (lambda ()
                             (with-handlers ([exn:break? void]) (break-thread (current-thread)) (sync never-evt))
                             (escape))
          ;; a break that goes through the server's exception handler, and is taken after it
          #"/break-seen" (lambda ()
                           (call-with-continuation-prompt
                            (lambda () (let/ec k (raise (exn:break "b" (current-continuation-marks) k))))
                            (default-continuation-prompt-tag)
                            void)
                           (ok #"seen"))
          #"/keep" (lambda () (ok (call-with-current-continuation (lambda (k) (set! again k) #"first"))))
          #"/again" (lambda () (again #"again"))
          #"/composable" (lambda () (ok ((call-with-composable-continuation (lambda (k) (lambda () #"composable"))))))
          #"/chained" (lambda ()
                        (call-with-exception-handler
                         (lambda (x) (exn:fail "another" (current-continuation-marks)))
                         (lambda () (error "one"))))))
  (define paths '(#"/own-prompt" #"/escape" #"/break" #"/escape" #"/break-escape" #"/break-seen" #"/escape" #"/keep" #"/again"
                  #"/again" #"/composable" #"/chained" #"/own-prompt"))
  (define expected '((200 #"own") (500 #"") (200 #"break") (500 #"") (500 #"") (200 #"seen") (500 #"") (200 #"first") (200 #"again")
                     (200 #"again") (200 #"composable") (500 #"") (200 #"own")))
  (parameterize ([current-error-port (open-output-nowhere)]) ; for the server's threads: "/break-seen" is reported there
    (with-server
     (lambda (req) ((hash-ref handlers (http-request-path req) (lambda () escape))))
     #:config (make-http-server-config #:log (lambda (level message e) (set! logged (cons message logged))))
     (lambda (srv port)
       (define-values (in out) (connect port))
       (define (seen rs) (for/list ([r rs]) (list (status-of r) (body-of r))))
       (for ([p paths] [x expected])
         (send! out (rq #"GET" p))
         (check-equal? (seen (read-responses in '(#"GET") #:timeout 3)) (list x) (format "~a" p)))
       (send! out (apply bytes-append (for/list ([p paths]) (rq #"GET" p))))
       (check-equal? (seen (read-responses in (map (lambda (p) #"GET") paths) #:timeout 3)) expected)
       (check-equal? (reverse logged)
                     (for*/list ([i 2] [what '("escaped to the default continuation prompt" "escaped to the default continuation prompt"
                                               "escaped to the default continuation prompt" "escaped to the default continuation prompt"
                                               "another")])
                       (string-append "handler failed: " what)))
       (close-output-port out)
       (close-input-port in)))))

(test-case* "errors: content that fails after some of it was sent ends the connection; body-limit that raises: 500"
  (define (fail-as path) (if (regexp-match? #rx#"escape" path) (escape) (error "no more")))
  (with-server
   (lambda (req) (http-response 200 '() (lambda (send) (send #"part") (fail-as (http-request-path req)))))
   #:config (make-http-server-config #:log void #:body-limit (lambda (head)
                                                               (define target (http-request-head-target head))
                                                               (if (regexp-match? #rx#"^/limit" target) (fail-as target) 10)))
   (lambda (srv port)
     (for ([path '(#"/x" #"/escape")])
       (define-values (in out) (connect port))
       (send! out (rq #"GET" path))
       (check-true (regexp-match? #rx#"^HTTP/1.1 200 OK\r\n.*\r\n\r\n4\r\npart\r\n$" (read-n 100000 in)))
       (check-true (eof-object? (next-byte in)))
       (close-output-port out))
     (for ([path '(#"/limit" #"/limit-escape")])
       (define r (fetch port (rq #"GET" path)))
       (check-equal? (list (status-of r) (field r #"Connection")) '(500 #"close")))
     (define errs (http-stats-errors (http-server-stats srv)))
     (check-equal? (hash-ref errs 'response-body) 2)
     (check-equal? (hash-ref errs 'body-limit) 2))))

;; the clock is the application's too; every way to answer a request asks it for the date
(define-response-head fast-ok 200 ())
(test-case* "errors: a clock whose date fails: the responses have no Date"
  (for ([bad (list (lambda () (error "no date")) (lambda () (raise 'odd)) (lambda () "today") (lambda () #"a\r\nb") escape)]
        [reason '(#rx"no date" #rx"odd" #rx"field value" #rx"field value" #rx"escaped")])
    (define fails? #f)
    (define logged '())
    (define srv
      (start (lambda (req) (case (http-request-path req)
                             [(#"/raises") (error "no")]
                             [(#"/upgrade") (http-upgrade #:headers '((#"Upgrade" . #"x")) void)]
                             [else (http-response 200 '() #"slow")]))
             #:config (make-http-server-config #:log (lambda (level message e)
                                                       (set! logged (cons (string-append message " " (if e (exn-message e) "")) logged))))
             #:fast (fast-router [GET "/fast" (lambda (v out) (fast-respond! out v fast-ok #"fast"))])
             #:clock (http-clock (http-clock-now clock) (lambda () (if fails? (bad) ((http-clock-date clock)))))))
    (define-values (in out) (connect (http-server-port srv)))
    (define-values (in2 out2) (connect (http-server-port srv)))
    ;; -> status, whether there is a Date
    (define (ask in out path [headers '()])
      (send! out (rq #"GET" path headers))
      (for/list ([r (read-responses in '(#"GET") #:timeout 5)]) (cons (status-of r) (and (field r #"Date") #t))))
    (for ([i 2]) (check-equal? (ask in out #"/fast") '((200 . #t))))
    (check-equal? (ask in2 out2 #"/fast") '((200 . #t)))
    (set! fails? #t)
    (for ([path '(#"/fast" #"/fast" #"/slow" #"/raises" #"/fast")] [status '(200 200 200 500 200)])
      (check-equal? (ask in out path) (list (cons status #f)) (format "~a" path)))
    (check-true (and (ormap (lambda (m) (and (regexp-match? #rx"date failed" m) (regexp-match? reason m))) logged) #t))
    (check-true (> (hash-ref (http-stats-errors (http-server-stats srv)) 'clock 0) 0))
    ;; the other connection is not affected, and the Date comes back
    (set! fails? #f)
    (check-equal? (ask in2 out2 #"/slow") '((200 . #t)))
    (check-equal? (ask in2 out2 #"/fast") '((200 . #t)))
    (set! fails? #t)
    (check-equal? (ask in out #"/upgrade" '((#"Upgrade" . #"x") (#"Connection" . #"Upgrade"))) '((101 . #f)))
    (http-server-stop! srv #:grace 0)))

(test-case* "Upgrade: 101, then the upgraded procedure gets the transport and the bytes that came along"
  (with-server
   #:config (make-http-server-config #:log void)
   (lambda (req)
     (http-upgrade #:headers '((#"Upgrade" . #"echo") (#"Connection" . #"Upgrade"))
                   (lambda (t leftover)
                     (define out (http-transport-out t))
                     (write-bytes leftover out)
                     (write-bytes (read-bytes 3 (http-transport-in t)) out)
                     (flush-output out))))
   (lambda (srv port)
     (define-values (in out) (connect port))
     (send! out (bytes-append (rq #"GET" #"/up" '((#"Upgrade" . #"echo") (#"Connection" . #"Upgrade"))) #"early"))
     ;; read the 101 head byte by byte, so that nothing after it is taken from the port
     (define head (read-head in))
     (check-true (regexp-match? #rx#"^HTTP/1.1 101 Switching Protocols\r\n" head))
     (check-true (regexp-match? #rx#"\r\nUpgrade: echo\r\n" head))
     (check-equal? (read-n 5 in) #"early")
     (send! out #"xyz")
     (check-equal? (read-n 3 in) #"xyz")
     (check-true (eof-object? (next-byte in)))
     ;; without Upgrade in the request the server answers 500
     (check-equal? (status-of (fetch port (rq #"GET" #"/plain"))) 500))))

(test-case* "limits: connections per address are closed at accept"
  (with-server
   (lambda (req) (http-response 200 '() #"x"))
   #:config (make-http-server-config #:limits (make-http-limits #:connections-per-address 2))
   (lambda (srv port)
     (define-values (i1 o1) (connect port))
     (define-values (i2 o2) (connect port))
     (check-true (wait-until (lambda () (= 2 (http-stats-active (http-server-stats srv))))))
     (define-values (i3 o3) (connect port))
     (check-true (eof-object? (next-byte i3 #:reset eof)))
     (check-equal? (http-stats-rejected (http-server-stats srv)) 1)
     (send! o1 (rq #"GET" #"/"))
     (check-equal? (status-of (car (read-responses i1 '(#"GET")))) 200)
     (for ([p (list o1 o2 o3)]) (with-handlers ([exn:fail? void]) (close-output-port p))))))

(test-case* "limits: at the total limit the server stops accepting until a connection ends"
  (with-server
   (lambda (req) (http-response 200 '() #"x"))
   #:config (make-http-server-config #:limits (make-http-limits #:connections 1))
   (lambda (srv port)
     (define-values (i1 o1) (connect port))
     (check-true (wait-until (lambda () (= 1 (http-stats-active (http-server-stats srv))))))
     (define-values (i2 o2) (connect port))   ; completes in the kernel backlog
     (send! o2 (rq #"GET" #"/2"))
     (check-false (sync/timeout 0.3 i2))
     (close-output-port o1)
     (close-input-port i1)
     (check-equal? (status-of (car (read-responses i2 '(#"GET")))) 200)
     (close-output-port o2))))

(test-case* "timeouts: header (408), keep-alive (closed), a silent new connection (closed), content (408)"
  (with-server
   echo
   #:config (make-http-server-config #:timeouts (make-http-timeouts #:header 0.3 #:keep-alive 0.3 #:body-idle 0.3))
   (lambda (srv port)
     (define-values (i1 o1) (connect port))
     (send! o1 #"GET / HTTP/1.1\r\nHo")
     (check-equal? (status-of (car (read-responses i1 '(#"GET")))) 408)
     (define-values (i2 o2) (connect port))
     (send! o2 (rq #"GET" #"/"))
     (check-equal? (status-of (car (read-responses i2 '(#"GET")))) 200)
     (check-true (eof-object? (next-byte i2)))
     (define-values (i3 o3) (connect port))
     (check-true (eof-object? (next-byte i3)))
     (define-values (i4 o4) (connect port))
     ;; the handler reads the content, which stalls: its read fails with 408, which is the answer
     (send! o4 (rq #"POST" #"/" '((#"Content-Length" . #"10")) #"abc"))
     (define r4 (car (read-responses i4 '(#"POST"))))
     (check-equal? (status-of r4) 408)
     (check-equal? (field r4 #"Connection") #"close")
     (check-true (wait-until (lambda () (= 0 (http-stats-active (http-server-stats srv))))))
     (define errs (http-stats-errors (http-server-stats srv)))
     (check-equal? (hash-ref errs 'header-timeout) 1)
     (check-equal? (hash-ref errs 'idle-timeout) 2)
     (check-equal? (hash-ref errs 'body-timeout) 1))))

;; a handler may work longer than body-idle between two reads, or before the first, while the content
;; waits in the socket
(test-case* "timeouts: the content's timeout runs only while the handler waits for content"
  (with-server
   (lambda (req)
     (define in (http-request-body req))
     (define (work) (sync/timeout 0.7 never-evt))
     (case (http-request-path req)
       [(#"/before") (work) (http-response 200 '() (number->string (bytes-length (port->bytes in))))]
       [(#"/between") (define a (read-bytes 10 in)) (work) (http-response 200 '() (number->string (+ 10 (bytes-length (port->bytes in)))))]
       ;; polls, then works: the poll was the begin of a wait, but the content came meanwhile
       [(#"/polls") (define early (sync/timeout 0 in)) (work) (http-response 200 '() (number->string (bytes-length (port->bytes in))))]
       ;; waits again after that, for content that does not come
       [else (read-bytes 3 in) (work) (http-response 200 '() (port->bytes in))]))
   #:config (make-http-server-config #:log void #:timeouts (make-http-timeouts #:body-idle 0.4))
   (lambda (srv port)
     (define (post path headers body) (fetch port (rq #"POST" path headers body) #"POST"))
     (for ([path '(#"/before" #"/between" #"/polls")])
       (define r (post path '((#"Content-Length" . #"60000")) (make-bytes 60000 65)))
       (check-equal? (list (status-of r) (body-of r)) '(200 #"60000") (format "~a" path)))
     ;; the peer sends the content once it is asked for, 0.2 s later
     (define-values (in out) (connect port))
     (send! out (rq #"POST" #"/before" '((#"Content-Length" . #"5") (#"Expect" . #"100-continue"))))
     (check-equal? (read-n 25 in) #"HTTP/1.1 100 Continue\r\n\r\n")
     (sync/timeout 0.2 never-evt)
     (send! out #"12345")
     (check-equal? (map body-of (read-responses in '(#"POST"))) '(#"5"))
     (close-output-port out)
     (define t0 (current-inexact-milliseconds))
     (define stalled (post #"/stalls" '((#"Content-Length" . #"10")) #"abc"))
     (check-equal? (status-of stalled) 408)
     (check-true (< 1000 (- (current-inexact-milliseconds) t0) 3000)))))

(test-case* "timeouts: the time after a wait that the handler gave up does not count, the wait does"
  (define (work secs) (sync/timeout secs never-evt))
  (define polls 0)
  (with-server
   (lambda (req)
     (define in (http-request-body req))
     (case (http-request-path req)
       [(#"/sync") (sync/timeout 0.1 in)]
       [(#"/sync-0") (sync/timeout 0 in)]
       [(#"/choice") (sync in (alarm-evt (+ 100 (current-inexact-milliseconds))))]
       [(#"/avail") (read-bytes-avail!* (make-bytes 10) in)]
       [(#"/ready") (byte-ready? in)]
       [(#"/peek") (peek-bytes-avail!* (make-bytes 10) 0 #f in)]
       ;; gives up and asks again until the content comes or its read fails
       [(#"/loop") (set! polls 0) (let loop () (unless (sync/timeout 0.1 in) (set! polls (add1 polls)) (loop)))]
       [else (void)])
     (unless (equal? (http-request-path req) #"/loop") (work 1.0))
     (http-response 200 '() (port->bytes in)))
   #:config (make-http-server-config #:log void #:timeouts (make-http-timeouts #:body-idle 0.8))
   (lambda (srv port)
     (define results
       (for/list ([path '(#"/none" #"/sync" #"/sync-0" #"/choice" #"/avail" #"/ready" #"/peek")])
         (define result #f)
         (cons (thread (lambda ()
                         (define-values (in out) (connect port))
                         (send! out (rq #"POST" path '((#"Content-Length" . #"3"))))
                         ;; while the handler waits again
                         (work 1.3)
                         (send! out #"abc")
                         (set! result (map body-of (read-responses in '(#"POST"))))
                         (close-output-port out)))
               (lambda () (list path result)))))
     (for ([r results]) (thread-wait (car r)) (check-equal? (cadr ((cdr r))) '(#"abc") (format "~a" (car ((cdr r))))))
     (define t0 (current-inexact-milliseconds))
     (define r (fetch port (rq #"POST" #"/loop" '((#"Content-Length" . #"3"))) #"POST"))
     (check-equal? (status-of r) 408)
     (check-true (<= 780 (- (current-inexact-milliseconds) t0) 3000))
     (check-true (<= 2 polls 8) (format "~a polls" polls)))))

;; a second thread of the handler that looks at the content, or waits for it and is stopped, does not
;; change the time that the first one has
(test-case* "timeouts: the content's timeout runs while any thread of the handler waits for content"
  (define (work secs) (sync/timeout secs never-evt))
  (with-server
   (lambda (req)
     (define in (http-request-body req))
     (define (every secs look)
       (thread (lambda () (with-handlers ([exn:fail? void]) (let loop () (look) (work secs) (loop))))))
     (define (read-in-thread) (thread (lambda () (with-handlers ([exn:fail? void]) (read-byte in)))))
     (case (http-request-path req)
       [(#"/ready") (every 0.02 (lambda () (byte-ready? in)))]
       [(#"/ready-slow") (every 0.2 (lambda () (byte-ready? in)))]
       [(#"/sync-0") (every 0.02 (lambda () (sync/timeout 0 in)))]
       [(#"/sync") (every 0.2 (lambda () (sync/timeout 0.01 in)))]
       [(#"/avail") (every 0.02 (lambda () (read-bytes-avail!* (make-bytes 1) in)))]
       [(#"/reader") (read-in-thread)]
       [(#"/killed") (define t (read-in-thread)) (work 0.1) (kill-thread t) (work 1.5)]
       [(#"/broken")
        (define me (current-thread))
        (thread (lambda () (work 0.1) (break-thread me)))
        (with-handlers ([exn:break? void]) (read-byte in))
        (work 1.5)]
       [else (void)])
     (http-response 200 '() (port->bytes in)))
   #:config (make-http-server-config #:log void #:timeouts (make-http-timeouts #:body-idle 1))
   (lambda (srv port)
     ;; content: sent after 1.8 s, or #f. -> (list status ms)
     (define (post path content)
       (define-values (in out) (connect port))
       (define t0 (current-inexact-milliseconds))
       (send! out (rq #"POST" path '((#"Content-Length" . #"3"))))
       (when content (work 1.8) (send! out content))
       (define rs (read-responses in '(#"POST") #:timeout 5))
       (close-output-port out)
       (list (if (pair? rs) (status-of (car rs)) 'no-answer) (- (current-inexact-milliseconds) t0)))
     (define results
       (for/list ([p (in-list '((#"/none" #f) (#"/ready" #f) (#"/ready-slow" #f) (#"/sync-0" #f) (#"/sync" #f)
                                (#"/avail" #f) (#"/reader" #f) (#"/killed" #"abc") (#"/broken" #"abc")))])
         (define result (make-channel))
         (thread (lambda () (channel-put result (post (car p) (cadr p)))))
         (cons p result)))
     (for ([r (in-list results)])
       (define v (channel-get (cdr r)))
       (check-equal? (car v) (if (cadar r) 200 408) (format "~a: ~a" (caar r) v))
       (unless (cadar r) (check-true (<= 990 (cadr v) 2500) (format "~a: ~a" (caar r) v)))))))

(test-case* "timeouts: content that is read while the response is made, when its peer waits for 100 Continue"
  (with-server
   (lambda (req) (http-response 200 '() (lambda (send) (send (port->bytes (http-request-body req))))))
   #:config (make-http-server-config #:log void #:timeouts (make-http-timeouts #:body-idle 0.3))
   (lambda (srv port)
     (define r (fetch port (rq #"POST" #"/" '((#"Content-Length" . #"3") (#"Expect" . #"100-continue"))) #"POST"))
     (check-equal? (status-of r) 408))))

(test-case* "timeouts: a head received in part while the handler works is timed from the answer"
  (with-server
   (lambda (req) (sync/timeout 0.8 never-evt) (http-response 200 '() (http-request-path req)))
   #:config (make-http-server-config #:timeouts (make-http-timeouts #:header 0.5))
   (lambda (srv port)
     (define-values (in out) (connect port))
     (define second (rq #"GET" #"/2"))
     (send! out (bytes-append (rq #"GET" #"/1") (subbytes second 0 12)))
     (check-equal? (map body-of (read-responses in '(#"GET"))) '(#"/1"))
     (sync/timeout 0.2 never-evt)
     (send! out (subbytes second 12))
     (check-equal? (map (lambda (r) (cons (status-of r) (body-of r))) (read-responses in '(#"GET"))) '((200 . #"/2")))
     (close-output-port out)
     (close-input-port in))))

;; plaintext connections between requests wait in a blocking read; the reaper closes them
(test-case* "idle read: the keep-alive timeout is neither early nor much late, for connections idle at different times"
  ;; the reaper sleeps until the earliest deadline: four connections that go idle 250 ms apart each
  ;; close within the timeout plus the slack (100 ms) and scheduling, whatever the reaper's phase
  (with-server
   echo
   #:config (make-http-server-config #:timeouts (make-http-timeouts #:header 5 #:keep-alive 1))
   (lambda (srv port)
     (define results (make-vector 4 #f))
     (define threads
       (for/list ([k 4])
         (thread
          (lambda ()
            (sync/timeout (* k 0.25) never-evt)
            (define-values (in out) (connect port))
            (for ([i 3])
              (send! out (rq #"GET" #"/"))
              (check-equal? (status-of (car (read-responses in '(#"GET")))) 200))
            (define t0 (current-inexact-milliseconds))
            (define early? (sync/timeout 0.8 in))
            (define end (next-byte in))
            (vector-set! results k (list early? end (- (current-inexact-milliseconds) t0)))
            (close-output-port out)))))
     (for-each thread-wait threads)
     (for ([r (in-vector results)] [k (in-naturals)])
       (check-false (car r) (format "connection ~a: input before the timeout" k))
       (check-true (eof-object? (cadr r)) (format "connection ~a: ~s" k (cadr r)))
       (check-true (<= 990 (caddr r) 1400) (format "connection ~a closed after ~a ms" k (caddr r))))
     (check-true (wait-until (lambda () (= 0 (http-stats-active (http-server-stats srv))))))
     (check-equal? (hash-ref (http-stats-errors (http-server-stats srv)) 'idle-timeout) 4))))

(test-case* "idle read: a handler slower than the keep-alive timeout keeps its connection"
  (with-server
   (lambda (req) (sync/timeout 0.6 never-evt) (http-response 200 '() #"slow"))
   #:config (make-http-server-config #:timeouts (make-http-timeouts #:header 0.3 #:keep-alive 0.3))
   (lambda (srv port)
     (define-values (in out) (connect port))
     ;; each request is handled for longer than the idle timeout that ran before it
     (for ([i 3])
       (send! out (rq #"GET" #"/"))
       (define r (car (read-responses in '(#"GET"))))
       (check-equal? (body-of r) #"slow")
       (check-false (field r #"Connection")))
     (close-output-port out)
     (close-input-port in))))

(test-case* "idle read: a stop closes every idle connection at once"
  (define srv (start echo))
  (define port (http-server-port srv))
  (define conns (for/list ([i 50])
                  (define-values (in out) (connect port))
                  (send! out (rq #"GET" #"/"))
                  (check-equal? (status-of (car (read-responses in '(#"GET")))) 200)
                  (cons in out)))
  (define t0 (current-inexact-milliseconds))
  (http-server-stop! srv #:grace 5)
  (check-true (< (- (current-inexact-milliseconds) t0) 2000))
  (for ([c (in-list conns)])
    (check-true (eof-object? (next-byte (car c))))
    (close-output-port (cdr c))))

(test-case* "TCP close with unread input: the write side closes first and what the peer still sends is read"
  (with-server
   ;; answers without reading the content; the wait lets the content reach the server's socket first
   (lambda (req) (sync/timeout 0.2 never-evt) (http-response 413 '() #"no"))
   #:config (make-http-server-config #:log void)
   (lambda (srv port)
     (define-values (in out) (connect port))
     (send! out (rq #"POST" #"/" '((#"Content-Length" . #"100000")) (make-bytes 100000 66)))
     (define r (car (read-responses in '(#"POST"))))
     (check-equal? (status-of r) 413)
     (check-equal? (field r #"Connection") #"close")
     ;; the server still reads what comes after the response (on BSD and macOS a socket closed
     ;; outright answers it with RST, and the next write fails), then closes with FIN
     (define (write-more)
       (with-handlers ([exn:fail:network? (lambda (e) 'reset)])
         (send! out (make-bytes 30000 67))
         'ok))
     (check-equal? (write-more) 'ok)
     (sync/timeout 0.2 never-evt)
     (check-equal? (write-more) 'ok)
     (check-true (eof-object? (next-byte in)))
     (close-output-port out))))

(test-case* "write timeout: a peer that reads nothing gets its connection abandoned"
  (with-server
   (lambda (req) (http-response 200 '() (lambda (send) (for ([i 2000]) (send (make-bytes 65536 120))))))
   #:config (make-http-server-config #:timeouts (make-http-timeouts #:write 0.5))
   (lambda (srv port)
     (define-values (in out) (connect port))
     (send! out (rq #"GET" #"/big"))
     (check-true (wait-until (lambda () (= 1 (hash-ref (http-stats-errors (http-server-stats srv)) 'write-timeout 0))) 10))
     (check-true (wait-until (lambda () (= 0 (http-stats-active (http-server-stats srv))))))
     (close-output-port out)
     (close-input-port in))))

(test-case* "graceful stop: an idle connection closes, a request in progress finishes with close"
  (define release (make-semaphore 0))
  (define entered (make-semaphore 0))
  (define srv (start (lambda (req)
                       (when (equal? (http-request-path req) #"/slow")
                         (semaphore-post entered)
                         (semaphore-wait release))
                       (http-response 200 '() #"done"))))
  (define port (http-server-port srv))
  (define-values (idle-in idle-out) (connect port))
  (define-values (in out) (connect port))
  (send! out (rq #"GET" #"/slow"))
  (semaphore-wait entered)
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 5))))
  (check-true (eof-object? (next-byte idle-in)))
  (semaphore-post release)
  (define r (car (read-responses in '(#"GET"))))
  (check-equal? (body-of r) #"done")
  (check-equal? (field r #"Connection") #"close")
  (check-true (eof-object? (next-byte in)))
  (check-not-false (sync/timeout 10 (thread-dead-evt stopper)))
  (check-exn exn:fail:network? (lambda () (tcp-connect "127.0.0.1" port))))

(test-case* "graceful stop: a handler that raises after it began: 500 with close"
  (define release (make-semaphore 0))
  (define entered (make-semaphore 0))
  (define srv (start (lambda (req)
                       (when (equal? (http-request-path req) #"/slow")
                         (semaphore-post entered)
                         (semaphore-wait release)
                         (error "late"))
                       (http-response 200 '() #"done"))
                     #:config (make-http-server-config #:log void)))
  (define port (http-server-port srv))
  (define-values (idle-in idle-out) (connect port)) ; ends when the stop has begun
  (define-values (in out) (connect port))
  (send! out (rq #"GET" #"/slow"))
  (semaphore-wait entered)
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 5))))
  (check-true (eof-object? (next-byte idle-in)))
  (semaphore-post release)
  (define r (car (read-responses in '(#"GET"))))
  (check-equal? (status-of r) 500)
  (check-equal? (field r #"Connection") #"close")
  (check-true (eof-object? (next-byte in)))
  (check-not-false (sync/timeout 10 (thread-dead-evt stopper)))
  (check-exn exn:fail:network? (lambda () (tcp-connect "127.0.0.1" port))))

(test-case* "TLS: rkttls listener, ALPN, request content, info in the request"
  (define sctx (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
  (define seen-tls #f)
  (with-server
   (lambda (req) (set! seen-tls (http-request-tls req)) (echo req))
   #:listener (make-rkttls-http-listener sctx #:host "127.0.0.1")
   (lambda (srv port)
     (define cctx (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("http/1.1")))
     (define-values (in out) (rkttls-connect "127.0.0.1" port #:context cctx #:server-name "localhost"))
     (send! out (bytes-append (rq #"POST" #"/t" '((#"Content-Length" . #"3")) #"tls") (rq #"GET" #"/t2")))
     (define rs (read-responses in '(#"POST" #"GET")))
     (check-equal? (map body-of rs) '(#"tls" #""))
     (check-equal? (hash-ref seen-tls 'alpn) "http/1.1")
     (close-output-port out)
     (close-input-port in)
     ;; a client that speaks plaintext to the TLS port fails the handshake
     (define-values (pi po) (connect port))
     (send! po (rq #"GET" #"/"))
     ;; its bytes look like the start of a longer record, so this ends with the handshake timeout, 10 s
     (check-true (wait-until (lambda () (= 1 (http-stats-handshake-failures (http-server-stats srv)))) 15))
     (close-output-port po))))

(test-case* "L2: responses to pipelined requests go out in one write"
  (define-values (sin cout) (make-pipe))
  (define-values (cin pipe-out) (make-pipe))
  (define writes 0)
  (define (write! bs s e) (set! writes (add1 writes)) (write-bytes bs pipe-out s e))
  (define counting-out
    (make-output-port 'counting pipe-out
                      (lambda (bs s e non-block? breakable?) (write! bs s e))
                      void
                      #f
                      (lambda (bs s e) (wrap-evt always-evt (lambda (_) (write! bs s e))))))
  ;; all three requests are there before the server reads
  (send! cout (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2") (rq #"GET" #"/3" '((#"Connection" . #"close")))))
  (define th (thread (lambda () (http-serve-connection sin counting-out echo #:clock clock))))
  (check-not-false (sync/timeout 5 (thread-dead-evt th)))
  (close-output-port pipe-out)
  (check-equal? (map status-of (read-responses cin '(#"GET" #"GET" #"GET"))) '(200 200 200))
  (check-equal? writes 1))

(test-case* "pipelined: earlier responses go out before a handler whose content is not all there"
  (with-server
   (lambda (r)
     (define path (http-request-path r))
     (cond
       [(equal? path #"/up") (http-response 200 '() (read-bytes 10 (http-request-body r)))]
       ;; content that is read while the response is made
       [(equal? path #"/late") (http-response 200 '() (lambda (send) (send (read-bytes 10 (http-request-body r)))))]
       [else (http-response 200 '() #"first")]))
   (lambda (srv port)
     (for ([path '(#"/up" #"/late")])
       (define-values (in out) (connect port))
       (send! out (bytes-append (rq #"GET" #"/") (rq #"POST" path '((#"Content-Length" . #"10")) #"12345")))
       ;; the rest of the content comes after the first response
       (check-equal? (map body-of (read-responses in '(#"GET") #:timeout 1)) '(#"first"))
       (send! out #"67890")
       (check-equal? (map body-of (read-responses in '(#"POST"))) '(#"1234567890"))
       (close-output-port out) (close-input-port in)))
   #:config (make-http-server-config #:log void #:timeouts (make-http-timeouts #:body-idle 3))))

(test-case* "pipelined: with #:hold-responses? #f a response does not wait for the next handler"
  (for ([hold? '(#f #t)])
    (define go (make-semaphore 0))
    (with-server
     (lambda (r)
       (when (equal? (http-request-path r) #"/2") (sync/timeout 5 go))
       (http-response 200 '() (http-request-path r)))
     (lambda (srv port)
       (define-values (in out) (connect port))
       (send! out (bytes-append (rq #"GET" #"/1") (rq #"GET" #"/2")))
       (define early (read-responses in '(#"GET") #:timeout 0.4))
       (check-equal? (map body-of early) (if hold? '() '(#"/1")))
       (semaphore-post go)
       (check-equal? (map body-of (read-responses in (if hold? '(#"GET" #"GET") '(#"GET")))) (if hold? '(#"/1" #"/2") '(#"/2")))
       (close-output-port out) (close-input-port in))
     #:config (make-http-server-config #:hold-responses? hold?))))

;; memory allocated for n chunks of 1 byte that are read with these buffers
(test-case "content in small chunks costs the same per chunk, however many one read brings"
  (define n 10000)
  (define request (bytes-append (rq #"POST" #"/" '((#"Transfer-Encoding" . #"chunked") (#"Connection" . #"close")))
                                (apply bytes-append (for/list ([k n]) #"1\r\nx\r\n")) #"0\r\n\r\n"))
  (define (allocated read-buffer)
    (define got #f)
    (define before (current-memory-use 'cumulative))
    (http-serve-connection (open-input-bytes request) (open-output-nowhere)
                           (lambda (r) (set! got (bytes-length (port->bytes (http-request-body r)))) (http-response 200))
                           #:clock clock #:config (make-http-server-config #:read-buffer read-buffer))
    (check-equal? got n)
    (- (current-memory-use 'cumulative) before))
  (allocated 1024)
  (define small (allocated 1024))
  (define large (allocated 100000))
  (check-true (< large (* 2 small)) (format "~a and ~a bytes" small large)))

(test-case "L2: input whose read raises, at any time, ends the connection as its end does"
  (for* ([first (list #f (rq #"GET" #"/"))] [fail-at '(1 2 3 4)] #:unless (and first (= fail-at 1)))
    (define reads 0)
    (define logged 0)
    (define in
      (make-input-port 'failing
                       (lambda (dest)
                         (set! reads (add1 reads))
                         (cond
                           [(>= reads fail-at) (error 'read "a record that does not verify")]
                           [(and first (= reads 1)) (bytes-copy! dest 0 first) (bytes-length first)]
                           [else (wrap-evt (alarm-evt (+ 20 (current-inexact-milliseconds))) (lambda (_) 0))]))
                       #f void))
    (define out (open-output-bytes))
    (define th (thread (lambda ()
                         (http-serve-connection in out (lambda (r) (http-response 200 '() #"ok")) #:clock clock
                                                #:config (make-http-server-config #:log (lambda _ (set! logged (add1 logged))))))))
    (check-not-false (sync/timeout 5 (thread-dead-evt th)))
    (check-true (port-closed? in))
    (check-equal? logged 0 (format "read ~a" fail-at))
    (check-equal? (length (regexp-match* #rx#"200 OK" (get-output-bytes out))) (if first 1 0))))

(test-case "L2: input whose read raises while the handler waits for content: the content is cut short"
  ;; head and 5 of 10 bytes, then reads that find nothing for 20 ms, until read fail-at raises; a read
  ;; may be the server's own or one inside a sync on the port
  (define req (rq #"POST" #"/" '((#"Content-Length" . #"10")) #"12345"))
  (for ([fail-at (in-range 2 9)])
    (define reads 0)
    (define logged 0)
    (define seen #f)
    (define in
      (make-input-port 'failing
                       (lambda (dest)
                         (set! reads (add1 reads))
                         (cond
                           [(>= reads fail-at) (error 'read "a record that does not verify")]
                           [(= reads 1) (bytes-copy! dest 0 req) (bytes-length req)]
                           [else (wrap-evt (alarm-evt (+ 20 (current-inexact-milliseconds))) (lambda (_) 0))]))
                       #f void))
    (define out (open-output-bytes))
    (define (handler r)
      (with-handlers ([(lambda (x) #t) (lambda (x) (set! seen x) (raise x))])
        (read-bytes 10 (http-request-body r)))
      (http-response 200 '() #"ok"))
    (define th (thread (lambda ()
                         (http-serve-connection in out handler #:clock clock
                                                #:config (make-http-server-config
                                                          #:log (lambda (level m x) (unless (eq? level 'debug) (set! logged (add1 logged)))))))))
    (check-not-false (sync/timeout 5 (thread-dead-evt th)))
    (check-equal? logged 0 (format "read ~a" fail-at))
    (check-true (exn:fail:http? seen) (format "read ~a: ~s" fail-at seen))
    (check-regexp-match #rx#"^HTTP/1.1 400 " (get-output-bytes out))))

(test-case "L2: input whose read raises a non-exception while the handler waits for content: the handler gets it"
  ;; as above, but the read raises a symbol, once or on every read from fail-at on. Wherever the read
  ;; is (the server's own, or one inside a sync on the port), the handler sees the symbol at once: 500,
  ;; long before body-idle, and nothing on stderr
  (define req (rq #"POST" #"/" '((#"Content-Length" . #"10")) #"12345"))
  (for* ([once? '(#f #t)] [fail-at (in-range 2 9)])
    (define what (format "~a read ~a" (if once? "once" "every") fail-at))
    (define reads 0)
    (define logged '())
    (define seen #f)
    (define err (open-output-bytes))
    (define in
      (make-input-port 'failing
                       (lambda (dest)
                         (set! reads (add1 reads))
                         (cond
                           [(if once? (= reads fail-at) (>= reads fail-at)) (raise 'boom)]
                           [(= reads 1) (bytes-copy! dest 0 req) (bytes-length req)]
                           [else (wrap-evt (alarm-evt (+ 20 (current-inexact-milliseconds))) (lambda (_) 0))]))
                       #f void))
    (define out (open-output-bytes))
    (define (handler r)
      (with-handlers ([(lambda (x) #t) (lambda (x) (set! seen x) (raise x))])
        (read-bytes 10 (http-request-body r)))
      (http-response 200 '() #"ok"))
    (define th (parameterize ([current-error-port err])
                 (thread (lambda ()
                           (http-serve-connection in out handler #:clock clock
                                                  #:config (make-http-server-config
                                                            #:timeouts (make-http-timeouts #:body-idle 30)
                                                            #:log (lambda (level m x) (set! logged (cons m logged)))))))))
    (check-not-false (sync/timeout 5 (thread-dead-evt th)) what)
    (kill-thread th)
    (check-equal? seen 'boom what)
    (check-equal? logged '("handler raised 'boom") what)
    (check-equal? (get-output-bytes err) #"" what)
    (check-regexp-match #rx#"^HTTP/1.1 500 " (get-output-bytes out) what)))

(test-case "L2: a #:stop-evt that is ready only once stops the connection, whoever sees it first"
  (for* ([fast (list #f (fast-router))] [when-posted '(before in-handler idle)])
    (define-values (sin cout) (make-pipe))
    (define-values (cin sout) (make-pipe))
    (define stop (make-semaphore 0))
    (when (eq? when-posted 'before) (semaphore-post stop))
    (send! cout (rq #"GET" #"/"))
    (define th (thread (lambda ()
                         (http-serve-connection sin sout
                                                (lambda (r) (when (eq? when-posted 'in-handler) (semaphore-post stop)) (http-response 200))
                                                #:clock clock #:stop-evt stop #:fast fast))))
    (when (eq? when-posted 'idle)
      (check-equal? (map status-of (read-responses cin '(#"GET"))) '(200))
      (semaphore-post stop))
    (check-not-false (sync/timeout 5 (thread-dead-evt th)) (format "~a ~a" (and fast #t) when-posted))
    (kill-thread th)))

(test-case* "L2: http-serve-connection ends after its #:stop-evt while requests keep coming"
  ;; every read gives one more request, so the connection never waits for input: the stop must be
  ;; seen between requests, not only in a wait (README, "H10")
  (define req (rq #"GET" #"/"))
  (define served 0)
  (define in (make-input-port 'endless
                              (lambda (dest) (bytes-copy! dest 0 req) (bytes-length req))
                              #f void))
  (define stop (make-semaphore 0))
  (define (handler r)
    (set! served (add1 served))
    (when (= served 3) (semaphore-post stop))
    (http-response 200 '() #"ok"))
  (define th (thread (lambda () (http-serve-connection in (open-output-nowhere) handler #:clock clock
                                                       #:stop-evt (semaphore-peek-evt stop)))))
  (define done (sync/timeout 5 (thread-dead-evt th)))
  (unless done (kill-thread th))
  (check-not-false done)
  (check-true (<= 3 served 4)))

(test-case* "L2: http-serve-connection over a pair of pipes"
  (define-values (sin cout) (make-pipe))
  (define-values (cin sout) (make-pipe))
  (define th (thread (lambda () (http-serve-connection sin sout echo #:clock clock))))
  (send! cout (bytes-append (rq #"POST" #"/x" '((#"Content-Length" . #"2")) #"hi") (rq #"GET" #"/y" '((#"Connection" . #"close")))))
  (define rs (read-responses cin '(#"POST" #"GET")))
  (check-equal? (map body-of rs) '(#"hi" #""))
  (check-not-false (sync/timeout 5 (thread-dead-evt th))))

;; a port that takes at most the next of limits (#f: nothing now) at each write, then everything
(define (limited-port limits writes got)
  (define (take! bs s e)
    (define limit (if (pair? limits) (car limits) (- e s)))
    (when (pair? limits) (set! limits (cdr limits)))
    (define n (and limit (min limit (- e s))))
    (set-box! writes (cons n (unbox writes)))
    (when n (write-bytes bs got s (+ s n)))
    n)
  (make-output-port 'limited always-evt
                    (lambda (bs s e non-block? breakable?) (if (= s e) 0 (take! bs s e)))
                    void #f
                    (lambda (bs s e) (guard-evt (lambda () (wrap-evt always-evt (lambda (_) (or (take! bs s e) (take! bs s e)))))))))

(test-case "L2: a head and large content go out in one write, or in order when the port takes less"
  (define (content n) (let ([b (make-bytes n)]) (for ([i (in-range n)]) (bytes-set! b i (modulo (quotient i 7) 251))) b))
  (define head-size
    (let ([o (open-output-bytes)])
      (http-serve-connection (open-input-bytes (rq #"GET" #"/" '((#"Connection" . #"close")))) o
                             (lambda (r) (http-response 200 '() (content 20000))) #:clock clock)
      (- (bytes-length (get-output-bytes o)) 20000)))
  (for* ([n '(16384 65536 130000 131072 300000)]
         [limits (list '() '(10) (list head-size) (list (add1 head-size)) '(#f) '(20000 #f 7) '(50 50 50 50 50 50 50 #f 30000 #f))])
    (define body (content n))
    (define last (rq #"GET" #"/" '((#"Connection" . #"close"))))
    (for ([requests (list last (bytes-append (rq #"GET" #"/") last))] [k '(1 2)])
      (define writes (box '()))
      (define got (open-output-bytes))
      (http-serve-connection (open-input-bytes requests) (limited-port limits writes got)
                             (lambda (r) (http-response 200 '() body)) #:clock clock)
      (define rs (read-responses (open-input-bytes (get-output-bytes got)) (for/list ([_ k]) #"GET")))
      (check-equal? (length rs) k)
      (for ([r rs]) (check-true (equal? (body-of r) body) (format "~a bytes, ~a" n limits)))
      (when (and (null? limits) (= k 1) (<= n 130000))
        (check-equal? (length (unbox writes)) 1 (format "~a bytes" n))))))

(test-case "L2: a failed write ends the connection without an exception, whatever the size of the response"
  (for* ([n '(10 65536 300000)] [requests (list (rq #"GET" #"/") (bytes-append (rq #"GET" #"/") (rq #"GET" #"/")))])
    (define calls 0)
    (define (failing bs s e non-block? breakable?)
      (cond
        [(= s e) 0]
        [else (set! calls (add1 calls)) (error 'write "connection reset")]))
    (http-serve-connection (open-input-bytes requests)
                           (make-output-port 'failing always-evt failing void)
                           (lambda (r) (http-response 200 '() (make-bytes n 1))) #:clock clock)
    (check-equal? calls 1 (format "~a bytes" n))))
