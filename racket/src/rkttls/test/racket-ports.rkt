#lang racket/base
;; openssl/rkttls (collects/openssl/rkttls.rkt): Racket ports over rkttls, run by the racket built
;; from this tree, where librkttls is linked in (INTERFACE-REQUIREMENTS R2).
;; Local cases use loopback TCP with test/certs; the server side is either rkttls (rkttls-wrap-server)
;; or the `openssl` collection (ssl-listen). With --network, also an HTTP GET through net/http-client
;; to a public server (SMOKEHOST, SMOKEPATH).
;; usage: racket racket-ports.rkt CERTS-DIR [--network HOST PATH]
(require openssl/rkttls
         openssl
         net/http-client
         racket/port
         racket/tcp)

(define-values (certs network)
  (let ([v (current-command-line-arguments)])
    (unless (>= (vector-length v) 1)
      (raise-user-error 'racket-ports "usage: racket racket-ports.rkt CERTS-DIR [--network HOST PATH]"))
    (values (vector-ref v 0)
            (and (>= (vector-length v) 4) (equal? (vector-ref v 1) "--network")
                 (cons (vector-ref v 2) (vector-ref v 3))))))
(define (cert f) (build-path certs f))

(define passed 0)
(define failed 0)
(define (check what ok? [detail ""])
  (cond [ok? (set! passed (add1 passed)) (printf "  ok   ~a\n" what)]
        [else (set! failed (add1 failed)) (printf "  FAIL ~a ~a\n" what detail)]))

;; each case runs under its own custodian with a time limit
(define (run-case name proc #:limit [limit 30])
  (printf "~a\n" name)
  (define cust (make-custodian))
  (define result
    (parameterize ([current-custodian cust])
      (define ch (make-channel))
      (define th (thread (lambda ()
                           (channel-put ch (with-handlers ([(lambda (e) #t) (lambda (e) e)])
                                             (proc) 'done)))))
      (sync/timeout limit ch)))
  (custodian-shutdown-all cust)
  (cond [(not result) (check (format "~a finished within ~a s" name limit) #f)]
        [(exn? result) (check (format "~a raised no exception" name) #f (exn-message result))]
        [else (void)])
  ;; the case's custodian is gone: every rkttls connection made in it has been freed
  (check "no rkttls connection left after the custodian shut down" (zero? (rkttls-live-connection-count))
         (rkttls-live-connection-count)))

(define sctx (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
(define cctx (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("http/1.1")))

;; a loopback listener whose first connection goes to `handler` (tcp-in tcp-out) in a thread;
;; proc gets the port number; returns proc's value
(define (with-listener handler proc)
  (define l (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_a port _b _c) (tcp-addresses l #t))
  (thread (lambda () (define-values (i o) (tcp-accept l)) (handler i o)))
  (begin0 (proc port) (tcp-close l)))

(define (client port #:server-name [sni "localhost"] #:context [ctx cctx] #:timeout [timeout 10])
  (define-values (i o) (tcp-connect "127.0.0.1" port))
  (rkttls-wrap-client i o #:context ctx #:server-name sni #:timeout timeout))

(define (payload n) (let ([b (make-bytes n)]) (for ([k (in-range n)]) (bytes-set! b k (bitwise-and (* k 131) 255))) b))

(printf "rkttls-available?: ~a; system trust: ~a anchors, ~a skipped\n" rkttls-available?
        (rkttls-context-trust-count (rkttls-default-client-context))
        (rkttls-context-trust-skipped (rkttls-default-client-context)))

(run-case "echo 4 MiB both ways at once, then close_notify in both directions"
  (lambda ()
    (define server-status (make-channel))
    (define data (payload (* 4 1024 1024)))
    (with-listener
     (lambda (i o)
       (define-values (si so) (rkttls-wrap-server i o #:context sctx))
       (copy-port si so)
       (close-output-port so)
       (channel-put server-status (rkttls-port-status si)))
     (lambda (port)
       (define-values (ci co) (client port))
       (define info (rkttls-port-info ci))
       (check "ALPN http/1.1 negotiated" (equal? (hash-ref info 'alpn) "http/1.1") (hash-ref info 'alpn))
       (check "cipher suite reported" (string? (hash-ref info 'cipher)) (hash-ref info 'cipher))
       (thread (lambda () (write-bytes data co) (close-output-port co)))
       (define back (port->bytes ci))
       (check "echoed bytes equal" (equal? back data) (format "~a of ~a bytes" (bytes-length back) (bytes-length data)))
       (check "server input ended by close_notify" (eq? 'close-notify (sync/timeout 10 server-status)))
       (check "client input ended by close_notify" (eq? 'close-notify (rkttls-port-status ci)) (rkttls-port-status ci))))))

(run-case "second connection with the same client context resumes with a ticket"
  (lambda ()
    (with-listener
     (lambda (i o)
       (define-values (si so) (rkttls-wrap-server i o #:context sctx))
       (copy-port si so) (close-output-port so))
     (lambda (port)
       (define-values (ci co) (client port))
       (write-bytes #"x" co) (close-output-port co) (port->bytes ci)
       (check "resumed" (hash-ref (rkttls-port-info ci) 'resumed?))))))

(run-case "transport ends without close_notify: EOF with status 'eof"
  (lambda ()
    (with-listener
     (lambda (i o)
       (define-values (si so) (rkttls-wrap-server i o #:context sctx))
       (read-line si)
       (write-bytes #"pong\n" so) (flush-output so)
       (rkttls-abandon-port so)
       (close-input-port si))
     (lambda (port)
       (define-values (ci co) (client port))
       (write-bytes #"ping\n" co) (flush-output co)
       (define got (port->bytes ci))
       (check "data before the end arrives" (equal? got #"pong\n") got)
       (check "status 'eof" (eq? 'eof (rkttls-port-status ci)) (rkttls-port-status ci))
       (close-output-port co)))))

(define (expect-handshake-failure what thunk code alert)
  (define e (with-handlers ([exn:fail:rkttls? values]) (thunk) #f))
  (check (format "~a raises exn:fail:rkttls" what) (exn:fail:rkttls? e))
  (when e
    (check (format "~a: code ~a" what code) (eq? code (exn:fail:rkttls-code e)) (exn:fail:rkttls-code e))
    (check (format "~a: alert sent ~a" what alert) (equal? alert (exn:fail:rkttls-alert-sent e)) (exn:fail:rkttls-alert-sent e))
    (check (format "~a: is exn:fail:network" what) (exn:fail:network? e))
    (printf "       message: ~a\n" (exn-message e))))

(run-case "server name does not match the certificate"
  (lambda ()
    (with-listener
     (lambda (i o) (with-handlers ([exn:fail? void]) (rkttls-wrap-server i o #:context sctx)))
     (lambda (port)
       (expect-handshake-failure "wrong.example" (lambda () (client port #:server-name "wrong.example")) 'cert-hostname 42)))))

(run-case "certificate from a CA outside the trust store"
  (lambda ()
    (with-listener
     (lambda (i o) (with-handlers ([exn:fail? void]) (rkttls-wrap-server i o #:context sctx)))
     (lambda (port)
       (expect-handshake-failure "system roots only" (lambda () (client port #:context (rkttls-client-context))) 'cert-untrusted 48)))))

(run-case "handshake timeout"
  (lambda ()
    (with-listener
     (lambda (i o) (sync never-evt))
     (lambda (port)
       (define t0 (current-inexact-milliseconds))
       (define e (with-handlers ([exn:fail:rkttls? values]) (client port #:timeout 0.3) #f))
       (define ms (- (current-inexact-milliseconds) t0))
       (check "raises with code 'timeout" (and e (eq? 'timeout (exn:fail:rkttls-code e))) e)
       (check "after about 0.3 s" (< 250 ms 2000) (format "~a ms" (round ms)))))))

;; wait (briefly polling) until `n` rkttls connections exist
(define (await-live n)
  (let loop ([k 0])
    (unless (or (= n (rkttls-live-connection-count)) (= k 500))
      (sleep 0.01) (loop (add1 k))))
  (= n (rkttls-live-connection-count)))

(run-case "custodian shutdown during the handshake frees the connection"
  (lambda ()
    (define inner (make-custodian))
    (parameterize ([current-custodian inner])
      (with-listener
       (lambda (i o) (sync never-evt))
       (lambda (port)
         (thread (lambda () (client port #:timeout #f)))
         (check "one connection in the handshake" (await-live 1) (rkttls-live-connection-count)))))
    (custodian-shutdown-all inner)
    (check "freed by the shutdown itself" (zero? (rkttls-live-connection-count)) (rkttls-live-connection-count))))

(run-case "custodian shutdown during a transfer frees both ends"
  (lambda ()
    (define inner (make-custodian))
    (define moving (make-semaphore 0))
    (parameterize ([current-custodian inner])
      (with-listener
       (lambda (i o)
         (define-values (si so) (rkttls-wrap-server i o #:context sctx))
         (copy-port si so))
       (lambda (port)
         (define-values (ci co) (client port))
         (thread (lambda () (let loop () (write-bytes (make-bytes 65536 7) co) (loop))))
         (thread (lambda () (read-bytes 100000 ci) (semaphore-post moving) (let loop () (read-bytes 65536 ci) (loop)))))))
    (check "data moving" (sync/timeout 10 moving))
    (check "two connections open" (= 2 (rkttls-live-connection-count)) (rkttls-live-connection-count))
    (custodian-shutdown-all inner)
    (check "freed by the shutdown itself" (zero? (rkttls-live-connection-count)) (rkttls-live-connection-count))))

(run-case "interop: the openssl collection as server"
  (lambda ()
    (define l (ssl-listen 0 4 #t "127.0.0.1" 'tls13))
    (ssl-load-certificate-chain! l (cert "server.crt"))
    (ssl-load-private-key! l (cert "server.key"))
    (define-values (_a port _b _c) (ssl-addresses l #t))
    (thread (lambda ()
              (define-values (si so) (ssl-accept l))
              (define line (read-line si))
              (write-string (string-append "echo:" line "\n") so)
              (close-output-port so)
              (close-input-port si)))
    (define-values (ci co) (client port))
    (write-bytes #"hello\n" co) (flush-output co)
    (define got (port->bytes ci))
    (check "reply" (equal? got #"echo:hello\n") got)
    (check "status after the openssl server closed" (memq (rkttls-port-status ci) '(close-notify eof)) (rkttls-port-status ci))
    (printf "       status ~a, ~a\n" (rkttls-port-status ci) (hash-ref (rkttls-port-info ci) 'cipher))
    (close-output-port co)
    (ssl-close l)))

(when network
  ;; badssl.com offers TLS 1.2 at most (2026-11-11: `openssl s_client -tls1_3` gets alert 40 from all
  ;; four hosts, -tls1_2 connects), so these refusals happen at version negotiation, before any
  ;; certificate check; the certificate checks are covered by the local cases and `make negtest`
  (for ([host (in-list '("expired.badssl.com" "wrong.host.badssl.com"
                         "self-signed.badssl.com" "untrusted-root.badssl.com"))])
    (run-case (format "~a refuses the connection" host)
      (lambda ()
        (define e (with-handlers ([exn:fail:rkttls? values])
                    (define-values (i o) (rkttls-connect host 443 #:timeout 15))
                    (close-output-port o) (close-input-port i)
                    #f))
        (check "exn:fail:rkttls" e)
        (when e (printf "       ~a: ~a\n" (exn:fail:rkttls-code e) (exn-message e))))))
  (run-case (format "net/http-client GET https://~a~a over rkttls ports" (car network) (cdr network))
    (lambda ()
      (define host (car network))
      (define-values (ci co) (rkttls-connect host 443 #:timeout 15))
      (define hc (http-conn-open host #:ssl? (list #t ci co rkttls-abandon-port) #:port 443))
      (define-values (status headers body)
        (http-conn-sendrecv! hc (cdr network) #:headers '("User-Agent: rkttls-racket-ports")))
      (define bs (port->bytes body))
      (check "HTTP 200" (regexp-match? #rx#"^HTTP/1.1 200" status) status)
      (printf "       ~a, ~a body bytes, ~a\n" status (bytes-length bs) (hash-ref (rkttls-port-info ci) 'cipher))
      (http-conn-close! hc))))

(printf "racket-ports: ~a passed, ~a failed\n" passed failed)
(exit (if (zero? failed) 0 1))
