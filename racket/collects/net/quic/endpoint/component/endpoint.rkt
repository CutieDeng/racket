#lang racket/base
;; A QUIC endpoint: one UDP socket, the connection engines on it (conn/util/conn.rkt), a Racket
;; thread that moves datagrams and runs their timers, and streams as Racket ports. Client and server.
;;
;; Everything it needs comes in explicitly: the UDP sockets (quic-udp), cryptography (quic-crypto),
;; TLS (quic-tls) and the configuration (quic-config). All engine state is touched with the
;; endpoint's lock held; application threads take it for stream operations and then wake the
;; endpoint thread, which sends what became sendable.
;;
;; The lock is a kill-safe lock (openssl/private/kill-safe-lock.rkt): an application thread can be
;; killed (kill-thread, custodian-shutdown-all) while it holds it, and the next thread that waits
;; for the lock takes it over instead of waiting forever. The dead thread may have left the engine
;; of the connection it worked on half-updated, so that connection is closed with INTERNAL_ERROR
;; (taken-over!). Breaks are disabled while the lock is held, so a break cannot do the same.
;;
;; The endpoint thread belongs to the custodian under which the endpoint was made, and threads of
;; other custodians may use its connections. When it dies without quic-endpoint-close, whoever waits
;; for something it brings is woken (change-evt), and the next thread that takes the lock closes
;; the connections with INTERNAL_ERROR (end-if-dead!).

(require racket/list
         ffi/unsafe/atomic
         ffi/unsafe/schedule
         openssl/private/kill-safe-lock
         (only-in "../../wire/util/error.rkt" INTERNAL_ERROR CONNECTION_REFUSED)
         "../../wire/util/packet.rkt"
         "../../crypto/util/interface.rkt"
         "../../tls/util/interface.rkt"
         "../../udp/util/interface.rkt"
         "../../conn/util/config.rkt"
         "../../conn/util/conn.rkt"
         "../../conn/util/stateless.rkt"
         "../util/dispatch.rkt")

(provide make-quic-endpoint
         quic-endpoint?
         quic-endpoint-local-address
         quic-endpoint-close
         quic-endpoint-abandon
         quic-connect
         quic-accept
         quic-accept-evt
         quic-connection?
         quic-connection-open-stream
         quic-connection-accept-stream
         quic-connection-close
         quic-connection-wait
         quic-connection-closed-evt
         quic-connection-error
         quic-connection-peer
         quic-connection-tls-info
         quic-connection-migrate
         quic-connection-engine
         quic-connection-stream-count
         quic-endpoint-call)

(define-logger quic)

;; Bytes of stream data a writer may have buffered before write blocks
(define WRITE-LIMIT (* 1024 1024))

