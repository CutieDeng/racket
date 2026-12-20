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

(require racket/list
         openssl/private/kill-safe-lock
         (only-in "../../wire/util/error.rkt" INTERNAL_ERROR)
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
                  accepted                          ; server: connections whose handshake completed (async channel)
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
                  [working-on #:mutable]))          ; the connection whose engine the lock holder runs (guarded), or #f

(define (quic-endpoint? v) (endpoint? v))

(struct connection (ep conn
                    [routes #:mutable]              ; the connection IDs routed to it
                    handshake                       ; semaphore posted once, when the handshake completes or fails
                    [done? #:mutable]               ; handshake complete or failed
                    closed                          ; semaphore posted when the connection is closed
                    streams                         ; id -> stream-state, for streams the engine still has
                    incoming                        ; peer streams not yet accepted: (list in out) in a channel
                    [stream-wait #:mutable]         ; semaphore posted when more streams may be opened
                    created                         ; when it was made (ms)
                    [peer #:mutable]                ; the peer address it is listed under in by-peer, or #f
                    address-key                     ; server: its key in by-address
                    [evicted? #:mutable]            ; given up to make room; leaves the list in the same round
                    [killed? #:mutable])            ; a thread died working on it: see taken-over!
  #:authentic)

(define (quic-connection? v) (connection? v))
(define (quic-connection-engine qc) (connection-conn qc))

;; readable / writable: semaphores the endpoint posts on those events
(struct stream-state (id readable writable))

;; A client connection's network path: which of the endpoint's sockets (0: the first) and the peer's
;; address. A server connection's address is the client's udp-address (the server has one socket).
(struct path (socket peer) #:transparent)

(define (socket-of ep i) (if (zero? i) (endpoint-socket ep) (cdr (assv i (endpoint-extra-sockets ep)))))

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
(define (make-quic-endpoint #:udp udp #:crypto crypto #:tls tls
                            #:config [config default-quic-config]
                            #:server? [server? #f] #:retry? [retry? #f]
                            #:family [family 4] #:ip [ip #f] #:port [port 0]
                            #:reset-key [reset-key #f]
                            #:max-handshakes [max-handshakes 256]
                            #:max-handshakes-per-address [max-per-address #f]
                            #:handshake-timeout [handshake-timeout 10])
  (unless (exact-positive-integer? max-handshakes)
    (raise-argument-error 'make-quic-endpoint "exact-positive-integer?" max-handshakes))
  (unless (or (not max-per-address) (exact-positive-integer? max-per-address))
    (raise-argument-error 'make-quic-endpoint "(or/c #f exact-positive-integer?)" max-per-address))
  (unless (and (real? handshake-timeout) (positive? handshake-timeout))
    (raise-argument-error 'make-quic-endpoint "(and/c real? positive?)" handshake-timeout))
  (define socket ((quic-udp-open udp) #:family family #:ip ip #:port port))
  (define rand (quic-crypto-random-bytes crypto))
  (define ep (endpoint udp crypto tls config server? retry? socket family '()
                       (make-kill-safe-lock) (make-semaphore 0)
                       (make-hash) '() (make-channel)
                       (rand 16) (or reset-key (rand 32))
                       #f #f
                       max-handshakes (* 1000.0 handshake-timeout) 0
                       (or max-per-address (max 1 (quotient max-handshakes 4)))
                       (make-hash) (make-hash) (make-hash) -inf.0 #f))
  (set-endpoint-extra-sockets! ep '())
  (set-endpoint-thread! ep (thread (lambda () (run ep))))
  ep)

(define (quic-endpoint-local-address ep) ((udp-socket-local-address (endpoint-socket ep))))

(define (now) (current-inexact-milliseconds))

;; runs thunk with the lock held and breaks disabled; payload says what the thunk works on: the
;; connection, or a symbol for the endpoint as a whole (see taken-over!)
(define (call-locked ep payload thunk)
  (parameterize-break #f
    (call-with-kill-safe-lock (endpoint-lock ep) payload (lambda (dead) (taken-over! ep dead))
                              (lambda () (set-endpoint-working-on! ep #f) (thunk)))))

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
;; on. A connection is closed with INTERNAL_ERROR and its streams' waiters see the close. Its
;; engine may be half-updated, so from then on the endpoint runs its engine code under `guarded`:
;; an error there gives the connection up without a packet instead of stopping every round.
;; Endpoint-wide work (the endpoint thread, close) runs each connection's engine under `guarded`,
;; which records the connection in working-on: a holder killed there leaves it, and that connection
;; is treated the same way. Other endpoint-wide work (a quic-endpoint-call without #:connection, a
;; new connection) and read-only calls are only reported.
(define KILLED-REASON "a thread was killed while it used the connection")
(define (taken-over! ep dead)
  (cond
    [(connection? dead)
     (unless (connection-killed? dead)
       (log-quic-error "~a; closing it with INTERNAL_ERROR" KILLED-REASON)
       (set-connection-killed?! dead #t))
     (guarded ep dead (void)
              (lambda () (conn-close! (connection-conn dead) INTERNAL_ERROR KILLED-REASON (now) #:app? #f)))
     (wake-all-streams! dead)]
    [(connection? (endpoint-working-on ep)) (taken-over! ep (endpoint-working-on ep))]
    [(eq? dead 'read-only) (void)]
    [else
     (log-quic-error "a thread was killed while it held the endpoint lock (~a)" dead)]))

;; (thunk), engine code for qc run with the lock held; qc is working-on meanwhile. For a
;; connection a thread died working on, an error gives the connection up (forgotten, without a
;; packet) and the result is default.
(define (guarded ep qc default thunk)
  (set-endpoint-working-on! ep qc)
  (begin0
    (if (connection-killed? qc)
        (with-handlers ([exn:fail? (lambda (e)
                                     (unless (connection-evicted? qc)
                                       (log-quic-error "connection given up after a killed thread: ~a" (exn-message e))
                                       (set-connection-evicted?! qc #t)
                                       (forget! ep qc))
                                     default)])
          (thunk))
        (thunk))
    (set-endpoint-working-on! ep #f)))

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

;; One round with the lock held: datagrams in, timers, events out, datagrams out. Returns the next
;; deadline.
(define (step! ep)
  (receive-all! ep)
  (define t (now))
  (for ([qc (in-list (endpoint-conns ep))] #:unless (connection-evicted? qc))
    (guarded ep qc (void)
             (lambda ()
               (define c (connection-conn qc))
               (define due (conn-next-timeout c t))
               (when (and due (<= due t)) (conn-handle-timeout! c t))
               (process-events! ep qc)
               (send-all! ep qc))))
  ;; connections that are gone, and handshakes that took too long
  (define-values (gone live)
    (partition (lambda (qc) (or (connection-evicted? qc)
                                (eq? 'closed (conn-state (connection-conn qc)))
                                (and (handshaking? qc) (>= t (handshake-deadline ep qc)))))
               (endpoint-conns ep)))
  (for ([qc (in-list gone)] #:unless (connection-evicted? qc)) (forget! ep qc))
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
    [(and (eq? kind 'initial) (>= (bytes-length bs) 1200)) (accept-initial! ep bs from ecn)]
    [(and (eq? kind 'other-version) (>= (bytes-length bs) 1200))
     (define-values (h next) (parse-packet bs 0 (bytes-length bs) #:short-dcid-length cid-len))
     (send-to! ep (version-negotiation-datagram (endpoint-crypto ep) (unsupported-version-dcid h) (unsupported-version-scid h)) from #f)]
    [(eq? kind 'short)
     (define r (stateless-reset-datagram (endpoint-crypto ep) (endpoint-reset-key ep) dcid (bytes-length bs)))
     (when r (send-to! ep r from #f))]
    [else (void)]))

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
  (define-values (kind odcid issued)
    (if dcid
        (check-token* crypto (endpoint-token-key ep) (address-bytes from) token t)
        (values #f #f #f)))
  (define key (address-key from))
  ;; an Initial without a valid token must answer a Retry when the server asks every client to, when
  ;; many handshakes are under way, or when many are from its address
  (define busy? (or (endpoint-retry? ep) (>= (endpoint-handshaking ep) (endpoint-max-handshakes ep))))
  (cond
    [(not dcid) (void)]
    ;; RFC 9000 §8.1.4: a Retry token makes one connection
    [(and (eq? kind 'retry) (retry-token-used? ep token issued)) (void)]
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
                                 #:new-token (make-new-token crypto (endpoint-token-key ep) (address-bytes from) t)))
     (define qc (new-connection ep c #:address-key key))
     (hash-update! (endpoint-by-address ep) key (lambda (l) (cons qc l)) '())
     (conn-receive! c bs t #:from from #:ecn ecn)
     (update-routes! ep qc)]))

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
         (set-connection-evicted?! qc #t)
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

(define (new-connection ep c #:address-key [key #f])
  (define qc (connection ep c '() (make-semaphore 0) #f (make-semaphore 0) (make-hasheqv) (make-channel) (make-semaphore 0) (now)
                         #f key #f #f))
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

(define (forget! ep qc)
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
    (semaphore-post (stream-state-readable s))
    (semaphore-post (stream-state-writable s)))
  (semaphore-post (connection-stream-wait qc)))

(define (new-stream-state! qc id)
  (hash-ref! (connection-streams qc) id (lambda () (stream-state id (make-semaphore 0) (make-semaphore 0)))))

;; events for a stream already forgotten (or never handed to the application) are dropped
(define (post-stream! qc id get)
  (define s (hash-ref (connection-streams qc) id #f))
  (when s (semaphore-post (get s))))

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
         ;; handed to quic-accept by a thread of its own, so the endpoint never waits for it
         (thread (lambda () (channel-put (endpoint-accepted ep) qc))))]
      [(closed)
       (finish-handshake-wait! qc)
       (wake-all-streams! qc)]
      [(new-stream)
       (define id (cadr ev))
       (define ports (stream-ports qc id))
       (thread (lambda () (channel-put (connection-incoming qc) ports)))]
      [(readable reset) (post-stream! qc (cadr ev) stream-state-readable)]
      [(writable stop-sending) (post-stream! qc (cadr ev) stream-state-writable)]
      [(stream-closed)
       (define s (hash-ref (connection-streams qc) (cadr ev) #f))
       (when s
         (hash-remove! (connection-streams qc) (cadr ev))
         (semaphore-post (stream-state-readable s))
         (semaphore-post (stream-state-writable s)))]
      [(streams-available) (semaphore-post (connection-stream-wait qc))]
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
     (set-endpoint-conns! ep '())
     (set-endpoint-closed?! ep #t)))
  (semaphore-post (endpoint-wake ep))
  ((udp-socket-close (endpoint-socket ep)))
  (for ([i+sock (in-list (endpoint-extra-sockets ep))]) ((udp-socket-close (cdr i+sock)))))

;; Stops at once without telling the peers (as when the process dies): no CONNECTION_CLOSE; the
;; peers find out by their idle timeout, or a stateless reset from whoever gets the port next.
(define (quic-endpoint-abandon ep)
  (call-locked
   ep 'quic-endpoint-abandon
   (lambda ()
     (for ([qc (in-list (endpoint-conns ep))]) (forget! ep qc))
     (set-endpoint-conns! ep '())
     (set-endpoint-closed?! ep #t)))
  (semaphore-post (endpoint-wake ep))
  ((udp-socket-close (endpoint-socket ep)))
  (for ([i+sock (in-list (endpoint-extra-sockets ep))]) ((udp-socket-close (cdr i+sock)))))

;; A client connection; waits for the handshake (or, with wait? #f, returns at once: with 0-RTT in
;; the config and a ticket, streams can be used before it completes). host: a name or an address
;; literal.
(define (quic-connect ep host port #:server-name [server-name host] #:timeout [timeout 10] #:wait? [wait? #t])
  (define addr ((quic-udp-resolve (endpoint-udp ep)) host port #:family (endpoint-family ep)))
  (define qc
    (quic-endpoint-call
     ep
     (lambda ()
       (new-connection ep (make-client-conn #:config (endpoint-config ep) #:crypto (endpoint-crypto ep)
                                            #:tls (endpoint-tls ep) #:server-name server-name
                                            #:address (path 0 addr) #:now (now))))))
  (when wait?
    (unless (sync/timeout timeout (connection-handshake qc))
      (quic-connection-close qc 0 "handshake timeout")
      (raise (exn:fail:network "quic-connect: handshake timed out" (current-continuation-marks))))
    (check-not-failed 'quic-connect qc))
  qc)

(define (check-not-failed who qc)
  (define c (connection-conn qc))
  (unless (memq (conn-state c) '(handshake established))
    (raise (exn:fail:network (format "~a: connection closed: ~s" who (conn-error c)) (current-continuation-marks)))))

;; server: the next connection whose handshake completed
(define (quic-accept ep) (sync (quic-accept-evt ep)))
(define (quic-accept-evt ep) (endpoint-accepted ep))

;; Opens a stream: (values in out); in is #f for a unidirectional stream. Waits while the peer's
;; stream limit is reached.
(define (quic-connection-open-stream qc #:bidi? [bidi? #t])
  (let loop ()
    (define id (with-conn qc (lambda ()
                               (check-not-failed 'quic-connection-open-stream qc)
                               (conn-open-stream! (connection-conn qc) #:bidi? bidi?))))
    (cond
      [id (apply values (stream-ports qc id))]
      [else (sync (connection-stream-wait qc)) (loop)])))

;; The next stream the peer opened: (values in out); out is #f for a unidirectional one.
(define (quic-connection-accept-stream qc)
  (define ports (sync (connection-incoming qc) (wrap-evt (connection-closed qc) (lambda (_) #f))))
  (unless ports (raise (exn:fail:network "quic-connection-accept-stream: connection closed" (current-continuation-marks))))
  (apply values ports))

(define (quic-connection-close qc [code 0] [reason ""])
  (with-conn qc (lambda () (conn-close! (connection-conn qc) code reason (now)))))

;; waits until the connection is closed (closing and draining periods over)
(define (quic-connection-wait qc) (sync (quic-connection-closed-evt qc)) (void))
(define (quic-connection-closed-evt qc) (semaphore-peek-evt (connection-closed qc)))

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
  (define sock ((quic-udp-open (endpoint-udp ep)) #:family (endpoint-family ep)
                                                  #:ip (udp-address-ip ((udp-socket-local-address (endpoint-socket ep))))))
  (with-conn qc (lambda ()
                  (define i (add1 (length (endpoint-extra-sockets ep))))
                  (set-endpoint-extra-sockets! ep (append (endpoint-extra-sockets ep) (list (cons i sock))))
                  (define c (connection-conn qc))
                  (conn-migrate! c (path i (path-peer (conn-peer-address c))) (now))))
  ((udp-socket-local-address sock)))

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
  (define done? #f)
  (define reset-error #f)   ; the reset, raised again on later reads
  (make-input-port
   (format "quic-stream-~a" id)
   (lambda (buf)
     (cond
       [reset-error (raise reset-error)]
       [done? eof]
       [else
        ;; what arrived before the connection closed is still delivered; after that, the error
        (define-values (data status)
          (with-conn qc (lambda ()
                          (define-values (d st)
                            ;; the engine forgets a stream once both directions are done: nothing more to read
                            (with-handlers ([exn:fail:contract? (lambda (e) (values #"" 'fin))])
                              (conn-read! c id (bytes-length buf))))
                          (if (and (eq? st 'open) (zero? (bytes-length d)) (memq (conn-state c) '(closing draining closed)))
                              (values #"" 'gone)
                              (values d st)))))
        (define n (bytes-length data))
        (bytes-copy! buf 0 data)
        (cond
          [(pair? status)
           (set! reset-error (exn:fail:network (format "read: stream ~a reset by the peer (code ~a)" id (cadr status))
                                               (current-continuation-marks)))
           (raise reset-error)]
          [(eq? status 'gone)
           (stream-error 'read qc "connection closed: ~s" (with-conn qc #:read-only? #t (lambda () (conn-error c))))]
          [(and (eq? status 'fin) (zero? n)) (set! done? #t) eof]
          [(eq? status 'fin) (set! done? #t) n]
          [(positive? n) n]
          [else (wrap-evt (stream-state-readable s) (lambda (_) 0))])]))
   #f
   (lambda ()
     (unless done?
       (with-conn qc (lambda ()
                       (when (memq (conn-state c) '(handshake established))
                         (with-handlers ([exn:fail:contract? void]) (conn-stop-sending! c id 0)))))))))

(define (make-stream-output qc s)
  (define id (stream-state-id s))
  (define c (connection-conn qc))
  (define closed? #f)
  (make-output-port
   (format "quic-stream-~a" id)
   always-evt
   (lambda (bs start end non-block? breakable?)
     (cond
       [(= start end) 0]
       [closed? (stream-error 'write qc "stream ~a closed" id)]
       [else
        (define r
          (with-conn qc (lambda ()
                          (cond
                            [(not (memq (conn-state c) '(handshake established))) 'gone]
                            [(< (conn-send-buffered c id) WRITE-LIMIT)
                             (with-handlers ([exn:fail:contract? (lambda (e) 'stopped)])
                               (define n (min (- end start) (- WRITE-LIMIT (conn-send-buffered c id))))
                               (conn-write! c id (subbytes bs start (+ start n)))
                               n)]
                            [else #f]))))
        (cond
          [(eq? r 'gone) (stream-error 'write qc "connection closed: ~s" (with-conn qc #:read-only? #t (lambda () (conn-error c))))]
          [(eq? r 'stopped) (stream-error 'write qc "stream ~a stopped by the peer" id)]
          [r r]
          [non-block? #f]
          [else (wrap-evt (stream-state-writable s) (lambda (_) #f))])]))
   (lambda ()
     (unless closed?
       (set! closed? #t)
       (with-conn qc (lambda ()
                       (when (memq (conn-state c) '(handshake established))
                         (with-handlers ([exn:fail:contract? void]) (conn-finish! c id)))))))))
