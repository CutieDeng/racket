#lang racket/base

;; TLS 1.2 renegotiation (RFC 5746) against OpenSSL 3 over TCP: our server
;; asking s_client for its certificate with ssl-set-verify! on the open
;; connection, and our client answering the HelloRequest s_server sends
;; when told to renegotiate (its `R` command: renegotiate requesting a
;; client certificate). Skipped without OpenSSL 3.

(require rackunit
         racket/runtime-path
         racket/port
         racket/string
         racket/system
         openssl)

(define-runtime-path here ".")
(define (fx n) (path->string (build-path here n)))
(define client-subject
  #"/C=US/ST=Racketa/O=Testing Examples/OU=Testing/CN=client.example.com/emailAddress=client@example.com")

(define openssl
  (for/first ([p (append (list "/opt/homebrew/opt/openssl@3/bin/openssl" "/usr/local/opt/openssl@3/bin/openssl")
                         (let ([f (find-executable-path "openssl")]) (if f (list (path->string f)) '())))]
              #:when (and (file-exists? p)
                          (regexp-match? #rx"^OpenSSL 3" (with-output-to-string (lambda () (system* p "version"))))))
    p))

(define (drain p) (thread (lambda () (copy-port p (open-output-nowhere)))))
;; read lines from `p` until one matches `rx` or 10 s pass; returns the match or #f
(define (wait-for-line p rx)
  (define deadline (+ (current-inexact-milliseconds) 10000))
  (let loop ()
    (define line (sync/timeout (max 0 (/ (- deadline (current-inexact-milliseconds)) 1000)) (read-line-evt p)))
    (cond [(or (not line) (eof-object? line)) #f]
          [(regexp-match rx line) => values]
          [else (loop)])))

(module+ test
  (cond
    [(not openssl) (eprintf "test-reneg12-openssl: no OpenSSL 3 binary found, skipped\n")]
    [else
     ;; ---- our server renegotiates with s_client ----
     (let ()
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx (fx "server_key.pem")) (ssl-load-certificate-chain! sctx (fx "server_crt.pem"))
       (ssl-load-verify-root-certificates! sctx (fx "cacert.pem"))
       (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
       (define-values (a port b c) (ssl-addresses l #t))
       (define report (make-channel))
       (thread (lambda ()
                 (channel-put report
                              (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
                                (define-values (in out) (ssl-accept l))
                                (define first (read-line in))
                                (define before (ssl-peer-verified? in))
                                (ssl-set-verify! in #t)
                                (write-bytes #"after\n" out) (flush-output out)
                                (begin0 (list first before (ssl-peer-verified? in) (ssl-peer-subject-name in))
                                  (ssl-close l))))))
       (define-values (sp out in err)
         (subprocess #f #f #f openssl "s_client" "-connect" (format "127.0.0.1:~a" port) "-tls1_2"
                     "-cert" (fx "client_crt.pem") "-key" (fx "client_key.pem") "-CAfile" (fx "cacert.pem")
                     "-servername" "server.example.com" "-verify_return_error" "-ign_eof"))
       (drain err)
       (write-bytes #"before\n" in) (flush-output in)
       (define r (sync/timeout 10 report))
       (check-equal? r (list "before" #f #t client-subject))
       ;; s_client printed the line sent after the renegotiation
       (check-true (and (wait-for-line out #rx"^after") #t))
       (close-output-port in) (close-input-port out)
       (subprocess-kill sp #t) (subprocess-wait sp))

     ;; ---- our client answers s_server's HelloRequest ----
     (let ()
       (define-values (sp out in err)
         (subprocess #f #f #f openssl "s_server" "-accept" "127.0.0.1:0" "-tls1_2"
                     "-cert" (fx "server_crt.pem") "-key" (fx "server_key.pem") "-CAfile" (fx "cacert.pem")
                     "-naccept" "1"))
       (define port
         (let loop ([n 0])
           (define line (read-line out))
           (cond [(eof-object? line) (error 's_server "exited: ~a" (port->string err))]
                 [(regexp-match #rx"^ACCEPT [^:]*:([0-9]+)" line) => (lambda (m) (string->number (cadr m)))]
                 [(> n 80) (error 's_server "no ACCEPT")] [else (loop (add1 n))])))
       (define errs (open-output-bytes))
       (thread (lambda () (copy-port err errs)))
       (define cctx (ssl-make-client-context 'tls12))
       (ssl-load-private-key! cctx (fx "client_key.pem")) (ssl-load-certificate-chain! cctx (fx "client_crt.pem"))
       (ssl-load-verify-root-certificates! cctx (fx "cacert.pem"))
       (ssl-set-verify! cctx #t)
       (define-values (cin cout) (ssl-connect "127.0.0.1" port cctx))
       (check-true (ssl-peer-verified? cin))
       (define unique0 (ssl-channel-binding cin 'tls-unique))
       ;; a line before, then `R` = renegotiate asking for the client
       ;; certificate, then a line sent under the old keys while s_server waits
       ;; for our ClientHello (the client answers the HelloRequest on its next
       ;; read), then a line that s_server can only send once the
       ;; renegotiation is complete
       (write-bytes #"first\n" in) (flush-output in)
       (check-equal? (read-line cin) "first")
       (write-bytes #"R\n" in) (flush-output in)
       (sleep 0.5)
       (write-bytes #"second\n" in) (flush-output in)
       (check-equal? (read-line cin) "second")
       ;; the handshake advances only on the client's reads: keep the lines
       ;; coming until it is over (s_server sends a line under the new keys
       ;; once its side is done)
       (let loop ([i 0])
         (sleep 0.3)
         (define line (format "line ~a" i))
         (write-bytes (string->bytes/utf-8 (string-append line "\n")) in) (flush-output in)
         (check-equal? (read-line cin) line)
         (when (and (< i 10) (equal? (ssl-channel-binding cin 'tls-unique) unique0))
           (loop (add1 i))))
       (check-true (ssl-peer-verified? cin))
       ;; a new handshake happened: tls-unique is the new one, and s_server
       ;; reported the client's certificate
       (check-not-equal? (ssl-channel-binding cin 'tls-unique) unique0)
       (write-bytes #"from the client\n" cout) (flush-output cout)
       (check-true (and (wait-for-line out #rx"^from the client") #t))
       (close-output-port cout) (close-input-port cin)
       (close-output-port in) (close-input-port out)
       (subprocess-kill sp #t) (subprocess-wait sp)
       (check-regexp-match #rx"client.example.com" (get-output-string errs)))]))