(struct endpoint (udp crypto tls config server? retry? socket family
                  [extra-sockets #:mutable]         ; client: sockets opened for migration, by index from 1
                  lock wake                         ; the lock on all engine state; posted to wake the thread
                  routes                            ; connection ID (bytes) -> connection
                  [conns #:mutable]                 ; all connections
                  backlog                           ; server: accept-queue of the connections not yet accepted
                  max-connections accept-backlog    ; server: see make-quic-endpoint
                  [established #:mutable]           ; server: connections counted against max-connections
                  token-key reset-key
                  [closed? #:mutable]
                  [thread #:mutable]
                  max-handshakes handshake-timeout  ; server: see make-quic-endpoint; the timeout in ms
                  [handshaking #:mutable]           ; server: connections whose handshake is not complete
                  max-per-address                   ; server: of those, at most this many from one address
                  by-address                        ; server: address key -> those connections, newest first
                  by-peer                           ; peer address (path) -> the connections on it
                  used-tokens                       ; server: Retry token -> when it was issued (ms), once used
                  [token-floor #:mutable]           ; server: Retry tokens issued at or before this are refused
                  [working-on #:mutable]            ; the connection whose engine the lock holder runs (guarded), or #f
                  token-cache-size
                  [tokens #:mutable]                ; client: (cons server token) from NEW_TOKEN frames, newest first
                  custodian))                       ; the one current when the endpoint was made: see in-custodian

(define (quic-endpoint? v) (endpoint? v))

(struct connection (ep conn
                    [routes #:mutable]              ; the connection IDs routed to it
                    handshake                       ; semaphore posted once, when the handshake completes or fails
                    [done? #:mutable]               ; handshake complete or failed
                    closed                          ; semaphore posted when the connection is closed
                    streams                         ; id -> stream-state, for streams the engine still has
                    [incoming #:mutable]            ; peer streams not yet accepted: (list in out), oldest first
                    incoming-ready                  ; semaphore: 1 while incoming is not empty, else 0
                    stream-wait                     ; signal: more streams may be opened, or the connection is over
                    created                         ; when it was made (ms)
                    [peer #:mutable]                ; the peer address it is listed under in by-peer, or #f
                    address-key                     ; server: its key in by-address
                    server                          ; client: what NEW_TOKEN tokens are kept under, (cons name address)
                    [tokens-seen #:mutable]         ; client: the tokens the peer has sent on it
                    [counted? #:mutable]            ; server: counted in the endpoint's established
                    [forgotten? #:mutable]          ; see forget!; leaves the endpoint's list in the same round
                    [broken? #:mutable])            ; its engine may be half-updated: see guarded
  #:authentic)

(define (quic-connection? v) (connection? v))
(define (quic-connection-engine qc) (connection-conn qc))

;; readable / writable: signals for those events, and for the end of the connection. in-end, out-closed?:
;; how the stream ended for its ports; written once and read with the endpoint's lock held, together
;; with the call of the engine that brings it, so that all threads that use a port see the same end.
;; in-end: #f, 'fin, (list 'reset code) (the engine hands both out once and may forget the stream), or
;; 'closed: the input port was closed.
(struct stream-state (id readable writable [in-end #:mutable] [out-closed? #:mutable]))

;; What threads wait on for a change of the engine's state. Any number of threads may wait, for
;; different things (several readers or writers of one stream), so a signal never picks one: it wakes
;; all who wait, and each looks at the state again. Both operations are used with the endpoint's lock
;; held, signal-evt together with the look at the state that found nothing, so no change is missed.
;; waiters: the semaphore of those who wait, or #f
(struct signal ([waiters #:mutable]) #:authentic)
(define (make-signal) (signal #f))

(define (signal-evt s)
  (unless (signal-waiters s) (set-signal-waiters! s (make-semaphore 0)))
  (semaphore-peek-evt (signal-waiters s)))

(define (signal-all! s)
  (define w (signal-waiters s))
  ;; atomic: a thread killed between the two would leave a posted semaphore, on which nobody waits
  (when w (call-as-atomic (lambda () (set-signal-waiters! s #f) (semaphore-post w)))))

;; A client connection's network path: which of the endpoint's sockets (0: the first) and the peer's
;; address. A server connection's address is the client's udp-address (the server has one socket).
(struct path (socket peer) #:transparent)

(define (socket-of ep i) (if (zero? i) (endpoint-socket ep) (cdr (assv i (endpoint-extra-sockets ep)))))

;; The connections whose handshake completed and that quic-accept has not taken yet: a queue that is
;; itself the event of quic-accept-evt. It is ready whenever the queue is not empty, whatever the
;; endpoint thread does at that moment, and selecting it takes the oldest connection. Every change is
;; made in atomic mode and taking one is part of selecting the event, so a thread that is killed,
;; stopped by a break, or selects another event leaves the queue whole.
;; front: oldest first; back: newest first; arrival: posted (and replaced) when a connection is added
(struct accept-queue ([front #:mutable] [back #:mutable] [count #:mutable] [arrival #:mutable])
  #:authentic
  #:property prop:evt
  (unsafe-poller
   (lambda (q wakeups)
     (when (null? (accept-queue-front q))
       (set-accept-queue-front! q (reverse (accept-queue-back q)))
       (set-accept-queue-back! q '()))
     (define l (accept-queue-front q))
     (cond
       [(null? l) (values #f (replace-evt (semaphore-peek-evt (accept-queue-arrival q)) (lambda (_) q)))]
       ;; with wakeups, only whether it is ready is asked
       [wakeups (values (list (car l)) #f)]
       [else
        (set-accept-queue-front! q (cdr l))
        (set-accept-queue-count! q (sub1 (accept-queue-count q)))
        (values (list (car l)) #f)]))))

(define (make-accept-queue) (accept-queue '() '() 0 (make-semaphore 0)))

(define (accept-queue-add! q qc)
  (call-as-atomic
   (lambda ()
     (set-accept-queue-back! q (cons qc (accept-queue-back q)))
     (set-accept-queue-count! q (add1 (accept-queue-count q)))
     (define arrival (accept-queue-arrival q))
     (set-accept-queue-arrival! q (make-semaphore 0))
     (semaphore-post arrival))))

(define (accept-queue-clear! q)
  (call-as-atomic
   (lambda ()
     (set-accept-queue-front! q '())
     (set-accept-queue-back! q '())
     (set-accept-queue-count! q 0))))

;; ---- creation

;; server?: accept connections; retry?: a server sends Retry to check client addresses first.
;; family / ip / port: where the socket is bound.
;; max-handshakes: a server with this many connections whose handshake is not complete answers a
;; first Initial with Retry, as with retry? #t (an Initial is not authenticated and its source address
;; may be forged: without the limit every such datagram costs a connection). There are never more
;; than twice as many: an Initial that brings a valid token then takes the place of another such
;; connection (see make-room!). Below the limit nothing changes.
;; max-handshakes-per-address: of those connections, how many may come from one address (an IPv4
;; address, or the first 64 bits of an IPv6 address; any port); default: a quarter of max-handshakes.
;; At that number an Initial from the address must answer a Retry, and then is taken only in place
;; of a connection from the same address that has not shown it owns the address. So one address
;; holds at most that many of the 2 x max-handshakes places.
;; A Retry token is taken once (RFC 9000 §8.1.4).
;; handshake-timeout: seconds after which a server gives up a connection whose handshake is not
;; complete, without sending anything (the idle timeout is restarted by every packet and may be off).
;; max-connections: how many connections with a complete handshake a server holds, from any address,
;; until they are closed. At that number it answers a first Initial with CONNECTION_REFUSED (RFC 9000
;; §5.2.2), and closes with the same code a connection whose handshake was under way and completes then.
;; accept-backlog: while this many of them wait for quic-accept, first Initials are not answered, as
;; a TCP listener does: the client sends its Initial again (after about 1 s, 3 s, 7 s) and gets in once
;; the application has accepted some, or gives up after its own timeout. No connection is refused or
;; closed for the backlog, however late the accepting thread runs: the handshakes that were under way
;; complete and wait too, so at most accept-backlog + 2 x max-handshakes connections wait. Default:
;; twice max-handshakes.
;; What a connection may hold in memory is in the quic-config: received data not read yet
;; (reassembly-factor x initial_max_data), CRYPTO data (crypto-buffer-limit).
;; token-cache-size: how many address validation tokens (NEW_TOKEN, RFC 9000 §8.1.3) a client keeps, in
;; all; each is sent once, on the next connection to the same server name and address, so that the
;; server need not send a Retry. 0: none is kept (a token lets the server link the two connections).
(define (make-quic-endpoint #:udp udp #:crypto crypto #:tls tls
                            #:config [config default-quic-config]
                            #:server? [server? #f] #:retry? [retry? #f]
                            #:family [family 4] #:ip [ip #f] #:port [port 0]
                            #:reset-key [reset-key #f]
                            #:max-handshakes [max-handshakes 256]
                            #:max-handshakes-per-address [max-per-address #f]
                            #:handshake-timeout [handshake-timeout 10]
                            #:max-connections [max-connections 4096]
                            #:accept-backlog [accept-backlog #f]
                            #:token-cache-size [token-cache-size 64])
  (unless (exact-positive-integer? max-handshakes)
    (raise-argument-error 'make-quic-endpoint "exact-positive-integer?" max-handshakes))
  (unless (or (not max-per-address) (exact-positive-integer? max-per-address))
    (raise-argument-error 'make-quic-endpoint "(or/c #f exact-positive-integer?)" max-per-address))
  (unless (and (real? handshake-timeout) (positive? handshake-timeout))
    (raise-argument-error 'make-quic-endpoint "(and/c real? positive?)" handshake-timeout))
  (unless (exact-positive-integer? max-connections)
    (raise-argument-error 'make-quic-endpoint "exact-positive-integer?" max-connections))
  (unless (or (not accept-backlog) (exact-positive-integer? accept-backlog))
    (raise-argument-error 'make-quic-endpoint "(or/c #f exact-positive-integer?)" accept-backlog))
  (unless (exact-nonnegative-integer? token-cache-size)
    (raise-argument-error 'make-quic-endpoint "exact-nonnegative-integer?" token-cache-size))
  (define socket ((quic-udp-open udp) #:family family #:ip ip #:port port))
  (define rand (quic-crypto-random-bytes crypto))
  (define ep (endpoint udp crypto tls config server? retry? socket family '()
                       (make-kill-safe-lock) (make-semaphore 0)
                       (make-hash) '() (make-accept-queue)
                       max-connections (or accept-backlog (* 2 max-handshakes)) 0
                       (rand 16) (or reset-key (rand 32))
                       #f #f
                       max-handshakes (* 1000.0 handshake-timeout) 0
                       (or max-per-address (max 1 (quotient max-handshakes 4)))
                       (make-hash) (make-hash) (make-hash) -inf.0 #f
                       token-cache-size '() (current-custodian)))
  (set-endpoint-extra-sockets! ep '())
  (set-endpoint-thread! ep (thread (lambda () (run ep))))
  ep)

;; What belongs to the endpoint (TLS sessions, sockets) is made under the endpoint's custodian, not
;; the one of the thread that happens to ask: a connection outlives the thread that opened it.
(define (in-custodian ep thunk) (parameterize ([current-custodian (endpoint-custodian ep)]) (thunk)))

(define (quic-endpoint-local-address ep) ((udp-socket-local-address (endpoint-socket ep))))

(define (now) (current-inexact-milliseconds))

;; runs thunk with the lock held and breaks disabled; payload says what the thunk works on: the
;; connection, or a symbol for the endpoint as a whole (see taken-over!)
(define (call-locked ep payload thunk)
  (parameterize-break #f
    (call-with-kill-safe-lock (endpoint-lock ep) payload (lambda (dead) (taken-over! ep dead))
                              (lambda ()
                                (set-endpoint-working-on! ep #f)
                                (end-if-dead! ep)
                                (thunk)))))

;; runs thunk with the lock held and breaks disabled, then wakes the endpoint thread. A thunk that
;; changes one connection's engine names it with #:connection: if the thread is killed in the
;; thunk, that connection is then closed (see taken-over!).
(define (quic-endpoint-call ep thunk #:connection [qc #f])
  (begin0 (call-locked ep (or qc 'endpoint) thunk)
          (semaphore-post (endpoint-wake ep))))

;; read-only?: thunk only reads the engine, so a kill in it leaves nothing half-updated
(define (with-conn qc thunk #:read-only? [read-only? #f])
  (define ep (connection-ep qc))
  (begin0 (call-locked ep (if read-only? 'read-only qc) thunk)
          (semaphore-post (endpoint-wake ep))))

;; The lock was taken over from a thread that died holding it; dead is what that thread worked
;; on. A connection is closed with INTERNAL_ERROR and its streams' waiters see the close; its
;; engine may be half-updated (see guarded). Endpoint-wide work (the endpoint thread, close) runs
;; each connection's engine under `guarded`, which records the connection in working-on: a holder
;; killed there leaves it, and that connection is treated the same way. Other endpoint-wide work (a
;; quic-endpoint-call without #:connection, a new connection) and read-only calls are only reported.
(define KILLED-REASON "a thread was killed while it used the connection")
(define (taken-over! ep dead)
  (cond
    [(connection? dead)
     (unless (connection-broken? dead)
       (log-quic-error "~a; closing it with INTERNAL_ERROR" KILLED-REASON)
       (set-connection-broken?! dead #t))
     (guarded ep dead (void)
              (lambda () (conn-close! (connection-conn dead) INTERNAL_ERROR KILLED-REASON (now) #:app? #f)))
     (wake-all-streams! dead)]
    [(connection? (endpoint-working-on ep)) (taken-over! ep (endpoint-working-on ep))]
    [(eq? dead 'read-only) (void)]
    [else
     (log-quic-error "a thread was killed while it held the endpoint lock (~a)" dead)]))

;; Called with the lock held. An endpoint whose thread has died cannot go on: nobody receives, sends or
;; runs timers. It is closed, and so are its connections, with the reason; the peers get no packet
;; (the sockets went with the thread's custodian) and find out as after quic-endpoint-abandon.
(define DEAD-REASON "the endpoint's thread was killed")
(define (end-if-dead! ep)
  (when (and (not (endpoint-closed? ep)) (dead? ep))
    (log-quic-error "~a; closing its connections" DEAD-REASON)
    (for ([qc (in-list (endpoint-conns ep))] #:unless (connection-forgotten? qc))
      (guarded ep qc (void)
               (lambda () (conn-close! (connection-conn qc) INTERNAL_ERROR DEAD-REASON (now) #:app? #f)))
      (forget! ep qc))
    (end! ep)))

(define (dead? ep)
  (define t (endpoint-thread ep))      ; #f: the thread itself is quicker than make-quic-endpoint
  (and t (thread-dead? t)))

;; ready once the endpoint's thread is dead, also after quic-endpoint-close
(define (dead-evt ep) (thread-dead-evt (endpoint-thread ep)))

;; what waits for a change that the signal s tells; with the lock held, as signal-evt
(define (change-evt qc s) (choice-evt (signal-evt s) (dead-evt (connection-ep qc))))

;; with the lock held and all connections forgotten: nothing of the endpoint can be used any more
(define (end! ep)
  (set-endpoint-conns! ep '())
  (accept-queue-clear! (endpoint-backlog ep))
  (set-endpoint-closed?! ep #t)
  ((udp-socket-close (endpoint-socket ep)))
  (for ([i+sock (in-list (endpoint-extra-sockets ep))]) ((udp-socket-close (cdr i+sock)))))

(define (check-endpoint-open who ep)
  (when (endpoint-closed? ep)
    (raise (exn:fail:network (format "~a: the endpoint is closed" who) (current-continuation-marks)))))

;; (thunk), engine code for qc run with the lock held; qc is working-on meanwhile. An error (a bug:
;; the engine turns what a peer does wrong into a close) is reported and costs this connection
;; only: it is closed with INTERNAL_ERROR, and the result is default. The engine may be half-updated
;; then, as after a killed thread; when such a broken connection fails again it is forgotten
;; without a packet.
(define (guarded ep qc default thunk)
  (set-endpoint-working-on! ep qc)
  (begin0
    (with-handlers ([exn:fail? (lambda (e) (engine-failed! ep qc e) default)]) (thunk))
    (set-endpoint-working-on! ep #f)))

(define (engine-failed! ep qc e)
  (cond
    [(connection-forgotten? qc) (void)]
    [(connection-broken? qc)
     (log-quic-error "connection given up: ~a" (exn-message e))
     (forget! ep qc)]
    [else
     (log-quic-error "connection failed, closing it with INTERNAL_ERROR: ~a" (exn-message e))
     (set-connection-broken?! qc #t)
     (guarded ep qc (void)
              (lambda ()
                (conn-close! (connection-conn qc) INTERNAL_ERROR "internal error" (now) #:app? #f)
                (send-all! ep qc)))
     (wake-all-streams! qc)]))

;; ---- the endpoint thread

(define (run ep)
  (let loop ()
    ;; one round, and what to wait for next; #f once the endpoint is closed (checked with the lock
    ;; held: closing takes it too)
    (define evts
      (with-handlers ([exn:fail? (lambda (e)
                                   ;; a bug, not the network: reported, and the endpoint goes on
                                   (log-quic-error "endpoint step: ~a" (exn-message e))
                                   (list (alarm-evt (+ (now) 100)) (endpoint-wake ep)))])
        (call-locked
         ep 'endpoint-thread
         (lambda ()
           (and (not (endpoint-closed? ep))
                (let ([deadline (step! ep)])
                  (list* (endpoint-wake ep)
                         (if deadline (alarm-evt deadline) never-evt)
                         (for/list ([sock (in-list (cons (endpoint-socket ep) (map cdr (endpoint-extra-sockets ep))))])
                           ((udp-socket-ready-evt sock))))))))))
    (when evts
      (apply sync evts)
      (loop))))

(define (refuse! ep qc)
  (define c (connection-conn qc))
  (log-quic-warning "connection from ~a refused: ~a open, ~a not accepted" (udp-address->string (conn-peer-address c))
                    (endpoint-established ep) (accept-queue-count (endpoint-backlog ep)))
  (uncount! ep qc)
  (conn-close! c CONNECTION_REFUSED "too many connections" (now) #:app? #f))

;; One round with the lock held: datagrams in, timers, events out, datagrams out. Returns the next
;; deadline.
(define (step! ep)
  (receive-all! ep)
  (define t (now))
  (for ([qc (in-list (endpoint-conns ep))] #:unless (connection-forgotten? qc))
    (guarded ep qc (void)
             (lambda ()
               (define c (connection-conn qc))
               (define due (conn-next-timeout c t))
               (when (and due (<= due t)) (conn-handle-timeout! c t))
               (process-events! ep qc)
               (send-all! ep qc))))
  ;; connections that are gone, and handshakes that took too long
  (define-values (gone live)
    (partition (lambda (qc) (or (connection-forgotten? qc)
                                (eq? 'closed (conn-state (connection-conn qc)))
                                (and (handshaking? qc) (>= t (handshake-deadline ep qc)))))
               (endpoint-conns ep)))
  (for ([qc (in-list gone)] #:unless (connection-forgotten? qc)) (forget! ep qc))
  (set-endpoint-conns! ep live)
  (set-endpoint-handshaking! ep (for/sum ([qc (in-list live)]) (if (handshaking? qc) 1 0)))
  (for/fold ([d #f]) ([qc (in-list live)])
    (define x (guarded ep qc #f (lambda () (conn-next-timeout (connection-conn qc) (now)))))
    (define y (and (handshaking? qc) (handshake-deadline ep qc)))
    (define d1 (if (and x (or (not d) (< x d))) x d))
    (if (and y (or (not d1) (< y d1))) y d1)))

;; a server connection whose handshake is not complete
(define (handshaking? qc)
  (define c (connection-conn qc))
  (and (eq? 'server (conn-role c)) (not (conn-handshake-complete? c))))

(define (handshake-deadline ep qc) (+ (connection-created qc) (endpoint-handshake-timeout ep)))

(define (receive-all! ep)
  (for ([i+sock (in-list (cons (cons 0 (endpoint-socket ep)) (endpoint-extra-sockets ep)))])
    (define sock (cdr i+sock))
    (let loop ([n 0])
      (define-values (bs from ecn) ((udp-socket-receive sock)))
      (when bs
        ;; a client sees its paths as (socket, server address)
        (dispatch! ep bs (if (endpoint-server? ep) from (path (car i+sock) from)) ecn)
        (when (< n 1000) (loop (add1 n)))))))

(define (dispatch! ep bs from ecn)
  (define cid-len (quic-config-cid-length (endpoint-config ep)))
  (define-values (kind dcid) (datagram-kind bs cid-len))
  (define qc (and dcid (hash-ref (endpoint-routes ep) dcid #f)))
  ;; A datagram for no connection ID of ours may be a stateless reset (its "connection ID" is
  ;; random): the connections whose peer is at that address compare it with their peer's tokens (RFC
  ;; 9000 §10.3.1), and do nothing else with it: it belongs to none of them, so none counts it as
  ;; received (§8.1).
  (define reset?
    (and (not qc) (eq? kind 'short)
         (for/fold ([hit? #f]) ([qc (in-list (hash-ref (endpoint-by-peer ep) from '()))])
           (or (guarded ep qc #f (lambda () (conn-stateless-reset! (connection-conn qc) bs (now)))) hit?))))
  (cond
    [qc (guarded ep qc (void)
                 (lambda ()
                   (conn-receive! (connection-conn qc) bs (now) #:from from #:ecn ecn)
                   (update-routes! ep qc)))]
    [reset? (void)]
    [(not (endpoint-server? ep)) (void)]
    [(and (eq? kind 'initial) (>= (bytes-length bs) 1200))
     (with-handlers ([exn:fail? (lambda (e) (log-quic-error "cannot make a connection: ~a" (exn-message e)))])
       (accept-initial! ep bs from ecn))]
    [(and (eq? kind 'other-version) (>= (bytes-length bs) 1200))
     (define-values (h next) (parse-packet bs 0 (bytes-length bs) #:short-dcid-length cid-len))
     (send-to! ep (version-negotiation-datagram (endpoint-crypto ep) (unsupported-version-dcid h) (unsupported-version-scid h)) from #f)]
    [(eq? kind 'short)
     (define r (stateless-reset-datagram (endpoint-crypto ep) (endpoint-reset-key ep) dcid (bytes-length bs)))
     (when r (send-to! ep r from #f))]
    [else (void)]))

;; what tokens are bound to: a Retry token to the IP address and port, a NEW_TOKEN token to the IP
;; address (a later connection comes from another port; one from another address must not count as
;; validated, RFC 9000 §8.1.3)
(define (address-bytes a) (bytes-append (udp-address-ip a) (integer->integer-bytes (udp-address-port a) 2 #f #t)))

;; what the limit per address counts by: the IPv4 address (also when it comes mapped into IPv6), or
;; the first 64 bits of an IPv6 address; not the port
(define (address-key a)
  (define ip (udp-address-ip a))
  (cond
    [(= 4 (bytes-length ip)) ip]
    [(equal? (subbytes ip 0 12) #"\0\0\0\0\0\0\0\0\0\0\377\377") (subbytes ip 12)]
    [else (subbytes ip 0 8)]))

(define (accept-initial! ep bs from ecn)
  (define crypto (endpoint-crypto ep))
  (define t (now))
  (define-values (dcid scid token) (initial-packet-info bs))
  (define-values (kind odcid issued) (if dcid (check-client-token ep from token t) (values #f #f #f)))
  (define key (address-key from))
  ;; an Initial without a valid token must answer a Retry when the server asks every client to, when
  ;; many handshakes are under way, or when many are from its address
  (define busy? (or (endpoint-retry? ep) (>= (endpoint-handshaking ep) (endpoint-max-handshakes ep))))
  (cond
    [(not dcid) (void)]
    ;; RFC 9000 §8.1.4: a Retry token makes one connection
    [(and (eq? kind 'retry) (retry-token-used? ep token issued)) (void)]
    [(max-connections-reached? ep) (send-to! ep (refusal-datagram crypto dcid scid) from #f)]
    [(backlog-full? ep) (void)]     ; the client sends its Initial again
    [(and (not kind) (or busy? (>= (length (handshaking-from ep key)) (endpoint-max-per-address ep))))
     (define retry-scid ((quic-crypto-random-bytes crypto) (quic-config-cid-length (endpoint-config ep))))
     (send-to! ep (retry-datagram crypto (endpoint-token-key ep) (address-bytes from) dcid scid retry-scid t) from #f)]
    [(not (make-room! ep key)) (void)]
    [else
     (when (eq? kind 'retry) (remember-retry-token! ep token issued t))
     (set-endpoint-handshaking! ep (add1 (endpoint-handshaking ep)))   ; counted again in step!
     (define c (make-server-conn #:config (endpoint-config ep) #:crypto crypto #:tls (endpoint-tls ep)
                                 #:original-dcid (or odcid dcid) #:client-scid scid #:address from #:now t
                                 #:reset-key (endpoint-reset-key ep)
                                 #:retry-scid (and odcid dcid)
                                 #:validated? (and kind #t)
                                 #:new-token (make-new-token crypto (endpoint-token-key ep) (udp-address-ip from) t)))
     (define qc (new-connection ep c #:address-key key))
     (hash-update! (endpoint-by-address ep) key (lambda (l) (cons qc l)) '())
     (guarded ep qc (void)
              (lambda ()
                (conn-receive! c bs t #:from from #:ecn ecn)
                (update-routes! ep qc)))]))

(define (backlog-full? ep) (>= (accept-queue-count (endpoint-backlog ep)) (endpoint-accept-backlog ep)))

(define (max-connections-reached? ep) (>= (endpoint-established ep) (endpoint-max-connections ep)))

;; as check-token*, for a token of either kind
(define (check-client-token ep from token t)
  (define crypto (endpoint-crypto ep))
  (define-values (kind odcid issued) (check-token* crypto (endpoint-token-key ep) (address-bytes from) token t))
  (if (eq? kind 'retry)
      (values kind odcid issued)
      (let-values ([(kind odcid issued) (check-token* crypto (endpoint-token-key ep) (udp-address-ip from) token t)])
        (if (eq? kind 'new-token) (values kind odcid issued) (values #f #f #f)))))

;; ---- server: room for a new connection among those whose handshake is not complete

;; the connections from the addresses of `key` whose handshake is not complete, newest first
(define (handshaking-from ep key)
  (filter handshaking? (hash-ref (endpoint-by-address ep) key '())))

(define (unvalidated? qc) (not (conn-address-validated? (connection-conn qc))))

(define (oldest qcs) (and (pair? qcs) (argmin connection-created qcs)))

;; Whether a connection from `key` may be added, giving up another one if that is what it takes.
;; Called for an Initial that needs no Retry or has answered one (its address is real).
;;  - Its address has max-handshakes-per-address already: the oldest of them that has not shown it
;;    owns the address goes (an Initial with a forged source address made it); when all of them have,
;;    the newcomer is refused: one real address does not take more places than that.
;;  - There are 2 x max-handshakes in all: the oldest one that has not shown it owns its address
;;    goes; when all have, the oldest one of the address that holds the most. The newcomer is
;;    never refused for this: whoever fills the places loses them first.
;; A connection given up is forgotten without a packet, as after the handshake timeout.
(define (make-room! ep key)
  (define mine (handshaking-from ep key))
  (and (or (< (length mine) (endpoint-max-per-address ep))
           (evict! ep (oldest (filter unvalidated? mine))))
       (or (< (endpoint-handshaking ep) (* 2 (endpoint-max-handshakes ep)))
           (let ([all (for/list ([(k l) (in-hash (endpoint-by-address ep))]) (filter handshaking? l))])
             (or (evict! ep (oldest (filter unvalidated? (apply append all))))
                 (evict! ep (oldest (argmax length (cons '() all)))))))))

;; #f for #f: nothing to give up
(define (evict! ep qc)
  (and qc
       (begin
         (log-quic-debug "handshake from ~a given up for a newer one" (udp-address->string (conn-peer-address (connection-conn qc))))
         (forget! ep qc)
         (set-endpoint-handshaking! ep (max 0 (sub1 (endpoint-handshaking ep))))
         #t)))

(define (leave-by-address! ep qc)
  (define key (connection-address-key qc))
  (when key
    (define l (remq qc (hash-ref (endpoint-by-address ep) key '())))
    (if (null? l) (hash-remove! (endpoint-by-address ep) key) (hash-set! (endpoint-by-address ep) key l))))

;; ---- server: a Retry token is taken once (RFC 9000 §8.1.4). The tokens used are remembered while
;; they could be used again, at most 4 x max-handshakes of them: when there are more, the ones issued
;; first are forgotten and every token issued at or before them is refused from then on (a client
;; answers a Retry at once, so its token is among the newest).

(define (retry-token-used? ep token issued)
  (or (<= issued (endpoint-token-floor ep))
      (and (hash-ref (endpoint-used-tokens ep) token #f) #t)))

(define (remember-retry-token! ep token issued t)
  (define used (endpoint-used-tokens ep))
  (define limit (* 4 (endpoint-max-handshakes ep)))
  (when (>= (hash-count used) limit)
    (forget-tokens! ep (- t RETRY-TOKEN-LIFETIME))          ; too old to be taken anyway
    (when (>= (hash-count used) limit)
      (define times (sort (hash-values used) <))
      (forget-tokens! ep (list-ref times (quotient limit 4)))))
  (hash-set! used token issued))

(define (forget-tokens! ep floor)
  (define used (endpoint-used-tokens ep))
  (set-endpoint-token-floor! ep (max floor (endpoint-token-floor ep)))
  (for ([token (in-list (for/list ([(k v) (in-hash used)] #:when (<= v floor)) k))])
    (hash-remove! used token)))

;; ---- client: tokens from NEW_TOKEN frames (RFC 9000 §8.1.3)

;; a first Initial of 1200 bytes must have room for its token and CRYPTO data
(define MAX-TOKEN-LENGTH 512)

;; A server that wrongly takes a packet for lost sends its NEW_TOKEN frame again, maybe after the token
;; was used; only the first one counts (RFC 9000 §19.7: the client discards duplicates, which would
;; link two connections). Each connection remembers what it was given, and gives no more than fits
;; in the cache.
(define (remember-token! ep qc token)
  (define size (endpoint-token-cache-size ep))
  (define seen (connection-tokens-seen qc))
  (when (and (connection-server qc) (< (length seen) size) (<= 1 (bytes-length token) MAX-TOKEN-LENGTH)
             (not (member token seen)))
    (set-connection-tokens-seen! qc (cons token seen))
    (define l (cons (cons (connection-server qc) token) (endpoint-tokens ep)))
    (set-endpoint-tokens! ep (if (> (length l) size) (take l size) l))))

;; the newest token for server, which leaves the cache (a client sends a token once), or #""
(define (take-token! ep server)
  (define e (assoc server (endpoint-tokens ep)))
  (cond
    [e (set-endpoint-tokens! ep (remq e (endpoint-tokens ep))) (cdr e)]
    [else #""]))

;; ---- the endpoint's connections

(define (new-connection ep c #:address-key [key #f] #:server [server #f])
  (define qc (connection ep c '() (make-semaphore 0) #f (make-semaphore 0) (make-hasheqv) '() (make-semaphore 0)
                         (make-signal) (now)
                         #f key server '() #f #f #f))
  (set-endpoint-conns! ep (cons qc (endpoint-conns ep)))
  (update-routes! ep qc)
  qc)

;; by-peer follows the address of the connection's peer
(define (update-peer! ep qc)
  (define a (conn-peer-address (connection-conn qc)))
  (unless (equal? a (connection-peer qc))
    (leave-by-peer! ep qc)
    (hash-update! (endpoint-by-peer ep) a (lambda (l) (cons qc l)) '())
    (set-connection-peer! qc a)))

(define (leave-by-peer! ep qc)
  (define a (connection-peer qc))
  (when a
    (define l (remq qc (hash-ref (endpoint-by-peer ep) a '())))
    (if (null? l) (hash-remove! (endpoint-by-peer ep) a) (hash-set! (endpoint-by-peer ep) a l))
    (set-connection-peer! qc #f)))

;; the routing table follows the connection IDs the connection uses
(define (update-routes! ep qc)
  (update-peer! ep qc)
  (define now-routes (conn-routing-cids (connection-conn qc)))
  (unless (equal? now-routes (connection-routes qc))
    (for ([cid (in-list (connection-routes qc))] #:unless (member cid now-routes))
      (hash-remove! (endpoint-routes ep) cid))
    (for ([cid (in-list now-routes)]) (hash-set! (endpoint-routes ep) cid qc))
    (set-connection-routes! qc now-routes)))

;; the connection no longer counts against max-connections
(define (uncount! ep qc)
  (when (connection-counted? qc)
    (set-connection-counted?! qc #f)
    (set-endpoint-established! ep (sub1 (endpoint-established ep)))))

;; the connection leaves the endpoint: no datagram reaches it any more, and it cannot be used,
;; whatever state its engine is in
(define (forget! ep qc)
  (set-connection-forgotten?! qc #t)
  (uncount! ep qc)
  (conn-release! (connection-conn qc))
  (for ([cid (in-list (connection-routes qc))]) (hash-remove! (endpoint-routes ep) cid))
  (set-connection-routes! qc '())
  (leave-by-peer! ep qc)
  (leave-by-address! ep qc)
  (finish-handshake-wait! qc)
  (semaphore-post (connection-closed qc))
  (wake-all-streams! qc))

(define (send-to! ep bs to ecn)
  (if (path? to)
      ((udp-socket-send (socket-of ep (path-socket to))) bs (path-peer to) ecn)
      ((udp-socket-send (endpoint-socket ep)) bs to ecn)))

(define (send-all! ep qc)
  (define c (connection-conn qc))
  (let loop ([n 0])
    (define-values (bs to ecn) (conn-next-datagram! c (now)))
    (when bs
      (send-to! ep bs to ecn)
      (when (< n 256) (loop (add1 n))))))

;; ---- connection events to the application

(define (finish-handshake-wait! qc)
  (unless (connection-done? qc)
    (set-connection-done?! qc #t)
    (semaphore-post (connection-handshake qc))))

(define (wake-all-streams! qc)
  (for ([s (in-hash-values (connection-streams qc))])
    (signal-all! (stream-state-readable s))
    (signal-all! (stream-state-writable s)))
  (signal-all! (connection-stream-wait qc)))

(define (new-stream-state! qc id)
  (hash-ref! (connection-streams qc) id (lambda () (stream-state id (make-signal) (make-signal) #f #f))))

;; events for a stream already forgotten (or never handed to the application) are dropped
(define (signal-stream! qc id get)
  (define s (hash-ref (connection-streams qc) id #f))
  (when s (signal-all! (get s))))

;; streams the endpoint keeps state for (they leave once both directions are done)
(define (quic-connection-stream-count qc)
  (with-conn qc #:read-only? #t (lambda () (hash-count (connection-streams qc)))))

(define (process-events! ep qc)
  (define c (connection-conn qc))
  (update-routes! ep qc)
  (for ([ev (in-list (conn-take-events! c))])
    (case (car ev)
      [(handshake-complete)
       (leave-by-address! ep qc)
       (finish-handshake-wait! qc)
       (when (endpoint-server? ep)
         (cond
           [(max-connections-reached? ep) (refuse! ep qc)]
           [else
            (set-connection-counted?! qc #t)
            (set-endpoint-established! ep (add1 (endpoint-established ep)))
            (accept-queue-add! (endpoint-backlog ep) qc)]))]
      [(closed)
       (finish-handshake-wait! qc)
       (wake-all-streams! qc)]
      [(new-stream)
       (define id (cadr ev))
       (define waiting (connection-incoming qc))
       (set-connection-incoming! qc (append waiting (list (stream-ports qc id))))
       (when (null? waiting)
         (semaphore-try-wait? (connection-incoming-ready qc))
         (semaphore-post (connection-incoming-ready qc)))]
      [(readable reset) (signal-stream! qc (cadr ev) stream-state-readable)]
      [(writable stop-sending) (signal-stream! qc (cadr ev) stream-state-writable)]
      [(stream-closed)
       (define s (hash-ref (connection-streams qc) (cadr ev) #f))
       (when s
         (hash-remove! (connection-streams qc) (cadr ev))
         (signal-all! (stream-state-readable s))
         (signal-all! (stream-state-writable s)))]
      [(streams-available) (signal-all! (connection-stream-wait qc))]
      [(new-token) (remember-token! ep qc (cadr ev))]
      [else (void)])))

;; ---- application API

(define (quic-endpoint-close ep)
  (call-locked
   ep 'quic-endpoint-close
   (lambda ()
     (for ([qc (in-list (endpoint-conns ep))])
       (guarded ep qc (void)
                (lambda ()
                  (conn-close! (connection-conn qc) 0 "endpoint closed" (now))
                  (send-all! ep qc)))
       (forget! ep qc))
     (end! ep)))
  (semaphore-post (endpoint-wake ep)))

;; Stops at once without telling the peers (as when the process dies): no CONNECTION_CLOSE; the
;; peers find out by their idle timeout, or a stateless reset from whoever gets the port next.
(define (quic-endpoint-abandon ep)
  (call-locked
   ep 'quic-endpoint-abandon
   (lambda ()
     (for ([qc (in-list (endpoint-conns ep))]) (forget! ep qc))
     (end! ep)))
  (semaphore-post (endpoint-wake ep)))

;; A client connection; waits for the handshake (or, with wait? #f, returns at once: with 0-RTT in
;; the config and a ticket, streams can be used before it completes). host: a name or an address
;; literal. The connection belongs to the endpoint: it stays open when the caller's custodian is
;; shut down, until it is closed or its idle timeout. When this is left by an error or a break, nobody
;; has the connection, and it is closed.
(define (quic-connect ep host port #:server-name [server-name host] #:timeout [timeout 10] #:wait? [wait? #t])
  (define addr ((quic-udp-resolve (endpoint-udp ep)) host port #:family (endpoint-family ep)))
  (define server (cons server-name addr))
  (define breaks? (break-enabled))
  ;; a break is taken only while waiting, where the handler closes the connection
  (parameterize-break #f
    (define qc
      (quic-endpoint-call
       ep
       (lambda ()
         (check-endpoint-open 'quic-connect ep)
         (in-custodian
          ep
          (lambda ()
            (new-connection ep (make-client-conn #:config (endpoint-config ep) #:crypto (endpoint-crypto ep)
                                                 #:tls (endpoint-tls ep) #:server-name server-name
                                                 #:address (path 0 addr) #:now (now)
                                                 #:token (take-token! ep server))
                            #:server server))))))
    (when wait?
      (define done (choice-evt (connection-handshake qc) (dead-evt ep)))
      (unless (with-handlers ([(lambda (e) #t) (lambda (e) (quic-connection-close qc 0 "connect given up") (raise e))])
                (if breaks? (sync/timeout/enable-break timeout done) (sync/timeout timeout done)))
        (quic-connection-close qc 0 "handshake timeout")
        (raise (exn:fail:network "quic-connect: handshake timed out" (current-continuation-marks))))
      (with-conn qc #:read-only? #t (lambda () (check-not-failed 'quic-connect qc))))
    qc))

(define (check-not-failed who qc)
  (unless (open? qc)
    (raise (exn:fail:network (format "~a: connection closed: ~s" who (conn-error (connection-conn qc))) (current-continuation-marks)))))

;; it can still be used: neither closed by one of the peers nor forgotten
(define (open? qc)
  (and (not (connection-forgotten? qc))
       (memq (conn-state (connection-conn qc)) '(handshake established))
       #t))

;; server: the next connection whose handshake completed (it may have been closed since). Nothing
;; arrives after the endpoint is closed. The event is ready as long as a connection waits, also for
;; sync/timeout with 0; the oldest comes first.
(define (quic-accept ep) (sync (quic-accept-evt ep)))
(define (quic-accept-evt ep) (endpoint-backlog ep))

;; Opens a stream: (values in out); in is #f for a unidirectional stream. Waits while the peer's
;; stream limit is reached.
(define (quic-connection-open-stream qc #:bidi? [bidi? #t])
  (let loop ()
    (define id (with-conn qc (lambda ()
                               (check-not-failed 'quic-connection-open-stream qc)
                               (or (conn-open-stream! (connection-conn qc) #:bidi? bidi?)
                                   (change-evt qc (connection-stream-wait qc))))))
    (cond
      [(evt? id) (sync id) (loop)]
      [else (apply values (stream-ports qc id))])))

;; The next stream the peer opened: (values in out); out is #f for a unidirectional one. Streams that
;; arrived before the connection closed come first, then the error.
(define (quic-connection-accept-stream qc)
  (define ready (connection-incoming-ready qc))
  (define (next)
    ;; 'read-only: nothing of the engine changes. The semaphore follows the list also when a thread
    ;; is killed between the two updates.
    (call-locked (connection-ep qc) 'read-only
                 (lambda ()
                   (define l (connection-incoming qc))
                   (when (pair? l) (set-connection-incoming! qc (cdr l)))
                   (when (or (null? l) (null? (cdr l))) (semaphore-try-wait? ready))
                   (and (pair? l) (car l)))))
  (let loop ([closed? #f])
    (define ports (next))
    (cond
      [ports (apply values ports)]
      [closed? (raise (exn:fail:network "quic-connection-accept-stream: connection closed" (current-continuation-marks)))]
      [else (loop (sync (wrap-evt (semaphore-peek-evt ready) (lambda (_) #f))
                        (wrap-evt (quic-connection-closed-evt qc) (lambda (_) #t))))])))

(define (quic-connection-close qc [code 0] [reason ""])
  (with-conn qc (lambda () (conn-close! (connection-conn qc) code reason (now)))))

;; waits until the connection is closed (closing and draining periods over)
(define (quic-connection-wait qc) (sync (quic-connection-closed-evt qc)) (void))
;; (when the endpoint's thread is dead, so is every connection; see end-if-dead!)
(define (quic-connection-closed-evt qc)
  (choice-evt (semaphore-peek-evt (connection-closed qc)) (dead-evt (connection-ep qc))))

(define (quic-connection-error qc) (with-conn qc #:read-only? #t (lambda () (conn-error (connection-conn qc)))))
(define (quic-connection-peer qc)
  (define a (with-conn qc #:read-only? #t (lambda () (conn-peer-address (connection-conn qc)))))
  (if (path? a) (path-peer a) a))
(define (quic-connection-tls-info qc) (with-conn qc #:read-only? #t (lambda () (conn-tls-info (connection-conn qc)))))

;; client: moves the connection to a new local socket (a new port, as after a network change);
;; RFC 9000 §9.2. Returns the new local address.
(define (quic-connection-migrate qc)
  (define ep (connection-ep qc))
  (when (endpoint-server? ep) (raise-arguments-error 'quic-connection-migrate "a client connection"))
  ;; no break between the opening of the socket and its entry in the endpoint, which closes it
  (parameterize-break #f
    (define ip (udp-address-ip ((udp-socket-local-address (endpoint-socket ep)))))
    (define sock (in-custodian ep (lambda () ((quic-udp-open (endpoint-udp ep)) #:family (endpoint-family ep) #:ip ip))))
    (with-conn qc (lambda ()
                    (unless (open? qc) ((udp-socket-close sock)))
                    (check-not-failed 'quic-connection-migrate qc)
                    (define i (add1 (length (endpoint-extra-sockets ep))))
                    (set-endpoint-extra-sockets! ep (append (endpoint-extra-sockets ep) (list (cons i sock))))
                    (define c (connection-conn qc))
                    (conn-migrate! c (path i (path-peer (conn-peer-address c))) (now))))
    ((udp-socket-local-address sock))))

;; ---- streams as ports

;; (list in out) for stream id: in #f when we only send on it, out #f when we only receive
(define (stream-ports qc id)
  (define c (connection-conn qc))
  (define s (new-stream-state! qc id))
  (define local? (eq? (stream-id-server-bit id) (eq? 'server (conn-role c))))
  (define uni? (bitwise-bit-set? id 1))
  (list (and (or (not uni?) (not local?)) (make-stream-input qc s))
        (and (or (not uni?) local?) (make-stream-output qc s))))

(define (stream-id-server-bit id) (bitwise-bit-set? id 0))

(define (stream-error who qc fmt . args)
  (raise (exn:fail:network (format "~a: ~a" who (apply format fmt args)) (current-continuation-marks))))

(define (make-stream-input qc s)
  (define id (stream-state-id s))
  (define c (connection-conn qc))
  ;; with the lock held: (values data status), status 'open, 'gone (the connection is over), an event
  ;; to wait for, or an in-end
  (define (read-some n)
    (cond
      [(stream-state-in-end s) => (lambda (end) (values #"" end))]
      [else
       ;; what arrived before the connection closed is still delivered; after that, the error
       (define-values (d st)
         ;; the engine knows the stream until it has handed out its end, unless a thread was killed
         ;; in between, which closes the connection
         (with-handlers ([(lambda (e) (and (exn:fail:contract? e) (not (open? qc)))) (lambda (e) (values #"" 'gone))])
           (conn-read! c id n)))
       (cond
         [(or (eq? st 'fin) (pair? st)) (set-stream-state-in-end! s st) (values d st)]
         [(positive? (bytes-length d)) (values d 'open)]
         [(open? qc) (values d (change-evt qc (stream-state-readable s)))]
         [else (values d 'gone)])]))
  (make-input-port
   (format "quic-stream-~a" id)
   (lambda (buf)
     (define-values (data status) (with-conn qc (lambda () (read-some (bytes-length buf)))))
     (define n (bytes-length data))
     (bytes-copy! buf 0 data)
     (cond
       [(positive? n) n]
       [(evt? status) (wrap-evt status (lambda (_) 0))]
       [(eq? status 'fin) eof]
       [(pair? status) (stream-error 'read qc "stream ~a reset by the peer (code ~a)" id (cadr status))]
       [(eq? status 'closed) (stream-error 'read qc "stream ~a closed" id)]
       [else (stream-error 'read qc "connection closed: ~s" (with-conn qc #:read-only? #t (lambda () (conn-error c))))]))
   #f
   (lambda ()
     (with-conn qc (lambda ()
                     (unless (stream-state-in-end s)
                       (set-stream-state-in-end! s 'closed)
                       (when (open? qc)
                         (with-handlers ([exn:fail:contract? void]) (conn-stop-sending! c id 0)))
                       (signal-all! (stream-state-readable s))))))))   ; others that read from the port

(define (make-stream-output qc s)
  (define id (stream-state-id s))
  (define c (connection-conn qc))
  (make-output-port
   (format "quic-stream-~a" id)
   always-evt
   (lambda (bs start end non-block? breakable?)
     (cond
       [(= start end) 0]
       [else
        (define r
          (with-conn qc (lambda ()
                          ;; the engine refuses a stream the peer stopped or that is done
                          (with-handlers ([exn:fail:contract? (lambda (e) 'stopped)])
                            (cond
                              [(stream-state-out-closed? s) 'closed]
                              [(not (open? qc)) 'gone]
                              [else
                               (define n (min (- end start) (- WRITE-LIMIT (conn-send-buffered c id))))
                               (cond
                                 [(positive? n) (conn-write! c id (subbytes bs start (+ start n))) n]
                                 [else (change-evt qc (stream-state-writable s))])])))))
        (cond
          [(eq? r 'closed) (stream-error 'write qc "stream ~a closed" id)]
          [(eq? r 'gone) (stream-error 'write qc "connection closed: ~s" (with-conn qc #:read-only? #t (lambda () (conn-error c))))]
          [(eq? r 'stopped) (stream-error 'write qc "stream ~a stopped by the peer" id)]
          ;; full: also when non-block? is true, which write-bytes-avail (so copy-port) asks for and
          ;; then waits; for #f it would call again at once, over and over
          [(evt? r) (wrap-evt r (lambda (_) #f))]
          [else r])]))
   (lambda ()
     (with-conn qc (lambda ()
                     (unless (stream-state-out-closed? s)
                       (set-stream-state-out-closed?! s #t)
                       (when (open? qc)
                         (with-handlers ([exn:fail:contract? void]) (conn-finish! c id)))
                       (signal-all! (stream-state-writable s))))))))   ; others that write to the port
