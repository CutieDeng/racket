#lang racket/base
;; The server: an accept loop over an http-listener, and a connection driver that runs the conn
;; engine over an http-transport, one thread per connection (README §7 item 5).
;;
;; Accept loop: at most `connections` connections at once (it stops accepting while full) and at most
;; `connections-per-address` from one peer address (more are closed at accept). Each connection gets
;; its own custodian, current while its ports, threads and handlers are made, and shut down when the
;; connection ends.
;;
;; How a connection ends: its thread shuts down the connection's custodian (which closes the socket if
;; the transport's close did not) and then gives up its place in the limits, also when the handler or
;; the driver raises something nobody catches. A killed thread does neither (kill-thread runs no
;; dynamic-wind post thunk); the accept loop looks for dead threads every `sweep-interval` seconds and
;; does it for them, and http-server-stop! does it for the connections it cuts off. The open
;; connections are one immutable value in a box, replaced with box-cas!, so that a thread killed in
;; the middle leaves neither a lock held nor half an update, and giving up a place twice is harmless.
;; The connection's thread belongs to the connection's custodian (its handler may kill it, or shut
;; that custodian down); for the cleanup it gets the server's custodian too, to outlive the shutdown.
;;
;; Connection driver: the handler runs in the connection's thread. The request content is an input
;; port that, when it has no bytes, returns an event (custom ports may not block) that reads the
;; transport and feeds the engine; its first read sends 100 Continue when the request asks for it.
;; Responses are written with write-bytes-avail-evt under the write timeout; a peer that reads
;; nothing for that long gets its connection abandoned. When pipelined requests are already waiting,
;; a response stays in the output buffer and goes out with the next ones (README §7 item 3).
;;
;; Stop: http-server-stop! stops accepting, lets every connection finish the requests it has (each
;; answers with Connection: close and closes), and after the grace period shuts down the rest.

(require "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "../../message/util/status.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/limits.rkt"
         "../../conn/util/config.rkt"
         "../../conn/util/conn.rkt"
         "../../transport/util/interface.rkt"
         "../util/config.rkt"
         "../util/message.rkt"
         "../util/stats.rkt")

(provide make-http-server
         http-server?
         http-server-start!
         http-server-stop!
         http-server-stats
         http-server-port
         http-serve-connection)

(define-logger http-server)

;; ---- counters

(struct counters (accepted rejected handshake requests responses errors lock))

(define (make-counters)
  (counters (box 0) (box 0) (box 0) (box 0) (box 0) (make-hasheq) (make-semaphore 1)))

(define (add! b d)
  (let loop ()
    (define v (unbox b))
    (unless (box-cas! b v (+ v d)) (loop))))

(define (count-error! cs kind)
  (call-with-semaphore (counters-lock cs) (lambda () (hash-update! (counters-errors cs) kind add1 0))))

(define (snapshot cs active)
  (http-stats (unbox (counters-accepted cs)) active (unbox (counters-rejected cs))
                     (unbox (counters-handshake cs)) (unbox (counters-requests cs)) (unbox (counters-responses cs))
                     (call-with-semaphore (counters-lock cs)
                                          (lambda () (for/hasheq ([(k v) (in-hash (counters-errors cs))]) (values k v))))))

;; what every connection of a server shares
(struct ctx (config handler clock counters stop-evt))

