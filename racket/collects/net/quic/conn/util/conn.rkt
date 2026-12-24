#lang racket/base
;; A QUIC connection as an engine without I/O (RFC 9000, 9001, 9002). The caller (an endpoint, or a
;; test) moves datagrams and time:
;;   (conn-receive! c datagram now)         a UDP datagram from the peer
;;   (conn-next-datagram! c now)            -> (values bytes address ecn) or (values #f #f #f)
;;   (conn-next-timeout c now)              -> when conn-handle-timeout! is due, or #f
;;   (conn-handle-timeout! c now)
;; Streams are used through conn-open-stream!, conn-write!, conn-read! and the rest; what happened
;; comes out of conn-take-events!. Time is milliseconds (any real; kept as a flonum inside, so RTT
;; averages do not grow into exact rationals with huge denominators); randomness, cryptography and
;; TLS come in through the quic-crypto and quic-tls interfaces. One conn per connection, changed in place.
;;
;; Events: (list 'handshake-complete), (list 'early-data 'accepted|'rejected), (list 'closed code reason who) with who 'local, 'peer,
;; 'idle or 'stateless-reset, (list 'new-token token), (list 'retry), (list 'cid-added cid) and
;; (list 'cid-retired cid) (the connection IDs to route to this connection), (list 'path-changed
;; address), (list 'path-validated address), (list 'path-validation-failed address), and the stream
;; events of stream/util/streams.rkt.
;;
;; Addresses are the endpoint's values for network paths, compared with equal?: conn-receive! is
;; told where a datagram came from (#:from), conn-next-datagram! says where one goes.

(require racket/list
         "config.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/varint.rkt"
         "../../wire/util/packet.rkt"
         "../../wire/util/frame.rkt"
         "../../wire/util/transport-params.rkt"
         "../../crypto/util/interface.rkt"
         "../../crypto/util/protection.rkt"
         "../../tls/util/interface.rkt"
         (rename-in "../../recovery/util/recovery.rkt" [discard-space! recovery-discard-space!])
         "../../stream/util/ranges.rkt"
         "../../stream/util/recv-buffer.rkt"
         "../../stream/util/send-buffer.rkt"
         "../../stream/util/streams.rkt")

(provide make-client-conn
         make-server-conn
         initial-packet-info
         conn?
         conn-role
         conn-state
         conn-handshake-complete?
         conn-handshake-confirmed?
         conn-local-cid
         conn-peer-address
         conn-error
         conn-receive!
         conn-stateless-reset!
         conn-next-datagram!
         conn-next-timeout
         conn-handle-timeout!
         conn-close!
         conn-release!
         conn-take-events!
         conn-open-stream!
         conn-write!
         conn-finish!
         conn-read!
         conn-reset-stream!
         conn-stop-sending!
         conn-send-buffered
         conn-tls-info
         conn-recovery
         conn-streams
         conn-routing-cids
         conn-update-keys!
         conn-retire-all-cids!
         conn-migrate!
         conn-preferred-address
         conn-address-validated?
         conn-key-phase
         conn-early-state)

;; ---- state

;; One packet number space. received: ranges of packet numbers received (half-open), the newest
;; DUP-RANGES-FACTOR x max-ack-ranges of them; dup-floor: packet numbers below it are taken for
;; duplicates (ranges below it were dropped from `received`, RFC 9000 §12.3);
;; ack-pending?: a packet arrived since the last ACK sent; probes: ack-eliciting packets a PTO asks for
(struct pspace (name
                read-keys write-keys
                crypto-in crypto-out
                received largest-recv largest-recv-time
                unacked-eliciting ack-deadline ack-now? ack-pending?
                ecn next-pn largest-acked probes discarded? dup-floor)
  #:mutable)

(define (make-pspace name config)
  (pspace name #f #f (make-recv-buffer #:reassembly-factor (quic-config-reassembly-factor config)) (make-send-buffer)
          empty-ranges #f #f 0 #f #f #f (vector 0 0 0) 0 #f 0 #f 0))

(struct conn (role config crypto tls
              state                     ; 'handshake 'established 'closing 'draining 'closed
              complete? confirmed?
              local-cid peer-cid original-dcid first-peer-scid retry-scid token reset-key
              initial handshake app
              zero-rtt-write zero-rtt-read
              zero-rtt-deadline         ; server: when the 0-RTT read keys go, or #f
              recovery streams
              peer-params
              idle-deadline eliciting-since-recv?
              bytes-received bytes-sent address-validated?
              close-frame close-deadline close-pending? error
              close-received            ; datagrams received while closing
              last-tls-info             ; the TLS session's tls-info, kept when the session is released
              events
              app-pending               ; frames for the next 1-RTT packets, newest first
              peer-address
              initial-dcid              ; DCID of the client's Initial packets (their keys)
              local-cids next-local-seq ; (vector seq cid reset-token) issued to the peer, active
              peer-cids peer-cid-seq retire-prior-to   ; (vector seq cid reset-token-or-#f) from the peer
              key-phase read-phase      ; 1-RTT key phase bits we send and accept (RFC 9001 §6)
              next-read-keys prev-read-keys prev-read-deadline
              phase-first-sent-pn update-allowed? phase-first-recv-pn
              protected-count auth-failures
              new-token                 ; server: NEW_TOKEN to send once the handshake completes
              local-retire-prior-to     ; issued connection IDs below this sequence number are going
              rx-address rx-size        ; the datagram being processed: where from, how big
              prev-path                 ; the path before a migration, to go back to, or #f
              path-challenges           ; (vector address data deadline resend-at): validations under way
              path-out                  ; (vector address frame): frames for a given path, at most PATH-LIMIT
              early-state               ; 0-RTT: #f, 'offered (client), 'accepted, 'rejected
              remembered-params         ; client: the server's transport parameters kept with the ticket
              stash new-read-keys?      ; packets that arrived before their keys; keys came since
              pmtu-low pmtu-high        ; PLPMTUD: largest size confirmed, largest left to try
              pmtu-probe pmtu-tries     ; (vector pn size deadline) of the probe out, lost tries of pmtu-size
              pmtu-size                 ; the size being tried again after a lost probe, or #f
              rx-credited?              ; the datagram being processed is counted in path-credit
              path-credit               ; server: (vector address received sent) for addresses other than
                                        ; the current path's, at most PATH-LIMIT (RFC 9000 §8.1)
              retire-pending            ; sequence numbers with a RETIRE_CONNECTION_ID queued or not yet acknowledged
              max-sent-local-seq)       ; the highest sequence number of our connection IDs sent to the peer
  #:mutable)

(define (rand c n) ((quic-crypto-random-bytes (conn-crypto c)) n))
(define (fl t) (real->double-flonum t))
(define (client? c) (eq? (conn-role c) 'client))
(define (push-event! c ev) (set-conn-events! c (cons ev (conn-events c))))

(define (conn-take-events! c)
  (define mine (reverse (conn-events c)))
  (set-conn-events! c '())
  (append mine (streams-take-events! (conn-streams c))))

(define (space c name)
  (case name [(initial) (conn-initial c)] [(handshake) (conn-handshake c)] [else (conn-app c)]))

(define (level-space c level) (space c (case level [(initial) 'initial] [(handshake) 'handshake] [else 'app])))

;; ---- creation

(define (new-conn role config crypto local-cid peer-cid odcid first-peer-scid addr reset-key initial-dcid)
  (define tp (quic-config-params config))
  (conn role config crypto #f
        'handshake #f #f
        local-cid peer-cid odcid first-peer-scid #f #"" reset-key
        (make-pspace 'initial config) (make-pspace 'handshake config) (make-pspace 'app config)
        #f #f #f
        (make-recovery #:server? (eq? role 'server) #:ecn? (quic-config-ecn? config))
        (make-streams #:server? (eq? role 'server) #:local-params tp
                      #:reassembly-factor (quic-config-reassembly-factor config))
        #f
        #f #f
        0 0 (eq? role 'client)
        #f #f #f #f
        0 #f
        '() '() addr
        initial-dcid
        (list (vector 0 local-cid (and (eq? role 'server) reset-key (stateless-reset-token crypto reset-key local-cid)))) 1
        (list (vector 0 peer-cid #f)) 0 0
        0 0 #f #f #f
        0 #f 0
        0 0
        #f 0
        #f 0 #f '() '()
        #f #f
        '() #f
        1200 #f #f 0
        #f
        #f '() '() 0))

(define (install-initial-keys! c dcid)
  (define-values (ck sk) (initial-keys (conn-crypto c) dcid))
  (define sp (conn-initial c))
  (set-pspace-write-keys! sp (if (client? c) ck sk))
  (set-pspace-read-keys! sp (if (client? c) sk ck)))

(define (local-transport-params c)
  (define p (quic-config-params (conn-config c)))
  (struct-copy transport-params p
               [original-dcid (and (not (client? c)) (conn-original-dcid c))]
               [initial-scid (conn-local-cid c)]
               [retry-scid (and (not (client? c)) (conn-retry-scid c))]
               [stateless-reset-token (and (not (client? c)) (conn-reset-key c)
                                           (stateless-reset-token (conn-crypto c) (conn-reset-key c) (conn-local-cid c)))]
               [preferred-address (and (not (client? c)) (preferred-address-params c))]))

;; RFC 9000 §9.6: the server's preferred address carries the connection ID of sequence number 1
(define (preferred-address-params c)
  (define pa (transport-params-preferred-address (quic-config-params (conn-config c))))
  (define e (and pa (findf (lambda (e) (= 1 (vector-ref e 0))) (conn-local-cids c))))
  (and e (struct-copy preferred-address pa [cid (vector-ref e 1)] [reset-token (vector-ref e 2)])))

(define (start-tls! c tls server-name now)
  (define early? (quic-config-early-data? (conn-config c)))
  (set-conn-tls! c ((quic-tls-new-session tls)
                    #:server-name server-name
                    #:transport-params (encode-transport-params (local-transport-params c))
                    #:early-data? early?
                    #:early-data-context (and early? (not (client? c)) (early-data-context c))))
  (when (client? c) ((tls-session-start (conn-tls c))))
  (process-tls-events! c now))

;; RFC 9001 §4.6.1, RFC 9000 §7.4.1: 0-RTT depends on the server's transport parameters; a ticket
;; issued under other ones is not accepted. The connection's own fields are left out.
(define (early-data-context c)
  (encode-transport-params
   (struct-copy transport-params (quic-config-params (conn-config c))
                [original-dcid #f] [initial-scid #f] [retry-scid #f] [stateless-reset-token #f] [preferred-address #f])))

;; A client connection to `address` (opaque to the engine; handed back with each datagram).
(define (make-client-conn #:config [config default-quic-config] #:crypto crypto #:tls tls
                          #:server-name server-name #:address address #:now now0
                          #:token [token #""])
  (define now (fl now0))
  (define r (quic-crypto-random-bytes crypto))
  (define dcid (r 8))   ; RFC 9000 §7.2: at least 8 bytes
  (define c (new-conn 'client config crypto (r (quic-config-cid-length config)) dcid dcid #f address #f dcid))
  (set-conn-token! c token)
  (install-initial-keys! c dcid)
  (start-tls! c tls server-name now)
  (reset-idle! c now)
  c)

;; A server connection for a client's first Initial packet, whose fields the endpoint read with
;; initial-packet-info; then the endpoint passes the datagram to conn-receive!. reset-key: the
;; endpoint's static key for stateless reset tokens. After a Retry (conn/util/stateless.rkt):
;; original-dcid from the token, retry-scid the DCID of this Initial. validated?: the client's token
;; proved its address. new-token: a token to send in NEW_TOKEN once the handshake completes.
(define (make-server-conn #:config [config default-quic-config] #:crypto crypto #:tls tls
                          #:original-dcid odcid #:client-scid client-scid #:address address #:now now0
                          #:reset-key [reset-key #f] #:retry-scid [rscid #f] #:validated? [validated? #f]
                          #:new-token [new-token #f])
  (define now (fl now0))
  (define c (new-conn 'server config crypto ((quic-crypto-random-bytes crypto) (quic-config-cid-length config))
                      client-scid odcid client-scid address reset-key (or rscid odcid)))
  (set-conn-retry-scid! c rscid)
  (set-conn-address-validated?! c (or validated? (and rscid #t)))
  (set-conn-new-token! c new-token)
  (when (transport-params-preferred-address (quic-config-params config))
    (define cid ((quic-crypto-random-bytes crypto) (quic-config-cid-length config)))
    (set-conn-local-cids! c (append (conn-local-cids c) (list (vector 1 cid (reset-token-for c cid)))))
    (set-conn-next-local-seq! c 2)
    (set-conn-max-sent-local-seq! c 1))   ; it goes in the transport parameters
  (install-initial-keys! c (or rscid odcid))
  (start-tls! c tls #f now)
  (reset-idle! c now)
  c)

;; For an endpoint deciding what to do with a datagram for no known connection: when its first
;; packet is a version 1 Initial, (values dcid scid token), else (values #f #f #f).
(define (initial-packet-info bs)
  (with-handlers ([exn:fail:quic? (lambda (e) (values #f #f #f))])
    (define-values (h next) (parse-packet bs 0 (bytes-length bs) #:short-dcid-length 0))
    (if (and (long-header? h) (eq? (long-header-type h) 'initial))
        (values (long-header-dcid h) (long-header-scid h) (long-header-token h))
        (values #f #f #f))))

;; ---- TLS

;; Frees the TLS session (its C memory holds handshake buffers and secrets; otherwise that waits for a
;; garbage collection). Done here when the connection starts to close; a caller that gives a
;; connection up without closing it calls this. Idempotent; conn-tls-info still answers.
(define (conn-release! c)
  (define tls (conn-tls c))
  (when tls
    (set-conn-tls! c #f)
    (set-conn-last-tls-info!
     c (with-handlers ([exn:fail:contract? (lambda (e) #f)])   ; freed already: its custodian was shut down
         ((tls-session-info tls))))
    ((tls-session-close tls))))

(define (set-end-state! c state)
  (set-conn-state! c state)
  (conn-release! c))

(define (process-tls-events! c now)
  (let loop ()
    (define ev ((tls-session-next-event (conn-tls c))))
    (when ev
      (define level (tls-event-level ev))
      (case (tls-event-kind ev)
        [(write-data) (send-buffer-write! (pspace-crypto-out (level-space c level)) (tls-event-data ev))]
        [(read-secret write-secret) (install-secret! c ev now)]
        [(peer-transport-params)
         (apply-peer-params! c (tls-event-data ev) now)
         ;; kept with the tickets of this connection, for 0-RTT on a later one
         (when (and (client? c) (quic-config-early-data? (conn-config c)) (<= (bytes-length (tls-event-data ev)) 1024))
           ((tls-session-set-session-data (conn-tls c)) (tls-event-data ev)))]
        [(handshake-done) (handshake-complete! c now)]
        [(early-data) (early-data-offered! c (tls-event-data ev))]
        [(early-data-accepted) (early-data-accepted! c)]
        [(early-data-rejected) (early-data-rejected! c now)]
        [else (void)])
      (loop))))

(define (install-secret! c ev now)
  (define read? (eq? (tls-event-kind ev) 'read-secret))
  (define keys (packet-keys-from-secret (conn-crypto c) (suite-by-id (tls-event-suite ev)) (tls-event-data ev)))
  (case (tls-event-level ev)
    [(0rtt) (if read? (set-conn-zero-rtt-read! c keys) (set-conn-zero-rtt-write! c keys))
            (when read? (set-conn-new-read-keys?! c #t))]
    [else
     (define sp (level-space c (tls-event-level ev)))
     (if read? (set-pspace-read-keys! sp keys) (set-pspace-write-keys! sp keys))
     (when read? (set-conn-new-read-keys?! c #t))
     (when (and (not read?) (eq? (tls-event-level ev) 'handshake))
       (handshake-keys-available! (conn-recovery c) now))]))

(define (tp-error fmt . args) (apply raise-quic-error TRANSPORT_PARAMETER_ERROR #f fmt args))

;; RFC 9000 §7.3 (connection IDs), §7.4, §18.2
(define (apply-peer-params! c bs now)
  (define tp (decode-transport-params bs #:from (if (client? c) 'server 'client)))
  (unless (equal? (transport-params-initial-scid tp) (conn-first-peer-scid c))
    (tp-error "initial_source_connection_id does not match the Source Connection ID of the peer's Initial"))
  (when (client? c)
    (unless (equal? (transport-params-original-dcid tp) (conn-original-dcid c))
      (tp-error "original_destination_connection_id does not match"))
    (unless (equal? (transport-params-retry-scid tp) (conn-retry-scid c))
      (tp-error "retry_source_connection_id does not match")))
  (set-conn-peer-params! c tp)
  (when (client? c)
    (for ([e (in-list (conn-peer-cids c))] #:when (= 0 (vector-ref e 0)))
      (vector-set! e 2 (transport-params-stateless-reset-token tp)))
    (define pa (transport-params-preferred-address tp))
    (when pa
      (set-conn-peer-cids! c (append (conn-peer-cids c) (list (vector 1 (preferred-address-cid pa) (preferred-address-reset-token pa)))))))
  (streams-set-peer-params! (conn-streams c) tp)
  (set-peer-max-ack-delay! (conn-recovery c) (transport-params-max-ack-delay tp))
  (reset-idle! c now))

(define (handshake-complete! c now)
  (set-conn-complete?! c #t)
  (when (eq? (conn-state c) 'handshake) (set-conn-state! c 'established))
  (push-event! c (list 'handshake-complete))
  (when (client? c) (set-conn-zero-rtt-write! c #f))
  (issue-cids! c)
  (when (conn-new-token c) (queue-app-frame! c (new-token (conn-new-token c))))
  (unless (client? c)
    ;; RFC 9001 §4.1.2: the server's handshake is confirmed when it completes
    (confirm! c now)
    (queue-app-frame! c (handshake-done))))

(define (confirm! c now)
  (unless (conn-confirmed? c)
    (set-conn-confirmed?! c #t)
    (handshake-confirmed! (conn-recovery c) now)
    (discard-space! c 'handshake now)))

;; RFC 9001 §4.9
(define (discard-space! c name now)
  (define sp (space c name))
  (unless (pspace-discarded? sp)
    (set-pspace-discarded?! sp #t)
    (set-pspace-read-keys! sp #f)
    (set-pspace-write-keys! sp #f)
    (recovery-discard-space! (conn-recovery c) name now)))

;; The queue holds HANDSHAKE_DONE and NEW_TOKEN (one each), RETIRE_CONNECTION_ID (bounded by
;; queue-retire!) and NEW_CONNECTION_ID (one for each connection ID in use, see on-retire-cid!).
(define (queue-app-frame! c f) (set-conn-app-pending! c (cons f (conn-app-pending c))))

;; ---- idle timeout (RFC 9000 §10.1)

(define (idle-timeout c)
  (define local (transport-params-max-idle-timeout (quic-config-params (conn-config c))))
  (define peer (and (conn-peer-params c) (transport-params-max-idle-timeout (conn-peer-params c))))
  (define t (cond [(and peer (positive? peer) (positive? local)) (min local peer)]
                  [(and peer (positive? peer)) peer]
                  [(positive? local) local]
                  [else #f]))
  (and t (max t (* 3 (pto-duration (conn-recovery c))))))

(define (reset-idle! c now)
  (define t (idle-timeout c))
  (set-conn-idle-deadline! c (and t (+ now t))))

;; ---- receiving

(define (conn-receive! c bs now0 #:ecn [ecn #f] #:from [from #f])
  (define now (fl now0))
  (define addr (or from (conn-peer-address c)))
  (cond
    [(memq (conn-state c) '(closed draining)) (void)]
    [(eq? (conn-state c) 'closing)
     ;; RFC 9000 §10.2.1: CONNECTION_CLOSE goes again for the 1st, 2nd, 4th, 8th ... datagram, and
     ;; only for those from the address it goes to
     (when (equal? addr (conn-peer-address c))
       (set-conn-bytes-received! c (+ (conn-bytes-received c) (bytes-length bs)))
       (define n (add1 (conn-close-received c)))
       (set-conn-close-received! c n)
       (when (zero? (bitwise-and n (sub1 n))) (set-conn-close-pending?! c #t)))]
    ;; RFC 9000 §9: a client takes packets only from the server's address on its current path (or a
    ;; path it is validating)
    [(and (client? c) (not (equal? addr (conn-peer-address c)))
          (not (for/or ([e (in-list (conn-path-challenges c))]) (equal? addr (vector-ref e 0)))))
     (void)]
    [else
     (set-conn-rx-address! c addr)
     (set-conn-rx-size! c (bytes-length bs))
     (set-conn-rx-credited?! c #f)
     (when (equal? addr (conn-peer-address c))
       (set-conn-bytes-received! c (+ (conn-bytes-received c) (bytes-length bs))))
     (define processed?
       (with-handlers ([exn:fail:quic? (lambda (e) (local-error! c e now) #t)])
         (let loop ([start 0] [dcid #f])
           (cond
             [(and (< start (bytes-length bs)) (memq (conn-state c) '(handshake established)))
              (define-values (h next)
                (with-handlers ([exn:fail:quic? (lambda (e) (values #f (bytes-length bs)))])   ; malformed: drop the rest
                  (parse-packet bs start (bytes-length bs) #:short-dcid-length (bytes-length (conn-local-cid c)))))
              (if h
                  (let ([d (receive-packet! c bs start next h dcid now ecn)])
                    (loop next (or dcid d)))
                  dcid)]
             [else dcid]))))
     (with-handlers ([exn:fail:quic? (lambda (e) (local-error! c e now))])
       (retry-stash! c now))
     (when (and (not processed?) (stateless-reset? c bs)) (drain-after-reset! c now))
     (set-amplification-limited! (conn-recovery c) (amplification-limited? c) now)]))

;; RFC 9000 §10.3.1: the peer lost the connection; drain without sending
(define (drain-after-reset! c now)
  (set-end-state! c 'draining)
  (set-conn-close-deadline! c (closing-period c now))
  (set-conn-error! c (list 'stateless-reset))
  (push-event! c (list 'closed #f "stateless reset" 'stateless-reset)))

;; For a datagram that has none of this connection's IDs (the endpoint could not tell whose it is):
;; only whether it is a stateless reset from the peer; #t when it is, and the connection drains.
;; Nothing else changes. Such a datagram is not attributed to the connection, so it is not counted
;; as received from the peer's address (RFC 9000 §8.1 counts datagrams "uniquely attributed to a
;; single connection"), and it does not make a closing connection send its CONNECTION_CLOSE again.
(define (conn-stateless-reset! c bs now0)
  (cond
    [(and (memq (conn-state c) '(handshake established)) (stateless-reset? c bs))
     (drain-after-reset! c (fl now0))
     #t]
    [else #f]))

;; Returns the packet's DCID when it was processed (later packets of the datagram must carry the
;; same, RFC 9000 §12.2), else #f.
(define (receive-packet! c bs start end h first-dcid now ecn)
  (cond
    [(version-negotiation? h) (on-version-negotiation! c h now) #f]
    [(retry? h) (on-retry! c bs h now) #f]
    [(unsupported-version? h) #f]
    [else
     (define long? (long-header? h))
     (define dcid (if long? (long-header-dcid h) (short-header-dcid h)))
     (define type (if long? (long-header-type h) '1rtt))
     (define sp (case type [(initial) (conn-initial c)] [(handshake) (conn-handshake c)] [else (conn-app c)]))
     (when (eq? type '0rtt) (expire-0rtt-keys! c now))
     (define keys (case type [(0rtt) (conn-zero-rtt-read c)] [else (pspace-read-keys sp)]))
     (define pn-offset (if long? (long-header-pn-offset h) (short-header-pn-offset h)))
     (cond
       [(and first-dcid (not (equal? dcid first-dcid))) #f]
       [(not (dcid-ours? c dcid type)) #f]
       [(not keys)
        ;; RFC 9001 §4.1.4: keys a later packet of the handshake brings; kept a little while
        ;; (0-RTT keys come before the handshake completes or not at all)
        (unless (or (eq? type 'initial) (pspace-discarded? sp) (and (eq? type '0rtt) (conn-complete? c)))
          (set-conn-stash! c (take-at-most (append (conn-stash c) (list (vector (subbytes bs start end) ecn (conn-rx-address c))))
                                           STASH-LIMIT)))
        #f]
       [(and (eq? type 'initial) (not (client? c)) (< (bytes-length bs) 1200)) #f]   ; §14.1
       [(and (eq? type 'initial) (client? c) (conn-first-peer-scid c)
             (not (equal? (long-header-scid h) (conn-first-peer-scid c)))) #f]          ; §7.2
       [else
        (define crypto (conn-crypto c))
        (define-values (first pn-len truncated) (unprotect-header crypto keys bs start pn-offset end))
        (cond
          [(not first) #f]
          [else
           (define pn (decode-packet-number (or (pspace-largest-recv sp) -1) truncated (* 8 pn-len)))
           (define-values (open-keys new-phase?)
             (if (eq? type '1rtt) (keys-for-phase c first pn now) (values keys #f)))
           (define payload (open-payload crypto open-keys bs start pn-offset end first pn-len pn))
           (cond
             [(not payload)
              (when (eq? type '1rtt) (count-auth-failure! c open-keys))
              #f]
             [else
              (when new-phase? (rotate-read-keys! c pn now))
              (when (and long? (client? c) (eq? type 'initial) (not (conn-first-peer-scid c)))
                ;; §7.2: the client continues with the server's connection ID
                (set-conn-first-peer-scid! c (long-header-scid h))
                (set-peer-cid0! c (long-header-scid h)))
              (process-packet! c sp type first pn payload now ecn dcid)
              dcid])])])]))

(define STASH-LIMIT 8)
(define (take-at-most l n) (if (> (length l) n) (list-tail l (- (length l) n)) l))

;; packets kept for keys that have arrived since are processed now
(define (retry-stash! c now)
  (when (and (conn-new-read-keys? c) (pair? (conn-stash c)))
    (define stash (conn-stash c))
    (set-conn-stash! c '())
    (set-conn-new-read-keys?! c #f)
    (set-conn-rx-credited?! c #t)   ; rx-size is not the size of a stashed packet's datagram
    (for ([e (in-list stash)] #:when (memq (conn-state c) '(handshake established)))
      (define bs (vector-ref e 0))
      (set-conn-rx-address! c (vector-ref e 2))
      (define-values (h next)
        (with-handlers ([exn:fail:quic? (lambda (x) (values #f #f))])
          (parse-packet bs 0 (bytes-length bs) #:short-dcid-length (bytes-length (conn-local-cid c)))))
      (when h (receive-packet! c bs 0 (bytes-length bs) h #f now (vector-ref e 1))))
    (retry-stash! c now))
  (set-conn-new-read-keys?! c #f))

;; ---- 1-RTT key phases (RFC 9001 §6)

;; the keys for a 1-RTT packet by its Key Phase bit; new-phase?: they are the next generation
(define (keys-for-phase c first pn now)
  (define app (conn-app c))
  (when (and (conn-prev-read-keys c) (> now (conn-prev-read-deadline c))) (set-conn-prev-read-keys! c #f))
  (define phase (if (bitwise-bit-set? first 2) 1 0))
  (cond
    [(= phase (conn-read-phase c)) (values (pspace-read-keys app) #f)]
    [(and (conn-prev-read-keys c) (< pn (conn-phase-first-recv-pn c))) (values (conn-prev-read-keys c) #f)]
    [else
     (unless (conn-next-read-keys c)
       (set-conn-next-read-keys! c (next-generation-keys (conn-crypto c) (pspace-read-keys app))))
     (values (conn-next-read-keys c) #t)]))

;; a packet opened with the next keys: they become current; the old ones stay for 3 PTO for late
;; packets (§6.5); an update the peer started is answered with ours (§6.2)
(define (rotate-read-keys! c pn now)
  (define app (conn-app c))
  (set-conn-prev-read-keys! c (pspace-read-keys app))
  (set-conn-prev-read-deadline! c (+ now (* 3 (pto-duration (conn-recovery c)))))
  (set-pspace-read-keys! app (conn-next-read-keys c))
  (set-conn-next-read-keys! c #f)
  (set-conn-read-phase! c (- 1 (conn-read-phase c)))
  (set-conn-phase-first-recv-pn! c pn)
  (unless (= (conn-key-phase c) (conn-read-phase c)) (update-write-keys! c)))

(define (update-write-keys! c)
  (define app (conn-app c))
  (set-pspace-write-keys! app (next-generation-keys (conn-crypto c) (pspace-write-keys app)))
  (set-conn-key-phase! c (- 1 (conn-key-phase c)))
  (set-conn-phase-first-sent-pn! c (pspace-next-pn app))
  (set-conn-update-allowed?! c #f)
  (set-conn-protected-count! c 0))

;; Starts a key update. Allowed once the handshake is confirmed and a packet sent with the current
;; keys has been acknowledged (§6.1).
(define (conn-update-keys! c)
  (unless (and (conn-confirmed? c) (conn-update-allowed? c) (pspace-write-keys (conn-app c)))
    (raise-arguments-error 'conn-update-keys! "not allowed now: handshake not confirmed, or the last update not acknowledged"))
  (update-write-keys! c))

;; §6.6: packets that fail authentication, counted against the integrity limit
(define (count-auth-failure! c keys)
  (set-conn-auth-failures! c (add1 (conn-auth-failures c)))
  (when (and keys (>= (conn-auth-failures c) (cipher-suite-integrity-limit (packet-keys-suite keys))))
    (raise-quic-error AEAD_LIMIT_REACHED #f "~a packets failed authentication" (conn-auth-failures c))))

;; ---- 0-RTT (RFC 9001 §4.6, RFC 9000 §7.4.1)

;; client: the ticket's session data are the server's earlier transport parameters; streams may be
;; opened and written under their limits until the handshake says otherwise
(define (early-data-offered! c data)
  (define tp (with-handlers ([exn:fail:quic? (lambda (e) #f)]) (decode-transport-params data #:from 'server)))
  (when tp
    (set-conn-remembered-params! c tp)
    (set-conn-early-state! c 'offered)
    (streams-set-peer-params! (conn-streams c) tp)))

(define (early-data-accepted! c)
  (set-conn-early-state! c 'accepted)
  (push-event! c (list 'early-data 'accepted))
  ;; §7.4.1: a server that accepts 0-RTT must not reduce the limits the client used
  (define old (conn-remembered-params c))
  (define new (conn-peer-params c))
  (when (and (client? c) old new)
    (for ([get (list transport-params-initial-max-data transport-params-initial-max-stream-data-bidi-local
                     transport-params-initial-max-stream-data-bidi-remote transport-params-initial-max-stream-data-uni
                     transport-params-initial-max-streams-bidi transport-params-initial-max-streams-uni
                     transport-params-active-connection-id-limit)])
      (when (< (get new) (get old))
        (raise-quic-error PROTOCOL_VIOLATION #f "0-RTT accepted with a smaller limit than the client remembered")))))

;; server: RFC 9001 §4.9.3: the 0-RTT read keys go 3 PTO after the first 1-RTT packet
(define (schedule-0rtt-expiry! c now)
  (when (and (conn-zero-rtt-read c) (not (conn-zero-rtt-deadline c)))
    (set-conn-zero-rtt-deadline! c (+ now (* 3 (pto-duration (conn-recovery c)))))))

(define (expire-0rtt-keys! c now)
  (when (and (conn-zero-rtt-deadline c) (>= now (conn-zero-rtt-deadline c)))
    (set-conn-zero-rtt-read! c #f)
    (set-conn-zero-rtt-deadline! c #f)))

;; client: what went in 0-RTT packets goes again in 1-RTT, as new data under the server's new limits.
;; The new transport parameters are not there yet when a HelloRetryRequest rejects 0-RTT.
(define (early-data-rejected! c now)
  (set-conn-early-state! c 'rejected)
  (push-event! c (list 'early-data 'rejected))
  (when (client? c)
    (set-conn-zero-rtt-write! c #f)
    (for ([p (in-list (discard-0rtt! (conn-recovery c) now))]) (packet-lost! c p))
    (streams-early-rejected! (conn-streams c) (conn-peer-params c))))

;; ---- paths (RFC 9000 §8.2, §9)

(define (non-probing? f)
  (not (or (path-challenge? f) (path-response? f) (new-connection-id? f) (padding? f))))

;; Addresses the engine keeps something for besides the current path: path-out, path-challenges
;; and path-credit each hold at most this many (the oldest goes)
(define PATH-LIMIT 8)

(define (drop-oldest l) (if (>= (length l) PATH-LIMIT) (cdr l) l))

;; A PATH_CHALLENGE or PATH_RESPONSE for the path of addr. One of each kind waits per address: a
;; newer one takes the place of one not sent yet (the peer needs an answer to its latest challenge
;; only), so a packet full of PATH_CHALLENGE frames is answered once.
(define (queue-path-frame! c addr f)
  (define (same? e) (and (equal? (vector-ref e 0) addr) (eq? (path-challenge? (vector-ref e 1)) (path-challenge? f))))
  (define others (filter (lambda (e) (not (same? e))) (conn-path-out c)))
  (set-conn-path-out! c (append (drop-oldest others) (list (vector addr f)))))

;; RFC 9000 §8.1, §8.2.1, §9.3.1: a server counts what it received from and sent to each address that
;; is not the current path's (the current path has bytes-received and bytes-sent), and sends an
;; address at most three times what came from it. Only datagrams with a packet that opened and was
;; not a duplicate count. An entry that is dropped takes both counts with it: the address starts
;; again from nothing received.
(define (path-credit-entry c addr)
  (findf (lambda (e) (equal? (vector-ref e 0) addr)) (conn-path-credit c)))

(define (credit-rx! c)
  (unless (or (conn-rx-credited? c) (client? c) (equal? (conn-rx-address c) (conn-peer-address c)))
    (set-conn-rx-credited?! c #t)
    (define e (path-credit-entry c (conn-rx-address c)))
    (if e
        (vector-set! e 1 (+ (vector-ref e 1) (conn-rx-size c)))
        (set-conn-path-credit! c (append (drop-oldest (conn-path-credit c)) (list (vector (conn-rx-address c) (conn-rx-size c) 0)))))))

;; RFC 9000 §8.2.4: three times the larger of the PTO and the PTO a new path starts with
(define (validation-timeout c)
  (* 3 (max (pto-duration (conn-recovery c)) (* 3 INITIAL-RTT))))

(define (start-validation! c addr now)
  (define data (rand c 8))
  ;; one validation per address
  (define others (filter (lambda (e) (not (equal? (vector-ref e 0) addr))) (conn-path-challenges c)))
  (set-conn-path-challenges!
   c (append (drop-oldest others)
             (list (vector addr data (+ now (validation-timeout c)) (+ now (pto-duration (conn-recovery c)))))))
  (queue-path-frame! c addr (path-challenge data)))

(define (on-path-response! c f)
  (define e (findf (lambda (e) (equal? (vector-ref e 1) (path-response-data f))) (conn-path-challenges c)))
  (when e
    (set-conn-path-challenges! c (remq e (conn-path-challenges c)))
    (when (equal? (vector-ref e 0) (conn-peer-address c))
      (set-conn-address-validated?! c #t)
      (set-conn-prev-path! c #f))
    (push-event! c (list 'path-validated (vector-ref e 0)))))

;; the current path becomes addr: a new connection ID for it (§9.5), congestion control and RTT
;; from initial values (§9.4), and its validation; the old path is kept to go back to
(define (switch-path! c addr now)
  (set-conn-prev-path! c (vector (conn-peer-address c) (conn-address-validated? c)
                                 (conn-bytes-received c) (conn-bytes-sent c)))
  (set-conn-peer-address! c addr)
  (unless (client? c)
    ;; what was received from and sent to addr while it was not the current path stays counted
    (define e (path-credit-entry c addr))
    (set-conn-address-validated?! c #f)
    (set-conn-bytes-received! c (if e (vector-ref e 1) 0))
    (set-conn-bytes-sent! c (if e (vector-ref e 2) 0))
    (when e (set-conn-path-credit! c (remq e (conn-path-credit c)))))
  (reset-path! (conn-recovery c) now #:ecn? (quic-config-ecn? (conn-config c)))
  ;; the new path's MTU is not known: from 1200 again
  (set-max-datagram-size! (conn-recovery c) 1200)
  (set-conn-pmtu-low! c 1200)
  (set-conn-pmtu-high! c #f)
  (set-conn-pmtu-tries! c 0)
  (set-conn-pmtu-size! c #f)
  (set-conn-pmtu-probe! c #f)
  (use-new-peer-cid! c)
  (start-validation! c addr now)
  (push-event! c (list 'path-changed addr)))

;; an unused connection ID of the peer, the old one retired; the same one when there is no other
(define (use-new-peer-cid! c)
  (define old-seq (conn-peer-cid-seq c))
  (define spare (for/list ([e (in-list (conn-peer-cids c))] #:unless (= (vector-ref e 0) old-seq)) e))
  (unless (null? spare)
    (define e (argmin (lambda (e) (vector-ref e 0)) spare))
    (set-conn-peer-cid! c (vector-ref e 1))
    (set-conn-peer-cid-seq! c (vector-ref e 0))
    (set-conn-peer-cids! c (filter (lambda (e) (not (= (vector-ref e 0) old-seq))) (conn-peer-cids c)))
    (queue-retire! c old-seq)))

;; validation of the current path failed: back to the previous one (§9.3.2)
(define (path-validation-failed! c e now)
  (define addr (vector-ref e 0))
  (push-event! c (list 'path-validation-failed addr))
  (define prev (conn-prev-path c))
  (when (and prev (equal? addr (conn-peer-address c)))
    (set-conn-peer-address! c (vector-ref prev 0))
    (set-conn-address-validated?! c (vector-ref prev 1))
    (set-conn-bytes-received! c (vector-ref prev 2))
    (set-conn-bytes-sent! c (vector-ref prev 3))
    (set-conn-prev-path! c #f)
    (reset-path! (conn-recovery c) now #:ecn? (quic-config-ecn? (conn-config c)))
    (push-event! c (list 'path-changed (vector-ref prev 0)))))

;; Client: moves the connection to the path `addr` (the endpoint's new socket, or the server's
;; preferred address with preferred? #t). The handshake must be confirmed, the server must not have
;; disabled migration (unless preferred?), and an unused connection ID of the server's is used.
(define (conn-migrate! c addr now0 #:preferred? [preferred? #f])
  (define now (fl now0))
  (unless (and (client? c) (conn-confirmed? c) (eq? (conn-state c) 'established))
    (raise-arguments-error 'conn-migrate! "only a client connection with a confirmed handshake"))
  (when (and (not preferred?) (transport-params-disable-active-migration? (conn-peer-params c)))
    (raise-arguments-error 'conn-migrate! "the server disabled active migration"))
  (when (and preferred? (not (for/or ([e (in-list (conn-peer-cids c))]) (= 1 (vector-ref e 0)))))
    (raise-arguments-error 'conn-migrate! "no preferred address"))
  (with-handlers ([exn:fail:quic? (lambda (e) (local-error! c e now))])
    (switch-path! c addr now)))

;; the server's preferred_address transport parameter, or #f
(define (conn-preferred-address c)
  (and (client? c) (conn-peer-params c) (transport-params-preferred-address (conn-peer-params c))))

;; ---- connection IDs (RFC 9000 §5.1)

(define LOCAL-CID-CAP 4)   ; connection IDs issued at a time, at most the peer's limit

(define (set-peer-cid0! c cid)
  (set-conn-peer-cid! c cid)
  (for ([e (in-list (conn-peer-cids c))] #:when (= 0 (vector-ref e 0))) (vector-set! e 1 cid)))

(define (reset-token-for c cid)
  (if (conn-reset-key c) (stateless-reset-token (conn-crypto c) (conn-reset-key c) cid) (rand c 16)))

;; the connection IDs an endpoint routes to this connection
(define (conn-routing-cids c)
  (append (map (lambda (e) (vector-ref e 1)) (conn-local-cids c))
          (if (and (not (client? c)) (not (conn-confirmed? c))) (list (conn-initial-dcid c)) '())))

(define (issue-cids! c)
  (when (and (conn-complete? c) (conn-peer-params c))
    (define want (min LOCAL-CID-CAP (transport-params-active-connection-id-limit (conn-peer-params c))))
    (define rpt (conn-local-retire-prior-to c))
    (let loop ()
      (when (< (for/sum ([e (in-list (conn-local-cids c))]) (if (>= (vector-ref e 0) rpt) 1 0)) want)
        (define cid (rand c (quic-config-cid-length (conn-config c))))
        (define seq (conn-next-local-seq c))
        (define tok (reset-token-for c cid))
        (set-conn-next-local-seq! c (add1 seq))
        (set-conn-local-cids! c (append (conn-local-cids c) (list (vector seq cid tok))))
        (queue-app-frame! c (new-connection-id seq rpt cid tok))
        (push-event! c (list 'cid-added cid))
        (loop)))))

;; Asks the peer to stop using every connection ID issued so far (new ones go out with Retire Prior
;; To past them, §5.1.2); they leave as the peer retires them. Returns #t when that was started and
;; #f, with nothing changed, while the peer has not yet retired every connection ID of the request
;; before (§5.1.2: Retire Prior To is not moved again before that; the peer keeps a bounded number of
;; retirements waiting and closes the connection beyond it). The caller may ask again later.
(define (conn-retire-all-cids! c)
  (unless (conn-complete? c) (raise-arguments-error 'conn-retire-all-cids! "handshake not complete"))
  (define rpt (conn-local-retire-prior-to c))
  (cond
    [(for/or ([e (in-list (conn-local-cids c))]) (< (vector-ref e 0) rpt)) #f]
    [else
     (set-conn-local-retire-prior-to! c (conn-next-local-seq c))
     (issue-cids! c)
     #t]))

(define (cid-error fmt . args) (apply raise-quic-error PROTOCOL_VIOLATION #x18 fmt args))

;; RFC 9000 §5.1.2: the connection IDs retired and not yet acknowledged as retired are limited (to
;; four times our active_connection_id_limit; the RFC asks for at least twice); a peer that makes us
;; retire more without acknowledging is stopped with CONNECTION_ID_LIMIT_ERROR. A sequence number
;; already waiting is not queued again.
(define (queue-retire! c seq)
  (unless (memv seq (conn-retire-pending c))
    (define limit (* 4 (max 2 (transport-params-active-connection-id-limit (quic-config-params (conn-config c))))))
    (when (>= (length (conn-retire-pending c)) limit)
      (raise-quic-error CONNECTION_ID_LIMIT_ERROR #x18 "~a RETIRE_CONNECTION_ID frames not acknowledged" limit))
    (set-conn-retire-pending! c (cons seq (conn-retire-pending c)))
    (queue-app-frame! c (retire-connection-id seq))))

(define (on-new-cid! c f)
  (when (zero? (bytes-length (conn-peer-cid c)))
    (cid-error "NEW_CONNECTION_ID from a peer that uses zero-length connection IDs"))
  (define seq (new-connection-id-seq f))
  (define cid (new-connection-id-cid f))
  (define tok (new-connection-id-reset-token f))
  (define same-seq (findf (lambda (e) (= (vector-ref e 0) seq)) (conn-peer-cids c)))
  (define same-cid (findf (lambda (e) (equal? (vector-ref e 1) cid)) (conn-peer-cids c)))
  (cond
    [same-seq
     (unless (and (equal? (vector-ref same-seq 1) cid) (equal? (vector-ref same-seq 2) tok))
       (cid-error "sequence number ~a sent again with another connection ID" seq))]
    [same-cid (cid-error "a connection ID sent again with sequence number ~a" seq)]
    [(< seq (conn-retire-prior-to c)) (queue-retire! c seq)]
    [else (set-conn-peer-cids! c (append (conn-peer-cids c) (list (vector seq cid tok))))])
  (define rpt (new-connection-id-retire-prior-to f))
  (when (> rpt (conn-retire-prior-to c))
    (set-conn-retire-prior-to! c rpt)
    (define-values (gone keep) (partition (lambda (e) (< (vector-ref e 0) rpt)) (conn-peer-cids c)))
    (set-conn-peer-cids! c keep)
    (for ([e (in-list gone)]) (queue-retire! c (vector-ref e 0)))
    (when (and (< (conn-peer-cid-seq c) rpt) (pair? keep))
      (define e (argmin (lambda (e) (vector-ref e 0)) keep))
      (set-conn-peer-cid! c (vector-ref e 1))
      (set-conn-peer-cid-seq! c (vector-ref e 0))))
  (define limit (transport-params-active-connection-id-limit (quic-config-params (conn-config c))))
  (when (> (length (conn-peer-cids c)) limit)
    (raise-quic-error CONNECTION_ID_LIMIT_ERROR #x18 "~a connection IDs from the peer, limit ~a" (length (conn-peer-cids c)) limit)))

;; dcid: the Destination Connection ID of the packet that carried the frame
(define (on-retire-cid! c f dcid)
  (define seq (retire-connection-id-seq f))
  ;; §19.16: greater than any sequence number sent to the peer (a connection ID that is issued
  ;; and still waits in app-pending has not been sent: the peer cannot retire faster than we send)
  (when (> seq (conn-max-sent-local-seq c))
    (cid-error "RETIRE_CONNECTION_ID for sequence number ~a, never sent" seq))
  (define e (findf (lambda (e) (= (vector-ref e 0) seq)) (conn-local-cids c)))
  (when e
    (when (equal? (vector-ref e 1) dcid)
      (raise-quic-error PROTOCOL_VIOLATION #x19 "RETIRE_CONNECTION_ID for the connection ID it was sent to"))
    (set-conn-local-cids! c (remq e (conn-local-cids c)))
    ;; its NEW_CONNECTION_ID, when it waits to be sent again after a loss, is not needed any more
    (set-conn-app-pending! c (filter (lambda (f) (not (and (new-connection-id? f) (= (new-connection-id-seq f) seq))))
                                     (conn-app-pending c)))
    (push-event! c (list 'cid-retired (vector-ref e 1)))
    (issue-cids! c)))

;; RFC 9000 §10.3.1: a datagram that is not a packet of ours and ends with the token of a
;; connection ID we have used and not retired. That is the current one: a connection ID leaves
;; peer-cids when another takes its place, and the others there have not been used yet.
(define (stateless-reset? c bs)
  (and (>= (bytes-length bs) 21)
       (let ([e (findf (lambda (e) (= (vector-ref e 0) (conn-peer-cid-seq c))) (conn-peer-cids c))])
         (and e (vector-ref e 2)
              (bytes=?/constant-time (vector-ref e 2) (subbytes bs (- (bytes-length bs) 16)))))))

;; ---- Retry (RFC 9000 §17.2.5.2): the client starts again with the server's connection ID and token
(define (on-retry! c bs h now)
  (when (and (client? c) (not (conn-first-peer-scid c)) (not (conn-retry-scid c))
             (positive? (bytes-length (retry-token h)))
             (equal? (retry-dcid h) (conn-local-cid c))
             (retry-integrity-ok? (conn-crypto c) (conn-original-dcid c) bs h))
    (define scid (retry-scid h))
    (set-conn-retry-scid! c scid)
    (set-peer-cid0! c scid)
    (set-conn-token! c (retry-token h))
    (set-conn-initial-dcid! c scid)
    (install-initial-keys! c scid)
    (send-buffer-requeue-unacked! (pspace-crypto-out (conn-initial c)))
    (recovery-discard-space! (conn-recovery c) 'initial now)
    (for ([p (in-list (discard-0rtt! (conn-recovery c) now))]) (packet-lost! c p))
    (push-event! c (list 'retry))))

(define (dcid-ours? c dcid type)
  (or (for/or ([e (in-list (conn-local-cids c))]) (equal? dcid (vector-ref e 1)))
      ;; the client's Initial and 0-RTT packets carry the DCID it chose until it hears from us
      (and (not (client? c)) (memq type '(initial 0rtt)) (equal? dcid (conn-initial-dcid c)))))

(define (process-packet! c sp type first pn payload now ecn dcid)
  (unless (zero? (bitwise-and first (if (eq? type '1rtt) #x18 #x0c)))
    (raise-quic-error PROTOCOL_VIOLATION #f "reserved bits set"))
  ;; RFC 9000 §12.3: processed only when it is certain that no packet with this number was
  (unless (or (< pn (pspace-dup-floor sp)) (ranges-contains? (pspace-received sp) pn))
    (define frames (parse-frames payload))
    (for ([f (in-list frames)])
      (unless (frame-allowed-in? f type)
        (raise-quic-error PROTOCOL_VIOLATION (frame-type-of f) "frame type 0x~x not allowed in ~a packets" (frame-type-of f) type)))
    (credit-rx! c)
    (for ([f (in-list frames)] #:when (memq (conn-state c) '(handshake established)))
      (handle-frame! c sp type f now dcid))
    (record-received! c sp pn (ormap ack-eliciting? frames) now ecn)
    ;; RFC 9000 §9.3: a non-probing packet from a new address, the newest one received: the client
    ;; moved (or a NAT rebound it)
    (when (and (not (client? c)) (eq? type '1rtt) (conn-confirmed? c)
               (not (equal? (conn-rx-address c) (conn-peer-address c)))
               (= pn (pspace-largest-recv sp))
               (ormap non-probing? frames))
      (switch-path! c (conn-rx-address c) now))
    (when (eq? type '1rtt) (schedule-0rtt-expiry! c now))
    (set-conn-eliciting-since-recv?! c #f)
    (reset-idle! c now)
    (when (and (eq? type 'handshake) (not (client? c)))
      ;; RFC 9000 §8.1: a Handshake packet proves the address; RFC 9001 §4.9.1: Initial keys go
      (set-conn-address-validated?! c #t)
      (discard-space! c 'initial now))))

(define (record-received! c sp pn eliciting? now ecn)
  (define largest (pspace-largest-recv sp))
  (define out-of-order? (and largest (not (= pn (add1 largest)))))
  ;; the ranges kept to tell duplicates are more than an ACK frame carries (make-ack-frame takes
  ;; the newest of them); what is cut off is remembered as dup-floor
  (define rs (ranges-add (pspace-received sp) pn (add1 pn)))
  (define extra (- (length rs) (* DUP-RANGES-FACTOR (quic-config-max-ack-ranges (conn-config c)))))
  (cond
    [(positive? extra)
     (set-pspace-dup-floor! sp (max (pspace-dup-floor sp) (cdr (list-ref rs (sub1 extra)))))
     (set-pspace-received! sp (list-tail rs extra))]
    [else (set-pspace-received! sp rs)])
  (when (or (not largest) (> pn largest))
    (set-pspace-largest-recv! sp pn)
    (set-pspace-largest-recv-time! sp now))
  (define counts (pspace-ecn sp))
  (case ecn
    [(ect0) (vector-set! counts 0 (add1 (vector-ref counts 0)))]
    [(ect1) (vector-set! counts 1 (add1 (vector-ref counts 1)))]
    [(ce) (vector-set! counts 2 (add1 (vector-ref counts 2)))]
    [else (void)])
  (set-pspace-ack-pending?! sp #t)
  (when eliciting?
    (set-pspace-unacked-eliciting! sp (add1 (pspace-unacked-eliciting sp)))
    (cond
      ;; RFC 9000 §13.2.1: Initial and Handshake at once; 1-RTT after two packets, on a gap or CE
      [(or (not (eq? (pspace-name sp) 'app)) out-of-order? (>= (pspace-unacked-eliciting sp) 2) (eq? ecn 'ce))
       (set-pspace-ack-now?! sp #t)]
      [(not (pspace-ack-deadline sp))
       (set-pspace-ack-deadline! sp (+ now (transport-params-max-ack-delay (quic-config-params (conn-config c)))))])))

(define DUP-RANGES-FACTOR 4)

;; the newest `n` ranges (RFC 9000 §13.2.4 lets old ones go)
(define (trim-ranges rs n) (if (> (length rs) n) (list-tail rs (- (length rs) n)) rs))

(define (on-version-negotiation! c h now)
  ;; RFC 9000 §6.2: only before any packet from the server, a Retry included; a list with our version
  ;; is ignored
  (when (and (client? c) (not (conn-first-peer-scid c)) (not (conn-retry-scid c))
             (equal? (version-negotiation-dcid h) (conn-local-cid c))
             (not (memv QUIC-V1 (version-negotiation-versions h))))
    (set-conn-error! c (list 'version-negotiation (version-negotiation-versions h)))
    (set-end-state! c 'closed)
    (push-event! c (list 'closed #f "no common QUIC version" 'peer))))

;; ---- frames

(define (handle-frame! c sp type f now dcid)
  (cond
    [(or (padding? f) (ping? f)) (void)]
    [(ack? f) (on-ack! c sp f now)]
    [(crypto-frame? f) (on-crypto! c sp f now)]
    [(new-token? f)
     (unless (client? c) (raise-quic-error PROTOCOL_VIOLATION #x07 "NEW_TOKEN from a client"))
     (push-event! c (list 'new-token (new-token-token f)))]
    [(handshake-done? f)
     (unless (client? c) (raise-quic-error PROTOCOL_VIOLATION #x1e "HANDSHAKE_DONE from a client"))
     (confirm! c now)]
    [(connection-close? f) (enter-draining! c f now)]
    ;; §8.2.2: the response goes on the path the challenge came on
    [(path-challenge? f) (queue-path-frame! c (conn-rx-address c) (path-response (path-challenge-data f)))]
    [(new-connection-id? f) (on-new-cid! c f)]
    [(retire-connection-id? f) (on-retire-cid! c f dcid)]
    [(path-response? f) (on-path-response! c f)]
    [else (streams-handle-frame! (conn-streams c) f)]))

(define (on-ack! c sp f now)
  (define tp (conn-peer-params c))
  (define exponent (if tp (transport-params-ack-delay-exponent tp) 3))
  (define delay-ms (/ (* (ack-delay f) (expt 2 exponent)) 1000))
  (define-values (acked lost)
    (on-ack-received! (conn-recovery c) (pspace-name sp) (ack-ranges f) delay-ms (ack-ecn f) now))
  (define largest (cdr (car (ack-ranges f))))
  (when (or (not (pspace-largest-acked sp)) (> largest (pspace-largest-acked sp)))
    (set-pspace-largest-acked! sp largest))
  (when (and (eq? (pspace-name sp) 'app) (>= largest (conn-phase-first-sent-pn c)))
    (set-conn-update-allowed?! c #t))
  (for ([p (in-list acked)]) (packet-acked! c p))
  (for ([p (in-list lost)]) (packet-lost! c p)))

;; sent-packet info: (cons space-name frames)
(define (pmtu-probe? c p)
  (define probe (conn-pmtu-probe c))
  (and probe (eq? 'app (car (sent-packet-info p))) (= (sent-packet-pn p) (vector-ref probe 0))))

(define (packet-acked! c p)
  (when (pmtu-probe? c p) (pmtu-probe-done! c #t))
  (define sp (space c (car (sent-packet-info p))))
  (for ([f (in-list (cdr (sent-packet-info p)))])
    (cond
      [(crypto-frame? f)
       (unless (pspace-discarded? sp)
         (send-buffer-on-acked! (pspace-crypto-out sp) (crypto-frame-offset f) (bytes-length (crypto-frame-data f)) #f))]
      [(retire-connection-id? f)
       (set-conn-retire-pending! c (remv (retire-connection-id-seq f) (conn-retire-pending c)))]
      [else (streams-on-frame-acked! (conn-streams c) f)])))

(define (packet-lost! c p)
  (when (pmtu-probe? c p) (pmtu-probe-done! c #f))
  (define sp (space c (car (sent-packet-info p))))
  (for ([f (in-list (cdr (sent-packet-info p)))])
    (cond
      [(crypto-frame? f)
       (unless (pspace-discarded? sp)
         (send-buffer-on-lost! (pspace-crypto-out sp) (crypto-frame-offset f) (bytes-length (crypto-frame-data f)) #f))]
      [(or (handshake-done? f) (new-token? f)) (queue-app-frame! c f)]
      [(retire-connection-id? f)
       (when (memv (retire-connection-id-seq f) (conn-retire-pending c)) (queue-app-frame! c f))]
      [(new-connection-id? f)
       (when (for/or ([e (in-list (conn-local-cids c))]) (= (vector-ref e 0) (new-connection-id-seq f)))
         (queue-app-frame! c f))]
      [(or (ack? f) (padding? f) (ping? f) (connection-close? f) (path-challenge? f) (path-response? f)) (void)]
      [else (streams-on-frame-lost! (conn-streams c) f)])))

(define (on-crypto! c sp f now)
  (define in (pspace-crypto-in sp))
  (define end (+ (crypto-frame-offset f) (bytes-length (crypto-frame-data f))))
  (when (> (- end (recv-buffer-read-offset in)) (quic-config-crypto-buffer-limit (conn-config c)))
    (raise-quic-error CRYPTO_BUFFER_EXCEEDED #x06 "CRYPTO data up to ~a, ~a consumed" end (recv-buffer-read-offset in)))
  (recv-buffer-insert! in (crypto-frame-offset f) (crypto-frame-data f) #f)
  (define n (recv-buffer-readable in))
  (when (positive? n)
    ((tls-session-input (conn-tls c)) (case (pspace-name sp) [(initial) 'initial] [(handshake) 'handshake] [else '1rtt])
                                      (recv-buffer-read! in n))
    (process-tls-events! c now)))

;; ---- closing (RFC 9000 §10.2)

(define (closing-period c now) (+ now (* 3 (pto-duration (conn-recovery c)))))

(define (enter-draining! c f now)
  (set-end-state! c 'draining)
  (set-conn-close-deadline! c (closing-period c now))
  (set-conn-error! c (list (if (connection-close-app? f) 'application 'transport)
                           (connection-close-code f) (connection-close-reason f)))
  (push-event! c (list 'closed (connection-close-code f) (connection-close-reason f) 'peer)))

(define (start-closing! c f now)
  (unless (memq (conn-state c) '(closing draining closed))
    (set-end-state! c 'closing)
    (set-conn-close-frame! c f)
    (set-conn-close-pending?! c #t)
    (set-conn-close-deadline! c (closing-period c now))))

;; app?: an application error code (CONNECTION_CLOSE 0x1d), else a transport error code
(define (conn-close! c code reason now0 #:app? [app? #t])
  (define now (fl now0))
  (unless (memq (conn-state c) '(closing draining closed))
    (set-conn-error! c (list (if app? 'application 'transport) code reason))
    (push-event! c (list 'closed code reason 'local))
    (start-closing! c (connection-close app? code 0 (string->bytes/utf-8 reason)) now)))

(define (local-error! c e now)
  (unless (memq (conn-state c) '(closing draining closed))
    (define msg (exn-message e))
    (define reason (let ([b (string->bytes/utf-8 msg)]) (if (> (bytes-length b) 200) (subbytes b 0 200) b)))
    (set-conn-error! c (list 'transport (exn:fail:quic-code e) msg))
    (push-event! c (list 'closed (exn:fail:quic-code e) msg 'local))
    (start-closing! c (connection-close #f (exn:fail:quic-code e) (or (exn:fail:quic-frame-type e) 0) reason) now)))

;; ---- sending

(define TAG 16)

;; RFC 9000 §8.1: before the address is validated, at most three times the bytes received
(define (amplification-budget c) (- (* 3 (conn-bytes-received c)) (conn-bytes-sent c)))

(define (amplification-limited? c)
  (and (not (conn-address-validated? c)) (< (amplification-budget c) 1200)))

(define (send-limit c)
  (define r (conn-recovery c))
  (define tp (conn-peer-params c))
  (define mds (min (recovery-max-datagram-size r) (if tp (transport-params-max-udp-payload-size tp) 65527)))
  (if (conn-address-validated? c)
      mds
      (min mds (amplification-budget c))))

;; the keys and packet type for sending in a space, or #f
(define (send-keys c sp)
  (cond
    [(pspace-discarded? sp) (values #f #f)]
    [(not (eq? (pspace-name sp) 'app)) (values (pspace-write-keys sp) (pspace-name sp))]
    [(pspace-write-keys sp) (values (pspace-write-keys sp) '1rtt)]
    [(and (client? c) (conn-zero-rtt-write c)) (values (conn-zero-rtt-write c) '0rtt)]
    [else (values #f #f)]))

(define (header-length c type pn-len)
  (if (eq? type '1rtt)
      (+ 1 (bytes-length (conn-peer-cid c)) pn-len)
      (+ 1 4 1 (bytes-length (conn-peer-cid c)) 1 (bytes-length (conn-local-cid c))
         (if (eq? type 'initial) (+ (varint-length (bytes-length (conn-token c))) (bytes-length (conn-token c))) 0)
         2 pn-len)))

(define (ack-due? sp now)
  (and (pspace-ack-pending? sp)
       (or (pspace-ack-now? sp) (and (pspace-ack-deadline sp) (<= (pspace-ack-deadline sp) now)))))

(define (make-ack-frame c sp now)
  (define rs (trim-ranges (pspace-received sp) (quic-config-max-ack-ranges (conn-config c))))
  (define exponent (transport-params-ack-delay-exponent (quic-config-params (conn-config c))))
  (define delay (if (eq? (pspace-name sp) 'app)
                    (max 0 (exact-floor (/ (* 1000 (- now (pspace-largest-recv-time sp))) (expt 2 exponent))))
                    0))
  (define counts (pspace-ecn sp))
  (ack (for/list ([r (in-list (reverse rs))]) (cons (car r) (sub1 (cdr r))))
       delay
       (and (for/or ([n (in-vector counts)]) (positive? n)) (vector-copy* counts))))

(define (vector-copy* v) (for/vector #:length (vector-length v) ([x (in-vector v)]) x))
(define (exact-floor x) (inexact->exact (floor x)))

;; The frames of one packet in space sp of the given type within `budget` bytes of payload.
;; eliciting?: ack-eliciting frames are allowed (congestion window and pacing, or a probe).
(define (collect-frames! c sp type budget eliciting? now)
  (define ack-frame (and (not (eq? type '0rtt)) (pspace-ack-pending? sp) (pair? (pspace-received sp))
                         (make-ack-frame c sp now)))
  (define ack-size (if ack-frame (frame-size ack-frame) 0))
  (define left (- budget ack-size))
  (define out '())
  (define (add! f) (set! out (cons f out)) (set! left (- left (frame-size f))))
  (when eliciting?
    ;; CRYPTO
    (unless (eq? type '0rtt)
      (define cout (pspace-crypto-out sp))
      (let loop ()
        (define max-len (- left (crypto-frame-overhead MAX-VARINT left)))
        (when (and (> max-len 0) (send-buffer-pending? cout MAX-VARINT))
          (define-values (offset data fin?) (send-buffer-next! cout max-len MAX-VARINT))
          (when offset (add! (crypto-frame offset data)) (loop)))))
    (when (eq? type '1rtt)
      (set-conn-app-pending!
       ;; oldest first; what does not fit stays, newest first
       c (for/fold ([keep '()]) ([f (in-list (reverse (conn-app-pending c)))])
           (cond [(<= (frame-size f) left)
                  (when (new-connection-id? f)
                    (set-conn-max-sent-local-seq! c (max (conn-max-sent-local-seq c) (new-connection-id-seq f))))
                  (add! f)
                  keep]
                 [else (cons f keep)]))))
    (when (memq type '(0rtt 1rtt))
      (for ([f (in-list (streams-next-frames! (conn-streams c) left))]) (add! f)))
    (when (and (positive? (pspace-probes sp)) (not (ormap ack-eliciting? out)) (>= left 1))
      (add! (ping))))
  (define frames (reverse out))
  (cond
    [(and ack-frame (or (pair? frames) (ack-due? sp now))) (cons ack-frame frames)]
    [else frames]))

(define (conn-next-datagram! c now0)
  (define now (fl now0))
  (case (conn-state c)
    [(closed draining) (values #f #f #f)]
    [(closing)
     (cond
       [(conn-close-pending? c)
        (set-conn-close-pending?! c #f)
        (define bs (close-datagram c now))
        (cond
          ;; RFC 9000 §10.2.3 with §8.1: not past the anti-amplification limit
          [(and bs (or (conn-address-validated? c) (<= (bytes-length bs) (amplification-budget c))))
           (set-conn-bytes-sent! c (+ (conn-bytes-sent c) (bytes-length bs)))
           (values bs (conn-peer-address c) #f)]
          [else (values #f #f #f)])]
       [else (values #f #f #f)])]
    [else (next-open-datagram! c now)]))

(define (next-open-datagram! c now)
  (cond
    [(and (pair? (conn-path-out c)) (pspace-write-keys (conn-app c)))
     ;; #f: the anti-amplification limit of that path has no room for it, and it is dropped
     (define-values (bs addr ecn) (path-datagram! c now))
     (if bs (values bs addr ecn) (next-open-datagram! c now))]
    [(pmtu-probe-size c) => (lambda (size) (pmtu-probe-datagram! c size now))]
    [else (build-datagram c now)]))

;; ---- path MTU discovery (RFC 9000 §14.3, RFC 8899): probes of PING and PADDING, not in flight,
;; binary search between the largest size acknowledged and the largest allowed; a size is given up
;; after MAX-PMTU-TRIES lost probes

(define MAX-PMTU-TRIES 3)

;; the size of the probe to send now, or #f
(define (pmtu-probe-size c)
  (and (quic-config-pmtud? (conn-config c))
       (conn-confirmed? c)
       ;; only on a validated path (RFC 9000 §8.1, §14.3: a probe is larger than anything an
       ;; address that is not validated may be sent)
       (conn-address-validated? c)
       (not (for/or ([e (in-list (conn-path-challenges c))]) (equal? (vector-ref e 0) (conn-peer-address c))))
       (not (conn-pmtu-probe c))
       (pspace-write-keys (conn-app c))
       (let ([high (or (conn-pmtu-high c)
                       (let ([h (min (quic-config-max-datagram-size (conn-config c))
                                     (transport-params-max-udp-payload-size (conn-peer-params c)))])
                         (set-conn-pmtu-high! c h)
                         h))]
             [low (conn-pmtu-low c)])
         (cond
           [(conn-pmtu-size c)]                                  ; a size not yet given up
           [(< (- high low) 20) #f]                              ; close enough
           [(and (= low 1200) (= high (pmtu-max c))) high]       ; the top first
           [else (quotient (+ low high 1) 2)]))))

(define (pmtu-max c)
  (min (quic-config-max-datagram-size (conn-config c)) (transport-params-max-udp-payload-size (conn-peer-params c))))

(define (pmtu-probe-datagram! c size now)
  (define sp (conn-app c))
  (define pn (pspace-next-pn sp))
  (define pn-len (packet-number-length pn (pspace-largest-acked sp)))
  (define base (+ (header-length c '1rtt pn-len) (frame-size (ping)) TAG))
  (set-pspace-next-pn! sp (add1 pn))
  (set-conn-pmtu-probe! c (vector pn size (+ now (* 3 (pto-duration (conn-recovery c))))))
  (define ecn (datagram-ecn c))
  (values (seal-datagram! c (list (list sp '1rtt pn pn-len (list (ping) (padding (- size base))) (pspace-write-keys sp)))
                          size now ecn #:probe? #t)
          (conn-peer-address c) ecn))

(define (pmtu-probe-done! c ok?)
  (define size (vector-ref (conn-pmtu-probe c) 1))
  (set-conn-pmtu-probe! c #f)
  (cond
    [ok?
     (set-conn-pmtu-low! c size)
     (set-conn-pmtu-tries! c 0)
     (set-conn-pmtu-size! c #f)
     (set-max-datagram-size! (conn-recovery c) size)]
    [(< (add1 (conn-pmtu-tries c)) MAX-PMTU-TRIES)
     (set-conn-pmtu-tries! c (add1 (conn-pmtu-tries c)))
     (set-conn-pmtu-size! c size)]
    [else
     (set-conn-pmtu-tries! c 0)
     (set-conn-pmtu-size! c #f)
     (set-conn-pmtu-high! c (sub1 size))]))

;; One 1-RTT packet with a PATH_CHALLENGE or PATH_RESPONSE for its path, or (values #f #f #f) when
;; the path's anti-amplification limit has no room for it. Padded to 1200 bytes where the limit
;; allows, else sent without padding (§8.2.1); every byte counts against the limit of the address it
;; goes to (§8.1). Not counted in flight (a probe of another path says nothing about congestion on
;; this one).
(define (path-datagram! c now)
  (define item (car (conn-path-out c)))
  (set-conn-path-out! c (cdr (conn-path-out c)))
  (define addr (vector-ref item 0))
  (define f (vector-ref item 1))
  (define current? (equal? addr (conn-peer-address c)))
  (define entry (and (not current?) (not (client? c)) (path-credit-entry c addr)))
  ;; bytes that may go to addr now; #f: no limit (a client, or the validated current path)
  (define budget
    (cond
      [(client? c) #f]
      [current? (if (conn-address-validated? c) #f (amplification-budget c))]
      [entry (- (* 3 (vector-ref entry 1)) (vector-ref entry 2))]
      [else 0]))
  (define sp (conn-app c))
  (define pn (pspace-next-pn sp))
  (define pn-len (packet-number-length pn (pspace-largest-acked sp)))
  (define base (+ (header-length c '1rtt pn-len) (frame-size f) TAG))
  (define size (cond [(or (not budget) (>= budget 1200)) 1200]
                     [(>= budget base) base]
                     [else #f]))
  (cond
    [(not size) (values #f #f #f)]
    [else
     (define frames (if (> size base) (list f (padding (- size base))) (list f)))
     (set-pspace-next-pn! sp (add1 pn))
     (define ecn (datagram-ecn c))
     (define bs (seal-datagram! c (list (list sp '1rtt pn pn-len frames (pspace-write-keys sp))) base now ecn #:probe? #t))
     (unless current?
       ;; seal-datagram! counted it for the current path
       (set-conn-bytes-sent! c (- (conn-bytes-sent c) (bytes-length bs)))
       (when entry (vector-set! entry 2 (+ (vector-ref entry 2) (bytes-length bs)))))
     (values bs addr ecn)]))

(define (build-datagram c now)
  (define r (conn-recovery c))
  (define limit (send-limit c))
  (set-amplification-limited! r (amplification-limited? c) now)
  ;; RFC 9002 §7.8: the congestion window does not grow while something else holds sending back.
  ;; Each call decides anew; the last one before an ACK arrives finds nothing more to send, or the
  ;; window (or pacing) in the way.
  (define (app-limited! limited?) (set-app-limited! r limited?))
  (cond
    [(< limit 1200)   ; the anti-amplification limit (RFC 9000 §8.1)
     (app-limited! #t)
     (values #f #f #f)]
    [else
     (define window-ok? (and (can-send? r limit) (zero? (pacing-delay r now limit))))
     ;; packets: (list sp type pn pn-len frames)
     (define-values (packets used)
       (for/fold ([acc '()] [used 0]) ([name (in-list '(initial handshake app))])
         (define sp (space c name))
         (define-values (keys type) (send-keys c sp))
         (cond
           [(not keys) (values acc used)]
           [else
            (define pn (pspace-next-pn sp))
            (define pn-len (packet-number-length pn (pspace-largest-acked sp)))
            (define hl (header-length c type pn-len))
            (define budget (- limit used hl TAG))
            (cond
              [(< budget 24) (values acc used)]
              [else
               (define frames (collect-frames! c sp type budget (or window-ok? (positive? (pspace-probes sp))) now))
               (cond
                 [(null? frames) (values acc used)]
                 [else
                  (set-pspace-next-pn! sp (add1 pn))
                  (values (cons (list sp type pn pn-len frames keys) acc)
                          (+ used hl (for/sum ([f (in-list frames)]) (frame-size f)) TAG))])])])))
     (app-limited! (and window-ok? (not (for/or ([p (in-list packets)]) (ormap ack-eliciting? (list-ref p 4))))))
     (cond
       [(null? packets)
        (let ([waiting (crypto-waiting c)])
          (set-crypto-waiting! r (and (pair? waiting) (pspace-name (car waiting))) now))
        (values #f #f #f)]
       [else
        (define ecn (datagram-ecn c))
        (values (seal-datagram! c (reverse packets) used now ecn) (conn-peer-address c) ecn)])]))

;; which of the Initial and Handshake spaces have CRYPTO data to send
(define (crypto-waiting c)
  (for/list ([sp (in-list (list (conn-initial c) (conn-handshake c)))]
             #:when (and (pspace-write-keys sp) (send-buffer-pending? (pspace-crypto-out sp) MAX-VARINT)))
    sp))

(define (datagram-ecn c) (and (quic-config-ecn? (conn-config c)) (ecn-mark (conn-recovery c))))

;; pads, protects and records the packets of one datagram
;; ecn: the mark the datagram goes out with, decided once before its packets are recorded (each
;; recorded packet moves ECN testing on)
(define (seal-datagram! c packets used now ecn #:probe? [probe? #f])
  (define has-initial? (for/or ([p (in-list packets)]) (eq? (cadr p) 'initial)))
  (define eliciting-initial? (for/or ([p (in-list packets)]) (and (eq? (cadr p) 'initial) (ormap ack-eliciting? (list-ref p 4)))))
  ;; RFC 9000 §14.1: client datagrams with Initial packets, server datagrams with ack-eliciting ones
  (define pad (if (and (if (client? c) has-initial? eliciting-initial?) (< used 1200)) (- 1200 used) 0))
  (define last-i (sub1 (length packets)))
  (define out (open-output-bytes))
  (for ([p (in-list packets)] [i (in-naturals)])
    (define-values (sp type pn pn-len frames0 keys) (apply values p))
    (define frames1 (if (and (= i last-i) (> pad 0)) (append frames0 (list (padding pad))) frames0))
    ;; the header protection sample needs 4 bytes after the packet number start (RFC 9001 §5.4.2)
    (define payload0 (frames->bytes frames1))
    (define frames (if (< (+ pn-len (bytes-length payload0)) 4)
                       (append frames1 (list (padding (- 4 pn-len (bytes-length payload0)))))
                       frames1))
    (define payload (frames->bytes frames))
    (define-values (header pn-offset)
      (if (eq? type '1rtt)
          (build-short-header (conn-peer-cid c) pn pn-len #:key-phase (conn-key-phase c))
          (build-long-header type (conn-peer-cid c) (conn-local-cid c) pn pn-len (+ (bytes-length payload) TAG)
                             #:token (if (eq? type 'initial) (conn-token c) #""))))
    (define pkt (protect-packet (conn-crypto c) keys header pn-offset pn payload))
    (when (eq? type '1rtt) (count-protected! c keys now))
    (write-bytes pkt out)
    (define eliciting? (ormap ack-eliciting? frames))
    (on-packet-sent! (conn-recovery c) (pspace-name sp) pn now (bytes-length pkt)
                     #:ack-eliciting? eliciting?
                     #:in-flight? (and (not probe?) (or eliciting? (ormap padding? frames)))
                     #:ecn ecn #:0rtt? (eq? type '0rtt)
                     #:info (cons (pspace-name sp) frames))
    (when (ormap ack? frames)
      (set-pspace-ack-pending?! sp #f)
      (set-pspace-ack-now?! sp #f)
      (set-pspace-ack-deadline! sp #f)
      (set-pspace-unacked-eliciting! sp 0))
    (when eliciting?
      (when (positive? (pspace-probes sp)) (set-pspace-probes! sp (sub1 (pspace-probes sp))))
      ;; RFC 9000 §10.1: the first ack-eliciting packet after receiving restarts the idle timer
      (unless (conn-eliciting-since-recv? c)
        (set-conn-eliciting-since-recv?! c #t)
        (reset-idle! c now))))
  (define bs (get-output-bytes out))
  (set-conn-bytes-sent! c (+ (conn-bytes-sent c) (bytes-length bs)))
  ;; RFC 9001 §4.9.1: the client discards Initial keys when it first sends a Handshake packet
  (when (and (client? c) (for/or ([p (in-list packets)]) (eq? (cadr p) 'handshake)))
    (discard-space! c 'initial now))
  bs)

;; RFC 9001 §6.6: before the confidentiality limit, update the keys; when that is not possible,
;; the connection stops
(define (count-protected! c keys now)
  (set-conn-protected-count! c (add1 (conn-protected-count c)))
  (define limit (cipher-suite-confidentiality-limit (packet-keys-suite keys)))
  (cond
    [(and (>= (conn-protected-count c) (- limit (quotient limit 16))) (conn-confirmed? c) (conn-update-allowed? c))
     (update-write-keys! c)]
    [(>= (conn-protected-count c) limit)
     (local-error! c (exn:fail:quic "confidentiality limit reached" (current-continuation-marks) AEAD_LIMIT_REACHED #f) now)]))

;; CONNECTION_CLOSE in every space the peer may be able to read (RFC 9000 §10.2.3)
(define (close-datagram c now)
  (define f (conn-close-frame c))
  (define packets
    (for/list ([name (in-list '(initial handshake app))]
               #:when (let-values ([(keys type) (send-keys c (space c name))]) (and keys (not (eq? type '0rtt)))))
      (define sp (space c name))
      (define-values (keys type) (send-keys c sp))
      (define frame (if (and (connection-close-app? f) (not (eq? type '1rtt)))
                        (connection-close #f APPLICATION_ERROR 0 #"")
                        f))
      (define pn (pspace-next-pn sp))
      (set-pspace-next-pn! sp (add1 pn))
      (list sp type pn 4 (list frame) keys)))
  (cond
    [(null? packets) #f]
    [else
     (define used (for/sum ([p (in-list packets)]) (+ (header-length c (cadr p) 4) (frame-size (car (list-ref p 4))) TAG)))
     (define pad (if (and (client? c) (eq? (cadr (car packets)) 'initial) (< used 1200)) (- 1200 used) 0))
     (define out (open-output-bytes))
     (for ([p (in-list packets)] [i (in-naturals)])
       (define-values (sp type pn pn-len frames0 keys) (apply values p))
       (define frames (if (and (= i (sub1 (length packets))) (> pad 0)) (append frames0 (list (padding pad))) frames0))
       (define payload (frames->bytes frames))
       (define-values (header pn-offset)
         (if (eq? type '1rtt)
             (build-short-header (conn-peer-cid c) pn pn-len #:key-phase (conn-key-phase c))
             (build-long-header type (conn-peer-cid c) (conn-local-cid c) pn pn-len (+ (bytes-length payload) TAG)
                                #:token (if (eq? type 'initial) (conn-token c) #""))))
       (write-bytes (protect-packet (conn-crypto c) keys header pn-offset pn payload) out))
     (get-output-bytes out)]))

;; ---- timers

(define (conn-next-timeout c now0)
  (define now (fl now0))
  (case (conn-state c)
    [(closed) #f]
    [(closing draining) (conn-close-deadline c)]
    [else
     (define r (conn-recovery c))
     (define pacing
       (and (or (streams-pending? (conn-streams c)) (pair? (crypto-waiting c)))
            ;; at least 1 ms ahead: a flonum delay can be too small to move `now`
            (let ([d (pacing-delay r now (recovery-max-datagram-size r))]) (and (positive? d) (+ now (max d 1.0))))))
     (for/fold ([t #f]) ([x (in-list (list* (conn-idle-deadline c) (loss-detection-timer r) pacing
                                            ;; once due, an ACK waits for a chance to be sent, not for a time
                                            (and (not (pspace-ack-now? (conn-app c))) (pspace-ack-deadline (conn-app c)))
                                            (and (conn-pmtu-probe c) (vector-ref (conn-pmtu-probe c) 2))
                                            (conn-zero-rtt-deadline c)
                                            (for/list ([e (in-list (conn-path-challenges c))])
                                              (min (vector-ref e 2) (vector-ref e 3)))))])
       (if (and x (or (not t) (< x t))) x t))]))

(define (conn-handle-timeout! c now0)
  (define now (fl now0))
  (case (conn-state c)
    [(closing draining)
     (when (>= now (conn-close-deadline c)) (set-conn-state! c 'closed))]
    [(closed) (void)]
    [else
     (cond
       [(and (conn-idle-deadline c) (>= now (conn-idle-deadline c)))
        (set-end-state! c 'closed)
        (set-conn-error! c (list 'idle))
        (push-event! c (list 'closed #f "idle timeout" 'idle))]
       [else
        (define r (conn-recovery c))
        (define t (loss-detection-timer r))
        (when (and t (>= now t))
          (define-values (lost probe) (on-loss-detection-timeout! r now))
          (for ([p (in-list lost)]) (packet-lost! c p))
          (when probe
            ;; CRYPTO data that waits in another space goes along (§6.2.4), as the congestion window
            ;; may hold it back for good
            (for ([sp (in-list (crypto-waiting c))]) (set-pspace-probes! sp (max 1 (pspace-probes sp))))
            (define sp (space c (car probe)))
            (set-pspace-probes! sp (+ (pspace-probes sp) (cdr probe)))
            ;; the handshake goes faster when a probe carries the CRYPTO data again (RFC 9002 §6.2.4)
            (unless (eq? (car probe) 'app)
              (send-buffer-requeue-unacked! (pspace-crypto-out sp)))))
        (define app (conn-app c))
        (when (and (pspace-ack-deadline app) (>= now (pspace-ack-deadline app)))
          (set-pspace-ack-now?! app #t))
        (expire-0rtt-keys! c now)
        ;; a probe nobody acknowledged
        (when (and (conn-pmtu-probe c) (>= now (vector-ref (conn-pmtu-probe c) 2)))
          (pmtu-probe-done! c #f))
        ;; path validations: give up after the timeout, else send the challenge again each PTO
        (for ([e (in-list (conn-path-challenges c))])
          (cond
            [(>= now (vector-ref e 2))
             (set-conn-path-challenges! c (remq e (conn-path-challenges c)))
             (path-validation-failed! c e now)]
            [(>= now (vector-ref e 3))
             (vector-set! e 3 (+ now (pto-duration r)))
             (queue-path-frame! c (vector-ref e 0) (path-challenge (vector-ref e 1)))]))])]))

;; ---- application

(define (check-open who c)
  (unless (memq (conn-state c) '(handshake established))
    (raise-arguments-error who "connection not open" "state" (conn-state c))))

;; #f until the peer's stream limit allows one (and before its transport parameters are known)
(define (conn-open-stream! c #:bidi? [bidi? #t])
  (check-open 'conn-open-stream! c)
  (streams-open! (conn-streams c) #:bidi? bidi?))

(define (conn-write! c id bs) (check-open 'conn-write! c) (streams-write! (conn-streams c) id bs))
(define (conn-finish! c id) (check-open 'conn-finish! c) (streams-finish! (conn-streams c) id))
(define (conn-read! c id n) (streams-read! (conn-streams c) id n))
(define (conn-reset-stream! c id code) (check-open 'conn-reset-stream! c) (streams-reset! (conn-streams c) id code))
(define (conn-stop-sending! c id code) (check-open 'conn-stop-sending! c) (streams-stop-sending! (conn-streams c) id code))
(define (conn-send-buffered c id) (streams-send-buffered (conn-streams c) id))

(define (conn-handshake-complete? c) (conn-complete? c))
(define (conn-handshake-confirmed? c) (conn-confirmed? c))
;; the tls-info of the handshake; also after the connection closed
(define (conn-tls-info c)
  (if (conn-tls c) ((tls-session-info (conn-tls c))) (conn-last-tls-info c)))
