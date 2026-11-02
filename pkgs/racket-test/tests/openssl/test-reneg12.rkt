#lang racket/base

;; Acceptance spec for TLS 1.2 renegotiation (design §18), written ahead of
;; the implementation. It probes by asking an established TLS 1.2 server port
;; to verify the client (ssl-set-verify!): until renegotiation is implemented
;; the driver raises "not supported", and the test skips; once implemented the
;; assertions run.

(require rackunit
         racket/tcp
         racket/port
         racket/runtime-path
         openssl)

(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path server-crt2 "server_crt2.pem")
(define-runtime-path client-key "client_key.pem")
(define-runtime-path client-crt "client_crt.pem")
(define-runtime-path cacert "cacert.pem")
(define client-subject
  #"/C=US/ST=Racketa/O=Testing Examples/OU=Testing/CN=client.example.com/emailAddress=client@example.com")

(define can-tls12? (and (memq 'tls12 (supported-client-protocols)) #t))

;; one connection: server reads a line, applies verify! to its port (catching
;; errors), replies; returns (values server-report client-result)
(define (run verify! #:client-key [ck #f] #:client-crt [cc #f])
  (define sctx (ssl-make-server-context 'tls12))
  (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
  (ssl-load-verify-root-certificates! sctx cacert)
  (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
  (define-values (a port b c) (ssl-addresses l #t))
  (define report (make-channel))
  (thread (lambda ()
            (channel-put report
                         (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
                           (define-values (in out) (ssl-accept l))
                           (define first (read-line in))
                           (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                        (verify! in #t) 'ok))
                           (write-bytes #"after\n" out) (flush-output out)
                           (begin0 (list first vr (ssl-peer-verified? in) (ssl-peer-subject-name in))
                             (close-output-port out) (close-input-port in) (ssl-close l))))))
  (define cctx (ssl-make-client-context 'tls12))
  (when ck (ssl-load-private-key! cctx ck)) (when cc (ssl-load-certificate-chain! cctx cc))
  (define client
    (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
      (define-values (in out) (ssl-connect "127.0.0.1" port cctx))
      (write-bytes #"before\n" out) (flush-output out)
      (begin0 (read-line in) (close-output-port out) (close-input-port in))))
  (values (sync/timeout 10 report) client))

;; probe: does the established-connection verify raise "not supported"?
(define (mentions-unsupported? v)
  (cond [(string? v) (regexp-match? #rx"not supported" v)]
        [(pair? v) (or (mentions-unsupported? (car v)) (mentions-unsupported? (cdr v)))]
        [else #f]))
(define reneg-supported?
  (and can-tls12?
       (let-values ([(report client) (run ssl-set-verify! #:client-key client-key #:client-crt client-crt)])
         (not (mentions-unsupported? report)))))

(module+ test
  (cond
    [(not can-tls12?) (eprintf "test-reneg12: TLS 1.2 unavailable, skipped\n")]
    [(not reneg-supported?) (eprintf "test-reneg12: TLS 1.2 renegotiation not implemented yet, skipped (design §18)\n")]
    [else
     ;; the server renegotiates and gets the client's certificate
     (let-values ([(report line) (run ssl-set-verify! #:client-key client-key #:client-crt client-crt)])
       (check-equal? report (list "before" 'ok #t client-subject))
       (check-equal? line "after"))
     ;; try-verify without a client certificate: proceeds, not verified
     (let-values ([(report line) (run ssl-try-verify!)])
       (check-equal? report (list "before" 'ok #f #f))
       (check-equal? line "after"))
     ;; set-verify (required) without a certificate: the renegotiation fails
     (let-values ([(report line) (run ssl-set-verify!)])
       (check-equal? (car report) "before")
       (check-regexp-match #rx"ssl-set-verify!: failed .*certificate required" (cadr (cadr report)))
       (check-false (caddr report)))
     ;; rule (a): the chain a renegotiation presents must be the one the
     ;; client accepted; a server whose SNI callback answers the second
     ;; ClientHello with another certificate is rejected by the client
     (let ()
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (define other (ssl-make-server-context 'tls12))
       (ssl-load-private-key! other server-key) (ssl-load-certificate-chain! other server-crt2)
       ;; the callback answers with the other certificate once the first
       ;; handshake is over
       (define established? #f)
       (define calls 0)
       (ssl-set-server-name-identification-callback! sctx (lambda (name) (set! calls (add1 calls)) (and established? other)))
       (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
       (define-values (a port b c) (ssl-addresses l #t))
       (define report (make-channel))
       (thread (lambda ()
                 (channel-put report
                              (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
                                (define-values (in out) (ssl-accept l))
                                (set! established? #t)
                                (define first (read-line in))
                                (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                             (ssl-try-verify! in #t) 'ok))
                                (ssl-close l)
                                (begin0 (list first vr (ssl-peer-subject-name in))
                                  ;; unblock the client whatever happened
                                  (close-output-port out) (close-input-port in))))))
       (define cctx (ssl-make-client-context 'tls12))
       (define-values (in out) (ssl-connect "127.0.0.1" port cctx))
       (write-bytes #"before\n" out) (flush-output out)
       (define line (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))]) (read-line in)))
       (define r (sync/timeout 10 report))
       (check-equal? (car r) "before")
       (check-regexp-match #rx"ssl-try-verify!: failed .*handshake_failure" (cadr (cadr r)))
       (check-true (>= calls 2))
       ;; the client ended the connection with the alert it sent
       (check-true (or (eof-object? line) (and (pair? line) (regexp-match? #rx"handshake_failure|different certificate" (cadr line))))
                   (format "client saw ~s" line))
       (close-output-port out) (close-input-port in))]))
