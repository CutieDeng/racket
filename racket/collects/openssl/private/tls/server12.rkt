#lang racket/base

;; The TLS 1.2 server continuation, reached from server13.rkt when the
;; ClientHello offers no TLS 1.3 suite we accept but a 1.2 suite our key can
;; serve, and again from an open connection when the server renegotiates to
;; ask for the client's certificate (RFC 5746). One handler per protocol
;; state over the machine value.
;;
;; The decision point is the client's Finished: the client's chain (or none)
;; is handed out as a peer-identity event and the caller's accept sends the
;; server's final flight (an optional NewSessionTicket, ChangeCipherSpec and
;; the server Finished).

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "crypto.rkt"
         "core.rkt"
         "conn12.rkt"
         "ticket.rkt"
         "../rktcrypto-x509.rkt"
         "../rktcrypto-ffi.rkt")

(provide server12-begin
         server12-request-client-auth
         server12-renegotiation-declined)

;; reneg: the open connection's conn12 when this handshake is a
;; renegotiation, else #f; sni: the name the client asked for, or #f
(struct hs12s (suite client-random server-random ems? etm? alpn sni resuming? secure-reneg? reneg
               client-cert                               ; #f, 'request or 'require: the config's, or what a renegotiation asks for
               group priv request-cert?                  ; chosen during ServerHello
               client-ders cv-content                    ; the client's flight
               master keys first-finished client-finished issue-ticket?)
  #:transparent)

(define (hs12s-when hs) (if (hs12s-reneg hs) 'renegotiation 'handshake))

;; the first of our 1.2 suites the client offered that our key can serve
(define (select-suite12 cfg ch identity)
  (define key-type (car (cdr identity)))   ; identity = (cons cert-ders key)
  (for/first ([s (in-list (tls-config-suites12 cfg))]
              #:when (and (memv s (client-hello-cipher-suites ch))
                          (let ([x (suite12-ref s)]) (and x (suite12-servable? x key-type)))))
    (suite12-ref s)))
(define (sni-of ch)
  (let ([b (find-ext (client-hello-extensions ch) EXT-SERVER-NAME)]) (and b (parse-server-name b))))
(define (identity-of cfg ch)
  (define name (sni-of ch))
  (cdr (or (and name (tls-config-sni-select cfg) (let ([id ((tls-config-sni-select cfg) name)]) (and id (cons name id))))
           (let ([id (tls-config-identity cfg)]) (and id (cons name id)))
           (tls-fail ALERT-UNRECOGNIZED-NAME "no certificate for the requested server name"))))

