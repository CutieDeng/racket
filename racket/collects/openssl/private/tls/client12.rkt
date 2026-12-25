#lang racket/base

;; The TLS 1.2 client continuation (RFC 5246 + RFC 5288 GCM + RFC 7905
;; ChaCha20 + RFC 7627 extended master secret + RFC 7366 encrypt-then-MAC +
;; RFC 5077 tickets + RFC 5746 secure renegotiation), reached from
;; client13.rkt when the ServerHello negotiates TLS 1.2, and again from the
;; open connection when the server sends a HelloRequest. One handler per
;; protocol state over the machine value.
;;
;; The decision point (RFC-wise, the server has proved possession of its key
;; through the ServerKeyExchange signature) is ServerHelloDone for a full
;; handshake and the server Finished for a resumption: the chain is handed out
;; as a peer-identity event, and the caller's accept sends the client's flight.

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "crypto.rkt"
         "core.rkt"
         "conn12.rkt"
         "../rktcrypto-x509.rkt"
         "../rktcrypto-ffi.rkt")

(provide client12-begin
         client12-renegotiate)

;; what the ServerHello settled, carried through the 1.2 states; reneg: the
;; open connection's conn12 when this handshake is a renegotiation, else #f;
;; status?: we asked for the certificate's status and the server took it up
(struct hs12c (suite client-random server-random ems? etm? alpn resuming? secure-reneg? reneg status?
               peer-ders staple ske cert-sigalgs          ; collected during the server flight
               group server-pub kx                        ; from the ServerKeyExchange
               master keys first-finished verified?)      ; after the client flight; verified? = the caller's verdict
  #:transparent)

(define (hs12c-when hs) (if (hs12c-reneg hs) 'renegotiation 'handshake))
;; RFC 5246 §7.4.9: a Finished is read under the new cipher; the armed read
;; cipher still pending means no ChangeCipherSpec came
(define (expect-ccs-done m)
  (when (machine-ccs-read-cipher m)
    (tls-fail ALERT-UNEXPECTED-MESSAGE "Finished before ChangeCipherSpec")))

;; reached from client13 with the machine's transcript already holding the
;; ClientHello; `raw` is the ServerHello and `sh` its decoded form. In a
;; renegotiation (`reneg` = the open connection) the transcript holds the
;; renegotiation ClientHello.
(define (client12-begin m raw sh client-random session-id #:reneg [reneg #f])
  (define cfg (machine-cfg m))
  (define exts (server-hello-extensions sh))
  (define suite (let ([s (suite12-ref (server-hello-cipher-suite sh))])
                  (unless (and s (memv (suite12-id s) (tls-config-suites12 cfg)))
                    (tls-fail ALERT-ILLEGAL-PARAMETER "server selected a TLS 1.2 suite we did not offer"))
                  s))
  (define ems? (has-ext? exts EXT-EXTENDED-MASTER-SECRET))
  (define etm? (and (suite12-cbc? suite) (has-ext? exts EXT-ENCRYPT-THEN-MAC)))
  ;; RFC 7301 §3.2: the selected protocol is one we offered
  (define alpn
    (let ([b (find-ext exts EXT-ALPN)])
      (cond
        [(not b) #f]
        [(null? (tls-config-alpn cfg)) (tls-fail ALERT-UNSUPPORTED-EXTENSION "ALPN selected but not offered")]
        [else (define p (parse-alpn-selected b))
              (unless (member p (tls-config-alpn cfg)) (tls-fail ALERT-ILLEGAL-PARAMETER "server selected an ALPN protocol we did not offer"))
              p])))
  ;; renegotiation_info (RFC 5746 §3.5): empty in the initial handshake, the
  ;; two previous verify_data in a renegotiation; its absence in a
  ;; renegotiation is fatal
  (define ri (let ([b (find-ext exts EXT-RENEGOTIATION-INFO)]) (and b (parse-renegotiation-info b))))
  (cond
    [reneg
     (unless (and ri (equal? ri (bytes-append (conn12-cvd reneg) (conn12-svd reneg))))
       (tls-fail ALERT-HANDSHAKE-FAILURE "ServerHello renegotiation_info does not match the previous Finished"))
     (when (conn12-ems? reneg)
       (unless ems? (tls-fail ALERT-HANDSHAKE-FAILURE "renegotiation without extended_master_secret")))]
    [else
     (when (and ri (positive? (bytes-length ri)))
       (tls-fail ALERT-HANDSHAKE-FAILURE "non-empty renegotiation_info in the initial ServerHello"))])
  (define secure-reneg? (and ri #t))
  ;; RFC 6066 §8: with status_request in its ServerHello the server may send
  ;; CertificateStatus. Our renegotiation ClientHello does not ask for it.
  (define status? (and (not reneg) (tls-config-ocsp-request? cfg) (has-ext? exts EXT-STATUS-REQUEST)))
  (define offered (tls-config-session cfg))
  (define resuming?
    (and (tls-session12? offered)
         (session-offerable? offered)        ; else its ticket was not in the ClientHello
         (positive? (bytes-length session-id))
         (equal? (server-hello-session-id sh) session-id)))
  ;; the transcript continues in raw bytes, hashed under the suite's PRF digest
  (define m1 (struct-copy machine (add-transcript (struct-copy machine m [version 'tls12] [transcript (transcript-with-alg (machine-transcript m) (suite12-prf suite))]) raw)
                          [reader (reader-with-mode (machine-reader m) 'tls12)]))
  (define server-random (server-hello-random sh))
  (define hs (hs12c suite client-random server-random ems? etm? alpn resuming? secure-reneg? reneg status?
                    '() #f #f #f #f #f #f #f #f #f #f))
  (cond
    [resuming?
     (unless (= (suite12-id suite) (tls-session12-suite offered))
       (tls-fail ALERT-ILLEGAL-PARAMETER "resumed session with a different cipher suite"))
     (unless (eq? ems? (tls-session12-ems? offered))
       (tls-fail ALERT-HANDSHAKE-FAILURE "extended_master_secret mismatch on resumption"))
     ;; the server sends [NewSessionTicket] CCS Finished first; read them, then
     ;; the caller decides, then we answer with our CCS + Finished
     (define keys (key-block12 suite (tls-session12-master offered) client-random server-random))
     (define m2 (arm-read-cipher (struct-copy machine m1 [hs (struct-copy hs12c hs [master (tls-session12-master offered)] [keys keys]
                                                                       [peer-ders (tls-session12-peer-certs offered)])])
                                 (make-cipher12 suite keys 'server etm?)))
     (transition m2 'wait-server-finished-resume on-ticket-or-finished-resume)]
    [else (transition (struct-copy machine m1 [hs hs]) 'wait-server-certificate on-server-certificate)]))

;; the client answers this handshake's CertificateRequest with a certificate
;; and a signature: the server asked, and we have an identity
(define (client-signs? m hs)
  (define identity (tls-config-identity (machine-cfg m)))
  (and (hs12c-cert-sigalgs hs) identity (pair? (car identity))))

;; =====================================================================
;; full handshake: the server flight
;; =====================================================================
;; One state per message, in the order of RFC 5246 §7.3 and RFC 6066 §8:
;; Certificate, an optional CertificateStatus (when both sides agreed on it),
;; ServerKeyExchange, an optional CertificateRequest, ServerHelloDone. No
;; message can come twice, so what is kept of the flight before the server is
;; authenticated is bounded by the handshake limit on each message.
(define (on-server-certificate m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-CERTIFICATE)
     (define certs (certificate12-ders (decode-certificate12 (handshake-body raw))))
     (when (null? certs) (tls-fail ALERT-HANDSHAKE-FAILURE "server sent no certificate"))
     (define hs (machine-hs m))
     (define m1 (server-flight-add m raw (struct-copy hs12c hs [peer-ders certs])))
     (if (hs12c-status? hs)
         (transition m1 'wait-certificate-status-or-key-exchange on-certificate-status-or-key-exchange)
         (transition m1 'wait-server-key-exchange on-server-key-exchange))]
    [else (other-than m type "Certificate")]))

;; the server may leave CertificateStatus out although it agreed to it
(define (on-certificate-status-or-key-exchange m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-CERTIFICATE-STATUS)
     (define staple (certificate-status-ocsp (decode-certificate-status (handshake-body raw))))
     (transition (server-flight-add m raw (struct-copy hs12c (machine-hs m) [staple staple]))
                 'wait-server-key-exchange on-server-key-exchange)]
    [else (on-server-key-exchange m raw)]))

(define (on-server-key-exchange m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-SERVER-KEY-EXCHANGE)
     (transition (server-flight-add m raw (struct-copy hs12c (machine-hs m) [ske raw]))
                 'wait-certificate-request-or-done on-certificate-request-or-done)]
    [else (other-than m type "ServerKeyExchange")]))

(define (on-certificate-request-or-done m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-CERTIFICATE-REQUEST)
     (define cr (decode-certificate-request12 (handshake-body raw)))
     (transition (server-flight-add m raw (struct-copy hs12c (machine-hs m) [cert-sigalgs (certificate-request12-sigalgs cr)]))
                 'wait-server-hello-done on-server-hello-done)]
    [else (on-server-hello-done m raw)]))

(define (on-server-hello-done m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-SERVER-HELLO-DONE)
     (check-empty-body (handshake-body raw) "ServerHelloDone")
     (server-hello-done (add-transcript m raw))]
    [else (other-than m type "ServerHelloDone")]))

(define (server-flight-add m raw hs)
  (struct-copy machine (add-transcript m raw) [hs hs]))

;; a message other than the one the state is for: RFC 5246 §7.4.1.1 has a
;; HelloRequest during a handshake ignored (it never enters the transcript);
;; anything else is an error
(define (other-than m type expected)
  (cond
    [(= type HS-HELLO-REQUEST) m]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ~a, got handshake message ~a" expected type))]))

(define (server-hello-done m0)
  (define hs (machine-hs m0))
  ;; before any work on the server's flight
  (define m (if (and (hs12c-reneg hs) (client-signs? m0 hs)) (count-client-auth m0) m0))
  (define cfg (machine-cfg m))
  (define suite (hs12c-suite hs))
  (define kx (suite12-kx suite))
  (define ske (decode-server-key-exchange (handshake-body (hs12c-ske hs)) kx))
  (define params (server-key-exchange-params ske))
  ;; the group, and the server's public value
  (define-values (group server-pub)
    (cond
      [(ecdhe-params? params)
       (unless (and (ecdhe-group? (ecdhe-params-group params)) (memv (ecdhe-params-group params) (tls-config-groups cfg)))
         (tls-fail ALERT-ILLEGAL-PARAMETER "ServerKeyExchange: a curve we did not offer"))
       (values (ecdhe-params-group params) (ecdhe-params-public params))]
      [else
       (define p (dh-group-of (dhe-params-p params) (dhe-params-g params)))
       (unless p (tls-fail ALERT-INSUFFICIENT-SECURITY "server DH parameters are not an RFC 7919 group"))
       (values p (dhe-params-public params))]))
  ;; verify the signature over client_random || server_random || params
  (define leaf-pub
    (with-handlers ([exn:fail? (lambda (e) (tls-fail ALERT-BAD-CERTIFICATE "server certificate does not parse"))])
      (certificate-public-key (car (hs12c-peer-ders hs)))))
  (define signed (server-key-exchange-signed-content (hs12c-client-random hs) (hs12c-server-random hs)
                                                     (server-key-exchange-params-raw ske)))
  ;; RFC 5246 §7.4.3: the signature uses a scheme we offered
  (unless (memv (server-key-exchange-scheme ske) (tls-config-sig-schemes cfg))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ServerKeyExchange signed with a scheme we did not offer"))
  (unless (signature-valid? (server-key-exchange-scheme ske) leaf-pub signed (server-key-exchange-signature ske))
    (tls-fail ALERT-DECRYPT-ERROR "ServerKeyExchange signature invalid"))
  (define m1 (struct-copy machine m [hs (struct-copy hs12c hs [group group] [server-pub server-pub] [kx kx])]))
  (await-decision m1
                  (tls-peer-identity 'client 'tls12 (hs12c-peer-ders hs) #f (tls-config-server-name cfg) (hs12c-staple hs) (hs12c-when hs))
                  on-decision-full))

;; =====================================================================
;; full handshake: the caller's decision -> the client flight
;; =====================================================================
(define (on-decision-full m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (define cfg (machine-cfg m))
     (define suite (hs12c-suite hs))
     (define prf-alg (suite12-prf suite))
     (define group (hs12c-group hs))
     (define identity (tls-config-identity cfg))
     ;; our ephemeral key and the premaster secret
     (define-values (priv pub)
       (if (ecdhe-group? group) (ecdhe-generate group (lambda (n) (machine-random m n)))
           ((tls-config-dh-generate cfg) group)))
     (define pms (if (ecdhe-group? group) (ecdhe-shared group priv (hs12c-server-pub hs))
                     (dh-shared group priv (hs12c-server-pub hs))))
     ;; client Certificate (empty list when we have none) only if asked
     (define send-cert? (and (hs12c-cert-sigalgs hs) #t))
     (define have-cert? (client-signs? m hs))
     (define m1
       (if send-cert?
           (send-handshake m (encode-certificate12 (certificate12 (if identity (car identity) '()))))
           m))
     ;; ClientKeyExchange
     (define m2 (send-handshake m1 (encode-client-key-exchange (client-key-exchange pub) (hs12c-kx hs))))
     ;; master secret: EMS session hash covers the transcript through CKE
     (define master
       (if (hs12c-ems? hs)
           (extended-master-secret12 prf-alg pms (transcript-hash-of m2))
           (master-secret12 prf-alg pms (hs12c-client-random hs) (hs12c-server-random hs))))
     (define m2k (emit-keylog m2 (lambda () (list (keylog-line12 (hs12c-client-random hs) master)))))
     ;; CertificateVerify over the transcript through CKE
     (define m3
       (cond
         [have-cert?
          (define key (cdr identity))
          (define scheme (choose-sig-scheme key 'tls12 (hs12c-cert-sigalgs hs)))
          (define sig ((tls-config-sign cfg) key scheme (transcript-data (machine-transcript m2k))))
          (send-handshake m2k (encode-certificate-verify (certificate-verify scheme sig)))]
         [else m2k]))
     ;; ChangeCipherSpec, then the encrypted Finished
     (define keys (key-block12 suite master (hs12c-client-random hs) (hs12c-server-random hs)))
     (define m4 (set-write-cipher (send-record m3 CT-CHANGE-CIPHER-SPEC CCS-BODY) (make-cipher12 suite keys 'client (hs12c-etm? hs))))
     (define cfin (verify-data12 prf-alg master 'client (transcript-hash-of m4)))
     (define m5 (send-handshake m4 (encode-finished (finished cfin))))
     ;; the server's second flight is encrypted after its CCS; arm the read cipher
     (define m6 (arm-read-cipher (struct-copy machine m5 [hs (struct-copy hs12c hs [master master] [keys keys] [first-finished cfin]
                                                                   [verified? (tls-accept-verified? decision)])])
                                 (make-cipher12 suite keys 'server (hs12c-etm? hs))))
     (transition m6 'wait-server-finished on-ticket-or-finished)]))

;; =====================================================================
;; full handshake: the server's [NewSessionTicket] + Finished
;; =====================================================================
(define (emit-ticket12 m nst-raw)
  (define hs (machine-hs m))
  (define nst (decode-new-session-ticket12 (handshake-body nst-raw)))
  (cond
    [(zero? (bytes-length (new-session-ticket12-ticket nst))) m]
    ;; a ticket that a later ClientHello could not carry is not kept
    [(> (bytes-length (new-session-ticket12-ticket nst)) SESSION-TICKET-MAX) m]
    [else
     (emit m (tls-session-ticket
              (tls-session12 (new-session-ticket12-ticket nst) (hs12c-master hs) (suite12-id (hs12c-suite hs))
                             (hs12c-ems? hs) (hs12c-alpn hs) (tls-config-server-name (machine-cfg m)) (hs12c-peer-ders hs))))]))

;; at most one NewSessionTicket comes before the Finished (RFC 5077 §3.3)
(define (on-ticket-or-finished m raw)
  (if (= (handshake-type raw) HS-NEW-SESSION-TICKET)
      (transition (emit-ticket12 (add-transcript m raw) raw) 'wait-server-finished on-server-finished)
      (on-server-finished m raw)))
(define (on-server-finished m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-FINISHED)
     (expect-ccs-done m)
     (finish-client m raw #f)]
    [else (other-than m type "server Finished")]))

;; =====================================================================
;; resumption: the server flight first
;; =====================================================================
;; a server that resumes normally does not renew the ticket, but may (RFC 5077
;; §3.3): one NewSessionTicket, read before the server has shown that it knows
;; the session's keys
(define (on-ticket-or-finished-resume m raw)
  (if (= (handshake-type raw) HS-NEW-SESSION-TICKET)
      (transition (emit-ticket12 (add-transcript m raw) raw) 'wait-server-finished-resume on-server-finished-resume)
      (on-server-finished-resume m raw)))
(define (on-server-finished-resume m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-FINISHED)
     (expect-ccs-done m)
     (define hs (machine-hs m))
     (define suite (hs12c-suite hs))
     (define prf-alg (suite12-prf suite))
     (define master (hs12c-master hs))
     (define expected (verify-data12 prf-alg master 'server (transcript-hash-of m)))
     (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
       (tls-fail ALERT-DECRYPT-ERROR "server Finished mismatch (resume)"))
     ;; the server Finished is the first on the wire -> tls-unique (D3); record it
     ;; before it enters the transcript
     (define m1 (add-transcript (struct-copy machine m [hs (struct-copy hs12c hs [first-finished expected])]) raw))
     (define offered (tls-config-session (machine-cfg m)))
     (await-decision m1
                     (tls-peer-identity 'client 'tls12 (tls-session12-peer-certs offered) #t (tls-config-server-name (machine-cfg m)) #f (hs12c-when hs))
                     on-decision-resume)]
    [(= type HS-HELLO-REQUEST) (transition m 'wait-server-finished-resume on-server-finished-resume)]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected server Finished (resume), got ~a" type))]))

(define (on-decision-resume m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (define suite (hs12c-suite hs))
     (define prf-alg (suite12-prf suite))
     (define master (hs12c-master hs))
     ;; our CCS + Finished; the server Finished was first on the wire -> tls-unique
     (define m0 (emit-keylog m (lambda () (list (keylog-line12 (hs12c-client-random hs) master)))))
     (define m1 (set-write-cipher (send-record m0 CT-CHANGE-CIPHER-SPEC CCS-BODY) (make-cipher12 suite (hs12c-keys hs) 'client (hs12c-etm? hs))))
     (define cfin (verify-data12 prf-alg master 'client (transcript-hash-of m1)))
     (define m2 (send-handshake m1 (encode-finished (finished cfin))))
     (define offered (tls-config-session (machine-cfg m)))
     (establish m2 hs (tls-session12-peer-certs offered) (tls-accept-verified? decision)
                #:cvd cfin #:svd (hs12c-first-finished hs) #:resumed? #t)]))

;; =====================================================================
;; finishing a full handshake (server Finished verified)
;; =====================================================================
(define (finish-client m raw resume?)
  (define hs (machine-hs m))
  (define suite (hs12c-suite hs))
  (define prf-alg (suite12-prf suite))
  (define master (hs12c-master hs))
  (define expected (verify-data12 prf-alg master 'server (transcript-hash-of m)))
  (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
    (tls-fail ALERT-DECRYPT-ERROR "server Finished mismatch"))
  ;; the client Finished was the first on the wire -> tls-unique (D3: full handshake)
  (establish (add-transcript m raw) hs (hs12c-peer-ders hs) (hs12c-verified? hs)
             #:cvd (hs12c-first-finished hs) #:svd expected))

(define (establish m hs peer-certs verified? #:cvd cvd #:svd svd #:resumed? [resumed? #f])
  (conn12-establish m (hs12c-suite hs) (hs12c-master hs) (hs12c-alpn hs) (tls-config-server-name (machine-cfg m))
                    peer-certs verified? (hs12c-first-finished hs)
                    #:cvd cvd #:svd svd #:ems? (hs12c-ems? hs) #:secure-reneg? (hs12c-secure-reneg? hs)
                    #:client-random (hs12c-client-random hs) #:server-random (hs12c-server-random hs)
                    #:renegotiate client12-renegotiate #:resumed? resumed?))

;; =====================================================================
;; renegotiation: answering a HelloRequest (RFC 5746 §3.5)
;; =====================================================================
;; A new TLS 1.2-only ClientHello over the open connection: our 1.2 suites,
;; renegotiation_info with the previous client verify_data, no session to
;; resume. The machine re-enters the handshake with a fresh transcript and
;; keeps the record ciphers until the new keys are installed.
(struct reneg12 (client-random conn) #:transparent)

(define (client12-renegotiate m)
  (define cfg (machine-cfg m))
  (define c (machine-conn m))
  (define client-random (machine-random m 32))
  (define suites12 (tls-config-suites12 cfg))
  (define dhe-offered? (ormap (lambda (s) (let ([x (suite12-ref s)]) (and x (suite12-dhe? x)))) suites12))
  (define groups (append (tls-config-groups cfg)
                         (if dhe-offered? (list GROUP-FFDHE2048 GROUP-FFDHE3072 GROUP-FFDHE4096) '())))
  (define exts
    (append
     (list (make-ext-supported-groups groups)
           (make-ext-ec-point-formats)
           (make-ext-signature-algorithms (tls-config-sig-schemes cfg))
           (make-ext-empty EXT-EXTENDED-MASTER-SECRET)
           (make-ext-renegotiation-info (conn12-cvd c))
           (make-ext-empty EXT-ENCRYPT-THEN-MAC)
           (make-ext-session-ticket #""))
     (if (tls-config-server-name cfg) (list (make-ext-server-name (tls-config-server-name cfg))) '())
     (if (pair? (tls-config-alpn cfg)) (list (make-ext-alpn (tls-config-alpn cfg))) '())))
  (define ch (client-hello VERSION-TLS12 client-random #"" suites12 (bytes 0) exts))
  (define m1 (send-handshake (conn12-reenter m) (encode-client-hello ch)))
  (transition (struct-copy machine m1 [hs (reneg12 client-random c)]) 'reneg-wait-server-hello on-reneg-server-hello))

(define (on-reneg-server-hello m raw)
  (define type (handshake-type raw))
  (cond
    [(= type HS-HELLO-REQUEST) (transition m 'reneg-wait-server-hello on-reneg-server-hello)]
    [(= type HS-SERVER-HELLO)
     (define sh (decode-server-hello (handshake-body raw)))
     (unless (= (server-hello-version sh) VERSION-TLS12)
       (tls-fail ALERT-ILLEGAL-PARAMETER "renegotiation ServerHello is not TLS 1.2"))
     (unless (zero? (server-hello-compression sh))
       (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello selects compression"))
     (when (find-ext (server-hello-extensions sh) EXT-SUPPORTED-VERSIONS)
       (tls-fail ALERT-ILLEGAL-PARAMETER "renegotiation ServerHello selects a version"))
     (define r (machine-hs m))
     (client12-begin m raw sh (reneg12-client-random r) #"" #:reneg (reneg12-conn r))]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ServerHello (renegotiation), got ~a" type))]))
