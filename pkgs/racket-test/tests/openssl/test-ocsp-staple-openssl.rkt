#lang racket/base

;; Clients of ssl-set-revocation-check! against OpenSSL servers (s_server)
;; that staple an OCSP response, in TLS 1.3 and in TLS 1.2, where the
;; response comes in a CertificateStatus message (RFC 6066 section 8): a
;; response that says "good" and a server without one are accepted, "revoked"
;; is refused, and a client that does not ask for a response connects. Also:
;; the client resumes its session with a server that sends tickets only to
;; clients that announce psk_dhe_ke (OpenSSL 4), and so does the client of
;; openssl/rkttls. And the other way round: our server staples its response
;; for s_client -status, in TLS 1.2 and 1.3. Skipped without OpenSSL 3 or
;; later.

(module+ test
  (require rackunit
           racket/file
           racket/runtime-path
           racket/port
           racket/system
           openssl
           openssl/rkttls)

  (define-runtime-path here ".")
  (define (fx n) (path->string (build-path here n)))

  ;; the newest OpenSSL found
  (define openssl
    (for/first ([p (append (for*/list ([dir '("/opt/homebrew/opt/" "/usr/local/opt/")] [v '("openssl@4" "openssl@3")])
                             (string-append dir v "/bin/openssl"))
                           (let ([f (find-executable-path "openssl")]) (if f (list (path->string f)) '())))]
                #:when (and (file-exists? p)
                            (regexp-match? #rx"^OpenSSL ([3-9]|[1-9][0-9])[.]"
                                           (with-output-to-string (lambda () (system* p "version"))))))
      p))

  (define (openssl! . args)
    (define err (open-output-string))
    (unless (parameterize ([current-output-port err] [current-error-port err] [current-input-port (open-input-bytes #"")])
              (apply system* openssl args))
      (error 'openssl "~s: ~a" args (get-output-string err))))

  ;; an OCSP response for server_crt.pem, signed by its issuer
  (define (make-response! dir status)
    (define (file n) (path->string (build-path dir (format "~a-~a" status n))))
    (define serial
      (cadr (regexp-match #rx"serial=([0-9A-F]+)"
                          (with-output-to-string (lambda () (system* openssl "x509" "-in" (fx "server_crt.pem") "-noout" "-serial"))))))
    (call-with-output-file (file "index")
      (lambda (o)
        (fprintf o "~a\t400101000000Z\t~a\t~a\tunknown\t/CN=server.example.com\n"
                 (if (eq? status 'revoked) "R" "V") (if (eq? status 'revoked) "250101000000Z" "") serial)))
    (openssl! "ocsp" "-issuer" (fx "cacert.pem") "-cert" (fx "server_crt.pem") "-reqout" (file "req") "-no_nonce")
    (openssl! "ocsp" "-index" (file "index") "-CA" (fx "cacert.pem") "-rsigner" (fx "cacert.pem") "-rkey" (fx "ca_key.pem")
              "-reqin" (file "req") "-respout" (file "resp") "-ndays" "30")
    (file "resp"))

  (define (call-with-server args proc)
    (define-values (sp out in err)
      (apply subprocess #f #f #f openssl "s_server" "-accept" "127.0.0.1:0" "-www"
             "-cert" (fx "server_crt.pem") "-key" (fx "server_key.pem") "-cert_chain" (fx "cacert.pem") args))
    (dynamic-wind
     void
     (lambda ()
       (define port
         (let loop ()
           (define line (read-line out))
           (cond
             [(eof-object? line) (error 's_server "exited: ~a" (port->string err))]
             [(regexp-match #rx"^ACCEPT [^:]*:([0-9]+)" line) => (lambda (m) (string->number (cadr m)))]
             [else (loop)])))
       (for ([p (list out err)]) (thread (lambda () (copy-port p (open-output-nowhere)))))
       (proc port))
     (lambda ()
       (subprocess-kill sp #t)
       (subprocess-wait sp)
       (close-output-port in))))

  ;; 'new or 'reused, as the server tells it, or the message of the error
  (define (get port ctx)
    (define ch (make-channel))
    (define c (make-custodian))
    (parameterize ([current-custodian c])
      (thread (lambda ()
                (channel-put ch
                             (with-handlers ([exn:fail? exn-message])
                               (define-values (i o) (ssl-connect "127.0.0.1" port ctx))
                               (write-string "GET / HTTP/1.0\r\n\r\n" o)
                               (flush-output o)
                               (define page (port->string i))
                               (close-output-port o)
                               (cond
                                 [(regexp-match? #rx"Reused, " page) 'reused]
                                 [(regexp-match? #rx"New, " page) 'new]
                                 [else page]))))))
    (begin0 (or (sync/timeout 20 ch) 'timeout)
            (custodian-shutdown-all c)))

  (define (client check?)
    (define ctx (ssl-make-client-context 'auto))
    (ssl-load-verify-root-certificates! ctx (fx "cacert.pem"))
    (ssl-set-verify! ctx #t)
    (when check? (ssl-set-revocation-check! ctx #t))
    ctx)

  (cond
    [(not openssl) (eprintf "test-ocsp-staple-openssl: no OpenSSL 3 or later found, skipped\n")]
    [else
     (define dir (make-temporary-file "ocsp~a" 'directory))
     (define good (make-response! dir 'good))
     (define revoked (make-response! dir 'revoked))
     (for ([version '("-tls1_2" "-tls1_3")])
       (define (check-get args check? pred what)
         (call-with-server (cons version args)
                           (lambda (port)
                             (define r (get port (client check?)))
                             (check-true (and (pred r) #t) (format "~a, ~a: ~s" version what r)))))
       (define (connected? r) (eq? r 'new))
       (define (refused? r) (and (string? r) (regexp-match? #rx"revoked" r)))
       (check-get (list "-status_file" good) #t connected? "a good response")
       (check-get (list "-status_file" good) #f connected? "a response not asked for")
       (check-get (list "-status_file" revoked) #t refused? "a revoked certificate")
       (check-get (list "-status_file" revoked) #f connected? "revoked, but not asked")
       (check-get '() #t connected? "no response")
       ;; the second connection resumes the first one's session
       (for ([args (list '() (list "-status_file" good))])
         (call-with-server (cons version args)
                           (lambda (port)
                             (define ctx (client (pair? args)))
                             (check-equal? (list (get port ctx) (get port ctx)) '(new reused)
                                           (format "~a: resumption ~s" version args))))))
     (when rkttls-available?
       (call-with-server
        '("-tls1_3")
        (lambda (port)
          (define ctx (rkttls-client-context #:trust (list (fx "cacert.pem"))))
          (define (resumed?)
            (define-values (i o) (rkttls-connect "127.0.0.1" port #:context ctx #:server-name "server.example.com" #:timeout 20))
            (write-string "GET / HTTP/1.0\r\n\r\n" o)
            (flush-output o)
            (void (port->string i))          ; the ticket comes before the page
            (close-output-port o)
            (hash-ref (rkttls-port-info i) 'resumed?))
          (check-false (resumed?) "rkttls: the first connection")
          (check-true (resumed?) "rkttls: the second one resumes"))))
     ;; the other way round: our server staples for s_client -status, in
     ;; TLS 1.2 in a CertificateStatus message
     (for ([version '("-tls1_2" "-tls1_3")])
       (define sctx (ssl-make-server-context 'auto))
       (ssl-load-certificate-chain! sctx (fx "server_crt.pem"))
       (ssl-load-private-key! sctx (fx "server_key.pem"))
       (ssl-set-ocsp-staple! sctx (file->bytes good))
       (define l (ssl-listen 0 5 #t "127.0.0.1" sctx))
       (define-values (_a port _b _c) (ssl-addresses l #t))
       (define server (thread (lambda ()
                                (define-values (i o) (ssl-accept l))
                                (close-output-port o)
                                (close-input-port i))))
       (define-values (sp sp-out sp-in sp-err)
         (subprocess #f #f 'stdout openssl "s_client" version "-status" "-connect" (format "127.0.0.1:~a" port)))
       (close-output-port sp-in)
       (define out (let ([ch (make-channel)]) (thread (lambda () (channel-put ch (port->string sp-out)))) ch))
       (check-not-false (sync/timeout 20 sp) (format "~a: s_client ends" version))
       (subprocess-kill sp #t)
       (check-regexp-match #rx"Cert Status: good" (or (sync/timeout 10 out) "") version)
       (close-input-port sp-out)
       (sync/timeout 10 server)
       (kill-thread server)
       (ssl-close l))
     (for ([f (directory-list dir #:build? #t)]) (delete-file f))
     (delete-directory dir)]))
