#lang racket/base

;; Port driver for the sans-IO TLS machine (openssl/private/tls/machine).
;; It owns the transport ports and the current machine value, runs the
;; handshake in the calling thread, applies the context's trust policy at
;; the machine's peer-identity event (or hands that decision to the caller
;; in staged mode), and presents the connection as the tls-conn-like object
;; the public API layer wraps in Racket ports. No worker thread: the machine
;; returns after every step, so the driver drives it directly.
;;
;; Identity decisions after the handshake -- a TLS 1.3 post-handshake
;; authentication answer, or the chain a TLS 1.2 renegotiation presents --
;; are made by the driver on every connection, staged ones included (design
;; §12 Q3 / §18.8): a renegotiating server must present the chain the
;; connection already accepted (rule (a)), then the context's policy applies.

(require racket/port
         "tls/machine.rkt"
         (only-in "tls/keysched.rkt" SUITES13 SUITES12 ks13-exporter)
         (only-in "rktcrypto-ffi.rkt" SHA256 SHA384 SHA512 digest)
         (only-in "rktcrypto-tls13.rkt" exn:tls exn:tls? tls-error tls-alert with-transport-errors)
         "rktcrypto-verify.rkt"
         "rktcrypto-x509.rkt"
         "rktcrypto-ocsp.rkt")

(provide driver-connect
         driver-accept
         (struct-out dconn)
         dconn-read-in!
         dconn-write-bytes
         dconn-close-notify
         dconn-abandon-write!
         dconn-channel-binding
         dconn-request-key-update
         dconn-request-client-auth!
         dconn-alpn dconn-protocol dconn-peer-certs dconn-verified?
         ;; staged
         dconn-staged-pending?
         dconn-staged-info
         dconn-staged-continue!
         dconn-staged-abort!
         ;; config construction and the trust policy
         make-config-from
         make-policy)