(define (log! c level message e)
  (define f (http-server-config-log (ctx-config c)))
  (if f
      (f level message e)
      (log-message http-server-logger level 'http-server message e)))

;; what application code may raise and the server handles: anything but a break, which ends the
;; connection
(define (not-break? x) (not (exn:break? x)))

(define (log-raised! c message x)
  (if (exn? x)
      (log! c 'error message x)
      (log! c 'error (format "~a: raised ~e" message x) #f)))

;; ---- the server

;; open: box of an open-set; room: posted when a connection ends while the server is at its limit
(struct http-server (config listener handler clock owner cust stop-sema counters open room
                            [accept-thread #:mutable]))

;; an accepted connection; thread: #f until it is made
(struct connection (host cust [thread #:mutable]))

;; connections: immutable hasheq connection -> #t; per-address: immutable hash host -> how many of them
(struct open-set (connections per-address))

(define (open-connections srv) (open-set-connections (unbox (http-server-open srv))))
(define (open-count srv) (hash-count (open-connections srv)))

(define (connection-limits srv)
  (http-conn-config-limits (http-server-config-conn (http-server-config srv))))

;; k takes its place among the open connections; #f when its address has `limit` of them already
(define (claim! srv k limit)
  (define b (http-server-open srv))
  (define host (connection-host k))
  (let loop ()
    (define s (unbox b))
    (define n (hash-ref (open-set-per-address s) host 0))
    (cond
      [(>= n limit) #f]
      [(box-cas! b s (open-set (hash-set (open-set-connections s) k #t)
                               (hash-set (open-set-per-address s) host (add1 n))))
       #t]
      [else (loop)])))

;; k gives up its place; nothing when it has none
(define (release! srv k)
  (define b (http-server-open srv))
  (define host (connection-host k))
  (let loop ()
    (define s (unbox b))
    (define conns (open-set-connections s))
    (when (hash-ref conns k #f)
      (define m (open-set-per-address s))
      (define n (sub1 (hash-ref m host)))
      (cond
        [(box-cas! b s (open-set (hash-remove conns k) (if (zero? n) (hash-remove m host) (hash-set m host n))))
         (when (>= (hash-count conns) (http-limits-connections (connection-limits srv)))
           (semaphore-post (http-server-room srv)))]
        [else (loop)]))))

;; end a connection: close all it has, then give up its place (in this order: a thread killed between
;; the two is found by the next sweep)
(define (end-connection! srv k)
  (custodian-shutdown-all (connection-cust k))
  (release! srv k))

;; end the connections whose thread was killed
(define (sweep! srv)
  (for ([k (in-hash-keys (open-connections srv))])
    (define th (connection-thread k))
    (when (and th (thread-dead? th)) (end-connection! srv k))))

(define (make-http-server config #:listener listener #:handler handler #:clock clock)
  (unless (http-server-config? config) (raise-argument-error 'make-http-server "http-server-config?" config))
  (unless (http-listener? listener) (raise-argument-error 'make-http-server "http-listener?" listener))
  (unless (procedure-arity-includes? handler 1) (raise-argument-error 'make-http-server "(-> http-request? any)" handler))
  (unless (http-clock? clock) (raise-argument-error 'make-http-server "http-clock?" clock))
  (http-server config listener handler clock (current-custodian) (make-custodian) (make-semaphore 0) (make-counters)
               (box (open-set (hasheq) (hash))) (make-semaphore 0) #f))

(define (http-server-port srv) (http-listener-port (http-server-listener srv)))
(define (http-server-stats srv) (snapshot (http-server-counters srv) (open-count srv)))

(define (http-server-start! srv)
  (when (http-server-accept-thread srv) (raise-arguments-error 'http-server-start! "already started"))
  (define c (ctx (http-server-config srv) (http-server-handler srv) (http-server-clock srv) (http-server-counters srv)
                 (semaphore-peek-evt (http-server-stop-sema srv))))
  (set-http-server-accept-thread! srv (parameterize ([current-custodian (http-server-cust srv)])
                                        (thread (lambda () (accept-loop srv c))))))

;; grace: seconds the open connections get to finish
;; Runs in a thread of the custodian the server was made under, and waits for it: a thread that a
;; handler made ends with its connection, which must not leave the server half stopped. For the same
;; reason a break ends only the wait. What stop! raises is raised here.
(define (http-server-stop! srv #:grace [grace 5])
  (unless (real? grace) (raise-argument-error 'http-server-stop! "real?" grace))
  (define failed (box #f))              ; or a list of the raised value
  (define th
    (with-handlers ([exn:fail? (lambda (e) #f)]) ; the owner is shut down: all threads have ended
      (parameterize ([current-custodian (http-server-owner srv)])
        (thread (lambda ()
                  (with-handlers ([not-break? (lambda (e) (set-box! failed (list e)))])
                    (stop! srv grace)))))))
  (cond
    [th
     (thread-wait th)
     (when (unbox failed) (raise (car (unbox failed))))
     ;; the owner was shut down meanwhile, which ends the thread and the connections
     (when (custodian-shut-down? (http-server-cust srv)) (release-all! srv))]
    [else (stop! srv grace)]))

(define (release-all! srv)
  (for ([k (in-hash-keys (open-connections srv))]) (release! srv k)))

(define (stop! srv grace)
  (semaphore-post (http-server-stop-sema srv))
  (define at (http-server-accept-thread srv))
  (when at (sync/timeout 2 (thread-dead-evt at)))
  (with-handlers ([exn:fail? void]) ((http-listener-close (http-server-listener srv))))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 grace)))
  ;; wait for each thread, sweeping as the accept loop did
  (define interval (http-server-config-sweep-interval (http-server-config srv)))
  (for/fold ([swept (current-inexact-milliseconds)]) ([k (in-hash-keys (open-connections srv))])
    (define th (connection-thread k))
    (let loop ([swept swept])
      (define t (current-inexact-milliseconds))
      (define due? (>= (- t swept) (* 1000 interval)))
      (when due? (sweep! srv))
      (define last (if due? t swept))
      (define left (/ (- deadline t) 1000.0))
      (if (or (not th) (sync/timeout (max 0 (min left interval)) (thread-dead-evt th)) (<= left 0))
          last
          (loop last))))
  ;; the threads this ends do not give up their places. Before the shutdown, so that a caller in a
  ;; handler that it ends has them given back; after it, for a connection accepted meanwhile by an
  ;; accept loop that did not end above
  (release-all! srv)
  (custodian-shutdown-all (http-server-cust srv))
  (release-all! srv))

(define (accept-loop srv c)
  (define l (http-server-listener srv))
  (define cs (ctx-counters c))
  (define now (http-clock-now (ctx-clock c)))
  (define stop (wrap-evt (ctx-stop-evt c) (lambda (_) 'stop)))
  (define limits (connection-limits srv))
  (define total (http-limits-connections limits))
  (define per-address (http-limits-connections-per-address limits))
  (define sweep-ms (* 1000.0 (http-server-config-sweep-interval (ctx-config c))))
  ;; swept: when the last sweep was; spare: a custodian made for a connection that has not come yet
  (let loop ([swept (now)] [spare #f])
    (define t (now))
    (define due? (>= (- t swept) sweep-ms))
    (when due? (sweep! srv))
    (define last (if due? t swept))
    (define n (open-count srv))
    ;; seconds until the next sweep, or #f with nothing to sweep
    (define wait (and (positive? n) (/ (max 0 (- (+ last sweep-ms) t)) 1000.0)))
    (cond
      [(>= n total)
       (unless (eq? 'stop (sync/timeout wait stop (http-server-room srv)))
         (loop last spare))]
      [else
       (define cust (or spare (make-custodian (http-server-cust srv))))
       (define p (with-handlers ([exn:fail:network? (lambda (e) (log! c 'error "accept failed" e) 'error)])
                   (parameterize ([current-custodian cust]) (sync/timeout wait stop (http-listener-accept-evt l)))))
       (cond
         [(http-pending-connection? p)
          (add! (counters-accepted cs) 1)
          (define k (connection (http-pending-connection-peer-host p) cust #f))
          (cond
            [(claim! srv k per-address)
             (set-connection-thread!
              k (parameterize ([current-custodian cust]) (thread (lambda () (run-connection srv c p k)))))]
            [else
             (add! (counters-rejected cs) 1)
             ((http-pending-connection-abandon p))
             (custodian-shutdown-all cust)])
          (loop last #f)]
         [(not p) (loop last cust)]
         [else
          (custodian-shutdown-all cust)
          (when (eq? p 'error)
            (sync/timeout 0.05 (ctx-stop-evt c))
            (loop last #f))])])))

;; the connection's thread
(define (run-connection srv c p k)
  (dynamic-wind
   void
   (lambda ()
     (define t (with-handlers ([exn:fail? (lambda (e)
                                            (add! (counters-handshake (ctx-counters c)) 1)
                                            (log! c 'debug "connection start failed" e)
                                            #f)])
                 ((http-pending-connection-start p))))
     (when t (drive c t)))
   ;; its ports, TLS threads and anything its handlers left
   (lambda ()
     (thread-resume (current-thread) (http-server-cust srv))
     (end-connection! srv k))))

;; L2: serve one connection over a pair of ports in the current thread, until it ends
(define (http-serve-connection in out handler #:config [config default-http-server-config] #:clock clock
                               #:stop-evt [stop-evt never-evt])
  (define (close-both)
    (close-input-port in)
    (with-handlers ([exn:fail? void]) (close-output-port out)))
  (drive (ctx config handler clock (make-counters) stop-evt)
         (http-transport in out close-both close-both #f #f #f)))

;; ---- the connection driver

;; content of the request being handled: chunks not yet read (the first from pos), its end, its error
(struct bstate (id [chunks #:mutable] [pos #:mutable] [done? #:mutable] [error #:mutable]))

;; what a handler raised that is not an exception
(struct raised (value))

(define (event-id ev)
  (cond
    [(http-conn-request? ev) (http-conn-request-id ev)]
    [(http-conn-body? ev) (http-conn-body-id ev)]
    [(http-conn-request-end? ev) (http-conn-request-end-id ev)]
    [(http-conn-body-error? ev) (http-conn-body-error-id ev)]
    [else #f]))

(define (bstate-add! st ev)
  (cond
    [(http-conn-body? ev) (set-bstate-chunks! st (append (bstate-chunks st) (list (http-conn-body-bytes ev))))]
    [(http-conn-request-end? ev) (set-bstate-done?! st #t)]
    [(http-conn-body-error? ev)
     (set-bstate-error! st (exn:fail:http (http-conn-body-error-message ev) (current-continuation-marks)
                                          (http-conn-body-error-status ev) (http-conn-body-error-kind ev)))]
    [else (void)]))

(define (drive c t)
  (define cfg (ctx-config c))
  (define conn-cfg (http-server-config-conn cfg))
  (define clock (ctx-clock c))
  (define (now) ((http-clock-now clock)))
  (define cs (ctx-counters c))
  (define e (make-http1-server-conn conn-cfg (now)))
  (define in (http-transport-in t))
  (define out (http-transport-out t))
  (define buf (make-bytes (http-server-config-read-buffer cfg)))
  (define bstart 0)
  (define bend 0)
  (define queue '())        ; engine events not taken yet, oldest first
  (define current #f)       ; bstate of the request being handled
  (define stopped? #f)
  (define write-timeout (http-timeouts-write (http-conn-config-timeouts conn-cfg)))
  (define server-header (http-server-config-server-header cfg))
  ;; the evts a wait for the next request uses, made once (README, "H7" section)
  (define stop-wait (wrap-evt (ctx-stop-evt c) (lambda (_) 'stop)))
  (define input-or-stop (choice-evt in stop-wait))

  (define outcome
    (let/ec abort
      (define (dispatch! evs)
        (for ([ev (in-list evs)])
          (cond
            [(http-conn-error? ev) (count-error! cs (http-conn-error-kind ev))]
            [else
             (when (http-conn-request? ev) (add! (counters-requests cs) 1))
             (when (http-conn-body-error? ev) (count-error! cs (http-conn-body-error-kind ev)))
             (if (and current (eqv? (event-id ev) (bstate-id current)))
                 (bstate-add! current ev)
                 (set! queue (append queue (list ev))))])))

      (define (feed-buffered!)
        (when (and (< bstart bend) (http1-conn-reading? e))
          (define-values (evs next) (http1-conn-receive! e buf bstart bend (now)))
          (set! bstart next)
          (when (= bstart bend) (set! bstart 0) (set! bend 0))
          (dispatch! evs)))

      (define (read-input!)
        (when (> bstart 0)
          (bytes-copy! buf 0 buf bstart bend)
          (set! bend (- bend bstart))
          (set! bstart 0))
        (define n (with-handlers ([exn:fail? (lambda (x) eof)])
                    (read-bytes-avail!* buf in bend)))
        ;; #t when it got input or its end
        (cond
          [(eof-object? n) (dispatch! (http1-conn-eof! e (now))) #t]
          [(and (exact-integer? n) (> n 0))
           (set! bend (+ bend n))
           (feed-buffered!)
           #t]
          [else #f]))

      (define (stop!)
        (set! stopped? #t)
        (http1-conn-shutdown! e))

;; One step for a reader of request content, without blocking: a timeout that is due, or
      ;; input. #f when there is nothing to do now: then input-or-deadline-evt is the wait.
      (define (step!)
        (define d (http1-conn-next-deadline e (now)))
        (cond
          [(and d (>= (now) d)) (dispatch! (http1-conn-timeout! e (now))) #t]
          [(http1-conn-reading? e) (read-input!)]
          [else #f]))

      ;; ready when step! may have something to do. Its wrappers do no I/O: a port read inside
      ;; the wrapper of a custom port's evt (the body port) fails when the transport is a custom
      ;; port too (TLS engine: "result integer is larger than the supplied byte string", H7)
      (define (input-or-deadline-evt)
        (define d (http1-conn-next-deadline e (now)))
        (choice-evt
         (if (http1-conn-reading? e) in never-evt)
         (if d (alarm-evt (+ (current-inexact-milliseconds) (max 0 (- d (now))))) never-evt)))

      (define (can-progress?) (or (http1-conn-reading? e) (http1-conn-next-deadline e (now))))

      ;; progress-evt with stop? for the wait between requests, without making evts:
      ;; sync/timeout instead of an alarm
      (define (wait!)
        (define d (http1-conn-next-deadline e (now)))
        (define v (sync/timeout (and d (/ (max 0 (- d (now))) 1000.0))
                                (cond
                                  [(http1-conn-reading? e) (if stopped? in input-or-stop)]
                                  [stopped? never-evt]
                                  [else stop-wait])))
        (cond
          [(not v) (dispatch! (http1-conn-timeout! e (now)))]
          [(eq? v 'stop) (stop!)]
          [else (read-input!)]))

      (define (write-all! bs)
        (define n (bytes-length bs))
        (let loop ([i 0])
          (when (< i n)
            (define k (with-handlers ([exn:fail? (lambda (x) (abort 'write-failed))])
                        (sync/timeout write-timeout (write-bytes-avail-evt bs out i n))))
            (unless k
              (count-error! cs 'write-timeout)
              (abort 'write-timeout))
            (loop (+ i k)))))

      (define (flush!)
        (when (or (http1-conn-output-pending? e) (eq? (http1-conn-state e) 'closing))
          (write-all! (http1-conn-take-output! e))))

      ;; the next request event, or #f when the connection can carry no more
      (define (next-request!)
        (let loop ()
          (feed-buffered!)
          (cond
            [(pair? queue)
             (define ev (car queue))
             (set! queue (cdr queue))
             (if (http-conn-request? ev) ev (loop))]
            [(not (eq? (http1-conn-state e) 'open)) #f]
            [(can-progress?)
             (flush!)
             (wait!)
             (loop)]
            [else #f])))

      (define (make-body-port st)
        (define continue-checked? #f)
        ;; reads with dest, or an evt (result 0: call again) to wait on
        (define (deliver! dest)
          (define chunks (bstate-chunks st))
          (cond
            [(pair? chunks)
             (define chunk (car chunks))
             (define pos (bstate-pos st))
             (define n (min (bytes-length dest) (- (bytes-length chunk) pos)))
             (bytes-copy! dest 0 chunk pos (+ pos n))
             (cond
               [(= (+ pos n) (bytes-length chunk))
                (set-bstate-chunks! st (cdr chunks))
                (set-bstate-pos! st 0)]
               [else (set-bstate-pos! st (+ pos n))])
             n]
            [(bstate-error st) (raise (bstate-error st))]
            [(bstate-done? st) eof]
            [else #f]))
        (define (wait dest)
          (unless continue-checked?
            (set! continue-checked? #t)
            (when (and (eq? current st) (eqv? (http1-conn-current-request e) (bstate-id st))
                       (http1-conn-continue! e (bstate-id st)))
              (flush!)))
          (let loop ()
            (feed-buffered!)
            (cond
              [(deliver! dest)]
              [(not (can-progress?))
               (raise (exn:fail:http "request content cut short: the connection can carry no more"
                                     (current-continuation-marks) 400 'incomplete))]
              [(step!) (loop)]
              [else (wrap-evt (input-or-deadline-evt) (lambda (_) 0))])))
        (make-input-port 'http-request-body
                         (lambda (dest) (or (deliver! dest) (wait dest)))
                         #f
                         void))

      (define (headers-for h)
        (if (and server-header (not (http-headers-has? h #"server")))
            (http-headers-add h #"Server" server-header)
            h))

      (define (answer-failure! id result)
        (define status (if (exn:fail:http? result) (exn:fail:http-status result) 500))
        (count-error! cs 'handler)
        (log! c (if (exn:fail:http? result) 'debug 'error)
              (cond
                [(exn? result) (format "handler failed: ~a" (exn-message result))]
                [(raised? result) (format "handler raised ~e" (raised-value result))]
                [else (format "handler returned ~e" result)])
              (and (exn? result) result))
        (add! (counters-responses cs) 1)
        (http1-conn-respond! e id status (headers-for empty-http-headers) #:date ((http-clock-date clock)) #:body #""))

      (define (send! bs [s 0] [en (bytes-length bs)])
        (http1-conn-send-body! e bs s en)
        (flush!))

      (define (send-response! id method r)
        (define body (http-response-body r))
        (define h (headers-for (http-response-headers r)))
        (define date ((http-clock-date clock)))
        (add! (counters-responses cs) 1)
        (cond
          [(and (not body) (not (http-status-has-body? method (http-response-status r))))
           ;; HEAD, 304, 204: Content-Length only when #:length gives it (the length of the content a
           ;; GET or 200 would have, RFC 9110 §8.6), never a 0 that would be wrong
           (http1-conn-respond! e id (http-response-status r) h #:reason (http-response-reason r) #:date date
                                #:length (http-response-length r))
           (http1-conn-finish! e)]
          [(or (not body) (bytes? body))
           (http1-conn-respond! e id (http-response-status r) h #:reason (http-response-reason r) #:date date
                                #:body (or body #""))]
          [else
           (http1-conn-respond! e id (http-response-status r) h #:reason (http-response-reason r) #:date date
                                #:length (http-response-length r))
           (define ok?
             (with-handlers ([not-break? (lambda (x) (count-error! cs 'response-body) (log-raised! c "response content failed" x) #f)])
               (cond
                 [(input-port? body)
                  (define chunk (make-bytes 16384))
                  (let loop ()
                    (define n (read-bytes-avail! chunk body))
                    (unless (eof-object? n)
                      (send! chunk 0 n)
                      (loop)))
                  (close-input-port body)]
                 [else (body send!)])
               (http1-conn-finish! e)
               #t))
           (unless ok? (abort 'response-failed))]))

      (define (upgrade! id u)
        (define date ((http-clock-date clock)))
        (with-handlers ([exn:fail:contract? (lambda (x) (answer-failure! id x))])
          (http1-conn-respond! e id (http-upgrade-status u) (headers-for (http-upgrade-headers u)) #:date date)
          (add! (counters-responses cs) 1)
          (flush!)
          (define leftover (subbytes buf bstart bend))
          (with-handlers ([not-break? (lambda (x) (log-raised! c "upgraded connection failed" x))])
            (define proc (http-upgrade-proc u))
            (if (procedure-arity-includes? proc 3)
                (proc t leftover (ctx-stop-evt c))
                (proc t leftover)))
          (abort 'upgraded)))

      (define (serve-request! ev)
        (define id (http-conn-request-id ev))
        (define st (bstate id '() 0 #f #f))
        (set! current st)
        (set! queue (filter (lambda (x) (cond
                                          [(eqv? (event-id x) id) (bstate-add! st x) #f]
                                          [else #t]))
                            queue))
        ;; a request without content gets a plain empty port (make-input-port costs 5x more)
        (define body (if (eqv? (http-conn-request-framing ev) 0) (open-input-bytes #"") (make-body-port st)))
        (define req (http-request id (http-conn-request-head ev) (http-transport-peer-host t)
                                  (http-transport-peer-port t) (http-transport-tls t) body))
        (define result (with-handlers ([not-break? (lambda (x) (if (exn? x) x (raised x)))])
                         ((ctx-handler c) req)))
        (when (and (not stopped?) (sync/timeout 0 (ctx-stop-evt c))) (stop!))
        (cond
          [(http-response? result) (send-response! id (http-request-head-method (http-conn-request-head ev)) result)]
          [(http-upgrade? result) (upgrade! id result)]
          [else (answer-failure! id result)])
        (set! current #f)
        ;; responses to pipelined requests go out together
        (unless (and (ormap http-conn-request? queue) (eq? (http1-conn-state e) 'open))
          (flush!)))

      (let loop ()
        (define ev (next-request!))
        (when ev
          (serve-request! ev)
          (loop)))
      (flush!)
      'done))

  (if (memq outcome '(done upgraded))
      ((http-transport-close t))
      ((http-transport-abandon t))))
