#lang racket/base
;; net/quic endpoint (endpoint/component/endpoint.rkt) over loopback UDP with the real components
;; (FFI sockets, rktcrypto, rkttls): streams as ports both ways, IPv4 and IPv6, unidirectional
;; streams, many streams at once, closing, Retry, a server that lost its state (stateless reset),
;; client migration to a new port, ECN and path MTU on loopback. Needs the racket built from this
;; tree; skipped elsewhere.

(require rackunit
         racket/port
         racket/runtime-path
         openssl/rkttls
         net/quic/udp/util/interface
         net/quic/udp/component/ffi
         net/quic/crypto/component/rktcrypto
         net/quic/tls/component/rkttls
         net/quic/recovery/util/recovery
         net/quic/conn/util/config
         net/quic/wire/util/transport-params
         net/quic/conn/util/conn
         net/quic/stream/util/streams
         net/quic/endpoint/component/endpoint)

(define-runtime-path certs "certs")
(define (cert f) (build-path certs f))

(define-syntax-rule (with-timeout secs body ...)
  (let ([ch (make-channel)])
    (define t (thread (lambda () (channel-put ch (with-handlers ([(lambda (e) #t) (lambda (e) (list 'exn e))]) (list 'ok (let () body ...)))))))
    (define r (sync/timeout secs ch))
    (cond
      [(not r) (kill-thread t) (error 'with-timeout "no result in ~a s" secs)]
      [(eq? (car r) 'exn) (raise (cadr r))]
      [else (cadr r)])))

(cond
  [(not ffi-udp-available?) (printf "endpoint-test: skipped (no UDP functions in this Racket)\n")]
  [else
   (define udp (make-ffi-quic-udp))
   (define crypto (make-rktcrypto-quic-crypto))
   (define server-tls (make-rkttls-quic-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("h3"))))
   (define (client-tls) (make-rkttls-quic-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("h3"))))
   (define lo4 (bytes 127 0 0 1))
   (define lo6 (bytes-append (make-bytes 15 0) (bytes 1)))

   ;; a server that echoes every bidirectional stream back
   (define (echo-server #:family [family 4] #:retry? [retry? #f] #:config [config default-quic-config] #:reset-key [rk #f] #:port [port 0])
     (define ep (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:retry? retry?
                                    #:family family #:ip (if (= family 4) lo4 lo6) #:port port #:config config
                                    #:reset-key rk))
     (thread (lambda ()
               (let loop ()
                 (define qc (quic-accept ep))
                 (thread (lambda ()
                           (let streams ()
                             (define-values (in out)
                               (with-handlers ([exn:fail:network? (lambda (e) (values #f #f))]) (quic-connection-accept-stream qc)))
                             (when in
                               (thread (lambda ()
                                         (when out
                                           (copy-port in out)
                                           (close-output-port out))))
                               (streams)))))
                 (loop))))
     ep)

   (define (client #:family [family 4] #:config [config default-quic-config] #:tls [tls (client-tls)])
     (make-quic-endpoint #:udp udp #:crypto crypto #:tls tls #:family family #:ip (if (= family 4) lo4 lo6) #:config config))

   (define (echo qc data)
     (define-values (in out) (quic-connection-open-stream qc))
     (define writer (thread (lambda () (write-bytes data out) (close-output-port out))))
     (begin0 (port->bytes in) (thread-wait writer)))

   (define (random-data n) (apply bytes (for/list ([i n]) (random 256))))

   (for ([family '(4 6)])
     (test-case (format "IPv~a: a stream echoed through ports" family)
       (define srv (echo-server #:family family))
       (define cl (client #:family family))
       (define port (udp-address-port (quic-endpoint-local-address srv)))
       (define qc (with-timeout 10 (quic-connect cl (if (= family 4) "127.0.0.1" "::1") port #:server-name "localhost")))
       (check-equal? (vector-ref (struct->vector (quic-connection-tls-info qc)) 1) "h3")
       (define data (random-data 300000))
       (check-equal? (with-timeout 30 (echo qc data)) data)
       (quic-connection-close qc)
       (quic-endpoint-close cl)
       (quic-endpoint-close srv)))

   (test-case "many streams at once"
     (define srv (echo-server))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (define datas (for/list ([i 20]) (random-data (+ 1000 (* i 5000)))))
     (define results (make-vector 20 #f))
     (with-timeout 60
       (for-each thread-wait
                 (for/list ([d datas] [i (in-naturals)])
                   (thread (lambda () (vector-set! results i (echo qc d)))))))
     (for ([d datas] [i (in-naturals)]) (check-equal? (vector-ref results i) d (format "stream ~a" i)))
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "streams leave the endpoint's table when they are done"
     (define srv (echo-server))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (with-timeout 60 (for ([i 200]) (unless (equal? (echo qc (bytes i)) (bytes i)) (error 'echo "stream ~a" i))))
     ;; the last FIN and its acknowledgment
     (sleep 0.3)
     (check-equal? (quic-connection-stream-count qc) 0 "endpoint")
     (check-equal? (quic-endpoint-call cl (lambda () (streams-count (conn-streams (quic-connection-engine qc))))) 0 "engine")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "a reset stream: every later read raises, none waits"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:ip lo4))
     (thread (lambda ()
               (define qc (quic-accept srv))
               (define-values (in out) (quic-connection-accept-stream qc))
               (read-bytes 1 in)
               (define id (string->number (cadr (regexp-match #rx"quic-stream-([0-9]+)" (format "~a" (object-name out))))))
               (quic-endpoint-call srv #:connection qc (lambda () (conn-reset-stream! (quic-connection-engine qc) id 7)))))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (define-values (in out) (quic-connection-open-stream qc))
     ;; our direction finished and acknowledged, so reading the reset ends the stream in the engine
     (write-bytes #"x" out) (close-output-port out)
     (sleep 0.3)
     (check-exn #rx"reset by the peer \\(code 7\\)" (lambda () (with-timeout 10 (read-bytes 1 in))))
     ;; the endpoint thread handles the engine's stream-closed event after the read
     (check-equal? (let loop ([n 40]) (define k (quic-connection-stream-count qc)) (if (or (zero? k) (zero? n)) k (begin (sleep 0.05) (loop (sub1 n)))))
                   0 "the stream is gone")
     (check-exn #rx"reset by the peer" (lambda () (with-timeout 10 (read-bytes 1 in))) "again, not a wait")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "a unidirectional stream from the server"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:ip lo4))
     (thread (lambda ()
               (define qc (quic-accept srv))
               (define-values (in out) (quic-connection-open-stream qc #:bidi? #f))
               (check-false in)
               (write-bytes #"pushed" out)
               (close-output-port out)))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (define-values (in out) (apply values (with-timeout 10 (call-with-values (lambda () (quic-connection-accept-stream qc)) list))))
     (check-false out)
     (check-equal? (with-timeout 10 (port->bytes in)) #"pushed")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "closing: the peer's ports fail, the connection ends"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:ip lo4))
     (define server-side (make-channel))
     (thread (lambda () (channel-put server-side (quic-accept srv))))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (define sqc (with-timeout 10 (channel-get server-side)))
     (define-values (in out) (quic-connection-open-stream qc))
     (write-bytes #"x" out) (flush-output out)
     (quic-connection-close sqc 42 "server done")
     (with-timeout 10 (quic-connection-wait qc))
     (check-equal? (quic-connection-error qc) '(application 42 #"server done"))
     (check-exn exn:fail:network? (lambda () (with-timeout 10 (read-bytes 1 in))))
     (check-exn exn:fail:network? (lambda () (quic-connection-open-stream qc)))
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "data that arrived before the peer closed is still read"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:ip lo4))
     (thread (lambda ()
               (define qc (quic-accept srv))
               (define-values (in out) (quic-connection-accept-stream qc))
               (read-bytes 3 in)
               (write-bytes #"last words" out)
               (flush-output out)
               (sleep 0.1)
               (quic-connection-close qc 0 "bye")))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (define-values (in out) (quic-connection-open-stream qc))
     (write-bytes #"req" out) (flush-output out)
     (with-timeout 10 (quic-connection-wait qc))
     (check-equal? (read-bytes 10 in) #"last words")
     (check-exn exn:fail:network? (lambda () (read-bytes 1 in)) "then the closed connection")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "Retry before the handshake"
     (define srv (echo-server #:retry? #t))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (check-equal? (with-timeout 10 (echo qc #"after retry")) #"after retry")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   (test-case "a server that lost its state answers with a stateless reset"
     (define key (make-bytes 32 9))
     (define srv (echo-server #:reset-key key))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (check-equal? (with-timeout 10 (echo qc #"one")) #"one")
     ;; the server goes away without a word, and a new one with the same key takes its port
     (quic-endpoint-abandon srv)
     (define srv2 (echo-server #:reset-key key #:port port))
     (define-values (in out) (quic-connection-open-stream qc))
     (write-bytes #"two" out) (flush-output out)
     (with-timeout 10 (quic-connection-wait qc))
     (check-equal? (quic-connection-error qc) '(stateless-reset))
     (quic-endpoint-close cl)
     (quic-endpoint-close srv2))

   (test-case "client migration to a new local port"
     (define srv (echo-server))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (check-equal? (with-timeout 10 (echo qc #"before")) #"before")
     (define new-local (quic-connection-migrate qc))
     (check-not-equal? (udp-address-port new-local) (udp-address-port (quic-endpoint-local-address cl)))
     (define t0 (current-inexact-milliseconds))
     (check-equal? (with-timeout 10 (echo qc (make-bytes 100000 7))) (make-bytes 100000 7))
     ;; on the new path at once (falling back to the old one after a failed validation takes 3 s)
     (check-true (< (- (current-inexact-milliseconds) t0) 1000))
     (define p (quic-endpoint-call cl (lambda () (conn-peer-address (quic-connection-engine qc)))))
     (check-equal? (vector-ref (struct->vector p) 1) 1 "the connection uses the endpoint's second socket")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   ;; A thread killed while it holds the endpoint lock (review quic-1): the lock is taken over by
   ;; the next thread. Killed inside endpoint-wide or read-only work, nothing else happens; killed
   ;; inside work on a connection, that connection is closed with INTERNAL_ERROR (0x01). Other
   ;; connections and the endpoint go on, and closing the endpoint returns.
   (test-case "a thread killed while it holds the endpoint lock"
     (define srv (echo-server))
     (define cl (client))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (define qc1 (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (define qc2 (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     ;; killed while blocked inside a locked call
     (define (kill-inside! call)
       (define held (make-semaphore 0))
       (define t (thread (lambda () (call (lambda () (semaphore-post held) (sync never-evt))))))
       (semaphore-wait held)
       (kill-thread t))
     ;; endpoint-wide
     (kill-inside! (lambda (thunk) (quic-endpoint-call cl thunk)))
     (check-equal? (with-timeout 10 (echo qc1 #"after an endpoint-wide kill")) #"after an endpoint-wide kill")
     (check-false (with-timeout 10 (quic-connection-error qc1)))
     ;; read-only calls on qc2, killed at random points
     ;; (300 kills: about 1 in 10 lands while the killed thread holds the lock)
     (for ([i 300])
       (define t (thread (lambda () (let l () (quic-connection-stream-count qc2) (l)))))
       (sleep (* 0.0001 (random 20)))
       (kill-thread t))
     (check-false (with-timeout 10 (quic-connection-error qc2)) "read-only calls: no close")
     ;; work on qc1
     (kill-inside! (lambda (thunk) (quic-endpoint-call cl #:connection qc1 thunk)))
     (check-equal? (with-timeout 10 (quic-connection-error qc1))
                   '(transport 1 "a thread was killed while it used the connection"))
     (check-exn exn:fail:network? (lambda () (with-timeout 10 (echo qc1 #"x"))))
     (check-equal? (with-timeout 10 (echo qc2 #"qc2 goes on")) #"qc2 goes on")
     ;; a kill in work on qc2, then the endpoint is closed: the close takes the lock over, closes
     ;; qc2 as killed, and still closes the rest and returns
     (define qc3 (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (kill-inside! (lambda (thunk) (quic-endpoint-call cl #:connection qc2 thunk)))
     (with-timeout 10 (quic-endpoint-close cl))
     (check-equal? (with-timeout 10 (quic-connection-error qc2))
                   '(transport 1 "a thread was killed while it used the connection"))
     (check-not-false (sync/timeout 10 (quic-connection-closed-evt qc3)) "qc3 closed by the endpoint close")
     (quic-endpoint-close srv))

   ;; Endpoint-wide work runs a connection's engine under `guarded`, which records the connection
   ;; (working-on): a holder killed there gets that connection closed, though its payload names the
   ;; endpoint. Uses the module's internals to stop a holder inside that work.
   (test-case "a thread killed inside endpoint-wide work on one connection"
     (define ns (module->namespace 'net/quic/endpoint/component/endpoint))
     (define call-locked (eval 'call-locked ns))
     (define guarded (eval 'guarded ns))
     (define srv (echo-server))
     (define cl (client))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (define qcA (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (define qcB (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (define held (make-semaphore 0))
     (define t (thread (lambda ()
                         (call-locked cl 'endpoint-thread
                                      (lambda ()
                                        (guarded cl qcB (void)
                                                 (lambda () (semaphore-post held) (sync never-evt))))))))
     (semaphore-wait held)
     (kill-thread t)
     (check-equal? (with-timeout 10 (quic-connection-error qcB))
                   '(transport 1 "a thread was killed while it used the connection"))
     (check-false (with-timeout 10 (quic-connection-error qcA)))
     (check-equal? (with-timeout 10 (echo qcA #"qcA goes on")) #"qcA goes on")
     (with-timeout 10 (quic-endpoint-close cl))
     (quic-endpoint-close srv))

   ;; an application gives up a read or a write with a break: nothing of the connection is lost
   (test-case "breaks inside port operations leave the connection working"
     (define srv (echo-server))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (define (interrupted thunk pause)
       (define started (make-semaphore 0))
       (define t (thread (lambda () (with-handlers ([exn:break? void]) (semaphore-post started) (thunk)))))
       (semaphore-wait started)
       (sleep pause)
       (break-thread t)
       (check-not-false (sync/timeout 10 t) "the break arrives"))
     ;; one stream where every byte is accounted for: breaks are off except while waiting, so a break
     ;; and a transfer exclude each other
     (define-values (in out) (quic-connection-open-stream qc))
     (define written 0)
     (define received (open-output-bytes))
     (define (write-some)
       (parameterize-break #f (set! written (+ written (or (write-bytes-avail* (make-bytes 3000 65) out) 0))))
       (sleep)
       (write-some))
     (define buf (make-bytes 500))
     (define (read-some)
       (parameterize-break #f
         (define n (read-bytes-avail!/enable-break buf in))
         (unless (eof-object? n) (write-bytes buf received 0 n)))
       (read-some))
     ;; and one where a break may hit anywhere in write-bytes and read-bytes, also while they wait for
     ;; room and for data
     (define-values (in2 out2) (quic-connection-open-stream qc))
     (for ([i 60])
       (define pause (* 0.001 (random 8)))
       (interrupted write-some pause)
       (interrupted read-some pause)
       (interrupted (lambda () (let loop () (write-bytes (make-bytes 30000 66) out2) (loop))) pause)
       (when (even? i) (interrupted (lambda () (let loop () (read-bytes 100 in2) (loop))) pause)))
     (close-output-port out)
     (with-timeout 60 (copy-port in received))
     (check-equal? (bytes-length (get-output-bytes received)) written "every byte written came back once")
     (check-true (positive? written))
     (close-output-port out2)
     (check-true (for/and ([b (in-bytes (with-timeout 60 (port->bytes in2)))]) (= b 66)))
     (check-false (with-timeout 10 (quic-connection-error qc)))
     (check-equal? (with-timeout 10 (echo qc #"still works")) #"still works")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   ;; threads killed at random inside reads and writes: at worst their connection is closed with
   ;; INTERNAL_ERROR; the endpoint and a new connection go on
   (test-case "threads killed inside port operations: the endpoint goes on"
     (define srv (echo-server))
     (define cl (client))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (define (connect) (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (define other (connect))
     (for/fold ([qc (connect)]) ([i 40])
       (define qc* (if (with-timeout 10 (quic-connection-error qc)) (connect) qc))
       (define-values (in out) (apply values (with-timeout 10 (call-with-values (lambda () (quic-connection-open-stream qc*)) list))))
       (define w (thread (lambda () (with-handlers ([exn:fail? void]) (let loop () (write-bytes (make-bytes 100 65) out) (loop))))))
       (define r (thread (lambda () (with-handlers ([exn:fail? void]) (let loop () (unless (eof-object? (read-bytes 50 in)) (loop)))))))
       (sleep (* 0.0005 (random 20)))
       (kill-thread w)
       (kill-thread r)
       (define e (with-timeout 10 (quic-connection-error qc*)))
       (check-true (or (not e) (equal? e '(transport 1 "a thread was killed while it used the connection"))) (format "~s" e))
       (unless e (with-timeout 10 (quic-connection-close qc*)))
       qc*)
     (check-equal? (with-timeout 10 (echo other #"another connection")) #"another connection")
     (check-equal? (with-timeout 10 (echo (connect) #"a new one")) #"a new one")
     (with-timeout 10 (quic-endpoint-close cl))
     (quic-endpoint-close srv))

   ;; the client's endpoint takes 1 s to receive the server's first datagrams, and the break comes
   ;; before: nobody has the connection then, so it must not be left open
   (test-case "a break while quic-connect waits: the connection is closed"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:ip lo4))
     (define slow? #t)
     (define slow-udp
       (quic-udp (lambda (#:family f #:ip ip #:port p)
                   (define s ((quic-udp-open udp) #:family f #:ip ip #:port p))
                   (udp-socket (udp-socket-send s)
                               (lambda () (when slow? (set! slow? #f) (sleep 1)) ((udp-socket-receive s)))
                               (udp-socket-ready-evt s) (udp-socket-local-address s) (udp-socket-close s)))
                 (quic-udp-resolve udp)))
     (define cl (make-quic-endpoint #:udp slow-udp #:crypto crypto #:tls (client-tls) #:ip lo4))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (define result (make-channel))
     (define t (thread (lambda ()
                         (channel-put result
                                      (with-handlers ([exn:break? (lambda (e) 'break)])
                                        (quic-connect cl "127.0.0.1" port #:server-name "localhost" #:timeout 60))))))
     (sleep 0.3)
     (break-thread t)
     (check-equal? (sync/timeout 10 result) 'break)
     (define qc (sync/timeout 3 (quic-accept-evt srv)))
     (when qc
       (check-not-false (sync/timeout 10 (quic-connection-closed-evt qc)) "the server's side is closed too"))
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))

   ;; the endpoint belongs to a custodian that is shut down while threads of another one use it: in
   ;; every wait they get the end of the connection
   (test-case "the endpoint's thread is killed: nobody waits for it"
     (define srv (echo-server #:config (make-quic-config #:params (struct-copy transport-params (quic-config-params default-quic-config) [initial-max-streams-bidi 3]))))
     (define c (make-custodian))
     (define cl (parameterize ([current-custodian c]) (client)))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (define-values (in out) (quic-connection-open-stream qc))
     (write-bytes #"x" out)
     (check-equal? (with-timeout 10 (read-bytes 1 in)) #"x")
     (define (waiting thunk)
       (define ch (make-channel))
       (thread (lambda () (channel-put ch (with-handlers ([exn:fail:network? exn-message]) (thunk) 'returned))))
       ch)
     (define waits
       (list (cons "read" (waiting (lambda () (read-byte in))))
             (cons "open-stream" (waiting (lambda () (let loop () (quic-connection-open-stream qc) (loop)))))
             (cons "accept-stream" (waiting (lambda () (quic-connection-accept-stream qc))))
             (cons "connect" (waiting (lambda ()
                                        ;; nobody answers at this port
                                        (define u ((quic-udp-open udp) #:family 4 #:ip lo4 #:port 0))
                                        (quic-connect cl "127.0.0.1" (udp-address-port ((udp-socket-local-address u)))
                                                      #:server-name "localhost" #:timeout 60))))
             (cons "wait" (waiting (lambda () (quic-connection-wait qc) (raise (exn:fail:network "closed" (current-continuation-marks))))))))
     (sleep 0.3)
     (custodian-shutdown-all c)
     (for ([w waits])
       (define r (sync/timeout 10 (cdr w)))
       (check-true (string? r) (format "~a: ~s" (car w) r)))
     (check-equal? (with-timeout 10 (quic-connection-error qc)) '(transport 1 "the endpoint's thread was killed"))
     (check-exn exn:fail:network? (lambda () (with-timeout 10 (write-bytes #"y" out))))
     (check-exn exn:fail:network?
                (lambda () (with-timeout 5 (quic-connect cl "127.0.0.1" port #:server-name "localhost" #:timeout 60))))
     (with-timeout 10 (close-output-port out) (close-input-port in) (quic-connection-close qc) (quic-endpoint-close cl))
     (quic-endpoint-close srv))

   (test-case "ECN and path MTU on loopback"
     (define srv (echo-server))
     (define cl (client))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" (udp-address-port (quic-endpoint-local-address srv)) #:server-name "localhost")))
     (with-timeout 30 (echo qc (random-data 200000)))
     (sleep 0.5)
     (define r (quic-endpoint-call cl (lambda () (conn-recovery (quic-connection-engine qc)))))
     (check-equal? (recovery-ecn-state r) 'capable "loopback keeps the marks")
     (check-equal? (recovery-max-datagram-size r) 1452 "loopback carries the configured maximum")
     (quic-endpoint-close cl)
     (quic-endpoint-close srv))])
