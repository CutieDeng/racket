#lang racket/base
(require rackunit
         racket/port
         racket/tcp
         racket/file
         racket/runtime-path
         net/base64
         openssl
         openssl/private/rktcrypto-verify
         openssl/private/rktcrypto-x509)

;; Trust settings and distrust. A PEM "TRUSTED CERTIFICATE" (written by
;; `openssl x509 -addtrust/-addreject -trustout`) carries the purposes the
;; certificate is trusted or rejected for; the verifier must apply them as
;; libssl does instead of loading the certificate as an unrestricted anchor.
;; A rejected certificate must also be rejected when the peer presents its
;; own copy of it. `ssl-load-distrusted-certificates!` rejects certificates
;; for every purpose. The certificates come from generate-trust-certs.sh.

(define-runtime-path policy-dir "policy")
(define-runtime-path trust-dir "policy/trust")
(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path cacert "cacert.pem")
(define-runtime-path cacert-r-server "policy/trust/cacert-r-server.pem")

(define (pem name) (call-with-input-file (build-path policy-dir name) port->bytes))
(define (der name) (car (pem->der-list (pem name))))
(define root (der "root.crt"))

;; 'ok, 'rejected (rejected by trust settings), or another error message
(define (outcome chain anchors purpose)
  (with-handlers ([exn:fail? (lambda (e)
                               (if (regexp-match? #rx"rejected by trust settings" (exn-message e))
                                   'rejected
                                   (exn-message e)))])
    (verify-chain chain anchors #:purpose purpose)
    'ok))

;; what `openssl verify` concludes (generate-trust-certs.sh --oracle)
(define expected
  '(["root" "trustout" server ok]
    ["root" "trustout" client ok]
    ["root" "t-server" server ok]
    ["root" "t-server" client rejected]
    ["root" "t-client" server rejected]
    ["root" "t-client" client ok]
    ["root" "t-any" server ok]
    ["root" "t-any" client ok]
    ["root" "r-server" server rejected]
    ["root" "r-server" client ok]
    ["root" "r-client" server ok]
    ["root" "r-client" client rejected]
    ["root" "r-any" server rejected]
    ["root" "r-any" client rejected]
    ["root" "tr-server" server rejected]
    ["root" "tr-server" client rejected]
    ["root" "alias" server ok]
    ["root" "alias" client ok]
    ["inter" "trustout" server ok]
    ["inter" "t-server" server ok]
    ["inter" "t-client" server rejected]
    ["inter" "t-any" server ok]
    ["inter" "r-server" server rejected]
    ["inter" "r-client" server ok]
    ["inter" "r-any" server rejected]
    ["inter" "tr-server" server rejected]
    ["inter" "alias" server ok]))

;; a local server with a certificate signed by the test CA in "cacert.pem"
(define server-ctx (ssl-make-server-context 'auto))
(ssl-load-private-key! server-ctx server-key)
(ssl-load-certificate-chain! server-ctx server-crt)
(define listener (tcp-listen 0 4 #t "127.0.0.1"))
(define port-no (let-values ([(a p oa op) (tcp-addresses listener #t)]) p))
(void
 (thread
  (lambda ()
    (let loop ()
      (define-values (ti to) (tcp-accept listener))
      (thread
       (lambda ()
         (with-handlers ([exn:fail? (lambda (e) (close-input-port ti) (close-output-port to))])
           (define-values (in out)
             (ports->ssl-ports ti to #:mode 'accept #:context server-ctx #:close-original? #t))
           (write-bytes #"hello\n" out)
           (close-output-port out)
           (close-input-port in))))
      (loop)))))

(define (connect-with setup)
  (define ctx (ssl-make-client-context 'auto))
  (setup ctx)
  (ssl-set-verify! ctx #t)
  (ssl-set-verify-hostname! ctx #t)
  (define-values (ti to) (tcp-connect "127.0.0.1" port-no))
  (with-handlers ([exn:fail? (lambda (e) (close-input-port ti) (close-output-port to) (exn-message e))])
    (define-values (in out)
      (ports->ssl-ports ti to #:mode 'connect #:context ctx #:hostname "server.example.com"
                        #:close-original? #t))
    (begin0 (read-line in) (close-input-port in) (close-output-port out))))

(module+ test
  ;; PEM parsing: a TRUSTED CERTIFICATE is a certificate plus auxiliary
  ;; data; pem->der-list drops the data, pem->trust-entries keeps the
  ;; purposes; a certificate request is not a certificate
  (define r-server (call-with-input-file (build-path trust-dir "root-r-server.pem") port->bytes))
  (check-equal? (pem->der-list r-server) (list root))
  (check-equal? (pem->trust-entries r-server) (list (trust-entry root #f '("1.3.6.1.5.5.7.3.1"))))
  (check-equal? (pem->trust-entries (pem "root.crt")) (list root))
  ;; only an alias: no purposes, so a plain anchor
  (check-equal? (pem->trust-entries (call-with-input-file (build-path trust-dir "root-alias.pem") port->bytes))
                (list root))
  (check-equal? (pem->der-list #"-----BEGIN CERTIFICATE REQUEST-----\nAAAA\n-----END CERTIFICATE REQUEST-----\n")
                '())
  ;; damaged auxiliary data drops the entry instead of trusting it fully
  (define damaged
    (let ([full (bytes-append root #"\x30\x03\x06\x01")])   ; truncated aux SEQUENCE
      (bytes-append #"-----BEGIN TRUSTED CERTIFICATE-----\n"
                    (base64-encode full #"\n")
                    #"\n-----END TRUSTED CERTIFICATE-----\n")))
  (check-equal? (pem->trust-entries damaged) '())

  ;; trust settings on the root or on the intermediate, against libssl's results
  (for ([e (in-list expected)])
    (define-values (t v purpose want) (apply values e))
    (define entries (pem->trust-entries
                     (call-with-input-file (build-path trust-dir (format "~a-~a.pem" t v)) port->bytes)))
    (define anchors (if (equal? t "root") entries (cons root entries)))
    (define chain (if (eq? purpose 'server)
                      (list (der "leaf-ip.crt") (der "inter-plain.crt"))
                      (list (der "leaf-clientauth.crt"))))
    (check-equal? (outcome chain anchors purpose) want (format "~a ~a ~a" t v purpose)))

  ;; the intermediate as the only anchor, without the root (`openssl verify
  ;; -purpose sslserver -CAfile inter-V.pem leaf-ip.crt`, OpenSSL 3.6.3):
  ;; trust settings that name the purpose end the path at the intermediate;
  ;; without them an anchor must be self-signed, so the root is missing
  (for ([e (in-list '(["t-server" ok] ["t-any" ok] ["t-client" rejected]
                      ["trustout" missing] ["alias" missing] ["r-client" missing]))])
    (define entries (pem->trust-entries
                     (call-with-input-file (build-path trust-dir (format "inter-~a.pem" (car e))) port->bytes)))
    (define got (outcome (list (der "leaf-ip.crt") (der "inter-plain.crt")) entries 'server))
    (check-equal? (if (and (string? got) (regexp-match? #rx"no trusted anchor for issuer" got)) 'missing got)
                  (cadr e)
                  (format "inter ~a alone" (car e))))

  ;; distrust wins over the same certificate loaded as a plain anchor
  (define distrust-root (trust-entry root #f '("2.5.29.37.0")))
  (check-equal? (outcome (list (der "leaf-ip.crt") (der "inter-plain.crt")) (list root distrust-root) 'server)
                'rejected)
  ;; a distrusted leaf, and a distrusted pinned (self-signed) leaf
  (check-equal? (outcome (list (der "leaf-ip.crt") (der "inter-plain.crt"))
                         (list root (trust-entry (der "leaf-ip.crt") #f '("2.5.29.37.0"))) 'server)
                'rejected)
  (check-equal? (outcome (list (der "selfsigned.crt"))
                         (list (der "selfsigned.crt") (trust-entry (der "selfsigned.crt") #f '("2.5.29.37.0")))
                         'server)
                'rejected)
  ;; unrelated distrust entries leave a chain alone
  (check-equal? (outcome (list (der "leaf-ip.crt") (der "inter-plain.crt"))
                         (list root (trust-entry (der "inter-noku.crt") #f '("2.5.29.37.0"))) 'server)
                'ok)

  ;; through a connection
  (check-equal? (connect-with (lambda (c) (ssl-load-verify-root-certificates! c cacert))) "hello")
  (check-regexp-match #rx"rejected by trust settings"
                      (connect-with (lambda (c) (ssl-load-verify-root-certificates! c cacert-r-server))))
  (check-regexp-match #rx"rejected by trust settings"
                      (connect-with (lambda (c)
                                      (ssl-load-verify-root-certificates! c cacert)
                                      (ssl-load-distrusted-certificates! c cacert))))
  (check-equal? (connect-with (lambda (c)
                                (ssl-load-verify-root-certificates! c cacert)
                                (ssl-load-distrusted-certificates! c (build-path policy-dir "root.crt"))))
                "hello")
  ;; a distrust file without certificates is an error, not an empty list
  (define empty-file (make-temporary-file))
  (check-exn #rx"no certificates"
             (lambda () (ssl-load-distrusted-certificates! (ssl-make-client-context) empty-file)))
  (delete-file empty-file))
