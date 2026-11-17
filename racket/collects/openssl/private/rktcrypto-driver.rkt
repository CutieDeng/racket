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
;; connection already accepted (rule (a)), and then the connection's own
;; verdict on that chain stands; a server's request for a client certificate
;; is decided by the context's policy for that request.
;;
;; Ordering invariants: bytes are taken from the transport and fed to the
;; machine in one critical section (step-lock), so two threads cannot
;; reorder the record stream; and bytes the machine produces while an
;; earlier write is still pending are appended behind it, so records leave
;; in sequence-number order. No transport write blocks under step-lock.

(require racket/port
         "tls/machine.rkt"
         (only-in "tls/keysched.rkt" SUITES13 SUITES12 ks13-exporter)
         (only-in "rktcrypto-ffi.rkt" SHA256 SHA384 SHA512 digest)
         "rktcrypto-errors.rkt"
         "rktcrypto-verify.rkt"
         "rktcrypto-x509.rkt"
         "rktcrypto-ocsp.rkt")

(provide driver-connect
         driver-accept
         (struct-out dconn)
         dconn-read-in!
         dconn-write-bytes
         dconn-flush!
         dconn-close-notify
         dconn-abandon-write!
         dconn-channel-binding
         dconn-request-key-update
         dconn-request-client-auth!
         dconn-alpn dconn-protocol dconn-peer-certs dconn-verified? dconn-verify-result
         ;; staged
         dconn-staged-pending?
         dconn-staged-info
         dconn-staged-continue!
         dconn-staged-abort!
         ;; config construction and the trust policy
         make-config-from
         make-policy)

