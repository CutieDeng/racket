#lang racket/base
;; The output a server holds for a peer that does not read, and what is in it (README, "待发送的输出"):
;; in a thread per connection, in the event loop and in 3 parallel loops, over TCP and TLS, on the full
;; way and in the fast lane:
;;  - a peer that sends requests and reads nothing gets no more of them answered than fit in the
;;    socket's buffers, pending-output and one response; when it reads it gets all of them, in order;
;;  - content is what it was when the handler returned, also when the handler uses the same bytes again
;;    for the next request, or changes them while the server waits for the peer;
;;  - the write timeout, and the write rate when there is one.
;; Prints one datum with the count at the end.
(require rackunit
         racket/port
         racket/tcp
         racket/runtime-path
         openssl/rkttls
         net/http/server/component/server
         net/http/server/component/clock
         net/http/server/util/config
         net/http/transport/component/rkttls-engine
         net/http-server)

(define-runtime-path certs "certs")
(define (cert f) (path->string (build-path certs f)))
(define server-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
(define client-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("http/1.1")))

(define secs 10)
(define tests 0)

;; ---- the client: ports that read from the socket only when they are read

(define (connect srv tls?)
  (define-values (in out) (tcp-connect "127.0.0.1" (http-server-port srv)))
  (if tls? (connect-tls in out) (values in out (lambda () (close-output-port out) (close-input-port in)))))

