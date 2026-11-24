#lang racket/base
;; net/quic: limits on what a peer can make an engine or an endpoint do (review v6, Q-1 to Q-5):
;;  Q-1  bytes sent to an address that is not validated: at most three times the bytes received
;;       from it, PATH_RESPONSE, PATH_CHALLENGE and path MTU probes included (RFC 9000 8.1, 8.2.1,
;;       9.3.1, 14.3)
;;  Q-2  the reassembly buffer: the cost of an insert does not grow with the chunks already held
;;  Q-3  frames queued in answer to NEW_CONNECTION_ID / RETIRE_CONNECTION_ID are bounded (5.1.2)
;;  Q-4  an endpoint holds a bounded number of connections whose handshake is not complete, and
;;       gives them up after a handshake timeout
;;  Q-5  a packet number below what the duplicate filter remembers is a duplicate (12.3)
;; The engine tests forge 1-RTT packets with the client's keys (a peer that has the keys and
;; misbehaves) and read two of the engine's own fields through its module namespace.

(require rackunit
         racket/list
         racket/runtime-path
         racket/udp
         openssl/rkttls
         net/quic/wire/util/error
         net/quic/wire/util/packet
         net/quic/wire/util/frame
         net/quic/crypto/util/protection
         net/quic/crypto/component/rktcrypto
         net/quic/tls/util/interface
         net/quic/tls/component/rkttls
         net/quic/stream/util/recv-buffer
         net/quic/udp/util/interface
         net/quic/udp/component/ffi
         net/quic/conn/util/config
         net/quic/conn/util/conn
         net/quic/endpoint/component/endpoint)

(define-runtime-path certs "certs")
(define (cert f) (build-path certs f))

(define crypto (make-rktcrypto-quic-crypto))
(define server-tls (make-rkttls-quic-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("h3"))))
(define (client-tls) (make-rkttls-quic-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("h3"))))

