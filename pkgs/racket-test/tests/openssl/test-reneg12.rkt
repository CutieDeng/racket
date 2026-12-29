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
                           ;; a failed authentication ended the connection
                           (when (eq? vr 'ok) (write-bytes #"after\n" out) (flush-output out))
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
       (close-output-port out) (close-input-port in))

     ;; the renegotiation runs while the client is uploading over small pipes
     ;; without reading: our records must stay in sequence order while the
     ;; writer drains input, and the server gets every byte
     (let ()
       (define total (* 1024 1024))
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (ssl-load-verify-root-certificates! sctx cacert)
       (define cctx (ssl-make-client-context 'tls12))
       (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
       (define-values (c->s-in c->s-out) (make-pipe 4096))
       (define-values (s->c-in s->c-out) (make-pipe 4096))
       (define result (make-channel))
       (thread (lambda ()
                 (channel-put result
                              (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                                (define-values (in out) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context sctx))
                                (define first (read-bytes 65536 in))
                                (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                             (ssl-try-verify! in #t) 'ok))
                                (define rest (read-bytes (- total 65536) in))
                                (list (bytes-length first) vr (ssl-peer-verified? in) (and (bytes? rest) (bytes-length rest)))))))
       (define-values (in out) (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context cctx #:hostname "server.example.com"))
       (write-bytes (make-bytes total 66) out) (flush-output out)
       (check-equal? (sync/timeout 30 result) (list 65536 'ok #t (- total 65536)))
       (close-output-port out) (close-input-port in))

     ;; a client that only writes after answering the HelloRequest: the write
     ;; path finishes the renegotiation, so the server's request returns and
     ;; the data arrives
     (let ()
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (ssl-load-verify-root-certificates! sctx cacert)
       (define cctx (ssl-make-client-context 'tls12))
       (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
       (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
       (define-values (a port b c) (ssl-addresses l #t))
       (define result (make-channel))
       (thread (lambda ()
                 (channel-put result
                              (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                                (define-values (in out) (ssl-accept l))
                                (read-line in)
                                (write-bytes #"hello\n" out) (flush-output out)
                                (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                             (ssl-try-verify! in #t) 'ok))
                                (define got (read-bytes 65536 in))
                                (ssl-close l)
                                (list vr (ssl-peer-verified? in) (and (bytes? got) (bytes-length got)))))))
       (define-values (in out) (ssl-connect "127.0.0.1" port cctx))
       (write-bytes #"go\n" out) (flush-output out)
       (sleep 0.3)                                   ; hello and the HelloRequest arrive together
       (check-equal? (read-line in) "hello")         ; consumes the HelloRequest: the ClientHello goes out
       (define unique0 (ssl-channel-binding in 'tls-unique))
       (write-bytes (make-bytes 65536 67) out) (flush-output out)   ; no read: the write drives the handshake
       (check-equal? (sync/timeout 10 result) (list 'ok #t 65536))
       (check-not-equal? (ssl-channel-binding in 'tls-unique) unique0)
       (close-output-port out) (close-input-port in))

     ;; a full-duplex client -- one thread uploading, one reading the echo --
     ;; while the server renegotiates for its certificate in the middle of the
     ;; transfer: the decision the renegotiation needs is made exactly once
     ;; although both client threads drive the machine. The client reads until
     ;; the server closes, so the HelloRequest is always seen.
     (for ([round 3])
       (define total (* 8 1024 1024))
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (ssl-load-verify-root-certificates! sctx cacert)
       (define cctx (ssl-make-client-context 'tls12))
       (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
       (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
       (define-values (a port b c) (ssl-addresses l #t))
       (define result (make-channel))
       (thread (lambda ()
                 (channel-put result
                              (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                                (define-values (in out) (ssl-accept l))
                                (define echo (thread (lambda ()
                                                       (let loop ([n 0])
                                                         (when (< n total)
                                                           (define g (read-bytes (min 65536 (- total n)) in))
                                                           (unless (eof-object? g)
                                                             (write-bytes g out) (flush-output out)
                                                             (loop (+ n (bytes-length g)))))))))
                                (sleep 0.002)
                                (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                             (ssl-try-verify! in #t) 'ok))
                                (thread-wait echo)
                                (ssl-close l)
                                (begin0 (list vr (ssl-peer-verified? in))
                                  (close-output-port out) (close-input-port in))))))
       (define-values (in out) (ssl-connect "127.0.0.1" port cctx))
       (define reader (thread (lambda () (let loop ([n 0]) (define g (read-bytes 65536 in)) (if (eof-object? g) n (loop (+ n (bytes-length g))))))))
       (define writer (thread (lambda () (write-bytes (make-bytes total 68) out) (flush-output out))))
       (check-equal? (sync/timeout 60 result) (list 'ok #t) (format "round ~a" round))
       (check-true (and (sync/timeout 60 writer) #t) "writer finished")
       (check-true (and (sync/timeout 60 reader) #t) "reader finished")
       (close-output-port out) (close-input-port in))

     ;; a client writing while a reader thread answers the HelloRequest: the
     ;; reader thread may feed the server's last flight, and the writer, which
     ;; waits for the handshake to finish, must notice that without the
     ;; server sending anything more (the server here stays silent until the
     ;; writer has returned)
     (let ()
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (ssl-load-verify-root-certificates! sctx cacert)
       (define cctx (ssl-make-client-context 'tls12))
       (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
       (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
       (define-values (a port b c) (ssl-addresses l #t))
       (for ([round (in-range 20)])
         (define verified (make-semaphore 0))      ; the server's request has returned
         (define writer-done (make-semaphore 0))   ; the client's writer thread has returned
         (define result (make-channel))
         (thread (lambda ()
                   (channel-put result
                                (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                                  (define-values (in out) (ssl-accept l))
                                  (read-line in)
                                  (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                               (ssl-try-verify! in #t) 'ok))
                                  (semaphore-post verified)
                                  (define w (sync/timeout 5 writer-done))
                                  (write-bytes #"after\n" out) (flush-output out)
                                  (begin0 (list vr (ssl-peer-verified? in) (and w #t))
                                    (close-output-port out) (close-input-port in))))))
         (define-values (in out) (ssl-connect "127.0.0.1" port cctx))
         (write-bytes #"go\n" out) (flush-output out)
         (define reply (make-channel))
         ;; a polling reader: it answers the HelloRequest and feeds most of the
         ;; server's flights, so the writer finds the bytes already taken
         (define reader (thread (lambda ()
                                  (define buf (make-bytes 64))
                                  (let loop ()
                                    (define n (read-bytes-avail!* buf in))
                                    (if (eqv? n 0) (loop) (channel-put reply (bytes->string/utf-8 (subbytes buf 0 n))))))))
         (define writer (thread (lambda ()
                                  (let loop ()                 ; each write waits for the renegotiation to finish
                                    (write-bytes #"x\n" out) (flush-output out)
                                    (unless (semaphore-try-wait? verified) (loop)))
                                  (semaphore-post writer-done))))
         (check-true (and (sync/timeout 10 writer) #t) (format "round ~a: the writer returned" round))
         (check-equal? (sync/timeout 10 result) (list 'ok #t #t) (format "round ~a" round))
         (check-equal? (sync/timeout 10 reply) "after\n" (format "round ~a: the reader got the reply" round))
         (close-output-port out) (close-input-port in))
       (ssl-close l))

     ;; while the server's request waits for the client's answer, another
     ;; server thread reads the application data the client sent before
     ;; answering (the client reads, and so answers, only a second later)
     (let ()
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (ssl-load-verify-root-certificates! sctx cacert)
       (define cctx (ssl-make-client-context 'tls12))
       (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
       (define l (ssl-listen 0 4 #t "127.0.0.1" sctx))
       (define-values (a port b c) (ssl-addresses l #t))
       (define result (make-channel))
       (thread (lambda ()
                 (channel-put result
                              (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                                (define-values (in out) (ssl-accept l))
                                (read-line in)
                                (define second (make-channel))
                                (thread (lambda () (channel-put second (cons (read-line in) (current-inexact-milliseconds)))))
                                (define vr (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                             (ssl-try-verify! in #t) 'ok))
                                (define verified-at (current-inexact-milliseconds))
                                (define got (sync/timeout 10 second))
                                (write-bytes #"after\n" out) (flush-output out)
                                (ssl-close l)
                                (begin0 (list vr (ssl-peer-verified? in) (car got) (- verified-at (cdr got)))
                                  (close-output-port out) (close-input-port in))))))
       (define-values (in out) (ssl-connect "127.0.0.1" port cctx))
       (write-bytes #"one\n" out) (flush-output out)
       (sleep 0.3)                                   ; the request is waiting by now
       (write-bytes #"two\n" out) (flush-output out)
       (sleep 1)                                     ; the HelloRequest waits unanswered in the transport
       (check-equal? (read-line in) "after")
       (define r (sync/timeout 10 result))
       (check-equal? (and (list? r) (list (car r) (cadr r) (caddr r))) (list 'ok #t "two"))
       (check-true (and (list? r) (> (cadddr r) 500)) (format "the second line was read before the request returned: ~a" r))
       (close-output-port out) (close-input-port in))

     ;; a client that answers the HelloRequest with close_notify instead of a
     ;; ClientHello: the server's request fails instead of waiting forever
     (let ()
       (define tm (dynamic-require 'openssl/tls-machine 'tls-step))
       (define (ref n) (dynamic-require 'openssl/tls-machine n))
       (define make-tls-client (ref 'make-tls-client)) (define make-tls-config (ref 'make-tls-config))
       (define machine-phase (ref 'machine-phase)) (define tls-input-bytes (ref 'tls-input-bytes))
       (define tls-input-decide (ref 'tls-input-decide)) (define tls-input-close (ref 'tls-input-close))
       (define tls-accept (ref 'tls-accept))
       (define sctx (ssl-make-server-context 'tls12))
       (ssl-load-private-key! sctx server-key) (ssl-load-certificate-chain! sctx server-crt)
       (define-values (c->s-in c->s-out) (make-pipe))
       (define-values (s->c-in s->c-out) (make-pipe))
       (define result (make-channel))
       (thread (lambda ()
                 (channel-put result
                              (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                                (define-values (in out) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context sctx))
                                (with-handlers ([exn:fail? (lambda (e) (list 'verify-exn (exn-message e)))])
                                  (ssl-set-verify! in #t) 'ok)))))
       (define (drive m input)
         (let loop ([m m] [input input])
           (define-values (m* o evs) (tm m input))
           (write-bytes o c->s-out) (flush-output c->s-out)
           (case (machine-phase m*)
             [(open awaiting-decision closed) m*]
             [else (define b (make-bytes 16384)) (define n (read-bytes-avail! b s->c-in))
                   (loop m* (tls-input-bytes (subbytes b 0 n)))])))
       (define m1 (drive (make-tls-client (make-tls-config #:versions '(tls12) #:server-name "server.example.com")) (tls-input-bytes #"")))
       (define m2 (drive m1 (tls-input-decide (tls-accept #t))))
       ;; the HelloRequest may arrive with the server Finished, in which case
       ;; the machine has already answered it and waits at the renegotiation's
       ;; decision point; either way, close our write direction now
       (check-true (and (memq (machine-phase m2) '(open awaiting-decision)) #t))
       (let-values ([(m3 o evs) (tm m2 (tls-input-close))])
         (write-bytes o c->s-out) (flush-output c->s-out))
       (define r (sync/timeout 10 result))
       (check-true (pair? r))
       (check-regexp-match #rx"ssl-set-verify!: failed .*closed the connection" (cadr r)))]))
