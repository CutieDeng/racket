#lang racket/base
;; TLS listener: TCP accept, then the rkttls server handshake (openssl/rkttls) in the connection's own
;; thread, so a slow or silent client does not hold up accepting.

(require racket/tcp
         openssl/rkttls
         "../util/interface.rkt")

(provide make-rkttls-http-listener)

;; After close_notify, read and drop what the peer still sends until it ends, for up to
;; linger-seconds or linger-bytes (as the tcp transport does, RFC 9112 §9.6)
(define (linger in linger-seconds linger-bytes)
  (define scratch (make-bytes 4096))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 linger-seconds)))
  (let loop ([total 0])
    (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
    (when (and (> left 0) (< total linger-bytes) (sync/timeout left in))
      (define n (with-handlers ([exn:fail? (lambda (e) eof)]) (read-bytes-avail!* scratch in)))
      (when (exact-integer? n) (loop (+ total n))))))

;; Wait until the rkttls sender thread has written everything to TCP and closed tcp-out (or failed,
;; which closes it too): #t. #f when TCP takes nothing for write-timeout seconds, or gave-up is ready.
(define (wait-sent tcp-out gave-up write-timeout)
  (define closed (wrap-evt (port-closed-evt tcp-out) (lambda (_) 'closed)))
  (define stop (wrap-evt gave-up (lambda (_) 'gave-up)))
  (define (sent) (with-handlers ([exn:fail? (lambda (e) #f)]) (file-position tcp-out)))
  (let loop ([before (sent)])
    (case (sync/timeout write-timeout closed stop)
      [(closed) #t]
      [(gave-up) #f]
      [else
       (define after (sent))
       (and before after (> after before) (loop after))])))

;; context: from rkttls-server-context (give it #:alpn '("http/1.1") to answer ALPN);
;; handshake-timeout: seconds for the TLS handshake; write-timeout: seconds an orderly close waits
;; for TCP to take some of what is still to be sent (the server's own write timeout is in its config
;; and is not known here: whoever makes both passes the same value); linger, linger-bytes: see `linger`;
;; 0 for either closes at once
(define (make-rkttls-http-listener context #:host [host #f] #:port [port 0] #:backlog [backlog 511]
                                   #:reuse? [reuse? #t] #:handshake-timeout [handshake-timeout 10]
                                   #:write-timeout [write-timeout 30]
                                   #:linger [linger-seconds 1] #:linger-bytes [linger-bytes 262144]
                                   #:skip-waiting-read? [skip-waiting-read? #t])
  (unless (rkttls-context? context) (raise-argument-error 'make-rkttls-http-listener "rkttls-context?" context))
  (define l (tcp-listen port backlog reuse? host))
  (define-values (local-host local-port remote-host remote-port) (tcp-addresses l #t))
  (http-listener
   ;; the ports of tcp-accept-evt belong to the custodian current when the evt is made: make it at
   ;; each sync, so that they belong to the connection's custodian (see http-listener)
   (guard-evt
    (lambda ()
      (wrap-evt (tcp-accept-evt l)
                (lambda (ports)
                  (define in (car ports))
                  (define out (cadr ports))
                  ;; the blocking read between two requests of a kept-alive connection reads the
                  ;; socket, not the TLS port, so the setting belongs on the socket (README, "H15")
                  (when skip-waiting-read? (tcp-port-skip-waiting-read! in #t))
                  (define-values (peer-host peer-port)
                    (with-handlers ([exn:fail:network? (lambda (e) (values #f #f))])
                      (define-values (lh lp ph pp) (tcp-addresses in #t))
                      (values ph pp)))
                  (define (drop)
                    (close-input-port in)
                    (with-handlers ([exn:fail:network? void]) (close-output-port out)))
                  (http-pending-connection
                   peer-host peer-port
                   (lambda () (start context in out peer-host peer-port handshake-timeout write-timeout
                                     linger-seconds linger-bytes))
                   drop)))))
   (lambda () (tcp-close l))
   local-port))

(define (start context tcp-in tcp-out peer-host peer-port handshake-timeout write-timeout linger-seconds linger-bytes)
  ;; tcp-out keeps its buffer mode, for TCP_NODELAY; rkttls leaves nothing in its buffer, so closing
  ;; it never waits
  ;; owns the rkttls threads and engine: shutting it down ends them wherever they are blocked
  (define tls-cust (make-custodian))
  (define-values (in out)
    (parameterize ([current-custodian tls-cust])
      (rkttls-wrap-server tcp-in tcp-out #:context context #:timeout handshake-timeout)))
  (define info (rkttls-port-info in))
  (define gave-up (make-semaphore 0))
  (define (abandon)
    (semaphore-post gave-up)
    (custodian-shutdown-all tls-cust)
    (close-input-port tcp-in)
    (with-handlers ([exn:fail:network? void]) (close-output-port tcp-out))
    (close-input-port in)
    (with-handlers ([exn:fail? void]) (close-output-port out)))
  (define (close)
    ;; close_notify, then the TCP write side. Closing the output hands the last records to the
    ;; rkttls threads, which end with the connection; so wait until they have sent them, then for
    ;; the peer's close_notify or FIN (see `linger`)
    (with-handlers ([exn:fail? void]) (close-output-port out))
    (when (wait-sent tcp-out (semaphore-peek-evt gave-up) write-timeout)
      (linger in linger-seconds linger-bytes))
    (abandon))
  (http-transport
   in out close abandon peer-host peer-port
   (for/hasheq ([k (in-list '(alpn cipher group resumed?))]) (values k (hash-ref info k #f)))
   #f))
