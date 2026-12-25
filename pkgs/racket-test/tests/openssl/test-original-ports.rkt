#lang racket/base

;; The TCP (or other original) ports under SSL ports are closed when they are
;; the library's to close, however the connection ends, and not before both
;; SSL ports are closed.
;;
;; 1. Closing the output port fails, because the transport is gone: the error
;;    is raised, and the original ports are closed once both SSL ports have
;;    been closed.
;; 2. Two threads close the output port at the same time: that is one closed
;;    side, and the input port still works.
;; 3. A break during a handshake whose TCP connection the caller has not
;;    seen: rkttls-connect, ssl-connect/enable-break, ssl-connect/staged,
;;    ssl-accept/enable-break.
;; 4. A break in ssl-staged-continue!, after which the handshake can be
;;    neither continued nor aborted.

(module+ test
  (require rackunit
           racket/runtime-path
           racket/tcp
           racket/port
           openssl
           openssl/rkttls)

  (define-runtime-path here ".")
  (define (fx n) (path->string (build-path here n)))

  (define (server-context [protocol 'auto])
    (define c (ssl-make-server-context protocol))
    (ssl-load-certificate-chain! c (fx "server_crt.pem"))
    (ssl-load-private-key! c (fx "server_key.pem"))
    c)

  ;; -> the client's SSL ports, and the server's, over original ports
  (define (tls-pair c-in c-out s-in s-out)
    (define accepted (make-channel))
    (thread (lambda ()
              (channel-put accepted
                           (call-with-values (lambda () (ports->ssl-ports s-in s-out #:mode 'accept #:context (server-context)))
                                             list))))
    (define-values (i o) (ports->ssl-ports c-in c-out #:mode 'connect #:close-original? #t #:shutdown-on-close? #t))
    (define s (sync/timeout 20 accepted))
    (values i o (car s) (cadr s)))

  ;; 1.
  (let ()
    (define-values (s-in c-out*) (make-pipe))
    (define-values (c-in s-out) (make-pipe))
    (define broken? #f)
    (define c-out
      (make-output-port 'transport c-out*
                        (lambda (bs start end non-block? breakable?)
                          (when broken? (raise (exn:fail:network "transport gone" (current-continuation-marks))))
                          (write-bytes bs c-out* start end))
                        (lambda () (close-output-port c-out*))))
    (define-values (i o si so) (tls-pair c-in c-out s-in s-out))
    (set! broken? #t)
    (check-exn exn:fail? (lambda () (close-output-port o)) "1: the failure is reported")
    (check-false (port-closed? c-in) "1: the input side is still open")
    (close-input-port i)
    (check-true (port-closed? c-in) "1: original input port")
    (check-true (port-closed? c-out) "1: original output port")
    (check-not-exn (lambda () (close-output-port o)) "1: closing again"))

  ;; 2.
  (let ()
    (define-values (s-in c-out) (make-pipe 20000))
    (define-values (c-in s-out) (make-pipe))
    (define-values (i o si so) (tls-pair c-in c-out s-in s-out))
    ;; the transport takes nothing more, so both threads wait in the close
    (let loop () (unless (eqv? 0 (write-bytes-avail* (make-bytes 60000 1) o)) (loop)))
    (define closers (for/list ([k 2]) (thread (lambda () (close-output-port o)))))
    (sleep 0.2)
    (thread (lambda () (let loop () (unless (eof-object? (read-bytes 65536 si)) (loop)))
                    (write-bytes #"reply" so)
                    (flush-output so)))
    (for ([t closers]) (check-not-false (sync/timeout 20 t)))
    (check-false (port-closed? c-in) "2: the input side is still open")
    (check-equal? (sync/timeout 20 (read-bytes-evt 5 i)) #"reply")
    (close-input-port i)
    (check-true (port-closed? c-in))
    (check-true (port-closed? c-out)))

  ;; reads and drops what comes: #t when it ends
  (define (ends? in)
    (let loop ()
      (define r (sync/timeout 5 (read-bytes-evt 1 in)))
      (cond [(eof-object? r) #t] [r (loop)] [else #f])))

  ;; 3. the peer takes the TCP connection and says nothing
  (define listener (tcp-listen 0 5 #t "127.0.0.1"))
  (define port (let-values ([(h p rh rp) (tcp-addresses listener #t)]) p))
  (define (check-break what connect)
    (define result #f)
    (define t (thread (lambda ()
                        (set! result (with-handlers ([exn:break? (lambda (e) 'break)] [exn:fail? exn-message])
                                       (connect)
                                       'connected)))))
    (define-values (in out) (tcp-accept/enable-break listener))
    (sleep 0.2)
    (break-thread t)
    (check-not-false (sync/timeout 10 t) what)
    (check-equal? result 'break what)
    (check-true (ends? in) (format "3: ~a: the TCP connection is closed" what))
    (close-input-port in)
    (close-output-port out))
  (when rkttls-available?
    (define ctx (rkttls-client-context #:trust (list (fx "cacert.pem"))))
    (define live (rkttls-live-connection-count))
    (check-break "rkttls-connect"
                 (lambda () (rkttls-connect "127.0.0.1" port #:context ctx #:server-name "localhost")))
    (check-equal? (rkttls-live-connection-count) live "3: the connection's memory is freed"))
  (check-break "ssl-connect/enable-break" (lambda () (ssl-connect/enable-break "127.0.0.1" port)))
  (check-break "ssl-connect" (lambda () (ssl-connect "127.0.0.1" port)))
  (check-break "ssl-connect/staged" (lambda () (ssl-connect/staged "127.0.0.1" port (ssl-make-client-context 'auto))))
  (let ()
    (define l (ssl-listen 0 5 #t "127.0.0.1" (server-context)))
    (define-values (h p rh rp) (ssl-addresses l #t))
    (for ([accept (list ssl-accept ssl-accept/enable-break ssl-accept/staged)])
      (define t (thread (lambda () (with-handlers ([exn:break? void]) (accept l)))))
      (define-values (in out) (tcp-connect "127.0.0.1" p))
      (sleep 0.2)
      (break-thread t)
      (check-not-false (sync/timeout 10 t))
      (check-true (ends? in) (format "3: ~a" (object-name accept)))
      (close-input-port in)
      (close-output-port out))
    (ssl-close l))

  ;; 4. the server gets the client's first flight and nothing after it
  (let ()
    (define staged #f)
    (define result #f)
    (define continuing (make-semaphore 0))
    (define t (thread (lambda ()
                        (set! staged (ssl-connect/staged "127.0.0.1" port (ssl-make-client-context 'tls12)))
                        (semaphore-post continuing)
                        (set! result (with-handlers ([exn:break? (lambda (e) 'break)] [exn:fail? exn-message])
                                       (ssl-staged-continue! staged)
                                       'connected)))))
    (define-values (in out) (tcp-accept/enable-break listener))
    (define-values (p-in p-out) (make-pipe))
    (define hello (make-bytes 65536))
    (write-bytes hello p-out 0 (read-bytes-avail! hello in))
    (define server (thread (lambda ()
                             (with-handlers ([exn:fail? void])
                               (ports->ssl-ports p-in out #:mode 'accept #:context (server-context 'tls12))))))
    (check-not-false (sync/timeout 20 continuing))
    (sleep 0.2)
    (break-thread t)
    (check-not-false (sync/timeout 10 t))
    (check-equal? result 'break)
    (check-true (ends? in) "4: the TCP connection is closed")
    (check-exn #rx"already continued" (lambda () (ssl-staged-abort! staged)))
    (kill-thread server))
  (tcp-close listener))
