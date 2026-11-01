#lang racket/base

;; The open phase of a TLS 1.3 connection, shared by the client and the
;; server machines: installing the application keys, KeyUpdate in both
;; directions (RFC 8446 §4.6.3), NewSessionTicket on the client (§4.6.1),
;; and post-handshake client authentication (§4.6.2): the client answers a
;; CertificateRequest with its configured identity.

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
;; (post-handshake authentication continues it); session-info: what a
;; NewSessionTicket turns into a session (alpn, server-name, peer-certs)
(struct conn13 (suite read-secret write-secret res-master exp-master
                hs-transcript alpn server-name peer-certs)
  #:transparent)

(define (conn13-cipher suite secret)
  (define-values (key iv) (ks13-traffic-keys suite secret))
  (cipher13 (suite13-aead suite) key iv))

;; Install the application keys and hand the connection to `conn13-on-message`.
;; `ks` has the application secrets; `th-cfin` is the transcript hash through
;; client Finished (for the resumption master secret).
(define (conn13-establish m suite ks th-cfin alpn server-name peer-certs resumed? verified?)
  (define role (machine-role m))
  (define c-ap (ks13-c-ap ks))
  (define s-ap (ks13-s-ap ks))
  (define read-secret (if (eq? role 'client) s-ap c-ap))
  (define write-secret (if (eq? role 'client) c-ap s-ap))
  (define conn (conn13 suite read-secret write-secret
                       (ks13-resumption-master ks th-cfin)
                       (ks13-exp-master ks)
                       (machine-transcript m) alpn server-name peer-certs))
  (define m1 (set-write-cipher (set-read-cipher m (conn13-cipher suite read-secret))
                               (conn13-cipher suite write-secret)))
  (define m2 (struct-copy machine m1 [reader (reader-finish-handshake (machine-reader m1))]))
  (define binding (tls-binding (suite13-hash suite) (ks13-exp-master ks)
                               (let ([certs (if (eq? role 'client) peer-certs
                                                (let ([id (tls-config-identity (machine-config m))])
                                                  (and id (car id))))])
                                 (and (pair? certs) (car certs)))
                               #f))
  (flush-app-queue
   (become-open m2 conn conn13-on-message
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
  (define psk (ks13-psk (suite13-hash suite) (conn13-res-master c) (new-session-ticket13-nonce nst)))
  (emit m (tls-session-ticket
           (tls-session13 (suite13-id suite) psk (new-session-ticket13-ticket nst)
                          (machine-now m) (new-session-ticket13-age-add nst) (new-session-ticket13-lifetime nst)
                          (conn13-alpn c) (conn13-server-name c) (conn13-peer-certs c)))))

;; ---- post-handshake authentication (client) ----
;; Certificate [CertificateVerify] Finished over the handshake transcript
;; continued with the CertificateRequest; Finished is keyed by the current
;; client application traffic secret.
(define (client-certificate-flight m tr ctx cert-req-sigalgs finished-secret alg)
  (define identity (tls-config-identity (machine-config m)))
  (define ders (if identity (car identity) '()))
  (define cert-raw (encode-certificate13 (certificate13 ctx (for/list ([d (in-list ders)]) (cert-entry d '())))))
  (define tr1 (transcript-add tr cert-raw))
  (define m1 (send-handshake/no-transcript m cert-raw))
  (define-values (m2 tr2)
    (cond
      [(and identity (pair? ders))
       (define key (cdr identity))
       (define scheme (choose-sig-scheme key 'tls13 cert-req-sigalgs))
       (define sig ((tls-config-sign (machine-config m)) key scheme
                                                          (certificate-verify-content 'client (transcript-hash tr1))))
       (define cv-raw (encode-certificate-verify (certificate-verify scheme sig)))
       (values (send-handshake/no-transcript m1 cv-raw) (transcript-add tr1 cv-raw))]
      [else (values m1 tr1)]))
  (define fin-raw (encode-finished (finished (ks13-finished alg finished-secret (transcript-hash tr2)))))
  (values (send-handshake/no-transcript m2 fin-raw) (transcript-add tr2 fin-raw)))

(define (conn13-on-certificate-request m raw)
  (define c (machine-conn m))
  (define cr (decode-certificate-request13 (handshake-body raw)))
  (define sigalgs (let ([b (find-ext (certificate-request13-extensions cr) EXT-SIGNATURE-ALGORITHMS)])
                    (if b (parse-signature-algorithms b)
                        (tls-fail ALERT-MISSING-EXTENSION "CertificateRequest without signature_algorithms"))))
  (define tr (transcript-add (conn13-hs-transcript c) raw))
  (define-values (m1 tr1)
    (client-certificate-flight m tr (certificate-request13-context cr) sigalgs
                               (conn13-write-secret c) (suite13-hash (conn13-suite c))))
  m1)

;; ---- the open-phase handshake dispatcher ----
(define (conn13-on-message m raw)
  (define type (handshake-type raw))
  (define role (machine-role m))
  (cond
    [(= type HS-KEY-UPDATE) (conn13-on-key-update m raw)]
    [(and (eq? role 'client) (= type HS-NEW-SESSION-TICKET)) (conn13-on-new-session-ticket m raw)]
    [(and (eq? role 'client) (= type HS-CERTIFICATE-REQUEST)) (conn13-on-certificate-request m raw)]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "unexpected post-handshake message ~a" type))]))
