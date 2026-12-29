#lang racket/base
;; openssl/rkttls's engine API (contract C2) with two engines joined in memory, and the
;; rkttls-engine transport of net/http over TCP.
(require rackunit
         racket/runtime-path
         openssl/rkttls
         racket/tcp
         net/http-server
         net/http/server/component/server
         net/http/transport/util/interface
         net/http/transport/component/rkttls-engine)

(define-runtime-path here ".")
(define (cert f) (path->string (build-path here "certs" f)))

(define (server-ctx) (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
(define (client-ctx) (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("http/1.1")))

;; move all output of from into to; the number of bytes moved
(define (pump! from to)
  (define buf (make-bytes 4096))
  (let loop ([total 0])
    (define k (rkttls-engine-output! from buf))
    (cond
      [(zero? k) total]
      [else
       (let feed ([s 0])
         (when (< s k)
           (define n (rkttls-engine-input! to buf s k))
           (when (zero? n) (error 'pump! "the peer took nothing"))
           (feed (+ s n))))
       (loop (+ total k))])))

;; a client and a server engine with the handshake done
(define (connected-pair)
  (define c (rkttls-engine-client (client-ctx) #:server-name "localhost"))
  (define s (rkttls-engine-server (server-ctx)))
  (let loop ([rounds 0])
    (when (> rounds 20) (error 'connected-pair "no progress"))
    (define rc (rkttls-engine-handshake! c))
    (pump! c s)
    (define rs (rkttls-engine-handshake! s))
    (pump! s c)
    (unless (and (eq? rc 'done) (eq? rs 'done) (eq? (rkttls-engine-handshake! c) 'done))
      (loop (add1 rounds))))
  (values c s))

;; plaintext the engine has, read until it wants input; or the symbol it ends with
(define (read-all e)
  (define buf (make-bytes 100000))
  (let loop ([acc #""])
    (define r (rkttls-engine-read! e buf))
    (cond
      [(exact-positive-integer? r) (loop (bytes-append acc (subbytes buf 0 r)))]
      [(eq? r 'want-input) acc]
      [else (if (equal? acc #"") r (list acc r))])))

(define (write-all! e bs)
  (let loop ([s 0])
    (when (< s (bytes-length bs))
      (define r (rkttls-engine-write! e bs s))
      (loop (if (eq? r 'want-output) s (+ s r))))))

(test-case "engine: handshake, data both ways, ALPN, close_notify"
  (define-values (c s) (connected-pair))
  (check-equal? (hash-ref (rkttls-engine-info s) 'alpn) "http/1.1")
  (check-equal? (hash-ref (rkttls-engine-info c) 'alpn) "http/1.1")
  (write-all! c #"GET / HTTP/1.1\r\n\r\n")
  (pump! c s)
  (check-equal? (read-all s) #"GET / HTTP/1.1\r\n\r\n")
  ;; more than one record (16 KiB each) in one direction
  (define big (apply bytes-append (for/list ([i 5000]) (string->bytes/utf-8 (format "~a," i)))))
  (write-all! s big)
  (pump! s c)
  (check-equal? (read-all c) big)
  (rkttls-engine-shutdown! c)
  (pump! c s)
  (check-equal? (read-all s) 'close-notify)
  (check-equal? (hash-ref (rkttls-engine-info s) 'status) 'close-notify)
  (rkttls-engine-free! c)
  (rkttls-engine-free! s))

(test-case "engine: end of transport without close_notify reads as 'eof, then stays so"
  (define-values (c s) (connected-pair))
  (write-all! c #"partial")
  (pump! c s)
  (rkttls-engine-input-eof! s)
  (check-equal? (read-all s) (list #"partial" 'eof))
  (check-equal? (rkttls-engine-read! s (make-bytes 10)) 'eof)
  (check-equal? (rkttls-engine-read! s (make-bytes 10) 3 3) 0))

(test-case "engine: read and write within a range of the buffer"
  (define-values (c s) (connected-pair))
  (write-all! c #"..hello..")
  (rkttls-engine-write! c #"..hello.." 2 7)
  (pump! c s)
  (define dest (make-bytes 20 35))
  (check-equal? (rkttls-engine-read! s dest 5 14) 9)
  (check-equal? dest #"#####..hello..######")
  (check-equal? (rkttls-engine-read! s dest 1 20) 5)
  (check-equal? dest #"#hello.hello..######"))

(test-case "engine: a record that does not verify fails the connection"
  (define-values (c s) (connected-pair))
  (write-all! c #"hello")
  (define buf (make-bytes 4096))
  (define k (rkttls-engine-output! c buf))
  (bytes-set! buf (- k 1) (bitwise-xor 1 (bytes-ref buf (- k 1))))   ; the last byte of the tag
  (rkttls-engine-input! s buf 0 k)
  (check-exn exn:fail:rkttls? (lambda () (rkttls-engine-read! s (make-bytes 100))))
  (check-equal? (hash-ref (rkttls-engine-info s) 'status) 'error))

(test-case "engine: a handshake with a server the client does not trust fails"
  (define c (rkttls-engine-client (rkttls-client-context #:trust '()) #:server-name "localhost"))
  (define s (rkttls-engine-server (server-ctx)))
  (check-exn (lambda (e) (and (exn:fail:rkttls? e) (eq? (exn:fail:rkttls-code e) 'cert-untrusted)))
             (lambda ()
               (let loop ()
                 (rkttls-engine-handshake! c)
                 (pump! c s)
                 (rkttls-engine-handshake! s)
                 (pump! s c)
                 (loop)))))

(test-case "engine: argument checks; calls after free and after custodian shutdown"
  (define-values (c s) (connected-pair))
  (check-exn exn:fail:contract? (lambda () (rkttls-engine-read! s (make-bytes 4) 2 9)))
  (check-exn exn:fail:contract? (lambda () (rkttls-engine-write! 'x #"a")))
  (rkttls-engine-free! s)
  (check-exn (lambda (e) (and (exn:fail:rkttls? e) (eq? (exn:fail:rkttls-code e) 'freed)))
             (lambda () (rkttls-engine-read! s (make-bytes 4))))
  (define cust (make-custodian))
  (define e (parameterize ([current-custodian cust]) (rkttls-engine-server (server-ctx))))
  (custodian-shutdown-all cust)
  (check-exn (lambda (x) (and (exn:fail:rkttls? x) (eq? (exn:fail:rkttls-code x) 'shutdown)))
             (lambda () (rkttls-engine-handshake! e))))

;; ---- the transport, directly: a client engine driven here over TCP

;; thunk's result, or 'timeout after 5 s
(define (within thunk)
  (define ch (make-channel))
  (thread (lambda () (channel-put ch (with-handlers ([(lambda (x) #t) values]) (thunk)))))
  (or (sync/timeout 5 ch) 'timeout))

;; (values client cin cout transport): a TCP connection to an engine listener, the server's transport
;; made by the listener (its handshake runs in a thread). first (plaintext) leaves in the same TCP
;; write as the client's Finished.
(define (engine-connection first)
  (define l (make-rkttls-engine-http-listener (server-ctx) #:host "127.0.0.1"))
  (define-values (cin cout) (tcp-connect "127.0.0.1" (http-listener-port l)))
  (define pending (sync (http-listener-accept-evt l)))
  ((http-listener-close l))
  (define ch (make-channel))
  (thread (lambda () (channel-put ch ((http-pending-connection-start pending)))))
  (define c (rkttls-engine-client (client-ctx) #:server-name "localhost"))
  (define buf (make-bytes 65536))
  (define (send!)
    (let loop ([acc #""])
      (define k (rkttls-engine-output! c buf))
      (cond
        [(zero? k) (write-bytes acc cout) (flush-output cout)]
        [else (loop (bytes-append acc (subbytes buf 0 k)))])))
  (let loop ()
    (case (rkttls-engine-handshake! c)
      [(done) (void)]
      [(want-output) (send!) (loop)]
      [else (send!) (feed! c cin buf) (loop)]))
  (write-all! c first)
  (send!)
  (values c cin cout (sync/timeout 5 ch)))

;; one TCP read into the client engine; #f at the end of TCP
(define (feed! c cin buf)
  (define k (read-bytes-avail! buf cin))
  (cond
    [(eof-object? k) (rkttls-engine-input-eof! c) #f]
    [else
     (let loop ([s 0])
       (when (< s k) (loop (+ s (rkttls-engine-input! c buf s k)))))
     #t]))

;; plaintext the client reads until it has n bytes, or the symbol the connection ends with
(define (client-read c cin n)
  (define buf (make-bytes 65536))
  (let loop ([acc #""])
    (cond
      [(>= (bytes-length acc) n) acc]
      [else
       (define r (rkttls-engine-read! c buf))
       (cond
         [(exact-positive-integer? r) (loop (bytes-append acc (subbytes buf 0 r)))]
         [(eq? r 'want-input) (feed! c cin buf) (loop acc)]
         [else r])])))

(test-case "transport: bytes sent with the client's Finished; a reply; close_notify at the close"
  (define-values (c cin cout t) (engine-connection #"ping"))
  (check-equal? (hash-ref (http-transport-tls t) 'alpn) "http/1.1")
  (check-equal? (within (lambda () (read-bytes 4 (http-transport-in t)))) #"ping")
  (write-bytes #"pong" (http-transport-out t))
  (flush-output (http-transport-out t))
  (check-equal? (within (lambda () (client-read c cin 4))) #"pong")
  (define closed (thread (http-transport-close t)))
  (check-equal? (within (lambda () (client-read c cin 1))) 'close-notify)
  (close-output-port cout)
  (check-not-false (sync/timeout 5 closed))
  (rkttls-engine-free! c))

(test-case "transport: the client's TCP end without close_notify reads as eof"
  (define-values (c cin cout t) (engine-connection #"x"))
  (check-equal? (within (lambda () (read-bytes 1 (http-transport-in t)))) #"x")
  (close-output-port cout)
  (check-equal? (within (lambda () (read-bytes 1 (http-transport-in t)))) eof)
  ((http-transport-abandon t))
  (close-input-port cin)
  (rkttls-engine-free! c))

;; ---- the transport, through http-serve

(define (with-tls-server proc)
  (define srv (http-serve #:host "127.0.0.1" #:tls (server-ctx)
                          #:handler (lambda (req)
                                      (http-response 200 '() (port->bytes* (http-request-body req))))))
  (dynamic-wind void (lambda () (proc srv (http-server-port srv))) (lambda () (http-server-stop! srv #:grace 1))))

(define (port->bytes* in)
  (let loop ([acc #""])
    (define b (read-bytes 4096 in))
    (if (eof-object? b) acc (loop (bytes-append acc b)))))

;; the response's content, read by Content-Length
(define (exchange! in out req)
  (write-bytes req out)
  (flush-output out)
  (read-response in))

(define (read-response in)
  (let loop ([len 0])
    (define l (read-bytes-line in 'return-linefeed))
    (cond
      [(equal? l #"") (read-bytes len in)]
      [else (loop (let ([m (regexp-match #rx#"^Content-Length: ([0-9]+)$" l)])
                    (if m (string->number (bytes->string/utf-8 (cadr m))) len)))])))

;; the server's active connections drop to 0 within 3 s
(define (check-connections-end srv)
  (define deadline (+ (current-inexact-milliseconds) 3000))
  (let loop ()
    (define n (http-stats-active (http-server-stats srv)))
    (cond
      [(zero? n) (void)]
      [(> (current-inexact-milliseconds) deadline) (fail (format "~a connection(s) still active after 3 s" n))]
      [else (sleep 0.02) (loop)])))

(test-case "transport: keep-alive requests with content, then the connection ends after close_notify"
  ;; regression: rkttls_read answers RKTTLS_CLOSED (0) after close_notify; read as 'want-input, the
  ;; connection thread looped forever on TCP EOF
  (with-tls-server
   (lambda (srv port)
     (define-values (in out) (rkttls-connect "localhost" port #:context (client-ctx)))
     (for ([i 3])
       (define body (make-bytes (* i 20000) (+ 97 i)))
       (check-equal? (exchange! in out (bytes-append #"POST /e HTTP/1.1\r\nHost: localhost\r\nContent-Length: "
                                                     (string->bytes/utf-8 (number->string (bytes-length body)))
                                                     #"\r\n\r\n" body))
                     body))
     (close-output-port out)
     (close-input-port in)
     (check-connections-end srv))))

(test-case "transport: the connection ends when TCP ends without close_notify"
  (with-tls-server
   (lambda (srv port)
     (define-values (in out) (rkttls-connect "localhost" port #:context (client-ctx)))
     (check-equal? (exchange! in out #"POST /e HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nok") #"ok")
     (rkttls-abandon-port out)
     (close-input-port in)
     (check-connections-end srv))))

(test-case "transport: two requests in one TLS record are both answered"
  ;; the engine holds the second request's plaintext after the first read: the input's evt must
  ;; be ready without new TCP input
  (with-tls-server
   (lambda (srv port)
     (define-values (in out) (rkttls-connect "localhost" port #:context (client-ctx)))
     (write-bytes (bytes-append #"POST /e HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\na"
                                #"POST /e HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\nb")
                  out)
     (flush-output out)
     (define ch (make-channel))
     (thread (lambda () (channel-put ch (list (read-response in) (read-response in)))))
     (check-equal? (sync/timeout 5 ch) (list #"a" #"b"))
     (close-output-port out)
     (close-input-port in))))
