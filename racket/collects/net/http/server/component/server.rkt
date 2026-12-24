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
;;
;; Idle wait: a plaintext TCP connection between requests (nothing of the next request received,
;; nothing owed) waits with a blocking read instead of a sync on its input, the idle timeout and the
;; stop event, which costs about 3 us more per request (README, "H9"). It publishes its idle deadline
;; in its idle slot. The server's reaper thread closes the input of a connection whose deadline has
;; passed, at most reaper-slack late, and http-server-stop! closes the input of every connection
;; waiting this way; the blocked read then fails and the connection ends as on a timeout or a stop.
;; Closing only the input lets a request that raced with it be answered: its response still goes out,
;; and the connection ends at its next wait.
;;
;; TLS (README, "H22"): after its first request a connection's thread borrows the TLS engine from the
;; transport's ports (http-records). It then reads and writes the socket itself, encrypts and decrypts in
;; between, and waits between requests like a plaintext connection. It gives the engine back for what
;; only the ports do: the end of the connection, an answer to the peer's TLS, an upgrade.
;;
;; Event loop (README, "H19"): with #:loop, a TCP connection, with TLS or without, whose last requests were all
;; answered by the fast lane leaves its thread at the wait for the next request and goes to the loop,
;; one thread for all of them (server/component/loop.rkt). What the loop cannot answer comes back to
;; a new thread, with the bytes read and the output not written.

