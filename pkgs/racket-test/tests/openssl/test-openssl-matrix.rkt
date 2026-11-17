#lang racket/base

;; Interoperation matrix with OpenSSL 3 through the public port API: every
;; cipher suite in both directions (our server vs s_client, our client vs
;; s_server), each with and without a client certificate, and session
;; resumption for TLS 1.3 and 1.2 in both directions. The negotiated suite
;; and resumption are read from the OpenSSL side's output. Skipped without
;; OpenSSL 3. PLT_TLS_MATRIX=quick runs one suite per family.

(require rackunit
         racket/runtime-path
         racket/port
         racket/string
         racket/system
         racket/list
         racket/file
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

;; (name version ecdsa?)
(define all-suites
  '(("TLS_AES_128_GCM_SHA256" tls13 #f) ("TLS_AES_256_GCM_SHA384" tls13 #f) ("TLS_CHACHA20_POLY1305_SHA256" tls13 #f)
    ("ECDHE-RSA-AES128-GCM-SHA256" tls12 #f) ("ECDHE-RSA-AES256-GCM-SHA384" tls12 #f) ("ECDHE-RSA-CHACHA20-POLY1305" tls12 #f)
    ("ECDHE-ECDSA-AES128-GCM-SHA256" tls12 #t) ("ECDHE-ECDSA-AES256-GCM-SHA384" tls12 #t) ("ECDHE-ECDSA-CHACHA20-POLY1305" tls12 #t)
    ("DHE-RSA-AES128-GCM-SHA256" tls12 #f) ("DHE-RSA-AES256-GCM-SHA384" tls12 #f) ("DHE-RSA-CHACHA20-POLY1305" tls12 #f)
    ("ECDHE-RSA-AES128-SHA256" tls12 #f) ("ECDHE-RSA-AES256-SHA384" tls12 #f) ("ECDHE-RSA-AES128-SHA" tls12 #f) ("ECDHE-RSA-AES256-SHA" tls12 #f)
    ("ECDHE-ECDSA-AES128-SHA256" tls12 #t) ("ECDHE-ECDSA-AES256-SHA384" tls12 #t) ("ECDHE-ECDSA-AES128-SHA" tls12 #t) ("ECDHE-ECDSA-AES256-SHA" tls12 #t)
    ("DHE-RSA-AES128-SHA256" tls12 #f) ("DHE-RSA-AES256-SHA256" tls12 #f) ("DHE-RSA-AES128-SHA" tls12 #f) ("DHE-RSA-AES256-SHA" tls12 #f)))
(define suites
  (if (equal? (getenv "PLT_TLS_MATRIX") "quick")
      (filter (lambda (s) (member (car s) '("TLS_AES_128_GCM_SHA256" "ECDHE-RSA-AES128-GCM-SHA256" "ECDHE-ECDSA-AES128-GCM-SHA256"
                                            "DHE-RSA-AES128-GCM-SHA256" "ECDHE-RSA-AES128-SHA256" "DHE-RSA-AES128-SHA")))
              all-suites)
      all-suites))

(define (drain p) (thread (lambda () (copy-port p (open-output-nowhere)))))
(define (version-args v) (if (eq? v 'tls13) '("-tls1_3") '("-tls1_2")))
(define (suite-args name v) (if (eq? v 'tls13) (list "-ciphersuites" name) (list "-cipher" name)))

(define (server-ctx ecdsa? #:client-certs? cc?)
  (define ctx (ssl-make-server-context 'auto))
  (ssl-load-private-key! ctx (fx (if ecdsa? "server_ec_key.pem" "server_key.pem")))
  (ssl-load-certificate-chain! ctx (fx (if ecdsa? "server_ec_crt.pem" "server_crt.pem")))
  (when cc? (ssl-load-verify-root-certificates! ctx (fx "cacert.pem")) (ssl-set-verify! ctx #t))
  ctx)
(define (client-ctx #:identity? id?)
  (define ctx (ssl-make-client-context 'auto))
  (ssl-load-verify-root-certificates! ctx (fx "cacert.pem")) (ssl-set-verify! ctx #t)
  (when id? (ssl-load-private-key! ctx (fx "client_key.pem")) (ssl-load-certificate-chain! ctx (fx "client_crt.pem")))
  ctx)

;; ---- our server vs s_client: -> (list negotiated-suite server-verified? subject reused?) ----
(define (vs-s_client name v ecdsa? #:client-cert? cc? #:sess-out [sess-out #f] #:sess-in [sess-in #f] #:ctx [ctx #f])
  (define l (ssl-listen 0 4 #t "127.0.0.1" (or ctx (server-ctx ecdsa? #:client-certs? cc?))))
  (define-values (a port b c) (ssl-addresses l #t))
  (define report (make-channel))
  (thread (lambda ()
            (channel-put report
                         (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
                           (define-values (in out) (ssl-accept l))
                           (define line (read-line in))
                           (write-bytes #"pong\n" out) (flush-output out)
                           (begin0 (list line (ssl-peer-verified? in) (ssl-peer-subject-name in))
                             (close-output-port out) (close-input-port in) (ssl-close l))))))
  (define-values (sp out in err)
    (apply subprocess #f #f #f openssl "s_client" "-connect" (format "127.0.0.1:~a" port)
           "-CAfile" (fx "cacert.pem") "-servername" "server.example.com" "-verify_return_error" "-ign_eof"
           (append (version-args v) (suite-args name v)
                   (if cc? (list "-cert" (fx "client_crt.pem") "-key" (fx "client_key.pem")) '())
                   (if sess-in (list "-sess_in" sess-in) '())
                   (if sess-out (list "-sess_out" sess-out) '()))))
  (drain err)
  (write-bytes #"ping\n" in) (flush-output in)
  (define r (sync/timeout 15 report))
  (define text (let loop ([acc '()] [n 0])
                 (define l (sync/timeout 5 (read-line-evt out)))
                 (if (or (not l) (eof-object? l) (> n 400)) (string-join (reverse acc) "\n") (loop (cons l acc) (add1 n)))))
  (close-output-port in) (close-input-port out)
  (subprocess-kill sp #t) (subprocess-wait sp)
  (define cipher (let ([m (regexp-match #rx"Cipher is ([A-Z0-9_-]+)" text)]) (and m (cadr m))))
  (define reused? (regexp-match? #rx"\nReused," text))
  (list r cipher reused?))

;; ---- our client vs s_server (-www: a status page naming the cipher and New/Reused) ----
;; -> a list per connection of (list verified? cipher reused?) or (list 'exn message)
(define (vs-s_server name v ecdsa? #:client-cert? cc? #:connections [n 1])
  (define-values (sp out in err)
    (apply subprocess #f #f #f openssl "s_server" "-accept" "127.0.0.1:0" "-naccept" (number->string n) "-www"
           "-cert" (fx (if ecdsa? "server_ec_crt.pem" "server_crt.pem")) "-key" (fx (if ecdsa? "server_ec_key.pem" "server_key.pem"))
           "-CAfile" (fx "cacert.pem")
           (append (version-args v) (suite-args name v) (if cc? (list "-Verify" "1") '()))))
  (define port
    (let loop ([k 0])
      (define line (read-line out))
      (cond [(eof-object? line) (error 's_server "exited: ~a" (port->string err))]
            [(regexp-match #rx"^ACCEPT [^:]*:([0-9]+)" line) => (lambda (m) (string->number (cadr m)))]
            [(> k 80) (error 's_server "no ACCEPT")] [else (loop (add1 k))])))
  (drain err) (drain out)
  (define ctx (client-ctx #:identity? cc?))
  (define results
    (for/list ([i n])
      (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
        (define-values (cin cout) (ssl-connect "127.0.0.1" port ctx))
        (write-bytes #"GET / HTTP/1.0\r\n\r\n" cout) (flush-output cout)
        (define page (port->string cin))
        (close-output-port cout) (close-input-port cin)
        (list (ssl-peer-verified? cin)
              (let ([m (regexp-match #rx"Cipher is ([A-Z0-9_-]+)" page)]) (and m (cadr m)))
              (regexp-match? #rx"Reused, TLS" page)))))
  (subprocess-kill sp #t) (subprocess-wait sp)
  results)

(module+ test
  (cond
    [(not openssl) (eprintf "test-openssl-matrix: no OpenSSL 3 binary found, skipped\n")]
    [else
     (for ([s (in-list suites)])
       (define-values (name v ecdsa?) (apply values s))
       ;; our server
       (for ([cc? '(#f #t)])
         (define r (vs-s_client name v ecdsa? #:client-cert? cc?))
         (check-equal? (car r) (list "ping" cc? (and cc? client-subject)) (format "server ~a client-cert ~a" name cc?))
         (check-equal? (cadr r) name (format "server ~a: negotiated" name)))
       ;; our client
       (for ([cc? '(#f #t)])
         (check-equal? (vs-s_server name v ecdsa? #:client-cert? cc?) (list (list #t name #f))
                       (format "client ~a client-cert ~a" name cc?))))
     ;; resumption, both directions, both versions
     (for ([v '(tls13 tls12)])
       (define name (if (eq? v 'tls13) "TLS_AES_128_GCM_SHA256" "ECDHE-RSA-AES128-GCM-SHA256"))
       (define sess (make-temporary-file "sess~a"))
       (delete-file sess)
       (define ctx (server-ctx #f #:client-certs? #f))         ; one context: one ticket key
       (define first (vs-s_client name v #f #:client-cert? #f #:sess-out (path->string sess) #:ctx ctx))
       (check-equal? (car first) (list "ping" #f #f))
       (check-false (caddr first) (format "~a: first s_client connection is new" v))
       (check-true (file-exists? sess) (format "~a: s_client saved its session" v))
       (define second (vs-s_client name v #f #:client-cert? #f #:sess-in (path->string sess) #:ctx ctx))
       (check-true (caddr second) (format "~a: second s_client connection is reused" v))
       (check-equal? (car second) (list "ping" #f #f))
       (when (file-exists? sess) (delete-file sess))
       (check-equal? (vs-s_server name v #f #:client-cert? #f #:connections 2)
                     (list (list #t name #f) (list #t name #t))
                     (format "~a: the second connection to s_server is resumed" v)))]))
