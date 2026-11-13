#lang racket/base
;; net/quic conn (conn/util/conn.rkt): a client and a server connection engine passing datagrams
;; through a simulated network (one-way delay, loss, reordering, duplication; fixed seed) on a
;; simulated clock. TLS is rkttls and cryptography rktcrypto (the components), with the test
;; certificates of tls-test.rkt.

(require rackunit
         racket/list
         racket/runtime-path
         openssl/rkttls
         net/quic/wire/util/error
         net/quic/wire/util/transport-params
         net/quic/wire/util/packet
         net/quic/wire/util/frame
         net/quic/crypto/util/protection
         net/quic/crypto/component/rktcrypto
         net/quic/tls/util/interface
         net/quic/tls/component/rkttls
         net/quic/recovery/util/recovery
         net/quic/conn/util/config
         net/quic/conn/util/conn
         net/quic/conn/util/stateless)

(define-runtime-path certs "certs")
(define (cert f) (build-path certs f))

(define crypto (make-rktcrypto-quic-crypto))
(define server-tls (make-rkttls-quic-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("h3"))))
(define (client-tls) (make-rkttls-quic-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("h3"))))

;; ---- the simulated network

(struct sim ([now #:mutable] client [server #:mutable]
             [queue #:mutable]               ; (list deliver-at to bytes ecn), to: 'client or 'server
             delay loss dup reorder
             server-config server-tls
             [c->s #:mutable] [s->c #:mutable]          ; bytes sent each way
             [drop-c->s? #:mutable] [drop-s->c? #:mutable]
             [client-events #:mutable] [server-events #:mutable]
             [server-at #:mutable] [odcid #:mutable] [cscid #:mutable]   ; when and from what the server was made
             [retry? #:mutable]         ; the server endpoint answers a first Initial without a token with Retry
             [server-gone? #:mutable]   ; the server lost its state: it answers 1-RTT packets with a stateless reset
             [new-token #:mutable]))    ; a NEW_TOKEN for the server to send

(define (make-sim #:client-config [cc default-quic-config] #:server-config [sc default-quic-config]
                  #:client-tls [ctls (client-tls)] #:server-tls [stls server-tls]
                  #:delay [delay 20] #:loss [loss 0] #:dup [dup 0] #:reorder [reorder 0])
  (define c (make-client-conn #:config cc #:crypto crypto #:tls ctls #:server-name "localhost"
                              #:address 'server #:now 0))
  (sim 0 c #f '() delay loss dup reorder sc stls 0 0 #f #f '() '() #f #f #f #f #f #f))

(define (send-all! s who)
  (define conn (if (eq? who 'client) (sim-client s) (sim-server s)))
  (when conn
    (let loop ()
      (define-values (bs addr ecn) (conn-next-datagram! conn (sim-now s)))
      (when bs
        (if (eq? who 'client)
            (set-sim-c->s! s (+ (sim-c->s s) (bytes-length bs)))
            (set-sim-s->c! s (+ (sim-s->c s) (bytes-length bs))))
        (define to (if (eq? who 'client) 'server 'client))
        (unless (or (< (random) (sim-loss s))
                    (if (eq? to 'server) (sim-drop-c->s? s) (sim-drop-s->c? s)))
          (define (enqueue! extra)
            (set-sim-queue! s (cons (list (+ (sim-now s) (sim-delay s) extra) to bs ecn) (sim-queue s))))
          (enqueue! (if (< (random) (sim-reorder s)) (random (* 2 (sim-delay s))) 0))
          (when (< (random) (sim-dup s)) (enqueue! (random (sim-delay s)))))
        (loop)))))

(define reset-key (make-bytes 32 7))
(define token-key (make-bytes 16 3))
(define client-address #"client:4433")

(define (to-client! s bs)
  (set-sim-queue! s (cons (list (+ (sim-now s) (sim-delay s)) 'client bs #f) (sim-queue s))))

(define (deliver! s to bs ecn)
  (define now (sim-now s))
  (cond
    [(eq? to 'client) (conn-receive! (sim-client s) bs now #:ecn ecn)]
    [(sim-server-gone? s)
     (when (zero? (bitwise-and (bytes-ref bs 0) #x80))
       (define r (stateless-reset-datagram crypto reset-key (subbytes bs 1 9) (bytes-length bs)))
       (when r (to-client! s r)))]
    [(sim-server s) (conn-receive! (sim-server s) bs now #:ecn ecn)]
    [else
     (define-values (dcid scid token) (initial-packet-info bs))
     (define checked (and dcid (check-token crypto token-key client-address token now)))
     (cond
       [(and dcid (sim-retry? s) (not checked))
        (to-client! s (retry-datagram crypto token-key client-address dcid scid (make-bytes 8 #xee) now))]
       [(and dcid (>= (bytes-length bs) 1200))
       (define retry-odcid (and checked (eq? (car checked) 'retry) (cadr checked)))
       (define srv (make-server-conn #:config (sim-server-config s) #:crypto crypto #:tls (sim-server-tls s)
                                     #:original-dcid (or retry-odcid dcid) #:client-scid scid #:address 'client #:now now
                                     #:reset-key reset-key
                                     #:retry-scid (and retry-odcid dcid)
                                     #:validated? (and checked #t)
                                     #:new-token (sim-new-token s)))
       (set-sim-server! s srv)
       (set-sim-server-at! s now)
       (set-sim-odcid! s dcid)
       (set-sim-cscid! s scid)
       (conn-receive! srv bs now #:ecn ecn)])]))

(define (collect-events! s)
  (set-sim-client-events! s (append (sim-client-events s) (conn-take-events! (sim-client s))))
  (when (sim-server s)
    (set-sim-server-events! s (append (sim-server-events s) (conn-take-events! (sim-server s))))))

;; Runs until (done? s) or the clock passes `until`. app: called after every step to play the
;; applications (read, write).
(define (run! s #:until [until 60000] #:done? [done? (lambda (s) #f)] #:app [app void])
  (define steps 0)
  (let loop ()
    (set! steps (add1 steps))
    (when (> steps 100000)
      (error 'run! "no progress: 100000 steps, clock at ~a; next timeouts: client ~a server ~a; loss timers ~a ~a"
             (sim-now s) (conn-next-timeout (sim-client s) (sim-now s))
             (and (sim-server s) (conn-next-timeout (sim-server s) (sim-now s)))
             (loss-detection-timer (conn-recovery (sim-client s)))
             (and (sim-server s) (loss-detection-timer (conn-recovery (sim-server s))))))
    (send-all! s 'client)
    (send-all! s 'server)
    (collect-events! s)
    (app s)
    (send-all! s 'client)
    (send-all! s 'server)
    (unless (or (done? s) (> (sim-now s) until))
      (define now (sim-now s))
      (define times
        (filter values
                (list* (conn-next-timeout (sim-client s) now)
                       (and (sim-server s) (conn-next-timeout (sim-server s) now))
                       (map car (sim-queue s)))))
      (unless (or (null? times) (> (apply min times) until))   ; nothing due before `until`: stop there
        (set-sim-now! s (max now (apply min times)))
        (define due (sort (filter (lambda (d) (<= (car d) (sim-now s))) (sim-queue s)) < #:key car))
        (set-sim-queue! s (filter (lambda (d) (> (car d) (sim-now s))) (sim-queue s)))
        (for ([d (in-list due)]) (deliver! s (cadr d) (caddr d) (cadddr d)))
        (for ([conn (list (sim-client s) (sim-server s))] #:when conn)
          (define t (conn-next-timeout conn (sim-now s)))
          (when (and t (<= t (sim-now s))) (conn-handle-timeout! conn (sim-now s))))
        (loop)))))

(define (established? s)
  (and (sim-server s) (conn-handshake-confirmed? (sim-client s)) (conn-handshake-confirmed? (sim-server s))))

(define (has-event? evs kind) (for/or ([e evs]) (eq? (car e) kind)))

;; ---- tests

(define (tls-alpn c) (tls-info-alpn (conn-tls-info c)))

(test-case "handshake"
  (random-seed 1)
  (define s (make-sim))
  (run! s #:done? established?)
  (check-true (established? s))
  (check-true (has-event? (sim-client-events s) 'handshake-complete))
  (check-true (has-event? (sim-server-events s) 'handshake-complete))
  (check-equal? (conn-state (sim-client s)) 'established)
  (check-equal? (tls-alpn (sim-client s)) "h3")
  ;; one round trip for the client to finish, plus the HANDSHAKE_DONE
  (check-true (<= (sim-now s) 100) (format "confirmed at ~a ms" (sim-now s))))


;; client sends `size` bytes on each of n streams; the server echoes each back
(define (echo-test s #:streams [n 3] #:size [size 50000] #:until [until 120000])
  (define sent (make-hasheqv))
  (define got (make-hasheqv))
  (define echoed (make-hasheqv))
  (define opened 0)
  (define (app s)
    (define c (sim-client s))
    (define srv (sim-server s))
    (when (and (conn-handshake-complete? c) (< opened n))
      (define id (conn-open-stream! c))
      (when id
        (set! opened (add1 opened))
        (define data (apply bytes (for/list ([i size]) (random 256))))
        (hash-set! sent id data)
        (conn-write! c id data)
        (conn-finish! c id)))
    (when srv
      (for ([ev (in-list (sim-server-events s))] #:when (memq (car ev) '(readable)))
        (define id (cadr ev))
        (let loop ()
          (define-values (bs status) (conn-read! srv id 65536))
          (hash-set! got id (bytes-append (hash-ref got id #"") bs))
          (cond
            [(eq? status 'fin)
             (unless (hash-ref echoed id #f)
               (hash-set! echoed id #t)
               (conn-write! srv id (hash-ref got id))
               (conn-finish! srv id))]
            [(positive? (bytes-length bs)) (loop)])))
      (set-sim-server-events! s (filter (lambda (e) (not (eq? (car e) 'readable))) (sim-server-events s))))
    (for ([ev (in-list (sim-client-events s))] #:when (memq (car ev) '(readable)))
      (define id (cadr ev))
      (let loop ()
        (define-values (bs status) (conn-read! c id 65536))
        (hash-set! got (- -1 id) (bytes-append (hash-ref got (- -1 id) #"") bs))
        (when (and (eq? status 'open) (positive? (bytes-length bs))) (loop))
        (when (eq? status 'fin) (hash-set! echoed (- -1 id) #t))))
    (set-sim-client-events! s (filter (lambda (e) (not (eq? (car e) 'readable))) (sim-client-events s))))
  (run! s #:until until #:app app
        #:done? (lambda (s) (and (= opened n) (for/and ([id (in-hash-keys sent)]) (hash-ref echoed (- -1 id) #f)))))
  (for ([(id data) (in-hash sent)])
    (check-equal? (hash-ref got id #f) data (format "server got stream ~a" id))
    (check-equal? (hash-ref got (- -1 id) #f) data (format "client got stream ~a back" id))))

(test-case "streams echoed, no loss"
  (random-seed 2)
  (define s (make-sim))
  (echo-test s)
  (check-true (< (sim-now s) 2000) (format "done at ~a ms" (sim-now s))))

(test-case "streams echoed with 10% loss, reordering and duplicates"
  (random-seed 3)
  (define s (make-sim #:loss 0.1 #:reorder 0.2 #:dup 0.05))
  (echo-test s #:streams 4 #:size 40000)
  (check-true (established? s)))

(test-case "the handshake recovers from lost first flights"
  (random-seed 4)
  (define s (make-sim))
  ;; the client's first two datagrams are lost
  (set-sim-drop-c->s?! s #t)
  (run! s #:until 2000 #:done? (lambda (s) (> (sim-c->s s) 2400)))
  (set-sim-drop-c->s?! s #f)
  (run! s #:until 10000 #:done? established?)
  (check-true (established? s) (format "at ~a ms" (sim-now s)))
  ;; the probe carried the ClientHello again (RFC 9002 6.2.4), so the server could answer at once:
  ;; confirmed within 1.5 round trips of the server hearing from the client
  (check-true (<= (- (sim-now s) (sim-server-at s)) 60) (format "~a ms after the server heard the client" (- (sim-now s) (sim-server-at s)))))

(test-case "the server's anti-amplification limit (RFC 9000 8.1)"
  (random-seed 5)
  (define s (make-sim))
  ;; one client datagram reaches the server, nothing after it
  (run! s #:until 100 #:done? (lambda (s) (sim-server s)))
  (send-all! s 'client)
  (set-sim-drop-c->s?! s #t)
  (run! s #:until 20000)
  (check-not-false (sim-server s))
  ;; it sends until less than one datagram of the allowance is left
  (check-true (< (* 2 1200) (sim-s->c s) (add1 (* 3 1200))) (format "server sent ~a bytes for 1200 received" (sim-s->c s))))

(test-case "idle timeout"
  (random-seed 6)
  (define p (make-transport-params #:max-idle-timeout 5000 #:initial-max-data 100000
                                   #:initial-max-stream-data-bidi-local 50000 #:initial-max-stream-data-bidi-remote 50000
                                   #:initial-max-streams-bidi 10))
  (define cfg (make-quic-config #:params p))
  (define s (make-sim #:client-config cfg #:server-config cfg))
  (run! s #:done? established?)
  (define t0 (sim-now s))
  (set-sim-drop-c->s?! s #t)
  (set-sim-drop-s->c?! s #t)
  (run! s #:until 60000 #:done? (lambda (s) (and (eq? 'closed (conn-state (sim-client s))) (eq? 'closed (conn-state (sim-server s))))))
  (check-equal? (conn-state (sim-client s)) 'closed)
  (check-equal? (conn-error (sim-client s)) '(idle))
  (check-true (<= 5000 (- (sim-now s) t0) 7000) (format "closed ~a ms after the last packet" (- (sim-now s) t0))))

(test-case "closing: CONNECTION_CLOSE, closing and draining periods"
  (random-seed 7)
  (define s (make-sim))
  (run! s #:done? established?)
  (conn-close! (sim-client s) 7 "bye" (sim-now s))
  (run! s #:until 30000 #:done? (lambda (s) (and (eq? 'closed (conn-state (sim-client s))) (eq? 'closed (conn-state (sim-server s))))))
  (check-equal? (conn-error (sim-server s)) '(application 7 #"bye"))
  (check-not-false (member '(closed 7 #"bye" peer) (sim-server-events s)))
  (check-not-false (member '(closed 7 "bye" local) (sim-client-events s)))
  (check-equal? (conn-state (sim-client s)) 'closed)
  (check-equal? (conn-state (sim-server s)) 'closed))

(test-case "a TLS failure closes with CRYPTO_ERROR + alert"
  (random-seed 8)
  (define other (make-rkttls-quic-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("hq-interop"))))
  (define s (make-sim #:server-tls other))
  (run! s #:until 5000 #:done? (lambda (s) (has-event? (sim-client-events s) 'closed)))
  (define ev (findf (lambda (e) (eq? (car e) 'closed)) (sim-client-events s)))
  (check-equal? (list (cadr ev) (cadddr ev)) (list (crypto-error-code 120) 'peer)))

(test-case "garbage is ignored"
  (random-seed 9)
  (define s (make-sim))
  (run! s #:done? established?)
  (define srv (sim-server s))
  (conn-receive! srv (make-bytes 50 #x41) (sim-now s))
  (conn-receive! srv (bytes-append (bytes #x40) (conn-local-cid srv) (make-bytes 40 0)) (sim-now s))
  (conn-receive! srv #"" (sim-now s))
  (check-equal? (conn-state srv) 'established)
  (echo-test s #:streams 1 #:size 1000))

(test-case "the client acknowledges an Initial packet at once (RFC 9000 13.2.1)"
  (random-seed 10)
  (define s (make-sim))
  (define c (sim-client s))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (define srv (make-server-conn #:crypto crypto #:tls server-tls #:original-dcid dcid #:client-scid scid
                                #:address 'client #:now 0))
  (conn-receive! srv ch 20)
  (define-values (flight a2 e2) (conn-next-datagram! srv 20))
  ;; only the server's Initial packet reaches the client
  (define-values (h next) (parse-packet flight 0 (bytes-length flight) #:short-dcid-length 8))
  (check-equal? (long-header-type h) 'initial)
  (conn-receive! c (subbytes flight 0 next) 40)
  (define-values (reply a3 e3) (conn-next-datagram! c 40))
  (check-not-false reply "an ACK goes at once, though there is nothing else to send")
  (check-true (and reply (>= (bytes-length reply) 1200)) "padded: it carries an Initial packet"))

;; a client Initial forged with the Initial keys (derived from the DCID, which is public)
(define (forged-initial s frames #:pn [pn 1000] #:bits [bits 0] #:dcid [dcid (sim-odcid s)])
  (define-values (ck sk) (initial-keys crypto (sim-odcid s)))
  (define p0 (frames->bytes frames))
  (define payload (bytes-append p0 (make-bytes (- 1180 (bytes-length p0)) 0)))   ; datagram >= 1200
  (define-values (h off) (build-long-header 'initial dcid (sim-cscid s) pn 2 (+ (bytes-length payload) 16)))
  (bytes-set! h 0 (bitwise-ior (bytes-ref h 0) bits))
  (protect-packet crypto ck h off pn payload))

(define (server-after-first-datagram seed)
  (random-seed seed)
  (define s (make-sim))
  (run! s #:until 100 #:done? (lambda (s) (sim-server s)))
  s)

(test-case "packet checks: frame types per packet type, reserved bits, destination connection ID"
  (define s1 (server-after-first-datagram 11))
  (conn-receive! (sim-server s1) (forged-initial s1 (list (stream-frame 0 0 #"x" #f))) (sim-now s1))
  (check-equal? (conn-state (sim-server s1)) 'closing "STREAM in an Initial packet")
  (check-equal? (cadr (conn-error (sim-server s1))) PROTOCOL_VIOLATION)
  (define s2 (server-after-first-datagram 12))
  (conn-receive! (sim-server s2) (forged-initial s2 (list (ping)) #:bits #x04) (sim-now s2))
  (check-equal? (conn-state (sim-server s2)) 'closing "a reserved bit set")
  (check-equal? (cadr (conn-error (sim-server s2))) PROTOCOL_VIOLATION)
  (define s3 (server-after-first-datagram 13))
  (conn-receive! (sim-server s3) (forged-initial s3 (list (stream-frame 0 0 #"x" #f)) #:dcid (make-bytes 8 9)) (sim-now s3))
  (check-equal? (conn-state (sim-server s3)) 'handshake "another DCID: not for this connection, dropped")
  (define s4 (server-after-first-datagram 14))
  (conn-receive! (sim-server s4) (forged-initial s4 (list (ping))) (sim-now s4))
  (check-equal? (conn-state (sim-server s4)) 'handshake "a valid forged PING is just a PING"))

(test-case "a validated address lifts the anti-amplification limit"
  (random-seed 15)
  (define s (make-sim))
  (define big (make-bytes 200000 42))
  (define got #"")
  (define id #f)
  (define fin? #f)
  (define (app s)
    (define c (sim-client s))
    (when (and (conn-handshake-complete? c) (not id))
      (set! id (conn-open-stream! c))
      (when id (conn-write! c id #"GET") (conn-finish! c id)))
    (define srv (sim-server s))
    (when srv
      (for ([ev (sim-server-events s)] #:when (eq? (car ev) 'readable))
        (define-values (bs st) (conn-read! srv (cadr ev) 100))
        (when (eq? st 'fin) (conn-write! srv (cadr ev) big) (conn-finish! srv (cadr ev))))
      (set-sim-server-events! s '()))
    (when (and id (not fin?))
      (let loop ()
        (define-values (bs st) (conn-read! c id 65536))
        (set! got (bytes-append got bs))
        (if (eq? st 'fin) (set! fin? #t) (when (positive? (bytes-length bs)) (loop))))))
  (run! s #:until 20000 #:app app #:done? (lambda (s) (= (bytes-length got) (bytes-length big))))
  (check-equal? got big))

;; ---- phase Q5b

(test-case "key update: started by either side, data intact, one at a time (RFC 9001 6)"
  (random-seed 20)
  (define s (make-sim))
  (run! s #:done? established?)
  (define c (sim-client s))
  (define srv (sim-server s))
  (echo-test s #:streams 1 #:size 5000)
  (check-equal? (list (conn-key-phase c) (conn-key-phase srv)) '(0 0))
  (conn-update-keys! c)
  (check-exn exn:fail:contract? (lambda () (conn-update-keys! c)) "not before the first update is acknowledged")
  (echo-test s #:streams 1 #:size 20000)
  (check-equal? (list (conn-key-phase c) (conn-key-phase srv)) '(1 1) "the server answered")
  (conn-update-keys! srv)
  (echo-test s #:streams 1 #:size 20000)
  (check-equal? (list (conn-key-phase c) (conn-key-phase srv)) '(0 0))
  (check-equal? (list (conn-state c) (conn-state srv)) '(established established)))

(test-case "key update with loss and reordering"
  (random-seed 21)
  (define s (make-sim #:loss 0.1 #:reorder 0.3))
  (run! s #:done? established?)
  (for ([i 3])
    (echo-test s #:streams 1 #:size 30000)
    (conn-update-keys! (if (even? i) (sim-client s) (sim-server s))))
  (echo-test s #:streams 2 #:size 30000)
  (check-equal? (conn-key-phase (sim-client s)) (conn-key-phase (sim-server s))))

(test-case "connection IDs: issued after the handshake, retired on request (RFC 9000 5.1)"
  (random-seed 22)
  (define s (make-sim))
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 200))
  (define (added evs) (for/list ([e evs] #:when (eq? (car e) 'cid-added)) (cadr e)))
  (define (retired evs) (for/list ([e evs] #:when (eq? (car e) 'cid-retired)) (cadr e)))
  (check-equal? (length (added (sim-server-events s))) 3 "up to the peer's limit of 4, with the first")
  (check-equal? (length (added (sim-client-events s))) 3)
  (check-equal? (length (conn-routing-cids (sim-server s))) 4)
  (define old (conn-routing-cids (sim-server s)))
  (conn-retire-all-cids! (sim-server s))
  (echo-test s #:streams 1 #:size 3000)
  (run! s #:until (+ (sim-now s) 500))
  (check-equal? (sort (map bytes->list (retired (sim-server-events s))) (lambda (a b) (string<? (format "~a" a) (format "~a" b))))
                (sort (map bytes->list old) (lambda (a b) (string<? (format "~a" a) (format "~a" b))))
                "the client retired every old one")
  (check-equal? (length (conn-routing-cids (sim-server s))) 4)
  (for ([cid (conn-routing-cids (sim-server s))]) (check-false (member cid old)))
  (echo-test s #:streams 1 #:size 3000))

(test-case "stateless reset: the client drains (RFC 9000 10.3)"
  (random-seed 23)
  (define s (make-sim))
  (run! s #:done? established?)
  (set-sim-server-gone?! s #t)
  (define c (sim-client s))
  (define id (conn-open-stream! c))
  (conn-write! c id #"hello")
  (run! s #:until (+ (sim-now s) 2000) #:done? (lambda (s) (eq? 'draining (conn-state (sim-client s)))))
  (check-equal? (conn-state c) 'draining)
  (check-not-false (member '(closed #f "stateless reset" stateless-reset) (sim-client-events s)))
  ;; garbage of the same size is not taken for a reset
  (define s2 (make-sim))
  (run! s2 #:done? established?)
  (conn-receive! (sim-client s2) (bytes-append (bytes #x45) (make-bytes 40 1)) (sim-now s2))
  (check-equal? (conn-state (sim-client s2)) 'established))

(test-case "Retry: the client starts again with the token, the server's address check is done"
  (random-seed 24)
  (define s (make-sim))
  (set-sim-retry?! s #t)
  (run! s #:until 5000 #:done? established?)
  (check-true (established? s))
  (check-not-false (member '(retry) (sim-client-events s)))
  (echo-test s #:streams 1 #:size 50000))

(test-case "a Retry with a bad integrity tag or a second Retry is ignored"
  (random-seed 25)
  (define s (make-sim))
  (define c (sim-client s))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (define good (retry-datagram crypto token-key client-address dcid scid (make-bytes 8 1) 0))
  (define bad (bytes-copy good))
  (bytes-set! bad (sub1 (bytes-length bad)) (bitwise-xor 1 (bytes-ref bad (sub1 (bytes-length bad)))))
  (conn-receive! c bad 10)
  (check-equal? (conn-take-events! c) '())
  (conn-receive! c good 10)
  (check-equal? (conn-take-events! c) '((retry)))
  ;; the ClientHello goes again at once, with the token, to the server's new connection ID
  (define-values (again a2 e2) (conn-next-datagram! c 10))
  (check-not-false again)
  (define-values (dcid2 scid2 token2) (initial-packet-info again))
  (check-equal? dcid2 (make-bytes 8 1))
  (check-true (positive? (bytes-length token2)))
  (conn-receive! c (retry-datagram crypto token-key client-address dcid scid (make-bytes 8 2) 0) 10)
  (check-equal? (conn-take-events! c) '() "one Retry only"))

(test-case "version negotiation: the client gives up when v1 is not offered (RFC 9000 6.2)"
  (random-seed 26)
  (define s (make-sim))
  (define c (sim-client s))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (conn-receive! c (version-negotiation-datagram crypto dcid scid) 10)
  (check-equal? (conn-state c) 'handshake "a list with v1 is ignored")
  (conn-receive! c (build-version-negotiation scid dcid (list #xff00001d #x6b3343cf)) 10)
  (check-equal? (conn-state c) 'closed)
  (check-equal? (car (conn-error c)) 'version-negotiation))

(test-case "NEW_TOKEN: the server hands out a token the client can bring back"
  (random-seed 27)
  (define s (make-sim))
  (set-sim-new-token! s (make-new-token crypto token-key client-address 0))
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 200))
  (define ev (findf (lambda (e) (eq? (car e) 'new-token)) (sim-client-events s)))
  (check-not-false ev)
  (check-equal? (check-token crypto token-key client-address (cadr ev) 1000) '(new-token))
  (check-false (check-token crypto token-key #"other:1" (cadr ev) 1000) "bound to the address")
  ;; a later connection with the token skips the address check
  (define s2 (make-sim #:client-tls (client-tls)))
  (define c2 (make-client-conn #:crypto crypto #:tls (client-tls) #:server-name "localhost" #:address 'server #:now 0
                               #:token (cadr ev)))
  (define-values (ch a e) (conn-next-datagram! c2 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (check-equal? token (cadr ev)))

(test-case "endpoint helpers (conn/util/stateless.rkt)"
  (define odcid (make-bytes 8 5))
  (define rd (retry-datagram crypto token-key client-address odcid (make-bytes 8 6) (make-bytes 8 7) 1000))
  (define-values (h next) (parse-packet rd 0 (bytes-length rd) #:short-dcid-length 8))
  (check-true (retry? h))
  (check-true (retry-integrity-ok? crypto odcid rd h))
  (check-equal? (check-token crypto token-key client-address (retry-token h) 5000) (list 'retry odcid))
  (check-false (check-token crypto token-key client-address (retry-token h) 20000) "expired")
  (check-false (check-token crypto token-key client-address #"" 5000))
  (check-false (check-token crypto token-key client-address (make-bytes 40 1) 5000))
  (define vn (version-negotiation-datagram crypto (make-bytes 8 1) (make-bytes 4 2)))
  (define-values (vh vnext) (parse-packet vn 0 (bytes-length vn) #:short-dcid-length 8))
  (check-equal? (version-negotiation-dcid vh) (make-bytes 4 2))
  (check-equal? (car (version-negotiation-versions vh)) 1)
  (check-equal? (bitwise-and (cadr (version-negotiation-versions vh)) #x0f0f0f0f) #x0a0a0a0a)
  (define r (stateless-reset-datagram crypto reset-key (make-bytes 8 9) 60))
  (check-equal? (bytes-length r) 43)
  (check-equal? (bitwise-and (bytes-ref r 0) #xc0) #x40)
  (check-equal? (subbytes r 27) (stateless-reset-token crypto reset-key (make-bytes 8 9)))
  (check-equal? (bytes-length (stateless-reset-datagram crypto reset-key (make-bytes 8 9) 30)) 29 "smaller than what caused it")
  (check-false (stateless-reset-datagram crypto reset-key (make-bytes 8 9) 21)))

;; client TLS that also hands the test its 1-RTT write secret, to forge client packets
(define (capturing-tls tls box)
  (quic-tls (quic-tls-role tls)
            (make-keyword-procedure
             (lambda (kws kw-args)
               (define ss (keyword-apply (quic-tls-new-session tls) kws kw-args '()))
               (tls-session (tls-session-start ss) (tls-session-input ss)
                            (lambda ()
                              (define e ((tls-session-next-event ss)))
                              (when (and e (eq? (tls-event-kind e) 'write-secret) (eq? (tls-event-level e) '1rtt))
                                (set-box! box (packet-keys-from-secret crypto (suite-by-id (tls-event-suite e)) (tls-event-data e))))
                              e)
                            (tls-session-set-session-data ss) (tls-session-info ss) (tls-session-close ss))))))

;; a 1-RTT packet from the client to `dcid`, protected with the client's first 1-RTT keys
(define (forged-1rtt keys dcid frames #:pn [pn 100000])
  (define-values (h off) (build-short-header dcid pn 4))
  (protect-packet crypto keys h off pn (bytes-append (frames->bytes frames) (make-bytes 30 0))))

(define (established-with-keys seed)
  (random-seed seed)
  (define secret (box #f))
  (define s (make-sim #:client-tls (capturing-tls (client-tls) secret)))
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 200))
  (values s (unbox secret)))

(test-case "the peer's connection ID frames that break the rules (RFC 9000 19.15, 19.16)"
  (define-values (s keys) (established-with-keys 30))
  (define srv (sim-server s))
  (conn-receive! srv (forged-1rtt keys (conn-local-cid srv)
                                  (for/list ([i 4]) (new-connection-id (+ 10 i) 0 (make-bytes 8 (+ 100 i)) (make-bytes 16 i))))
                 (sim-now s))
  (check-equal? (conn-error srv) (list 'transport CONNECTION_ID_LIMIT_ERROR (caddr (conn-error srv))) "more than active_connection_id_limit")
  (define-values (s2 keys2) (established-with-keys 31))
  (define srv2 (sim-server s2))
  (conn-receive! srv2 (forged-1rtt keys2 (conn-local-cid srv2) (list (retire-connection-id 0))) (sim-now s2))
  (check-equal? (cadr (conn-error srv2)) PROTOCOL_VIOLATION "retires the connection ID the packet was sent to")
  (define-values (s3 keys3) (established-with-keys 32))
  (define srv3 (sim-server s3))
  (conn-receive! srv3 (forged-1rtt keys3 (conn-local-cid srv3) (list (ping))) (sim-now s3))
  (check-equal? (conn-state srv3) 'established "a forged PING is just a PING"))

(test-case "key update: a late packet of the old phase opens; the next update waits for an ACK of the new phase"
  (random-seed 33)
  (define s (make-sim))
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 1000)
  (define c (sim-client s))
  (define srv (sim-server s))
  (define t (sim-now s))
  (define (packet! text)
    (define id (conn-open-stream! c))
    (conn-write! c id text)
    (define-values (p x y) (conn-next-datagram! c t))
    (values id p))
  (define-values (a1 pa1) (packet! #"old phase 1"))
  (define-values (a2 pa2) (packet! #"old phase 2"))
  (conn-update-keys! c)
  ;; an ACK that covers only a packet of the old phase
  (conn-receive! srv pa1 (+ t 20))
  (define-values (ack x y) (conn-next-datagram! srv (+ t 50)))
  (conn-receive! c ack (+ t 70))
  (check-exn exn:fail:contract? (lambda () (conn-update-keys! c)) "no packet of the new phase acknowledged yet")
  ;; a packet of the new phase, then a late one of the old phase
  (define-values (b pb) (packet! #"new phase"))
  (conn-receive! srv pb (+ t 80))
  (conn-receive! srv pa2 (+ t 81))
  (for ([id (list a1 a2 b)] [want (list #"old phase 1" #"old phase 2" #"new phase")])
    (define-values (got st) (conn-read! srv id 100))
    (check-equal? got want))
  (check-equal? (conn-key-phase srv) 1 "the server answered the update"))