;; reached from server13 with the machine's transcript holding the
;; ClientHello; in a renegotiation (`reneg` = the open connection) the
;; transcript holds the renegotiation ClientHello
(define (server12-begin m raw ch #:reneg [reneg #f] #:client-cert [client-cert (tls-config-client-cert (machine-cfg m))])
  (define cfg (machine-cfg m))
  (unless (>= (client-hello-version ch) VERSION-TLS12)
    (tls-fail ALERT-PROTOCOL-VERSION "ClientHello legacy_version below TLS 1.2"))
  (define identity (identity-of cfg ch))
  (define suite (select-suite12 cfg ch identity))
  (unless suite (tls-fail ALERT-HANDSHAKE-FAILURE "no common cipher suite"))
  (define exts (client-hello-extensions ch))
  (define ems? (has-ext? exts EXT-EXTENDED-MASTER-SECRET))
  (define etm? (and (suite12-cbc? suite) (has-ext? exts EXT-ENCRYPT-THEN-MAC)))
  (define client-alpn (let ([b (find-ext exts EXT-ALPN)]) (and b (parse-alpn-list b))))
  (define alpn (and client-alpn (for/first ([p (in-list (tls-config-alpn cfg))] #:when (member p client-alpn)) p)))
  (when (and client-alpn (not alpn) (tls-config-alpn-required? cfg))
    (tls-fail ALERT-NO-APPLICATION-PROTOCOL "no application protocol in common"))
  ;; secure renegotiation (RFC 5746 §3.6 / §3.7): the initial ClientHello
  ;; signals support with an empty renegotiation_info or the SCSV; a
  ;; renegotiation ClientHello must carry the previous client verify_data
  (define ri (let ([b (find-ext exts EXT-RENEGOTIATION-INFO)]) (and b (parse-renegotiation-info b))))
  (define scsv? (and (memv SCSV-RENEGOTIATION (client-hello-cipher-suites ch)) #t))
  (cond
    [reneg
     (when scsv? (tls-fail ALERT-HANDSHAKE-FAILURE "TLS_EMPTY_RENEGOTIATION_INFO_SCSV in a renegotiation ClientHello"))
     (unless ri (tls-fail ALERT-HANDSHAKE-FAILURE "renegotiation ClientHello without renegotiation_info"))
     (unless (equal? ri (conn12-cvd reneg))
       (tls-fail ALERT-HANDSHAKE-FAILURE "ClientHello renegotiation_info does not match the previous client Finished"))
     (when (and (conn12-ems? reneg) (not ems?))
       (tls-fail ALERT-HANDSHAKE-FAILURE "renegotiation without extended_master_secret"))]
    [else
     (when (and ri (positive? (bytes-length ri)))
       (tls-fail ALERT-HANDSHAKE-FAILURE "non-empty renegotiation_info in the initial ClientHello"))])
  (define secure-reneg? (or scsv? (and ri #t)))
  ;; the transcript holds the ClientHello already; hash under the suite PRF
  (define m0 (struct-copy machine m [version 'tls12]
                          [transcript (transcript-with-alg (machine-transcript m) (suite12-prf suite))]
                          [reader (reader-with-mode (machine-reader m) 'tls12)]))
  (define client-random (client-hello-random ch))
  ;; resumption: a presented ticket that opens under our key, for this suite
  (define ticket-ext (find-ext exts EXT-SESSION-TICKET))               ; present = client supports tickets
  (define ticket-bytes (and ticket-ext (positive? (bytes-length ticket-ext)) ticket-ext))
  (define issue? (and ticket-ext (tls-config-ticket-key cfg) #t))      ; issue one when both support them
  (define t (and ticket-bytes (tls-config-ticket-key cfg) (open-ticket12 (tls-config-ticket-key cfg) ticket-bytes)))
  ;; RFC 7627 §5.3: a session established with the extended master secret is
  ;; resumed only by a ClientHello that offers it (otherwise the handshake is
  ;; aborted); one established without it is not resumed at all (the RFC
  ;; says SHOULD abort, and a full handshake is the safe continuation).
  (when (and t (ticket12-ems? t) (not ems?))
    (tls-fail ALERT-HANDSHAKE-FAILURE "session ticket of an extended-master-secret session offered without the extension"))
  ;; a ticket resumes only under the server name it was issued for: the
  ;; resumed handshake shows no certificate for another one (RFC 6066 §3).
  ;; a renegotiation we started asks for the client's certificate, which only
  ;; a full handshake can do: a ticket the client offers then is not resumed
  (define resume?
    (and t (not reneg) ems? (ticket12-ems? t)
         (equal? (ticket12-server-name t) (sni-of ch))
         (= (ticket12-suite t) (suite12-id suite)) (eq? (ticket12-etm? t) etm?)
         (< (- (machine-now m) (ticket12-issued-ms t)) (* 1000 7200))))
  (define hs (hs12s suite client-random #f ems? etm? alpn (sni-of ch) resume? secure-reneg? reneg client-cert
                    #f #f #f '() #f #f #f #f #f issue?))
  (cond
    [resume? (server12-resume m0 ch hs t)]
    [else (server12-full m0 ch hs identity)]))

;; the ServerHello extensions; renegotiation_info echoes both previous
;; verify_data in a renegotiation (RFC 5746 §3.7)
(define (server-hello-exts hs #:ticket? ticket? #:status? [status? #f])
  (define reneg (hs12s-reneg hs))
  (append (if (hs12s-ems? hs) (list (make-ext-empty EXT-EXTENDED-MASTER-SECRET)) '())
          (if status? (list (make-ext-empty EXT-STATUS-REQUEST)) '())
          (if (hs12s-etm? hs) (list (make-ext-empty EXT-ENCRYPT-THEN-MAC)) '())
          (if (hs12s-alpn hs) (list (make-ext-alpn (list (hs12s-alpn hs)))) '())
          (if ticket? (list (make-ext-session-ticket #"")) '())
          ;; RFC 5746 §3.6: only for a client that signalled secure renegotiation
          (if (hs12s-secure-reneg? hs)
              (list (make-ext-renegotiation-info (if reneg (bytes-append (conn12-cvd reneg) (conn12-svd reneg)) #"")))
              '())))

;; ServerHello.random carries the 1.3 downgrade sentinel when 1.3 was possible
(define (server-random m)
  (define r (machine-random m 32))
  (if (memq 'tls13 (tls-config-versions (machine-cfg m)))
      (bytes-append (subbytes r 0 24) DOWNGRADE-TLS12)
      r))

;; =====================================================================
;; full handshake: the server flight
;; =====================================================================
(define (server12-full m ch hs0 identity)
  (define cfg (machine-cfg m))
  (define exts (client-hello-extensions ch))
  (define key (cdr identity))
  (define suite (hs12s-suite hs0))
  (define client-random (hs12s-client-random hs0))
  (define srandom (server-random m))
  ;; RFC 6066 §8: the configured OCSP response to a client that asks for one,
  ;; as CertificateStatus after Certificate; not in a renegotiation, whose
  ;; certificate the client has seen
  (define staple (and (not (hs12s-reneg hs0))
                      (tls-config-ocsp-staple cfg)
                      (let ([b (find-ext exts EXT-STATUS-REQUEST)]) (and b (parse-status-request b)))
                      (tls-config-ocsp-staple cfg)))
  (define m1 (send-handshake m (encode-server-hello (server-hello VERSION-TLS12 srandom #"" (suite12-id suite) 0
                                                                  (server-hello-exts hs0 #:ticket? (hs12s-issue-ticket? hs0)
                                                                                     #:status? (and staple #t))))))
  ;; Certificate, CertificateStatus
  (define m2 (let ([m2 (send-handshake m1 (encode-certificate12 (certificate12 (car identity))))])
               (if staple (send-handshake m2 (encode-certificate-status (certificate-status staple))) m2)))
  ;; ServerKeyExchange
  (define kx (suite12-kx suite))
  (define group (if (eq? kx 'dhe) (ffdhe-prime 2048) (choose-ecdhe-group cfg exts)))
  (define-values (priv pub) (if (eq? kx 'dhe) ((tls-config-dh-generate cfg) group) (ecdhe-generate group (lambda (n) (machine-random m n)))))
  (define params (if (eq? kx 'dhe) (dhe-params group (bytes 2) pub) (ecdhe-params group pub)))
  (define client-sigalgs (let ([b (find-ext exts EXT-SIGNATURE-ALGORITHMS)]) (and b (parse-signature-algorithms b))))
  (define scheme (choose-sig-scheme key 'tls12 client-sigalgs))
  (define signed (server-key-exchange-signed-content client-random srandom (encode-kx-params params)))
  (define sig ((tls-config-sign cfg) key scheme signed))
  (define m3 (send-handshake m2 (encode-server-key-exchange params scheme sig)))
  ;; CertificateRequest, if configured (or asked for by the renegotiation)
  (define request? (and (hs12s-client-cert hs0) #t))
  (define m4
    (if request?
        (send-handshake m3 (encode-certificate-request12
                            (certificate-request12 '(64 1)   ; ecdsa_sign, rsa_sign
                                                   (tls-config-sig-schemes cfg)
                                                   (tls-config-client-ca-names cfg))))
        m3))
  ;; ServerHelloDone
  (define m5 (send-handshake m4 (encode-server-hello-done)))
  (define hs (struct-copy hs12s hs0 [server-random srandom] [group group] [priv priv] [request-cert? request?]))
  (define m6 (struct-copy machine m5 [hs hs]))
  (if request?
      (transition m6 'wait-client-certificate on-client-certificate)
      (transition m6 'wait-client-key-exchange on-client-key-exchange)))

(define (choose-ecdhe-group cfg exts)
  (define offered (let ([b (find-ext exts EXT-SUPPORTED-GROUPS)]) (and b (parse-supported-groups b))))
  (or (and offered (for/first ([g (in-list (tls-config-groups cfg))] #:when (and (ecdhe-group? g) (memv g offered))) g))
      GROUP-X25519))

;; =====================================================================
;; full handshake: the client flight
;; =====================================================================
;; One state per message, so that none can come twice: a Certificate if we
;; asked for one, then the ClientKeyExchange. A client that has no certificate
;; must send an empty Certificate (RFC 5246 §7.4.6); one that leaves it out is
;; taken to have none.
(define (on-client-certificate m raw)
  (cond
    [(= (handshake-type raw) HS-CERTIFICATE)
     (define ders (certificate12-ders (decode-certificate12 (handshake-body raw))))
     (transition (add-transcript (struct-copy machine m [hs (struct-copy hs12s (machine-hs m) [client-ders ders])]) raw)
                 'wait-client-key-exchange on-client-key-exchange)]
    [else (on-client-key-exchange m raw)]))

(define (on-client-key-exchange m raw)
  (unless (= (handshake-type raw) HS-CLIENT-KEY-EXCHANGE)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ClientKeyExchange, got ~a" (handshake-type raw))))
  (define hs (machine-hs m))
  (define cfg (machine-cfg m))
  (define suite (hs12s-suite hs))
  (define prf-alg (suite12-prf suite))
  (define kx (suite12-kx suite))
  (define cke (decode-client-key-exchange (handshake-body raw) kx))
  (define client-pub (client-key-exchange-public cke))
  (define pms (if (eq? kx 'dhe) (dh-shared (hs12s-group hs) (hs12s-priv hs) client-pub)
                  (ecdhe-shared (hs12s-group hs) (hs12s-priv hs) client-pub)))
  (define m1 (add-transcript m raw))
  ;; EMS session hash covers CH..ClientKeyExchange
  (define master
    (if (hs12s-ems? hs)
        (extended-master-secret12 prf-alg pms (transcript-hash-of m1))
        (master-secret12 prf-alg pms (hs12s-client-random hs) (hs12s-server-random hs))))
  (define keys (key-block12 suite master (hs12s-client-random hs) (hs12s-server-random hs)))
  (define m1k (emit-keylog m1 (lambda () (list (keylog-line12 (hs12s-client-random hs) master)))))
  (define m2 (struct-copy machine m1k [hs (struct-copy hs12s hs [master master] [keys keys]
                                                       [cv-content (transcript-data (machine-transcript m1))])]))
  (cond
    ;; the client authenticated: CertificateVerify over CH..CKE comes next
    [(pair? (hs12s-client-ders hs)) (transition m2 'wait-client-certificate-verify on-client-certificate-verify)]
    [(and (hs12s-request-cert? hs) (eq? (hs12s-client-cert hs) 'require))
     (tls-fail ALERT-HANDSHAKE-FAILURE "client certificate required")]
    [else (expect-client-ccs m2)]))

(define (on-client-certificate-verify m raw)
  (define hs (machine-hs m))
  (unless (= (handshake-type raw) HS-CERTIFICATE-VERIFY)
    (tls-fail ALERT-UNEXPECTED-MESSAGE "expected CertificateVerify"))
  (define cv (decode-certificate-verify (handshake-body raw)))
  ;; RFC 5246 §7.4.8: a scheme from our CertificateRequest
  (unless (memv (certificate-verify-scheme cv) (tls-config-sig-schemes (machine-cfg m)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "client CertificateVerify uses a scheme we did not request"))
  (define pub (with-handlers ([exn:fail? (lambda (e) (tls-fail ALERT-BAD-CERTIFICATE "client certificate does not parse"))])
                (certificate-public-key (car (hs12s-client-ders hs)))))
  (unless (signature-valid? (certificate-verify-scheme cv) pub (hs12s-cv-content hs) (certificate-verify-signature cv))
    (tls-fail ALERT-DECRYPT-ERROR "client CertificateVerify invalid"))
  (expect-client-ccs (add-transcript m raw)))

;; arm the read cipher for the client's ChangeCipherSpec, then read its Finished
(define (expect-client-ccs m)
  (define hs (machine-hs m))
  (transition (arm-read-cipher m (make-cipher12 (hs12s-suite hs) (hs12s-keys hs) 'client (hs12s-etm? hs)))
              'wait-client-finished on-client-finished))

(define (expect-ccs-done m)
  (when (machine-ccs-read-cipher m)
    (tls-fail ALERT-UNEXPECTED-MESSAGE "Finished before ChangeCipherSpec")))
(define (on-client-finished m raw)
  (unless (= (handshake-type raw) HS-FINISHED)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected client Finished, got ~a" (handshake-type raw))))
  (expect-ccs-done m)
  (define hs (machine-hs m))
  (define suite (hs12s-suite hs))
  (define prf-alg (suite12-prf suite))
  (define master (hs12s-master hs))
  (define expected (verify-data12 prf-alg master 'client (transcript-hash-of m)))
  (define cfin (finished-data (decode-finished (handshake-body raw))))
  (unless (ct-equal? expected cfin) (tls-fail ALERT-DECRYPT-ERROR "client Finished mismatch"))
  (define m1 (struct-copy machine (add-transcript m raw) [hs (struct-copy hs12s hs [first-finished cfin] [client-finished cfin])]))
  (await-decision m1
                  (tls-peer-identity 'server 'tls12 (hs12s-client-ders hs) #f (hs12s-sni hs) #f (hs12s-when hs))
                  on-decision))

;; =====================================================================
;; the caller's decision -> the server's final flight
;; =====================================================================
(define (on-decision m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (define cfg (machine-cfg m))
     (define suite (hs12s-suite hs))
     (define prf-alg (suite12-prf suite))
     (define master (hs12s-master hs))
     ;; NewSessionTicket (plaintext, before the server CCS, in the Finished hash)
     (define m1
       (cond
         [(hs12s-issue-ticket? hs)
          (define t (ticket12 (suite12-id suite) (hs12s-ems? hs) (hs12s-etm? hs) (inexact->exact (floor (machine-now m)))
                              master (hs12s-alpn hs) (hs12s-sni hs) (hs12s-client-ders hs)))
          (define ticket (seal-ticket12 (tls-config-ticket-key cfg) (machine-random m 12) t))
          ;; the ticket holds the client's certificate list; when that makes
          ;; it too large for the message, the server sends the empty ticket
          ;; that RFC 5077 §3.3 has for "no ticket after all" (the ServerHello
          ;; already announced the message)
          (send-handshake m (encode-new-session-ticket12
                             (if (> (bytes-length ticket) TICKET-FIELD-MAX)
                                 (new-session-ticket12 0 #"")
                                 (new-session-ticket12 7200 ticket))))]
         [else m]))
     ;; ChangeCipherSpec, then the encrypted server Finished
     (define m2 (set-write-cipher (send-record m1 CT-CHANGE-CIPHER-SPEC CCS-BODY) (make-cipher12 suite (hs12s-keys hs) 'server (hs12s-etm? hs))))
     (define sfin (verify-data12 prf-alg master 'server (transcript-hash-of m2)))
     (define m3 (send-handshake m2 (encode-finished (finished sfin))))
     (establish m3 hs (tls-accept-verified? decision) #:svd sfin)]))

;; =====================================================================
;; resumption: ServerHello + CCS + Finished first, then the client's
;; =====================================================================
(define (server12-resume m ch hs0 t)
  (define suite (hs12s-suite hs0))
  (define prf-alg (suite12-prf suite))
  (define client-random (hs12s-client-random hs0))
  (define master (ticket12-master t))
  (define srandom (server-random m))
  (define m1 (send-handshake m (encode-server-hello (server-hello VERSION-TLS12 srandom (client-hello-session-id ch) (suite12-id suite) 0
                                                                  (server-hello-exts hs0 #:ticket? #f)))))
  (define keys (key-block12 suite master client-random srandom))
  (define m1k (emit-keylog m1 (lambda () (list (keylog-line12 client-random master)))))
  ;; server CCS + Finished; the server Finished is the first on the wire (D3)
  (define m2 (set-write-cipher (send-record m1k CT-CHANGE-CIPHER-SPEC CCS-BODY) (make-cipher12 suite keys 'server (hs12s-etm? hs0))))
  (define sfin (verify-data12 prf-alg master 'server (transcript-hash-of m2)))
  (define m3 (send-handshake m2 (encode-finished (finished sfin))))
  ;; then the client's CCS + Finished
  (define hs (struct-copy hs12s hs0 [server-random srandom] [client-ders (ticket12-peer-certs t)]
                          [master master] [keys keys] [first-finished sfin] [issue-ticket? #f]))
  (define m4 (arm-read-cipher (struct-copy machine m3 [hs hs]) (make-cipher12 suite keys 'client (hs12s-etm? hs0))))
  (transition m4 'wait-client-finished-resume on-client-finished-resume))

(define (on-client-finished-resume m raw)
  (unless (= (handshake-type raw) HS-FINISHED)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected client Finished (resume), got ~a" (handshake-type raw))))
  (expect-ccs-done m)
  (define hs (machine-hs m))
  (define suite (hs12s-suite hs))
  (define prf-alg (suite12-prf suite))
  (define master (hs12s-master hs))
  (define expected (verify-data12 prf-alg master 'client (transcript-hash-of m)))
  (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
    (tls-fail ALERT-DECRYPT-ERROR "client Finished mismatch (resume)"))
  (define m1 (struct-copy machine (add-transcript m raw) [hs (struct-copy hs12s hs [client-finished expected])]))
  (await-decision m1
                  (tls-peer-identity 'server 'tls12 (hs12s-client-ders hs) #t (hs12s-sni hs) #f (hs12s-when hs))
                  on-decision-resume))

(define (on-decision-resume m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (establish m hs (tls-accept-verified? decision) #:svd (hs12s-first-finished hs) #:resumed? #t)]))

(define (establish m hs verified? #:svd svd #:resumed? [resumed? #f])
  (conn12-establish m (hs12s-suite hs) (hs12s-master hs) (hs12s-alpn hs) (hs12s-sni hs)
                    (hs12s-client-ders hs) verified? (hs12s-first-finished hs)
                    #:cvd (hs12s-client-finished hs) #:svd svd
                    #:ems? (hs12s-ems? hs) #:secure-reneg? (hs12s-secure-reneg? hs) #:resumed? resumed?
                    #:client-random (hs12s-client-random hs) #:server-random (hs12s-server-random hs)))

;; =====================================================================
;; renegotiation: asking an open connection's client for its certificate
;; =====================================================================
;; tls-input-request-client-auth on an open TLS 1.2 server connection: send
;; a HelloRequest (protected by the current cipher, never in a transcript)
;; and wait, still open, for the client's ClientHello; the connection is
;; renegotiated with a CertificateRequest, the client's answer reaching the
;; caller as a 'renegotiation peer-identity. Without RFC 5746 on the
;; client's side nothing is sent and the request is reported declined.
(define (server12-request-client-auth m require?)
  (define c (machine-conn m))
  (cond
    [(not (conn12-secure-reneg? c)) (emit m (tls-renegotiation-declined 'insecure-peer))]
    [else
     (define m1 (send-handshake/no-transcript m (encode-hello-request)))
     (struct-copy machine m1 [state 'reneg-wait-client-hello] [on-message (make-on-reneg-client-hello require?)])]))

(define ((make-on-reneg-client-hello require?) m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-CLIENT-HELLO)
     (define ch (decode-client-hello (handshake-body raw)))
     (define c (machine-conn m))
     ;; this handshake asks for the certificate the caller wants
     (server12-begin (add-transcript (conn12-reenter m) raw) raw ch #:reneg c
                     #:client-cert (if require? 'require 'request))]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ClientHello after HelloRequest, got ~a" type))]))

;; the client answered the HelloRequest with a no_renegotiation warning:
;; back to the plain open state
(define (server12-renegotiation-declined m)
  (emit (struct-copy machine m [state 'open] [on-message conn12-on-message])
        (tls-renegotiation-declined 'peer-declined)))