;; established connection facts, filled once the handshake opens
(struct conn-facts (version suite alpn server-name resumed? verified? peer-certs binding) #:mutable)

;; mbox: the current machine value. lock serializes the read path, wlock the
;; write path, and step-lock every step of the machine (a reader and a writer
;; thread would otherwise each step from the same machine value and lose the
;; other's record sequence number).
(struct dconn (mbox in out lock wlock step-lock
               role            ; 'client or 'server
               staged?         ; the handshake's own identity decision belongs to the caller
               [rbuf #:mutable] [read-closed? #:mutable] [write-closed? #:mutable]
               [policy #:mutable]   ; (info -> decision): the context's trust policy
               keylog          ; (string -> void) or #f
               on-session      ; (session -> void) or #f: cache a resumable session
               [facts #:mutable]
               [pending #:mutable]     ; staged: the tls-peer-identity being decided, or #f
               [decisions #:mutable]   ; count of in-connection decisions made so far
               [declined #:mutable]))  ; a renegotiation request the peer declined: the reason, or #f

;; map an exn:tls:verify / exn:fail into the alert to send on a rejection
(define (verify-failure-alert e)
  (define m (exn-message e))
  (cond
    [(regexp-match? #rx"revoked" m) 44]
    [(regexp-match? #rx"anchor|unknown_ca|chain" m) 48]
    [(regexp-match? #rx"expired|not yet valid" m) 45]
    [(regexp-match? #rx"hostname|name" m) 42]
    [else 42]))

;; =====================================================================
;; Config from a context hash (the mzssl layer passes its settings)
;; =====================================================================
;; `opts` is a hash with the keys the mzssl layer already builds for the old
;; engine; `role` is 'client or 'server. Returns a tls-config.
(define (make-config-from role opts)
  (define versions
    (let ([proto (hash-ref opts 'protocol 'auto)])
      (if (memq proto '(tls12 tls11 tls)) '(tls12) '(tls13 tls12))))
  (define keylog (hash-ref opts 'keylog #f))
  (cond
    [(eq? role 'client)
     (make-tls-config
      #:versions versions
      #:server-name (hash-ref opts 'host #f)
      #:alpn (hash-ref opts 'alpn '())
      #:suites13 (order SUITES13 (hash-ref opts 'suite-policy #f) 'tls13)
      #:suites12 (order SUITES12 (hash-ref opts 'suite-policy #f) 'tls12)
      #:identity (let ([k (hash-ref opts 'client-key #f)] [c (hash-ref opts 'client-cert-ders '())])
                   (and k (pair? c) (cons c k)))
      #:session (hash-ref opts 'offer-session #f)
      #:ocsp-request? (hash-ref opts 'check-revocation #f)
      #:keylog? (and keylog #t))]
    [else
     (make-tls-config
      #:versions versions
      #:alpn (hash-ref opts 'alpn '())
      #:alpn-required? (not (hash-ref opts 'alpn-allow-no-match? #t))
      #:suites13 (order SUITES13 (hash-ref opts 'suite-policy #f) 'tls13)
      #:suites12 (order SUITES12 (hash-ref opts 'suite-policy #f) 'tls12)
      #:identity (let ([k (hash-ref opts 'key #f)]) (and k (cons (hash-ref opts 'cert-ders '()) k)))
      #:sni-select (hash-ref opts 'sni-select #f)
      #:ticket-key (hash-ref opts 'ticket-key #f)
      #:ocsp-staple (hash-ref opts 'ocsp-staple #f)
      #:client-cert (cond [(hash-ref opts 'require-client-cert #f) 'require]
                          [(hash-ref opts 'request-client-cert #f) 'request]
                          [else #f])
      #:client-ca-names (hash-ref opts 'client-ca-names '())
      #:keylog? (and keylog #t))]))
;; order a default suite list by an ssl-set-ciphers! policy (a list of allowed
;; ids, or #f/'none); the policy is over both versions, so filter per version
(define (order defaults policy version)
  (cond [(not policy) defaults]
        [(eq? policy 'none) '()]
        [else (filter (lambda (s) (memv s policy)) defaults)]))

;; =====================================================================
;; The default trust policy (the library's peer-identity decision)
;; =====================================================================
;; `opts` carries the context's switches. `role` is ours. Returns an accept
;; or reject decision for a tls-peer-identity info. The accept's verified?
;; says whether the chain validated against the context's anchors, which is
;; computed whenever a chain was presented (so a context with roots loaded
;; but no verification switch still reports a verified peer, as the old
;; engine did); only when verification is switched on is a failure fatal.
(define ((make-policy role opts) info)
  (define certs (tls-peer-identity-peer-certs info))
  (define purpose (if (eq? role 'client) 'server 'client))
  ;; whether a validation failure on a presented certificate is fatal (the old
  ;; engine raised regardless of require vs request / verify vs try-verify).
  ;; Only a *missing* certificate is governed by "require".
  (define verify? (if (eq? role 'client)
                      (or (hash-ref opts 'verify? #f) (hash-ref opts 'try-verify? #f))
                      (or (hash-ref opts 'require-client-cert #f) (hash-ref opts 'request-client-cert #f))))
  (define require? (if (eq? role 'client) #f (hash-ref opts 'require-client-cert #f)))
  (define verify-hostname? (and (eq? role 'client) (hash-ref opts 'verify-hostname? #f)))
  (define anchors (hash-ref opts 'trust-anchors '()))
  (define host (hash-ref opts 'host #f))
  (let/ec reject
    (cond
      [(null? certs)
       (cond
         [(eq? role 'server) (if require? (reject (tls-reject 116 "client certificate required")) (tls-accept #f))]
         [(or verify? verify-hostname?) (reject (tls-reject 42 "peer sent no certificate"))]
         [else (tls-accept #f)])]
      [else
       ;; chain: a failure here is fatal when we verify at all
       (define chain-ok?
         (with-handlers ([exn:fail? (lambda (e)
                                      (if verify?
                                          (reject (tls-reject (verify-failure-alert e) (exn-message e)))
                                          #f))])
           (verify-chain certs anchors #:purpose purpose) #t))
       ;; hostname (client): a mismatch is always fatal when checking
       (when verify-hostname?
         (with-handlers ([exn:fail? (lambda (e) (reject (tls-reject 42 (exn-message e))))])
           (unless host (error "hostname not provided for verification"))
           (check-hostname (parse-certificate (car certs)) host)))
       ;; OCSP staple (client, revocation checking on): revoked is fatal, a
       ;; parse/other failure soft-fails (the stapled response is advisory)
       (when (and (eq? role 'client) (hash-ref opts 'check-revocation #f) (tls-peer-identity-ocsp-staple info))
         (define issuer (if (pair? (cdr certs)) (cadr certs) (car certs)))
         (when (eq? 'revoked (with-handlers ([exn:fail? (lambda (e) 'unknown)])
                               (verify-ocsp-staple (tls-peer-identity-ocsp-staple info) (car certs) issuer (current-seconds))))
           (reject (tls-reject 44 "peer certificate revoked (OCSP stapled response)"))))
       (tls-accept (and chain-ok? #t))])))

;; =====================================================================
;; Driving the machine
;; =====================================================================
;; one step: the input in, the output written, the events handled
(define (step! d input)
  (call-with-semaphore (dconn-step-lock d) (lambda () (step/unlocked! d input))))
(define (step/unlocked! d input)
  (define-values (m* out evs) (tls-step (unbox (dconn-mbox d)) input))
  (set-box! (dconn-mbox d) m*)
  (unless (zero? (bytes-length out)) (write-all! d out))
  (for ([e (in-list evs)]) (handle-event! d e)))

;; a step, then any identity decision the driver makes itself: every
;; decision of a non-staged connection, and the in-connection decisions
;; (after the facts exist) of a staged one
(define (feed! d input)
  (step! d input)
  (settle! d))
(define (settle! d)
  (let loop ()
    (define m (unbox (dconn-mbox d)))
    (when (and (eq? (machine-phase m) 'awaiting-decision)
               (or (not (dconn-staged? d)) (dconn-facts d)))
      (step! d (tls-input-decide (auto-decide d (machine-pending m))))
      (loop))))

;; the driver's decision on a peer identity: rule (a) for a renegotiated
;; chain on a client, then the policy; the facts follow an accepted
;; in-connection decision (a TLS 1.3 post-handshake authentication produces
;; no new established event)
(define (auto-decide d info)
  (define facts (dconn-facts d))
  (define decision
    (cond
      [(and (eq? (tls-peer-identity-when info) 'renegotiation) (eq? (dconn-role d) 'client) facts
            (not (equal? (tls-peer-identity-peer-certs info) (conn-facts-peer-certs facts))))
       (tls-reject 40 "renegotiation presented a different certificate chain")]
      [else ((dconn-policy d) info)]))
  (set-dconn-decisions! d (add1 (dconn-decisions d)))
  (when (and facts (tls-accept? decision))
    (set-conn-facts-peer-certs! facts (tls-peer-identity-peer-certs info))
    (set-conn-facts-verified?! facts (and (tls-accept-verified? decision) #t)))
  decision)

(define (handle-event! d e)
  (cond
    [(tls-app-data? e) (set-dconn-rbuf! d (bytes-append (dconn-rbuf d) (tls-app-data-bytes e)))]
    [(tls-established? e)
     (set-dconn-facts! d (conn-facts (tls-established-version e) (tls-established-suite e)
                                     (tls-established-alpn e) (tls-established-server-name e)
                                     (tls-established-resumed? e) (tls-established-verified? e)
                                     (tls-established-peer-certs e) (tls-established-binding e)))]
    [(tls-session-ticket? e) (when (dconn-on-session d) ((dconn-on-session d) (tls-session-ticket-session e)))]
    [(tls-peer-closed? e) (set-dconn-read-closed?! d #t)]
    [(tls-keylog? e) (when (dconn-keylog d) ((dconn-keylog d) (tls-keylog-line e)))]
    [(tls-fatal? e)
     ;; a fatal alert ends the connection; the machine is now closed. Surface
     ;; it as an exn:tls so the caller's network-retry logic applies. The write
     ;; direction is left as is: a later write becomes a silent no-op (the old
     ;; engine left the port writable after a fatal alert).
     (set-dconn-read-closed?! d #t)
     (raise (tls-alert (tls-fatal-alert e) (tls-fatal-message e)))]
    [(tls-renegotiation-declined? e) (set-dconn-declined! d (tls-renegotiation-declined-reason e))]
    [(tls-key-updated? e) (void)]
    [else (void)]))

;; write all bytes to the transport without deadlocking when the peer is also
;; writing into a full transport: when the transport cannot take more, wait
;; for it to drain OR for input, and in the latter case read what is there and
;; feed it to the machine (buffering app data), exactly as the old record
;; layer's write-draining did.
(define (write-all! d bs)
  (define out (dconn-out d))
  (define in (dconn-in d))
  (define len (bytes-length bs))
  (let loop ([off 0] [drain? #t])
    (when (< off len)
      (define n (with-transport-errors (write-bytes-avail* bs out off len)))
      (cond
        [(and n (> n 0)) (loop (+ n off) drain?)]
        [(not drain?) (sync out) (loop off #f)]
        [else
         (define which (sync (handle-evt out (lambda (_) 'out)) (handle-evt in (lambda (_) 'in))))
         (cond
           [(eq? which 'out) (loop off #t)]
           [else
            ;; input is ready: pull what is there and feed the machine (it may
            ;; buffer app data, or close); never block
            (define tmp (make-bytes 16384))
            (define g (with-transport-errors (read-bytes-avail!* tmp in)))
            (cond
              [(eof-object? g) (loop off #f)]        ; transport closed for reading; only wait on out now
              [(and (exact-integer? g) (> g 0))
               ;; feed without re-entering write-all! for the machine's output:
               ;; during a flight the peer is not expecting our reply yet, so any
               ;; machine output here is small; write it inline
               (feed-no-reentrant! d (subbytes tmp 0 g))
               (loop off #t)]
              [else (loop off #t)])])]))))

;; feed bytes to the machine while already inside write-all! (the step lock
;; is held): process events, and write any produced bytes with a plain
;; blocking write (small control records only; avoids unbounded recursion
;; into write-all!). A decision point reached here waits for settle!.
(define (feed-no-reentrant! d bs)
  (define-values (m* out evs) (tls-step (unbox (dconn-mbox d)) (tls-input-bytes bs)))
  (set-box! (dconn-mbox d) m*)
  (unless (zero? (bytes-length out)) (with-transport-errors (write-bytes out (dconn-out d)) (flush-output (dconn-out d))))
  (for ([e (in-list evs)]) (handle-event! d e)))
(define (feed-bytes! d bs) (feed! d (tls-input-bytes bs)))

;; one blocking read from the transport into the machine
(define (read-some! d eof-message)
  (define tmp (make-bytes 16384))
  (define g (with-transport-errors (read-bytes-avail! tmp (dconn-in d))))
  (when (eof-object? g) (raise (tls-error eof-message)))
  (feed-bytes! d (subbytes tmp 0 g)))

;; run the handshake to the open connection (non-staged) or to the decision
;; point (staged); blocking reads from the transport
(define (drive-handshake! d)
  (feed! d (tls-input-bytes #""))      ; emit the first flight (client) / start (server)
  (let loop ()
    (define m (unbox (dconn-mbox d)))
    (case (machine-phase m)
      [(open) (void)]
      [(closed) (raise (tls-error "the connection closed during the handshake"))]
      [(awaiting-decision) (set-dconn-pending! d (machine-pending m))]   ; staged: stop here
      [else
       (read-some! d "unexpected EOF from peer during the handshake")
       (loop)])))

;; =====================================================================
;; Public construction
;; =====================================================================
(define (driver-connect in out opts #:staged? [staged? #f])
  (make-dconn 'client in out opts staged?))
(define (driver-accept in out opts #:staged? [staged? #f])
  (make-dconn 'server in out opts staged?))

(define (make-dconn role in out opts staged?)
  (define config (make-config-from role opts))
  (define m (if (eq? role 'client) (make-tls-client config) (make-tls-server config)))
  (define keylog (hash-ref opts 'keylog #f))
  (define d (dconn (box m) in out (make-semaphore 1) (make-semaphore 1) (make-semaphore 1)
                   role staged?
                   #"" #f #f
                   (make-policy role opts)
                   keylog
                   (make-session-sink role opts)
                   #f #f 0 #f))
  (drive-handshake! d)
  d)

;; cache a resumable session for a later connect/accept to this host/context
(define (make-session-sink role opts)
  (define sink (hash-ref opts 'session-sink #f))
  (and sink (lambda (s) (sink s))))

;; =====================================================================
;; Reads and writes (what the port layer calls)
;; =====================================================================
;; A make-input-port read step: a byte count (progress), eof, or an evt whose
;; result is 0 (no bytes yet; sync and retry). Never blocks.
(define (dconn-read-in! d bstr)
  (call-with-semaphore
   (dconn-lock d)
   (lambda ()
     (let loop ()
       (cond
         [(positive? (bytes-length (dconn-rbuf d)))
          (define buf (dconn-rbuf d))
          (define take (min (bytes-length bstr) (bytes-length buf)))
          (bytes-copy! bstr 0 buf 0 take)
          (set-dconn-rbuf! d (subbytes buf take))
          take]
         [(dconn-read-closed? d) eof]
         [else
          (define tmp (make-bytes 16384))
          (define g (with-transport-errors (read-bytes-avail!* tmp (dconn-in d))))
          (cond
            [(eof-object? g) (set-dconn-read-closed?! d #t) eof]
            [(and (exact-integer? g) (> g 0))
             (feed-connection! d (subbytes tmp 0 g))
             (loop)]
            [else (wrap-evt (dconn-in d) (lambda (_) 0))])])))))

;; feed transport bytes to an open connection: app data accumulates in rbuf,
;; a peer close sets read-closed?, a fatal alert raises, KeyUpdate replies,
;; and a TLS 1.2 server's HelloRequest starts a renegotiation whose identity
;; decision settle! makes -- all inside the machine
(define (feed-connection! d bs) (feed! d (tls-input-bytes bs)))

(define (dconn-write-bytes d bs)
  (cond
    [(machine-closed? d) (bytes-length bs)]   ; a fatal alert fired; writes go nowhere but do not raise
    [(dconn-write-closed? d) (raise (tls-error "write after the TLS write direction was closed"))]
    [else (call-with-semaphore (dconn-wlock d) (lambda () (feed! d (tls-input-send bs))))
          (bytes-length bs)]))

(define (dconn-close-notify d)
  (unless (dconn-write-closed? d)
    (set-dconn-write-closed?! d #t)
    (unless (or (dconn-read-closed? d) (machine-closed? d))
      (call-with-semaphore (dconn-wlock d) (lambda () (feed! d (tls-input-close)))))))

(define (dconn-abandon-write! d) (set-dconn-write-closed?! d #t))
(define (machine-closed? d) (eq? (machine-phase (unbox (dconn-mbox d))) 'closed))

(define (dconn-request-key-update d)
  (call-with-semaphore (dconn-wlock d) (lambda () (feed! d (tls-input-key-update #t))))
  (void))

;; ssl-set-verify! / ssl-try-verify! on an established connection: TLS 1.3
;; post-handshake authentication, or a TLS 1.2 renegotiation that asks for
;; the client's certificate (RFC 5746). Reads the transport until the
;; client's answer has been decided by the policy for this request (require?
;; and the given anchors) and the connection is open again; a peer that
;; declines, or the connection closing, raises.
(define (dconn-request-client-auth! d require? anchors)
  (call-with-semaphore
   (dconn-lock d)
   (lambda ()
     (define policy (dconn-policy d))
     (define decisions (dconn-decisions d))
     (set-dconn-declined! d #f)
     (dynamic-wind
      (lambda () (set-dconn-policy! d (make-policy 'server (hasheq 'require-client-cert require? 'request-client-cert #t 'trust-anchors anchors))))
      (lambda ()
        (feed! d (tls-input-request-client-auth require?))
        (let loop ()
          (define m (unbox (dconn-mbox d)))
          (cond
            [(dconn-declined d)
             => (lambda (why)
                  (raise (tls-error (if (eq? why 'insecure-peer)
                                        "the client did not negotiate secure renegotiation (RFC 5746)"
                                        "the client declined to renegotiate"))))]
            [(eq? (machine-phase m) 'closed) (raise (tls-error "the connection closed during client authentication"))]
            [(and (> (dconn-decisions d) decisions) (eq? (machine-phase m) 'open)) (void)]
            [else
             (read-some! d "connection closed before the peer authenticated")
             (loop)])))
      (lambda () (set-dconn-policy! d policy))))))

;; =====================================================================
;; Accessors
;; =====================================================================
(define (dconn-alpn d) (and (dconn-facts d) (conn-facts-alpn (dconn-facts d))))
(define (dconn-protocol d) (and (dconn-facts d) (conn-facts-version (dconn-facts d))))
(define (dconn-peer-certs d) (if (dconn-facts d) (conn-facts-peer-certs (dconn-facts d)) '()))
(define (dconn-verified? d) (and (dconn-facts d) (conn-facts-verified? (dconn-facts d)) #t))

;; RFC 5929 channel bindings from the established facts' tls-binding
(define (dconn-channel-binding d kind)
  (define b (and (dconn-facts d) (conn-facts-binding (dconn-facts d))))
  (unless b (raise (tls-error "channel binding unavailable")))
  (case kind
    [(tls-exporter)
     (define em (tls-binding-exporter-master b))
     (unless em (raise (tls-error "tls-exporter channel binding unavailable (TLS 1.2)")))
     (ks13-exporter (tls-binding-alg b) em #"EXPORTER-Channel-Binding" #"" 32)]
    [(tls-unique)
     (define u (tls-binding-tls-unique b))
     (unless u (raise (tls-error "tls-unique channel binding unavailable (TLS 1.3 uses tls-exporter)")))
     u]
    [(tls-server-end-point)
     (define der (tls-binding-server-cert-der b))
     (unless der (raise (tls-error "no server certificate for tls-server-end-point")))
     (digest (server-end-point-digest der) der)]
    [else (raise (tls-error (format "unsupported channel binding ~a" kind)))]))

;; RFC 5929 §4.1: hash the leaf with its own signature hash; MD5/SHA-1/unknown -> SHA-256
(define (server-end-point-digest der)
  (define-values (tbs sig-alg sig-digest sig) (cert-signature-inputs (parse-certificate der)))
  (case sig-digest [(md5 sha1 #f) SHA256] [(sha256) SHA256] [(sha384) SHA384] [(sha512) SHA512] [else SHA256]))

;; =====================================================================
;; Staged
;; =====================================================================
(define (dconn-staged-pending? d) (and (dconn-pending d) #t))
(define (dconn-staged-info d) (dconn-pending d))
;; continue the handshake with the caller's verdict, driving to open
(define (dconn-staged-continue! d verified?)
  (unless (dconn-pending d) (raise (tls-error "no staged decision is pending")))
  (set-dconn-pending! d #f)
  (feed! d (tls-input-decide (tls-accept (and verified? #t))))
  (drive-open! d))
;; end the handshake with a fatal alert; the machine's own report of the
;; alert it sent is not an error to the caller who asked for it
(define (dconn-staged-abort! d alert message)
  (unless (dconn-pending d) (raise (tls-error "no staged decision is pending")))
  (set-dconn-pending! d #f)
  (with-handlers ([exn:tls? void])
    (feed! d (tls-input-decide (tls-reject alert message)))))
;; after a staged continue, run to the open connection
(define (drive-open! d)
  (let loop ()
    (define m (unbox (dconn-mbox d)))
    (case (machine-phase m)
      [(open) (void)]
      [(closed) (raise (tls-error "the connection closed during the handshake"))]
      [else
       (read-some! d "unexpected EOF from peer during the handshake")
       (loop)])))
