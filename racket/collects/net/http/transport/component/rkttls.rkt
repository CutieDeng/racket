#lang racket/base
;; TLS listener: TCP accept, then the rkttls server handshake (openssl/rkttls) in the connection's own
;; thread, so a slow or silent client does not hold up accepting.

(require racket/tcp
         openssl/rkttls
         "../util/interface.rkt")

(provide make-rkttls-http-listener)

;; After close_notify, read and drop what the peer still sends until it ends, for up to
;; linger-seconds or linger-bytes (as the tcp transport does, RFC 9112 §9.6)
(define linger-seconds 1)
(define linger-bytes 262144)

(define (linger in)
  (define scratch (make-bytes 4096))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 linger-seconds)))
  (let loop ([total 0])
    (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
    (when (and (> left 0) (< total linger-bytes) (sync/timeout left in))
      (define n (with-handlers ([exn:fail? (lambda (e) eof)]) (read-bytes-avail!* scratch in)))
      (when (exact-integer? n) (loop (+ total n))))))

;; context: from rkttls-server-context (give it #:alpn '("http/1.1") to answer ALPN);
;; handshake-timeout: seconds for the TLS handshake
(define (make-rkttls-http-listener context #:host [host #f] #:port [port 0] #:backlog [backlog 511]
                                   #:reuse? [reuse? #t] #:handshake-timeout [handshake-timeout 10])
  (unless (rkttls-context? context) (raise-argument-error 'make-rkttls-http-listener "rkttls-context?" context))
  (define l (tcp-listen port backlog reuse? host))
  (define-values (local-host local-port remote-host remote-port) (tcp-addresses l #t))
  (http-listener
   (wrap-evt (tcp-accept-evt l)
             (lambda (ports)
               (define in (car ports))
               (define out (cadr ports))
               (define-values (peer-host peer-port)
                 (with-handlers ([exn:fail:network? (lambda (e) (values #f #f))])
                   (define-values (lh lp ph pp) (tcp-addresses in #t))
                   (values ph pp)))
               (define (drop)
                 (close-input-port in)
                 (with-handlers ([exn:fail:network? void]) (close-output-port out)))
               (http-pending-connection
                peer-host peer-port
                (lambda () (start context in out peer-host peer-port handshake-timeout))
                drop)))
   (lambda () (tcp-close l))
   local-port))

(define (start context tcp-in tcp-out peer-host peer-port handshake-timeout)
  (define-values (in out) (rkttls-wrap-server tcp-in tcp-out #:context context #:timeout handshake-timeout))
  (define info (rkttls-port-info in))
  (http-transport
   in out
   (lambda ()
     ;; close_notify, then the TCP write side. Closing the output hands the last records to the
     ;; rkttls sender thread, which the connection's custodian ends right after this returns; so
     ;; wait for the peer's close_notify or FIN, which comes after it got them (see `linger`)
     (with-handlers ([exn:fail? void]) (close-output-port out))
     (linger in)
     (close-input-port in))
   (lambda ()
     (with-handlers ([exn:fail? void]) (rkttls-abandon-port out))
     (close-input-port in))
   peer-host peer-port
   (for/hasheq ([k (in-list '(alpn cipher group resumed?))]) (values k (hash-ref info k #f)))))
