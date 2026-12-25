#lang racket/base
;; TLS connections in the event loop (README "H21") and in threads of their own ("H22"), which both
;; borrow the TLS engine: what only TLS has. loop-test runs its server tests over TLS too. The client here is an engine over plain TCP ports, so that the tests choose
;; how records are cut and what is in them. Then the engine's lending in openssl/rkttls.
;; Prints one datum with the counts at the end.
(require rackunit
         racket/tcp
         racket/runtime-path
         openssl/rkttls
         net/http-server
         net/http/server/component/server
         net/http/server/component/clock
         net/http/server/util/config
         net/http/server/util/loop
         net/http/server/util/message
         net/http/transport/component/rkttls-engine
         (only-in net/http/transport/util/interface http-records-enter! http-records-leave! http-transport-in http-transport-out))

(define-runtime-path certs "certs")
(define (cert f) (path->string (build-path certs f)))
(define server-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
(define client-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("http/1.1")))

(define secs 5)
(define tests 0)

;; ---- the client

(struct client (e in out))
;; the engine's output so far
(define (output e)
  (define buf (make-bytes 65536))
  (let loop ([acc #""])
    (define k (rkttls-engine-output! e buf))
    (if (zero? k) acc (loop (bytes-append acc (subbytes buf 0 k))))))
;; ciphertext, bs plaintext
(define (seal e bs)
  (let loop ([s 0] [acc '()])
    (define k (if (< s (bytes-length bs)) (rkttls-engine-write! e bs s) 0))
    (cond
      [(eq? k 'want-output) (loop s (cons (output e) acc))]
      [(zero? k) (apply bytes-append (reverse (cons (output e) acc)))]
      [else (loop (+ s k) acc)])))
(define (send-raw! c bs) (write-bytes bs (client-out c)) (flush-output (client-out c)))
(define (send! c bs) (send-raw! c (seal (client-e c) bs)))
;; feeds what TCP has next; #f after secs without any
(define (receive! c)
  (define buf (make-bytes 16384))
  (and (sync/timeout secs (client-in c))
       (let ([n (with-handlers ([exn:fail:network? (lambda (x) eof)]) (read-bytes-avail! buf (client-in c)))])
         (if (eof-object? n)
             (rkttls-engine-input-eof! (client-e c))
             (let feed ([s 0]) (when (< s n) (feed (+ s (rkttls-engine-input! (client-e c) buf s n))))))
         #t)))
(define (connect srv [port (http-server-port srv)])
  (define-values (in out) (tcp-connect "127.0.0.1" port))
  (define c (client (rkttls-engine-client client-tls #:server-name "localhost") in out))
  (let loop ()
    (define r (rkttls-engine-handshake! (client-e c)))
    (send-raw! c (output (client-e c)))
    (when (eq? r 'want-input) (receive! c))
    (unless (eq? r 'done) (loop)))
  c)
(define (close! c) (close-output-port (client-out c)) (close-input-port (client-in c)) (rkttls-engine-free! (client-e c)))
;; the next piece of plaintext; 'close-notify, 'eof, 'timeout, or the alert the peer sent
(define (next c)
  (define buf (make-bytes 70000))
  (let loop ()
    (define r (with-handlers ([exn:fail:rkttls? (lambda (x) (list 'alert (exn:fail:rkttls-alert-received x)))])
                (rkttls-engine-read! (client-e c) buf)))
    (cond
      [(exact-integer? r) (subbytes buf 0 r)]
      [(eq? r 'want-input) (if (receive! c) (loop) 'timeout)]
      [(eq? r 'want-output) (send-raw! c (output (client-e c))) (loop)]
      [else r])))
;; the contents of n responses, or what came instead
(define (responses c n)
  ;; acc: bytes from the start of a response
  (let loop ([acc #""] [n n] [got '()])
    (define m (and (> n 0) (regexp-match-positions #rx#"Content-Length: ([0-9]+)\r\n\r\n" acc)))
    (define end (and m (+ (cdar m) (string->number (bytes->string/latin-1 (subbytes acc (caadr m) (cdadr m)))))))
    ;; acc and more input, at least up to end; or what came instead
    (define (more)
      (let on ([pieces (list acc)] [len (bytes-length acc)])
        (define p (next c))
        (cond
          [(not (bytes? p)) p]
          [(< (+ len (bytes-length p)) (or end 0)) (on (cons p pieces) (+ len (bytes-length p)))]
          [else (apply bytes-append (reverse (cons p pieces)))])))
    (cond
      [(zero? n) (reverse got)]
      [(and m (>= (bytes-length acc) end)) (loop (subbytes acc end) (sub1 n) (cons (subbytes acc (cdar m) end) got))]
      [else
       (define a (more))
       (if (bytes? a) (loop a n got) (reverse (cons a got)))])))

;; ---- the server

(define-response-head ok 200 ())
(define big (let ([b (make-bytes 3000000)]) (for ([i (in-range (bytes-length b))]) (bytes-set! b i (bitwise-and (* i 7) 255))) b))
;; thread -> how many requests it answered
(define answered-by (make-hasheq))
(define router
  (fast-router
   [GET "/echo/:x" (lambda (v out s e)
                     (hash-update! answered-by (current-thread) add1 0)
                     (fast-respond! out v ok (subbytes (fast-request-bytes v) s e)))]
   [GET "/big" (lambda (v out) (fast-respond! out v ok big))]
   [GET "/boom" (lambda (v out) (error "failed"))]))
(define (req path) (bytes-append #"GET " path #" HTTP/1.1\r\nHost: h\r\n\r\n"))
(define (threads) (hash-count answered-by))
(define gate (make-semaphore 0))   ; /gated answers after a post
(define-syntax-rule (server-case name (srv #:read-buffer read-buffer arg ...) body ...)
  (for ([n '(#f 3 threads)])
    (test-case (format "~a [~a]" name (case n [(#f) "one loop"] [(threads) "no loop"] [else (format "~a loops" n)]))
      (hash-clear! answered-by)
      (define srv (http-serve #:host "127.0.0.1" #:fast router #:event-loop (and (not (eq? n 'threads)) 0)
                              #:loops (and (number? n) n) #:tls server-tls
                              #:config (make-http-server-config #:log void #:read-buffer read-buffer arg ...)
                              #:handler (lambda (r)
                                          (when (equal? (http-request-path r) #"/gated") (sync/timeout secs gate))
                                          (http-response 200 '() (bytes-append #"full " (http-request-path r))))))
      (dynamic-wind void (lambda () body ... (void)) (lambda () (http-server-stop! srv #:grace 1))))
    (set! tests (add1 tests))))
(define (wait-until thunk)
  (define end (+ (current-inexact-milliseconds) (* 1000 secs)))
  (let loop () (or (thunk) (and (< (current-inexact-milliseconds) end) (begin (sync/timeout 0.01 never-evt) (loop))))))
(define (none-left? srv) (wait-until (lambda () (= 0 (http-stats-active (http-server-stats srv))))))

(server-case "a record cut anywhere stays in the loop until its end comes" (srv #:read-buffer 16384)
  (define c (connect srv))
  (send! c (req #"/echo/0"))
  (check-equal? (responses c 1) '(#"0"))
  (define before (threads))
  (for ([cut '(1 4 5 6 30 45)])
    (define r (seal (client-e c) (req #"/echo/cut")))
    (send-raw! c (subbytes r 0 cut))
    (sync/timeout 0.03 never-evt)
    (send-raw! c (subbytes r cut))
    (check-equal? (responses c 1) '(#"cut")))
  ;; one more thread at most: the loop's
  (check-true (<= (threads) (add1 before)))
  (check-equal? (hash-count answered-by) (threads))
  ;; the end of one record and the start of the next in one piece
  (define two (bytes-append (seal (client-e c) (req #"/echo/1")) (seal (client-e c) (req #"/echo/2"))))
  (send-raw! c (subbytes two 0 100))
  (check-equal? (responses c 1) '(#"1"))
  (send-raw! c (subbytes two 100))
  (check-equal? (responses c 1) '(#"2"))
  (check-true (<= (threads) (add1 before)))
  (close! c))

(server-case "a request head in two records" (srv #:read-buffer 16384)
  (define c (connect srv))
  (for ([k 3])
    (send! c (bytes-append (req #"/echo/a") (subbytes (req #"/echo/b") 0 12)))
    (check-equal? (responses c 1) '(#"a"))
    (send! c (subbytes (req #"/echo/b") 12))
    (check-equal? (responses c 1) '(#"full /echo/b")))
  (close! c))

;; a read takes 1024 bytes, so the engine holds most of a record, whose plaintext then comes at once,
;; more than the buffer of the thread that gets it
(server-case "one record with much more than a read, answered in the loop, or left at its first request" (srv #:read-buffer 1024)
  (define c (connect srv))
  (define (many first) (apply bytes-append (req first) (for/list ([k 250]) (req (string->bytes/utf-8 (format "/echo/~a" k))))))
  (send! c (req #"/echo/x"))
  (check-equal? (responses c 1) '(#"x"))
  (send! c (many #"/echo/first"))
  (check-equal? (responses c 251) (cons #"first" (for/list ([k 250]) (string->bytes/utf-8 (number->string k)))))
  (send! c (many #"/none"))
  (define got (responses c 251))
  (check-equal? (length got) 251)
  (check-equal? (car got) #"full /none")
  (check-true (for/and ([g (cdr got)] [k (in-naturals)])
                (and (member g (list (string->bytes/utf-8 (number->string k)) (string->bytes/utf-8 (format "full /echo/~a" k)))) #t)))
  (close! c))

(server-case "close_notify is answered with close_notify" (srv #:read-buffer 16384)
  (define c (connect srv))
  (send! c (req #"/echo/1"))
  (check-equal? (responses c 1) '(#"1"))
  (sync/timeout 0.05 never-evt)
  ;; behind a request, in one piece
  (define r (seal (client-e c) (req #"/echo/2")))
  (rkttls-engine-shutdown! (client-e c))
  (send-raw! c (bytes-append r (output (client-e c))))
  (check-equal? (responses c 2) '(#"2" close-notify))
  (check-not-false (none-left? srv))
  (close! c))

;; the thread has borrowed the engine before the loop takes the connection
(for ([n '(#f 3)])
  (test-case (format "from a thread that has the engine into the loop, or not when the peer has ended [~a]" n)
    (hash-clear! answered-by)
    (define slow (fast-router [GET "/slow" (lambda (v out)
                                             (hash-update! answered-by (current-thread) add1 0)
                                             (sync/timeout 0.2 never-evt)
                                             (fast-respond! out v ok #"slow"))]))
    (define srv (http-serve #:host "127.0.0.1" #:fast slow #:event-loop 3 #:loops n #:tls server-tls
                            #:handler (lambda (r) (http-response 200 '() "full"))))
    (define c (connect srv)) (define ends (connect srv))
    (for ([k 3])
      (send! c (req #"/slow")) (send! ends (req #"/slow"))
      ;; while the third request is being answered: the thread finds the end when it leaves for the loop
      (when (= k 2) (sync/timeout 0.1 never-evt) (rkttls-engine-shutdown! (client-e ends)) (send-raw! ends (output (client-e ends))))
      (check-equal? (responses c 1) '(#"slow"))
      (check-equal? (responses ends 1) '(#"slow")))
    (check-equal? (next ends) 'close-notify)
    (check-equal? (threads) 2)
    (send! c (req #"/slow"))
    (check-equal? (responses c 1) '(#"slow"))
    (check-equal? (threads) 3)
    (close! c) (close! ends)
    (http-server-stop! srv #:grace 1)
    (set! tests (add1 tests))))

;; a client that does not get it cannot tell the end from a cut connection (RFC 8446 section 6.1)
(server-case "the server ends connections in the loop with close_notify: idle, a router that raised, the stop"
             (srv #:read-buffer 16384 #:timeouts (make-http-timeouts #:keep-alive 0.6))
  (define idle (connect srv)) (define failed (connect srv))
  (for ([c (list idle failed)]) (send! c (req #"/echo/1")) (check-equal? (responses c 1) '(#"1")))
  (sync/timeout 0.05 never-evt)
  (send! failed (req #"/boom"))
  (check-equal? (responses failed 2) '(#"" close-notify))
  (check-equal? (next idle) 'close-notify)
  (check-equal? (hash-ref (http-stats-errors (http-server-stats srv)) 'idle-timeout 0) 1)
  (close! idle) (close! failed)
  (check-not-false (none-left? srv))
  (define cs (for/list ([k 20]) (define c (connect srv)) (send! c (req #"/echo/2")) (check-equal? (responses c 1) '(#"2")) c))
  (sync/timeout 0.05 never-evt)
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 5))))
  (for ([c cs]) (check-equal? (next c) 'close-notify) (close! c))
  (check-not-false (sync/timeout 5 stopper)))

(test-case "a connection that the loop does not take: ends with close_notify at a stop, otherwise stays in its thread"
 (for ([stop? '(#t #f)])
  (define asked 0)
  (define srv (make-http-server (make-http-server-config #:log void)
                                #:listener (make-rkttls-engine-http-listener server-tls #:host "127.0.0.1")
                                #:clock (make-system-http-clock) #:fast router
                                #:handler (lambda (r) (http-response 200 '() "full"))
                                #:loop (http-loop-maker 0 (lambda (host)
                                                            (http-loop (lambda (c)
                                                                         (set! asked (add1 asked))
                                                                         (when stop?
                                                                           (thread (lambda () (http-server-stop! srv #:grace 1)))
                                                                           (wait-until (http-loop-host-stopped? host)))
                                                                         #f)
                                                                       (lambda () always-evt)
                                                                       void)))))
  (http-server-start! srv)
  (define c (connect srv))
  (cond
    [stop? (check-equal? (next c) 'close-notify)]
    [else
     (for ([k 3])
       (send! c (req #"/echo/1"))
       (check-equal? (responses c 1) '(#"1"))
       (send! c (req #"/none"))
       (check-equal? (responses c 1) '(#"full")))])
  ;; before the first request, and then once after each
  (sync/timeout 0.05 never-evt)
  (check-true (<= 1 asked (if stop? 1 7)) (format "asked ~a times" asked))
  (close! c)
  (check-not-false (none-left? srv))
  (http-server-stop! srv #:grace 1))
 (set! tests (add1 tests)))

(server-case "a record that does not verify: an alert, and the connection ends; the others go on" (srv #:read-buffer 16384)
  (define c (connect srv)) (define other (connect srv))
  (for ([x (list c other)]) (send! x (req #"/echo/1")) (check-equal? (responses x 1) '(#"1")))
  (sync/timeout 0.05 never-evt)
  (define bad (seal (client-e c) (req #"/echo/2")))
  (define last (sub1 (bytes-length bad)))
  (bytes-set! bad last (bitwise-xor 1 (bytes-ref bad last)))
  (send-raw! c bad)
  (check-equal? (next c) '(alert 20))     ; bad_record_mac
  (send! other (req #"/echo/3"))
  (check-equal? (responses other 1) '(#"3"))
  (close! c) (close! other)
  (check-not-false (none-left? srv)))

(server-case "responses that do not go out at once, with requests behind them" (srv #:read-buffer 16384)
  (define c (connect srv))
  (send! c (req #"/echo/1"))
  (check-equal? (responses c 1) '(#"1"))
  (for ([k 2])
    (send! c (bytes-append (req #"/big") (req #"/echo/2") (req #"/none") (req #"/echo/3")))
    (sync/timeout 0.2 never-evt)
    (define got (responses c 4))
    (check-equal? (length got) 4)
    (check-true (equal? (car got) big))
    (check-equal? (cdr got) '(#"2" #"full /none" #"full /echo/3")))
  (close! c)
  (check-not-false (none-left? srv)))

(server-case "the rest of a response goes out before the next request is answered" (srv #:read-buffer 16384)
  (define c (connect srv))
  (send! c (req #"/echo/1"))
  (check-equal? (responses c 1) '(#"1"))
  (send! c (bytes-append (req #"/big") (req #"/gated")))
  (sync/timeout 0.2 never-evt)
  (define start (current-inexact-milliseconds))
  (check-true (equal? (responses c 1) (list big)))
  (check-true (< (- (current-inexact-milliseconds) start) (* 500 secs)))
  (semaphore-post gate)
  (check-equal? (responses c 1) '(#"full /gated"))
  (close! c)
  (check-not-false (none-left? srv)))

(test-case "engines in and out of loops: all are freed"
  (define before (rkttls-live-connection-count))
  (define srv (http-serve #:host "127.0.0.1" #:fast router #:event-loop 0 #:loops 2 #:tls server-tls #:handler (lambda (r) (http-response 200 '() "x"))))
  (define cs (for/list ([k 30]) (connect srv)))
  (for ([turn 3])
    (for ([c cs] [k (in-naturals)]) (send! c (req (if (= 0 (modulo (+ k turn) 3)) #"/none" #"/echo/1"))))
    (for ([c cs]) (check-equal? (length (responses c 1)) 1)))
  (for ([c cs] [k (in-naturals)] #:when (even? k)) (close! c))
  (check-not-false (wait-until (lambda () (= 15 (http-stats-active (http-server-stats srv))))))
  (http-server-stop! srv #:grace 1)
  (for ([c cs] [k (in-naturals)] #:when (odd? k)) (close! c))
  (check-equal? (rkttls-live-connection-count) before)
  (set! tests (add1 tests)))

(let ([cust #f])
  (for ([n '(#f 3)])
    (test-case (format "a connection whose custodian is shut down in the loop ends, its engine too [~a]" n)
      (define srv (http-serve #:host "127.0.0.1" #:fast router #:event-loop 0 #:loops n #:tls server-tls
                              #:config (make-http-server-config #:log void #:sweep-interval 0.05
                                                                #:timeouts (make-http-timeouts #:keep-alive 1))
                              #:handler (lambda (r) (set! cust (current-custodian)) (http-response 200 '() "full"))))
      (define c (connect srv)) (define other (connect srv))
      (send! other (req #"/echo/1")) (check-equal? (responses other 1) '(#"1"))
      (send! c (req #"/custodian")) (check-equal? (responses c 1) '(#"full"))
      (send! c (req #"/echo/1")) (check-equal? (responses c 1) '(#"1"))
      (sync/timeout 0.05 never-evt)
      (define live (rkttls-live-connection-count))
      (custodian-shutdown-all cust)
      (check-equal? (next c) 'eof)
      (check-not-false (wait-until (lambda () (= 1 (http-stats-active (http-server-stats srv))))))
      (send! other (req #"/echo/2")) (check-equal? (responses other 1) '(#"2"))
      ;; the loop has it until its idle timeout, if nothing makes it look earlier
      (check-not-false (wait-until (lambda () (< (rkttls-live-connection-count) live))))
      (close! c) (close! other)
      (http-server-stop! srv #:grace 1)
      (set! tests (add1 tests)))))

;; ---- in the connection's thread: what a loop leaves to it

(define (echo-body r) (http-response 200 '() (let ([in (http-request-body r)]) (define o (open-output-bytes)) (let loop () (define b (read-bytes 5000 in)) (unless (eof-object? b) (write-bytes b o) (loop))) (get-output-bytes o))))
(define-syntax-rule (thread-case name (srv handler arg ...) body ...)
  (test-case name
    (define srv (http-serve #:host "127.0.0.1" #:tls server-tls #:handler handler #:config (make-http-server-config #:log void arg ...)))
    (dynamic-wind void (lambda () body ... (void)) (lambda () (http-server-stop! srv #:grace 1)))
    (set! tests (add1 tests))))
(define (post path body) (bytes-append #"POST " path #" HTTP/1.1\r\nHost: h\r\nContent-Length: " (string->bytes/utf-8 (number->string (bytes-length body))) #"\r\n\r\n" body))
(define (warm! c) (for ([k 2]) (send! c (post #"/" #"warm")) (check-equal? (responses c 1) '(#"warm"))))

(thread-case "request content: in one piece, in pieces cut inside records, behind a head, with a request behind it" (srv echo-body)
  (define c (connect srv))
  (warm! c)
  (for ([n '(1 5000 16384 100000 700000)])
    (define body (subbytes big n (* 2 n)))
    (send! c (post #"/" body))
    (check-true (equal? (responses c 1) (list body)))
    (define sealed (seal (client-e c) (bytes-append (post #"/" body) (post #"/" #"next"))))
    (define cut (max 1 (quotient (bytes-length sealed) 3)))
    (for ([s (in-range 0 (bytes-length sealed) cut)])
      (send-raw! c (subbytes sealed s (min (bytes-length sealed) (+ s cut))))
      (sync/timeout 0.01 never-evt))
    (check-true (equal? (responses c 2) (list body #"next"))))
  (close! c)
  (check-not-false (none-left? srv)))

(let ([raised #f])
  (thread-case "a record that does not verify while the handler waits for content: the content is incomplete"
               (srv (lambda (r) (with-handlers ([void (lambda (x) (set! raised x) (raise x))]) (echo-body r))))
    (for ([warm? '(#f #t)])
      (set! raised #f)
      (define c (connect srv))
      (when warm? (warm! c))
      (define request (post #"/" (make-bytes 100 65)))
      (send! c (subbytes request 0 (- (bytes-length request) 50)))
      (sync/timeout 0.1 never-evt)
      (define bad (seal (client-e c) (make-bytes 50 65)))
      (bytes-set! bad (sub1 (bytes-length bad)) (bitwise-xor 1 (bytes-ref bad (sub1 (bytes-length bad)))))
      (send-raw! c bad)
      (check-equal? (next c) '(alert 20))
      (check-not-false (wait-until (lambda () raised)))
      (check-true (exn:fail:http? raised) (format "~s" raised))
      (check-equal? (list (exn:fail:http-status raised) (exn:fail:http-kind raised)) '(400 incomplete))
      (close! c)
      (check-not-false (none-left? srv)))))

(thread-case "Expect: 100-continue, and content that the handler waits for" (srv echo-body)
  (define c (connect srv))
  (warm! c)
  (send! c #"POST / HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 6\r\n\r\n")
  (check-regexp-match #rx#"^HTTP/1.1 100 " (next c))
  (send! c #"abc") (sync/timeout 0.05 never-evt) (send! c #"def")
  (check-equal? (responses c 1) '(#"abcdef"))
  (close! c))

(thread-case "an upgrade gets the ports, and what came behind its request"
             (srv (lambda (r)
                    (if (equal? (http-request-path r) #"/up")
                        (http-upgrade #:headers '((#"Upgrade" . #"x") (#"Connection" . #"Upgrade"))
                                      (lambda (t leftover)
                                        (define out (http-transport-out t))
                                        (write-bytes (bytes-append #"<" leftover) out)
                                        (let loop ()
                                          (define b (read-bytes 1 (http-transport-in t)))
                                          (unless (eof-object? b) (write-bytes b out) (loop)))
                                        (write-bytes #">" out)))
                        (echo-body r))))
  (define c (connect srv))
  (warm! c)
  (send! c #"GET /up HTTP/1.1\r\nHost: h\r\nConnection: Upgrade\r\nUpgrade: x\r\n\r\n12")
  (define (until rx acc) (if (regexp-match? rx acc) acc (let ([p (next c)]) (if (bytes? p) (until rx (bytes-append acc p)) (list acc p)))))
  (check-regexp-match #rx#"^HTTP/1.1 101 .*\r\n\r\n<12$" (until #rx#"<12$" #""))
  (send! c #"345")
  (check-equal? (until #rx#"345$" #"") #"345")
  (rkttls-engine-shutdown! (client-e c))
  (send-raw! c (output (client-e c)))
  (check-equal? (until #rx#">$" #"") #">")
  (check-equal? (next c) 'close-notify)
  (close! c)
  (check-not-false (none-left? srv)))

(thread-case "a peer that reads nothing: the write timeout" (srv (lambda (r) (if (equal? (http-request-path r) #"/big") (http-response 200 '() big) (echo-body r)))
                                                             #:timeouts (make-http-timeouts #:write 0.3))
  (define before (rkttls-live-connection-count))
  (define c (connect srv))
  (warm! c)
  (send! c (apply bytes-append (for/list ([k 10]) (req #"/big"))))
  (check-not-false (none-left? srv))
  (check-equal? (hash-ref (http-stats-errors (http-server-stats srv)) 'write-timeout 0) 1)
  (close! c)
  (check-not-false (wait-until (lambda () (collect-garbage 'minor) (<= (rkttls-live-connection-count) before)))))

(thread-case "half a request head: the header timeout" (srv echo-body #:timeouts (make-http-timeouts #:header 0.4))
  (define c (connect srv))
  (warm! c)
  (send! c #"GET / HTTP/1.1\r\nHo")
  (define answer (next c))
  (check-regexp-match #rx#"^HTTP/1.1 408 " answer)
  (check-equal? (next c) 'close-notify)
  (close! c)
  (check-not-false (none-left? srv)))

(thread-case "TCP ends without close_notify, between requests and inside one; the engines are freed" (srv echo-body)
  (define before (rkttls-live-connection-count))
  (for ([rest (list #"" #"POST / HTTP/1.1\r\nHost: h\r\nContent-Length: 10\r\n\r\nabc")])
    (define c (connect srv))
    (warm! c)
    (unless (equal? rest #"") (send! c rest))
    (sync/timeout 0.05 never-evt)
    (close! c)
    (check-not-false (none-left? srv)))
  (check-not-false (wait-until (lambda () (= before (rkttls-live-connection-count))))))

;; ---- lending, without a network

(define (connected-pair)
  (define c (rkttls-engine-client client-tls #:server-name "localhost"))
  (define s (rkttls-engine-server server-tls))
  (define (move! from to) (define o (output from)) (let feed ([k 0]) (when (< k (bytes-length o)) (feed (+ k (rkttls-engine-input! to o k))))))
  (let loop ()
    (define rc (rkttls-engine-handshake! c)) (move! c s)
    (define rs (rkttls-engine-handshake! s)) (move! s c)
    (unless (and (eq? rc 'done) (eq? rs 'done)) (loop)))
  (rkttls-engine-read! c (make-bytes 100))   ; takes the session tickets
  (values c s))
(define room (make-bytes rkttls-records-open-room))
(define (open! r bs)
  (define-values (k more?) (rkttls-records-open! r bs (bytes-length bs) room))
  (list (subbytes room 0 k) more?))
(define (raises code thunk) (check-equal? (with-handlers ([exn:fail:rkttls? exn:fail:rkttls-code]) (thunk)) code))

(test-case "lending: opens and seals, more than one record, grows the output; ends and failures leave to the engine"
  (define-values (c s) (connected-pair))
  (define r (rkttls-engine-lend! s))
  (check-exn #rx"lent" (lambda () (rkttls-engine-read! s room)))
  (check-exn #rx"lent" (lambda () (rkttls-engine-lend! s)))
  (define one (seal c #"hello"))
  (check-equal? (open! r (subbytes one 0 10)) '(#"" #f))
  (check-equal? (open! r (bytes-append (subbytes one 10) (seal c #"-more"))) '(#"hello-more" #f))
  (define text (subbytes big 0 600000))
  (define b (box #""))
  ;; behind what is in the box, which grows
  (define k0 (rkttls-records-seal! r text 0 100 b 0))
  (define k (rkttls-records-seal! r text 100 (bytes-length text) b k0))
  (check-true (< k0 200 600000 k))
  (check-exn exn:fail:contract? (lambda () (rkttls-records-seal! r text 0 1 b (add1 (bytes-length (unbox b))))))
  (let feed ([at 0] [got '()])
    (define n (rkttls-engine-read! c room))
    (cond
      [(exact-integer? n) (feed at (cons (subbytes room 0 n) got))]
      [(< at k) (feed (+ at (rkttls-engine-input! c (unbox b) at k)) got)]
      [else (check-true (equal? (apply bytes-append (reverse got)) text))]))
  (check-equal? (rkttls-records-seal! r #"" 0 0 b 0) 0)
  (check-exn exn:fail:contract? (lambda () (rkttls-records-open! r one (bytes-length one) (make-bytes 100))))
  (check-exn exn:fail:contract? (lambda () (rkttls-records-open! r (make-bytes 20000) 20000 room)))
  (define last (seal c #"last"))
  (rkttls-engine-shutdown! c)
  (check-equal? (open! r (bytes-append last (output c))) '(#"last" #t))
  (rkttls-engine-return! s r)
  (check-equal? (rkttls-engine-read! s room) 'close-notify)
  (check-exn exn:fail:contract? (lambda () (rkttls-records-open! r one 5 room)))
  (check-exn exn:fail:contract? (lambda () (rkttls-engine-return! s r)))
  (set! tests (add1 tests)))

;; what rkttls-records-open-room is for
(test-case "lending: a record held until its end, and those that follow it in one input"
  (define-values (c s) (connected-pair))
  (define r (rkttls-engine-lend! s))
  (define text (subbytes big 0 32400))
  (define one (seal c (subbytes text 0 16384)))
  (define cut (- (bytes-length one) 10))
  (check-true (> cut rkttls-records-input-limit))
  (check-equal? (open! r (subbytes one 0 16000)) '(#"" #f))
  (check-equal? (open! r (subbytes one 16000 cut)) '(#"" #f))
  (define all (bytes-append (subbytes one cut) (seal c (subbytes text 16384))))
  (check-true (<= (bytes-length all) rkttls-records-input-limit))
  (define got (open! r all))
  (check-equal? (bytes-length (car got)) (bytes-length text))
  (check-true (equal? got (list text #f)))
  (rkttls-engine-return! s r)
  (rkttls-engine-free! c) (rkttls-engine-free! s)
  (set! tests (add1 tests)))

(test-case "a transport with ciphertext not yet given to the engine does not lend it"
  (define-values (c s) (connected-pair))
  (define-values (in out) (values (open-input-bytes #"") (open-output-bytes)))
  (define (enter? pending)
    (define-values (i o finish abandon records) (rkttls-engine-ports s in out pending))
    (define entered? ((http-records-enter! records)))
    (when entered? ((http-records-leave! records) #""))
    (and entered? #t))
  (check-false (enter? (seal c #"x")))
  (check-true (enter? #""))
  (rkttls-engine-free! c) (rkttls-engine-free! s)
  (set! tests (add1 tests)))

(test-case "lending: freed, or its custodian shut down, while lent: freed at the return"
  (for ([end (list (lambda (e cust) (rkttls-engine-free! e)) (lambda (e cust) (custodian-shutdown-all cust)))] [code '(freed shutdown)])
    (define cust (make-custodian))
    (define-values (c s) (parameterize ([current-custodian cust]) (connected-pair)))
    (define r (rkttls-engine-lend! s))
    (define live (rkttls-live-connection-count))
    (end s cust)
    (define left (rkttls-live-connection-count))
    ;; still usable by the borrower
    (check-true (> (rkttls-records-seal! r #"abc" 0 3 (box #"") 0) 0))
    (rkttls-engine-return! s r)
    (check-equal? (rkttls-live-connection-count) (sub1 left))
    (raises code (lambda () (rkttls-engine-read! s room)))
    (raises code (lambda () (rkttls-engine-lend! s)))
    (rkttls-engine-free! c))
  (set! tests (add1 tests)))

(test-case "lending: an engine nobody has any more is freed"
  (define before (rkttls-live-connection-count))
  (for ([k 20])
    (define-values (c s) (connected-pair))
    (rkttls-engine-lend! s)
    (rkttls-engine-free! c))
  (check-not-false (wait-until (lambda () (collect-garbage) (<= (rkttls-live-connection-count) (+ before 1)))))
  (set! tests (add1 tests)))

(writeln (list 'loop-tls-test (list 'cases tests)))
