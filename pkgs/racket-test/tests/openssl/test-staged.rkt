#lang racket/base

;; Acceptance spec for the staged public API (design §17), written ahead of
;; the implementation: it probes for ports->ssl-ports/staged and skips
;; cleanly until the API exists, then drives staged handshakes over TCP
;; loopback for both roles and TLS 1.3/1.2. Adapted from the reference
;; staged-threaded-reference.patch acceptance.

(require rackunit
         racket/tcp
         racket/port
         racket/runtime-path
         openssl)

(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path cacert "cacert.pem")
(define (der-of pem-path)
  (define s (call-with-input-file pem-path port->bytes))
  ((dynamic-require 'net/base64 'base64-decode)
   (cadr (regexp-match #rx#"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----" s))))
(define server-der (der-of server-crt))

(define staged-ready?
  (with-handlers ([exn:fail? (lambda (_) #f)]) (dynamic-require 'openssl 'ssl-staged?) #t))
(define (ref name) (dynamic-require 'openssl name))

(module+ test
  (cond
    [(not staged-ready?) (eprintf "test-staged: staged API not implemented yet, skipped (design §17)\n")]
    [else
     (define ports->ssl-ports/staged (ref 'ports->ssl-ports/staged))
     (define ssl-staged-role (ref 'ssl-staged-role))
     (define ssl-staged-protocol-version (ref 'ssl-staged-protocol-version))
     (define ssl-staged-resumed? (ref 'ssl-staged-resumed?))
     (define ssl-staged-hostname (ref 'ssl-staged-hostname))
     (define ssl-staged-peer-certificates (ref 'ssl-staged-peer-certificates))
     (define ssl-staged-certificate-paths (ref 'ssl-staged-certificate-paths))
     (define ssl-staged-recommendation (ref 'ssl-staged-recommendation))
     (define ssl-staged-continue! (ref 'ssl-staged-continue!))
     (define ssl-staged-abort! (ref 'ssl-staged-abort!))

     (define (start-server ctx)
       (define listener (tcp-listen 0 8 #t "127.0.0.1"))
       (define-values (a port b c) (tcp-addresses listener #t))
       (thread (lambda ()
                 (let loop ()
                   (define-values (ti to) (tcp-accept listener))
                   (thread (lambda ()
                             (with-handlers ([exn:fail? (lambda (_) (close-input-port ti) (close-output-port to))])
                               (define-values (in out) (ports->ssl-ports ti to #:mode 'accept #:context ctx #:close-original? #t))
                               (write-bytes #"hello\n" out) (flush-output out)
                               (close-output-port out) (close-input-port in))))
                   (loop))))
       port)
     (define (server-ctx protocol)
       (define ctx (ssl-make-server-context protocol))
       (ssl-load-private-key! ctx server-key) (ssl-load-certificate-chain! ctx server-crt)
       ctx)
     (define (staged-connect port ctx)
       (define-values (ti to) (tcp-connect "127.0.0.1" port))
       (ports->ssl-ports/staged ti to #:mode 'connect #:context ctx #:hostname "server.example.com" #:close-original? #t))

     (for ([protocol (in-list '(auto tls12))])
       (define port (start-server (server-ctx protocol)))
       (define want (if (eq? protocol 'tls12) 'tls12 'tls13))
       ;; no trust configured: the caller sees the chain, the library would not verify
       (let ([st (staged-connect port (ssl-make-client-context protocol))])
         (check-equal? (ssl-staged-role st) 'client)
         (check-equal? (ssl-staged-protocol-version st) want)
         (check-false (ssl-staged-resumed? st))
         (check-equal? (ssl-staged-hostname st) "server.example.com")
         (check-equal? (ssl-staged-peer-certificates st) (list server-der))
         (check-equal? (ssl-staged-certificate-paths st) '())
         (define-values (verdict why) (ssl-staged-recommendation st))
         (check-equal? verdict 'accept-unverified)
         (define-values (in out) (ssl-staged-continue! st #:verified? #f))
         (check-equal? (read-line in) "hello")
         (check-false (ssl-peer-verified? in))
         (check-exn exn:fail? (lambda () (ssl-staged-continue! st)))   ; at most once
         (close-input-port in) (close-output-port out))
       ;; a trusting context: the library would accept, a path exists
       (let ([ctx (ssl-make-client-context protocol)])
         (ssl-load-verify-root-certificates! ctx cacert)
         (define st (staged-connect port ctx))
         (check-true (pair? (ssl-staged-certificate-paths st)))
         (define-values (verdict why) (ssl-staged-recommendation st))
         (check-equal? verdict 'accept)
         (define-values (in out) (ssl-staged-continue! st))
         (check-true (ssl-peer-verified? in))
         (close-input-port in) (close-output-port out))
       ;; abort sends an alert; the caller gets its ports closed
       (let ([st (staged-connect port (ssl-make-client-context protocol))])
         (ssl-staged-abort! st 'access-denied "nope")
         (check-exn exn:fail? (lambda () (ssl-staged-abort! st)))))]))
