#lang racket/base
;; The event loop (README "H19") and several in parallel threads ("H20"):
;; net/http/transport/component/poll-set, server/component/loop, and http-serve with #:event-loop and
;; #:loops. fast-test and server-test run their end-to-end tests through the
;; loop too; here is what only the loop has: which thread answers, moving in and out with input and
;; output left, many connections at once, descriptors used again, its timeouts and its stop. The
;; tests of a server run with one loop and with 3 in parallel threads, each over plain TCP and over
;; TLS ("H21"); what only TLS has is in loop-tls-test.
;; Prints one datum with the counts at the end.

(require rackunit
         racket/tcp
         racket/list
         racket/runtime-path
         openssl/rkttls
         (only-in racket/port read-bytes-evt)
         (only-in ffi/unsafe/atomic in-atomic-mode?)
         (only-in ffi/unsafe/port unsafe-port->socket)
         (only-in racket/future futures-enabled?)
         net/http/transport/component/tcp
         net/http/server/component/server
         net/http/transport/util/interface
         net/http/transport/component/poll-set
         net/http/transport/component/rkttls-engine
         net/http/server/component/loop
         net/http/server/component/clock
         net/http/server/util/loop
         net/http/server/util/config
         net/http/server/util/stats
         net/http-server)

;; ---- helpers

(define-runtime-path certs "certs")
(define (cert f) (path->string (build-path certs f)))
(define server-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
(define client-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("http/1.1")))
;; whether the servers and their clients use TLS
(define tls? (make-parameter #f))
(define (connect srv)
  (define-values (in out) (tcp-connect "127.0.0.1" (http-server-port srv)))
  (if (tls?) (connect-tls in out) (cons in out)))
;; The ports of the server's own TLS transport, for a client: one write is one record. (The ports of
;; rkttls-connect go through a pipe, which may cut a write in two.) A handshake that fails leaves the
;; TCP ports.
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
       (hash-set! abandons tls-in abandon)
       (cons tls-in tls-out)]
      [(eq? r 'want-output) (loop pending)]
      [(> (bytes-length pending) 0) (loop (subbytes pending (rkttls-engine-input! e pending)))]
      [else
       (define n (with-handlers ([exn:fail:network? (lambda (x) eof)]) (read-bytes-avail! buf in)))
       (if (eof-object? n) (cons in out) (loop (subbytes buf 0 n)))])))
