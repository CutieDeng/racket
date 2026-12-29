#lang racket/base

;; The open phase of a TLS 1.3 connection, shared by the client and the
;; server machines: installing the application keys, KeyUpdate in both
;; directions (RFC 8446 §4.6.3), NewSessionTicket on the client (§4.6.1),
;; and post-handshake client authentication (§4.6.2): the server asks on a
;; tls-input-request-client-auth and hands the answer out as a
;; peer-identity event; the client answers a CertificateRequest with its
;; configured identity.

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "crypto.rkt"
         "core.rkt"
         "../rktcrypto-ffi.rkt")

(provide (all-defined-out))

;; suite: suite13; read-secret / write-secret: the current application
;; traffic secrets (advanced by KeyUpdate); res-master: resumption master
;; secret; hs-transcript: the handshake transcript through client Finished
;; (post-handshake authentication continues it); alpn, server-name,
;; peer-certs: what a NewSessionTicket records; client-pha?: the client
;; offered post_handshake_auth; pha: the server's pending request, or #f
(struct conn13 (suite read-secret write-secret res-master exp-master
                hs-transcript alpn server-name peer-certs client-pha? pha)
  #:transparent)
;; a pending post-handshake authentication on the server: the request
;; context, whether a certificate is required, the transcript so far, the
;; client's chain so far, and the state ('certificate, 'certificate-verify, 'finished)
(struct pha13 (context require? transcript peer-certs state) #:transparent)

(define (conn13-cipher suite secret)
  (define-values (key iv) (ks13-traffic-keys suite secret))
  (cipher13 (suite13-aead suite) key iv))

;; Install the application keys and hand the connection to `conn13-on-message`.
;; `ks` has the application secrets; `th-cfin` is the transcript hash through
;; client Finished (for the resumption master secret). A server has already
;; switched its write key after its Finished (install-write? #f).
(define (conn13-establish m suite ks th-cfin alpn server-name peer-certs resumed? verified?
                          #:install-write? [install-write? #t]
                          #:client-pha? [client-pha? #f])
  (define role (machine-role m))
  (define c-ap (ks13-c-ap ks))
  (define s-ap (ks13-s-ap ks))
  (define read-secret (if (eq? role 'client) s-ap c-ap))
  (define write-secret (if (eq? role 'client) c-ap s-ap))
  (define conn (conn13 suite read-secret write-secret
                       (ks13-resumption-master ks th-cfin)
                       (ks13-exp-master ks)
                       (machine-transcript m) alpn server-name peer-certs client-pha? #f))
  (define m1 (set-read-cipher m (conn13-cipher suite read-secret)))
  (define m2 (if install-write? (set-write-cipher m1 (conn13-cipher suite write-secret)) m1))
  (define m3 (struct-copy machine m2 [reader (reader-finish-handshake (machine-reader m2))]))
  (define server-cert
    (let ([certs (if (eq? role 'client)
                     peer-certs
                     (let ([id (tls-config-identity (machine-config m))]) (and id (car id))))])
      (and (pair? certs) (car certs))))
  (define binding (tls-binding (suite13-hash suite) (ks13-exp-master ks) server-cert #f #f))
  (flush-app-queue
   (become-open m3 conn conn13-on-message
                (tls-established 'tls13 (suite13-id suite) alpn server-name resumed? verified? peer-certs binding))))

;; ---- KeyUpdate ----
(define (conn13-advance-read m)
  (define c (machine-conn m))
  (define next (ks13-next-secret (suite13-hash (conn13-suite c)) (conn13-read-secret c)))
  (set-read-cipher (struct-copy machine m [conn (struct-copy conn13 c [read-secret next])])
                   (conn13-cipher (conn13-suite c) next)))
(define (conn13-advance-write m)
  (define c (machine-conn m))
  (define next (ks13-next-secret (suite13-hash (conn13-suite c)) (conn13-write-secret c)))
  (set-write-cipher (struct-copy machine m [conn (struct-copy conn13 c [write-secret next])])
                    (conn13-cipher (conn13-suite c) next)))
;; our KeyUpdate: send it, then switch our write key
(define (conn13-send-key-update m request-peer?)
  (conn13-advance-write (send-handshake/no-transcript m (encode-key-update (key-update request-peer?)))))
;; the peer's KeyUpdate: switch our read key; answer if asked to
(define (conn13-on-key-update m raw)
  (define ku (decode-key-update (handshake-body raw)))
  (define m1 (conn13-advance-read m))
  (emit (if (key-update-request? ku) (conn13-send-key-update m1 #f) m1)
        (tls-key-updated)))

;; ---- NewSessionTicket (client) ----
(define (conn13-on-new-session-ticket m raw)
  (define c (machine-conn m))
  (define nst (decode-new-session-ticket13 (handshake-body raw)))
  (define suite (conn13-suite c))
  (define lifetime (new-session-ticket13-lifetime nst))
  (cond
    ;; RFC 8446 §4.6.1: lifetime 0 means the ticket is not to be used; a
    ;; ticket is never cached for more than seven days
    [(zero? lifetime) m]
    ;; a ticket that a later ClientHello could not carry is not kept
    [(> (bytes-length (new-session-ticket13-ticket nst)) SESSION-TICKET-MAX) m]
    [else
     (define psk (ks13-psk (suite13-hash suite) (conn13-res-master c) (new-session-ticket13-nonce nst)))
     (emit m (tls-session-ticket
              (tls-session13 (suite13-id suite) psk (new-session-ticket13-ticket nst)
                             (machine-now m) (new-session-ticket13-age-add nst) (min lifetime 604800)
                             (conn13-alpn c) (conn13-server-name c) (conn13-peer-certs c))))]))

;; ---- client certificates: the flight, and its verification ----
;; Certificate [CertificateVerify] Finished over transcript `tr`; Finished
;; is keyed by `finished-secret`. -> (values machine transcript)
(define (client-certificate-flight m tr ctx cert-req-sigalgs finished-secret alg)
  (define identity (tls-config-identity (machine-config m)))
  ;; RFC 8446 §4.4.2: no suitable certificate (the peer accepts none of the
  ;; schemes our key can produce) means an empty Certificate, not a failure
  (define scheme (and identity (pair? (car identity)) (choose-sig-scheme/maybe (cdr identity) 'tls13 cert-req-sigalgs)))
  (define ders (if scheme (car identity) '()))
  (define cert-raw (encode-certificate13 (certificate13 ctx (for/list ([d (in-list ders)]) (cert-entry d '())))))
  (define tr1 (transcript-add tr cert-raw))
  (define m1 (send-handshake/no-transcript m cert-raw))
  (define-values (m2 tr2)
    (cond
      [scheme
       (define key (cdr identity))
       (define sig ((tls-config-sign (machine-config m)) key scheme
                                                          (certificate-verify-content 'client (transcript-hash tr1))))
       (define cv-raw (encode-certificate-verify (certificate-verify scheme sig)))
       (values (send-handshake/no-transcript m1 cv-raw) (transcript-add tr1 cv-raw))]
      [else (values m1 tr1)]))
  (define fin-raw (encode-finished (finished (ks13-finished alg finished-secret (transcript-hash tr2)))))
  (values (send-handshake/no-transcript m2 fin-raw) (transcript-add tr2 fin-raw)))

;; the client's CertificateVerify over `th` for chain `ders`; fatal when it
;; does not verify (RFC 8446 §4.4.3)
(define (check-client-certificate-verify m raw ders th)
  (define cv (decode-certificate-verify (handshake-body raw)))
  (define scheme (certificate-verify-scheme cv))
  (unless (memv scheme (tls-config-sig-schemes (machine-cfg m)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "client CertificateVerify uses a signature scheme we did not offer"))
  (when (memv scheme (list SIG-RSA-PKCS1-SHA256 SIG-RSA-PKCS1-SHA384 SIG-RSA-PKCS1-SHA512))
    (tls-fail ALERT-ILLEGAL-PARAMETER "client CertificateVerify uses RSA PKCS#1, not allowed in TLS 1.3"))
  ;; the certificate parser is outside this module; a malformed certificate
  ;; is reported as bad_certificate
  (define pub (with-handlers ([exn:fail? (lambda (e) (tls-fail ALERT-BAD-CERTIFICATE "client certificate does not parse"))])
                (certificate-public-key (car ders))))
  (define curve (scheme-curve scheme))
  (when (and curve (not (pubkey-on-curve? pub curve)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "client CertificateVerify scheme does not match the certificate's curve"))
  (unless (signature-valid? scheme pub (certificate-verify-content 'client th) (certificate-verify-signature cv))
    (tls-fail ALERT-DECRYPT-ERROR "client CertificateVerify signature invalid")))

;; ---- post-handshake authentication: the client's side ----
(define (conn13-on-certificate-request m raw)
  (define c (machine-conn m))
  (define cr (decode-certificate-request13 (handshake-body raw)))
  (define sigalgs (let ([b (find-ext (certificate-request13-extensions cr) EXT-SIGNATURE-ALGORITHMS)])
                    (if b (parse-signature-algorithms b)
                        (tls-fail ALERT-MISSING-EXTENSION "CertificateRequest without signature_algorithms"))))
  (define signs?
    (let ([identity (tls-config-identity (machine-cfg m))])
      (and identity (pair? (car identity)) (choose-sig-scheme/maybe (cdr identity) 'tls13 sigalgs))))
  (define tr (transcript-add (conn13-hs-transcript c) raw))
  (define-values (m1 tr1)
    (client-certificate-flight (if signs? (count-client-auth m) m) tr (certificate-request13-context cr) sigalgs
                               (conn13-write-secret c) (suite13-hash (conn13-suite c))))
  m1)

;; ---- post-handshake authentication: the server's side ----
;; tls-input-request-client-auth: send a CertificateRequest with a fresh
;; context and wait for Certificate [CertificateVerify] Finished
(define (conn13-request-client-auth m require?)
  (define c (machine-conn m))
  (unless (conn13-client-pha? c)
    (error 'tls-step "the client did not offer post-handshake authentication"))
  (when (conn13-pha c)
    (error 'tls-step "a client authentication request is already in progress"))
  (define cfg (machine-config m))
  (define ctx (machine-random m 32))
  (define cr (encode-certificate-request13
              (certificate-request13
               ctx
               (append (list (make-ext-signature-algorithms (tls-config-sig-schemes cfg)))
                       (if (pair? (tls-config-client-ca-names cfg))
                           (list (make-ext-certificate-authorities (tls-config-client-ca-names cfg)))
                           '())))))
  (define pha (pha13 ctx require? (transcript-add (conn13-hs-transcript c) cr) '() 'certificate))
  (send-handshake/no-transcript (struct-copy machine m [conn (struct-copy conn13 c [pha pha])]) cr))

(define (set-pha m pha)
  (struct-copy machine m [conn (struct-copy conn13 (machine-conn m) [pha pha])]))

(define (conn13-on-pha-message m raw)
  (define c (machine-conn m))
  (define p (conn13-pha c))
  (define type (handshake-type raw))
  (define state (pha13-state p))
  (define tr (pha13-transcript p))
  (define (unexpected)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "unexpected message ~a in client authentication" type)))
  (cond
    [(= type HS-CERTIFICATE)
     (unless (eq? state 'certificate) (unexpected))
     (define cert (decode-certificate13 (handshake-body raw)))
     (unless (equal? (certificate13-context cert) (pha13-context p))
       (tls-fail ALERT-ILLEGAL-PARAMETER "certificate_request_context mismatch"))
     (define ders (certificate13-ders cert))
     (set-pha m (struct-copy pha13 p [transcript (transcript-add tr raw)] [peer-certs ders]
                             [state (if (pair? ders) 'certificate-verify 'finished)]))]
    [(= type HS-CERTIFICATE-VERIFY)
     (unless (eq? state 'certificate-verify) (unexpected))
     (check-client-certificate-verify m raw (pha13-peer-certs p) (transcript-hash tr))
     (set-pha m (struct-copy pha13 p [transcript (transcript-add tr raw)] [state 'finished]))]
    [(= type HS-FINISHED)
     (unless (eq? state 'finished) (unexpected))
     (define alg (suite13-hash (conn13-suite c)))
     (define expected (ks13-finished alg (conn13-read-secret c) (transcript-hash tr)))
     (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
       (tls-fail ALERT-DECRYPT-ERROR "client Finished mismatch in post-handshake authentication"))
     (when (and (pha13-require? p) (null? (pha13-peer-certs p)))
       (tls-fail ALERT-CERTIFICATE-REQUIRED "client certificate required"))
     (define m1 (set-pha m #f))
     (await-decision m1
                     (tls-peer-identity 'server 'tls13 (pha13-peer-certs p) #f (conn13-server-name c) #f 'post-handshake)
                     conn13-on-pha-decision)]
    [else (unexpected)]))

;; the caller's decision on a post-handshake identity: accept keeps the
;; connection open with the new peer certificates recorded
(define (conn13-on-pha-decision m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define id (machine-pending m))
     (define c (machine-conn m))
     (flush-app-queue
      (struct-copy machine m [phase 'open] [state 'open] [pending #f] [on-decision #f]
                   [on-message conn13-on-message]
                   [conn (struct-copy conn13 c [peer-certs (tls-peer-identity-peer-certs id)])]))]))

;; ---- the open-phase handshake dispatcher ----
(define (conn13-on-message m raw)
  (define type (handshake-type raw))
  (define role (machine-role m))
  (define c (machine-conn m))
  (cond
    [(= type HS-KEY-UPDATE) (conn13-on-key-update m raw)]
    [(and (eq? role 'client) (= type HS-NEW-SESSION-TICKET)) (conn13-on-new-session-ticket m raw)]
    [(and (eq? role 'client) (= type HS-CERTIFICATE-REQUEST)) (conn13-on-certificate-request m raw)]
    [(and (eq? role 'server) (conn13-pha c) (memv type (list HS-CERTIFICATE HS-CERTIFICATE-VERIFY HS-FINISHED)))
     (conn13-on-pha-message m raw)]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "unexpected post-handshake message ~a" type))]))
