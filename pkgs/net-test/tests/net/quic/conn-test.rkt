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
             [new-token #:mutable]      ; a NEW_TOKEN for the server to send
             routes-c->s routes-s->c    ; paths: client's path label -> address the server sees, and back
             [mtu #:mutable]            ; larger datagrams are dropped
             [ecn-mode #:mutable]       ; 'pass, 'bleach (marks cleared), or a probability of ECT(0) -> CE
             [drop-large #:mutable]     ; the next this many datagrams over 1200 bytes are lost
             [lose? #:mutable]))        ; (who) -> whether the datagram 'client or 'server sends now is lost

(define (make-sim #:client-config [cc default-quic-config] #:server-config [sc default-quic-config]
                  #:client-tls [ctls (client-tls)] #:server-tls [stls server-tls]
                  #:delay [delay 20] #:loss [loss 0] #:dup [dup 0] #:reorder [reorder 0])
  (define c (make-client-conn #:config cc #:crypto crypto #:tls ctls #:server-name "localhost"
                              #:address 'server #:now 0))
  (sim 0 c #f '() delay loss dup reorder sc stls 0 0 #f #f '() '() #f #f #f #f #f #f
       (make-hash '((server . client))) (make-hash '((client . server)))
       65535 'pass 0 (lambda (who) #f)))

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
        ;; where it arrives from, as the receiver sees it; #f: no route
        (define from (hash-ref (if (eq? who 'client) (sim-routes-c->s s) (sim-routes-s->c s)) addr #f))
        (define drop-large? (and (> (bytes-length bs) 1200) (positive? (sim-drop-large s))))
        (when drop-large? (set-sim-drop-large! s (sub1 (sim-drop-large s))))
        (unless (or drop-large? ((sim-lose? s) who) (< (random) (sim-loss s)) (not from) (> (bytes-length bs) (sim-mtu s))
                    (if (eq? to 'server) (sim-drop-c->s? s) (sim-drop-s->c? s)))
          (define (enqueue! extra)
            (define mark (case (sim-ecn-mode s)
                           [(pass) ecn]
                           [(bleach) #f]
                           [else (if (and (eq? ecn 'ect0) (< (random) (sim-ecn-mode s))) 'ce ecn)]))
            (set-sim-queue! s (cons (list (+ (sim-now s) (sim-delay s) extra) to bs mark from) (sim-queue s))))
          (enqueue! (if (< (random) (sim-reorder s)) (random (* 2 (sim-delay s))) 0))
          (when (< (random) (sim-dup s)) (enqueue! (random (sim-delay s)))))
        (loop)))))

(define reset-key (make-bytes 32 7))
(define token-key (make-bytes 16 3))
(define client-address #"client:4433")

(define (to-client! s bs)
  (set-sim-queue! s (cons (list (+ (sim-now s) (sim-delay s)) 'client bs #f 'server) (sim-queue s))))

(define (deliver! s to bs ecn from)
  (define now (sim-now s))
  (cond
    [(eq? to 'client) (conn-receive! (sim-client s) bs now #:ecn ecn #:from from)]
    [(sim-server-gone? s)
     (when (zero? (bitwise-and (bytes-ref bs 0) #x80))
       (define r (stateless-reset-datagram crypto reset-key (subbytes bs 1 9) (bytes-length bs)))
       (when r (to-client! s r)))]
    [(sim-server s) (conn-receive! (sim-server s) bs now #:ecn ecn #:from from)]
    [else
     (define-values (dcid scid token) (initial-packet-info bs))
     (define checked (and dcid (check-token crypto token-key client-address token now)))
     (cond
       [(and dcid (sim-retry? s) (not checked))
        (to-client! s (retry-datagram crypto token-key client-address dcid scid (make-bytes 8 #xee) now))]
       [(and dcid (>= (bytes-length bs) 1200))
       (define retry-odcid (and checked (eq? (car checked) 'retry) (cadr checked)))
       (define srv (make-server-conn #:config (sim-server-config s) #:crypto crypto #:tls (sim-server-tls s)
                                     #:original-dcid (or retry-odcid dcid) #:client-scid scid #:address from #:now now
                                     #:reset-key reset-key
                                     #:retry-scid (and retry-odcid dcid)
                                     #:validated? (and checked #t)
                                     #:new-token (sim-new-token s)))
       (set-sim-server! s srv)
       (set-sim-server-at! s now)
       (set-sim-odcid! s dcid)
       (set-sim-cscid! s scid)
       (conn-receive! srv bs now #:ecn ecn #:from from)])]))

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
        ;; in order of arrival time, and of sending for the same time (the queue is newest first)
        (define due (sort (reverse (filter (lambda (d) (<= (car d) (sim-now s))) (sim-queue s))) < #:key car))
        (set-sim-queue! s (filter (lambda (d) (> (car d) (sim-now s))) (sim-queue s)))
        (for ([d (in-list due)]) (deliver! s (cadr d) (caddr d) (cadddr d) (list-ref d 4)))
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

;; ---- phase Q5c: paths

(define (events-of evs kind) (for/list ([e evs] #:when (eq? (car e) kind)) (cdr e)))

(test-case "NAT rebinding: the server follows the client to its new address (RFC 9000 9.3)"
  (random-seed 40)
  (define s (make-sim))
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 5000)
  (run! s #:until (+ (sim-now s) 300))
  (define cids-before (length (events-of (sim-client-events s) 'cid-added)))
  ;; the client's packets now come from another address, and the answers go back through it
  (hash-set! (sim-routes-c->s s) 'server 'client-rebound)
  (hash-set! (sim-routes-s->c s) 'client-rebound 'server)
  (echo-test s #:streams 2 #:size 20000)
  (run! s #:until (+ (sim-now s) 2000))
  (check-equal? (events-of (sim-server-events s) 'path-changed) '((client-rebound)))
  (check-equal? (events-of (sim-server-events s) 'path-validated) '((client-rebound)))
  (check-true (conn-address-validated? (sim-server s)))
  (check-equal? (conn-peer-address (sim-server s)) 'client-rebound)
  ;; the server moved to a new connection ID of the client's and retired the old one; the client
  ;; issued another in its place (§5.1.2)
  (check-equal? (length (events-of (sim-client-events s) 'cid-retired)) 1)
  (check-equal? (length (events-of (sim-client-events s) 'cid-added)) (add1 cids-before)))

(test-case "client migration to a new path"
  (random-seed 41)
  (define s (make-sim))
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 5000)
  (hash-set! (sim-routes-c->s s) 'path2 'client2)
  (hash-set! (sim-routes-s->c s) 'client2 'path2)
  (conn-migrate! (sim-client s) 'path2 (sim-now s))
  (echo-test s #:streams 2 #:size 20000)
  (run! s #:until (+ (sim-now s) 2000))
  (check-equal? (conn-peer-address (sim-client s)) 'path2)
  (check-equal? (events-of (sim-client-events s) 'path-validated) '((path2)))
  (check-equal? (conn-peer-address (sim-server s)) 'client2)
  (check-equal? (events-of (sim-server-events s) 'path-validated) '((client2))))

(test-case "a path that does not validate: back to the old one (RFC 9000 9.3.2)"
  (random-seed 42)
  (define s (make-sim))
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 2000)
  (conn-migrate! (sim-client s) 'black-hole (sim-now s))   ; no route
  (run! s #:until (+ (sim-now s) 10000)
        #:done? (lambda (s) (pair? (events-of (sim-client-events s) 'path-validation-failed))))
  (check-equal? (events-of (sim-client-events s) 'path-validation-failed) '((black-hole)))
  (check-equal? (conn-peer-address (sim-client s)) 'server)
  (echo-test s #:streams 1 #:size 20000))

(test-case "the server cannot reach the client's new address: it goes back"
  (random-seed 43)
  (define s (make-sim))
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 2000)
  ;; the client's packets appear from a new address, but nothing sent there arrives
  (hash-set! (sim-routes-c->s s) 'server 'one-way)
  (define c (sim-client s))
  (define id (conn-open-stream! c))
  (conn-write! c id #"hello")
  (run! s #:until (+ (sim-now s) 10000)
        #:done? (lambda (s) (pair? (events-of (sim-server-events s) 'path-validation-failed))))
  (check-equal? (events-of (sim-server-events s) 'path-validation-failed) '((one-way)))
  (check-equal? (conn-peer-address (sim-server s)) 'client))

(test-case "a probing packet from another address gets a response there and moves nothing"
  (define-values (s keys) (established-with-keys 44))
  (define srv (sim-server s))
  (conn-receive! srv (forged-1rtt keys (conn-local-cid srv) (list (path-challenge #"12345678"))) (sim-now s) #:from 'elsewhere)
  (define-values (bs addr ecn) (conn-next-datagram! srv (sim-now s)))
  (check-equal? addr 'elsewhere)
  (check-equal? (conn-peer-address srv) 'client)
  (check-equal? (events-of (conn-take-events! srv) 'path-changed) '()))

(test-case "the client drops datagrams from addresses it does not know"
  (random-seed 45)
  (define s (make-sim))
  (run! s #:done? established?)
  (define c (sim-client s))
  (define srv (sim-server s))
  (define id (conn-open-stream! c))
  (conn-write! c id #"ping")
  (send-all! s 'client)
  (run! s #:until (+ (sim-now s) 25))
  (for ([ev (conn-take-events! srv)] #:when (eq? (car ev) 'readable)) (void))
  (conn-write! srv id #"pong")
  (define-values (bs addr ecn) (conn-next-datagram! srv (sim-now s)))
  (conn-receive! c bs (sim-now s) #:from 'stranger)
  (define-values (got st) (conn-read! c id 10))
  (check-equal? got #"" "not from the server's address")
  (conn-receive! c bs (sim-now s) #:from 'server)
  (define-values (got2 st2) (conn-read! c id 10))
  (check-equal? got2 #"pong"))

(test-case "preferred address (RFC 9000 9.6), and disable_active_migration"
  (random-seed 46)
  (define pa (preferred-address (bytes 192 0 2 1) 4433 (make-bytes 16 0) 0 #"" #""))
  (define params (struct-copy transport-params (quic-config-params default-quic-config) [preferred-address pa]))
  (define s (make-sim #:server-config (make-quic-config #:params params)))
  (run! s #:done? established?)
  (define got (conn-preferred-address (sim-client s)))
  (check-equal? (preferred-address-ipv4 got) (bytes 192 0 2 1))
  (check-equal? (bytes-length (preferred-address-cid got)) 8)
  (check-not-false (member (preferred-address-cid got) (conn-routing-cids (sim-server s))) "the server routes it")
  (hash-set! (sim-routes-c->s s) 'preferred 'client-at-preferred)
  (hash-set! (sim-routes-s->c s) 'client-at-preferred 'preferred)
  (conn-migrate! (sim-client s) 'preferred (sim-now s) #:preferred? #t)
  (echo-test s #:streams 1 #:size 10000)
  (run! s #:until (+ (sim-now s) 1000))
  (check-equal? (events-of (sim-client-events s) 'path-validated) '((preferred)))
  (define params2 (struct-copy transport-params (quic-config-params default-quic-config) [disable-active-migration? #t]))
  (define s2 (make-sim #:server-config (make-quic-config #:params params2)))
  (run! s2 #:done? established?)
  (check-exn exn:fail:contract? (lambda () (conn-migrate! (sim-client s2) 'path2 (sim-now s2)))))

;; ---- phase Q5c: 0-RTT

;; a first connection that leaves a ticket in the client context
(define (ticket! ctls cfg)
  (define s (make-sim #:client-config cfg #:server-config cfg #:client-tls ctls))
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 300))
  (check-false (conn-early-state (sim-client s)) "no ticket the first time")
  (conn-close! (sim-client s) 0 "done" (sim-now s))
  (run! s #:until (+ (sim-now s) 3000)))

;; request on a stream opened before the handshake; the server answers as soon as it reads it.
;; Returns (values s reply-time reply).
(define (early-request! ctls ccfg scfg)
  (define s (make-sim #:client-config ccfg #:server-config scfg #:client-tls ctls))
  (define c (sim-client s))
  (define id (conn-open-stream! c))
  (when id (conn-write! c id #"early request") (conn-finish! c id))
  (define reply #f)
  (define reply-at #f)
  (define (app s)
    (define srv (sim-server s))
    (when srv
      (for ([ev (sim-server-events s)] #:when (eq? (car ev) 'readable))
        (define-values (bs st) (conn-read! srv (cadr ev) 100))
        (when (eq? st 'fin) (conn-write! srv (cadr ev) (bytes-append #"echo: " bs)) (conn-finish! srv (cadr ev))))
      (set-sim-server-events! s (filter (lambda (e) (not (eq? (car e) 'readable))) (sim-server-events s))))
    (when (and id (not reply))
      (define-values (bs st) (conn-read! c id 100))
      (when (eq? st 'fin) (set! reply bs) (set! reply-at (sim-now s)))))
  (run! s #:until 5000 #:app app #:done? (lambda (s) reply))
  (values s id reply-at reply))

(test-case "0-RTT accepted: the request goes in the first flight (RFC 9001 4.6)"
  (random-seed 50)
  (define ctls (client-tls))
  (define cfg (make-quic-config #:early-data? #t))
  (ticket! ctls cfg)
  (define-values (s id at reply) (early-request! ctls cfg cfg))
  (check-not-false id "a stream before the handshake, under the remembered limits")
  (check-equal? reply #"echo: early request")
  (check-equal? (conn-early-state (sim-client s)) 'accepted)
  (check-not-false (member '(early-data accepted) (sim-client-events s)))
  ;; one round trip (2 x 20 ms) for request and answer, not two
  (check-true (<= at 45) (format "answer at ~a ms" at)))

(test-case "0-RTT rejected: the request goes again in 1-RTT"
  (random-seed 51)
  (define ctls (client-tls))
  (define cfg (make-quic-config #:early-data? #t))
  (ticket! ctls cfg)
  ;; the server's transport parameters changed since the ticket: another early-data context
  (define p2 (struct-copy transport-params (quic-config-params cfg) [initial-max-data (* 2 1024 1024)]))
  (define cfg2 (make-quic-config #:early-data? #t #:params p2))
  (define-values (s id at reply) (early-request! ctls cfg cfg2))
  (check-equal? reply #"echo: early request")
  (check-equal? (conn-early-state (sim-client s)) 'rejected)
  (check-not-false (member '(early-data rejected) (sim-client-events s)))
  (check-true (> at 60) (format "answer at ~a ms, after the handshake" at)))

(test-case "without a ticket no stream opens before the handshake"
  (random-seed 52)
  (define cfg (make-quic-config #:early-data? #t))
  (define s (make-sim #:client-config cfg #:server-config cfg))
  (check-false (conn-open-stream! (sim-client s)))
  (check-false (conn-early-state (sim-client s))))

;; ---- phase Q5c: path MTU and ECN

(test-case "path MTU discovery finds what the path carries (RFC 9000 14.3)"
  (random-seed 60)
  (define s (make-sim))
  (set-sim-mtu! s 1400)
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 100000)
  (run! s #:until (+ (sim-now s) 3000))
  (for ([conn (list (sim-client s) (sim-server s))])
    (define mds (recovery-max-datagram-size (conn-recovery conn)))
    (check-true (<= 1380 mds 1400) (format "found ~a" mds)))
  ;; a path wider than the configured maximum: the maximum
  (random-seed 61)
  (define s2 (make-sim))
  (run! s2 #:done? established?)
  (run! s2 #:until (+ (sim-now s2) 3000))
  (check-equal? (recovery-max-datagram-size (conn-recovery (sim-client s2))) 1452)
  ;; switched off
  (define off (make-quic-config #:pmtud? #f))
  (define s3 (make-sim #:client-config off #:server-config off))
  (run! s3 #:done? established?)
  (run! s3 #:until (+ (sim-now s3) 3000))
  (check-equal? (recovery-max-datagram-size (conn-recovery (sim-client s3))) 1200))

(test-case "path MTU discovery with loss"
  (random-seed 62)
  (define s (make-sim #:loss 0.1))
  (set-sim-mtu! s 1350)
  (run! s #:done? established?)
  (echo-test s #:streams 2 #:size 50000)
  (run! s #:until (+ (sim-now s) 5000))
  (define mds (recovery-max-datagram-size (conn-recovery (sim-client s))))
  (check-true (<= 1200 mds 1350) (format "found ~a, never above the path" mds)))

(test-case "ECN: validated on a path that carries the marks, given up where they are cleared"
  (random-seed 63)
  (define s (make-sim))
  (run! s #:done? established?)
  (echo-test s #:streams 1 #:size 30000)
  (check-equal? (recovery-ecn-state (conn-recovery (sim-client s))) 'capable)
  (check-equal? (recovery-ecn-state (conn-recovery (sim-server s))) 'capable)
  (random-seed 64)
  (define s2 (make-sim))
  (set-sim-ecn-mode! s2 'bleach)
  (run! s2 #:done? established?)
  (echo-test s2 #:streams 1 #:size 30000)
  (check-equal? (recovery-ecn-state (conn-recovery (sim-client s2))) 'failed)
  (check-equal? (recovery-ecn-state (conn-recovery (sim-server s2))) 'failed)
  (define off (make-quic-config #:ecn? #f))
  (define s3 (make-sim #:client-config off))
  (run! s3 #:done? established?)
  (define-values (bs addr ecn) (conn-next-datagram! (sim-client s3) (sim-now s3)))
  (check-false ecn "not marked when switched off"))

(test-case "ECN: CE marks are a congestion signal without loss (RFC 9002 7.1)"
  (random-seed 65)
  (define s (make-sim))
  (set-sim-ecn-mode! s 0.05)
  (run! s #:done? established?)
  (echo-test s #:streams 2 #:size 100000)
  (define r (conn-recovery (sim-client s)))
  (check-equal? (recovery-ecn-state r) 'capable)
  (check-true (< (recovery-ssthresh r) +inf.0) "a congestion event happened")
  (random-seed 65)
  (define s2 (make-sim))
  (run! s2 #:done? established?)
  (echo-test s2 #:streams 2 #:size 100000)
  (check-equal? (recovery-ssthresh (conn-recovery (sim-client s2))) +inf.0 "none without CE or loss"))

(test-case "path MTU: one lost probe does not give a size up (RFC 8899 MAX_PROBES)"
  (random-seed 66)
  (define s (make-sim))
  (set-sim-drop-large! s 2)   ; the first probe of each side
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 8000))
  (check-equal? (recovery-max-datagram-size (conn-recovery (sim-client s))) 1452)
  (check-equal? (recovery-max-datagram-size (conn-recovery (sim-server s))) 1452))

(test-case "a new path starts again from 1200 bytes"
  (random-seed 67)
  (define s (make-sim))
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 3000))
  (check-equal? (recovery-max-datagram-size (conn-recovery (sim-client s))) 1452)
  (hash-set! (sim-routes-c->s s) 'narrow 'client-narrow)
  (hash-set! (sim-routes-s->c s) 'client-narrow 'narrow)
  (set-sim-mtu! s 1300)
  (conn-migrate! (sim-client s) 'narrow (sim-now s))
  ;; at once, not after a new search (the old size is lost on this path): 200 ms measured with the
  ;; reset, 1280 ms without
  (define t0 (sim-now s))
  (echo-test s #:streams 1 #:size 50000 #:until (+ (sim-now s) 3000))
  (check-true (<= (- (sim-now s) t0) 600) (format "echo took ~a ms" (- (sim-now s) t0)))
  (check-true (<= (recovery-max-datagram-size (conn-recovery (sim-client s))) 1300)))

(test-case "packets that arrive before their keys are kept and opened later (RFC 9001 4.1.4)"
  (random-seed 68)
  (define s (make-sim))
  (define c (sim-client s))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (define srv (make-server-conn #:crypto crypto #:tls server-tls #:original-dcid dcid #:client-scid scid
                                #:address 'client #:now 0))
  (conn-receive! srv ch 20 #:from 'client)
  ;; 0.5-RTT data: the server writes before the client has finished
  (define id (conn-open-stream! srv #:bidi? #f))
  (conn-write! srv id #"half a round trip")
  (conn-finish! srv id)
  ;; every packet of the server's flight in a datagram of its own, newest first: the 1-RTT packet
  ;; arrives before the Handshake packet that brings the keys for it
  (define packets
    (for*/fold ([acc '()]) ([bs (let loop ([acc '()])
                                  (define-values (bs addr ecn) (conn-next-datagram! srv 20))
                                  (if bs (loop (cons bs acc)) (reverse acc)))])
      (let loop ([start 0] [acc acc])
        (if (< start (bytes-length bs))
            (let-values ([(h next) (parse-packet bs start (bytes-length bs) #:short-dcid-length 8)])
              (loop next (cons (subbytes bs start next) acc)))
            acc))))
  (check-true (>= (length packets) 3))
  (for ([bs packets]) (conn-receive! c bs 40 #:from 'server))
  (define-values (got st) (conn-read! c id 100))
  (check-equal? got #"half a round trip"))

;; ---- 0-RTT rejected under smaller limits (RFC 9000 7.4.1)

;; A client with a ticket opens streams and writes before the handshake; the server rejects 0-RTT and
;; its transport parameters are `p2`. write!: (client-conn) -> hash id -> bytes expected at the
;; server (or 'reset). The server reads as data arrives, and must get all of it, with no error on either side.
(define (rejected-early-data p2 write! #:client-tls [wrap values] #:until [until 20000])
  (define ctls (client-tls))
  (define cfg (make-quic-config #:early-data? #t))
  (ticket! ctls cfg)
  (define s (make-sim #:client-config cfg #:server-config (make-quic-config #:early-data? #t #:params p2) #:client-tls (wrap ctls)))
  (define expected (write! (sim-client s)))
  (define got (make-hasheqv))
  (define done (make-hasheqv))
  (define (app s)
    (define srv (sim-server s))
    (when srv
      (for ([ev (sim-server-events s)])
        (case (car ev)
          [(readable)
           (define id (cadr ev))
           (define-values (bs st) (conn-read! srv id 100000))
           (hash-update! got id (lambda (b) (bytes-append b bs)) #"")
           (when (eq? st 'fin)
             (hash-set! done id #t)
             (unless (bitwise-bit-set? id 1) (conn-finish! srv id)))]
          [(reset)
           (define-values (bs st) (conn-read! srv (cadr ev) 1))
           (hash-set! got (cadr ev) 'reset)
           (hash-set! done (cadr ev) #t)
           (unless (bitwise-bit-set? (cadr ev) 1) (conn-finish! srv (cadr ev)))]))
      (set-sim-server-events! s '())))
  (run! s #:until until #:app app
        #:done? (lambda (s) (or (= (hash-count done) (hash-count expected)) (conn-error (sim-client s)))))
  (check-equal? (conn-early-state (sim-client s)) 'rejected)
  (check-false (conn-error (sim-client s)) "the client")
  (check-false (conn-error (sim-server s)) "the server")
  (for ([(id bs) (in-hash expected)])
    (check-true (equal? (hash-ref got id #f) bs) (format "stream ~a: ~a" id (let ([g (hash-ref got id #f)]) (if (bytes? g) (bytes-length g) g))))))

;; ---- 0-RTT data that fills the congestion window, with packets of the handshake lost

;; A client with a ticket writes `size` bytes before the handshake; the server answers with `reply` bytes
;; when the first of them arrives. lose?: (who i) -> whether the network drops the datagram number i
;; (from 0) of 'client or 'server; at least 9 datagrams are the 0-RTT data the window allows. The clock when
;; both have everything, or what went wrong.
(define (early-data-with-loss size reply lose?)
  (define ctls (client-tls))
  (define cfg (make-quic-config #:early-data? #t))
  (ticket! ctls cfg)
  (define s (make-sim #:client-config cfg #:server-config cfg #:client-tls ctls))
  (define counts (make-hasheq))
  (set-sim-lose?! s (lambda (who)
                      (define i (hash-ref counts who 0))
                      (hash-set! counts who (add1 i))
                      (lose? who i)))
  (define c (sim-client s))
  (define id (conn-open-stream! c))
  (conn-write! c id (make-bytes size 65))
  (conn-finish! c id)
  (define got 0)
  (define back 0)
  (define-values (server-done? client-done?) (values #f #f))
  (define (app s)
    (define srv (sim-server s))
    (when srv
      (for ([ev (sim-server-events s)] #:when (eq? (car ev) 'readable))
        (define-values (bs st) (conn-read! srv id 1000000))
        (when (and (zero? got) (positive? (bytes-length bs)))
          (conn-write! srv id (make-bytes reply 66))
          (conn-finish! srv id))
        (set! got (+ got (bytes-length bs)))
        (when (eq? st 'fin) (set! server-done? #t)))
      (set-sim-server-events! s '()))
    (unless client-done?
      (define-values (bs st) (conn-read! c id 1000000))
      (set! back (+ back (bytes-length bs)))
      (when (eq? st 'fin) (set! client-done? #t))))
  (run! s #:until 100000 #:app app #:done? (lambda (s) (or (and server-done? client-done?) (conn-error c))))
  (if (and server-done? client-done? (= got size) (= back reply))
      (sim-now s)
      (list 'server-got got 'client-got back (conn-early-state c) (conn-error c))))

;; Application data has no PTO before the handshake is confirmed, so lost 0-RTT packets stay in the
;; window; the client's CRYPTO data must get out all the same (RFC 9002 6.2.2.1).
(test-case "0-RTT data that fills the window, its first datagrams lost: the handshake completes at the first probe"
  (random-seed 53)
  (for ([n '(1 2 5 10)])
    (define at (early-data-with-loss 50000 100 (lambda (who i) (and (eq? who 'client) (< i n)))))
    ;; the Initial packet's PTO (999 ms), then a few round trips of 40 ms
    (check-true (and (real? at) (< at 1700)) (format "~a datagrams lost: ~a" n at)))
  ;; the first probes lost too
  (for ([n '(11 12 13)])
    (define at (early-data-with-loss 50000 100 (lambda (who i) (and (eq? who 'client) (< i n)))))
    (check-true (and (real? at) (< at 8000)) (format "~a datagrams lost: ~a" n at))))

;; Any of the first 14 datagrams each way lost, among them ACKs, so that either side's CRYPTO data can
;; be declared lost while application data fills its window; nothing is lost after them.
(for ([reply '(100 60000)])
  (test-case (format "0-RTT data that fills the window, ~a bytes back, many of the first datagrams lost" reply)
    (define stuck
      (for*/list ([seed 60]
                  [at (in-value (begin (random-seed seed)
                                       (early-data-with-loss 50000 reply (lambda (who i) (and (< i 14) (< (random) 0.4))))))]
                  #:unless (real? at))
        (cons seed at)))
    (check-equal? stuck '())))

(define early-params (quic-config-params default-quic-config))
(define (write-streams! n size #:bidi? [bidi? #t])
  (lambda (c)
    (for/hasheqv ([i n])
      (define id (conn-open-stream! c #:bidi? bidi?))
      (define data (make-bytes size (+ 65 (modulo i 26))))
      (conn-write! c id data)
      (conn-finish! c id)
      (values id data))))

(test-case "0-RTT rejected: a smaller stream window holds for the data sent again"
  (random-seed 53)
  (rejected-early-data (struct-copy transport-params early-params [initial-max-stream-data-bidi-remote 1000]) (write-streams! 1 5000)))

(test-case "0-RTT rejected: a smaller connection window"
  (random-seed 54)
  (rejected-early-data (struct-copy transport-params early-params [initial-max-data 1500]) (write-streams! 4 2000)))

(test-case "0-RTT rejected: a lower stream limit; the streams beyond it wait for MAX_STREAMS"
  (random-seed 55)
  (rejected-early-data (struct-copy transport-params early-params [initial-max-streams-bidi 2] [initial-max-streams-uni 0])
                       (write-streams! 5 300))
  (random-seed 56)
  (rejected-early-data (struct-copy transport-params early-params [initial-max-streams-uni 1])
                       (write-streams! 4 700 #:bidi? #f)))

(test-case "0-RTT rejected: a stream reset before that has a final size of 0"
  (random-seed 57)
  (rejected-early-data
   (struct-copy transport-params early-params [initial-max-stream-data-bidi-remote 1000] [initial-max-streams-bidi 1])
   (lambda (c)
     (define a (conn-open-stream! c))
     (define b (conn-open-stream! c))
     (conn-write! c a (make-bytes 3000 65))
     (conn-write! c b (make-bytes 3000 66))
     ;; the data goes in 0-RTT packets that never arrive
     (let loop () (define-values (bs addr ecn) (conn-next-datagram! c 0)) (when bs (loop)))
     (conn-reset-stream! c a 9)
     (conn-reset-stream! c b 9)
     (hasheqv a 'reset b 'reset))))

;; After a HelloRetryRequest the rejection comes before the server's transport parameters. TLS here
;; does the same by handing that event over at the first Initial data from the server.
(define (reject-first-tls tls)
  (quic-tls (quic-tls-role tls)
            (make-keyword-procedure
             (lambda (kws kw-args)
               (define ss (keyword-apply (quic-tls-new-session tls) kws kw-args '()))
               (define held '())
               (define said? #f)
               (struct-copy tls-session ss
                            [next-event
                             (lambda ()
                               (let loop ()
                                 (define e (if (pair? held) (begin0 (car held) (set! held (cdr held))) ((tls-session-next-event ss))))
                                 (cond
                                   [(not e) #f]
                                   [(eq? (tls-event-kind e) 'early-data-rejected) (loop)]
                                   [(and (not said?) (eq? (tls-event-kind e) 'read-secret))
                                    (set! said? #t)
                                    (set! held (list e))
                                    (tls-event 'early-data-rejected #f #f #f)]
                                   [else e])))])))))

(test-case "0-RTT rejected before the server's transport parameters are known"
  (random-seed 58)
  (rejected-early-data (struct-copy transport-params early-params [initial-max-stream-data-bidi-remote 1000] [initial-max-streams-bidi 1])
                       (write-streams! 3 5000) #:client-tls reject-first-tls))

;; ---- rules checked one by one, some with the engine's own fields

(define conn-ns (module->namespace '(lib "net/quic/conn/util/conn.rkt")))
(define (internal name) (eval name conn-ns))

(test-case "version negotiation is ignored after a Retry (RFC 9000 6.2)"
  (random-seed 80)
  (define c (make-client-conn #:crypto crypto #:tls (client-tls) #:server-name "localhost" #:address 'server #:now 0))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (conn-receive! c (retry-datagram crypto token-key client-address dcid scid (make-bytes 8 #xee) 0) 10)
  (check-equal? (conn-take-events! c) '((retry)))
  (conn-receive! c (build-version-negotiation scid (make-bytes 8 #xee) (list #x0a0a0a0a)) 20)
  (check-equal? (conn-state c) 'handshake)
  (check-false (conn-error c)))

(test-case "a server refuses a first Initial: the client reads CONNECTION_REFUSED (RFC 9000 5.2.2)"
  (define refusal-datagram (dynamic-require '(lib "net/quic/conn/util/stateless.rkt") 'refusal-datagram))
  (define c (make-client-conn #:crypto crypto #:tls (client-tls) #:server-name "localhost" #:address 'server #:now 0))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (define r (refusal-datagram crypto dcid scid))
  (check-true (< (bytes-length r) 100))
  (conn-receive! c r 10)
  (check-equal? (conn-error c) (list 'transport CONNECTION_REFUSED #"")))

(test-case "the congestion window grows only while it is what limits sending (RFC 9002 7.8)"
  (random-seed 81)
  (define s (make-sim #:client-config (make-quic-config #:pmtud? #f) #:server-config (make-quic-config #:pmtud? #f)))
  (run! s #:done? established?)
  (define c (sim-client s))
  (define r (conn-recovery c))
  (define id (conn-open-stream! c #:bidi? #f))
  (define w0 (recovery-congestion-window r))
  ;; a small message each round trip
  (for ([i 200])
    (conn-write! c id (make-bytes 100 65))
    (run! s #:until (+ (sim-now s) 50)))
  (check-true (<= (recovery-congestion-window r) (+ w0 1200)) (format "~a after 200 small messages, ~a before" (recovery-congestion-window r) w0))
  ;; as much as the window takes
  (conn-write! c id (make-bytes 200000 66))
  (run! s #:until (+ (sim-now s) 300))
  (check-true (> (recovery-congestion-window r) (* 3 w0)) (format "~a in the middle of a transfer" (recovery-congestion-window r))))

(test-case "stateless reset: only the token of the connection ID in use counts (RFC 9000 10.3.1)"
  (random-seed 82)
  (define s (make-sim))
  (run! s #:done? established?)
  (run! s #:until (+ (sim-now s) 500))
  (define c (sim-client s))
  (define seq ((internal 'conn-peer-cid-seq) c))
  (define cids ((internal 'conn-peer-cids) c))
  (define (reset-with tok) (bytes-append (bytes #x40) (make-bytes 30 1) tok))
  (check-true (>= (length cids) 3) "the server issued spare connection IDs")
  (for ([e cids] #:unless (= seq (vector-ref e 0)))
    (check-false (conn-stateless-reset! c (reset-with (vector-ref e 2)) (sim-now s)) (format "never used: ~a" (vector-ref e 0))))
  (check-equal? (conn-state c) 'established)
  (define used (vector-ref (findf (lambda (e) (= seq (vector-ref e 0))) cids) 2))
  (check-true (conn-stateless-reset! c (reset-with used) (sim-now s))))

(test-case "a server drops its 0-RTT keys soon after the first 1-RTT packet (RFC 9001 4.9.3)"
  (random-seed 83)
  (define ctls (client-tls))
  (define cfg (make-quic-config #:early-data? #t))
  (ticket! ctls cfg)
  (define-values (s id at reply) (early-request! ctls cfg cfg))
  (check-equal? (conn-early-state (sim-client s)) 'accepted)
  (define srv (sim-server s))
  (define keys (internal 'conn-zero-rtt-read))
  (check-not-false (keys srv) "kept for packets that arrive late")
  (run! s #:until (+ (sim-now s) 200))
  (check-equal? (conn-state srv) 'established)
  (run! s #:until (+ (sim-now s) 1500))
  (check-false (keys srv)))

(test-case "a closing connection answers fewer and fewer datagrams, and only its peer's (RFC 9000 10.2.1)"
  (random-seed 84)
  (define s (make-sim))
  (run! s #:done? established?)
  (define srv (sim-server s))
  (define now (sim-now s))
  (define (sent!) (let loop ([n 0]) (define-values (bs a e) (conn-next-datagram! srv now)) (if bs (loop (add1 n)) n)))
  (conn-close! srv 0 "bye" now)
  (check-equal? (sent!) 1)
  (define n
    (for/sum ([i 1000])
      (conn-receive! srv (make-bytes 50 #x41) now #:from 'client)
      (sent!)))
  (check-equal? n 10 "for datagrams 1, 2, 4 ... 512")
  (for ([i 1000]) (conn-receive! srv (make-bytes 50 #x41) now #:from 'elsewhere))
  (check-equal? (sent!) 0))

;; the TLS interface with a count of sessions closed
(define (counting-tls tls closed)
  (quic-tls (quic-tls-role tls)
            (make-keyword-procedure
             (lambda (kws kw-args)
               (define ss (keyword-apply (quic-tls-new-session tls) kws kw-args '()))
               (struct-copy tls-session ss [close (lambda () (set-box! closed (add1 (unbox closed))) ((tls-session-close ss)))])))))

(test-case "the TLS session is freed when the connection closes; what it agreed on stays readable"
  (random-seed 85)
  (define cc (box 0))
  (define sc (box 0))
  (define s (make-sim #:client-tls (counting-tls (client-tls) cc) #:server-tls (counting-tls server-tls sc)))
  (run! s #:done? established?)
  (check-equal? (list (unbox cc) (unbox sc)) '(0 0))
  (conn-close! (sim-client s) 0 "done" (sim-now s))
  (run! s #:until (+ (sim-now s) 100))
  (check-equal? (list (unbox cc) (unbox sc)) '(1 1))
  (check-equal? (tls-alpn (sim-client s)) "h3")
  (check-equal? (tls-alpn (sim-server s)) "h3")
  (run! s #:until (+ (sim-now s) 10000))
  (check-equal? (list (unbox cc) (unbox sc)) '(1 1))
  ;; idle timeout, without a packet from anyone
  (define ic (box 0))
  (define s2 (make-sim #:client-tls (counting-tls (client-tls) ic)))
  (set-sim-drop-c->s?! s2 #t)
  (run! s2 #:until 100000 #:done? (lambda (s) (eq? 'closed (conn-state (sim-client s)))))
  (check-equal? (conn-error (sim-client s2)) '(idle))
  (check-equal? (unbox ic) 1))

(test-case "AEAD limits of a connection (RFC 9001 6.6)"
  (random-seed 86)
  (define s (make-sim))
  (run! s #:done? established?)
  (define c (sim-client s))
  (define srv (sim-server s))
  ;; the keys are updated before the confidentiality limit
  (define limit (cipher-suite-confidentiality-limit (packet-keys-suite ((internal 'pspace-write-keys) ((internal 'conn-app) c)))))
  (echo-test s #:streams 1 #:size 1000)
  (define phase (conn-key-phase c))
  ((internal 'set-conn-protected-count!) c (- limit (quotient limit 16)))
  (echo-test s #:streams 1 #:size 1000)
  (check-not-equal? (conn-key-phase c) phase "updated")
  (check-false (conn-error c))
  ;; packets that do not open count against the integrity limit
  (define integrity (cipher-suite-integrity-limit (packet-keys-suite ((internal 'pspace-read-keys) ((internal 'conn-app) srv)))))
  ((internal 'set-conn-auth-failures!) srv (- integrity 2))
  (define junk (bytes-append (bytes #x40) (conn-local-cid srv) (make-bytes 40 0)))
  (conn-receive! srv junk (sim-now s) #:from 'client)
  (check-equal? (conn-state srv) 'established)
  (conn-receive! srv junk (sim-now s) #:from 'client)
  (check-equal? (conn-state srv) 'closing)
  (check-equal? (cadr (conn-error srv)) AEAD_LIMIT_REACHED))
