#lang racket/base

;; The TLS 1.2 server continuation, reached from server13.rkt when the
;; ClientHello offers no TLS 1.3 suite we accept but a 1.2 suite our key can
;; serve. One handler per protocol state over the machine value.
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

(provide server12-begin)

(struct hs12s (suite client-random server-random ems? etm? alpn resuming?
               group priv request-cert?                  ; chosen during ServerHello
               client-ders cv-content                    ; the client's flight
               master keys first-finished issue-ticket?)
  #:transparent)

;; the first of our 1.2 suites the client offered that our key can serve
(define (select-suite12 cfg ch)
  (define key-type (car (cdr (identity-of cfg ch))))   ; identity-of -> (cons cert-ders key)
  (for/first ([s (in-list (tls-config-suites12 cfg))]
              #:when (and (memv s (client-hello-cipher-suites ch))
                          (let ([x (suite12-ref s)]) (and x (suite12-servable? x key-type)))))
    (suite12-ref s)))
(define (identity-of cfg ch)
  (define exts (client-hello-extensions ch))
  (define name (let ([b (find-ext exts EXT-SERVER-NAME)]) (and b (parse-server-name b))))
  (cdr (or (and name (tls-config-sni-select cfg) (let ([id ((tls-config-sni-select cfg) name)]) (and id (cons name id))))
           (let ([id (tls-config-identity cfg)]) (and id (cons name id)))
           (error 'tls-step "server configuration has no identity"))))

;; reached from server13 with the machine's transcript holding the ClientHello
(define (server12-begin m raw ch)
  (define cfg (machine-cfg m))
  (define suite (select-suite12 cfg ch))
  (unless suite (tls-fail ALERT-HANDSHAKE-FAILURE "no common cipher suite"))
  (define exts (client-hello-extensions ch))
  (define ems? (has-ext? exts EXT-EXTENDED-MASTER-SECRET))
  (define etm? (and (suite12-cbc? suite) (has-ext? exts EXT-ENCRYPT-THEN-MAC)))
  (define client-alpn (let ([b (find-ext exts EXT-ALPN)]) (and b (parse-alpn-list b))))
  (define alpn (and client-alpn (for/first ([p (in-list (tls-config-alpn cfg))] #:when (member p client-alpn)) p)))
  (when (and client-alpn (not alpn) (tls-config-alpn-required? cfg))
    (tls-fail ALERT-NO-APPLICATION-PROTOCOL "no application protocol in common"))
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
  (define resume?
    (and t (= (ticket12-suite t) (suite12-id suite)) (eq? (ticket12-ems? t) ems?) (eq? (ticket12-etm? t) etm?)
         (< (- (machine-now m) (ticket12-issued-ms t)) (* 1000 7200))))
  (cond
    [resume? (server12-resume m0 ch suite ems? etm? alpn t)]
    [else (server12-full m0 ch suite ems? etm? alpn issue?)]))

;; =====================================================================
;; full handshake: the server flight
;; =====================================================================
(define (server12-full m ch suite ems? etm? alpn issue-ticket?)
  (define cfg (machine-cfg m))
  (define exts (client-hello-extensions ch))
  (define identity (identity-of cfg ch))
  (define key (cdr identity))
  (define prf-alg (suite12-prf suite))
  (define client-random (client-hello-random ch))
  ;; ServerHello.random carries the 1.3 downgrade sentinel when 1.3 was possible
  (define server-random
    (let ([r (machine-random m 32)])
      (if (memq 'tls13 (tls-config-versions cfg))
          (bytes-append (subbytes r 0 24) DOWNGRADE-TLS12)
          r)))
  (define sh-exts
    (append (if ems? (list (make-ext-empty EXT-EXTENDED-MASTER-SECRET)) '())
            (if etm? (list (make-ext-empty EXT-ENCRYPT-THEN-MAC)) '())
            (if alpn (list (make-ext-alpn (list alpn))) '())
            (if issue-ticket? (list (make-ext-session-ticket #"")) '())
            (list (make-ext-renegotiation-info #""))))
  (define m1 (send-handshake m (encode-server-hello (server-hello VERSION-TLS12 server-random #"" (suite12-id suite) 0 sh-exts))))
  ;; Certificate
  (define m2 (send-handshake m1 (encode-certificate12 (certificate12 (car identity)))))
  ;; ServerKeyExchange
  (define kx (suite12-kx suite))
  (define group (if (eq? kx 'dhe) (ffdhe-prime 2048) (choose-ecdhe-group cfg exts)))
  (define-values (priv pub) (if (eq? kx 'dhe) ((tls-config-dh-generate cfg) group) (ecdhe-generate group (lambda (n) (machine-random m n)))))
  (define params (if (eq? kx 'dhe) (dhe-params group (bytes 2) pub) (ecdhe-params group pub)))
  (define client-sigalgs (let ([b (find-ext exts EXT-SIGNATURE-ALGORITHMS)]) (and b (parse-signature-algorithms b))))
  (define scheme (choose-sig-scheme key 'tls12 client-sigalgs))
  (define signed (server-key-exchange-signed-content client-random server-random (encode-kx-params params)))
  (define sig ((tls-config-sign cfg) key scheme signed))
  (define m3 (send-handshake m2 (encode-server-key-exchange params scheme sig)))
  ;; CertificateRequest, if configured
  (define request? (and (tls-config-client-cert cfg) #t))
  (define m4
    (if request?
        (send-handshake m3 (encode-certificate-request12
                            (certificate-request12 '(64 1)   ; ecdsa_sign, rsa_sign
                                                   (tls-config-sig-schemes cfg)
                                                   (tls-config-client-ca-names cfg))))
        m3))
  ;; ServerHelloDone
  (define m5 (send-handshake m4 (encode-server-hello-done)))
  (define hs (hs12s suite client-random server-random ems? etm? alpn #f group priv request?
                    '() #f #f #f #f issue-ticket?))
  (transition (struct-copy machine m5 [hs hs]) 'wait-client-flight on-client-flight))

(define (choose-ecdhe-group cfg exts)
  (define offered (let ([b (find-ext exts EXT-SUPPORTED-GROUPS)]) (and b (parse-supported-groups b))))
  (or (and offered (for/first ([g (in-list (tls-config-groups cfg))] #:when (and (ecdhe-group? g) (memv g offered))) g))
      GROUP-X25519))

;; =====================================================================
;; full handshake: the client flight
;; =====================================================================
(define (on-client-flight m raw)
  (define type (handshake-type raw))
  (define hs (machine-hs m))
  (cond
    [(= type HS-CERTIFICATE)
     (define ders (certificate12-ders (decode-certificate12 (handshake-body raw))))
     (transition (add-transcript (struct-copy machine m [hs (struct-copy hs12s hs [client-ders ders])]) raw) 'wait-client-flight on-client-flight)]
    [(= type HS-CLIENT-KEY-EXCHANGE)
     (on-client-key-exchange m raw)]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected Certificate or ClientKeyExchange, got ~a" type))]))

(define (on-client-key-exchange m raw)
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
  (define m2 (struct-copy machine m1 [hs (struct-copy hs12s hs [master master] [keys keys]
                                                      [cv-content (transcript-data (machine-transcript m1))])]))
  (cond
    ;; the client authenticated: CertificateVerify over CH..CKE comes next
    [(pair? (hs12s-client-ders hs)) (transition m2 'wait-client-certificate-verify on-client-certificate-verify)]
    [(and (hs12s-request-cert? hs) (eq? (tls-config-client-cert cfg) 'require))
     (tls-fail ALERT-HANDSHAKE-FAILURE "client certificate required")]
    [else (expect-client-ccs m2)]))

(define (on-client-certificate-verify m raw)
  (define hs (machine-hs m))
  (unless (= (handshake-type raw) HS-CERTIFICATE-VERIFY)
    (tls-fail ALERT-UNEXPECTED-MESSAGE "expected CertificateVerify"))
  (define cv (decode-certificate-verify (handshake-body raw)))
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

(define (on-client-finished m raw)
  (unless (= (handshake-type raw) HS-FINISHED)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected client Finished, got ~a" (handshake-type raw))))
  (define hs (machine-hs m))
  (define suite (hs12s-suite hs))
  (define prf-alg (suite12-prf suite))
  (define master (hs12s-master hs))
  (define expected (verify-data12 prf-alg master 'client (transcript-hash-of m)))
  (define cfin (finished-data (decode-finished (handshake-body raw))))
  (unless (ct-equal? expected cfin) (tls-fail ALERT-DECRYPT-ERROR "client Finished mismatch"))
  (define m1 (struct-copy machine (add-transcript m raw) [hs (struct-copy hs12s hs [first-finished cfin])]))
  (await-decision m1
                  (tls-peer-identity 'server 'tls12 (hs12s-client-ders hs) #f (tls-config-server-name (machine-cfg m)) #f 'handshake)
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
                              master (hs12s-alpn hs) (tls-config-server-name cfg) (hs12s-client-ders hs)))
          (define ticket (seal-ticket12 (tls-config-ticket-key cfg) (machine-random m 12) t))
          (send-handshake m (encode-new-session-ticket12 (new-session-ticket12 7200 ticket)))]
         [else m]))
     ;; ChangeCipherSpec, then the encrypted server Finished
     (define m2 (set-write-cipher (send-record m1 CT-CHANGE-CIPHER-SPEC CCS-BODY) (make-cipher12 suite (hs12s-keys hs) 'server (hs12s-etm? hs))))
     (define sfin (verify-data12 prf-alg master 'server (transcript-hash-of m2)))
     (define m3 (send-handshake m2 (encode-finished (finished sfin))))
     (conn12-establish m3 suite master (hs12s-alpn hs) (tls-config-server-name cfg)
                       (hs12s-client-ders hs) (tls-accept-verified? decision)
                       (hs12s-first-finished hs))]))

;; =====================================================================
;; resumption: ServerHello + CCS + Finished first, then the client's
;; =====================================================================
(define (server12-resume m ch suite ems? etm? alpn t)
  (define cfg (machine-cfg m))
  (define prf-alg (suite12-prf suite))
  (define client-random (client-hello-random ch))
  (define master (ticket12-master t))
  (define server-random
    (let ([r (machine-random m 32)])
      (if (memq 'tls13 (tls-config-versions cfg)) (bytes-append (subbytes r 0 24) DOWNGRADE-TLS12) r)))
  (define sh-exts
    (append (if ems? (list (make-ext-empty EXT-EXTENDED-MASTER-SECRET)) '())
            (if etm? (list (make-ext-empty EXT-ENCRYPT-THEN-MAC)) '())
            (if alpn (list (make-ext-alpn (list alpn))) '())
            (list (make-ext-renegotiation-info #""))))
  (define m1 (send-handshake m (encode-server-hello (server-hello VERSION-TLS12 server-random (client-hello-session-id ch) (suite12-id suite) 0 sh-exts))))
  (define keys (key-block12 suite master client-random server-random))
  ;; server CCS + Finished; the server Finished is the first on the wire (D3)
  (define m2 (set-write-cipher (send-record m1 CT-CHANGE-CIPHER-SPEC CCS-BODY) (make-cipher12 suite keys 'server etm?)))
  (define sfin (verify-data12 prf-alg master 'server (transcript-hash-of m2)))
  (define m3 (send-handshake m2 (encode-finished (finished sfin))))
  ;; then the client's CCS + Finished
  (define m4 (arm-read-cipher (struct-copy machine m3 [hs (hs12s suite client-random server-random ems? etm? alpn #t
                                                                 #f #f #f (ticket12-peer-certs t) #f master keys sfin #f)])
                              (make-cipher12 suite keys 'client etm?)))
  (transition m4 'wait-client-finished-resume on-client-finished-resume))

(define (on-client-finished-resume m raw)
  (unless (= (handshake-type raw) HS-FINISHED)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected client Finished (resume), got ~a" (handshake-type raw))))
  (define hs (machine-hs m))
  (define suite (hs12s-suite hs))
  (define prf-alg (suite12-prf suite))
  (define master (hs12s-master hs))
  (define expected (verify-data12 prf-alg master 'client (transcript-hash-of m)))
  (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
    (tls-fail ALERT-DECRYPT-ERROR "client Finished mismatch (resume)"))
  (define m1 (add-transcript m raw))
  (await-decision m1
                  (tls-peer-identity 'server 'tls12 (hs12s-client-ders hs) #t (tls-config-server-name (machine-cfg m)) #f 'handshake)
                  on-decision-resume))

(define (on-decision-resume m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (conn12-establish m (hs12s-suite hs) (hs12s-master hs) (hs12s-alpn hs) (tls-config-server-name (machine-cfg m))
                       (hs12s-client-ders hs) (tls-accept-verified? decision) (hs12s-first-finished hs) #:resumed? #t)]))
