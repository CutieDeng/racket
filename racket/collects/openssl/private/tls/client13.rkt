#lang racket/base

;; The TLS 1.3 client handshake (RFC 8446 §2 and §4) as transitions over
;; the machine value. Each protocol state is a handler for the next
;; handshake message; a handler validates first and sends afterwards, so a
;; failure never follows bytes already produced in the same handler.
;;
;; The ClientHello is built in the extension order of the previous engine
;; so the two produce the same bytes from the same inputs. Differences from
;; the previous engine, each deliberate: the binder of a ClientHello sent
;; after a HelloRetryRequest covers message_hash || HRR || ClientHello2 (RFC
;; 8446 §4.2.11.2); the ServerHello's legacy_version, cipher suite (one we
;; offered) and selected ALPN protocol (one we offered) are checked; the
;; pre_shared_key extension is kept in ClientHello2 when the HRR's suite
;; has the PSK's hash.

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "crypto.rkt"
         "core.rkt"
         "conn13.rkt"
         "client12.rkt"
         "../rktcrypto-ffi.rkt")

(provide client13-start)

;; the client's handshake data
(struct hs13c (client-random session-id suites        ; what the ClientHello offers
               share-group priv                       ; the one key share and its private key
               psk-session psk-suite                  ; the offered session and its suite13, or #f
               hrr-suite                              ; the suite a HelloRetryRequest named, or #f
               suite ks resumed?                      ; after ServerHello
               alpn peer-certs staple cert-request    ; after EncryptedExtensions ...; cert-request: (cons context sigalgs) or #f
               ks-app)                                ; after server Finished: the schedule with application secrets
  #:transparent)

(define (offers? cfg v) (and (memq v (tls-config-versions cfg)) #t))

;; =====================================================================
;; ClientHello
;; =====================================================================
;; the configured session when it is one to offer as a PSK, or #f. A TLS 1.3
;; session is offered as a PSK; a TLS 1.2 one goes into the session_ticket
;; extension (build-client-hello) and is not a PSK. RFC 8446 §4.6.1: a
;; session is resumed only for the server name it was established with.
(define (offered-session cfg)
  (define s (tls-config-session cfg))
  (and (offers? cfg 'tls13) (tls-session13? s)
       (suite13-ref (tls-session13-suite s))
       (session-offerable? s)
       (equal? (tls-session13-server-name s) (tls-config-server-name cfg))
       s))

(define (build-client-hello m hs share-pub cookie)
  (define cfg (machine-cfg m))
  (define offer-12? (offers? cfg 'tls12))
  (define only-12? (not (offers? cfg 'tls13)))
  (define suites12 (tls-config-suites12 cfg))
  (define dhe-offered? (and offer-12? (ormap (lambda (s) (let ([x (suite12-ref s)]) (and x (suite12-dhe? x)))) suites12)))
  ;; the RFC 7919 groups only for the TLS 1.2 DHE suites, listed last so a
  ;; TLS 1.3 server keeps preferring a group with a key share
  (define advertised-groups
    (append (tls-config-groups cfg)
            (if dhe-offered? (list GROUP-FFDHE2048 GROUP-FFDHE3072 GROUP-FFDHE4096) '())))
  (define session (hs13c-psk-session hs))
  ;; After a HelloRetryRequest everything but the key share, the cookie and
  ;; the PSK must be as in the first ClientHello (RFC 8446 §4.1.2): what
  ;; depends on the session follows the one offered first, also when its PSK
  ;; is dropped because the retry named a suite with another hash
  (define exts
    (append
     (list (make-ext-supported-versions/client
            (cond [only-12? (list VERSION-TLS12)]
                  [offer-12? (list VERSION-TLS13 VERSION-TLS12)]
                  [else (list VERSION-TLS13)]))
           (make-ext-supported-groups advertised-groups)
           (make-ext-ec-point-formats))
     (if (tls-config-ocsp-request? cfg) (list (make-ext-status-request)) '())
     (list (make-ext-signature-algorithms (tls-config-sig-schemes cfg))
           (make-ext-key-share/client (list (cons (hs13c-share-group hs) share-pub)))
           (make-ext-empty EXT-EXTENDED-MASTER-SECRET)
           (make-ext-renegotiation-info #""))
     (if offer-12? (list (make-ext-empty EXT-ENCRYPT-THEN-MAC)) '())
     (if only-12? '() (list (make-ext-empty EXT-POST-HANDSHAKE-AUTH)))
     (if cookie (list (make-ext-cookie cookie)) '())
     (if (tls-config-server-name cfg) (list (make-ext-server-name (tls-config-server-name cfg))) '())
     (if (pair? (tls-config-alpn cfg)) (list (make-ext-alpn (tls-config-alpn cfg))) '())
     ;; a TLS 1.2 ticket, or an empty extension to signal support (RFC 5077)
     (if offer-12?
         (list (make-ext-session-ticket (let ([os (tls-config-session cfg)])
                                          (if (and (tls-session12? os) (session-offerable? os)
                                                   (equal? (tls-session12-server-name os) (tls-config-server-name cfg)))
                                              (tls-session12-ticket os)
                                              #""))))
         '())
     ;; psk_key_exchange_modes: also without a PSK, since a server does not send
     ;; NewSessionTicket to a client that names no mode it could use the ticket
     ;; with (RFC 8446 §4.2.9). It must precede pre_shared_key.
     (if only-12? '() (list (make-ext-psk-key-exchange-modes (list PSK-DHE-KE))))))
  (define ch (client-hello VERSION-TLS12 (hs13c-client-random hs) (hs13c-session-id hs)
                           (hs13c-suites hs) (bytes 0) exts))
  (cond
    [session
     ;; pre_shared_key is the last extension; the binder is an HMAC over the
     ;; transcript so far plus the ClientHello truncated before the binders
     (define alg (suite13-hash (hs13c-psk-suite hs)))
     (define age (modulo (+ (inexact->exact (round (- (machine-now m) (tls-session13-issued-ms session))))
                            (tls-session13-age-add session))
                         (expt 2 32)))
     (define placeholder (list (make-bytes (digest-size alg) 0)))
     (define psk-ext (make-ext-pre-shared-key (list (cons (tls-session13-ticket session) age)) placeholder))
     (define raw0 (encode-client-hello (struct-copy client-hello ch [extensions (append exts (list psk-ext))])))
     (define truncated (client-hello-truncate raw0 (psk-binders-encoded-length placeholder)))
     (define th (digest alg (bytes-append (transcript-data (machine-transcript m)) truncated)))
     (bytes-append truncated (encode-psk-binders (list (ks13-binder alg (tls-session13-psk session) th))))]
    [else (encode-client-hello ch)]))

;; the first flight
(define (client13-start m)
  (define cfg (machine-cfg m))
  (define client-random (machine-random m 32))
  (define session-id (machine-random m 32))           ; middlebox compatibility (RFC 8446 §4.1.2)
  (define share-group (car (tls-config-groups cfg)))
  (define-values (priv pub) (ecdhe-generate share-group (lambda (n) (machine-random m n))))
  (define session (offered-session cfg))
  (define psk-suite (and session (suite13-ref (tls-session13-suite session))))
  (define base-suites
    (append (if (offers? cfg 'tls13) (tls-config-suites13 cfg) '())
            (if (offers? cfg 'tls12) (tls-config-suites12 cfg) '())))
  (when (null? base-suites) (error 'make-tls-client "no cipher suite to offer"))
  ;; the resumed suite first: the PSK is bound to that suite's hash
  (define suites (if psk-suite
                     (cons (suite13-id psk-suite) (remv (suite13-id psk-suite) base-suites))
                     base-suites))
  (define hs (hs13c client-random session-id suites share-group priv
                    (and psk-suite session) psk-suite #f
                    #f #f #f #f '() #f #f #f))
  (define m1 (struct-copy machine m [hs hs] [transcript (make-transcript #f)]))
  (define ch-raw (build-client-hello m1 hs pub #f))
  (transition (send-handshake m1 ch-raw) 'wait-server-hello on-server-hello))

;; =====================================================================
;; ServerHello / HelloRetryRequest
;; =====================================================================
(define (expect-type raw type what)
  (unless (= (handshake-type raw) type)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ~a, got handshake message ~a" what (handshake-type raw)))))

(define (on-server-hello m raw)
  (expect-type raw HS-SERVER-HELLO "ServerHello")
  (define sh (decode-server-hello (handshake-body raw)))
  (define hs (machine-hs m))
  (unless (= (server-hello-version sh) VERSION-TLS12)
    (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello legacy_version is not 0x0303"))
  (unless (zero? (server-hello-compression sh))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello selects compression"))
  (define exts (server-hello-extensions sh))
  (define selected-version
    (let ([b (find-ext exts EXT-SUPPORTED-VERSIONS)]) (and b (parse-supported-versions/server b))))
  ;; RFC 8446 §4.1.3/§4.1.4: a 1.3 ServerHello carries only supported_versions,
  ;; key_share, pre_shared_key (and a HelloRetryRequest also cookie)
  (when (eqv? selected-version VERSION-TLS13)
    (for ([e (in-list exts)])
      (unless (memv (ext-type e) (list EXT-SUPPORTED-VERSIONS EXT-KEY-SHARE EXT-PRE-SHARED-KEY EXT-COOKIE))
        (tls-fail ALERT-UNSUPPORTED-EXTENSION (format "ServerHello extension ~a" (ext-type e))))))
  (cond
    [(server-hello-hrr? sh)
     (unless (eqv? selected-version VERSION-TLS13)
       (tls-fail ALERT-ILLEGAL-PARAMETER "HelloRetryRequest without supported_versions 1.3"))
     (when (hs13c-hrr-suite hs) (tls-fail ALERT-UNEXPECTED-MESSAGE "second HelloRetryRequest"))
     (on-hello-retry-request m raw sh)]
    [(eqv? selected-version VERSION-TLS13) (continue-tls13 m raw sh)]
    [selected-version (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello selects an unsupported version")]
    [else
     ;; the server chose TLS 1.2 (or below)
     (when (hs13c-hrr-suite hs)
       (tls-fail ALERT-ILLEGAL-PARAMETER "TLS 1.2 ServerHello after a HelloRetryRequest"))
     (when (offers? (machine-cfg m) 'tls13)
       (define tail (subbytes (server-hello-random sh) 24 32))
       (when (or (equal? tail DOWNGRADE-TLS12) (equal? tail DOWNGRADE-TLS11))
         (tls-fail ALERT-ILLEGAL-PARAMETER "TLS downgrade detected (RFC 8446 §4.1.3 sentinel)")))
     (unless (offers? (machine-cfg m) 'tls12)
       (tls-fail ALERT-PROTOCOL-VERSION "server selected TLS 1.2, which was not offered"))
     (client12-begin m raw sh (hs13c-client-random hs) (hs13c-session-id hs))]))

(define (check-session-id-echo hs sh)
  (unless (equal? (server-hello-session-id sh) (hs13c-session-id hs))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello session id does not echo ours")))

(define (selected-suite hs sh)
  (define id (server-hello-cipher-suite sh))
  (unless (memv id (hs13c-suites hs))
    (tls-fail ALERT-ILLEGAL-PARAMETER "server selected a cipher suite we did not offer"))
  (or (suite13-ref id) (tls-fail ALERT-ILLEGAL-PARAMETER "server selected a TLS 1.2 suite for TLS 1.3")))

(define (on-hello-retry-request m raw sh)
  (define hs (machine-hs m))
  (define cfg (machine-cfg m))
  (check-session-id-echo hs sh)
  (define suite (selected-suite hs sh))
  (define exts (server-hello-extensions sh))
  (define cookie (let ([b (find-ext exts EXT-COOKIE)]) (and b (parse-cookie b))))
  (define group (let ([b (find-ext exts EXT-KEY-SHARE)]) (and b (parse-key-share/hrr b))))
  ;; RFC 8446 §4.1.4: the request must change something; the group must be
  ;; one we offered and not one we already supplied a share for
  (unless (or group cookie) (tls-fail ALERT-ILLEGAL-PARAMETER "HelloRetryRequest changes nothing"))
  (when group
    (unless (and (memv group (tls-config-groups cfg)) (not (eqv? group (hs13c-share-group hs))))
      (tls-fail ALERT-ILLEGAL-PARAMETER "HelloRetryRequest names a group we did not offer, or already supplied")))
  ;; the transcript restarts as message_hash(ClientHello1) || HelloRetryRequest
  (define alg (suite13-hash suite))
  (define tr (transcript-add (transcript-collapse (machine-transcript m) alg) raw))
  ;; the PSK stays only if its hash is this suite's (RFC 8446 §4.1.4)
  (define keep-psk? (and (hs13c-psk-suite hs) (eqv? (suite13-hash (hs13c-psk-suite hs)) alg)))
  (define share-group (or group (hs13c-share-group hs)))
  (define-values (priv pub)
    (if group (ecdhe-generate group (lambda (n) (machine-random m n))) (values (hs13c-priv hs) #f)))
  (define pub* (or pub (let-values ([(p q) (ecdhe-public share-group priv)]) q)))
  (define hs1 (struct-copy hs13c hs [share-group share-group] [priv priv] [hrr-suite suite]
                           [psk-session (and keep-psk? (hs13c-psk-session hs))]
                           [psk-suite (and keep-psk? (hs13c-psk-suite hs))]))
  (define m1 (struct-copy machine m [hs hs1] [transcript tr]))
  (define ch2 (build-client-hello m1 hs1 pub* cookie))
  (transition (send-handshake m1 ch2) 'wait-server-hello-2 on-server-hello))

;; the public value of an existing private key (a share re-sent after a cookie-only HRR)
(define (ecdhe-public group priv)
  (ecdhe-generate group (lambda (n) (bytes-copy priv))))

(define (continue-tls13 m raw sh)
  (define hs (machine-hs m))
  (define cfg (machine-cfg m))
  (check-session-id-echo hs sh)
  (define suite (selected-suite hs sh))
  (when (and (hs13c-hrr-suite hs) (not (= (suite13-id suite) (suite13-id (hs13c-hrr-suite hs)))))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello suite differs from HelloRetryRequest"))
  (define exts (server-hello-extensions sh))
  (define alg (suite13-hash suite))
  ;; key share: the group we sent a share for
  (define-values (group peer-pub)
    (let ([b (find-ext exts EXT-KEY-SHARE)])
      (unless b (tls-fail ALERT-MISSING-EXTENSION "ServerHello without key_share"))
      (parse-key-share/server b)))
  (unless (eqv? group (hs13c-share-group hs))
    (tls-fail ALERT-ILLEGAL-PARAMETER "server key_share for a group we did not offer a share for"))
  ;; PSK acceptance
  (define psk-selected (let ([b (find-ext exts EXT-PRE-SHARED-KEY)]) (and b (parse-pre-shared-key-selected b))))
  (define session (hs13c-psk-session hs))
  (when psk-selected
    (unless (and session (zero? psk-selected))
      (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello pre_shared_key selects an identity we did not offer"))
    (unless (eqv? (suite13-hash (hs13c-psk-suite hs)) alg)
      (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello suite hash differs from the resumed session's")))
  (define resumed? (and psk-selected #t))
  ;; key schedule
  (define ecdhe (ecdhe-shared group (hs13c-priv hs) peer-pub))
  (define tr (transcript-add (if (hs13c-hrr-suite hs) (machine-transcript m) (transcript-with-alg (machine-transcript m) alg)) raw))
  (define ks (ks13-handshake alg ecdhe (and resumed? (tls-session13-psk session)) (transcript-hash tr)))
  (define m1 (emit-keylog (struct-copy machine m [version 'tls13] [transcript tr]
                                       [hs (struct-copy hs13c hs [suite suite] [ks ks] [resumed? resumed?])])
                          (lambda () (ks13-handshake-keylog ks (hs13c-client-random hs)))))
  ;; the handshake traffic keys protect everything from here on, our alerts included
  (define m2 (set-write-cipher (set-read-cipher m1 (conn13-cipher suite (ks13-s-hs ks)))
                               (conn13-cipher suite (ks13-c-hs ks))))
  (transition m2 'wait-encrypted-extensions on-encrypted-extensions))

;; =====================================================================
;; EncryptedExtensions ... Finished
;; =====================================================================
(define (on-encrypted-extensions m raw)
  (expect-type raw HS-ENCRYPTED-EXTENSIONS "EncryptedExtensions")
  (define ee (decode-encrypted-extensions (handshake-body raw)))
  (define cfg (machine-cfg m))
  ;; RFC 8446 §4.2: an extension that does not belong in EncryptedExtensions,
  ;; or early_data (never offered), is fatal
  (for ([e (in-list (encrypted-extensions-extensions ee))])
    (unless (memv (ext-type e) (list EXT-SERVER-NAME 1 EXT-SUPPORTED-GROUPS 14 15 EXT-ALPN 19 20))
      (tls-fail (if (eqv? (ext-type e) EXT-EARLY-DATA) ALERT-ILLEGAL-PARAMETER ALERT-UNSUPPORTED-EXTENSION)
                (format "EncryptedExtensions extension ~a" (ext-type e)))))
  (define alpn
    (let ([b (find-ext (encrypted-extensions-extensions ee) EXT-ALPN)])
      (cond
        [(not b) #f]
        [(null? (tls-config-alpn cfg)) (tls-fail ALERT-UNSUPPORTED-EXTENSION "ALPN selected but not offered")]
        [else
         (define p (parse-alpn-selected b))
         (unless (member p (tls-config-alpn cfg))
           (tls-fail ALERT-ILLEGAL-PARAMETER "server selected an ALPN protocol we did not offer"))
         p])))
  (define hs (machine-hs m))
  (define m1 (add-transcript (struct-copy machine m [hs (struct-copy hs13c hs [alpn alpn])]) raw))
  (if (hs13c-resumed? hs)
      (transition m1 'wait-finished on-finished)
      (transition m1 'wait-certificate-or-request on-certificate-or-request)))

(define (on-certificate-or-request m raw)
  (cond
    [(= (handshake-type raw) HS-CERTIFICATE-REQUEST)
     (define cr (decode-certificate-request13 (handshake-body raw)))
     ;; RFC 8446 §4.3.2: the context is empty in the handshake
     (unless (zero? (bytes-length (certificate-request13-context cr)))
       (tls-fail ALERT-ILLEGAL-PARAMETER "CertificateRequest with a non-empty context in the handshake"))
     (define sigalgs
       (let ([b (find-ext (certificate-request13-extensions cr) EXT-SIGNATURE-ALGORITHMS)])
         (if b (parse-signature-algorithms b)
             (tls-fail ALERT-MISSING-EXTENSION "CertificateRequest without signature_algorithms"))))
     (define hs (machine-hs m))
     (define m1 (add-transcript (struct-copy machine m [hs (struct-copy hs13c hs [cert-request (cons (certificate-request13-context cr) sigalgs)])]) raw))
     (transition m1 'wait-certificate on-certificate)]
    [else (on-certificate m raw)]))

(define (on-certificate m raw)
  (expect-type raw HS-CERTIFICATE "Certificate")
  (define cert (decode-certificate13 (handshake-body raw)))
  (unless (zero? (bytes-length (certificate13-context cert)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "server Certificate with a non-empty request context"))
  (define ders (certificate13-ders cert))
  (when (null? ders) (tls-fail ALERT-DECODE-ERROR "empty server Certificate"))
  (define hs (machine-hs m))
  (define m1 (add-transcript (struct-copy machine m [hs (struct-copy hs13c hs [peer-certs ders] [staple (certificate13-staple cert)])]) raw))
  (transition m1 'wait-certificate-verify on-certificate-verify))

(define (on-certificate-verify m raw)
  (expect-type raw HS-CERTIFICATE-VERIFY "CertificateVerify")
  (define cv (decode-certificate-verify (handshake-body raw)))
  (define hs (machine-hs m))
  (define scheme (certificate-verify-scheme cv))
  (unless (memv scheme (tls-config-sig-schemes (machine-cfg m)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "CertificateVerify uses a signature scheme we did not offer"))
  (when (memv scheme (list SIG-RSA-PKCS1-SHA256 SIG-RSA-PKCS1-SHA384 SIG-RSA-PKCS1-SHA512))
    (tls-fail ALERT-ILLEGAL-PARAMETER "CertificateVerify uses RSA PKCS#1, not allowed in TLS 1.3"))
  ;; the certificate parser is outside this module; its failure on a
  ;; malformed certificate is reported as bad_certificate
  (define pub (with-handlers ([exn:fail? (lambda (e) (tls-fail ALERT-BAD-CERTIFICATE "server certificate does not parse"))])
                (certificate-public-key (car (hs13c-peer-certs hs)))))
  (define curve (scheme-curve scheme))
  (when (and curve (not (pubkey-on-curve? pub curve)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "CertificateVerify scheme does not match the certificate's curve"))
  (unless (signature-valid? scheme pub (certificate-verify-content 'server (transcript-hash-of m)) (certificate-verify-signature cv))
    (tls-fail ALERT-DECRYPT-ERROR "CertificateVerify signature invalid"))
  (transition (add-transcript m raw) 'wait-finished on-finished))

(define (on-finished m raw)
  (expect-type raw HS-FINISHED "Finished")
  (define hs (machine-hs m))
  (define ks (hs13c-ks hs))
  (define alg (suite13-hash (hs13c-suite hs)))
  (define expected (ks13-finished alg (ks13-s-hs ks) (transcript-hash-of m)))
  (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
    (tls-fail ALERT-DECRYPT-ERROR "server Finished mismatch"))
  (define m1 (add-transcript m raw))
  ;; application secrets derive from the transcript through server Finished
  (define ks-app (ks13-application ks (transcript-hash-of m1)))
  (define m2 (emit-keylog (struct-copy machine m1 [hs (struct-copy hs13c hs [ks-app ks-app])])
                          (lambda () (ks13-application-keylog ks-app (hs13c-client-random hs)))))
  (define session (hs13c-psk-session hs))
  (define identity
    (tls-peer-identity 'client 'tls13
                       (if (hs13c-resumed? hs) (tls-session13-peer-certs session) (hs13c-peer-certs hs))
                       (hs13c-resumed? hs)
                       (tls-config-server-name (machine-cfg m))
                       (hs13c-staple hs)
                       'handshake))
  (await-decision m2 identity on-decision))

;; =====================================================================
;; The caller's decision, then the client's flight
;; =====================================================================
(define (on-decision m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (define suite (hs13c-suite hs))
     (define alg (suite13-hash suite))
     (define ks (hs13c-ks hs))
     (define m1 m)
     (define-values (m2 tr)
       (cond
         [(hs13c-cert-request hs)
          => (lambda (req)
               (client-certificate-flight m1 (machine-transcript m1) (car req) (cdr req) (ks13-c-hs ks) alg))]
         [else
          (define fin (encode-finished (finished (ks13-finished alg (ks13-c-hs ks) (transcript-hash-of m1)))))
          (values (send-handshake/no-transcript m1 fin) (transcript-add (machine-transcript m1) fin))]))
     (define m3 (struct-copy machine m2 [transcript tr]))
     (define session (hs13c-psk-session hs))
     (conn13-establish m3 suite (hs13c-ks-app hs) (transcript-hash tr)
                       (hs13c-alpn hs)
                       (tls-config-server-name (machine-cfg m))
                       (if (hs13c-resumed? hs) (tls-session13-peer-certs session) (hs13c-peer-certs hs))
                       (hs13c-resumed? hs)
                       (tls-accept-verified? decision))]))
