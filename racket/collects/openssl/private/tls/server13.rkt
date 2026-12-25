#lang racket/base

;; The TLS 1.3 server handshake (RFC 8446 §2 and §4) as transitions over
;; the machine value: one handler per protocol state; a handler validates
;; first and sends afterwards.
;;
;; The server flight is built in the previous engine's order and shape.
;; Differences from it, each deliberate: resumption uses self-contained
;; encrypted tickets (ticket.rkt) instead of a table, so a ticket can be
;; used more than once within its lifetime; a ClientHello whose key shares
;; match none of our groups gets a HelloRetryRequest naming a group it
;; supports, instead of a failure without an alert; signature_algorithms
;; is required when we authenticate with a certificate (RFC 8446 §4.2.3);
;; the client's identity (its chain, or none) is always handed out as a
;; peer-identity event for the caller to decide on.

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "crypto.rkt"
         "core.rkt"
         "conn13.rkt"
         "ticket.rkt"
         "server12.rkt"
         "../rktcrypto-ffi.rkt")

(provide server13-start)

;; the server's handshake data
(struct hs13s (client-random
               hrr-group                             ; the group a HelloRetryRequest named, or #f
               hello1                                ; the ClientHello it answered, until the second one arrives
               suite ks resumed? ticket              ; after ServerHello; ticket: the opened ticket13 on resumption
               server-name alpn client-pha?          ; from the ClientHello
               cert-requested? peer-certs            ; the client's flight
               ks-app)
  #:transparent)

(define (offers? cfg v) (and (memq v (tls-config-versions cfg)) #t))

;; nothing is sent before the ClientHello
(define (server13-start m)
  (transition m 'wait-client-hello on-client-hello))

;; =====================================================================
;; ClientHello
;; =====================================================================
;; -> the TLS 1.3 suite to use, or #f when the client does not offer 1.3
;; with a suite we accept
(define (select-suite13 cfg ch)
  (define exts (client-hello-extensions ch))
  (define versions (let ([b (find-ext exts EXT-SUPPORTED-VERSIONS)]) (and b (parse-supported-versions/client b))))
  (and (offers? cfg 'tls13)
       versions (memv VERSION-TLS13 versions)
       (for/first ([s (in-list (client-hello-cipher-suites ch))]
                   #:when (memv s (tls-config-suites13 cfg)))
         (suite13-ref s))))

(define (on-client-hello m raw)
  (unless (= (handshake-type raw) HS-CLIENT-HELLO)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ClientHello, got handshake message ~a" (handshake-type raw))))
  (define ch (decode-client-hello (handshake-body raw)))
  (define cfg (machine-cfg m))
  (define hs0 (machine-hs m))
  (when (and hs0 (hs13s-hello1 hs0))
    (check-second-hello (hs13s-hello1 hs0) ch))
  (define suite (select-suite13 cfg ch))
  ;; RFC 8446 §4.2.1: with supported_versions present only its versions may
  ;; be negotiated; without it, legacy_version (at least 0x0303 here)
  (define versions (let ([b (find-ext (client-hello-extensions ch) EXT-SUPPORTED-VERSIONS)]) (and b (parse-supported-versions/client b))))
  (define tls12-ok?
    (and (offers? cfg 'tls12)
         (if versions (and (memv VERSION-TLS12 versions) #t) (>= (client-hello-version ch) VERSION-TLS12))))
  (cond
    [suite (continue-tls13 m raw ch suite)]
    [(not tls12-ok?) (tls-fail ALERT-PROTOCOL-VERSION "no supported protocol version in common")]
    [(for/or ([s (in-list (client-hello-cipher-suites ch))]) (memv s (tls-config-suites12 cfg)))
     (server12-begin (add-transcript m raw) raw ch)]
    [else (tls-fail ALERT-HANDSHAKE-FAILURE "no common cipher suite")]))

;; RFC 8446 §4.1.2: after a HelloRetryRequest (ours carries no cookie) the
;; client repeats its ClientHello and may change only key_share,
;; pre_shared_key and padding, and drops early_data. In particular the second
;; one selects the version and the suite the retry was made for, never
;; TLS 1.2. encrypted_client_hello is not compared: a client that uses it
;; seals the second ClientHello anew. The order of the extensions is not
;; compared either.
(define (check-second-hello ch1 ch2)
  (define (repeated ch)
    (sort (filter (lambda (e)
                    (not (memv (ext-type e)
                               (list EXT-KEY-SHARE EXT-PRE-SHARED-KEY EXT-EARLY-DATA EXT-PADDING EXT-ENCRYPTED-CLIENT-HELLO))))
                  (client-hello-extensions ch))
          < #:key ext-type))
  (when (has-ext? (client-hello-extensions ch2) EXT-EARLY-DATA)
    (tls-fail ALERT-ILLEGAL-PARAMETER "early_data in the ClientHello after HelloRetryRequest"))
  (unless (and (= (client-hello-version ch1) (client-hello-version ch2))
               (equal? (client-hello-random ch1) (client-hello-random ch2))
               (equal? (client-hello-session-id ch1) (client-hello-session-id ch2))
               (equal? (client-hello-cipher-suites ch1) (client-hello-cipher-suites ch2))
               (equal? (client-hello-compression ch1) (client-hello-compression ch2))
               (equal? (repeated ch1) (repeated ch2)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ClientHello after HelloRetryRequest differs from the first")))

;; the key share to use: (values group peer-public), or (values group #f)
;; when the client supports one of our groups but sent no share for it
(define (choose-key-share cfg ch)
  (define exts (client-hello-extensions ch))
  (define shares (let ([b (find-ext exts EXT-KEY-SHARE)])
                   (if b (parse-key-share/client b) (tls-fail ALERT-MISSING-EXTENSION "ClientHello without key_share"))))
  (define supported (let ([b (find-ext exts EXT-SUPPORTED-GROUPS)])
                      (if b (parse-supported-groups b) (tls-fail ALERT-MISSING-EXTENSION "ClientHello without supported_groups"))))
  ;; RFC 8446 §4.2.8: every share must be for a supported group, one per group
  (for ([s (in-list shares)])
    (unless (memv (car s) supported) (tls-fail ALERT-ILLEGAL-PARAMETER "key_share for a group not in supported_groups")))
  (define with-share (for/first ([g (in-list (tls-config-groups cfg))] #:when (assv g shares)) g))
  (cond
    [with-share (values with-share (cdr (assv with-share shares)))]
    [(for/first ([g (in-list (tls-config-groups cfg))] #:when (memv g supported)) g)
     => (lambda (g) (values g #f))]
    [else (tls-fail ALERT-HANDSHAKE-FAILURE "no common key exchange group")]))

;; the ALPN protocol to answer with, or #f
(define (negotiate-alpn cfg ch)
  (define b (find-ext (client-hello-extensions ch) EXT-ALPN))
  (define offered (and b (parse-alpn-list b)))
  (define chosen (and offered (for/first ([p (in-list (tls-config-alpn cfg))] #:when (member p offered)) p)))
  (when (and offered (not chosen) (tls-config-alpn-required? cfg))
    (tls-fail ALERT-NO-APPLICATION-PROTOCOL "no application protocol in common"))
  chosen)

;; the resumption offer we accept: (values index ticket13), or (values #f #f).
;; A ticket resumes only under the server name it was issued for (RFC 6066
;; §3): the resumed handshake shows no certificate for another one.
(define (accept-psk m ch suite server-name ch-raw)
  (define cfg (machine-cfg m))
  (define exts (client-hello-extensions ch))
  (define key (tls-config-ticket-key cfg))
  (define psk-body (find-ext exts EXT-PRE-SHARED-KEY))
  (define modes (let ([b (find-ext exts EXT-PSK-KEY-EXCHANGE-MODES)]) (and b (parse-psk-key-exchange-modes b))))
  (cond
    [(not psk-body) (values #f #f)]
    [(not modes) (tls-fail ALERT-MISSING-EXTENSION "pre_shared_key without psk_key_exchange_modes")]
    [(not (and key (memv PSK-DHE-KE modes))) (values #f #f)]
    [else
     (define-values (identities binders) (parse-pre-shared-key psk-body))
     (define alg (suite13-hash suite))
     (define truncated (client-hello-truncate ch-raw (psk-binders-length psk-body)))
     ;; the binder covers the transcript so far (message_hash || HRR after a
     ;; retry) and the truncated ClientHello
     (define th (digest alg (bytes-append (transcript-data (machine-transcript m)) truncated)))
     (define now (machine-now m))
     (let loop ([ids identities] [bs binders] [i 0])
       (cond
         [(null? ids) (values #f #f)]
         [else
          (define t (open-ticket13 key (car (car ids))))
          (cond
            [(and t
                  (= (ticket13-suite t) (suite13-id suite))
                  (equal? (ticket13-server-name t) server-name)
                  (< (- now (ticket13-issued-ms t)) (* 1000 (ticket13-lifetime t)))
                  (= (bytes-length (car bs)) (digest-size alg)))
             ;; RFC 8446 §4.2.11.2: a binder that does not verify is fatal
             (unless (ct-equal? (car bs) (ks13-binder alg (ticket13-psk t) th))
               (tls-fail ALERT-DECRYPT-ERROR "PSK binder does not verify"))
             (values i t)]
            [else (loop (cdr ids) (cdr bs) (add1 i))])]))]))

(define (hello-retry-request m raw ch suite group)
  (define hs (machine-hs m))
  (when (and hs (hs13s-hrr-group hs))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ClientHello after HelloRetryRequest still has no usable key share"))
  (define alg (suite13-hash suite))
  (define hrr (encode-server-hello
               (server-hello VERSION-TLS12 HRR-RANDOM (client-hello-session-id ch) (suite13-id suite) 0
                             (list (make-ext-supported-versions/server VERSION-TLS13)
                                   (make-ext-key-share/hrr group)))))
  (define tr (transcript-collapse (transcript-add (transcript-with-alg (machine-transcript m) alg) raw) alg))
  (define m1 (struct-copy machine m [transcript tr]
                          [hs (hs13s (client-hello-random ch) group ch #f #f #f #f #f #f #f #f '() #f)]))
  (transition (send-handshake m1 hrr) 'wait-client-hello-2 on-client-hello))

(define (continue-tls13 m raw ch suite)
  (define cfg (machine-cfg m))
  (define exts (client-hello-extensions ch))
  (define hs0 (machine-hs m))
  (define alg (suite13-hash suite))
  (define-values (group peer-pub) (choose-key-share cfg ch))
  (cond
    [(not peer-pub) (hello-retry-request m raw ch suite group)]
    [else
     ;; RFC 8446 §4.1.2: legacy_compression_methods is exactly [0]
     (unless (equal? (client-hello-compression ch) (bytes 0))
       (tls-fail ALERT-ILLEGAL-PARAMETER "TLS 1.3 ClientHello offers compression"))
     ;; RFC 8446 §4.2.11: pre_shared_key must be the last extension
     (when (and (has-ext? exts EXT-PRE-SHARED-KEY)
                (not (eqv? (ext-type (list-ref exts (sub1 (length exts)))) EXT-PRE-SHARED-KEY)))
       (tls-fail ALERT-ILLEGAL-PARAMETER "pre_shared_key is not the last extension"))
     (when (and hs0 (hs13s-hrr-group hs0))
       (unless (eqv? group (hs13s-hrr-group hs0))
         (tls-fail ALERT-ILLEGAL-PARAMETER "ClientHello after HelloRetryRequest with a share for another group")))
     (define server-name (let ([b (find-ext exts EXT-SERVER-NAME)]) (and b (parse-server-name b))))
     (define identity
       (or (and server-name (tls-config-sni-select cfg) ((tls-config-sni-select cfg) server-name))
           (tls-config-identity cfg)))
     (unless identity (tls-fail ALERT-UNRECOGNIZED-NAME "no certificate for the requested server name"))
     (define alpn (negotiate-alpn cfg ch))
     (define client-pha? (has-ext? exts EXT-POST-HANDSHAKE-AUTH))
     (define sigalgs (let ([b (find-ext exts EXT-SIGNATURE-ALGORITHMS)]) (and b (parse-signature-algorithms b))))
     ;; the transcript: after a retry it already holds message_hash || HRR
     (define tr0 (if (and hs0 (hs13s-hrr-group hs0)) (machine-transcript m) (transcript-with-alg (machine-transcript m) alg)))
     (define m0 (struct-copy machine m [transcript tr0]))
     (define-values (psk-index ticket) (accept-psk m0 ch suite server-name raw))
     (define resumed? (and psk-index #t))
     ;; a certificate-based handshake needs the client's signature_algorithms
     (when (and (not resumed?) (not sigalgs))
       (tls-fail ALERT-MISSING-EXTENSION "ClientHello without signature_algorithms"))
     (define scheme (and (not resumed?) (choose-sig-scheme (cdr identity) 'tls13 sigalgs)))
     ;; our share and the ServerHello
     (define-values (priv pub) (ecdhe-generate group (lambda (n) (machine-random m n))))
     (define ecdhe (ecdhe-shared group priv peer-pub))
     (define sh (encode-server-hello
                 (server-hello VERSION-TLS12 (machine-random m 32) (client-hello-session-id ch) (suite13-id suite) 0
                               (append (list (make-ext-supported-versions/server VERSION-TLS13)
                                             (make-ext-key-share/server group pub))
                                       (if resumed? (list (make-ext-pre-shared-key-selected psk-index)) '())))))
     (define m1 (send-handshake (add-transcript m0 raw) sh))
     ;; key schedule and handshake keys both ways
     (define ks (ks13-handshake alg ecdhe (and resumed? (ticket13-psk ticket)) (transcript-hash-of m1)))
     (define m2 (emit-keylog m1 (lambda () (ks13-handshake-keylog ks (client-hello-random ch)))))
     (define m3 (set-read-cipher (set-write-cipher m2 (conn13-cipher suite (ks13-s-hs ks)))
                                 (conn13-cipher suite (ks13-c-hs ks))))
     ;; EncryptedExtensions
     (define m4 (send-handshake m3 (encode-encrypted-extensions
                                    (encrypted-extensions (if alpn (list (make-ext-alpn (list alpn))) '())))))
     ;; CertificateRequest, Certificate, CertificateVerify: not on resumption
     (define request? (and (not resumed?) (tls-config-client-cert cfg) #t))
     (define m5
       (if request?
           (send-handshake m4 (encode-certificate-request13
                               (certificate-request13
                                #""
                                (append (list (make-ext-signature-algorithms (tls-config-sig-schemes cfg)))
                                        (if (pair? (tls-config-client-ca-names cfg))
                                            (list (make-ext-certificate-authorities (tls-config-client-ca-names cfg)))
                                            '())))))
           m4))
     (define m6
       (cond
         [resumed? m5]
         [else
          (define staple (and (find-ext exts EXT-STATUS-REQUEST) (tls-config-ocsp-staple cfg)))
          (define entries
            (for/list ([d (in-list (car identity))] [i (in-naturals)])
              (cert-entry d (if (and (= i 0) staple) (list (make-ext-certificate-status staple)) '()))))
          (define m5a (send-handshake m5 (encode-certificate13 (certificate13 #"" entries))))
          (define sig ((tls-config-sign cfg) (cdr identity) scheme
                                              (certificate-verify-content 'server (transcript-hash-of m5a))))
          (send-handshake m5a (encode-certificate-verify (certificate-verify scheme sig)))]))
     ;; Finished, then the application secrets; everything after Finished,
     ;; alerts included, goes under the server application traffic key
     (define m7 (send-handshake m6 (encode-finished (finished (ks13-finished alg (ks13-s-hs ks) (transcript-hash-of m6))))))
     (define ks-app (ks13-application ks (transcript-hash-of m7)))
     (define m8 (set-write-cipher (emit-keylog m7 (lambda () (ks13-application-keylog ks-app (client-hello-random ch))))
                                  (conn13-cipher suite (ks13-s-ap ks-app))))
     (define m9 (struct-copy machine m8 [version 'tls13]
                             [hs (hs13s (client-hello-random ch) (and hs0 (hs13s-hrr-group hs0)) #f
                                        suite ks resumed? ticket server-name alpn client-pha?
                                        request? '() ks-app)]))
     (if request?
         (transition m9 'wait-client-certificate on-client-certificate)
         (transition m9 'wait-client-finished on-client-finished))]))

;; =====================================================================
;; The client's flight
;; =====================================================================
(define (expect-type raw type what)
  (unless (= (handshake-type raw) type)
    (tls-fail ALERT-UNEXPECTED-MESSAGE (format "expected ~a, got handshake message ~a from the client" what (handshake-type raw)))))

(define (on-client-certificate m raw)
  (expect-type raw HS-CERTIFICATE "Certificate")
  (define cert (decode-certificate13 (handshake-body raw)))
  (unless (zero? (bytes-length (certificate13-context cert)))
    (tls-fail ALERT-ILLEGAL-PARAMETER "client Certificate with a non-empty request context"))
  (define ders (certificate13-ders cert))
  (define hs (machine-hs m))
  (define m1 (add-transcript (struct-copy machine m [hs (struct-copy hs13s hs [peer-certs ders])]) raw))
  (if (pair? ders)
      (transition m1 'wait-client-certificate-verify on-client-certificate-verify)
      (transition m1 'wait-client-finished on-client-finished)))

(define (on-client-certificate-verify m raw)
  (expect-type raw HS-CERTIFICATE-VERIFY "CertificateVerify")
  (check-client-certificate-verify m raw (hs13s-peer-certs (machine-hs m)) (transcript-hash-of m))
  (transition (add-transcript m raw) 'wait-client-finished on-client-finished))

(define (on-client-finished m raw)
  (expect-type raw HS-FINISHED "Finished")
  (define hs (machine-hs m))
  (define cfg (machine-cfg m))
  (define alg (suite13-hash (hs13s-suite hs)))
  (define expected (ks13-finished alg (ks13-c-hs (hs13s-ks hs)) (transcript-hash-of m)))
  (unless (ct-equal? expected (finished-data (decode-finished (handshake-body raw))))
    (tls-fail ALERT-DECRYPT-ERROR "client Finished mismatch"))
  (when (and (hs13s-cert-requested? hs) (eq? (tls-config-client-cert cfg) 'require) (null? (hs13s-peer-certs hs)))
    (tls-fail ALERT-CERTIFICATE-REQUIRED "client certificate required"))
  (define m1 (add-transcript m raw))
  (define identity
    (tls-peer-identity 'server 'tls13
                       (if (hs13s-resumed? hs) (ticket13-peer-certs (hs13s-ticket hs)) (hs13s-peer-certs hs))
                       (hs13s-resumed? hs) (hs13s-server-name hs) #f 'handshake))
  (await-decision m1 identity on-decision))

;; =====================================================================
;; The caller's decision: application read key, a ticket, open
;; =====================================================================
(define (on-decision m decision)
  (cond
    [(tls-reject? decision) (fail-with m (tls-reject-alert decision) (tls-reject-message decision))]
    [else
     (define hs (machine-hs m))
     (define cfg (machine-cfg m))
     (define suite (hs13s-suite hs))
     (define alg (suite13-hash suite))
     (define ks-app (hs13s-ks-app hs))
     (define th-cfin (transcript-hash-of m))
     (define peer-certs (if (hs13s-resumed? hs) (ticket13-peer-certs (hs13s-ticket hs)) (hs13s-peer-certs hs)))
     ;; the client now writes under its application traffic key
     (define m1 (set-read-cipher m (conn13-cipher suite (ks13-c-ap ks-app))))
     ;; NewSessionTicket when a ticket key is configured
     (define m2
       (cond
         [(tls-config-ticket-key cfg)
          (define res-master (ks13-resumption-master ks-app th-cfin))
          (define nonce (bytes 0 0 0 0))
          (define psk (ks13-psk alg res-master nonce))
          (define lifetime 7200)
          (define age-add (be->int (machine-random m 4)))
          (define t (ticket13 (suite13-id suite) psk (inexact->exact (floor (machine-now m))) lifetime
                              (hs13s-alpn hs) (hs13s-server-name hs) peer-certs))
          (define ticket (seal-ticket13 (tls-config-ticket-key cfg) (machine-random m 12) t))
          ;; the ticket holds the client's certificate list; when that makes
          ;; it too large for the message, the session gets no ticket
          (if (> (bytes-length ticket) TICKET-FIELD-MAX)
              m1
              (send-handshake/no-transcript
               m1 (encode-new-session-ticket13 (new-session-ticket13 lifetime age-add nonce ticket '()))))]
         [else m1]))
     (conn13-establish m2 suite ks-app th-cfin (hs13s-alpn hs) (hs13s-server-name hs) peer-certs
                       (hs13s-resumed? hs) (tls-accept-verified? decision)
                       #:install-write? #f
                       #:client-pha? (hs13s-client-pha? hs))]))
