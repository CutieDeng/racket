#lang racket/base

;; Acceptance spec for the public `openssl/tls-machine` module (design §16),
;; written ahead of the module: it probes for the module and skips cleanly
;; until it exists, then exercises the public surface by connecting a client
;; and a server machine in memory (no ports, no threads).

(require rackunit
         racket/file
         racket/runtime-path)

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))

;; probe: is the public module present?
(define tm
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (dynamic-require 'openssl/tls-machine 'tls-step)
    'openssl/tls-machine))
(define (ref name) (dynamic-require tm name))

(module+ test
  (cond
    [(not tm) (eprintf "test-tls-machine: openssl/tls-machine not implemented yet, skipped (design §16)\n")]
    [else
     (define make-tls-config (ref 'make-tls-config))
     (define make-tls-client (ref 'make-tls-client))
     (define make-tls-server (ref 'make-tls-server))
     (define tls-step (ref 'tls-step))
     (define tls-start (ref 'tls-start))
     (define machine-phase (ref 'machine-phase))
     (define tls-input-bytes (ref 'tls-input-bytes))
     (define tls-input-decide (ref 'tls-input-decide))
     (define tls-input-send (ref 'tls-input-send))
     (define tls-accept (ref 'tls-accept))
     (define tls-peer-identity? (ref 'tls-peer-identity?))
     (define tls-peer-identity-peer-certs (ref 'tls-peer-identity-peer-certs))
     (define tls-established? (ref 'tls-established?))
     (define tls-established-version (ref 'tls-established-version))
     (define tls-app-data? (ref 'tls-app-data?))
     (define tls-app-data-bytes (ref 'tls-app-data-bytes))

     (define server-ders
       (let ([s (fixture "server_crt.pem")])
         (list ((dynamic-require 'net/base64 'base64-decode)
                (cadr (regexp-match #rx#"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----" s))))))
     (define server-key ((dynamic-require 'openssl/private/rktcrypto-x509 'pem->private-key) (fixture "server_key.pem")))

     (define (find pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
     ;; shuttle bytes between two machines until neither produces output
     (define (run c s #:c-in [ci #""] #:s-in [si #""])
       (let loop ([c c] [s s] [ci ci] [si si] [ce '()] [se '()] [first? #t])
         (cond
           [(and (not first?) (zero? (bytes-length ci)) (zero? (bytes-length si))) (values c s ce se)]
           [else
            (define-values (c* co cev) (tls-step c (tls-input-bytes ci)))
            (define-values (s* so sev) (tls-step s (tls-input-bytes (bytes-append si co))))
            (loop c* s* so #"" (append ce cev) (append se sev) #f)])))

     (define client (make-tls-client (make-tls-config #:server-name "localhost")))
     (define server (make-tls-server (make-tls-config #:identity (cons server-ders server-key)
                                                      #:ticket-key (make-bytes 32 1))))
     ;; the client stops at the peer-identity decision point
     (define-values (c1 s1 ce1 se1) (run client server))
     (check-equal? (machine-phase c1) 'awaiting-decision)
     (define id (find tls-peer-identity? ce1))
     (check-true (tls-peer-identity? id))
     (check-equal? (tls-peer-identity-peer-certs id) server-ders)
     ;; wrong input in the wrong state raises a contract error
     (check-exn exn:fail:contract? (lambda () (tls-step s1 (tls-input-decide (tls-accept #t)))))
     ;; accept -> both open
     (define-values (c2 co ce2) (tls-step c1 (tls-input-decide (tls-accept #t))))
     (define-values (c3 s3 ce3 se3) (run c2 s1 #:s-in co))
     (define sid (find tls-peer-identity? se3))
     (define-values (s4 so se4) (tls-step s3 (tls-input-decide (tls-accept #t))))
     (define-values (c5 s5 ce5 se5) (run c3 s4 #:c-in so))
     (check-equal? (machine-phase c5) 'open)
     (check-equal? (machine-phase s5) 'open)
     (check-equal? (tls-established-version (find tls-established? (append ce1 ce2 ce3 ce5))) 'tls13)
     ;; application data flows
     (let*-values ([(c6 co _) (tls-step c5 (tls-input-send #"ping from the public machine"))]
                   [(c7 s7 ce se) (run c6 s5 #:s-in co)])
       (check-equal? (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? se)))
                     #"ping from the public machine"))
     ;; determinism: the same injected randomness gives the same first flight
     (define (first-flight)
       (let-values ([(m out evs) (tls-start (make-tls-client (make-tls-config #:server-name "h"
                                              #:random-bytes (let ([i 0]) (lambda (n) (begin0 (make-bytes n (modulo (add1 i) 256)) (set! i (add1 i))))))))])
         out))
     (check-equal? (first-flight) (first-flight))]))
