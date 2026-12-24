#lang racket/base

;; How a connection ends, as the ports show it.
;;
;; - After a fatal alert, received or sent, writing to the output port raises
;;   the alert's exception; flushing and closing the port do not.
;; - `ssl-port-status` tells an end by close_notify from an end of the
;;   transport alone (possibly truncated data) and from an error.
;; - The side that closes second also sends close_notify when the transport
;;   takes it at once; it does not wait for the transport, nor fail when the
;;   transport is gone.
;; - A client does not sign for more post-handshake CertificateRequests than
;;   its context allows.

(require rackunit
         racket/port
         openssl
         "local-server.rkt")

(define (server-ctx protocol)
  (define ctx (ssl-make-server-context protocol))
  (ssl-load-private-key! ctx server-key)
  (ssl-load-certificate-chain! ctx server-crt)
  (ssl-load-verify-root-certificates! ctx cacert)
  ctx)

;; a connection over pipes -> client input and output, server input and
;; output, and the pipes' write ends (client to server, server to client);
;; `server-transport` wraps the port the server writes its records to
(define (connect protocol #:client [cctx (ssl-make-client-context protocol)] #:shutdown? [shutdown? #f]
                 #:server-transport [server-transport values] #:pipe-limit [limit #f])
  (define-values (c->s-in c->s-out) (make-pipe limit))
  (define-values (s->c-in s->c-out) (make-pipe limit))
  (define server (make-channel))
  (thread
   (lambda ()
     (channel-put server
                  (with-handlers ([exn:fail? values])
                    (define-values (i o)
                      (ports->ssl-ports c->s-in (server-transport s->c-out) #:mode 'accept #:context (server-ctx protocol)
                                        #:shutdown-on-close? shutdown? #:close-original? #t))
                    (cons i o)))))
  (define-values (ci co)
    (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context cctx #:hostname "server.example.com"
                      #:shutdown-on-close? shutdown? #:close-original? #t))
  (define s (sync/timeout 20 server))
  (when (exn? s) (raise s))
  (values ci co (car s) (cdr s) c->s-out s->c-out))

;; the value, or (list 'raised message) for a network error, within 10 s
(define (outcome thunk)
  (define result (make-channel))
  (define t (thread (lambda ()
                      (channel-put result
                                   (with-handlers ([exn:fail:network? (lambda (e) (list 'raised (exn-message e)))]
                                                   [exn:fail? (lambda (e) (list 'other (exn-message e)))])
                                     (thunk))))))
  (begin0 (or (sync/timeout 10 result) 'timeout) (kill-thread t)))
(define (check-raises rx thunk name)
  (define r (outcome thunk))
  (check-equal? (and (pair? r) (car r)) 'raised (format "~a: ~s" name r))
  (when (pair? r) (check-regexp-match rx (cadr r) name)))

(module+ test
  (for ([protocol (in-list '(tls13 tls12))])
    (define (label s) (format "~a: ~a" protocol s))
    ;; =====================================================================
    ;; the server rejects the client's certificate on the open connection
    ;; =====================================================================
    (let ()
      (define cctx (ssl-make-client-context protocol))
      (ssl-load-private-key! cctx self-signed-pem)
      (ssl-load-certificate-chain! cctx self-signed-pem)
      (define-values (ci co si so c->s s->c) (connect protocol #:client cctx))
      (check-equal? (list (ssl-port-status ci) (ssl-port-status co) (ssl-port-status si)) '(open open open))
      (write-bytes #"before" co)
      (check-equal? (read-bytes 6 si) #"before")
      ;; the client answers the request from its read
      (define reader (thread (lambda () (with-handlers ([exn:fail? void]) (read-bytes 1 ci)))))
      (check-equal? (car (let ([r (outcome (lambda () (ssl-set-verify! si #t)))]) (if (pair? r) r (list r)))) 'other)
      (check-not-false (sync/timeout 10 reader))
      ;; the server sent the alert
      (check-raises #rx"anchor" (lambda () (write-bytes #"data" so)) (label "write, alert sent"))
      (check-raises #rx"anchor" (lambda () (write-bytes-avail* #"data" so)) (label "non-blocking write, alert sent"))
      (check-raises #rx"anchor" (lambda () (write-bytes (make-bytes 200000 1) so)) (label "large write, alert sent"))
      ;; the client received it
      (check-raises #rx"unknown_ca" (lambda () (write-bytes #"data" co)) (label "write, alert received"))
      (check-raises #rx"unknown_ca" (lambda () (write-bytes-avail* #"data" co)) (label "non-blocking write, alert received"))
      (check-raises #rx"unknown_ca" (lambda () (read-bytes 1 ci)) (label "read, alert received"))
      (check-equal? (list (ssl-port-status ci) (ssl-port-status si)) '(error error) (label "status"))
      ;; flush and close stay silent
      (for ([o (in-list (list co so))])
        (check-equal? (outcome (lambda () (flush-output o))) (void) (label "flush"))
        (check-equal? (outcome (lambda () (close-output-port o))) (void) (label "close")))
      (close-input-port ci) (close-input-port si)
      (check-equal? (ssl-port-status ci) 'error (label "status after the close")))

    ;; =====================================================================
    ;; the end of the input
    ;; =====================================================================
    ;; close_notify, then the end of the transport
    (let-values ([(ci co si so c->s s->c) (connect protocol #:shutdown? #t)])
      (write-bytes #"all" so)
      (close-output-port so)
      (check-equal? (port->bytes ci #:close? #f) #"all")
      (check-equal? (ssl-port-status ci) 'close-notify (label "close_notify"))
      (check-equal? (ssl-port-status co) 'close-notify (label "close_notify, seen at the output port"))
      (close-output-port s->c)
      (check-equal? (read-byte ci) eof)
      (check-equal? (ssl-port-status ci) 'close-notify (label "close_notify, then the end of the transport"))
      ;; the other direction is still open
      (write-bytes #"reply" co)
      (check-equal? (read-bytes 5 si) #"reply")
      (check-equal? (ssl-port-status si) 'open (label "the side that closed first"))
      (close-output-port co) (close-input-port ci) (close-input-port si))
    ;; a request that ends with the client's close_notify, then the response:
    ;; the server's close sends its own close_notify
    (let-values ([(ci co si so c->s s->c) (connect protocol #:shutdown? #t)])
      (write-bytes #"request" co)
      (close-output-port co)
      (check-equal? (port->bytes si #:close? #f) #"request")
      (check-equal? (ssl-port-status si) 'close-notify (label "the server, after the request"))
      (write-bytes #"response" so)
      (close-output-port so)
      (check-equal? (outcome (lambda () (port->bytes ci #:close? #f))) #"response")
      (check-equal? (ssl-port-status ci) 'close-notify (label "the client, after the response"))
      (close-input-port ci) (close-input-port si))
    ;; the same when the transport is full of the response, which the client
    ;; reads late: the write waits for the client, after which the transport
    ;; has room for the alert
    (let-values ([(ci co si so c->s s->c) (connect protocol #:shutdown? #t #:pipe-limit 4096)])
      (close-output-port co)
      (check-equal? (outcome (lambda () (read-byte si))) eof)
      (define response (make-bytes 100000 7))
      (define server (thread (lambda () (write-bytes response so) (close-output-port so) (close-input-port si))))
      (check-false (sync/timeout 0.2 server))
      (check-equal? (outcome (lambda () (port->bytes ci #:close? #f))) response)
      (check-not-false (sync/timeout 10 server))
      (check-equal? (ssl-port-status ci) 'close-notify (label "a response read late"))
      (close-input-port ci))
    ;; the server's transport calls `(on-write n)` for each write of n bytes:
    ;; it takes the number of bytes returned; `ready` is its event
    (define ((transport on-write [ready always-evt]) o)
      (make-output-port 'transport ready
                        (lambda (bs start end non-block? enable-break?)
                          (define n (on-write (- end start)))
                          (write-bytes bs o start (+ start n))
                          n)
                        (lambda () (close-output-port o))))
    ;; a client that has ended its side and reads no more does not keep the
    ;; server's close waiting when the transport takes only a part of the alert
    (let ()
      (define room +inf.0)
      (define (on-write n)
        (define k (if (< n room) n room))
        (set! room (- room k))
        k)
      (define-values (ci co si so c->s s->c) (connect protocol #:shutdown? #t #:server-transport (transport on-write)))
      (close-output-port co)
      (check-equal? (outcome (lambda () (read-byte si))) eof)
      (set! room 5)
      (check-equal? (outcome (lambda () (close-output-port so))) (void) (label "close, nobody reads"))
      (check-equal? room 0 (label "a part of the alert was written"))
      (close-input-port ci) (close-input-port si))
    ;; the same when the transport takes nothing: all data arrives, the alert does not
    (let ()
      (define full? #f)
      (define ready (make-semaphore 1))   ; not posted while the transport is full
      (define (on-write n) (if full? 0 n))
      (define-values (ci co si so c->s s->c)
        (connect protocol #:shutdown? #t #:server-transport (transport on-write (semaphore-peek-evt ready))))
      (close-output-port co)
      (check-equal? (outcome (lambda () (read-byte si))) eof)
      (write-bytes #"response" so)
      (set! full? #t)
      (semaphore-wait ready)
      (check-equal? (outcome (lambda () (close-output-port so))) (void) (label "close, transport full"))
      (check-true (port-closed? so) (label "closed, transport full"))
      (close-input-port si)   ; with both ports closed, the transport ends
      (check-equal? (outcome (lambda () (port->bytes ci #:close? #f))) #"response")
      (check-equal? (ssl-port-status ci) 'eof (label "the alert did not fit"))
      (close-input-port ci))
    ;; a transport can take a few bytes more although its event is not ready,
    ;; as a TCP port whose peer does not read: the alert is sent
    (let ()
      (define ready (make-semaphore 1))
      (define-values (ci co si so c->s s->c)
        (connect protocol #:shutdown? #t #:server-transport (transport values (semaphore-peek-evt ready))))
      (close-output-port co)
      (check-equal? (outcome (lambda () (read-byte si))) eof)
      (write-bytes #"response" so)
      (semaphore-wait ready)
      (check-equal? (outcome (lambda () (close-output-port so))) (void) (label "close, transport not ready"))
      (check-equal? (outcome (lambda () (port->bytes ci #:close? #f))) #"response")
      (check-equal? (ssl-port-status ci) 'close-notify (label "the alert was sent"))
      (close-input-port ci) (close-input-port si))
    ;; a client whose request fills the transport, which the server does not
    ;; read after its answer and close_notify
    (let-values ([(ci co si so c->s s->c) (connect protocol #:shutdown? #t #:pipe-limit 4096)])
      (write-bytes #"rejected" so)
      (close-output-port so)
      ;; one record that fills the pipe exactly, so that the write returns
      (define start (file-position c->s))
      (write-bytes #"x" co)
      (define overhead (- (file-position c->s) start 1))
      (check-equal? (outcome (lambda () (read-byte si))) (char->integer #\x))
      (write-bytes (make-bytes (- 4096 overhead) 65) co)
      (check-false (sync/timeout 0 c->s) (label "the pipe is full"))
      (check-equal? (outcome (lambda () (port->bytes ci #:close? #f))) #"rejected")
      (check-equal? (outcome (lambda () (close-output-port co))) (void) (label "close, request not read"))
      (check-true (port-closed? co))
      (close-input-port ci) (close-input-port si))
    ;; a transport that takes nothing any more fails the close, unless the
    ;; peer has ended its side before
    (for ([client-first? '(#t #f)])
      (define gone? #f)
      (define (on-write n)
        (when gone? (raise (exn:fail:network "error writing" (current-continuation-marks))))
        n)
      (define-values (ci co si so c->s s->c) (connect protocol #:shutdown? #t #:server-transport (transport on-write)))
      (when client-first?
        (close-output-port co)
        (check-equal? (outcome (lambda () (read-byte si))) eof))
      (set! gone? #t)
      (define r (outcome (lambda () (close-output-port so))))
      (if client-first?
          (check-equal? r (void) (label "close after the peer's, transport gone"))
          (check-equal? (and (pair? r) (car r)) 'raised (label "close first, transport gone")))
      (close-input-port ci) (close-input-port si))
    ;; the transport ends without close_notify
    (let-values ([(ci co si so c->s s->c) (connect protocol)])
      (write-bytes #"part" so)
      (close-output-port s->c)
      (check-equal? (port->bytes ci #:close? #f) #"part")
      (check-equal? (ssl-port-status ci) 'eof (label "no close_notify"))
      (close-output-port co) (close-input-port ci) (close-output-port so) (close-input-port si)))

  ;; =====================================================================
  ;; requests for the client's certificate on the open connection
  ;; =====================================================================
  (for ([protocol '(tls13 tls12)])
    (define cctx (ssl-make-client-context protocol))
    (ssl-load-private-key! cctx client-key)
    (ssl-load-certificate-chain! cctx client-crt)
    (ssl-set-peer-limits! cctx #:client-auth-requests 2)
    (define-values (ci co si so c->s s->c) (connect protocol #:client cctx))
    (define reader (thread (lambda () (with-handlers ([exn:fail? void]) (read-bytes 1 ci)))))
    (for ([i (in-range 2)])
      (check-equal? (outcome (lambda () (ssl-set-verify! si #t) (ssl-peer-verified? si))) #t))
    (check-regexp-match #rx"unexpected_message" (format "~a" (outcome (lambda () (ssl-set-verify! si #t)))))
    (check-not-false (sync/timeout 10 reader))
    (check-raises #rx"too many requests for the client's certificate" (lambda () (read-bytes 1 ci)) "the client's error")
    (check-equal? (ssl-port-status ci) 'error)))
