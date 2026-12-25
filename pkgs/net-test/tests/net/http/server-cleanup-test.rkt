#lang racket/base
;; However a connection of net/http/server ends, its socket is closed and its place among the open
;; connections is given back; and an orderly close over the rkttls port transport sends all of the
;; output. Each case runs over every transport (TCP, rkttls ports, rkttls engine), and over TCP also
;; with the event loop and with 2 parallel loops, which then have the connections between requests.
(require rackunit
         racket/tcp
         racket/port
         racket/runtime-path
         openssl/rkttls
         net/http/wire/util/limits
         net/http/transport/util/interface
         net/http/transport/component/tcp
         net/http/transport/component/rkttls
         net/http/transport/component/rkttls-engine
         net/http/server/util/config
         net/http/server/util/message
         net/http/server/util/stats
         net/http/server/component/server
         net/http/server/component/clock
         net/http/server/component/loop
         net/http/transport/component/poll-set
         net/http/websocket/component/websocket
         (only-in net/http-server http-serve make-http-timeouts fast-router))

(define-runtime-path certs "certs")
(define (cert f) (build-path certs f))
(define clock (make-system-http-clock))

(define plain '(tcp loop loops))
(define transports (if rkttls-available? (append plain '(rkttls engine)) plain))

;; a server for a kind of transport; the router of the loops answers nothing, so that every request
;; comes back from them to a thread
(define (make-server kind config #:listener listener #:handler handler #:clock clock)
  (define (looped loops)
    (make-http-server config #:listener listener #:handler handler #:clock clock #:fast (fast-router)
                      #:loop (make-http-loop-maker make-tcp-http-poll-set #:after 0 #:loops loops)))
  (case kind
    [(loop) (looped #f)]
    [(loops) (looped 2)]
    [else (make-http-server config #:listener listener #:handler handler #:clock clock)]))

(define (listener kind #:write-timeout [write-timeout 30])
  (define (context) (rkttls-server-context (cert "server.crt") (cert "server.key")))
  (case kind
    [(tcp loop loops) (make-tcp-http-listener #:host "127.0.0.1")]
    [(rkttls) (make-rkttls-http-listener (context) #:host "127.0.0.1" #:handshake-timeout 1 #:write-timeout write-timeout)]
    [(engine) (make-rkttls-engine-http-listener (context) #:host "127.0.0.1" #:handshake-timeout 1
                                                #:write-timeout write-timeout)]))

(define (connect kind port)
  (case kind
    [(tcp loop loops) (tcp-connect "127.0.0.1" port)]
    [else (rkttls-connect "127.0.0.1" port #:context (rkttls-client-context #:trust (list (cert "ca.crt")))
                          #:server-name "localhost" #:timeout 5)]))

(define (request! out path . fields)
  (write-bytes (apply bytes-append #"GET " path #" HTTP/1.1\r\nHost: h\r\n" (append fields '(#"\r\n"))) out)
  (flush-output out))

;; everything up to the end of in, or 'timeout after secs
(define (read-all in [secs 8])
  (define ch (make-channel))
  (define th (thread (lambda ()
                       (channel-put ch (with-handlers ([exn:fail? (lambda (e) #"")]) (port->bytes in #:close? #f))))))
  (begin0 (or (sync/timeout secs ch) 'timeout) (kill-thread th)))

(define (body-length bs)
  (define m (and (bytes? bs) (regexp-match-positions #rx#"\r\n\r\n" bs)))
  (and m (- (bytes-length bs) (cdar m))))

;; the status of the next response, which must have no content
(define (read-status in)
  (define line (sync/timeout 5 (read-bytes-line-evt in 'return-linefeed)))
  (let loop ()
    (define l (sync/timeout 5 (read-bytes-line-evt in 'return-linefeed)))
    (when (and (bytes? l) (not (equal? l #""))) (loop)))
  (define m (and (bytes? line) (regexp-match #rx#"^HTTP/1.1 ([0-9]+)" line)))
  (and m (string->number (bytes->string/latin-1 (cadr m)))))

(define (wait-until thunk [secs 4])
  (define deadline (+ (current-inexact-milliseconds) (* 1000 secs)))
  (let loop ()
    (cond
      [(thunk) #t]
      [(> (current-inexact-milliseconds) deadline) #f]
      [else (sync/timeout 0.01 never-evt) (loop)])))

;; open descriptors of this process, or #f where they cannot be listed
(define (open-fds)
  (for/or ([d '("/proc/self/fd" "/dev/fd")])
    (and (directory-exists? d) (length (directory-list d)))))

(define (active srv) (http-stats-active (http-server-stats srv)))

;; Runs `client` (port -> any) `times` times against a server; the server's connections must all be
;; gone, and the process must have as many descriptors as before. The limit of 2 connections makes a
;; place that is not given back stop the server. server-errors: where the server's threads print
;; exceptions nobody catches.
(define (check-gives-back kind handler client #:times [times 5] #:server-errors [server-errors (current-error-port)])
  (define srv (make-server kind (make-http-server-config #:limits (make-http-limits #:connections 2) #:log void
                                                         #:sweep-interval 0.1)
                                #:listener (listener kind) #:handler handler #:clock clock))
  (parameterize ([current-error-port server-errors]) (http-server-start! srv))
  (define port (http-server-port srv))
  (define (one-request)
    (define-values (in out) (connect kind port))
    (request! out #"/ok" #"Connection: close\r\n")
    (begin0 (read-status in)
            (read-all in)
            (close-output-port out)
            (close-input-port in)))
  (check-equal? (one-request) 200)
  (check-true (wait-until (lambda () (zero? (active srv)))) "after the first request")
  (sync/timeout 0.2 never-evt)          ; the client's own rkttls threads close its socket
  (define before (open-fds))
  (for ([i times]) (client port))
  (check-true (wait-until (lambda () (zero? (active srv)))) "places given back")
  (check-equal? (one-request) 200 "the server still serves")
  (check-true (wait-until (lambda () (or (not before) (<= (open-fds) before))))
              (format "descriptors: ~a before, ~a now" before (open-fds)))
  (http-server-stop! srv #:grace 0.2))

;; /ok answers; any other path runs `act` first
(define ((handler act) req)
  (unless (equal? (http-request-path req) #"/ok") (act req))
  (http-response 200 '() #""))

(define-syntax-rule (for-each-transport (kind name) body ...)
  (for ([kind (in-list transports)])
    (test-case (format "~a: ~a" kind name) body ...)))

;; a client that asks for /x and waits for the server to end the connection
(define ((until-end kind) port)
  (define-values (in out) (connect kind port))
  (request! out #"/x")
  (check-not-equal? (read-all in) 'timeout "the client sees the connection end")
  (close-output-port out)
  (close-input-port in))

(for-each-transport (kind "the client closes a keep-alive connection")
  (check-gives-back kind (handler void)
                    (lambda (port)
                      (define-values (in out) (connect kind port))
                      (request! out #"/ok")
                      (check-equal? (read-status in) 200)
                      (close-output-port out)
                      (close-input-port in))))

(for-each-transport (kind "the handler's thread is killed")
  (check-gives-back kind (handler (lambda (req) (kill-thread (current-thread)))) (until-end kind)))

(for-each-transport (kind "a thread the handler made kills the handler's thread")
  (check-gives-back kind
                    (handler (lambda (req)
                               (define me (current-thread))
                               (thread (lambda () (kill-thread me)))
                               (sync never-evt)))
                    (until-end kind)))

(for-each-transport (kind "the handler shuts its custodian down")
  (check-gives-back kind (handler (lambda (req) (custodian-shutdown-all (current-custodian)) (sync never-evt)))
                    (until-end kind)))

(for-each-transport (kind "the handler is broken")
  (check-gives-back kind
                    (handler (lambda (req) (break-thread (current-thread)) (sync never-evt)))
                    (until-end kind)
                    #:server-errors (open-output-nowhere)))     ; "user break"

(for-each-transport (kind "the handler raises a value that is not an exception: 500, the connection goes on")
  (define srv (make-server kind (make-http-server-config #:log void) #:listener (listener kind)
                                #:handler (handler (lambda (req) (raise 'not-an-exception))) #:clock clock))
  (http-server-start! srv)
  (define-values (in out) (connect kind (http-server-port srv)))
  (request! out #"/x")
  (check-equal? (read-status in) 500)
  (request! out #"/ok")
  (check-equal? (read-status in) 200)
  (close-output-port out)
  (close-input-port in)
  (check-true (wait-until (lambda () (zero? (active srv)))))
  (http-server-stop! srv #:grace 0.2))

(for-each-transport (kind "stop: a handler that outlives the grace period is cut off")
  (define entered (make-semaphore 0))
  (define srv (make-server kind (make-http-server-config #:log void) #:listener (listener kind)
                                #:handler (lambda (req) (semaphore-post entered) (sync never-evt)) #:clock clock))
  (http-server-start! srv)
  (define-values (in out) (connect kind (http-server-port srv)))
  (request! out #"/x")
  (check-not-false (sync/timeout 5 entered))
  (http-server-stop! srv #:grace 0.2)
  (check-equal? (active srv) 0)
  (check-not-equal? (read-all in) 'timeout "the client sees the connection end")
  (close-output-port out)
  (close-input-port in))

(for ([kind (in-list transports)] #:unless (memq kind plain))
  (test-case (format "~a: a failed handshake" kind)
    (check-gives-back kind (handler void)
                      (lambda (port)
                        ;; one that is not TLS; the client keeps its end open until the server's ends
                        (define-values (in out) (tcp-connect "127.0.0.1" port))
                        (write-bytes #"GET / HTTP/1.1\r\n\r\n" out)
                        (flush-output out)
                        (check-not-equal? (read-all in) 'timeout "the client sees the connection end")
                        (close-output-port out)
                        (close-input-port in)))))

;; ---- a peer that reads nothing

(define (elapsed thunk)
  (define t (current-inexact-milliseconds))
  (thunk)
  (/ (- (current-inexact-milliseconds) t) 1000.0))

;; a transport whose peer reads nothing, with all buffers on the way full; its custodian; how many
;; bytes were written; a procedure that lets the peer read and returns how many bytes it gets before the end (#f
;; when that does not come); and a procedure that ends the peer
(define (blocked-transport kind write-timeout)
  (define l (listener kind #:write-timeout write-timeout))
  (define ch (make-channel))
  (define peer (make-custodian))
  (define go (make-semaphore 0))
  (define got (make-channel))
  (parameterize ([current-custodian peer])
    (thread (lambda ()
              (define-values (in out) (connect kind (http-listener-port l)))
              (semaphore-wait go)
              (define all (read-all in))
              (channel-put got (and (bytes? all) (bytes-length all))))))
  (define cust (make-custodian))
  (define t (parameterize ([current-custodian cust])
              ((http-pending-connection-start (sync/timeout 5 (http-listener-accept-evt l))))))
  (define out (http-transport-out t))
  (define bs (make-bytes 65536 97))
  (define written (let loop ([n 0]) (if (sync/timeout 0.5 out) (loop (+ n (write-bytes-avail* bs out))) n)))
  (values t cust written
          (lambda () (semaphore-post go) (sync/timeout 10 got))
          (lambda () ((http-listener-close l)) (custodian-shutdown-all peer))))

(when (memq 'rkttls transports)
  (test-case "rkttls: close sends all of the output to a peer that starts to read long after it"
    (define-values (t cust written read-peer end) (blocked-transport 'rkttls 20))
    ;; as the server does: close, then shut down the connection's custodian
    (define closer (thread (lambda () ((http-transport-close t)) (custodian-shutdown-all cust))))
    (sync/timeout 1.5 closer)           ; longer than the time close lingers for the peer's end (1 s)
    (check-equal? (read-peer) written)
    (check-not-false (sync/timeout 5 closer))
    (end))
  (test-case "rkttls: closing a connection whose peer reads nothing waits for the write timeout once"
    (define-values (t cust written read-peer end) (blocked-transport 'rkttls 1))
    ;; more than 1 s when TCP still takes some bytes at first
    (check-true (< 0.9 (elapsed (http-transport-close t)) 5))
    (check-true (< (elapsed (http-transport-close t)) 0.5) "a second close")
    (check-true (< (elapsed (http-transport-abandon t)) 0.5) "abandon after close")
    (end))
  (test-case "rkttls: abandon ends a close that waits"
    (define-values (t cust written read-peer end) (blocked-transport 'rkttls 20))
    (define closer (thread (http-transport-close t)))
    (check-false (sync/timeout 0.3 closer))
    (check-true (< (elapsed (http-transport-abandon t)) 0.5))
    (check-not-false (sync/timeout 2 closer))
    (end)))

(for-each-transport (kind "a websocket whose peer reads nothing is given up after its own write timeout")
  (define finished (make-semaphore 0))
  ;; the engine transport writes under its own timeout, in the pump's thread; the rkttls one must not
  ;; wait for its longer one after the pump gave up
  (define l (listener kind #:write-timeout (if (eq? kind 'engine) 1 20)))
  (define srv (make-server kind (make-http-server-config #:log void) #:listener l #:clock clock
                                #:handler (lambda (req)
                                            (websocket-upgrade
                                             req #:write-timeout 1
                                             (lambda (ws)
                                               (let loop () (when (websocket-send! ws (make-bytes 100000 97)) (loop)))
                                               (semaphore-post finished))))))
  (http-server-start! srv)
  (define-values (in out) (connect kind (http-server-port srv)))
  (request! out #"/" #"Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
            #"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n")
  (check-not-false (sync/timeout 15 finished))
  (check-true (wait-until (lambda () (zero? (active srv))) 2) "the place is given back at once")
  (close-input-port in)
  (close-output-port out)
  (http-server-stop! srv #:grace 0.2))

;; ---- stop

(define-syntax-rule (for-each-plain (kind name) body ...)
  (for ([kind (in-list plain)])
    (test-case (format "~a: ~a" kind name) body ...)))

(for-each-plain (kind "stop: a thread killed during the grace period is cleaned up before the grace is over")
  (define entered (make-semaphore 0))
  (define threads (make-channel))
  (define srv (make-server kind (make-http-server-config #:log void #:sweep-interval 0.1) #:listener (listener kind) #:clock clock
                                #:handler (lambda (req)
                                            (when (equal? (http-request-path req) #"/kill") (channel-put threads (current-thread)))
                                            (semaphore-post entered)
                                            (sync never-evt))))
  (http-server-start! srv)
  (define-values (in1 out1) (connect kind (http-server-port srv)))
  (define-values (in2 out2) (connect kind (http-server-port srv)))
  (request! out1 #"/stay")
  (request! out2 #"/kill")
  (define victim (sync/timeout 5 threads))
  (sync/timeout 5 entered)
  (sync/timeout 5 entered)
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 4))))
  (sync/timeout 0.3 never-evt)
  (kill-thread victim)
  (check-not-equal? (read-all in2 2) 'timeout "the killed thread's client sees the end")
  (check-equal? (active srv) 1)
  (check-false (sync/timeout 0 stopper))
  (kill-thread stopper)
  (http-server-stop! srv #:grace 0)
  (check-equal? (active srv) 0)
  (for ([p (list in1 in2)]) (close-input-port p))
  (for ([p (list out1 out2)]) (tcp-abandon-port p)))

(for-each-plain (kind "stop: called by a handler")
  (define srv (make-server kind (make-http-server-config #:log void) #:listener (listener kind) #:clock clock
                                #:handler (lambda (req) (http-server-stop! srv #:grace 0.2) (http-response 200 '() #""))))
  (http-server-start! srv)
  (define-values (in out) (connect kind (http-server-port srv)))
  (request! out #"/x")
  (check-not-equal? (read-all in) 'timeout)
  (check-equal? (active srv) 0)
  (close-input-port in)
  (tcp-abandon-port out))

;; the thread that calls stop ends with its connection, long before another connection's handler does
(for-each-plain (kind "stop: called by a thread that a handler made, which ends before the grace is over")
  (define srv (make-server kind (make-http-server-config #:log void) #:listener (listener kind) #:clock clock
                                #:handler (lambda (req)
                                            (cond
                                              [(equal? (http-request-path req) #"/slow") (sync never-evt)]
                                              [else (thread (lambda () (http-server-stop! srv #:grace 0.5)))
                                                    (http-response 200 '((#"Connection" . #"close")) #"")]))))
  (http-server-start! srv)
  (define-values (in1 out1) (connect kind (http-server-port srv)))
  (request! out1 #"/slow")
  (check-true (wait-until (lambda () (= 1 (active srv)))))
  (define-values (in2 out2) (connect kind (http-server-port srv)))
  (request! out2 #"/stop")
  (check-not-equal? (read-all in2) 'timeout)
  (check-not-equal? (read-all in1 4) 'timeout "the other connection is cut off after the grace")
  (check-true (wait-until (lambda () (zero? (active srv)))))
  (for ([p (list in1 in2)]) (close-input-port p))
  (for ([p (list out1 out2)]) (tcp-abandon-port p)))

(for-each-plain (kind "stop: places are given back when the server's owner is shut down during the grace")
  (define owner (make-custodian))
  (define srv (parameterize ([current-custodian owner])
                (make-server kind (make-http-server-config #:log void) #:listener (listener kind) #:clock clock
                                  #:handler (lambda (req) (sync never-evt)))))
  (http-server-start! srv)
  (define-values (in out) (connect kind (http-server-port srv)))
  (request! out #"/x")
  (check-true (wait-until (lambda () (= 1 (active srv)))))
  (check-exn exn:fail:contract? (lambda () (http-server-stop! srv #:grace "x")))
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 20))))
  (check-false (sync/timeout 0.2 stopper))
  (custodian-shutdown-all owner)
  (check-not-false (sync/timeout 4 stopper))
  (check-equal? (active srv) 0)
  (check-not-equal? (read-all in) 'timeout)
  (close-input-port in)
  (tcp-abandon-port out))

;; ---- small writes are not held back for the peer's ACK

;; On Linux, without TCP_NODELAY, the response waits for the client's delayed ACK of the session
;; tickets, 40 ms; elsewhere this passes either way
(for ([kind (in-list transports)] #:unless (memq kind plain))
  (test-case (format "~a: the first response does not wait for a delayed ACK" kind)
    (define srv (make-server kind (make-http-server-config #:log void) #:listener (listener kind) #:clock clock
                                  #:handler (lambda (req) (http-response 200 '() #"x"))))
    (http-server-start! srv)
    (define times
      (for/list ([i 20])
        (define t0 (current-inexact-milliseconds))
        (define-values (in out) (connect kind (http-server-port srv)))
        (request! out #"/x")
        (read-bytes 1 in)
        (begin0 (- (current-inexact-milliseconds) t0)
                (close-output-port out)
                (close-input-port in))))
    ;; the fifth fastest: a busy machine slows some of them, a delayed ACK all but a few
    (check-true (< (list-ref (sort times <) 4) 30) (format "~a" times))
    (http-server-stop! srv #:grace 0)))

;; ---- http-serve

(when (memq 'engine transports)
  (test-case "http-serve: the TLS listener takes its write timeout from #:config"
    (define config (make-http-server-config #:log void #:timeouts (make-http-timeouts #:write 1)))
    (define srv (http-serve #:host "127.0.0.1" #:config config
                            #:tls (rkttls-server-context (cert "server.crt") (cert "server.key"))
                            #:handler (lambda (req) (http-response 200 '() (make-bytes 20000000 97)))))
    (define-values (in out) (connect 'engine (http-server-port srv)))
    (request! out #"/x")
    (check-true (wait-until (lambda () (= 1 (active srv)))))
    (check-true (wait-until (lambda () (zero? (active srv)))) "given up after 1 s, not 30 s")
    (http-server-stop! srv #:grace 0)
    (close-input-port in)
    (with-handlers ([exn:fail? void]) (close-output-port out))))

;; ---- how long a closing connection reads on, from the listener's arguments and from http-serve's #:config

(define (closing-ms srv kind)
  (define-values (in out) (connect kind (http-server-port srv)))
  (request! out #"/x" #"Connection: close\r\n")
  (check-equal? (read-status in) 200)
  (define t (current-inexact-milliseconds))
  (check-true (wait-until (lambda () (zero? (active srv)))))
  (begin0 (- (current-inexact-milliseconds) t)
          (close-input-port in)
          (with-handlers ([exn:fail? void]) (close-output-port out))
          (http-server-stop! srv #:grace 0)))

(for ([kind (if rkttls-available? '(tcp engine) '(tcp))])
  (test-case (format "~a: the linger time comes from the listener, and from #:config in http-serve" kind)
    (define (context) (rkttls-server-context (cert "server.crt") (cert "server.key")))
    (define (answer req) (http-response 200 '() #""))
    (define (made linger)
      (define srv (make-http-server (make-http-server-config)
                                    #:listener (if (eq? kind 'tcp)
                                                   (make-tcp-http-listener #:host "127.0.0.1" #:linger linger)
                                                   (make-rkttls-engine-http-listener (context) #:host "127.0.0.1" #:linger linger))
                                    #:handler answer #:clock clock))
      (http-server-start! srv)
      srv)
    (define (served linger)
      (http-serve #:host "127.0.0.1" #:tls (and (eq? kind 'engine) (context)) #:handler answer
                  #:config (make-http-server-config #:linger linger)))
    (for ([make (list made served)])
      (check-true (< (closing-ms (make 0) kind) 300))
      (check-true (< 450 (closing-ms (make 0.6) kind) 950)))))

(test-case "configuration: the checks"
  (for ([make (list (lambda () (make-http-server-config #:linger -1))
                    (lambda () (make-http-server-config #:linger +inf.0))
                    (lambda () (make-http-server-config #:linger-bytes 1.5))
                    (lambda () (make-http-server-config #:accept-retry -1))
                    (lambda () (make-http-server-config #:content-chunk 0))
                    (lambda () (make-http-server-config #:loop-restart +inf.0))
                    (lambda () (make-http-server-config #:server-header #"a\r\nX: y"))
                    (lambda () (make-http-timeouts #:write-rate 0))
                    (lambda () (make-http-limits #:pending-output 0)))])
    (check-exn exn:fail:contract? make)))

;; ---- values that are not exceptions, raised after the handler returned

(for ([case (list (cons "response content" (lambda (req) (http-response 200 '() (lambda (send) (send #"some") (raise 'not-an-exception)))))
                  (cons "an upgraded connection" (lambda (req) (http-upgrade (lambda (t leftover) (raise 'not-an-exception))
                                                                             #:headers '((#"Upgrade" . #"x"))))))])
  (test-case (format "a value that is not an exception raised by ~a is logged" (car case))
    (define logged '())
    (define errors (open-output-string))
    (define srv (make-http-server (make-http-server-config #:log (lambda (level message e) (set! logged (cons message logged))))
                                  #:listener (listener 'tcp) #:clock clock #:handler (cdr case)))
    (parameterize ([current-error-port errors]) (http-server-start! srv))
    (define-values (in out) (connect 'tcp (http-server-port srv)))
    (request! out #"/x" #"Connection: Upgrade\r\nUpgrade: x\r\n")
    (check-not-equal? (read-all in) 'timeout)
    (check-true (wait-until (lambda () (zero? (active srv)))))
    (check-equal? (length (filter (lambda (m) (regexp-match? #rx"raised 'not-an-exception" m)) logged)) 1)
    (check-equal? (get-output-string errors) "")
    (close-input-port in)
    (tcp-abandon-port out)
    (http-server-stop! srv #:grace 0.2)))
