#lang racket/base

;; The protocol symbols of `ssl-make-client-context` and
;; `ssl-make-server-context` select the documented TLS versions, on both
;; sides: 'tls13 is TLS 1.3 only, 'tls12 is TLS 1.2 only, 'auto / 'secure /
;; 'sslv2-or-v3 negotiate the best version both sides have. This
;; implementation has TLS 1.2 and 1.3 only: 'tls and 'tls11 select TLS 1.2
;; only, and the SSL symbols are refused when a context is made.

(require rackunit
         racket/runtime-path
         openssl
         openssl/tls-machine
         (only-in openssl/private/tls/machine tls-config-versions)
         (only-in openssl/private/rktcrypto-driver make-config-from))

(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")

(define (server-ctx proto)
  (define c (ssl-make-server-context proto))
  (ssl-load-certificate-chain! c server-crt)
  (ssl-load-private-key! c server-key)
  c)

;; -> (list server-outcome client-outcome): a version symbol or 'failed
(define (negotiate server-proto client-proto)
  (define l (ssl-listen 0 5 #t "127.0.0.1" (server-ctx server-proto)))
  (define-values (a port b c) (ssl-addresses l #t))
  (define result (make-channel))
  (thread (lambda ()
            (channel-put result
                         (with-handlers ([exn:fail:network? (lambda (e) 'failed)])
                           (define-values (i o) (ssl-accept l))
                           (ssl-protocol-version i)))))
  (define client
    (with-handlers ([exn:fail:network? (lambda (e) 'failed)])
      (define-values (i o) (ssl-connect "127.0.0.1" port (ssl-make-client-context client-proto)))
      (ssl-protocol-version i)))
  (define server (or (sync/timeout 20 result) 'timeout))
  (ssl-close l)
  (list server client))

(module+ test
  ;; ---- the versions a symbol enables (the driver's configuration) ----
  (define (versions role proto) (tls-config-versions (make-config-from role (hasheq 'protocol proto 'key 'k 'cert-ders '(#"c")))))
  (for ([role (in-list '(client server))])
    (check-equal? (versions role 'tls13) '(tls13) (format "~a tls13" role))
    (check-equal? (versions role 'tls12) '(tls12) (format "~a tls12" role))
    (check-equal? (versions role 'auto) '(tls13 tls12) (format "~a auto" role))
    (check-equal? (versions role 'secure) '(tls13 tls12) (format "~a secure" role))
    (check-equal? (versions role 'sslv2-or-v3) '(tls13 tls12) (format "~a sslv2-or-v3" role))
    (check-equal? (versions role 'tls) '(tls12) (format "~a tls" role))
    (check-equal? (versions role 'tls11) '(tls12) (format "~a tls11" role))
    (check-exn exn:fail? (lambda () (versions role 'sslv3)) (format "~a sslv3" role))
    (check-exn exn:fail? (lambda () (versions role 'sslv2)) (format "~a sslv2" role)))

  ;; a 'tls13 client's ClientHello offers TLS 1.3 only: no TLS 1.2 suite
  ;; (TLS 1.3 suites are 0x13xx)
  (let ()
    (define-values (m out evs) (tls-start (make-tls-client (make-config-from 'client (hasheq 'protocol 'tls13 'host "h")))))
    ;; record(5) handshake header(4) version(2) random(32) session id<1>(1+32) suites<2>
    (define at (+ 5 4 2 32 1 32))
    (define n (+ (* 256 (bytes-ref out at)) (bytes-ref out (add1 at))))
    (define suites (for/list ([i (in-range 0 n 2)])
                     (+ (* 256 (bytes-ref out (+ at 2 i))) (bytes-ref out (+ at 3 i)))))
    (check-true (pair? suites))
    (check-true (for/and ([s (in-list suites)]) (= #x13 (arithmetic-shift s -8)))
                (format "suites offered by a 'tls13 client: ~s" suites)))

  ;; ---- supported-*-protocols: exactly the symbols a context can be made with ----
  (let ([all '(secure auto sslv2-or-v3 sslv2 sslv3 tls tls11 tls12 tls13)]   ; ssl-protocol-symbol/c
        [accepted '(secure auto sslv2-or-v3 tls tls11 tls12 tls13)])
    (check-equal? (supported-client-protocols) accepted)
    (check-equal? (supported-server-protocols) accepted)
    (for ([proto (in-list all)])
      (define (makes? make) (with-handlers ([exn:fail? (lambda (e) #f)]) (and (make proto) #t)))
      (check-equal? (makes? ssl-make-client-context) (and (memq proto (supported-client-protocols)) #t)
                    (format "client context ~s vs supported-client-protocols" proto))
      (check-equal? (makes? ssl-make-server-context) (and (memq proto (supported-server-protocols)) #t)
                    (format "server context ~s vs supported-server-protocols" proto))))

  ;; ---- contexts: the SSL symbols are not supported ----
  (for ([proto (in-list '(sslv2 sslv3))])
    (check-exn #rx"protocol not supported" (lambda () (ssl-make-client-context proto)))
    (check-exn #rx"protocol not supported" (lambda () (ssl-make-server-context proto)))
    (check-false (memq proto (supported-client-protocols)))
    (check-false (memq proto (supported-server-protocols))))

  ;; ---- what two contexts negotiate ----
  (define cases
    ;; server client -> expected (list server client)
    '((tls13 tls13 (tls13 tls13))
      (tls13 tls12 (failed failed))      ; a TLS 1.3-only server refuses a TLS 1.2 client
      (tls12 tls13 (failed failed))      ; a TLS 1.3-only client refuses a TLS 1.2 server
      (tls12 tls12 (tls12 tls12))
      (auto tls13 (tls13 tls13))
      (tls13 auto (tls13 tls13))
      (auto tls12 (tls12 tls12))
      (tls12 auto (tls12 tls12))
      (auto auto (tls13 tls13))
      (secure auto (tls13 tls13))        ; for a server, 'secure is 'auto
      (sslv2-or-v3 sslv2-or-v3 (tls13 tls13))
      (tls auto (tls12 tls12))           ; 'tls and 'tls11: TLS 1.2 only
      (auto tls11 (tls12 tls12))
      (tls tls13 (failed failed))
      (tls13 tls11 (failed failed))))
  (for ([c (in-list cases)])
    (check-equal? (negotiate (car c) (cadr c)) (caddr c)
                  (format "server ~s, client ~s" (car c) (cadr c)))))
