#lang racket/base
;; S1 (tls-proto P3): once a read key is installed, an UNAUTHENTICATED
;; plaintext record of a type other than application_data must be rejected
;; (RFC 8446 §5.1), or an on-path attacker could inject a plaintext
;; close_notify (silent truncation) or desynchronise the handshake.
;;
;; Demonstration on the public sans-IO machine: a client and a server
;; complete a TLS 1.3 handshake in memory; the server then receives a forged
;; plaintext alert record. Expected output: "record REJECTED".
(require openssl/tls-machine racket/file racket/runtime-path)

(define-runtime-path fixtures "../..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define server-ders ((dynamic-require 'openssl/private/rktcrypto-x509 'pem->der-list) (fixture "server_crt.pem")))
(define server-key ((dynamic-require 'openssl/private/rktcrypto-x509 'pem->private-key) (fixture "server_key.pem")))

(define (run c s c-in s-in)
  (let loop ([c c] [s s] [c-in c-in] [s-in s-in] [first? #t])
    (if (and (not first?) (zero? (bytes-length c-in)) (zero? (bytes-length s-in)))
        (values c s)
        (let*-values ([(c* c-out _) (tls-step c (tls-input-bytes c-in))]
                      [(s* s-out _) (tls-step s (tls-input-bytes (bytes-append s-in c-out)))])
          (loop c* s* s-out #"" #f)))))
(define (decide m) (let-values ([(m* out _) (tls-step m (tls-input-decide (tls-accept #t)))]) (values m* out)))

(define-values (c1 s1) (run (make-tls-client (make-tls-config #:server-name "localhost"))
                            (make-tls-server (make-tls-config #:identity (cons server-ders server-key))) #"" #""))
(define-values (c2 co) (decide c1))
(define-values (c3 s3) (run c2 s1 #"" co))
(define-values (s4 so) (decide s3))
(define-values (c5 s5) (run c3 s4 so #""))
(printf "handshake done: client ~a, server ~a\n" (machine-phase c5) (machine-phase s5))

;; a genuine encrypted record from the client, then a forged PLAINTEXT alert
;; (type 21, warning close_notify) with no key and no tag
(define-values (c6 real _) (tls-step c5 (tls-input-send #"secret-data")))
(define-values (s6 _o evs) (tls-step s5 (tls-input-bytes (bytes-append real (bytes 21 3 3 0 2 1 0)))))
(for ([e evs])
  (cond [(tls-app-data? e) (printf "record 1: application data ~s (decrypted real data)\n" (tls-app-data-bytes e))]
        [(tls-fatal? e) (printf "record REJECTED: alert ~a, ~a\n" (tls-fatal-alert e) (tls-fatal-message e))]
        [(tls-peer-closed? e) (printf "record 2: forged plaintext close_notify ACCEPTED -> silent truncation\n")]))
(printf "server phase: ~a\n" (machine-phase s6))
