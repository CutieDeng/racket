#lang racket/base
(require openssl
         rackunit
         racket/runtime-path)

(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path this-dir ".")

(define (call/custodian proc)
  (define cust (make-custodian))
  (parameterize ((current-custodian cust))
    (dynamic-wind void proc (lambda () (custodian-shutdown-all cust)))))

;; ----------------------------------------

(define PORT 55009)

(define (get-cb port)
  ;; tls-unique is defined for TLS 1.2 only, tls-exporter (RFC 9266) for
  ;; TLS 1.3 only: a TLS 1.2 connection of this library can renegotiate,
  ;; and RFC 9266 section 4.2 does not define the type then (the error
  ;; message stands in for the value). tls-server-end-point is for both.
  (list (unless (eq? (ssl-protocol-version port) 'tls13)
          (ssl-channel-binding port 'tls-unique))
        (with-handlers ([exn:fail? (lambda (e) (list 'unavailable (exn-message e)))])
          (ssl-channel-binding port 'tls-exporter))
        (ssl-channel-binding port 'tls-server-end-point)
        (ssl-default-channel-binding port)))

(define server-ctx
  (ssl-make-server-context 'auto
                           #:private-key `(pem ,server-key)
                           #:certificate-chain server-crt))

(for ([proto '(auto tls12 tls13)]
      #:when (member proto (supported-client-protocols)))
  (test-case (format "channel binding agreement, proto = ~v" proto)
    (call/custodian
     (lambda ()
       (define chan (make-channel))
       (define listener (ssl-listen PORT 4 #t "localhost" server-ctx))
       (thread (lambda ()
                 (define-values (sin sout) (ssl-accept listener))
                 (channel-put chan (get-cb sin))
                 (channel-put chan (get-cb sout))))
       (define-values (cin cout) (ssl-connect "localhost" PORT proto))
       (define client-cb (get-cb cin))
       (define server-cb1 (channel-get chan))
       (define server-cb2 (channel-get chan))
       (check-equal? client-cb server-cb1)
       (check-equal? client-cb server-cb2)
       (check-equal? client-cb (get-cb cout))
       ;; the shape of the values: tls-unique is a Finished verify_data,
       ;; tls-exporter is 32 bytes, and the default binding is tls-unique
       ;; on TLS 1.2 and tls-exporter on TLS 1.3 (RFC 9266 section 3)
       (define version (ssl-protocol-version cin))
       (check-equal? version (if (eq? proto 'tls12) 'tls12 'tls13))
       (cond
         [(eq? version 'tls12)
          (check-equal? (bytes-length (car client-cb)) 12)
          ;; no tls-exporter on TLS 1.2, on either side (the server's
          ;; outcome is in server-cb1, compared above); the default
          ;; binding does not raise and is tls-unique
          (check-pred pair? (cadr client-cb))
          (check-equal? (car (cadr client-cb)) 'unavailable)
          (check-regexp-match #rx"tls-exporter channel binding unavailable" (cadr (cadr client-cb)))
          (check-exn exn:fail:network? (lambda () (ssl-channel-binding cin 'tls-exporter)))
          (check-exn exn:fail:network? (lambda () (ssl-channel-binding cout 'tls-exporter)))
          (check-equal? (cadddr client-cb) (list 'tls-unique (car client-cb)))
          (check-equal? (ssl-default-channel-binding cout) (list 'tls-unique (car client-cb)))]
         [else
          (check-equal? (bytes-length (cadr client-cb)) 32)
          (check-equal? (cadddr client-cb) (list 'tls-exporter (cadr client-cb)))
          (check-exn exn:fail? (lambda () (ssl-channel-binding cin 'tls-unique)))])
       (sleep 0.05)))))

;; ----------------------------------------

(define PORT2 5556) ;; must agree with channel-binding/server.c

(require racket/promise
         racket/port
         racket/system
         (only-in openssl/sha1 bytes->hex-string))

(define-runtime-path server-bin "channel-binding/server")

(cond [(and (file-exists? server-bin)
            (memq 'execute (file-or-directory-permissions server-bin)))
       (test-case "channel binding agrees w/ gnutls server"
         (parameterize ((current-subprocess-custodian-mode 'kill)
                        (current-directory this-dir))
           (call/custodian
            (lambda ()
              (define server-cb
                (delay/thread (with-output-to-string (lambda () (system* server-bin)))))
              (sleep 0.2) ;; let the server get started
              (define-values (cin cout)
                ;; Use TLS 1.2 for testing tls-unique.
                (ssl-connect "localhost" PORT2 'tls12))
              (define client-cb
                (format "tls-unique ~a\n"
                        (bytes->hex-string (ssl-channel-binding cin 'tls-unique))))
              (check-equal? client-cb (force server-cb))))))]
      [else (printf "Skipped test against gnutls.\n")])

;; FIXME: find external test for tls-server-end-point?