(define abandons (make-weak-hasheq))
(define (send! c bs) (write-bytes bs (cdr c)) (flush-output (cdr c)))
(define (close! c)
  (define abandon (hash-ref abandons (car c) #f))
  (if abandon (abandon) (begin (close-output-port (cdr c)) (close-input-port (car c)))))
(define (req path [extra #""]) (bytes-append #"GET " path #" HTTP/1.1\r\nHost: h\r\n" extra #"\r\n"))

(define secs 5)
;; the next byte, eof, 'reset, or 'timeout
(define (next-byte c [wait secs])
  (if (sync/timeout wait (car c))
      (with-handlers ([exn:fail:network? (lambda (x) 'reset)]) (read-byte (car c)))
      'timeout))
;; one response with Content-Length: (cons status content), or what ended the input
(define (response c)
  (define head
    (let loop ([acc '()])
      (define b (next-byte c))
      (cond
        [(not (byte? b)) b]
        [(and (eqv? b 10) (pair? acc) (eqv? (car acc) 13) (pair? (cdr acc)) (eqv? (cadr acc) 10))
         (apply bytes (reverse (cons b acc)))]
        [else (loop (cons b acc))])))
  (cond
    [(bytes? head)
     (define n (string->number (bytes->string/latin-1 (cadr (regexp-match #rx#"Content-Length: ([0-9]+)" head)))))
     (define got (sync/timeout secs (read-bytes-evt n (car c))))
     (cons (string->number (bytes->string/latin-1 (subbytes head 9 12))) got)]
    [else head]))
(define (ask c path) (send! c (req path)) (response c))
(define (wait-until thunk)
  (define end (+ (current-inexact-milliseconds) (* 1000 secs)))
  (let loop () (or (thunk) (and (< (current-inexact-milliseconds) end) (begin (sync/timeout 0.01 never-evt) (loop))))))
(define (stat srv f) (f (http-server-stats srv)))
(define (errors srv kind) (hash-ref (stat srv http-stats-errors) kind 0))

(define big (let ([b (make-bytes 8000000)]) (for ([i (in-range (bytes-length b))]) (bytes-set! b i (bitwise-and (* i 7) 255))) b))
(define-response-head ok 200 ())
;; thread -> how many requests it answered
(define answered-by (make-hasheq))
;; only the thread itself changes its count
(define (note!) (hash-update! answered-by (current-thread) add1 0))
;; a value whose printing calls fail
(struct unprintable (fail) #:property prop:custom-write (lambda (v port mode) ((unprintable-fail v))))
;; what the router does for /do before it answers; how often it was asked for /declined
(define action void)
(define declined 0)
(define (escape) (abort-current-continuation (default-continuation-prompt-tag) void))
(define router
  (fast-router
   [GET "/echo/:x" (lambda (v out s e) (note!) (fast-respond! out v ok (subbytes (fast-request-bytes v) s e)))]
   [GET "/big" (lambda (v out) (note!) (fast-respond! out v ok big))]
   [GET "/boom" (lambda (v out) (error "failed"))]
   [GET "/raise" (lambda (v out) (raise 'not-an-exn))]
   [GET "/escape" (lambda (v out) (escape))]
   [GET "/unprintable" (lambda (v out) (raise (unprintable (lambda () (error "cannot print")))))]
   [GET "/unprintable-escape" (lambda (v out) (raise (unprintable escape)))]
   [GET "/half" (lambda (v out) (fast-respond! out v ok #"half") #f)]
   ;; declines after 5 ms of computing
   [GET "/late" (lambda (v out)
                  (define end (+ (current-inexact-milliseconds) 5))
                  (let on () (if (< (current-inexact-milliseconds) end) (on) #f)))]
   [GET "/do" (lambda (v out) (action) (fast-respond! out v ok #"done"))]
   [GET "/declined" (lambda (v out) (set! declined (add1 declined)) #f)]
   [GET "/block" (lambda (v out) (sync/timeout 0.6 never-evt) (fast-respond! out v ok #"blocked"))]))
;; the #:loops of the servers
(define loops (make-parameter #f))
(define (serve after #:timeouts [timeouts default-http-timeouts] #:limits [limits default-http-limits]
               #:handler [handler (lambda (r) (http-response 200 '() "full"))] #:read-buffer [read-buffer 16384]
               #:sweep-interval [sweep-interval 1] #:log [log void])
  (hash-clear! answered-by)
  (http-serve #:host "127.0.0.1" #:fast router #:event-loop after #:loops (loops) #:tls (and (tls?) server-tls)
              #:config (make-http-server-config #:timeouts timeouts #:limits limits #:log log #:read-buffer read-buffer
                                                #:sweep-interval sweep-interval)
              #:handler handler))
(define tests 0)
(define-syntax-rule (server-case/loops n name (srv arg ...) body ...)
  (test-case (if n (format "~a [~a loops]" name n) name)
    (parameterize ([loops n])
      (define srv (serve arg ...))
      (dynamic-wind void (lambda () body ... (void)) (lambda () (http-server-stop! srv #:grace 1))))
    (set! tests (add1 tests))))
(define-syntax-rule (server-case name rest ...)
  (for* ([t '(#f #t)] [n '(#f 3)])
    (parameterize ([tls? t]) (server-case/loops n (if t (string-append name " [TLS]") name) rest ...))))

;; ---- the poll set

(for ([parallel? '(#f #t)])
 (test-case (format "poll set: readiness, reading, removal, waiting~a" (if parallel? " [parallel]" ""))
  (define ps (make-tcp-http-poll-set #:parallel? parallel?))
  ;; everything but `key` in the kind of thread that the set is for; the checks are done here
  (define (there f) (thread-wait (thread f #:pool (and parallel? 'own) #:keep 'results)))
  (check-true (http-poll-set? ps))
  (define (poll!) (there (http-poll-set-poll! ps)))
  (define (ready i) (there (lambda () ((http-poll-set-ready ps) i))))
  (define (read! key buf) (there (lambda () ((http-poll-set-read! ps) key buf))))
  (define (add! in) (define key ((http-poll-set-key ps) in)) (and key (there (lambda () ((http-poll-set-add! ps) key))) key))
  (define (remove! key) (there (lambda () ((http-poll-set-remove! ps) key))))
  ;; a wait may end early with 0: until something is ready, wake? is true or ms are over
  (define (wait! ms)
    (define end (+ (current-inexact-milliseconds) ms))
    (there (lambda ()
             (let again ()
               (define left (- end (current-inexact-milliseconds)))
               (define n ((http-poll-set-wait! ps) (max 0 left) (lambda () wake?)))
               (if (and (= n 0) (not wake?) (> left 0)) (again) n)))))
  (define l (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define (pair) (define-values (ci co) (tcp-connect "127.0.0.1" port)) (define-values (si so) (tcp-accept l)) (list (cons ci co) (cons si so)))
  (define a (pair)) (define b (pair))
  (define ka (add! (car (cadr a)))) (define kb (add! (car (cadr b))))
  (define buf (make-bytes 10))
  (define wake? #f)
  (check-true (and (fixnum? ka) (fixnum? kb) (not (= ka kb))))
  (check-equal? (poll!) 0)
  ;; past the time that a parallel thread waits without the scheduler
  (check-equal? (wait! 250) 0)
  (check-equal? (read! ka buf) 0)
  (send! (car b) #"hello, more than ten")
  (check-equal? (wait! 5000) 1)
  (check-equal? (ready 0) kb)
  ;; what a read leaves is reported again
  (check-equal? (read! kb buf) 10)
  (check-equal? buf #"hello, mor")
  (check-equal? (poll!) 1)
  (check-equal? (read! kb buf) 10)
  (check-equal? (poll!) 0)
  (send! (car a) #"x") (send! (car b) #"y")
  (check-true (wait-until (lambda () (= 2 (poll!)))))
  (check-equal? (sort (list (ready 0) (ready 1)) <) (sort (list ka kb) <))
  (remove! kb)
  (check-equal? (poll!) 1)
  (check-equal? (read! ka buf) 1)
  ;; the port of a removed connection still reads
  (check-equal? (read-byte (car (cadr b))) (char->integer #\y))
  (close-output-port (cdr (car a)))
  (check-equal? (wait! 5000) 1)
  (check-equal? (read! ka buf) eof)
  (remove! ka)
  (thread (lambda () (sync/timeout 0.1 never-evt) (set! wake? #t) ((http-poll-set-wake! ps))))
  (define woken-at (current-inexact-milliseconds))
  (check-equal? (wait! 5000) 0)
  (check-true (< (- (current-inexact-milliseconds) woken-at) 1000))
  ;; a wake that comes before the wait is not lost
  ((http-poll-set-wake! ps))
  (check-equal? (wait! 5000) 0)
  ;; from a parallel thread, once the wait has gone to the scheduler, which has nothing else to do;
  ;; the waking thread goes on, because its end would make the scheduler look too
  (set! wake? #f)
  (define waker (thread #:pool 'own
                        (lambda ()
                          (define (spin ms) (define end (+ (current-inexact-milliseconds) ms)) (let on () (when (< (current-inexact-milliseconds) end) (on))))
                          (spin 400) (set! wake? #t) ((http-poll-set-wake! ps)) (spin 800))))
  (define slept-at (current-inexact-milliseconds))
  (check-equal? (wait! 5000) 0)
  (check-true (< 350 (- (current-inexact-milliseconds) slept-at) 900))
  (sync waker)
  ;; not a TCP port
  (check-false ((http-poll-set-key ps) (open-input-bytes #"")))
  (tcp-close l)
  (set! tests (add1 tests))))

;; The numbers of closed descriptors are used again at once: a wake! that still used them would end the
;; waits of the next set, or write into another file.
(test-case "poll set: wake! does nothing once the custodian of the set was shut down"
  (define early
    (for/list ([k 5])
      (define c (make-custodian))
      (define dead (parameterize ([current-custodian c]) (make-tcp-http-poll-set #:parallel? #t)))
      (custodian-shutdown-all c)
      (define c2 (make-custodian))
      (define next (parameterize ([current-custodian c2]) (make-tcp-http-poll-set #:parallel? #t)))
      ((http-poll-set-wake! dead))
      (define waited
        (thread-wait (thread #:pool 'own #:keep 'results
                             (lambda ()
                               (define t (current-inexact-milliseconds))
                               ((http-poll-set-wait! next) 80 (lambda () #f))
                               (- (current-inexact-milliseconds) t)))))
      (custodian-shutdown-all c2)
      waited))
  (check-true (> (apply min early) 60) (format "waits of 80 ms took ~a" early))
  (set! tests (add1 tests)))

(test-case "arguments"
  (check-exn #rx"needs #:fast" (lambda () (http-serve #:event-loop #t)))
  (check-exn exn:fail:contract? (lambda () (http-serve #:fast router #:event-loop -1)))
  (check-exn exn:fail:contract? (lambda () (http-serve #:fast router #:event-loop #t #:loops 0)))
  (check-exn #rx"needs #:event-loop" (lambda () (http-serve #:fast router #:loops 2)))
  (set! tests (add1 tests)))

;; ---- moving in and out

(server-case/loops #f "a connection enters the loop after that many fast requests in a row, not before; one thread serves all" (srv 5)
  (define a (connect srv)) (define b (connect srv))
  (for ([k 4]) (ask a #"/echo/a") (ask b #"/echo/b"))
  (check-equal? (sort (hash-values answered-by) <) '(4 4))
  ;; a request that goes the full way starts the count again
  (check-equal? (ask a #"/none") '(200 . #"full"))
  (for ([k 4]) (ask a #"/echo/a"))
  (check-equal? (sort (hash-values answered-by) <) '(4 8))
  (for ([k 11]) (ask a #"/echo/a") (ask b #"/echo/b"))
  ;; the fifth of each in its thread, then 10 of each in the loop's
  (check-equal? (sort (hash-values answered-by) <) '(5 9 20))
  ;; out and in again: a's next 5 in a new thread, the ones after that in the loop's
  (check-equal? (ask a #"/none") '(200 . #"full"))
  (for ([k 7]) (check-equal? (ask a #"/echo/again") '(200 . #"again")))
  (check-equal? (sort (hash-values answered-by) <) '(5 5 9 22))
  (check-equal? (stat srv http-stats-requests) (+ 8 1 4 22 1 7))
  (check-equal? (stat srv http-stats-responses) (stat srv http-stats-requests))
  (close! a) (close! b)
  (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active))))))

(server-case/loops 3 "connections take turns between the loops, and each stays in its loop" (srv 2)
  (define cs (for/list ([k 6]) (define c (connect srv)) (ask c #"/echo/0") (ask c #"/echo/0") c))
  (for* ([turn 10] [c cs]) (check-equal? (ask c #"/echo/1") '(200 . #"1")))
  ;; 6 connection threads with 2 requests each, 3 loops with 2 connections each
  (check-equal? (sort (hash-values answered-by) <) '(2 2 2 2 2 2 20 20 20))
  (check-equal? (stat srv http-stats-requests) 72)
  (for-each close! cs)
  (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active))))))

(server-case/loops 3 "a router that blocks stops only the connections of its loop" (srv 0)
  (define cs (for/list ([k 6]) (define c (connect srv)) (ask c #"/echo/0") c))
  (send! (car cs) (req #"/block"))
  (sync/timeout 0.1 never-evt)
  (define t0 (current-inexact-milliseconds))
  (for ([c (cdr cs)]) (send! c (req #"/echo/1")))
  (define times (map thread-wait
                     (for/list ([c (cdr cs)])
                       (thread (lambda () (check-equal? (response c) '(200 . #"1")) (- (current-inexact-milliseconds) t0))
                               #:keep 'results))))
  (check-equal? (length (filter (lambda (t) (< t 250)) times)) 4 (format "~a" times))
  (check-equal? (response (car cs)) '(200 . #"blocked"))
  (for-each close! cs))

;; a wait that missed its input or a new connection would last up to 100 ms with parallel loops
(server-case "waiting loops answer, and take connections, at once" (srv 0)
  (define c (connect srv))
  (ask c #"/echo/0")
  (define-syntax-rule (time-of e) (let ([t (current-inexact-milliseconds)]) e (- (current-inexact-milliseconds) t)))
  (define answers (time-of (for ([k 40]) (ask c #"/echo/1"))))
  (check-true (< answers 1000) (format "~a ms" answers))
  (define entries (time-of (for ([k 40]) (define d (connect srv)) (ask d #"/echo/1") (ask d #"/echo/2") (close! d))))
  (check-true (< entries 1000) (format "~a ms" entries))
  (close! c))

(server-case "a declined request takes what is behind it to the thread, in order; a declined response leaves nothing" (srv 0)
  (define c (connect srv))
  (ask c #"/echo/0")
  (send! c (bytes-append (req #"/echo/1") (req #"/half") (req #"/echo/2") (req #"/none") (subbytes (req #"/echo/3") 0 9)))
  (check-equal? (for/list ([k 4]) (response c)) '((200 . #"1") (200 . #"full") (200 . #"full") (200 . #"full")))
  (send! c (subbytes (req #"/echo/3") 9))
  (check-equal? (response c) '(200 . #"full"))
  (check-equal? (ask c #"/echo/4") '(200 . #"4"))
  (close! c))

;; the heads that a read cuts go the full way, whose answer is the same
(server-case "more requests at once than the buffer holds"
             (srv 0 #:handler (lambda (r) (http-response 200 '() (subbytes (http-request-path r) 6))))
  (define c (connect srv))
  (ask c #"/echo/0")
  (define n 3000)
  (define reader (thread (lambda () (for ([k n]) (check-equal? (response c) (cons 200 (string->bytes/utf-8 (number->string k))))))))
  (send! c (apply bytes-append (for/list ([k n]) (req (string->bytes/utf-8 (format "/echo/~a" k))))))
  (check-not-false (sync/timeout 20 reader))
  (check-equal? (stat srv http-stats-requests) (add1 n))
  (close! c))

(server-case "requests in the port's own buffer when the connection goes to the loop" (srv 20 #:read-buffer 1024)
  (define c (connect srv))
  ;; 64 requests of 64 bytes in one write: the port takes 4096 bytes into its buffer and gives 1024 at
  ;; a time, whole requests, and the connection goes to the loop after the second time
  (define (path k) (string->bytes/utf-8 (number->string (+ k (expt 10 31)))))
  (define requests (for/list ([k 64]) (req (bytes-append #"/echo/" (path k)))))
  (check-equal? (remove-duplicates (map bytes-length requests)) '(64))
  (send! c (apply bytes-append requests))
  (for ([k 64]) (check-equal? (response c) (cons 200 (path k))))
  (close! c))

(define release (make-semaphore 0))
(server-case "input that waits for a thread does not keep the loop busy"
             (srv 0 #:handler (lambda (r) (semaphore-wait release) (http-response 200 '() "released")))
  (define c (connect srv))
  (for ([turn 2])
    (ask c #"/echo/0")
    (send! c (req #"/none"))
    (sync/timeout 0.1 never-evt)
    (send! c (req #"/echo/1"))
    (define cpu (current-process-milliseconds))
    (sync/timeout 0.5 never-evt)
    (define used (- (current-process-milliseconds) cpu))
    (check-true (< used 250) (format "~a ms of CPU time in 500 ms" used))
    (semaphore-post release)
    (check-equal? (response c) '(200 . #"released"))
    (semaphore-post release)
    (check-equal? (car (response c)) 200))
  (close! c))

(server-case "loops with little to do use little time" (srv 0)
  (define c (connect srv))
  (ask c #"/echo/0")
  (define cpu (current-process-milliseconds #f))
  (define t0 (current-inexact-milliseconds))
  (for ([k 30]) (ask c #"/echo/1") (sync/timeout 0.02 never-evt))
  (define used (/ (- (current-process-milliseconds #f) cpu) (- (current-inexact-milliseconds) t0)))
  (check-true (< used 0.5) (format "~a of one processor" used))
  (close! c))

(server-case "a response that does not go out at once: complete for a slow reader, the others go on" (srv 0)
  (define slow (connect srv)) (define other (connect srv))
  (ask slow #"/echo/0") (ask other #"/echo/0")
  (send! slow (bytes-append (req #"/big") (req #"/echo/after")))
  ;; the request behind it waits until the peer has read
  (check-true (wait-until (lambda () (= 3 (stat srv http-stats-requests)))))
  (for ([k 50]) (check-equal? (ask other #"/echo/1") '(200 . #"1")))
  (check-equal? (stat srv http-stats-requests) 53)
  (define r (response slow))
  (check-equal? (car r) 200)
  (check-true (equal? (cdr r) big))
  (check-equal? (response slow) '(200 . #"after"))
  (check-equal? (ask slow #"/echo/1") '(200 . #"1"))
  (close! slow) (close! other))

(server-case "a peer that does not read: abandoned after the write timeout" (srv 0 #:timeouts (make-http-timeouts #:write 0.5))
  (define c (connect srv))
  (ask c #"/echo/0")
  (send! c (req #"/big"))
  ;; the TLS ports end the connection themselves, which the server does not count as this
  (unless (tls?) (check-true (wait-until (lambda () (= 1 (errors srv 'write-timeout))))))
  (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active)))))
  (close! c))

;; ---- failures

;; message -> how often it was logged; from one thread
(define messages (make-hash))
(server-case "a router that raises or escapes: its connection ends with a 500, the others go on"
    (srv 0 #:log (lambda (level message x) (hash-update! messages message add1 0)))
  (hash-clear! messages)
  (define cs (for/list ([k 20]) (define c (connect srv)) (ask c #"/echo/0") c))
  ;; all in one round: this thread does not wait between the writes
  (for ([c cs] [k (in-naturals)])
    (send! c (case (modulo k 4)
               [(0) (bytes-append (req #"/echo/x") (req (if (zero? (modulo k 8)) #"/boom" #"/escape")) (req #"/echo/y"))]
               [(1) (req (list-ref '(#"/raise" #"/escape" #"/unprintable" #"/unprintable-escape" #"/raise") (quotient k 4)))]
               [else (req #"/echo/z")])))
  (for ([c cs] [k (in-naturals)])
    (define (failed) (check-equal? (response c) '(500 . #"")) (check-equal? (next-byte c) eof))
    (case (modulo k 4)
      [(0) (check-equal? (response c) '(200 . #"x")) (failed)]
      [(1) (failed)]
      [else (check-equal? (response c) '(200 . #"z")) (check-equal? (ask c #"/echo/1") '(200 . #"1"))]))
  (check-equal? (errors srv 'handler) 10)
  (check-true (wait-until (lambda () (= 10 (apply + (hash-values messages))))))
  (check-equal? messages
                (make-hash '(("fast handler failed: failed" . 3)
                             ("fast handler failed: escaped to the default continuation prompt" . 3)
                             ("fast handler raised 'not-an-exn" . 2)
                             ("fast handler raised a value that cannot be printed" . 2))))
  (for-each close! cs)
  (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active))))))

(server-case "peers that go away: end of input, reset with responses not read" (srv 0)
  (define cs (for/list ([k 40]) (define c (connect srv)) (ask c #"/echo/0") c))
  (define keep (connect srv)) (ask keep #"/echo/0")
  (for ([c cs] [k (in-naturals)])
    ;; closing with input not read makes the kernel send a reset
    (when (odd? k) (send! c (bytes-append (req #"/echo/1") (req #"/echo/2"))) (sync (car c)) (send! c (req #"/echo/3")))
    (close! c))
  (check-true (wait-until (lambda () (= 1 (stat srv http-stats-active)))))
  (check-equal? (ask keep #"/echo/k") '(200 . #"k"))
  (close! keep))

;; The same as in the connection's own thread, whose end only that connection notices
(server-case "a router that shuts down the custodian of its connection, and returns or does not: the others go on"
             (srv 0 #:sweep-interval 0.1)
  (define others (for/list ([k 5]) (define c (connect srv)) (ask c #"/echo/0") c))
  (for ([returns? '(#t #f)])
    (set! action (lambda ()
                   (custodian-shutdown-all (current-custodian))
                   (unless returns? (sync/timeout 30 never-evt))))
    (define c (connect srv))
    (ask c #"/echo/0")
    (send! c (req #"/do"))
    (check-not-false (memv (next-byte c) (list eof 'reset)))
    (for ([c others]) (check-equal? (ask c #"/echo/1") '(200 . #"1")))
    (define new (connect srv))
    (check-equal? (ask new #"/echo/2") '(200 . #"2"))
    (close! c) (close! new)
    (check-true (wait-until (lambda () (= 5 (stat srv http-stats-active))))))
  (set! action void)
  (for-each close! others))

;; In the loop the current custodian does not manage the thread, so kill-thread raises: a 500
(server-case "a router that kills the current thread: its connection ends, the others go on" (srv 0)
  (define others (for/list ([k 3]) (define c (connect srv)) (ask c #"/echo/0") c))
  ;; whether the last call ran in a loop; in the connection's thread kill-thread ends it without a response
  (define in-loop? #f)
  (set! action (lambda ()
                 (with-handlers ([exn:fail:contract? (lambda (x) (set! in-loop? #t) (raise x))])
                   (kill-thread (current-thread)))))
  ;; a connection moves into the loop after its first response; a request sent before it is there is
  ;; answered in its thread, so then another try
  (define c
    (let try ([k 0])
      (define c (connect srv))
      (ask c #"/echo/0")
      (sync/timeout 0.05 never-evt)
      (set! in-loop? #f)
      (send! c (req #"/do"))
      (define r (response c))
      (cond
        [in-loop? (check-equal? (and (pair? r) (car r)) 500 (format "~s" r)) c]
        [else
         (check-not-false (memv r (list eof 'reset)) (format "~s" r))
         (cond
           [(< k 5) (close! c) (try (add1 k))]
           [else (fail "the request was never answered in the loop") c])])))
  (set! action void)
  (for ([c others]) (check-equal? (ask c #"/echo/1") '(200 . #"1")))
  (define new (connect srv))
  (check-equal? (ask new #"/echo/2") '(200 . #"2"))
  (close! c) (close! new)
  (for-each close! others))

(server-case "what a router makes belongs to its connection" (srv 0)
  (define made '())
  (define a (connect srv)) (define b (connect srv))
  (set! action (lambda () (set! made (cons (thread (lambda () (sync never-evt))) made))))
  (for ([c (list a b)])
    (ask c #"/echo/0")
    (check-equal? (ask c #"/do") '(200 . #"done")))
  (set! action void)
  (check-false (ormap thread-dead? made))
  (close! b)
  (check-true (wait-until (lambda () (thread-dead? (car made)))))
  (check-false (thread-dead? (cadr made)))
  (close! a)
  (check-true (wait-until (lambda () (thread-dead? (cadr made))))))

(let ([logged '()])
  (server-case "a loop whose thread is killed: its connections go on, and later in another loop"
               (srv 0 #:log (lambda (level message x) (set! logged (cons message logged))))
    (set! logged '())
    (define cs (for/list ([k 6]) (define c (connect srv)) (ask c #"/echo/0") c))
    ;; the threads that answer cs now
    (define (threads)
      (define ths '())
      (set! action (lambda () (set! ths (cons (current-thread) ths))))
      (for ([c cs]) (check-equal? (ask c #"/do") '(200 . #"done")))
      (set! action void)
      (remove-duplicates ths eq?))
    (define before (threads))
    (check-equal? (length before) (or (loops) 1))
    (for-each kill-thread before)
    (for ([c cs]) (check-equal? (ask c #"/echo/1") '(200 . #"1")))
    (define new (connect srv))
    (check-equal? (ask new #"/echo/2") '(200 . #"2"))
    (close! new)
    (check-true (wait-until (lambda () (sync/timeout 0.1 never-evt) (= (length (threads)) (or (loops) 1)))))
    (check-true (wait-until (lambda () (= (or (loops) 1) (length (filter (lambda (m) (regexp-match? #rx"was killed" m)) logged))))))
    (check-equal? (stat srv http-stats-active) 6)
    (for-each close! cs)
    (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active)))))))

(server-case "a request that the router declines: it is not asked again in the thread" (srv 0)
  (define c (connect srv))
  (for ([requests (list (list #"/declined") (list #"/echo/1" #"/declined" #"/echo/2") (list #"/declined" #"/declined"))]
        [answers '((#"full") (#"1" #"full" #"full") (#"full" #"full"))])
    (ask c #"/echo/0")
    (set! declined 0)
    (send! c (apply bytes-append (map req requests)))
    (check-equal? (for/list ([_ requests]) (cdr (response c))) answers)
    (check-equal? declined 1))
  (close! c))

(server-case "a thread killed while it counts or reads the counters: the others are not stopped" (srv 0)
  (define c (connect srv))
  (ask c #"/echo/0")
  (for ([k 100])
    (define t (thread (lambda () (let on () (stat srv http-stats-errors) (on)))))
    (sync/timeout (* 0.001 (modulo k 3)) never-evt)
    (kill-thread t))
  (check-not-false (sync/timeout secs (thread (lambda () (stat srv http-stats-errors)))))
  (define d (connect srv))
  (ask d #"/echo/0")
  (check-equal? (car (ask d #"/boom")) 500)
  (check-equal? (ask c #"/echo/1") '(200 . #"1"))
  (check-equal? (ask c #"/none") '(200 . #"full"))
  (close! c) (close! d))

;; ---- many connections

(server-case "600 connections, 100 at a time; descriptors used again; each gets its own answers" (srv 2)
  (define wrong 0) (define right 0)
  (define (client id)
    (for ([round 6])
      (define cs (for/list ([k 25]) (connect srv)))
      (for ([turn 6])
        (for ([c cs] [k (in-naturals)]) (send! c (req (string->bytes/utf-8 (format "/echo/~a-~a-~a-~a" id round k turn)))))
        (for ([c cs] [k (in-naturals)])
          (if (equal? (response c) (cons 200 (string->bytes/utf-8 (format "~a-~a-~a-~a" id round k turn))))
              (set! right (add1 right))
              (set! wrong (add1 wrong))))
        ;; half of them close in the middle; new ones take their descriptors
        (when (= turn 3)
          (set! cs (for/list ([c cs] [k (in-naturals)]) (cond [(even? k) (close! c) (connect srv)] [else c])))))
      (for-each close! cs)))
  (for-each thread-wait (for/list ([id 4]) (thread (lambda () (client id)))))
  (check-equal? (list right wrong) (list (* 4 6 25 6) 0))
  (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active))))))

;; server and clients are one process, so this takes two descriptors for each; the shell's limit may be
;; 256 (macOS)
(define (descriptors? n)
  (define c (make-custodian))
  (begin0 (with-handlers ([exn:fail? (lambda (x) #f)])
            (parameterize ([current-custodian c]) (for ([k n]) (open-input-file "/dev/null")))
            #t)
          (custodian-shutdown-all c)))
(define wide? (descriptors? 1400))
(when wide?
  (server-case "descriptors above 255, and a table that grows twice"
               (srv 1 #:limits (make-http-limits #:connections 700 #:connections-per-address 700))
    (define cs (for/list ([k 600]) (connect srv)))
    (for ([turn 3])
      (for ([c cs] [k (in-naturals)]) (send! c (req (string->bytes/utf-8 (format "/echo/~a-~a" k turn)))))
      (check-equal? (for/sum ([c cs] [k (in-naturals)])
                      (if (equal? (response c) (cons 200 (string->bytes/utf-8 (format "~a-~a" k turn)))) 0 1))
                    0))
    (for-each close! cs)
    (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active)))))))

(server-case "limits: the count per address goes down when a connection ends in the loop" (srv 0 #:limits (make-http-limits #:connections 3 #:connections-per-address 2))
  (for ([k 5])
    (define a (connect srv)) (define b (connect srv))
    (check-equal? (ask a #"/echo/a") '(200 . #"a"))
    (check-equal? (ask b #"/echo/b") '(200 . #"b"))
    (define refused (connect srv))
    (check-true (and (memq (next-byte refused) (list 'reset eof)) #t))
    (close! refused) (close! a) (close! b)
    (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active)))))))

;; ---- timeouts

(server-case "timeouts: idle from the last request, silent from the start, a head that does not end"
             (srv 0 #:timeouts (make-http-timeouts #:header 0.6 #:keep-alive 1.2))
  (define t0 (current-inexact-milliseconds))
  (define (closed-after c) (define e (next-byte c)) (list e (- (current-inexact-milliseconds) t0)))
  (define silent (connect srv)) (define idle (connect srv)) (define part (connect srv)) (define busy (connect srv))
  (define late-out (connect srv))
  (define results (make-hasheq))
  (define ths
    (list (thread (lambda () (hash-set! results 'silent (closed-after silent))))
          (thread (lambda () (ask idle #"/echo/1") (hash-set! results 'idle (closed-after idle))))
;; served in the loop, the rest of the response sent by a thread: idle like after any request
          (thread (lambda ()
                    (sync/timeout 0.1 never-evt) ; until it is in the loop
                    (send! late-out (req #"/big"))
                    (check-true (equal? (cdr (response late-out)) big))
                    (define t1 (- (current-inexact-milliseconds) t0))
                    (define r (closed-after late-out))
                    (hash-set! results 'late-out (list (car r) (- (cadr r) t1)))))
          (thread (lambda () (send! part #"GET /ec") (hash-set! results 'part (car (response part)))))
          (thread (lambda () (for ([k 5]) (check-equal? (ask busy #"/echo/1") '(200 . #"1")) (sync/timeout 0.4 never-evt))
                    (hash-set! results 'busy (closed-after busy))))))
  (for-each thread-wait ths)
  (define (check-closed name lo hi)
    (define r (hash-ref results name))
    (check-equal? (car r) eof (symbol->string name))
    (check-true (<= lo (cadr r) hi) (format "~a closed after ~a ms" name (cadr r))))
  (check-closed 'silent 590 950)
  (check-closed 'idle 1190 1550)
  ;; the peer sees the end of the response later than the server is done with it
  (check-closed 'late-out 1000 1600)
  (check-closed 'busy (+ 1600 1190) (+ 2000 1550))
  (check-equal? (hash-ref results 'part) 408)
  (check-equal? (errors srv 'idle-timeout) 4)
  (check-equal? (errors srv 'header-timeout) 1)
  (for-each close! (list silent idle part busy late-out)))

(server-case "a router that blocks past the timeouts: requests that came meanwhile are answered"
             (srv 0 #:timeouts (make-http-timeouts #:header 0.3 #:keep-alive 0.3))
  (define cs (for/list ([k 5]) (define c (connect srv)) (ask c #"/echo/0") c))
  (send! (car cs) (req #"/block"))
  (sync/timeout 0.1 never-evt)
  (for ([c (cdr cs)]) (send! c (req #"/echo/1")))
  (check-equal? (response (car cs)) '(200 . #"blocked"))
  (for ([c (cdr cs)]) (check-equal? (response c) '(200 . #"1")))
  ;; its idle time starts after the wait
  (check-equal? (ask (car cs) #"/echo/2") '(200 . #"2"))
  (for-each close! cs))

;; ---- the server's sweeps, and custodians that the application shuts down

(server-case "a connection in the loop, which has no thread, is not swept" (srv 0 #:sweep-interval 0.05)
  (define c (connect srv))
  (check-equal? (ask c #"/echo/1") '(200 . #"1"))
  (sync/timeout 0.4 never-evt)
  (check-equal? (stat srv http-stats-active) 1)
  (check-equal? (ask c #"/echo/2") '(200 . #"2"))
  (close! c))

;; The server takes one connection at a time, so d is accepted when c is gone, and gets c's
;; descriptor: d's client has its own already. c would time out in the loop while d is in a handler,
;; with a request not yet read.
(let ([cust #f] [go (make-semaphore 0)])
  (define (handler r)
    (case (http-request-path r)
      [(#"/custodian") (set! cust (current-custodian))]
      [(#"/wait") (sync/timeout 5 go)])
    (http-response 200 '() "full"))
  ;; plain TCP: the handshake of a TLS client would wait for the server to take its connection
  (for ([n '(#f 3)])
   (server-case/loops n "a connection whose custodian is shut down in the loop ends, and its descriptor's next owner loses nothing"
               (srv 0 #:sweep-interval 0.05 #:handler handler #:limits (make-http-limits #:connections 1)
                    #:timeouts (make-http-timeouts #:keep-alive 0.6))
    (define c (connect srv))
    (check-equal? (ask c #"/custodian") '(200 . #"full"))
    (check-equal? (ask c #"/echo/1") '(200 . #"1"))
    (define d (connect srv))
    (send! d (req #"/wait"))
    (sync/timeout 0.1 never-evt)
    (check-equal? (stat srv http-stats-accepted) 1)
    (custodian-shutdown-all cust)
    (check-true (and (memv (next-byte c) (list eof 'reset)) #t))
    ;; /wait has been read: with /echo/2 behind it in one read, a thread would answer both
    (check-true (wait-until (lambda () (= 3 (stat srv http-stats-requests)))))
    (check-equal? (stat srv http-stats-accepted) 2)
    (send! d (req #"/echo/2"))
    (sync/timeout 1.2 never-evt)
    (semaphore-post go)
    (check-equal? (response d) '(200 . #"full"))
    (check-equal? (response d) '(200 . #"2"))
    (check-equal? (stat srv http-stats-active) 1)
    (close! c) (close! d))))

;; Between the two another thread could close the connection, and a new one get its descriptor. In a
;; parallel loop that is still possible.
(test-case "the loop looks whether a connection is closed, and reads from its descriptor, in one step"
  (define modes '())
  (define (make-set #:parallel? parallel?)
    (define s (make-tcp-http-poll-set #:parallel? parallel?))
    (define (read! key buf)
      (set! modes (cons (in-atomic-mode?) modes))
      ((http-poll-set-read! s) key buf))
    (struct-copy http-poll-set s [read! read!]))
  (define srv (make-http-server (make-http-server-config #:log void) #:listener (make-tcp-http-listener #:host "127.0.0.1")
                                #:clock (make-system-http-clock) #:fast router
                                #:handler (lambda (r) (http-response 200 '() "full"))
                                #:loop (make-http-loop-maker make-set #:after 0)))
  (http-server-start! srv)
  (define c (connect srv))
  (for ([k 3]) (check-equal? (ask c #"/echo/1") '(200 . #"1")))
  (http-server-stop! srv #:grace 1)
  (close! c)
  (check-true (>= (length modes) 2))
  (check-false (memv #f modes))
  (set! tests (add1 tests)))

;; ---- the stop

(define-syntax-rule (stop-case name body ...)
  (for* ([t '(#f #t)] [n '(#f 3)])
    (test-case (string-append name (if n (format " [~a loops]" n) "") (if t " [TLS]" ""))
      (parameterize ([loops n] [tls? t]) body ...) (set! tests (add1 tests)))))

(stop-case "stop: idle connections close at once; a request that came before it is answered with close"
  (define srv (serve 0))
  (define cs (for/list ([k 100]) (define c (connect srv)) (ask c #"/echo/0") c))
  (define t0 (current-inexact-milliseconds))
  ;; the loop is in /block when the stop and the other requests come
  (send! (car cs) (req #"/block"))
  (sync/timeout 0.1 never-evt)
  ;; with several loops, connections of its loop: every third
  (define late (for/list ([c (cdr cs)] [k (in-naturals 1)] #:when (= 0 (modulo k (or (loops) 1)))) c))
  (for ([c (take late 10)]) (send! c (req #"/echo/1")))
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 5))))
  (check-equal? (response (car cs)) '(200 . #"blocked"))
  (for ([c (take late 10)]) (check-equal? (response c) '(200 . #"full")))
  (for ([c cs]) (check-equal? (next-byte c) eof))
  (check-not-false (sync/timeout 5 stopper))
  (check-true (< (- (current-inexact-milliseconds) t0) 3000))
  (check-equal? (stat srv http-stats-active) 0)
  (for-each close! cs))

(stop-case "a grace period that is already over: the stop is complete"
  (for ([grace '(-1 -0.001 0 +nan.0)])
    (define srv (serve 0 #:handler (lambda (r) (sync/timeout 30 never-evt) (http-response 200 '() "late"))))
    (define c (connect srv))
    (ask c #"/echo/0")
    (send! c (req #"/none"))
    (check-true (wait-until (lambda () (= 2 (stat srv http-stats-requests)))))
    (http-server-stop! srv #:grace grace)
    (check-equal? (stat srv http-stats-active) 0)
    (check-not-false (memv (next-byte c) (list eof 'reset)))
    (close! c)))

(stop-case "a custodian shutdown while the loops wait, and while they answer"
  (for ([busy? '(#f #t)])
    (define cust (make-custodian))
    (define srv (parameterize ([current-custodian cust]) (serve 0)))
    (define cs (for/list ([k 6]) (define c (connect srv)) (ask c #"/echo/0") c))
    (define clients
      (if busy?
          (for/list ([c cs])
            (thread (lambda ()
                      (with-handlers ([exn:fail? void])
                        (let again () (when (pair? (ask c #"/echo/1")) (again)))))))
          '()))
    (sync/timeout 0.3 never-evt)
    (define t0 (current-inexact-milliseconds))
    (custodian-shutdown-all cust)
    ;; a parallel thread can be stopped at its check-ins, 100 ms apart
    (check-true (< (- (current-inexact-milliseconds) t0) 1000))
    (for ([t clients]) (check-not-false (sync/timeout 5 t)))
    (unless busy? (for ([c cs]) (check-not-false (memq (next-byte c) (list eof 'reset)))))
    (for-each close! cs)))

;; count-requests! raises, which ends a loop; a step of the server raises, which ends nothing
(test-case "parallel loops: after one fails, or a step for it, the others go on"
  (define l (tcp-listen 0 50 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define stopped? #f) (define fail? #t) (define released 0) (define logged '())
  (define handed-off (make-semaphore 0))
  (define loop
    ((http-loop-maker-start (make-http-loop-maker make-tcp-http-poll-set #:after 0 #:loops 3))
     (http-loop-host (make-http-server-config) (make-system-http-clock) router (lambda () stopped?)
                     (lambda (n) (when fail? (set! fail? #f) (error "count failed")))
                     void (lambda (level message x) (set! logged (cons level logged)))
                     (lambda (c input output end?) (semaphore-post handed-off))
                     (lambda (c)
                       (set! released (add1 released))
                       (when stopped? (sync/timeout 0.05 never-evt))
                       (when (= released 1) (error "release failed"))))))
  (define cs (for/list ([k 14])
               (define-values (ci co) (tcp-connect "127.0.0.1" port))
               (define-values (si so) (tcp-accept l))
               (list (cons ci co) (http-transport si so void void #f #f #f #f))))
  (define (enter! c) ((http-loop-enter! loop) (loop-conn (cadr c) #f (current-parameterization) 0 #f +inf.0)))
  (check-true (enter! (car cs)))
  (send! (caar cs) (req #"/echo/1"))
  (check-true (wait-until (lambda () (= released 1))))
  (for ([c (cdr cs)]) (check-true (enter! c)))
  (for ([c (cdr cs)]) (check-equal? (ask (car c) #"/echo/2") '(200 . #"2")))
  (check-equal? released 1)
  ;; a step runs at once also when the scheduler sleeps, as it does by the time /late declines, and
  ;; the loop, which has just answered another request, then waits without the scheduler
  (define delays
    (for/list ([c (take (cdr cs) 5)])
      (sync/timeout 0.15 never-evt)
      (ask (car c) #"/echo/3")
      (define t0 (current-inexact-milliseconds))
      (send! (car c) (req #"/late"))
      (check-not-false (sync/timeout 5 handed-off))
      (- (current-inexact-milliseconds) t0)))
  (check-true (< (list-ref (sort delays <) 2) 50) (format "~a ms" delays))
  ;; the steps after the first pile up behind it, with the end of the outbox
  (set! stopped? #t)
  (check-not-false (sync/timeout 5 ((http-loop-stop! loop))))
  (check-equal? released 9)
  (check-equal? (sort logged symbol<?) '(error fatal))
  (tcp-close l)
  (set! tests (add1 tests)))

;; one connection makes count-requests! raise; the others of its loop have done nothing
(for ([n '(#f 3)])
 (test-case (format "a loop that fails gives its connections back, and another one takes connections~a" (if n " [3 loops]" ""))
  (define l (tcp-listen 0 50 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define stopped? #f) (define fail? #t) (define released '()) (define handed-off '()) (define logged '())
  (define loop
    ((http-loop-maker-start (make-http-loop-maker make-tcp-http-poll-set #:after 0 #:loops n))
     (http-loop-host (make-http-server-config #:loop-restart 0.2) (make-system-http-clock) router (lambda () stopped?)
                     (lambda (n) (when fail? (set! fail? #f) (error "count failed")))
                     void (lambda (level message x) (set! logged (cons message logged)))
                     (lambda (c input output end?) (set! handed-off (cons (list c input output end?) handed-off)))
                     (lambda (c) (set! released (cons c released))))))
  (define (make)
    (define-values (ci co) (tcp-connect "127.0.0.1" port))
    (define-values (si so) (tcp-accept l))
    (cons (cons ci co) (loop-conn (http-transport si so void void #f #f #f #f) #f (current-parameterization) 0 #f +inf.0)))
  (define count (* 3 (or n 1)))
  (define cs (for/list ([_ count]) (make)))
  (for ([c cs]) (check-true ((http-loop-enter! loop) (cdr c))))
  (sync/timeout 0.1 never-evt)
  (define t0 (current-inexact-milliseconds))
  (send! (caar cs) (req #"/echo/1"))
  (check-true (wait-until (lambda () (= 2 (length handed-off)))))
  (check-equal? released (list (cdar cs)))
  (for ([h handed-off]) (check-equal? (cdr h) '(#"" #"" #f)))
  (check-equal? (length logged) 1)
  (check-regexp-match #rx"failed: count failed" (car logged))
  ;; there is no other loop for 0.2 s; several loops are asked in turn
  (define later (make))
  (unless n (check-false ((http-loop-enter! loop) (cdr later))))
  (check-true (wait-until (lambda () ((http-loop-enter! loop) (cdr later)))))
  (unless n (check-true (<= 190 (- (current-inexact-milliseconds) t0))))
  (check-equal? (ask (car later) #"/echo/2") '(200 . #"2"))
  (set! stopped? #t)
  (check-not-false (sync/timeout 5 ((http-loop-stop! loop))))
  (check-equal? (+ (length released) (length handed-off)) (add1 count))
  (tcp-close l)
  (set! tests (add1 tests))))

;; the loop by itself: whether a connection that comes in around the stop is taken or refused, one
;; side ends it
(for ([n '(#f 3)])
 (test-case (if n (format "stop: every connection the loop took is given back [~a loops]" n) "stop: every connection the loop took is given back")
  (define l (tcp-listen 0 50 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define taken 0) (define released 0)
  (for ([k 40])
    (define-values (ci co) (tcp-connect "127.0.0.1" port))
    (define-values (si so) (tcp-accept l))
    (define stopped? (even? k))
    (define loop
      ((http-loop-maker-start (make-http-loop-maker make-tcp-http-poll-set #:after 0 #:loops n))
       (http-loop-host (make-http-server-config) (make-system-http-clock) router (lambda () stopped?) void void void void
                       (lambda (c) (set! released (add1 released))))))
    (when ((http-loop-enter! loop) (loop-conn (http-transport si so void void #f #f #f #f) #f (current-parameterization) 0 #f +inf.0))
      (set! taken (add1 taken)))
    (set! stopped? #t)
    (check-not-false (sync/timeout 5 ((http-loop-stop! loop))))
    (check-false ((http-loop-enter! loop) #f))
    (for-each close-input-port (list ci si)) (for-each close-output-port (list co so)))
  (check-true (> taken 0))
  (check-equal? released taken)
  (tcp-close l)
  (set! tests (add1 tests))))

;; A connection closes while it waits to enter, and a new one gets its descriptor and enters in the same
;; batch (the loop is busy meanwhile): the open one is served, only the closed one is released.
(test-case "a closed connection and one with its descriptor enter together: the open one stays"
  (define l (tcp-listen 0 50 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define stopped? #f) (define released '())
  (define loop
    ((http-loop-maker-start (make-http-loop-maker make-tcp-http-poll-set #:after 0))
     (http-loop-host (make-http-server-config) (make-system-http-clock) router (lambda () stopped?)
                     void void void void (lambda (c) (set! released (cons c released))))))
  ;; (list client loop-conn server-in server-out)
  (define (make)
    (define-values (ci co) (tcp-connect "127.0.0.1" port))
    (define-values (si so) (tcp-accept l))
    (list (cons ci co) (loop-conn (http-transport si so void void #f #f #f #f) #f (current-parameterization) 0 #f +inf.0) si so))
  (define inside (make-semaphore 0)) (define go (make-semaphore 0))
  (define c0 (make))
  (check-true ((http-loop-enter! loop) (cadr c0)))
  (set! action (lambda () (semaphore-post inside) (semaphore-wait go)))
  (send! (car c0) (req #"/do"))
  (check-not-false (sync/timeout 5 inside))
  (define c2 (make))
  (define fd2 (unsafe-port->socket (caddr c2)))
  (check-true ((http-loop-enter! loop) (cadr c2)))
  ;; c3's client first, so that its accept gets the descriptor freed, the lowest one free
  (define-values (ci3 co3) (tcp-connect "127.0.0.1" port))
  (close-input-port (caddr c2)) (close-output-port (cadddr c2))
  (define-values (si3 so3) (tcp-accept l))
  (define c3 (list (cons ci3 co3) (loop-conn (http-transport si3 so3 void void #f #f #f #f) #f (current-parameterization) 0 #f +inf.0)))
  (check-equal? (unsafe-port->socket si3) fd2)
  (check-true ((http-loop-enter! loop) (cadr c3)))
  (set! action void)
  (semaphore-post go)
  (check-equal? (response (car c0)) '(200 . #"done"))
  (check-equal? (ask (car c3) #"/echo/3") '(200 . #"3"))
  (check-equal? released (list (cadr c2)))
  (set! stopped? #t)
  (check-not-false (sync/timeout 5 ((http-loop-stop! loop))))
  (tcp-close l)
  (set! tests (add1 tests)))

;; check! is called here, not by a server. A router that shuts down the custodian of its connection
;; and still runs at one check goes on; at two checks in a row, the loop's thread is killed.
(for* ([n '(#f 3)] [checks '(1 2)])
 (test-case (format "a router on its closed connection, ~a check~a~a" checks (if (= checks 1) ": the loop goes on" "s: the loop ends")
                    (if n " [3 loops]" ""))
  (define l (tcp-listen 0 50 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define stopped? #f) (define released '()) (define handed-off '()) (define logged '())
  (define loop
    ((http-loop-maker-start (make-http-loop-maker make-tcp-http-poll-set #:after 0 #:loops n))
     (http-loop-host (make-http-server-config #:loop-restart 0.2) (make-system-http-clock) router (lambda () stopped?)
                     void void (lambda (level message x) (set! logged (cons message logged)))
                     (lambda (c input output end?) (set! handed-off (cons c handed-off)))
                     (lambda (c) (set! released (cons c released))))))
  ;; a connection with a custodian of its own, current in its parameterization
  (define (make)
    (define k (make-custodian))
    (define-values (ci co) (tcp-connect "127.0.0.1" port))
    (define-values (si so) (parameterize ([current-custodian k]) (tcp-accept l)))
    (cons (cons ci co)
          (loop-conn (http-transport si so void void #f #f #f #f) #f
                     (parameterize ([current-custodian k]) (current-parameterization)) 0 #f +inf.0)))
  (define others (for/list ([_ (or n 1)]) (make)))
  (for ([o others]) (check-true ((http-loop-enter! loop) (cdr o))))
  (define c (make))
  (check-true ((http-loop-enter! loop) (cdr c)))
  (for ([o others]) (check-equal? (ask (car o) #"/echo/0") '(200 . #"0")))
  (define inside (make-semaphore 0)) (define go (make-semaphore 0))
  (set! action (lambda ()
                 (custodian-shutdown-all (current-custodian))
                 (semaphore-post inside)
                 (semaphore-wait go)))
  (send! (car c) (req #"/do"))
  (check-not-false (sync/timeout 5 inside))
  (for ([_ checks]) ((http-loop-check! loop)))
  (set! action void)
  (semaphore-post go)
  (check-not-false (wait-until (lambda () (memq (cdr c) released))))
  (cond
    [(= checks 1)
     (for ([o others]) (check-equal? (ask (car o) #"/echo/1") '(200 . #"1")))
     (check-equal? handed-off '())
     (check-equal? logged '())]
    [else
     ;; the log comes after the connections are handed off
     (check-true (wait-until (lambda () (pair? logged))))
     (check-equal? logged '("the thread of an event loop was killed; its connections go on in threads"))
     ;; with 3 loops, only those in the loop of c
     (unless n (check-equal? (length handed-off) 1))
     (for ([o others] #:unless (memq (cdr o) handed-off))
       (check-equal? (ask (car o) #"/echo/1") '(200 . #"1")))])
  (set! stopped? #t)
  (check-not-false (sync/timeout 5 ((http-loop-stop! loop))))
  (tcp-close l)
  (set! tests (add1 tests))))

;; the second of two poll sets cannot be made
(when (futures-enabled?)
  (test-case "parallel loops: a poll set that cannot be made leaves nothing running"
    (define made 0)
    (define (make-set #:parallel? p)
      (set! made (add1 made))
      (if (= made 2) (error "no set") (make-tcp-http-poll-set #:parallel? p)))
    (define cu (make-custodian))
    (define r
      (parameterize ([current-custodian cu])
        (with-handlers ([exn:fail? exn-message])
          ((http-loop-maker-start (make-http-loop-maker make-set #:after 0 #:loops 2))
           (http-loop-host (make-http-server-config) (make-system-http-clock) router (lambda () #f)
                           void void void void void)))))
    (check-equal? r "no set")
    (define (live-threads k)
      (for/sum ([v (in-list (custodian-managed-list k (current-custodian)))])
        (cond
          [(thread? v) (if (thread-dead? v) 0 1)]
          [(custodian? v) (live-threads v)]
          [else 0])))
    (check-equal? (live-threads cu) 0)
    (custodian-shutdown-all cu)
    (set! tests (add1 tests))))

(writeln (list 'loop-test (list 'cases tests) (list 'descriptors-above-255 (if wide? 'tested 'skipped))))