;; established connection facts, filled once the handshake opens. result is
;; #f (no peer certificate) or a box for the path-validation result of
;; peer-certs (peer-path-result): until someone asks for it, the box holds a
;; vector #(certs anchors purpose seconds) of what to compute it from (see
;; dconn-verify-result). A resumed session shares the box of the handshake
;; that authenticated the chain.
(struct conn-facts (version suite alpn server-name resumed? verified? peer-certs binding result) #:mutable)

;; mbox: the current machine value. lock serializes the read path, wlock the
;; write path, and step-lock every step of the machine together with the
;; transport read that feeds it (a reader and a writer thread would otherwise
;; step from the same machine value, or feed later bytes first).
(struct dconn (mbox in out lock wlock step-lock
               auth-lock       ; serializes dconn-request-client-auth! calls
               wake            ; semaphore posted when rbuf grows or the read direction ends (by any thread)
               ;; a semaphore replaced and posted after every step: a thread waiting
               ;; for the machine to reach some phase reads it before looking at
               ;; the machine, then waits on its peek evt together with the
               ;; transport, so a step another thread makes meanwhile wakes it
               [stepped #:mutable]
               [pbuf #:mutable] ; the buffer transport reads land in (used only under step-lock); grows with the traffic
               role            ; 'client or 'server
               staged?         ; the handshake's own identity decision belongs to the caller
               ;; received application data, a queue of chunks: rfront oldest first
               ;; (consumed from rhead-off into its first chunk), rback newest first
               [rfront #:mutable] [rback #:mutable] [rhead-off #:mutable]
               [read-closed? #:mutable] [write-closed? #:mutable]
               [policy #:mutable]   ; (info -> decision): the context's trust policy
               [anchors #:mutable]  ; the trust anchors that policy validates a chain against
               results         ; the context's result cache ((purpose . certs) -> box, see pending-result), or #f
               keylog          ; (string -> void) or #f
               on-session      ; (session -> void) or #f: cache a resumable session
               [facts #:mutable]
               [pending #:mutable]     ; staged: the tls-peer-identity being decided, or #f
               [decisions #:mutable]   ; count of in-connection decisions made so far
               [declined #:mutable]    ; a renegotiation request the peer declined: the reason, or #f
               [fatal #:mutable]       ; the exn:tls of the fatal alert that ended the connection, or #f
               [pending-out #:mutable]     ; record bytes a non-blocking write could not place yet, or #f
               [nonblock? #:mutable])) ; the current step's output must not wait for the transport

;; ---- the received-data queue ----
(define PULL-MIN 4096)
(define PULL-MAX 65536)
;; the pull buffer, grown after a read that filled it: a handshake stays
;; small, bulk traffic reaches 64 KiB reads
(define (pull-buffer d)
  (dconn-pbuf d))
(define (note-pull! d tmp g)
  (when (and (= g (bytes-length tmp)) (< g PULL-MAX))
    (set-dconn-pbuf! d (make-bytes (min PULL-MAX (* 4 g))))))
(define (rbuf-has? d) (or (pair? (dconn-rfront d)) (pair? (dconn-rback d))))
(define (rbuf-push! d bs)
  (unless (zero? (bytes-length bs))
    (set-dconn-rback! d (cons bs (dconn-rback d)))))
;; copy as much queued data as fits into bstr; -> the count
(define (rbuf-take! d bstr)
  (let loop ([pos 0])
    (cond
      [(= pos (bytes-length bstr)) pos]
      [(null? (dconn-rfront d))
       (cond
         [(null? (dconn-rback d)) pos]
         [else (set-dconn-rfront! d (reverse (dconn-rback d))) (set-dconn-rback! d '()) (set-dconn-rhead-off! d 0) (loop pos)])]
      [else
       (define head (car (dconn-rfront d)))
       (define off (dconn-rhead-off d))
       (define n (min (- (bytes-length bstr) pos) (- (bytes-length head) off)))
       (bytes-copy! bstr pos head off (+ off n))
       (cond
         [(= (+ off n) (bytes-length head)) (set-dconn-rfront! d (cdr (dconn-rfront d))) (set-dconn-rhead-off! d 0)]
         [else (set-dconn-rhead-off! d (+ off n))])
       (loop (+ pos n))])))

;; hold `sema` around `body`: released on return or escape; the wait is not
;; breakable, so a break cannot leave the lock taken (call-with-semaphore
;; does the same with a continuation barrier, at ~2 KB of allocation a call)
(define-syntax-rule (with-lock sema body ...)
  (let ([s sema])
    (dynamic-wind (lambda () (parameterize-break #f (semaphore-wait s)))
                  (lambda () body ...)
                  (lambda () (semaphore-post s)))))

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
  (define cache (hash-ref opts 'verify-cache #f))
  (let/ec reject
    (cond
      [(null? certs)
       (cond
         [(eq? role 'server) (if require? (reject (tls-reject 116 "client certificate required")) (tls-accept #f))]
         [(or verify? verify-hostname?) (reject (tls-reject 42 "peer sent no certificate"))]
         [else (tls-accept #f)])]
      [else
       ;; chain: a failure here is fatal when we verify at all
       (define outcome (validate-chain cache certs anchors purpose))   ; #t, or (cons alert message)
       (define chain-ok?
         (cond
           [(eq? outcome #t) #t]
           [verify? (reject (tls-reject (car outcome) (cdr outcome)))]
           [else #f]))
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

;; verify-chain's verdict for a chain against anchors: #t or (cons alert
;; message). The context's cache (anchors -> ((purpose . certs) -> (expiry
;; . verdict))) spares a resumed or repeated connection the path validation
;; for a minute, within which a certificate's validity period is the same
;; question; a change of anchors is a different key. A per-anchors table
;; holds at most VERDICT-CACHE-SIZE chains: beyond that the expired entries
;; go, then the whole table (a context talking to many hosts must not keep
;; every chain it ever saw).
(define VERDICT-TTL-MS 60000.0)
(define VERDICT-CACHE-SIZE 64)
(define (validate-chain cache certs anchors purpose)
  (define (compute)
    (with-handlers ([exn:fail? (lambda (e) (cons (verify-failure-alert e) (exn-message e)))])
      (verify-chain certs anchors #:purpose purpose) #t))
  (cond
    [(not cache) (compute)]
    [else
     (define per-anchors (hash-ref! cache anchors make-hash))
     (define key (cons purpose certs))
     (define now (current-inexact-milliseconds))
     (define hit (hash-ref per-anchors key #f))
     (cond
       [(and hit (< now (car hit))) (cdr hit)]
       [else
        (define v (compute))
        (when (>= (hash-count per-anchors) VERDICT-CACHE-SIZE)
          (for ([(k e) (in-hash per-anchors)] #:when (>= now (car e))) (hash-remove! per-anchors k))
          (when (>= (hash-count per-anchors) VERDICT-CACHE-SIZE) (hash-clear! per-anchors)))
        (hash-set! per-anchors key (cons (+ now VERDICT-TTL-MS) v))
        v])]))

;; =====================================================================
;; Driving the machine
;; =====================================================================
;; one step: the input in, the output written, the events handled
(define (step! d input)
  (with-lock (dconn-step-lock d) (let () (step/unlocked! d input))))
(define (step/unlocked! d input)
  (define-values (m* out evs) (tls-step (unbox (dconn-mbox d)) input))
  (set-box! (dconn-mbox d) m*)
  (let ([s (dconn-stepped d)])
    (set-dconn-stepped! d (make-semaphore 0))
    (semaphore-post s))
  (unless (zero? (bytes-length out)) (write-all! d out))
  (for ([e (in-list evs)]) (handle-event! d e)))

;; a step, then any identity decision the driver makes itself: every
;; decision of a non-staged connection, and the in-connection decisions
;; (after the facts exist) of a staged one. The check and the deciding step
;; are one critical section: a reader thread and a writer thread can both
;; reach settle!, and only one of them may answer a decision point.
(define (feed! d input)
  (step! d input)
  (settle! d))
(define (settle! d)
  (let loop ()
    (define decided?
      (with-lock (dconn-step-lock d)
        (define m (unbox (dconn-mbox d)))
        (cond
          [(and (eq? (machine-phase m) 'awaiting-decision)
                (or (not (dconn-staged? d)) (dconn-facts d)))
           (step/unlocked! d (tls-input-decide (auto-decide d (machine-pending m))))
           #t]
          [else #f])))
    (when decided? (loop))))

;; the driver's decision on a peer identity. A chain a renegotiating server
;; presents to a client must be the one the connection accepted (rule (a)),
;; and then the connection's verdict on it stands -- the caller's, on a
;; staged connection. Everything else is the policy's (the context's, or the
;; one installed for a client-authentication request). The facts follow an
;; accepted in-connection decision (a TLS 1.3 post-handshake authentication
;; produces no new established event).
(define (auto-decide d info)
  (define facts (dconn-facts d))
  (define decision
    (cond
      [(and (eq? (tls-peer-identity-when info) 'renegotiation) (eq? (dconn-role d) 'client) facts)
       (if (equal? (tls-peer-identity-peer-certs info) (conn-facts-peer-certs facts))
           (tls-accept (and (conn-facts-verified? facts) #t))
           (tls-reject 40 "renegotiation presented a different certificate chain"))]
      [else ((dconn-policy d) info)]))
  (set-dconn-decisions! d (add1 (dconn-decisions d)))
  (when (and facts (tls-accept? decision))
    ;; a chain the policy accepted now gets a result as of now, against the
    ;; anchors of this decision, also when it is the chain already recorded;
    ;; under rule (a) the connection's own result stands with its verdict
    (unless (and (eq? (tls-peer-identity-when info) 'renegotiation) (eq? (dconn-role d) 'client))
      (set-conn-facts-result! facts (pending-result d (tls-peer-identity-peer-certs info) #f)))
    (set-conn-facts-peer-certs! facts (tls-peer-identity-peer-certs info))
    (set-conn-facts-verified?! facts (and (tls-accept-verified? decision) #t)))
  decision)

;; The box for the path-validation result of `certs` (#f for no
;; certificates). A handshake that authenticated the chain gets a new box
;; with what dconn-verify-result computes the result from -- the anchors in
;; force and the time now, so the result is the same whenever it is asked
;; for -- and leaves it in the context's cache. A resumed session, which
;; exchanges no certificates, takes the box its chain has there: the
;; original handshake's result, the same object -- or, when a later
;; handshake on the context authenticated the same chain again, that one's
;; (the cache is keyed by the chain; the session does not carry the
;; result). The cache holds at most RESULT-CACHE-SIZE chains and is emptied
;; beyond that; a resumed session whose chain is gone (or whose context has
;; no cache) gets a result as of the resumed handshake. The cache is a box
;; with an immutable table, updated by compare-and-swap: connections of a
;; context run in any threads, and a thread killed in the middle leaves
;; nothing locked.
(define RESULT-CACHE-SIZE 64)
(define (pending-result d certs resumed?)
  (cond
    [(null? certs) #f]
    [else
     (define purpose (if (eq? (dconn-role d) 'client) 'server 'client))
     (define cache (dconn-results d))
     (define key (cons purpose certs))
     (define (fresh) (box (vector certs (dconn-anchors d) purpose (current-seconds))))
     (cond
       [(not cache) (fresh)]
       [(and resumed? (hash-ref (unbox cache) key #f)) => values]
       [else
        (define b (fresh))
        (let loop ()
          (define t (unbox cache))
          (define t* (hash-set (if (>= (hash-count t) RESULT-CACHE-SIZE) (hash) t) key b))
          (unless (box-cas! cache t t*) (loop)))
        b])]))

(define (handle-event! d e)
  (cond
    [(tls-app-data? e)
     (rbuf-push! d (tls-app-data-bytes e))
     (semaphore-post (dconn-wake d))]
    [(tls-established? e)
     (set-dconn-facts! d (conn-facts (tls-established-version e) (tls-established-suite e)
                                     (tls-established-alpn e) (tls-established-server-name e)
                                     (tls-established-resumed? e) (tls-established-verified? e)
                                     (tls-established-peer-certs e) (tls-established-binding e)
                                     (pending-result d (tls-established-peer-certs e) (tls-established-resumed? e))))]
    [(tls-session-ticket? e) (when (dconn-on-session d) ((dconn-on-session d) (tls-session-ticket-session e)))]
    [(tls-peer-closed? e) (set-dconn-read-closed?! d #t) (semaphore-post (dconn-wake d))]
    [(tls-keylog? e) (when (dconn-keylog d) ((dconn-keylog d) (tls-keylog-line e)))]
    [(tls-fatal? e)
     ;; a fatal alert ends the connection; the machine is now closed. Surface
     ;; it as an exn:tls so the caller's network-retry logic applies. The write
     ;; direction is left as is: a later write becomes a silent no-op (the old
     ;; engine left the port writable after a fatal alert).
     (set-dconn-read-closed?! d #t)
     (define x (tls-alert (tls-fatal-alert e) (tls-fatal-message e)))
     (set-dconn-fatal! d x)
     (semaphore-post (dconn-wake d))
     (raise x)]
    [(tls-renegotiation-declined? e) (set-dconn-declined! d (tls-renegotiation-declined-reason e))]
    [(tls-key-updated? e) (void)]
    [else (void)]))

;; Write all bytes to the transport (called under step-lock) without
;; deadlocking when the peer is also writing into a full transport: when the
;; transport cannot take more, wait for it to drain OR for input, and in the
;; latter case take what is there and feed it to the machine (buffering app
;; data, answering control messages), as the old record layer's
;; write-draining did. Bytes the machine produces during such a drain are
;; appended behind the bytes still pending, so records leave in
;; sequence-number order, and nothing here blocks on a write.
(define (write-all! d bs0)
  (define out (dconn-out d))
  (define in (dconn-in d))
  ;; what an earlier non-blocking write left behind goes first (record order)
  (define bs (let ([p (dconn-pending-out d)]) (if p (begin (set-dconn-pending-out! d #f) (bytes-append p bs0)) bs0)))
  (let loop ([bs bs] [off 0] [drain? #t])
    (define len (bytes-length bs))
    (when (< off len)
      (define n (with-transport-errors (write-bytes-avail* bs out off len)))
      (cond
        [(and n (> n 0)) (loop bs (+ n off) drain?)]
        ;; a non-blocking caller: keep the rest for the next write or flush
        [(dconn-nonblock? d) (set-dconn-pending-out! d (subbytes bs off))]
        [(not drain?) (sync out) (loop bs off #f)]
        [else
         (define which (sync (handle-evt out (lambda (_) 'out)) (handle-evt in (lambda (_) 'in))))
         (cond
           [(eq? which 'out) (loop bs off #t)]
           [else
            (define tmp (pull-buffer d))
            (define g (with-transport-errors (read-bytes-avail!* tmp in)))
            (cond
              [(eof-object? g) (loop bs off #f)]        ; transport closed for reading; only wait on out now
              [(and (exact-integer? g) (> g 0))
               (note-pull! d tmp g)
               (define-values (m* more evs) (tls-step (unbox (dconn-mbox d)) (tls-input-bytes (subbytes tmp 0 g))))
               (set-box! (dconn-mbox d) m*)
               (define pending (if (zero? (bytes-length more)) bs (bytes-append (subbytes bs off) more)))
               (define pending-off (if (zero? (bytes-length more)) off 0))
               (for ([e (in-list evs)]) (handle-event! d e))
               (loop pending pending-off #t)]
              [else (loop bs off #t)])])]))))

;; Take what the transport has (never blocking) and feed it to the machine,
;; in one critical section: -> 'progress, 'none or 'eof. The decision the
;; driver may then owe is made outside the lock (settle!).
(define (pull! d)
  (begin0 (with-lock (dconn-step-lock d) (let () (pull/unlocked! d)))
    (settle! d)))
(define (pull/unlocked! d)
  (define tmp (pull-buffer d))
  (define g (with-transport-errors (read-bytes-avail!* tmp (dconn-in d))))
  (cond
    [(eof-object? g) 'eof]
    [(and (exact-integer? g) (> g 0)) (note-pull! d tmp g) (step/unlocked! d (tls-input-bytes (subbytes tmp 0 g))) 'progress]
    [else 'none]))

;; Wait until `ready?` holds, feeding transport input meanwhile. Another
;; thread may take and feed the very bytes this one waits for (a reader
;; thread while a client renegotiates, a reader or writer while a server's
;; request waits for the client's answer), so the wait also ends when any
;; thread has stepped the machine. A peer that closed its TLS write direction
;; (close_notify) or the transport ends the wait with an error.
(define (wait-until! d ready? eof-message)
  (let loop ()
    (define stepped (dconn-stepped d))       ; before looking at the machine
    (unless (ready?)
      (when (dconn-read-closed? d) (raise (tls-error eof-message)))
      (sync (dconn-in d) (semaphore-peek-evt stepped))
      (when (eq? (pull! d) 'eof) (raise (tls-error eof-message)))
      (loop))))

;; run the handshake to the open connection (non-staged) or to the decision
;; point (staged); blocking reads from the transport
(define (drive-handshake! d)
  (feed! d (tls-input-bytes #""))      ; emit the first flight (client) / start (server)
  (wait-until! d (lambda () (memq (machine-phase (unbox (dconn-mbox d))) '(open closed awaiting-decision)))
               "unexpected EOF from peer during the handshake")
  (define m (unbox (dconn-mbox d)))
  (case (machine-phase m)
    [(closed) (raise (tls-error "the connection closed during the handshake"))]
    [(awaiting-decision) (set-dconn-pending! d (machine-pending m))]   ; staged: stop here
    [else (void)]))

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
  (define d (dconn (box m) in out (make-semaphore 1) (make-semaphore 1) (make-semaphore 1) (make-semaphore 1)
                   (make-semaphore 0) (make-semaphore 0)
                   (make-bytes PULL-MIN)
                   role staged?
                   '() '() 0 #f #f
                   (make-policy role opts)
                   (hash-ref opts 'trust-anchors '())
                   (hash-ref opts 'result-cache #f)
                   keylog
                   (make-session-sink role opts)
                   #f #f 0 #f #f #f #f))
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
;; result is 0 (no bytes yet; sync and retry). Never blocks. Another thread
;; (a writer draining input, a client-authentication request) may feed the
;; machine and fill rbuf meanwhile, so the evt also wakes on `wake`; stale
;; posts are cleared first, after which a post means news.
(define (dconn-read-in! d bstr)
  (with-lock (dconn-lock d) (let ()
     ;; after a fatal alert every reader sees the error, not only the thread
     ;; that happened to process the alert record
     (define (closed) (if (dconn-fatal d) (raise (dconn-fatal d)) eof))
     (let loop ()
       (cond
         [(rbuf-has? d) (rbuf-take! d bstr)]
         [(dconn-read-closed? d) (closed)]
         [else
          (let drain () (when (semaphore-try-wait? (dconn-wake d)) (drain)))
          (cond
            [(rbuf-has? d) (rbuf-take! d bstr)]
            [(dconn-read-closed? d) (closed)]
            [else
             ;; transport bytes fed to the open connection: app data accumulates
             ;; in rbuf, a peer close sets read-closed?, a fatal alert raises,
             ;; KeyUpdate replies, and a TLS 1.2 server's HelloRequest starts a
             ;; renegotiation whose identity decision settle! makes
             (case (pull! d)
               [(eof) (set-dconn-read-closed?! d #t) eof]
               [(progress) (loop)]
               [else (choice-evt (wrap-evt (dconn-in d) (lambda (_) 0))
                                 (wrap-evt (dconn-wake d) (lambda (_) 0)))])])])))))

;; -> the byte count, or (when block? is #f and the write would block) an
;; evt in the sense of a custom port's write procedure: ready when the
;; transport can take more or, during a renegotiation, when input arrived,
;; and yielding #f so that the caller retries
(define (dconn-write-bytes d bs #:block? [block? #t])
  (define (retry-after evt) (wrap-evt evt (lambda (_) #f)))
  (define stepped (dconn-stepped d))
  (cond
    [(machine-closed? d) (bytes-length bs)]   ; a fatal alert fired; writes go nowhere but do not raise
    [(dconn-write-closed? d) (raise (tls-error "write after the TLS write direction was closed"))]
    ;; a client answering a HelloRequest: the handshake must finish first; a
    ;; non-blocking caller gets to wait for the peer's next flight, or for
    ;; another thread's step, instead
    [(and (not block?) (not (eq? (machine-phase (unbox (dconn-mbox d))) 'open))
          (begin (pull! d) (not (eq? (machine-phase (unbox (dconn-mbox d))) 'open))))
     (retry-after (choice-evt (dconn-in d) (semaphore-peek-evt stepped)))]
    ;; leftovers of an earlier non-blocking write go before anything new; if
    ;; they still do not fit, wait for the transport
    [(and (not block?) (not (with-lock (dconn-wlock d) (dconn-flush/nonblock! d))))
     (retry-after (dconn-out d))]
    [(not block?)
     (with-lock (dconn-wlock d)
       (dynamic-wind (lambda () (set-dconn-nonblock?! d #t))
                     (lambda () (feed! d (tls-input-send bs)))
                     (lambda () (set-dconn-nonblock?! d #f))))
     (bytes-length bs)]
    [else
     (with-lock (dconn-wlock d) (let ()
        (feed! d (tls-input-send bs))
        ;; a client that answered a HelloRequest is renegotiating: the data was
        ;; queued, and nothing but a read would finish the handshake, so finish
        ;; it here (as SSL_write does) before returning
        (unless (memq (machine-phase (unbox (dconn-mbox d))) '(open closed))
          (drive-open! d))))
     (bytes-length bs)]))

;; push pending record bytes without waiting; -> #t when nothing is pending afterwards
(define (dconn-flush/nonblock! d)
  (with-lock (dconn-step-lock d)
    (define p (dconn-pending-out d))
    (cond
      [(not p) #t]
      [else
       (define n (with-transport-errors (write-bytes-avail* p (dconn-out d))))
       (cond
         [(and n (= n (bytes-length p))) (set-dconn-pending-out! d #f) #t]
         [(and n (> n 0)) (set-dconn-pending-out! d (subbytes p n)) #f]
         [else #f])])))
;; push pending record bytes, waiting as needed (a flush request on the port)
(define (dconn-flush! d)
  (with-lock (dconn-wlock d)
    (with-lock (dconn-step-lock d)
      (when (dconn-pending-out d) (write-all! d #"")))))

(define (dconn-close-notify d)
  (unless (dconn-write-closed? d)
    (set-dconn-write-closed?! d #t)
    (unless (or (dconn-read-closed? d) (machine-closed? d))
      (with-lock (dconn-wlock d) (let () (feed! d (tls-input-close)))))))

(define (dconn-abandon-write! d) (set-dconn-write-closed?! d #t))
(define (machine-closed? d) (eq? (machine-phase (unbox (dconn-mbox d))) 'closed))

(define (dconn-request-key-update d)
  (with-lock (dconn-wlock d) (let () (feed! d (tls-input-key-update #t))))
  (void))

;; ssl-set-verify! / ssl-try-verify! on an established connection: TLS 1.3
;; post-handshake authentication, or a TLS 1.2 renegotiation that asks for
;; the client's certificate (RFC 5746). Reads the transport until the
;; client's answer has been decided by the policy for this request (require?
;; and the given anchors) and the connection is open again; a peer that
;; declines, or the connection closing, raises.
(define (dconn-request-client-auth! d require? anchors)
  ;; only requests are serialized: other threads keep reading and writing
  ;; the port meanwhile (application data flows during a renegotiation), and
  ;; whichever thread feeds the client's answer decides it with this
  ;; request's policy
  (with-lock (dconn-auth-lock d) (let ()
     (define policy (dconn-policy d))
     (define own-anchors (dconn-anchors d))
     (define decisions (dconn-decisions d))
     (define (answered?)
       (or (dconn-declined d) (machine-closed? d)
           (and (> (dconn-decisions d) decisions) (eq? (machine-phase (unbox (dconn-mbox d))) 'open))))
     (set-dconn-declined! d #f)
     (dynamic-wind
      (lambda ()
        (set-dconn-policy! d (make-policy 'server (hasheq 'require-client-cert require? 'request-client-cert #t 'trust-anchors anchors)))
        (set-dconn-anchors! d anchors))
      (lambda ()
        (feed! d (tls-input-request-client-auth require?))
        (wait-until! d answered? "the peer closed the connection before authenticating")
        (cond
          [(dconn-declined d)
           => (lambda (why)
                (raise (tls-error (if (eq? why 'insecure-peer)
                                      "the client did not negotiate secure renegotiation (RFC 5746)"
                                      "the client declined to renegotiate"))))]
          [(machine-closed? d) (raise (tls-error "the connection closed during client authentication"))]
          [else (void)]))
      ;; under the step lock: a thread that is recording the answer (its
      ;; result reads the anchors) finishes with this request's anchors
      (lambda () (with-lock (dconn-step-lock d) (set-dconn-policy! d policy) (set-dconn-anchors! d own-anchors)))))))

;; =====================================================================
;; Accessors
;; =====================================================================
(define (dconn-alpn d) (and (dconn-facts d) (conn-facts-alpn (dconn-facts d))))
(define (dconn-protocol d) (and (dconn-facts d) (conn-facts-version (dconn-facts d))))
(define (dconn-peer-certs d) (if (dconn-facts d) (conn-facts-peer-certs (dconn-facts d)) '()))
(define (dconn-verified? d) (and (dconn-facts d) (conn-facts-verified? (dconn-facts d)) #t))
;; The path-validation result for the peer's chain, computed on first use
;; (a handshake does not pay for a report nobody reads) from the anchors
;; and the time recorded when the chain was accepted.
(define (dconn-verify-result d)
  (define b (and (dconn-facts d) (conn-facts-result (dconn-facts d))))
  (define r (and b (unbox b)))
  (cond
    [(vector? r)
     (define v (peer-path-result (vector-ref r 0) (vector-ref r 1) (vector-ref r 2) (vector-ref r 3)))
     ;; the first result stands, so every connection sharing the box
     ;; reports one object (box-cas! can fail spuriously: retry while the
     ;; box still holds the vector)
     (let loop ()
       (cond
         [(box-cas! b r v) v]
         [(eq? (unbox b) r) (loop)]
         [else (unbox b)]))]
    [else r]))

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
;; alert it sent is not an error to the caller who asked for it (a
;; transport failure while sending it still is)
(define (dconn-staged-abort! d alert message)
  (unless (dconn-pending d) (raise (tls-error "no staged decision is pending")))
  (set-dconn-pending! d #f)
  (with-handlers ([(lambda (e) (and (exn:tls? e) (eqv? (exn:tls-alert e) alert))) void])
    (feed! d (tls-input-decide (tls-reject alert message)))))
;; run a handshake in progress (after a staged continue, or a client's
;; renegotiation) to the open connection
(define (drive-open! d)
  (wait-until! d (lambda () (memq (machine-phase (unbox (dconn-mbox d))) '(open closed)))
               "unexpected EOF from peer during the handshake")
  (when (machine-closed? d) (raise (tls-error "the connection closed during the handshake"))))
