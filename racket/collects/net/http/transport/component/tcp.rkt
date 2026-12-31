#lang racket/base
;; Plaintext TCP listener (racket/tcp). Accepted output ports are unbuffered: every write goes to the
;; socket, so a write deadline covers it and closing never waits on buffered data. An orderly close
;; shuts the write side first and lingers on the input (see `linger`).

(require racket/tcp
         "../util/interface.rkt")

(provide make-tcp-http-listener)

;; After the write side is closed, read and drop what the peer still sends, for up to linger-seconds
;; or linger-bytes (the listener's arguments, 1 and 262144), so that closing the socket with unread input (which makes the kernel send RST)
;; does not destroy a response the peer has not read yet (RFC 9112 §9.6).
(define (linger in linger-seconds linger-bytes)
  (define scratch (make-bytes 4096))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 linger-seconds)))
  (let loop ([total 0])
    (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
    (when (and (> left 0) (< total linger-bytes) (sync/timeout left in))
      (define n (with-handlers ([exn:fail? (lambda (e) eof)]) (read-bytes-avail!* scratch in)))
      (when (exact-integer? n) (loop (+ total n))))))

;; host: address to bind, #f for all; port: 0 picks a free port; linger, linger-bytes: see `linger`; 0
;; for either closes at once; skip-waiting-read?: whether the blocking read between two requests of a
;; kept-alive connection may report no input without a system call (README, "H15"), which saves that
;; call per wait and costs a scheduler round where the next request had already arrived. On by
;; default: the reads of a server connection mostly do wait. #f gives the accepted ports what every
;; other TCP port of the process has.
(define (make-tcp-http-listener #:host [host #f] #:port [port 0] #:backlog [backlog 511] #:reuse? [reuse? #t]
                                #:linger [linger-seconds 1] #:linger-bytes [linger-bytes 262144]
                                #:skip-waiting-read? [skip-waiting-read? #t])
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
                  (file-stream-buffer-mode out 'none)
                  (when skip-waiting-read? (tcp-port-skip-waiting-read! in #t))
                  (define-values (peer-host peer-port)
                    (with-handlers ([exn:fail:network? (lambda (e) (values #f #f))])
                      (define-values (lh lp ph pp) (tcp-addresses in #t))
                      (values ph pp)))
                  (define (abandon)
                    (close-input-port in)
                    (with-handlers ([exn:fail:network? void]) (close-output-port out)))
                  (define (close)
                    (with-handlers ([exn:fail:network? void]) (close-output-port out))
                    (linger in linger-seconds linger-bytes)
                    (close-input-port in))
                  (http-pending-connection
                   peer-host peer-port
                   (lambda () (http-transport in out close abandon peer-host peer-port #f #f))
                   abandon)))))
   (lambda () (tcp-close l))
   local-port))