(define (connect-tls in out)
  (define e (rkttls-engine-client client-tls #:server-name "localhost"))
  (define buf (make-bytes 16384))
  (define (send-output!)
    (define k (rkttls-engine-output! e buf))
    (unless (zero? k) (write-bytes buf out 0 k) (flush-output out) (send-output!)))
  (let loop ([pending #""])
    (define r (rkttls-engine-handshake! e))
    (send-output!)
    (cond
      [(eq? r 'done)
       (define-values (tls-in tls-out finish abandon records) (rkttls-engine-ports e in out pending))
       (values tls-in tls-out abandon)]
      [(eq? r 'want-output) (loop pending)]
      [(> (bytes-length pending) 0) (loop (subbytes pending (rkttls-engine-input! e pending)))]
      [else
       (define n (read-bytes-avail! buf in))
       (loop (if (eof-object? n) (error "connection closed in the handshake") (subbytes buf 0 n)))])))

(define (send! out bs) (write-bytes bs out) (flush-output out))
(define (req path) (bytes-append #"GET " path #" HTTP/1.1\r\nHost: h\r\n\r\n"))

;; the content of one response with Content-Length, or what came instead of it
(define (response in)
  (define line (sync/timeout secs (read-bytes-line-evt in 'return-linefeed)))
  (cond
    [(not (bytes? line)) (or line 'timeout)]
    [else
     (define len
       (let loop ([len #f])
         (define l (sync/timeout secs (read-bytes-line-evt in 'return-linefeed)))
         (cond
           [(not (bytes? l)) #f]
           [(equal? l #"") len]
           [(regexp-match #rx#"^Content-Length: ([0-9]+)$" l)
            => (lambda (m) (loop (string->number (bytes->string/latin-1 (cadr m)))))]
           [else (loop len)])))
     (if len (sync/timeout secs (read-bytes-evt len in)) 'no-length)]))

;; the first value of (f) that does not change for 0.4 s
(define (settled f)
  (define end (+ (current-inexact-milliseconds) (* 1000 secs)))
  (let loop ([v (f)])
    (sync/timeout 0.4 never-evt)
    (define v2 (f))
    (if (or (equal? v v2) (> (current-inexact-milliseconds) end)) v2 (loop v2))))
(define (wait-until thunk)
  (define end (+ (current-inexact-milliseconds) (* 1000 secs)))
  (let loop () (or (thunk) (and (< (current-inexact-milliseconds) end) (begin (sync/timeout 0.01 never-evt) (loop))))))
(define (error-count srv kind) (hash-ref (http-stats-errors (http-server-stats srv)) kind 0))

;; ---- the servers

;; mode: 'thread, 'loop or 'loops
(define-syntax-rule (server-cases name (mode tls?) (srv arg ...) body ...)
  (for* ([tls? '(#f #t)] [mode '(thread loop loops)])
    (test-case (format "~a [~a~a]" name mode (if tls? ", TLS" ""))
      (define srv (http-serve #:host "127.0.0.1" #:tls (and tls? server-tls) #:event-loop (and (not (eq? mode 'thread)) 0)
                              #:loops (and (eq? mode 'loops) 3) arg ...))
      (dynamic-wind void (lambda () body ... (void)) (lambda () (http-server-stop! srv #:grace 0.5))))
    (set! tests (add1 tests))))

(define-response-head ok 200 ())

;; ---- a peer that does not read

(define count 300)
(define size 100000)
;; what the k-th request is answered with: made anew each time, so that kept responses would be seen in
;; the memory too
(define (content k) (make-bytes size (modulo k 251)))
;; An upper bound for what the kernel takes for one connection, both ends. A server without a bound
;; answers all requests, 30 MB.
(define kernel-bytes 12000000)

(define (check-bounded srv in out paths handled content-of)
  ;; the first alone, so that a connection for the loop is there, and a TLS engine is borrowed
  (send! out (req (car paths)))
  (check-equal? (response in) (content-of 0))
  (define rest (cdr paths))
  (send! out (apply bytes-append (map req rest)))
  (define before-reading (settled handled))
  (check-true (< before-reading (/ kernel-bytes size)) (format "~a requests answered" before-reading))
  (check-true (for/and ([p (in-list rest)] [k (in-naturals 1)]) (equal? (response in) (content-of k))))
  (check-equal? (handled) (length paths)))

(define answered 0)
(define (next-content) (begin0 (content answered) (set! answered (add1 answered))))
(server-cases "requests whose responses are not read: the fast lane" (mode tls?)
              (srv #:fast (fast-router [GET "/x" (lambda (v out) (fast-respond! out v ok (next-content)))])
                   ;; a head that comes in two reads goes the full way, with the requests after it
                   #:handler (lambda (r) (http-response 200 '() (next-content))))
  (set! answered 0)
  (define-values (in out close!) (connect srv tls?))
  (check-bounded srv in out (for/list ([k count]) #"/x") (lambda () (http-stats-requests (http-server-stats srv))) content)
  (close!))

(for ([kind '(bytes immutable port procedure)])
  (define handled 0)
  (server-cases (format "requests whose responses are not read: content as ~a" kind) (mode tls?)
                (srv #:fast (fast-router [GET "/none" (lambda (v out) #f)])
                     #:handler (lambda (r)
                                 (define k handled)
                                 (set! handled (add1 handled))
                                 (define c (content k))
                                 (case kind
                                   [(bytes) (http-response 200 '() c)]
                                   [(immutable) (http-response 200 '() (bytes->immutable-bytes c))]
                                   [(port) (http-response 200 '() (open-input-bytes c) #:length size)]
                                   [else (http-response 200 '() (lambda (send) (send c)) #:length size)])))
    (set! handled 0)
    (define-values (in out close!) (connect srv tls?))
    (check-bounded srv in out (for/list ([k count]) #"/y") (lambda () handled) content)
    (close!)))

(test-case "pending-output is configurable; responses below it still go out together"
  (for ([limit '(1000 40000)])
    (define writes '())
    (define-values (in-r in-w) (make-pipe))
    (define sink (make-output-port 'sink always-evt
                                   (lambda (bs s e non-block? breakable?)
                                     (unless (= s e) (set! writes (cons (- e s) writes)))
                                     (- e s))
                                   void))
    (write-bytes (apply bytes-append (for/list ([k 160]) (req #"/"))) in-w)
    (close-output-port in-w)
    (http-serve-connection in-r sink (lambda (r) (http-response 200 '() (make-bytes 400 65)))
                           #:config (make-http-server-config #:limits (make-http-limits #:pending-output limit))
                           #:clock (make-system-http-clock))
    (define one (/ (apply + writes) 160))
    ;; 16 requests are read at a time (pipeline), some 460 bytes each with their heads
    (check-true (< 400 one 600))
    (check-true (<= (apply max writes) (+ limit one)) (format "~a: ~a" limit writes))
    (check-true (>= (apply max writes) (min limit (* 15 one))) (format "~a: ~a" limit writes)))
  (set! tests (add1 tests)))

(server-cases "a pending-output that is no fixnum" (mode tls?)
              (srv #:limits (make-http-limits #:pending-output (expt 2 80))
                   #:handler (lambda (r) (http-response 200 '() #"full"))
                   #:fast (fast-router [GET "/x" (lambda (v out) (fast-respond! out v ok (make-bytes 100000 65)))]))
  (define-values (in out close!) (connect srv tls?))
  (for ([i 3])
    (send! out (bytes-append (req #"/x") (req #"/x")))
    (check-equal? (response in) (make-bytes 100000 65))
    (check-equal? (response in) (make-bytes 100000 65))
    (send! out (req #"/full"))
    (check-equal? (response in) #"full"))
  (check-equal? (http-stats-errors (http-server-stats srv)) (hasheq))
  (close!))

;; ---- content that changes after the handler returned it

(define (all-of b n) (for/and ([x (in-bytes b)]) (eqv? x n)))

(server-cases "content that the handler uses again for its next request" (mode tls?)
              (srv #:fast (fast-router [GET "/none" (lambda (v out) #f)])
                   #:routes (list (route 'GET "/:size"
                                         (let ([bufs (make-hash)] [k 0])
                                           (lambda (r params)
                                             (define n (string->number (hash-ref params 'size)))
                                             (define b (hash-ref! bufs n (lambda () (make-bytes n))))
                                             (set! k (add1 k))
                                             (bytes-fill! b k)
                                             (http-response 200 '() b))))))
  (define-values (in out close!) (connect srv tls?))
  (define sizes '(10 16383 16384 20000 100000 131072 200000 1000000))
  (define k 0)
  (for ([n sizes])
    (send! out (apply bytes-append (for/list ([i 4]) (req (string->bytes/utf-8 (format "/~a" n))))))
    (for ([i 4])
      (set! k (add1 k))
      (define b (response in))
      (check-true (and (bytes? b) (= (bytes-length b) n) (all-of b k)) (format "~a bytes, request ~a" n i))))
  (close!))

;; several times what the socket's buffers take, so that the server waits with most of it unsent
(define large 6000000)
(server-cases "content that changes while the server waits for the peer" (mode tls?)
              (srv #:fast (fast-router [GET "/none" (lambda (v out) #f)])
                   #:handler (lambda (r)
                               (define b (make-bytes large 1))
                               (thread (lambda () (sync/timeout 0.5 never-evt) (bytes-fill! b 2)))
                               (http-response 200 '() b)))
  (define-values (in out close!) (connect srv tls?))
  (send! out (req #"/x"))
  (sync/timeout 1.0 never-evt)
  (define b (response in))
  (check-true (and (bytes? b) (= (bytes-length b) large) (all-of b 1)))
  (close!))

;; ---- how fast the peer must read

;; reads a little at a time; -> how many bytes it got before the connection ended, or #t after `ms`
(define (read-slowly in piece pause ms)
  (define buf (make-bytes piece))
  (define end (+ (current-inexact-milliseconds) ms))
  (let loop ([got 0])
    (define n (if (sync/timeout 5 in) (with-handlers ([exn:fail:network? (lambda (x) eof)]) (read-bytes-avail! buf in)) eof))
    (cond
      [(eof-object? n) got]
      [(> (current-inexact-milliseconds) end) #t]
      [else (sync/timeout pause never-evt) (loop (+ got n))])))

;; With large socket buffers, a peer that reads 4 MB/s all the time lets the server's socket take more
;; only about every 0.5 s (measured on Linux), so the write timeout must be longer.
(define (serve-large rate)
  (http-serve #:host "127.0.0.1" #:timeouts (make-http-timeouts #:write 2 #:write-rate rate)
              #:handler (lambda (r) (http-response 200 '() (make-bytes 40000000 1)))))

(test-case "a write rate ends a connection whose peer takes a little all the time; a fast one is not touched"
  (define srv (serve-large 50000000))
  (define-values (in out close!) (connect srv #f))
  (send! out (req #"/"))
  ;; about 4 MB/s, never a pause of 2 s
  (define got (read-slowly in 200000 0.05 8000))
  (check-pred exact-integer? got)
  (check-true (wait-until (lambda () (= 1 (error-count srv 'write-rate)))))
  (check-equal? (error-count srv 'write-timeout) 0)
  (close!)
  (define-values (in2 out2 close2!) (connect srv #f))
  (send! out2 (req #"/"))
  (check-equal? (let ([b (response in2)]) (and (bytes? b) (bytes-length b))) 40000000)
  (check-equal? (error-count srv 'write-rate) 1)
  (close2!)
  (http-server-stop! srv #:grace 0)
  (set! tests (add1 tests)))

(test-case "without a write rate such a peer keeps its connection"
  (define srv (serve-large #f))
  (define-values (in out close!) (connect srv #f))
  (send! out (req #"/"))
  (check-equal? (read-slowly in 200000 0.05 5000) #t)
  (check-equal? (error-count srv 'write-timeout) 0)
  (close!)
  (http-server-stop! srv #:grace 0)
  (set! tests (add1 tests)))

(write (list 'output-test (list 'cases tests)))
(newline)
