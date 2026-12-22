#lang racket/base
;; The event loop (README "H19"): net/http/transport/component/poll-set, server/component/loop, and
;; http-serve with #:event-loop. fast-test and server-test run their end-to-end tests through the
;; loop too; here is what only the loop has: which thread answers, moving in and out with input and
;; output left, many connections at once, descriptors used again, its timeouts and its stop.
;; Prints one datum with the counts at the end.

(require rackunit
         racket/tcp
         racket/list
         (only-in racket/port read-bytes-evt)
         net/http/transport/util/interface
         net/http/transport/component/poll-set
         net/http/server/component/loop
         net/http/server/component/clock
         net/http/server/util/loop
         net/http/server/util/config
         net/http/server/util/stats
         net/http-server)

;; ---- helpers

(define (connect srv) (define-values (in out) (tcp-connect "127.0.0.1" (http-server-port srv))) (cons in out))
(define (send! c bs) (write-bytes bs (cdr c)) (flush-output (cdr c)))
(define (close! c) (close-output-port (cdr c)) (close-input-port (car c)))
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
(define (note!) (hash-update! answered-by (current-thread) add1 0))
(define router
  (fast-router
   [GET "/echo/:x" (lambda (v out s e) (note!) (fast-respond! out v ok (subbytes (fast-request-bytes v) s e)))]
   [GET "/big" (lambda (v out) (note!) (fast-respond! out v ok big))]
   [GET "/boom" (lambda (v out) (error "failed"))]
   [GET "/raise" (lambda (v out) (raise 'not-an-exn))]
   [GET "/half" (lambda (v out) (fast-respond! out v ok #"half") #f)]
   [GET "/block" (lambda (v out) (sync/timeout 0.6 never-evt) (fast-respond! out v ok #"blocked"))]))
(define (serve after #:timeouts [timeouts default-http-timeouts] #:limits [limits default-http-limits]
               #:handler [handler (lambda (r) (http-response 200 '() "full"))] #:read-buffer [read-buffer 16384])
  (hash-clear! answered-by)
  (http-serve #:host "127.0.0.1" #:fast router #:event-loop after
              #:config (make-http-server-config #:timeouts timeouts #:limits limits #:log void #:read-buffer read-buffer)
              #:handler handler))
(define tests 0)
(define-syntax-rule (server-case name (srv arg ...) body ...)
  (test-case name
    (define srv (serve arg ...))
    (dynamic-wind void (lambda () body ... (void)) (lambda () (http-server-stop! srv #:grace 1)))
    (set! tests (add1 tests))))

;; ---- the poll set

(test-case "poll set: readiness, reading, removal, waiting"
  (define ps (make-tcp-http-poll-set))
  (check-true (http-poll-set? ps))
  (define poll! (http-poll-set-poll! ps))
  (define l (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define (pair) (define-values (ci co) (tcp-connect "127.0.0.1" port)) (define-values (si so) (tcp-accept l)) (list (cons ci co) (cons si so)))
  (define a (pair)) (define b (pair))
  (define ka ((http-poll-set-add! ps) (car (cadr a)))) (define kb ((http-poll-set-add! ps) (car (cadr b))))
  (define buf (make-bytes 10))
  (define wake? #f)
  (define evt ((http-poll-set-wait-evt ps) (lambda () wake?)))
  (check-true (and (fixnum? ka) (fixnum? kb) (not (= ka kb))))
  (check-equal? (poll!) 0)
  (check-false (sync/timeout 0.05 evt))
  (check-equal? ((http-poll-set-read! ps) ka buf) 0)
  (send! (car b) #"hello, more than ten")
  (check-equal? (sync/timeout 5 evt) 1)
  (check-equal? ((http-poll-set-ready ps) 0) kb)
  ;; what a read leaves is reported again
  (check-equal? ((http-poll-set-read! ps) kb buf) 10)
  (check-equal? buf #"hello, mor")
  (check-equal? (poll!) 1)
  (check-equal? ((http-poll-set-read! ps) kb buf) 10)
  (check-equal? (poll!) 0)
  (send! (car a) #"x") (send! (car b) #"y")
  (check-true (wait-until (lambda () (= 2 (poll!)))))
  (check-equal? (sort (list ((http-poll-set-ready ps) 0) ((http-poll-set-ready ps) 1)) <) (sort (list ka kb) <))
  ((http-poll-set-remove! ps) kb)
  (check-equal? (poll!) 1)
  (check-equal? ((http-poll-set-read! ps) ka buf) 1)
  ;; the port of a removed connection still reads
  (check-equal? (read-byte (car (cadr b))) (char->integer #\y))
  (close-output-port (cdr (car a)))
  (check-equal? (sync/timeout 5 evt) 1)
  (check-equal? ((http-poll-set-read! ps) ka buf) eof)
  ((http-poll-set-remove! ps) ka)
  (thread (lambda () (sync/timeout 0.1 never-evt) (set! wake? #t) ((http-poll-set-wake! ps))))
  (check-equal? (sync/timeout 5 evt) 0)
  ;; not a TCP port
  (check-false ((http-poll-set-add! ps) (open-input-bytes #"")))
  (tcp-close l)
  (set! tests (add1 tests)))

(test-case "arguments"
  (check-exn #rx"needs #:fast" (lambda () (http-serve #:event-loop #t)))
  (check-exn exn:fail:contract? (lambda () (http-serve #:fast router #:event-loop -1)))
  (set! tests (add1 tests)))

;; ---- moving in and out

(server-case "a connection enters the loop after that many fast requests in a row, not before; one thread serves all" (srv 5)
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

(server-case "a response that does not go out at once: complete for a slow reader, the others go on" (srv 0)
  (define slow (connect srv)) (define other (connect srv))
  (ask slow #"/echo/0") (ask other #"/echo/0")
  (send! slow (bytes-append (req #"/big") (req #"/echo/after")))
  (check-true (wait-until (lambda () (= 4 (stat srv http-stats-requests)))))
  (for ([k 50]) (check-equal? (ask other #"/echo/1") '(200 . #"1")))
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
  (check-true (wait-until (lambda () (= 1 (errors srv 'write-timeout)))))
  (check-true (wait-until (lambda () (= 0 (stat srv http-stats-active)))))
  (close! c))

;; ---- failures

(server-case "a router that raises: its connection ends with a 500, the others go on" (srv 0)
  (define cs (for/list ([k 20]) (define c (connect srv)) (ask c #"/echo/0") c))
  ;; all in one round: this thread does not wait between the writes
  (for ([c cs] [k (in-naturals)])
    (send! c (case (modulo k 4) [(0) (bytes-append (req #"/echo/x") (req #"/boom") (req #"/echo/y"))] [(1) (req #"/raise")] [else (req #"/echo/z")])))
  (for ([c cs] [k (in-naturals)])
    (define (failed) (check-equal? (response c) '(500 . #"")) (check-equal? (next-byte c) eof))
    (case (modulo k 4)
      [(0) (check-equal? (response c) '(200 . #"x")) (failed)]
      [(1) (failed)]
      [else (check-equal? (response c) '(200 . #"z")) (check-equal? (ask c #"/echo/1") '(200 . #"1"))]))
  (check-equal? (errors srv 'handler) 10)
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
  (check-closed 'late-out 1150 1600)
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

;; ---- the stop

(test-case "stop: idle connections close at once; a request that came before it is answered with close"
  (define srv (serve 0))
  (define cs (for/list ([k 100]) (define c (connect srv)) (ask c #"/echo/0") c))
  (define t0 (current-inexact-milliseconds))
  ;; the loop is in /block when the stop and the other requests come
  (send! (car cs) (req #"/block"))
  (sync/timeout 0.1 never-evt)
  (for ([c (take (cdr cs) 10)]) (send! c (req #"/echo/1")))
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 5))))
  (check-equal? (response (car cs)) '(200 . #"blocked"))
  (for ([c (take (cdr cs) 10)]) (check-equal? (response c) '(200 . #"full")))
  (for ([c cs]) (check-equal? (next-byte c) eof))
  (check-not-false (sync/timeout 5 stopper))
  (check-true (< (- (current-inexact-milliseconds) t0) 3000))
  (check-equal? (stat srv http-stats-active) 0)
  (for-each close! cs)
  (set! tests (add1 tests)))

;; the loop by itself: whether a connection that comes in around the stop is taken or refused, one
;; side ends it
(test-case "stop: every connection the loop took is given back"
  (define l (tcp-listen 0 50 #t "127.0.0.1"))
  (define-values (lh port rh rp) (tcp-addresses l #t))
  (define taken 0) (define released 0)
  (for ([k 40])
    (define-values (ci co) (tcp-connect "127.0.0.1" port))
    (define-values (si so) (tcp-accept l))
    (define stopped? (even? k))
    (define loop
      ((http-loop-maker-start (make-http-loop-maker make-tcp-http-poll-set #:after 0))
       (http-loop-host (make-http-server-config) (make-system-http-clock) router (lambda () stopped?) void void void void
                       (lambda (c) (set! released (add1 released))))))
    (when ((http-loop-enter! loop) (loop-conn (http-transport si so void void #f #f #f) #f 0 #f +inf.0))
      (set! taken (add1 taken)))
    (set! stopped? #t)
    (check-not-false (sync/timeout 5 ((http-loop-stop! loop))))
    (check-false ((http-loop-enter! loop) #f))
    (for-each close-input-port (list ci si)) (for-each close-output-port (list co so)))
  (check-true (> taken 0))
  (check-equal? released taken)
  (tcp-close l)
  (set! tests (add1 tests)))

(writeln (list 'loop-test (list 'cases tests) (list 'descriptors-above-255 (if wide? 'tested 'skipped))))
