#lang racket/base
(require rackunit
         racket/tcp
         openssl
         "local-server.rkt")

;; `ssl-peer-verified?` describes the connection: enabling verification
;; on the context after the connection was made without it must not make
;; the existing connection count as verified.

(define server-ctx (ssl-make-server-context 'auto))
(ssl-load-private-key! server-ctx server-key)
(ssl-load-certificate-chain! server-ctx server-crt)

(define-values (port results) (start-server server-ctx))

(module+ test
  (define ctx (ssl-make-client-context 'auto))   ; no verification
  (define-values (ti to) (tcp-connect "127.0.0.1" port))
  (define-values (in out)
    (ports->ssl-ports ti to #:mode 'connect #:context ctx #:hostname "server.example.com"
                      #:close-original? #t))
  (check-equal? (read-line in) "hello")
  (check-false (ssl-peer-verified? in) "before changing the context")
  (ssl-set-verify! ctx #t)
  (check-false (ssl-peer-verified? in) "after enabling verification on the context")
  (close-input-port in)
  (close-output-port out))

;; The context's chain-verdict cache (keyed by its anchors) must not make a
;; later connection inherit a verdict reached under other anchors: a context
;; that gains roots verifies the same chain afresh, and one that verified
;; keeps verifying.
(module+ test
  (define (connect ctx)
    (define-values (ti to) (tcp-connect "127.0.0.1" port))
    (define-values (in out)
      (ports->ssl-ports ti to #:mode 'connect #:context ctx #:hostname "server.example.com" #:close-original? #t))
    (check-equal? (read-line in) "hello")
    (begin0 (ssl-peer-verified? in)
      (close-input-port in) (close-output-port out)))
  (define ctx2 (ssl-make-client-context 'auto))
  (check-false (connect ctx2) "no roots: unverified")
  (check-false (connect ctx2) "still no roots")
  (ssl-load-verify-root-certificates! ctx2 cacert)
  (check-true (connect ctx2) "roots loaded: the same chain now verifies")
  (check-true (connect ctx2) "and keeps verifying (cached verdict)"))
