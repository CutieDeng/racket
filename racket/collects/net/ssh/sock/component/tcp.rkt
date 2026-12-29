#lang racket/base
;; Streams over TCP.

(require ffi/unsafe/custodian
         racket/tcp
         "../util/interface.rkt")

(provide make-tcp-dialer
         make-tcp-listener)

;; peer: (cons host port), or #f to ask the system. A connection that is reset already has no address any more; it
;; still is a stream, so that somebody closes it
(define (make-stream in out [peer #f])
  (define address
    (or peer (with-handlers ([exn:fail:network? (lambda (e) #f)])
               (define-values (local-host local-port peer-host peer-port) (tcp-addresses in #t))
               (cons peer-host peer-port))))
  ;; the output stays buffered, so writers must flush: without a buffer, Racket turns TCP_NODELAY off
  (ssh-stream in out
              (lambda () (close-output-port out) (close-input-port in))
              (lambda () (tcp-abandon-port out) (tcp-abandon-port in))
              address))

;; timeout: seconds, or #f for the system's own limit
(define (make-tcp-dialer #:timeout [timeout #f])
  (ssh-dialer
   (lambda (address)
     (unless (pair? address) (raise-argument-error 'tcp-dialer "(cons host port)" address))
     (cond
       [timeout
        ;; the ports must belong to the caller's custodian, and none may leak at the timeout or a break
        (define cust (make-custodian))
        (define result (box #f))
        (define stream #f)
        (dynamic-wind
         void
         (lambda ()
           (define t (parameterize ([current-custodian cust])
                       (thread (lambda ()
                                 (set-box! result (with-handlers ([exn:fail? values])
                                                    (define-values (i o) (tcp-connect (car address) (cdr address)))
                                                    (cons i o)))))))
           (sync/timeout/enable-break timeout t)
           (define r (unbox result))
           (cond [(pair? r) (set! stream (make-stream (car r) (cdr r)))]
                 [r (raise r)]
                 [else (raise (exn:fail:network (format "tcp-dialer: no connection to ~a port ~a within ~a s" (car address) (cdr address) timeout) (current-continuation-marks)))]))
         (lambda () (unless stream (custodian-shutdown-all cust))))
        stream]
       [else
        (define-values (in out) (tcp-connect (car address) (cdr address)))
        (make-stream in out)]))))

(define (make-tcp-listener port #:host [host #f] #:backlog [backlog 128] #:reuse? [reuse? #t])
  (define l (tcp-listen port backlog reuse? host))
  (define-values (local-host local-port peer-host peer-port) (tcp-addresses l #t))
  (define closed (make-semaphore 0))
  ;; the custodian closes the socket itself
  (define registration (register-custodian-shutdown closed semaphore-post))
  (ssh-listener (handle-evt (tcp-accept-evt l) (lambda (ports) (apply make-stream ports)))
                (lambda ()
                  (unless (sync/timeout 0 (semaphore-peek-evt closed))
                    (semaphore-post closed)
                    (unregister-custodian-shutdown closed registration)
                    (tcp-close l)))
                (cons (or host local-host) local-port)
                (semaphore-peek-evt closed)))