(require racket/tcp
         "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "../../message/util/status.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/limits.rkt"
         "../../conn/util/config.rkt"
         "../../conn/util/conn.rkt"
         "../../transport/util/interface.rkt"
         "../../wire/util/scan.rkt"
         "../../fast/util/fast.rkt"
         "../util/config.rkt"
         "../util/loop.rkt"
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

(struct counters (accepted rejected handshake requests responses errors lock)
  #:authentic #:sealed)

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
;; stopped?: a cheap check of stop-evt, without a sync (README, "H10")
;; fast: a fast-router (fast/util/fast.rkt), or #f (README, "H13")
;; opened, sealed: spares, buffers for one step of a borrowed TLS connection (README, "H22"): bytes for
;; plaintext, a box with bytes for ciphertext
;; joined: a spare, bytes of length join-size (README, "H23")
(struct ctx (config handler clock counters stop-evt stopped? fast opened sealed joined)
  #:authentic #:sealed)

;; A spare is a box with a buffer that no thread is using, or #f. A thread takes it, or makes another
;; when it is gone, and puts its buffer back after the step.
(define (take-spare! b make)
  (define v (unbox b))
  (cond
    [(not v) (make)]
    [(box-cas! b v #f) v]
    [else (take-spare! b make)]))

;; how much plaintext is encrypted for one write: more would only make the spare larger
(define seal-size 131072)

;; Output in parts (a head, then large content by reference) up to this size is copied together, for one
;; write: a second one costs more than the copy (README, "H23")
(define join-size 131072)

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

;; what a handler raised that is not an exception
(struct raised (value)
  #:authentic #:sealed)

;; the result of a handler that raised x
(define (failure x) (if (exn? x) x (raised x)))
(define (failure-text f)
  (if (exn? f) (format "failed: ~a" (exn-message f)) (format "raised ~e" (raised-value f))))

;; ---- idle slots

;; One per thread of a connection. thread: that thread, #f until it is made; moved?: whether the
;; connection went on to the loop, which then has it although the thread is dead.
;; deadline: the clock time when the connection, blocked in an idle read, times out, or #f when it is
;; not in one; reason: #f, or why its input was closed ('timeout, 'stop); in: the socket's input port
;; while the idle read may be used (plaintext TCP, or a borrowed TLS engine), else #f.
(struct idle-slot ([thread #:mutable] [moved? #:mutable] [deadline #:mutable] [reason #:mutable] [in #:mutable])
  #:authentic #:sealed)

(define (expire! s reason)
  (define in (idle-slot-in s))
  (when (and in (idle-slot-deadline s))
    (set-idle-slot-deadline! s #f)
    (set-idle-slot-reason! s reason)
    (close-input-port in)))

;; how late after a deadline the reaper may close a connection, so that deadlines close to each other
;; are handled in one pass over the connections (ms)
(define reaper-slack 100)

;; ---- the server

;; open: box of an open-set; room: posted when a connection ends while the server is at its limit
;; loop-maker: http-loop-maker or #f; loop: the http-loop while the server runs, or #f
(struct http-server (config listener handler clock owner cust stop-sema stop-flag counters open room
                            fast loop-maker [loop #:mutable] [accept-thread #:mutable])
  #:authentic #:sealed)

;; an accepted connection, in a thread or in the loop
;; host: its peer's address, counted in per-address; cust: everything it holds; slot: the idle-slot of
;; its latest thread, #f until there is one
(struct connection (host cust [slot #:mutable])
  #:authentic #:sealed)

;; connections: immutable hasheq connection -> #t; per-address: immutable hash host -> how many of them
(struct open-set (connections per-address)
  #:authentic #:sealed)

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

;; end the connections whose thread was killed, and those whose custodian was shut down in the loop
(define (sweep! srv)
  (for ([k (in-hash-keys (open-connections srv))])
    (define s (connection-slot k))
    (define th (and s (idle-slot-thread s)))
    (when (or (and th (thread-dead? th) (not (idle-slot-moved? s)))
              (custodian-shut-down? (connection-cust k)))
      (end-connection! srv k))))

;; loop: #f, or an http-loop-maker (server/component/loop.rkt), which needs fast
(define (make-http-server config #:listener listener #:handler handler #:clock clock #:fast [fast #f]
                          #:loop [loop-maker #f])
  (unless (http-server-config? config) (raise-argument-error 'make-http-server "http-server-config?" config))
  (unless (http-listener? listener) (raise-argument-error 'make-http-server "http-listener?" listener))
  (unless (procedure-arity-includes? handler 1) (raise-argument-error 'make-http-server "(-> http-request? any)" handler))
  (unless (http-clock? clock) (raise-argument-error 'make-http-server "http-clock?" clock))
  (check-fast 'make-http-server fast)
  (unless (or (not loop-maker) (http-loop-maker? loop-maker))
    (raise-argument-error 'make-http-server "(or/c #f http-loop-maker?)" loop-maker))
  (when (and loop-maker (not fast))
    (raise-arguments-error 'make-http-server "#:loop needs #:fast: the loop answers only what a fast-router answers"))
  (http-server config listener handler clock (current-custodian) (make-custodian) (make-semaphore 0) (box #f)
               (make-counters) (box (open-set (hasheq) (hash))) (make-semaphore 0)
               fast loop-maker #f #f))

(define (check-fast who fast)
  (unless (or (not fast) (procedure-arity-includes? fast 2))
    (raise-argument-error who "(or/c #f fast-router)" fast)))

(define (http-server-port srv) (http-listener-port (http-server-listener srv)))
(define (http-server-stats srv) (snapshot (http-server-counters srv) (open-count srv)))

(define (http-server-start! srv)
  (when (http-server-accept-thread srv) (raise-arguments-error 'http-server-start! "already started"))
  (define flag (http-server-stop-flag srv))
  (define c (ctx (http-server-config srv) (http-server-handler srv) (http-server-clock srv) (http-server-counters srv)
                 (semaphore-peek-evt (http-server-stop-sema srv)) (lambda () (unbox flag)) (http-server-fast srv)
                 (box #f) (box #f) (box #f)))
  (define maker (http-server-loop-maker srv))
  (when maker
    (define loop (parameterize ([current-custodian (http-server-cust srv)]) ((http-loop-maker-start maker) (loop-host srv c))))
    (unless loop (log! c 'warning "no event loop on this platform: every connection keeps its thread" #f))
    (set-http-server-loop! srv loop))
  (set-http-server-accept-thread! srv (parameterize ([current-custodian (http-server-cust srv)])
                                        (thread (lambda () (reaper srv c)))
                                        (thread (lambda () (accept-loop srv c))))))

(define (loop-host srv c)
  (define cs (ctx-counters c))
  (http-loop-host (ctx-config c) (ctx-clock c) (ctx-fast c) (ctx-stopped? c)
                  (lambda (n)
                    (add! (counters-requests cs) n)
                    (add! (counters-responses cs) n))
                  (lambda (kind) (count-error! cs kind))
                  ;; an exception from the application's log procedure must not end the loop
                  (lambda (level message e) (with-handlers ([not-break? void]) (log! c level message e)))
                  (lambda (lc input output end?)
                    (define t (loop-conn-transport lc))
                    (define r (http-transport-records t))
                    (when r ((http-records-leave! r) output))
                    (spawn! srv (loop-conn-owner lc)
                            (lambda (slot) (serve-in-thread srv c t slot lc input (if r #"" output) end?))))
                  (lambda (lc)
                    (define r (http-transport-records (loop-conn-transport lc)))
                    (when r ((http-records-leave! r) #""))
                    ((http-transport-abandon (loop-conn-transport lc)))
                    (end-connection! srv (loop-conn-owner lc)))))

(define (idle-slots srv)
  (for*/list ([k (in-hash-keys (open-connections srv))] [s (in-value (connection-slot k))] #:when s) s))

;; Closes the input of connections in an idle read past their deadline. Sleeps until the earliest
;; deadline (plus the slack) but never longer than the shortest idle timeout, so a deadline published
;; while it sleeps is not passed by more than the slack. Ends when the server stops.
(define (reaper srv c)
  (define now (http-clock-now (ctx-clock c)))
  (define t (http-conn-config-timeouts (http-server-config-conn (ctx-config c))))
  (define longest-sleep (* 1000 (min (http-timeouts-header t) (http-timeouts-keep-alive t))))
  (let loop ()
    (define at (now))
    (define next
      (for/fold ([next (+ at longest-sleep)]) ([s (in-list (idle-slots srv))])
        (define d (idle-slot-deadline s))
        (cond
          [(not d) next]
          [(>= at d) (expire! s 'timeout) next]
          [else (min next d)])))
    (unless (sync/timeout (/ (+ (max 0 (- next (now))) reaper-slack) 1000.0) (ctx-stop-evt c))
      (loop))))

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
  (set-box! (http-server-stop-flag srv) #t)
  (semaphore-post (http-server-stop-sema srv))
  ;; a connection publishes its deadline before it checks for a stop, so it either sees the stop
  ;; or is closed here
  (for ([s (in-list (idle-slots srv))]) (expire! s 'stop))
  (define at (http-server-accept-thread srv))
  (when at (sync/timeout 2 (thread-dead-evt at)))
  (with-handlers ([exn:fail? void]) ((http-listener-close (http-server-listener srv))))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 grace)))
  ;; first the loop, which leaves the requests it finds to threads
  (when (http-server-loop srv) (sync/timeout grace ((http-loop-stop! (http-server-loop srv)))))
  ;; wait for each thread, sweeping as the accept loop did
  (define interval (http-server-config-sweep-interval (http-server-config srv)))
  (for/fold ([swept (current-inexact-milliseconds)]) ([k (in-hash-keys (open-connections srv))])
    (define th (let ([s (connection-slot k)]) (and s (idle-slot-thread s))))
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
             (spawn! srv k (lambda (slot) (start-connection srv c p k slot)))]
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

;; Runs (run slot) in a thread of the connection k; its result is true when the connection has gone to
;; the loop, otherwise it has ended.
(define (spawn! srv k run)
  (define s (idle-slot #f #f #f #f #f))
  (define (connection-thread)
    (dynamic-wind
     void
     (lambda () (when (run s) (set-idle-slot-moved?! s #t)))
     ;; its ports, TLS threads and anything its handlers left
     (lambda ()
       (unless (idle-slot-moved? s)
         (thread-resume (current-thread) (http-server-cust srv))
         (end-connection! srv k)))))
  (set-connection-slot! k s)
  ;; no thread can be made when the custodian was shut down while the loop had the connection
  (define th (with-handlers ([exn:fail? (lambda (e) #f)])
               (parameterize ([current-custodian (connection-cust k)]) (thread connection-thread))))
  (if th (set-idle-slot-thread! s th) (end-connection! srv k)))

(define (start-connection srv c p k slot)
  (define t (with-handlers ([exn:fail? (lambda (e)
                                         (add! (counters-handshake (ctx-counters c)) 1)
                                         (log! c 'debug "connection start failed" e)
                                         #f)])
              ((http-pending-connection-start p))))
  (define maker (http-server-loop-maker srv))
  (and t
       (serve-in-thread srv c t slot
                        (and (http-server-loop srv) (loop-conn t k (http-loop-maker-after maker) #f 0))
                        #"" #"" #f)))

;; Drives the connection until it ends or goes to the loop (-> true). lc: its loop-conn, or #f
(define (serve-in-thread srv c t slot lc input output end?)
  (when (and (not (http-transport-tls t)) (tcp-port? (http-transport-in t)))
    (set-idle-slot-in! slot (http-transport-in t)))
  ;; a loop that takes no more connections is stopping: this one, between requests, ends
  (and (eq? (drive c t slot lc input output end?) 'loop)
       (or ((http-loop-enter! (http-server-loop srv)) lc)
           (let ([r (http-transport-records t)])
             (when r
               ((http-records-leave! r) #"")
               ((http-transport-close t)))
             #f))))

;; L2: serve one connection over a pair of ports in the current thread, until it ends
(define (http-serve-connection in out handler #:config [config default-http-server-config] #:clock clock
                               #:stop-evt [stop-evt never-evt] #:fast [fast #f])
  (check-fast 'http-serve-connection fast)
  (define (close-both)
    (close-input-port in)
    (with-handlers ([exn:fail? void]) (close-output-port out)))
  (drive (ctx config handler clock (make-counters) stop-evt
              (if (eq? stop-evt never-evt) (lambda () #f) (lambda () (and (sync/timeout 0 stop-evt) #t)))
              fast (box #f) (box #f) (box #f))
         (http-transport in out close-both close-both #f #f #f #f)
         #f #f #"" #"" #f))

;; ---- the TLS engine on loan (README, "H22")

;; For one thread of a TLS connection. records: its http-records; in: the transport's port; slot: the
;; thread's idle-slot; opened, sealed: the spares of ctx; on?: whether the thread has the engine.
;; Outside of drive: what its closures refer to is copied for every request
(struct loan (records in slot opened sealed [on? #:mutable])
  #:authentic #:sealed)

(define (borrowed? ln) (and ln (loan-on? ln)))
(define (loan-socket ln) (http-records-socket-in (loan-records ln)))

;; -> whether the thread has the engine now. Only when a read of in has just found nothing: the engine
;; may hold plaintext, or the end of the connection, that only in gives out
(define (borrow! ln)
  (and ((http-records-enter! (loan-records ln)))
       (begin
         (set-loan-on?! ln #t)
         (set-idle-slot-in! (loan-slot ln) (loan-socket ln))
         #t)))

;; the transport's ports work again
(define (give-back! ln)
  (when (loan-on? ln)
    (set-loan-on?! ln #f)
    (set-idle-slot-in! (loan-slot ln) #f)
    ((http-records-leave! (loan-records ln)) #"")))

;; More input into buf at bend, for which wait? says whether to block. -> (values n larger): n bytes, 0
;; for none yet (also when blocking: a TLS record without application data, or a part of one), or eof;
;; larger: #f, or what takes the place of buf, which was too short
(define (read-records! ln buf bend wait?)
  (define r (loan-records ln))
  (define ciphertext (http-records-input r))
  (define socket (http-records-socket-in r))
  (define n (if wait? (read-bytes-avail! ciphertext socket) (read-bytes-avail!* ciphertext socket)))
  (cond
    [(and (fixnum? n) (> n 0))
     (define plaintext (take-spare! (loan-opened ln) (lambda () (make-bytes (http-records-open-room r)))))
     (define-values (k more?) ((http-records-open! r) ciphertext n plaintext))
     (define larger (and (> (+ bend k) (bytes-length buf)) (make-bytes (+ bend k))))
     (when larger (bytes-copy! larger 0 buf 0 bend))
     (bytes-copy! (or larger buf) bend plaintext 0 k)
     (set-box! (loan-opened ln) plaintext)
     (when more? (give-back! ln))
     (values (if (and more? (eqv? k 0)) (read-bytes-avail!* buf (loan-in ln) bend) k)
             larger)]
    [else (values n #f)]))

;; (write-to! port bytes start end) for the ciphertext of what (each write) passes to write, as bytes
;; start end, in as few pieces as seal-size allows. Calls fail, which escapes, when the connection failed
(define (write-records! ln each write-to! fail)
  (define r (loan-records ln))
  (define ciphertext (take-spare! (loan-sealed ln) (lambda () (box #""))))
  (define at 0)
  (define room seal-size)
  (define (send!)
    (write-to! (http-records-socket-out r) (unbox ciphertext) 0 at)
    (set! at 0)
    (set! room seal-size))
  (each (lambda (bs start end)
          (let loop ([i start])
            (when (< i end)
              (define j (min end (+ i room)))
              (set! at (or ((http-records-seal! r) bs i j ciphertext at) (fail)))
              (set! room (- room (- j i)))
              (when (eqv? room 0) (send!))
              (loop j)))))
  (when (> at 0) (send!))
  (set-box! (loan-sealed ln) ciphertext))

;; The output of e, of size bytes in parts, to out: a copy in one piece, without blocking; then what did
;; not go out, from the parts, by write-to!, so that the copy is not kept while the peer does not read
(define (write-joined! c e out size write-to!)
  (define joined (take-spare! (ctx-joined c) (lambda () (make-bytes join-size))))
  (http1-conn-copy-output! e joined)
  (define sent (or (write-bytes-avail* joined out 0 size) 0))
  (set-box! (ctx-joined c) joined)
  (http1-conn-write-output! e (lambda (bs start end)
                                (define skip (min sent (- end start)))
                                (set! sent (- sent skip))
                                (when (< (+ start skip) end) (write-to! out bs (+ start skip) end)))))

;; The output of e in parts, by (write-to! port bytes start end), in one write if it is not too large.
;; Calls fail, which escapes, when that fails
(define (write-parts! c ln e out write-to! fail)
  (define size (http1-conn-output-parted-size e))
  (cond
    [(borrowed? ln) (write-records! ln (lambda (write) (http1-conn-write-output! e write)) write-to! fail)]
    [(<= size join-size)
     (call-with-exception-handler
      (lambda (x) (if (exn:fail? x) (fail) x))
      (lambda () (write-joined! c e out size write-to!)))]
    [else (http1-conn-write-output! e (lambda (bs start end) (write-to! out bs start end)))]))

;; ---- the connection driver

;; content of the request being handled: chunks not yet read (the first from pos), its end, its error
(struct bstate (id [chunks #:mutable] [pos #:mutable] [done? #:mutable] [error #:mutable])
  #:authentic #:sealed)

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

;; slot: the connection's idle-slot, or #f. lc: its loop-conn when it may go to a loop, or #f.
;; What it had when it came back from the loop: input, bytes read and not used; output, the rest of
;; the responses; end?, whether to close it after that.
;; -> 'loop when the connection is to go to the loop, otherwise it is closed
(define (drive c t slot lc input output end?)
  (define cfg (ctx-config c))
  (define conn-cfg (http-server-config-conn cfg))
  (define clock (ctx-clock c))
  (define (now) ((http-clock-now clock)))
  (define cs (ctx-counters c))
  (define e (make-http1-server-conn conn-cfg (now)))
  (define in (http-transport-in t))
  (define out (http-transport-out t))
  ;; a loop may give back more than one read of input: a TLS record it held until its end came
  (define buf (make-bytes (max (http-server-config-read-buffer cfg) (bytes-length input))))
  (bytes-copy! buf 0 input)
  (define bstart 0)
  (define bend (bytes-length input))
  (define queue '())        ; engine events not taken yet, oldest first
  (define current #f)       ; bstate of the request being handled
  (define stopped? #f)
  (define write-timeout (http-timeouts-write (http-conn-config-timeouts conn-cfg)))
  (define server-header (http-server-config-server-header cfg))
  ;; the fast lane (README, "H13"): the router, the view of a head it scans into, its output
  (define fast (ctx-fast c))
  (define fast-view (and fast (make-rview)))
  (define fast-out (and fast (make-wbuf)))
  (when (and fast server-header) (set-wbuf-extra! fast-out (bytes-append #"Server: " server-header #"\r\n")))
  (define limits (http-conn-config-limits conn-cfg))
  ;; how many requests in a row the fast lane answered here, up to now; whether there was a request
  (define streak 0)
  (define served? (and lc (loop-conn-served? lc)))
  (when served? (http1-conn-answered-outside! e))
  ;; the evts a wait for the next request uses, made once (README, "H7" section)
  (define stop-wait (wrap-evt (ctx-stop-evt c) (lambda (_) 'stop)))
  (define input-or-stop (choice-evt in stop-wait))
  (define ln (let ([r (http-transport-records t)]) (and r slot (loan r in slot (ctx-opened c) (ctx-sealed c) #f))))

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
        (when (and fast (< bstart bend) (null? queue) (not current) (not stopped?) (not ((ctx-stopped? c)))
                   (http1-conn-idle? e))
          (fast-batch!))
        (when (and (< bstart bend) (http1-conn-reading? e))
          (define-values (evs next) (http1-conn-receive! e buf bstart bend (now)))
          (set! bstart next)
          (when (= bstart bend) (set! bstart 0) (set! bend 0))
          (dispatch! evs)))

      ;; The fast lane: every complete plain HTTP/1.1 keep-alive head at bstart that the router
      ;; answers, answered into fast-out, written with one write. It stops at the first head that is
      ;; not plain, not complete, or declined: those bytes go to the engine. A stop leaves every
      ;; request to the engine, which answers with Connection: close. A router that raises: the
      ;; responses before that request go out, then a 500 with Connection: close, and the
      ;; connection ends.
      (define (fast-batch!)
        (wbuf-set-date! fast-out ((http-clock-date clock)))
        (define failed
          (catch not-break? failure
            (let loop ()
              (define next (fast-answer! fast fast-view fast-out buf bstart bend limits))
              (when next
                (set! bstart next)
                (set! streak (add1 streak))
                (http1-conn-answered-outside! e)
                (add! (counters-requests cs) 1)
                (add! (counters-responses cs) 1)
                (loop)))
            #f))
        (when failed
          (count-error! cs 'handler)
          (log! c 'error (string-append "fast handler " (failure-text failed)) (and (exn? failed) failed))
          (add! (counters-requests cs) 1)
          (add! (counters-responses cs) 1)
          (fast-respond-failure! fast-out))
        (when (> (wbuf-n fast-out) 0)
          (flush!)
          (write-all! (wbuf-bs fast-out) 0 (wbuf-n fast-out))
          (wbuf-reset! fast-out))
        (when failed (abort 'done))
        (when (= bstart bend) (set! bstart 0) (set! bend 0)))

      ;; more input into buf at bend with the engine borrowed; see read-records!
      (define (read-loan! wait?)
        (define-values (n larger) (read-records! ln buf bend wait?))
        (when larger (set! buf larger))
        n)

      (define (read-input!)
        (when (> bstart 0)
          (bytes-copy! buf 0 buf bstart bend)
          (set! bend (- bend bstart))
          (set! bstart 0))
        (define n (catch exn:fail? (lambda (x) eof)
                    (if (borrowed? ln) (read-loan! #f) (read-bytes-avail!* buf in bend))))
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
         (if (http1-conn-reading? e) (if (borrowed? ln) (loan-socket ln) in) never-evt)
         (if d (alarm-evt (+ (current-inexact-milliseconds) (max 0 (- d (now))))) never-evt)))

      (define (can-progress?) (or (http1-conn-reading? e) (http1-conn-next-deadline e (now))))

      ;; the wait for input, a timeout or a stop (between requests, or inside one)
      (define (wait!)
        (cond
          [(or stopped? (not (http1-conn-idle? e))) (sync-wait!)]
          [(and lc (>= streak (loop-conn-after lc)) (not ((ctx-stopped? c)))
                (or ln (idle-slot-in slot)))
           (to-loop!)]
          [(and slot (idle-slot-in slot)) (idle-read!)]
          ;; not before the first request: a connection with only one does not pay for the borrowing
          [(and ln (or served? (> streak 0)))
           (unless (read-input!)
             (if (borrow! ln) (idle-read!) (sync-wait!)))]
          [else (sync-wait!)]))

      ;; Leaves for the loop, unless there is input now: the loop does not read the port, which may
      ;; have some in its buffer.
      (define (to-loop!)
        (unless (read-input!)
          (cond
            [(or (not ln) (borrowed? ln) (borrow! ln))
             (set-loop-conn-served?! lc (or served? (> streak 0)))
             (set-loop-conn-deadline! lc (http1-conn-next-deadline e (now)))
             (abort 'loop)]
            [else (sync-wait!)])))

      ;; the blocking read between requests (see the top of this file)
      (define (idle-read!)
        (set-idle-slot-deadline! slot (http1-conn-next-deadline e (now)))
        (cond
          [(or (idle-slot-reason slot) ((ctx-stopped? c)))
           (set-idle-slot-deadline! slot #f)
           (expired!)]
          [else
           (define n (catch exn:fail? values
                      (if (borrowed? ln) (read-loan! #t) (read-bytes-avail! buf in bend))))
           (set-idle-slot-deadline! slot #f)
           (cond
             [(exact-integer? n) (set! bend (+ bend n)) (feed-buffered!)]
             [(and (exn? n) (idle-slot-reason slot)) (expired!)]
             [else (dispatch! (http1-conn-eof! e (now)))])]))

      ;; the input was closed by the reaper or the stop, or a stop is seen. A timeout that the
      ;; engine does not find due (the connection served a request after the reaper's decision)
      ;; ends the connection like a stop: its input is gone.
      (define (expired!)
        (define evs (if (eq? (idle-slot-reason slot) 'timeout) (http1-conn-timeout! e (now)) '()))
        (if (pair? evs) (dispatch! evs) (stop!)))

      ;; progress-evt with stop? without making evts: sync/timeout instead of an alarm. A
      ;; non-blocking read first: the sync only when there is no input yet (README, "H10")
      (define (sync-wait!)
        (unless (and (not stopped?) (http1-conn-reading? e) (read-input!))
          (sync-wait/evt!)))

      (define (sync-wait/evt!)
        (define d (http1-conn-next-deadline e (now)))
        (define v (sync/timeout (and d (/ (max 0 (- d (now))) 1000.0))
                                (cond
                                  [(http1-conn-reading? e)
                                   (define input (if (borrowed? ln) (loan-socket ln) in))
                                   (cond
                                     [stopped? input]
                                     [(eq? input in) input-or-stop]
                                     [else (choice-evt input stop-wait)])]
                                  [stopped? never-evt]
                                  [else stop-wait])))
        (cond
          [(not v) (dispatch! (http1-conn-timeout! e (now)))]
          [(eq? v 'stop) (stop!)]
          [else (read-input!)]))

      ;; bs: #f for the output of e, in parts. (A case here, not a call in flush!: flush! would refer to more
      ;; variables, which cost every request 260 instructions.)
      (define (write-all! bs start end)
        (cond
          [(not bs) (write-parts! c ln e out write-to! write-failed)]
          [(borrowed? ln) (write-records! ln (lambda (write) (write bs start end)) write-to! write-failed)]
          [else (write-to! out bs start end)]))

      (define (write-failed) (abort 'write-failed))
      ;; abort is already an escape: the handler jumps to it from the raise
      (define (writing thunk)
        (call-with-exception-handler (lambda (x) (if (exn:fail? x) (write-failed) x)) thunk))

      ;; a non-blocking write first; the sync under the write timeout only when the peer's window
      ;; or the socket buffer is full (README, "H10")
      (define (write-to! out bs start end)
        (writing
         (lambda ()
          (let loop ([i start])
            (when (< i end)
              (define k (write-bytes-avail* bs out i end))
              (cond
                [(and k (> k 0)) (loop (+ i k))]
                [else
                 (define k2 (sync/timeout write-timeout (write-bytes-avail-evt bs out i end)))
                 (unless k2
                   (count-error! cs 'write-timeout)
                   (abort 'write-timeout))
                 (loop (+ i k2))]))))))

      ;; what a loop encrypted and could not send, which the transport holds
      (define (write-held!)
        (writing (lambda () (flush-output out))))

      (define (flush!)
        (when (or (http1-conn-output-pending? e) (eq? (http1-conn-state e) 'closing))
          (if (http1-conn-output-parted-size e)
              (write-all! #f 0 0)
              (http1-conn-write-output! e write-all!))))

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
          (when ln (give-back! ln))
          (with-handlers ([not-break? (lambda (x) (log-raised! c "upgraded connection failed" x))])
            (define proc (http-upgrade-proc u))
            (if (procedure-arity-includes? proc 3)
                (proc t leftover (ctx-stop-evt c))
                (proc t leftover)))
          (abort 'upgraded)))

      (define (serve-request! ev)
        (define id (http-conn-request-id ev))
        (set! streak 0)
        (set! served? #t)
        (define st (bstate id '() 0 #f #f))
        (set! current st)
        (set! queue (filter (lambda (x) (cond
                                          [(eqv? (event-id x) id) (bstate-add! st x) #f]
                                          [else #t]))
                            queue))
        ;; a request without content: #f, an empty port made on first use (server/util/message.rkt)
        (define body (if (eqv? (http-conn-request-framing ev) 0) #f (make-body-port st)))
        (define req (http-request id (http-conn-request-head ev) (http-transport-peer-host t)
                                  (http-transport-peer-port t) (http-transport-tls t) body))
        (define result (catch not-break? failure ((ctx-handler c) req)))
        (when (and (not stopped?) ((ctx-stopped? c))) (stop!))
        (cond
          [(http-response? result) (send-response! id (http-request-head-method (http-conn-request-head ev)) result)]
          [(http-upgrade? result) (upgrade! id result)]
          [else (answer-failure! id result)])
        (set! current #f)
        ;; responses to pipelined requests go out together
        (unless (and (ormap http-conn-request? queue) (eq? (http1-conn-state e) 'open))
          (flush!)))

      (write-all! output 0 (bytes-length output))
      (when (and lc ln) (write-held!))
      (when end? (abort 'done))
      (let loop ()
        (define ev (next-request!))
        (when ev
          (serve-request! ev)
          (loop)))
      (flush!)
      'done))

  (case outcome
    [(loop) 'loop] ; which has the engine now
    [else
     (when ln (give-back! ln))
     (if (memq outcome '(done upgraded))
         ((http-transport-close t))
         ((http-transport-abandon t)))]))