(define conn-ns (module->namespace '(lib "net/quic/conn/util/conn.rkt")))
(define (internal name) (eval name conn-ns))
(define conn-app-pending (internal 'conn-app-pending))
(define conn-app (internal 'conn-app))
(define make-ack-frame (internal 'make-ack-frame))

;; the TLS interface, with the client's 1-RTT write keys put in `box` as they appear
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

;; a 1-RTT packet from the client to `dcid`, protected with the client's 1-RTT keys
(define (forged-1rtt keys dcid frames #:pn [pn 100000])
  (define-values (h off) (build-short-header dcid pn 4))
  (protect-packet crypto keys h off pn (bytes-append (frames->bytes frames) (make-bytes 30 0))))

;; a client and a server engine with a confirmed handshake: (values server keys now)
(define (established #:server-config [sc default-quic-config])
  (define secret (box #f))
  (define c (make-client-conn #:crypto crypto #:tls (capturing-tls (client-tls) secret) #:server-name "localhost"
                              #:address 'server #:now 0))
  (define srv #f)
  (define now 0)
  (define (pump!)
    (let loop ()
      (define-values (bs a e) (conn-next-datagram! c now))
      (when bs
        (unless srv
          (define-values (dcid scid token) (initial-packet-info bs))
          (set! srv (make-server-conn #:config sc #:crypto crypto #:tls server-tls #:original-dcid dcid #:client-scid scid
                                      #:address 'client #:now now #:reset-key (make-bytes 32 7))))
        (conn-receive! srv bs now #:from 'client)
        (loop)))
    (when srv
      (let loop ()
        (define-values (bs a e) (conn-next-datagram! srv now))
        (when bs (conn-receive! c bs now #:from 'server) (loop)))))
  (define (tick!)
    (set! now (+ now 5))
    (for ([x (list c srv)] #:when x)
      (define t (conn-next-timeout x now))
      (when (and t (<= t now)) (conn-handle-timeout! x now))))
  (let loop ([i 0])
    (pump!)
    (unless (and srv (conn-handshake-confirmed? c) (conn-handshake-confirmed? srv))
      (when (> i 2000) (error 'established "no handshake"))
      (tick!)
      (loop (add1 i))))
  (for ([i 40]) (pump!) (tick!))
  (conn-take-events! srv)
  (values srv (unbox secret) now))

;; everything the server has to send now: (values bytes-to-addr datagrams-to-addr)
(define (drain! srv now addr)
  (let loop ([bytes 0] [count 0])
    (define-values (bs to ecn) (conn-next-datagram! srv now))
    (cond
      [(not bs) (values bytes count)]
      [(equal? to addr) (loop (+ bytes (bytes-length bs)) (add1 count))]
      [else (loop bytes count)])))

;; the server alone for `ms` of its clock, nothing arriving: (values bytes-to-addr now)
(define (run-alone! srv now ms addr)
  (for/fold ([total 0] [now now]) ([step (quotient ms 5)])
    (define-values (n k) (drain! srv now addr))
    (define now* (+ now 5))
    (define t (conn-next-timeout srv now*))
    (when (and t (<= t now*)) (conn-handle-timeout! srv now*))
    (values (+ total n) now*)))

(define (events-of evs kind) (for/list ([e evs] #:when (eq? (car e) kind)) (cdr e)))
(define (challenge i) (path-challenge (integer->integer-bytes (+ 1000 i) 8 #f #t)))

;; ---- Q-1

(test-case "Q-1: many PATH_CHALLENGE frames from another address are answered within three times the bytes received"
  (for ([n '(1 3 10 50 120)])
    (define-values (srv keys now) (established))
    (define pkt (forged-1rtt keys (conn-local-cid srv) (for/list ([i n]) (challenge i))))
    (conn-receive! srv pkt now #:from 'victim)
    (define-values (sent count) (drain! srv now 'victim))
    (check-true (positive? count) (format "~a challenges: a response is sent" n))
    (check-true (<= sent (* 3 (bytes-length pkt)))
                (format "~a challenges in ~a bytes: ~a bytes in ~a datagrams sent back" n (bytes-length pkt) sent count))
    (check-equal? (conn-peer-address srv) 'client)
    ;; again and again: the total stays within three times the total
    (define-values (rx tx)
      (for/fold ([rx (bytes-length pkt)] [tx sent]) ([round 20])
        (define p (forged-1rtt keys (conn-local-cid srv) (for/list ([i n]) (challenge (+ i (* 1000 round)))) #:pn (+ 100001 round)))
        (conn-receive! srv p now #:from 'victim)
        (define-values (more k) (drain! srv now 'victim))
        (values (+ rx (bytes-length p)) (+ tx more))))
    (check-true (<= tx (* 3 rx)) (format "~a challenges, 21 packets: ~a received, ~a sent" n rx tx))))

(test-case "Q-1: a challenge on the validated current path is still answered with a padded datagram"
  (define-values (srv keys now) (established))
  (conn-receive! srv (forged-1rtt keys (conn-local-cid srv) (list (challenge 0))) now #:from 'client)
  (define-values (bs to ecn) (conn-next-datagram! srv now))
  (check-equal? to 'client)
  (check-equal? (bytes-length bs) 1200))

(test-case "Q-1: CONNECTION_CLOSE sent again for each datagram stays within the limit of an address that is not validated"
  (define c (make-client-conn #:crypto crypto #:tls (client-tls) #:server-name "localhost" #:address 'server #:now 0))
  (define-values (ch a e) (conn-next-datagram! c 0))
  (define-values (dcid scid token) (initial-packet-info ch))
  (define srv (make-server-conn #:crypto crypto #:tls server-tls #:original-dcid dcid #:client-scid scid
                                #:address 'client #:now 0))
  (conn-receive! srv ch 0 #:from 'client)
  (define-values (flight k) (drain! srv 0 'client))
  (check-false (conn-address-validated? srv))
  (conn-close! srv 0 "going away" 0)
  (define-values (rx tx)
    (for/fold ([rx (bytes-length ch)] [tx flight]) ([i 300])
      (conn-receive! srv (make-bytes 10 0) 0 #:from 'client)
      (define-values (n k) (drain! srv 0 'client))
      (values (+ rx 10) (+ tx n))))
  (check-true (> tx flight) "CONNECTION_CLOSE is sent")
  (check-true (<= tx (* 3 rx)) (format "~a received, ~a sent" rx tx)))

(test-case "Q-1: after a move to an address that never answers, the server sends it at most three times what came from it"
  (define-values (srv keys now) (established))
  (define pkt (forged-1rtt keys (conn-local-cid srv) (list (ping))))
  (conn-receive! srv pkt now #:from 'victim)
  (check-equal? (conn-peer-address srv) 'victim "a non-probing packet moves the connection (RFC 9000 9.3)")
  (check-false (conn-address-validated? srv))
  (define-values (sent now2) (run-alone! srv now 20000 'victim))
  (check-true (positive? sent) "the new path is challenged")
  (check-true (<= sent (* 3 (bytes-length pkt))) (format "~a bytes received, ~a sent in 20 s" (bytes-length pkt) sent))
  (define evs (conn-take-events! srv))
  (check-equal? (events-of evs 'path-validation-failed) '((victim)))
  (check-equal? (conn-peer-address srv) 'client "back on the old path"))

(test-case "Q-1: responses sent before the move count against the same address"
  (define-values (srv keys now) (established))
  (define p1 (forged-1rtt keys (conn-local-cid srv) (list (challenge 1))))
  (conn-receive! srv p1 now #:from 'victim)
  (define-values (s1 k1) (drain! srv now 'victim))
  (define p2 (forged-1rtt keys (conn-local-cid srv) (list (ping) (challenge 2)) #:pn 100001))
  (conn-receive! srv p2 now #:from 'victim)
  (check-equal? (conn-peer-address srv) 'victim)
  (define-values (s2 now2) (run-alone! srv now 20000 'victim))
  (check-true (<= (+ s1 s2) (* 3 (+ (bytes-length p1) (bytes-length p2))))
              (format "~a received, ~a sent" (+ (bytes-length p1) (bytes-length p2)) (+ s1 s2))))

(test-case "Q-1: two addresses in turn get no more than three times their own bytes each"
  (define-values (srv keys now) (established))
  (define (drain-all! tx now)
    (let loop ([tx tx])
      (define-values (bs to ecn) (conn-next-datagram! srv now))
      (if bs (loop (hash-update tx to (lambda (n) (+ n (bytes-length bs))) 0)) tx)))
  (define-values (rx tx now*)
    (for/fold ([rx (hash)] [tx (hash)] [now now]) ([i 6])
      (define addr (if (even? i) 'victim-a 'victim-b))
      (define p (forged-1rtt keys (conn-local-cid srv) (list (ping)) #:pn (+ 100000 i)))
      (conn-receive! srv p now #:from addr)
      (for/fold ([rx (hash-update rx addr (lambda (n) (+ n (bytes-length p))) 0)] [tx tx] [now now]) ([step 100])
        (define tx2 (drain-all! tx now))
        (define now2 (+ now 5))
        (define t (conn-next-timeout srv now2))
        (when (and t (<= t now2)) (conn-handle-timeout! srv now2))
        (values rx tx2 now2))))
  (check-true (positive? (hash-ref tx 'victim-a 0)))
  (for ([addr '(victim-a victim-b)])
    (check-true (<= (hash-ref tx addr 0) (* 3 (hash-ref rx addr)))
                (format "~a: ~a received, ~a sent" addr (hash-ref rx addr) (hash-ref tx addr 0)))))

;; ---- Q-2

;; a model of the buffer: a byte vector and which offsets are filled (the first copy stays)
(define (model-run ops size)
  (define data (make-bytes size 0))
  (define have (make-vector size #f))
  (define b (make-recv-buffer))
  (define read-pos 0)
  (define out (open-output-bytes))
  (define want (open-output-bytes))
  (for ([op (in-list ops)])
    (case (car op)
      [(insert)
       (define off (cadr op))
       (define bs (caddr op))
       (recv-buffer-insert! b off bs #f)
       (for ([x (in-bytes bs)] [i (in-naturals off)])
         (unless (or (< i read-pos) (vector-ref have i))
           (vector-set! have i #t)
           (bytes-set! data i x)))]
      [(read)
       (define got (recv-buffer-read! b (cadr op)))
       (write-bytes got out)
       (define n (let loop ([n 0]) (if (and (< n (cadr op)) (< (+ read-pos n) size) (vector-ref have (+ read-pos n))) (loop (add1 n)) n)))
       (write-bytes (subbytes data read-pos (+ read-pos n)) want)
       (set! read-pos (+ read-pos n))])
    (define readable (let loop ([i read-pos]) (if (and (< i size) (vector-ref have i)) (loop (add1 i)) (- i read-pos))))
    (define buffered (for/sum ([i (in-range read-pos size)]) (if (vector-ref have i) 1 0)))
    (check-equal? (recv-buffer-readable b) readable)
    (check-equal? (recv-buffer-buffered b) buffered)
    (check-equal? (recv-buffer-read-offset b) read-pos))
  (check-equal? (get-output-bytes out) (get-output-bytes want)))

(test-case "Q-2: the reassembly buffer against a model (random offsets, overlaps, reads in between)"
  (for ([seed 40])
    (random-seed (+ 7000 seed))
    (define size 600)
    (define ops
      (for/list ([i 300])
        (if (zero? (random 5))
            (list 'read (random 80))
            (let* ([off (random size)] [len (min (- size off) (add1 (random (if (zero? (random 3)) 60 4))))])
              (list 'insert off (apply bytes (for/list ([j len]) (random 256))))))))
    (model-run ops size)))

(test-case "Q-2: descending, alternating and covering inserts"
  (model-run (append (for/list ([i 200]) (list 'insert (- 399 (* 2 i)) (bytes (modulo i 251))))   ; odd offsets, downwards
                     (list (list 'insert 0 (make-bytes 400 7)) (list 'read 1000)))
             400)
  (model-run (append (for/list ([i 100]) (list 'insert (* 4 i) (bytes 1 2)))
                     (for/list ([i 100]) (list 'insert (+ 1 (* 4 i)) (bytes 9 9 9 9)))
                     (list (list 'read 150) (list 'insert 100 (make-bytes 300 5)) (list 'read 1000)))
             410))

(test-case "Q-2: inserting one-byte chunks at every other offset does not slow down with the chunks held"
  (define (time-inserts n)
    (define b (make-recv-buffer))
    (define t0 (current-inexact-milliseconds))
    (for ([i n]) (recv-buffer-insert! b (+ 1 (* 2 i)) #"x" #f))
    (define dt (- (current-inexact-milliseconds) t0))
    (check-equal? (recv-buffer-buffered b) n)
    (check-equal? (recv-buffer-readable b) 0)
    dt)
  (time-inserts 2000)
  ;; 1953 ms for 8000 chunks, growing fourfold with twice the chunks, before the buffer became a tree
  (define dt (time-inserts 32000))
  (check-true (< dt 4000) (format "32000 chunks took ~a ms" dt))
  ;; the same chunks arriving downwards, and in-order data that is not read
  (define b (make-recv-buffer))
  (define t0 (current-inexact-milliseconds))
  (for ([i 32000]) (recv-buffer-insert! b (- 64001 (* 2 i)) #"x" #f))
  (for ([i 32000]) (recv-buffer-insert! b i #"y" #f) (recv-buffer-readable b))
  (define dt2 (- (current-inexact-milliseconds) t0))
  (check-true (< dt2 4000) (format "downwards and in order: ~a ms" dt2)))

;; ---- Q-3

(define tok (make-bytes 16 9))

(test-case "Q-3: a NEW_CONNECTION_ID below Retire Prior To sent again and again queues one RETIRE_CONNECTION_ID"
  (define-values (srv keys now) (established))
  (define cid (conn-local-cid srv))
  (conn-receive! srv (forged-1rtt keys cid (list (new-connection-id 5 5 (make-bytes 8 5) tok))) now #:from 'client)
  (define before (length (conn-app-pending srv)))
  (for ([i 40])
    (conn-receive! srv (forged-1rtt keys cid (for/list ([j 50]) (new-connection-id 1 0 #"\1" tok)) #:pn (+ 100001 i))
                   now #:from 'client))
  (check-equal? (conn-state srv) 'established)
  (check-true (<= (length (conn-app-pending srv)) (add1 before))
              (format "~a frames queued after 2000 repeats (~a before)" (length (conn-app-pending srv)) before)))

(test-case "Q-3: too many RETIRE_CONNECTION_ID frames waiting is CONNECTION_ID_LIMIT_ERROR (RFC 9000 5.1.2)"
  (define-values (srv keys now) (established))
  (define cid (conn-local-cid srv))
  ;; each frame retires the connection ID before it; the server's RETIRE_CONNECTION_ID frames are never acknowledged
  (for ([k (in-range 5 60)] #:when (eq? (conn-state srv) 'established))
    (conn-receive! srv (forged-1rtt keys cid (list (new-connection-id k k (make-bytes 8 k) (make-bytes 16 k))) #:pn (+ 100000 k))
                   now #:from 'client)
    (drain! srv now 'client))
  (check-equal? (conn-state srv) 'closing)
  (check-equal? (cadr (conn-error srv)) CONNECTION_ID_LIMIT_ERROR)
  (check-true (<= (length (conn-app-pending srv)) 32)))

(test-case "Q-3: RETIRE_CONNECTION_ID for connection IDs the server has not sent yet does not grow its queue"
  (define-values (srv keys now) (established))
  (define cid (conn-local-cid srv))
  (for ([i 100])
    (conn-receive! srv (forged-1rtt keys cid (for/list ([j 5]) (retire-connection-id (+ 1 j (* 5 i)))) #:pn (+ 100000 i))
                   now #:from 'client))
  (check-true (<= (length (conn-app-pending srv)) 16) (format "~a frames queued" (length (conn-app-pending srv))))
  ;; RFC 9000 19.16: a sequence number greater than any sent is a PROTOCOL_VIOLATION
  (check-equal? (conn-state srv) 'closing)
  (check-equal? (cadr (conn-error srv)) PROTOCOL_VIOLATION))

(test-case "Q-3: connection IDs retired one by one as they are sent are replaced, the queue stays short"
  (define-values (srv keys now) (established))
  (define cid (conn-local-cid srv))
  (for ([k (in-range 1 13)])
    (conn-receive! srv (forged-1rtt keys cid (list (retire-connection-id k)) #:pn (+ 100000 k)) now #:from 'client)
    (drain! srv now 'client))
  (check-equal? (conn-state srv) 'established)
  (check-equal? (length (events-of (conn-take-events! srv) 'cid-retired)) 12)
  (check-true (<= (length (conn-app-pending srv)) 4)))

;; ---- Q-5

(test-case "Q-5: a packet replayed after its number left the received ranges is dropped as a duplicate"
  (define-values (srv keys now) (established))
  (define cid (conn-local-cid srv))
  (define old (forged-1rtt keys cid (list (challenge 0))))
  (conn-receive! srv old now #:from 'client)
  (define-values (n1 k1) (drain! srv now 'client))
  (check-true (>= n1 1200) "the challenge is answered")
  (conn-receive! srv old now #:from 'client)
  (define-values (n2 k2) (drain! srv now 'client))
  (check-equal? k2 0 "replayed at once: a duplicate")
  ;; 600 packets with a gap before each
  (for ([i 600])
    (conn-receive! srv (forged-1rtt keys cid (list (ping)) #:pn (+ 100002 (* 2 i))) now #:from 'client)
    (drain! srv now 'client))
  (check-equal? (conn-state srv) 'established)
  (conn-receive! srv old now #:from 'client)
  (define-values (n3 k3) (drain! srv now 'client))
  (check-equal? k3 0 "replayed after 600 gaps: still a duplicate")
  ;; ACK frames carry the newest max-ack-ranges ranges, whatever the duplicate filter keeps
  (check-true (<= (length (ack-ranges (make-ack-frame srv (conn-app srv) (exact->inexact now)))) 32))
  ;; a packet number in a recent gap is not a duplicate
  (conn-receive! srv (forged-1rtt keys cid (list (challenge 1)) #:pn (+ 100002 (* 2 599) -1)) now #:from 'client)
  (define-values (n4 k4) (drain! srv now 'client))
  (check-true (>= n4 1200) "a new packet in a recent gap is processed")
  ;; a number never received, below everything remembered: dropped (RFC 9000 12.3: not certain it is new)
  (conn-receive! srv (forged-1rtt keys cid (list (challenge 2)) #:pn 100001) now #:from 'client)
  (define-values (n5 k5) (drain! srv now 'client))
  (check-equal? k5 0))

;; ---- Q-4

(define-syntax-rule (with-timeout secs body ...)
  (let ([ch (make-channel)])
    (define t (thread (lambda () (channel-put ch (with-handlers ([(lambda (e) #t) (lambda (e) (list 'exn e))]) (list 'ok (let () body ...)))))))
    (define r (sync/timeout secs ch))
    (cond
      [(not r) (kill-thread t) (error 'with-timeout "no result in ~a s" secs)]
      [(eq? (car r) 'exn) (raise (cadr r))]
      [else (cadr r)])))

(cond
  [(not ffi-udp-available?) (printf "limits-test: endpoint tests skipped (no UDP functions in this Racket)\n")]
  [else
   (define udp (make-ffi-quic-udp))
   (define lo4 (bytes 127 0 0 1))
   (define ep-ns (module->namespace '(lib "net/quic/endpoint/component/endpoint.rkt")))
   (define endpoint-conns (eval 'endpoint-conns ep-ns))
   (define (conn-count ep) (quic-endpoint-call ep (lambda () (length (endpoint-conns ep)))))
   (define (rnd n) (apply bytes (for/list ([i n]) (random 256))))
   ;; 1200 bytes with the long header of an Initial packet and random bytes for the rest
   (define (fake-initial)
     (define hdr (bytes-append (bytes #xc3 0 0 0 1 8) (rnd 8) (bytes 8) (rnd 8) (bytes 0)))
     (define rest (- 1200 (bytes-length hdr) 2))
     (bytes-append hdr (bytes (bitwise-ior #x40 (quotient rest 256)) (remainder rest 256)) (rnd rest)))
   (define (flood! port n)
     (define s (udp-open-socket "127.0.0.1" port))
     (for ([i n])
       (udp-send-to s "127.0.0.1" port (fake-initial))
       (when (zero? (modulo i 20)) (sleep 0.005)))
     (sleep 0.3)
     (udp-close s))
   (define (handshake-ok? port)
     (define cl (make-quic-endpoint #:udp udp #:crypto crypto #:tls (client-tls) #:family 4 #:ip lo4))
     (define qc (with-timeout 10 (quic-connect cl "127.0.0.1" port #:server-name "localhost")))
     (begin0 (eq? 'established (conn-state (quic-connection-engine qc)))
             (quic-connection-close qc)
             (quic-endpoint-close cl)))

   (test-case "Q-4: connections whose handshake is not complete are bounded; beyond the bound a client must answer a Retry"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:family 4 #:ip lo4 #:port 0
                                     #:max-handshakes 8 #:handshake-timeout 60))
     (void (thread (lambda () (let loop () (quic-accept srv) (loop)))))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (flood! port 200)
     (check-equal? (conn-count srv) 8 "200 datagrams that look like Initial packets")
     (check-true (handshake-ok? port) "a client that answers the Retry gets through")
     (quic-endpoint-close srv))

   (test-case "Q-4: below the bound nothing changes: no Retry, a connection for each first Initial"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:family 4 #:ip lo4 #:port 0))
     (void (thread (lambda () (let loop () (quic-accept srv) (loop)))))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (flood! port 20)
     (check-equal? (conn-count srv) 20)
     (check-true (handshake-ok? port))
     (quic-endpoint-close srv))

   (test-case "Q-4: a handshake that does not complete is given up after the handshake timeout"
     (define srv (make-quic-endpoint #:udp udp #:crypto crypto #:tls server-tls #:server? #t #:family 4 #:ip lo4 #:port 0
                                     #:handshake-timeout 1))
     (void (thread (lambda () (let loop () (quic-accept srv) (loop)))))
     (define port (udp-address-port (quic-endpoint-local-address srv)))
     (flood! port 20)
     (check-equal? (conn-count srv) 20)
     (sleep 2)
     (check-equal? (conn-count srv) 0 "gone long before the idle timeout (30 s)")
     (check-true (handshake-ok? port))
     (quic-endpoint-close srv))])
