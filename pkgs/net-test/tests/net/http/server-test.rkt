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

(define (start handler #:config [config default-http-server-config] #:listener [listener (make-tcp-http-listener #:host "127.0.0.1")])
  (define srv (make-http-server config #:listener listener #:handler handler #:clock clock
                                #:fast (and (loops) (fast-router))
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
