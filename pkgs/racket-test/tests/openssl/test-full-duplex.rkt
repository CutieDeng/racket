#lang racket/base

;; Full-duplex bulk transfer: each side writes a payload while reading the
;; other's, over TCP loopback (TLS 1.3 and 1.2) and over small pipes. With a
;; reader thread and a writer thread per side, the writer drains incoming
;; records while blocked on a full transport; the driver must keep the
;; record stream in order (one critical section takes transport bytes and
;; feeds the machine) and must wake a reader whose data the writer drained.

(require rackunit
         racket/tcp
         racket/port
         racket/runtime-path
         openssl)

(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")

(define (server-ctx protocol)
  (define c (ssl-make-server-context protocol))
  (ssl-load-private-key! c server-key) (ssl-load-certificate-chain! c server-crt)
  c)

;; -> the four results: each side wrote its payload and read the other's
(define (transfer protocol total connect)
  (define result (make-channel))
  (define payload (make-bytes total 65))
  (define (pump-side name in out)
    (thread (lambda ()
              (channel-put result
                           (with-handlers ([exn:fail? (lambda (e) (list name 'write-exn (exn-message e)))])
                             (write-bytes payload out) (flush-output out) (list name 'wrote)))))
    (thread (lambda ()
              (channel-put result
                           (with-handlers ([exn:fail? (lambda (e) (list name 'read-exn (exn-message e)))])
                             (define got (read-bytes total in))
                             (list name 'read (and (bytes? got) (bytes-length got))))))))
  (define-values (ci co si so) (connect))
  (thread (lambda ()
            (with-handlers ([exn:fail? (lambda (e) (channel-put result (list 'server 'hs-exn (exn-message e))))])
              (define-values (in out) (ports->ssl-ports si so #:mode 'accept #:context (server-ctx protocol)))
              (pump-side 'server in out))))
  (define-values (in out) (ports->ssl-ports ci co #:mode 'connect #:context (ssl-make-client-context protocol)
                                            #:hostname "server.example.com"))
  (pump-side 'client in out)
  (sort (for/list ([i 4]) (or (sync/timeout 60 result) 'timeout))
        string<? #:key (lambda (r) (format "~s" r))))

(define (tcp-pair)
  (define l (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (a port b c) (tcp-addresses l #t))
  (define accepted (make-channel))
  (thread (lambda () (define-values (si so) (tcp-accept l)) (tcp-close l) (channel-put accepted (cons si so))))
  (define-values (ci co) (tcp-connect "127.0.0.1" port))
  (define s (channel-get accepted))
  (values ci co (car s) (cdr s)))
(define (pipe-pair limit)
  (define-values (c->s-in c->s-out) (make-pipe limit))
  (define-values (s->c-in s->c-out) (make-pipe limit))
  (values s->c-in c->s-out c->s-in s->c-out))

(module+ test
  (define (expected total)
    (sort (list '(client wrote) '(server wrote) (list 'client 'read total) (list 'server 'read total))
          string<? #:key (lambda (r) (format "~s" r))))
  (for ([protocol (in-list '(auto tls12))])
    (for ([i 2])
      (check-equal? (transfer protocol (* 4 1024 1024) tcp-pair) (expected (* 4 1024 1024))
                    (format "~a over TCP, run ~a" protocol i)))
    (check-equal? (transfer protocol (* 1024 1024) (lambda () (pipe-pair 4096))) (expected (* 1024 1024))
                  (format "~a over 4 KiB pipes" protocol))))
