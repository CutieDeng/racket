#lang racket/base
;; openssl/rkttls (collects/openssl/rkttls.rkt): Racket ports over rkttls, run by the racket built
;; from this tree, where librkttls is linked in (INTERFACE-REQUIREMENTS R2).
;; Local cases use loopback TCP with test/certs; the server side is either rkttls (rkttls-wrap-server)
;; or the `openssl` collection (ssl-listen). With --network, also an HTTP GET through net/http-client
;; to a public server (SMOKEHOST, SMOKEPATH).
;; PKI-DIR is the output of test/mkpki.sh (certificates for the R1 case).
;; usage: racket racket-ports.rkt CERTS-DIR PKI-DIR [--network HOST PATH]
(require openssl/rkttls
         openssl
         net/http-client
         racket/port
         racket/tcp
         ffi/unsafe/atomic)

(define-values (certs pki-dir network)
  (let ([v (current-command-line-arguments)])
    (unless (>= (vector-length v) 2)
      (raise-user-error 'racket-ports "usage: racket racket-ports.rkt CERTS-DIR PKI-DIR [--network HOST PATH]"))
    (values (path->complete-path (vector-ref v 0)) (path->complete-path (vector-ref v 1))
            (and (>= (vector-length v) 5) (equal? (vector-ref v 2) "--network")
                 (cons (vector-ref v 3) (vector-ref v 4))))))
(define (cert f) (build-path certs f))
(define (pki f) (build-path pki-dir f))

(define passed 0)
(define failed 0)
(define (check what ok? [detail ""])
  (cond [ok? (set! passed (add1 passed)) (printf "  ok   ~a\n" what)]
        [else (set! failed (add1 failed)) (printf "  FAIL ~a ~a\n" what detail)]))

;; each case runs under its own custodian with a time limit; RACKET_PORTS_ONLY=prefix runs only the cases
;; whose name starts with it (one case per process, e.g. against an older openssl/rkttls that aborts)
(define only (getenv "RACKET_PORTS_ONLY"))
(define (run-case name proc #:limit [limit 30])
  (when (or (not only) (regexp-match? (regexp (string-append "^" (regexp-quote only))) name))
    (run-case* name proc limit)))
(define (run-case* name proc limit)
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

;; ---- review fixes R1-R4
(run-case "R1 error message with bytes that are not UTF-8 (from the certificate)"
  (lambda ()
    (define sctx8 (rkttls-server-context (pki "leafRawSan.crt") (pki "leaf.key")))
    (define cctx8 (rkttls-client-context #:trust (list (pki "rootNc8.crt"))))
    (with-listener
     (lambda (i o) (with-handlers ([exn:fail? void]) (rkttls-wrap-server i o #:context sctx8)))
     (lambda (port)
       (define e (with-handlers ([(lambda (x) #t) values]) (client port #:context cctx8) #f))
       (check "exn:fail:rkttls with code cert-usage" (and (exn:fail:rkttls? e) (eq? 'cert-usage (exn:fail:rkttls-code e)))
              (if (exn? e) (exn-message e) e))
       (check "the bytes ff fe appear as U+FFFD" (and (exn? e) (regexp-match? #rx"\uFFFD" (exn-message e))) (and (exn? e) (exn-message e)))
       (check "not left in atomic mode" (not (in-atomic-mode?)))
       (check "other threads run" (sync/timeout 2 (thread void)))))))

(run-case "R2 transport fails with a full send queue: writes are dropped, the connection ends"
  (lambda ()
    (define scust (make-custodian))
    (define ready (make-semaphore 0))
    (define l (tcp-listen 0 4 #t "127.0.0.1"))
    (define-values (_a port _b _c) (tcp-addresses l #t))
    (parameterize ([current-custodian scust])
      (thread (lambda ()
                (define-values (i o) (tcp-accept l))
                (rkttls-wrap-server i o #:context sctx)
                (semaphore-post ready)
                (sync never-evt))))   ; never reads: the client's queues fill up
    (define-values (ci co) (client port))
    (semaphore-wait ready)
    (define written 0)
    (define wt (thread (lambda ()
                         (with-handlers ([exn:fail? void])
                           (let loop () (write-bytes (make-bytes 16384 65) co) (set! written (+ written 16384)) (loop))))))
    (let loop ([last -1]) (sleep 0.3) (unless (= last written) (loop written)))   ; until the writes stall
    (custodian-shutdown-all scust)   ; the server socket closes with unread data: the client's sends fail
    (tcp-close l)
    ;; the sender's write fails (code 'io); the reader may have seen the transport end first (status 'eof)
    (define (code) (hash-ref (rkttls-port-info ci) 'code))
    (let loop ([k 0]) (unless (or (eq? 'io (code)) (= k 200)) (sleep 0.05) (loop (add1 k))))
    (check "the sender's write failed (code 'io)" (eq? 'io (code)) (rkttls-port-info ci))
    (define w1 written)
    (sleep 0.5)
    (check "application writes go on (the data is dropped)" (> written w1) (format "~a bytes after the error" (- written w1)))
    (kill-thread wt)
    (close-output-port co)
    (close-input-port ci)
    (check "the connection is freed without a custodian shutdown" (await-live 0) (rkttls-live-connection-count))))

(run-case "R3 server context files are read by Racket"
  (lambda ()
    (define rel (parameterize ([current-directory certs])
                  (with-handlers ([exn:fail? exn-message]) (rkttls-server-context "server.crt" "server.key"))))
    (check "relative paths resolved against current-directory" (rkttls-context? rel) rel)
    (when (rkttls-context? rel)
      (with-listener
       (lambda (i o)
         (define-values (si so) (rkttls-wrap-server i o #:context rel))
         (write-bytes #"hi" so) (close-output-port so) (close-input-port si))
       (lambda (port)
         (define-values (ci co) (client port))
         (check "handshake with that context" (equal? #"hi" (port->bytes ci)))
         (close-output-port co))))
    (define guard (make-security-guard (current-security-guard)
                                       (lambda (who p modes) (when (and p (memq 'read modes)) (error who "read denied: ~a" p)))
                                       void))
    (define denied (parameterize ([current-security-guard guard])
                     (with-handlers ([exn:fail? exn-message]) (rkttls-server-context (cert "server.crt") (cert "server.key")) 'created)))
    (check "a security guard that denies reads stops it" (and (string? denied) (regexp-match? #rx"read denied" denied)) denied)))

(run-case "R4 custodian shutdown ends the application's ports"
  (lambda ()
    (with-listener
     (lambda (i o) (rkttls-wrap-server i o #:context sctx) (sync never-evt))
     (lambda (port)
       (define C (make-custodian))
       (define-values (ci co) (parameterize ([current-custodian C]) (client port)))
       (define got 'none)
       (define rd (thread (lambda () (set! got (with-handlers ([exn:fail? exn-message]) (read-bytes 10 ci))))))
       (sleep 0.2)
       (custodian-shutdown-all C)
       (check "a reader outside the custodian gets EOF" (and (sync/timeout 2 rd) (eof-object? got)) got)
       (check "a writer outside the custodian returns" (sync/timeout 2 (thread (lambda () (write-bytes (make-bytes 200000) co)))))
       (define info (rkttls-port-info ci))
       (check "status 'error, code 'shutdown" (and (eq? 'error (hash-ref info 'status)) (eq? 'shutdown (hash-ref info 'code))) info)))))

;; after the application closed or abandoned its output port the wire pipe is closed, but the reader can
;; still make the engine produce output (an alert for a bad record, a KeyUpdate answer); that output must
;; be dropped, not written into the closed pipe, which used to kill the reader and leave reads blocked
(run-case "output port closed, then a record the engine answers: the input port still ends"
  (lambda ()
    (for ([how (in-list '(close abandon))])
      (define-values (s-in c-out) (make-pipe))   ; client -> server
      (define-values (c-in s-out) (make-pipe))   ; server -> client
      (define srv (make-channel))
      (thread (lambda () (channel-put srv (call-with-values (lambda () (rkttls-wrap-server s-in s-out #:context sctx)) list))))
      (define-values (ci co) (rkttls-wrap-client c-in c-out #:context cctx #:server-name "localhost"))
      (define si (car (channel-get srv)))
      (case how
        ;; the writer sends close_notify and closes the wire under the connection lock, so once the
        ;; server has read it, the reader's next drain sees the closed wire
        [(close) (close-output-port co)
                 (check "close: the server reads close_notify" (eof-object? (sync/timeout 3 (read-bytes-evt 1 si))))]
        ;; nothing is sent; the writer closes the wire as soon as it sees the port closed
        [(abandon) (rkttls-abandon-port co) (sleep 0.3)])
      ;; an application_data record with a bad tag: the client's engine queues a bad_record_mac alert
      (write-bytes (bytes-append (bytes 23 3 3 0 32) (make-bytes 32 7)) s-out)
      (define got 'none)
      (define rd (thread (lambda () (set! got (with-handlers ([exn:fail? exn-message]) (read-bytes 1 ci))))))
      (check (format "~a: the application's input port ends" how) (and (sync/timeout 3 rd) (eof-object? got)) got)
      (define info (rkttls-port-info ci))
      (check (format "~a: status 'error, alert 20 (bad_record_mac) generated" how)
             (and (eq? 'error (hash-ref info 'status)) (eqv? 20 (hash-ref info 'alert-sent))) info))))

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
