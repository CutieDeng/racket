#lang racket/base
;; The TLS 1.3 client must require a CertificateVerify from a server
;; that authenticates with a certificate. The server's Finished only
;; proves knowledge of the (EC)DHE secret, so a server that sends a
;; Certificate and Finished but no CertificateVerify must be rejected,
;; even though the certificate itself is trusted and matches the host.
;;
;; The server below never loads a private key; `mode` selects whether
;; it omits CertificateVerify ("omit") or sends one with an invalid
;; signature ("bogus").
(require openssl rackunit
         openssl/private/tls/codec
         openssl/private/tls/record
         openssl/private/tls/keysched
         openssl/private/tls/crypto
         openssl/private/rktcrypto-ffi
         openssl/private/rktcrypto-x509
         racket/tcp racket/port)

(define mode (make-parameter "omit"))
(define pem-path (collection-file-path "test.pem" "openssl"))
(define cert-der (car (pem->der-list (call-with-input-file pem-path port->bytes))))   ; public cert only

;; A TLS 1.3 server built from the codec, record and key-schedule modules
;; alone: it never has a private key, so it cannot produce a valid
;; CertificateVerify.
(define (evil-server in out)
  (define suite (suite13-ref #x1301))
  (define alg (suite13-hash suite))
  ;; the ClientHello
  (define reader0 (make-reader 'tls13))
  (define ch-raw
    (let loop ([r reader0])
      (define-values (rec r*) (reader-next r))
      (cond
        [rec (define-values (raw end) (next-handshake-message (record-payload rec))) raw]
        [else (define b (make-bytes 16384)) (define n (read-bytes-avail! b in))
              (loop (reader-feed r (subbytes b 0 n)))])))
  (define ch (decode-client-hello (handshake-body ch-raw)))
  (define peer-pub (cdr (assv GROUP-X25519 (parse-key-share/client (find-ext (client-hello-extensions ch) EXT-KEY-SHARE)))))
  (define-values (priv pub) (ecdhe-generate GROUP-X25519 random-bytes))
  (define ecdhe (ecdhe-shared GROUP-X25519 priv peer-pub))
  (define tr (transcript-add (make-transcript alg) ch-raw))
  ;; ServerHello, plaintext
  (define sh-raw (encode-server-hello
                  (server-hello VERSION-TLS12 (random-bytes 32) (client-hello-session-id ch) #x1301 0
                                (list (make-ext-supported-versions/server VERSION-TLS13)
                                      (make-ext-key-share/server GROUP-X25519 pub)))))
  (define w0 plaintext-writer)
  (define-values (sh-bytes w1) (writer-seal w0 CT-HANDSHAKE sh-raw))
  (write-bytes sh-bytes out) (flush-output out)
  (define tr1 (transcript-add tr sh-raw))
  ;; the handshake keys
  (define ks (ks13-handshake alg ecdhe #f (transcript-hash tr1)))
  (define (cipher-for secret) (let-values ([(k iv) (ks13-traffic-keys suite secret)]) (cipher13 (suite13-aead suite) k iv)))
  (define w2 (writer-with-cipher w1 (cipher-for (ks13-s-hs ks))))
  (define (send-all! w tr raws)
    (for/fold ([w w] [tr tr]) ([raw (in-list raws)])
      (define-values (bs w*) (writer-seal w CT-HANDSHAKE raw))
      (write-bytes bs out)
      (values w* (transcript-add tr raw))))
  (define ee (encode-encrypted-extensions (encrypted-extensions '())))
  (define cert (encode-certificate13 (certificate13 #"" (list (cert-entry cert-der '())))))
  (define-values (w3 tr3)
    (send-all! w2 tr1 (append (list ee cert)
                              (if (equal? (mode) "bogus")
                                  (list (encode-certificate-verify (certificate-verify SIG-RSA-PSS-RSAE-SHA256 (make-bytes 256 7))))
                                  '()))))
  (define fin (encode-finished (finished (ks13-finished alg (ks13-s-hs ks) (transcript-hash tr3)))))
  (define-values (w4 tr4) (send-all! w3 tr3 (list fin)))
  (flush-output out)
  ;; application keys; the client's answer (or alert) is read and ignored
  (define ks-app (ks13-application ks (transcript-hash tr4)))
  (define w5 (writer-with-cipher w4 (cipher-for (ks13-s-ap ks-app))))
  (define-values (app w6) (writer-seal w5 CT-APPLICATION-DATA #"HELLO-FROM-IMPOSTOR (no private key used)\n"))
  (write-bytes app out) (flush-output out)
  (define b (make-bytes 16384))
  (read-bytes-avail! b in)
  (void))

(define (handshake server-mode)
  (define l (tcp-listen 0 5 #t "127.0.0.1"))
  (define-values (_a port _b _c) (tcp-addresses l #t))
  (parameterize ([mode server-mode])
    (void (thread (lambda ()
                    (define-values (i o) (tcp-accept l))
                    (with-handlers ([exn:fail? void])
                      (evil-server i o))))))
  ;; client: verification and hostname check on, trusts test.pem's cert
  (define ctx (ssl-make-client-context 'auto))
  (ssl-load-verify-root-certificates! ctx pem-path)
  (ssl-set-verify! ctx #t)
  (ssl-set-verify-hostname! ctx #t)
  (define-values (ti to) (tcp-connect "127.0.0.1" port))
  (dynamic-wind
   void
   (lambda ()
     (define-values (i o) (ports->ssl-ports ti to #:mode 'connect #:context ctx #:hostname "lambda"
                                            #:close-original? #t))
     (read-line i))
   (lambda () (tcp-close l))))

(module+ test
  (check-exn #rx"expected CertificateVerify"
             (lambda () (handshake "omit")))
  (check-exn #rx"CertificateVerify signature invalid"
             (lambda () (handshake "bogus"))))
