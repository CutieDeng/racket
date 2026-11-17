#lang racket/base

;; Acceptance spec for the staged public API (design §17), written ahead of
;; the implementation: it probes for ports->ssl-ports/staged and skips
;; cleanly until the API exists, then drives staged handshakes over TCP
;; loopback for both roles and TLS 1.3/1.2. Adapted from the reference
;; staged-threaded-reference.patch acceptance.

(require rackunit
         racket/tcp
         racket/port
         racket/runtime-path
         openssl)

(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path cacert "cacert.pem")
(define-runtime-path client-key "client_key.pem")
(define-runtime-path client-crt "client_crt.pem")
(define client-subject
  #"/C=US/ST=Racketa/O=Testing Examples/OU=Testing/CN=client.example.com/emailAddress=client@example.com")
(define (der-of pem-path)
  (define s (call-with-input-file pem-path port->bytes))
  ((dynamic-require 'net/base64 'base64-decode)
   (cadr (regexp-match #rx#"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----" s))))
(define server-der (der-of server-crt))

(define staged-ready?
  (with-handlers ([exn:fail? (lambda (_) #f)]) (dynamic-require 'openssl 'ssl-staged?) #t))
(define (ref name) (dynamic-require 'openssl name))

(module+ test
  (cond
    [(not staged-ready?) (eprintf "test-staged: staged API not implemented yet, skipped (design §17)\n")]
    [else
     (define ports->ssl-ports/staged (ref 'ports->ssl-ports/staged))
     (define ssl-staged-role (ref 'ssl-staged-role))
     (define ssl-staged-protocol-version (ref 'ssl-staged-protocol-version))
     (define ssl-staged-resumed? (ref 'ssl-staged-resumed?))
     (define ssl-staged-hostname (ref 'ssl-staged-hostname))
     (define ssl-staged-peer-certificates (ref 'ssl-staged-peer-certificates))
     (define ssl-staged-certificate-paths (ref 'ssl-staged-certificate-paths))
     (define ssl-staged-recommendation (ref 'ssl-staged-recommendation))
     (define ssl-staged-continue! (ref 'ssl-staged-continue!))
     (define ssl-staged-abort! (ref 'ssl-staged-abort!))

     (define (start-server ctx)
       (define listener (tcp-listen 0 8 #t "127.0.0.1"))
       (define-values (a port b c) (tcp-addresses listener #t))
       (thread (lambda ()
                 (let loop ()
                   (define-values (ti to) (tcp-accept listener))
                   (thread (lambda ()
                             (with-handlers ([exn:fail? (lambda (_) (close-input-port ti) (close-output-port to))])
                               (define-values (in out) (ports->ssl-ports ti to #:mode 'accept #:context ctx #:close-original? #t))
                               (write-bytes #"hello\n" out) (flush-output out)
                               (close-output-port out) (close-input-port in))))
                   (loop))))
       port)
     (define (server-ctx protocol)
       (define ctx (ssl-make-server-context protocol))
       (ssl-load-private-key! ctx server-key) (ssl-load-certificate-chain! ctx server-crt)
       ctx)
     (define (staged-connect port ctx)
       (define-values (ti to) (tcp-connect "127.0.0.1" port))
       (ports->ssl-ports/staged ti to #:mode 'connect #:context ctx #:hostname "server.example.com" #:close-original? #t))

     (for ([protocol (in-list '(auto tls12))])
       (define port (start-server (server-ctx protocol)))
       (define want (if (eq? protocol 'tls12) 'tls12 'tls13))
       ;; no trust configured: the caller sees the chain, the library would not verify
       (let ([st (staged-connect port (ssl-make-client-context protocol))])
         (check-equal? (ssl-staged-role st) 'client)
         (check-equal? (ssl-staged-protocol-version st) want)
         (check-false (ssl-staged-resumed? st))
         (check-equal? (ssl-staged-hostname st) "server.example.com")
         (check-equal? (ssl-staged-peer-certificates st) (list server-der))
         (check-equal? (ssl-staged-certificate-paths st) '())
         (define-values (verdict why) (ssl-staged-recommendation st))
         (check-equal? verdict 'accept-unverified)
         (define-values (in out) (ssl-staged-continue! st #:verified? #f))
         (check-equal? (read-line in) "hello")
         (check-false (ssl-peer-verified? in))
         (check-exn exn:fail? (lambda () (ssl-staged-continue! st)))   ; at most once
         (close-input-port in) (close-output-port out))
       ;; a trusting context: the library would accept, a path exists
       (let ([ctx (ssl-make-client-context protocol)])
         (ssl-load-verify-root-certificates! ctx cacert)
         (define st (staged-connect port ctx))
         (check-true (pair? (ssl-staged-certificate-paths st)))
         (define-values (verdict why) (ssl-staged-recommendation st))
         (check-equal? verdict 'accept)
         (define-values (in out) (ssl-staged-continue! st))
         (check-true (ssl-peer-verified? in))
         (close-input-port in) (close-output-port out))
       ;; abort sends an alert; the caller gets its ports closed
       (let ([st (staged-connect port (ssl-make-client-context protocol))])
         (ssl-staged-abort! st 'access-denied "nope")
         (check-exn exn:fail? (lambda () (ssl-staged-abort! st)))))]))

;; ---- the server role, and session isolation (design §17.4) ----
(module+ test
  (when staged-ready?
    (define ssl-accept/staged (ref 'ssl-accept/staged))
    (define ssl-connect/staged (ref 'ssl-connect/staged))
    (define ssl-staged-role (ref 'ssl-staged-role))
    (define ssl-staged-protocol-version (ref 'ssl-staged-protocol-version))
    (define ssl-staged-resumed? (ref 'ssl-staged-resumed?))
    (define ssl-staged-hostname (ref 'ssl-staged-hostname))
    (define ssl-staged-peer-certificates (ref 'ssl-staged-peer-certificates))
    (define ssl-staged-recommendation (ref 'ssl-staged-recommendation))
    (define ssl-staged-continue! (ref 'ssl-staged-continue!))
    (define ssl-staged-abort! (ref 'ssl-staged-abort!))
    (define ssl-staged-hostname-findings (ref 'ssl-staged-hostname-findings))
    (define ssl-staged-path-findings (ref 'ssl-staged-path-findings))
    (define ssl-staged-certificate-paths (ref 'ssl-staged-certificate-paths))
    (define ssl-finding-code (ref 'ssl-finding-code))
    (define client-der (der-of client-crt))

    ;; a listener whose accepts are staged: `on-staged` gets the staged
    ;; handshake and returns what the connection thread should report
    (define (start-staged-server ctx on-staged)
      (define l (ssl-listen 0 8 #t "127.0.0.1" ctx))
      (define-values (a port b c) (ssl-addresses l #t))
      (define reports (make-channel))
      (thread (lambda ()
                (let loop ()
                  (define st (with-handlers ([exn:fail? (lambda (e) (channel-put reports (list 'accept-exn (exn-message e))) #f)])
                               (ssl-accept/staged l)))
                  (when st
                    (channel-put reports (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
                                           (on-staged st))))
                  (loop))))
      (values port reports))
    (define (server-ctx protocol #:client-certs? [cc? #f])
      (define ctx (ssl-make-server-context protocol))
      (ssl-load-private-key! ctx server-key) (ssl-load-certificate-chain! ctx server-crt)
      (when cc? (ssl-load-verify-root-certificates! ctx cacert) (ssl-try-verify! ctx #t))
      ctx)
    (define (client-ctx protocol #:identity? [identity? #f])
      (define ctx (ssl-make-client-context protocol))
      (when identity? (ssl-load-private-key! ctx client-key) (ssl-load-certificate-chain! ctx client-crt))
      ctx)
    ;; a plain (library-decided) listener on `ctx`, serving one line
    (define (start-plain-server ctx)
      (define pl (ssl-listen 0 8 #t "127.0.0.1" ctx))
      (define-values (pa pport pb pc) (ssl-addresses pl #t))
      (thread (lambda ()
                (let loop ()
                  ;; a client that aborts its staged handshake makes this accept fail
                  (with-handlers ([exn:fail? void])
                    (define-values (in out) (ssl-accept pl))
                    (write-bytes #"hello\n" out) (flush-output out)
                    (close-output-port out) (close-input-port in))
                  (loop))))
      pport)
    (define (plain-connect port ctx)
      (define-values (in out) (ssl-connect "127.0.0.1" port ctx))
      (define line (read-line in))
      (close-output-port out) (close-input-port in)
      line)

    (for ([protocol (in-list '(auto tls12))])
      (define want (if (eq? protocol 'tls12) 'tls12 'tls13))
      ;; the server sees the client's chain, decides, and the ports work
      (define-values (port reports)
        (start-staged-server
         (server-ctx protocol #:client-certs? #t)
         (lambda (st)
           (define-values (verdict why) (ssl-staged-recommendation st))
           (define certs (ssl-staged-peer-certificates st))
           (define facts (list (ssl-staged-role st) (ssl-staged-protocol-version st) (ssl-staged-hostname st)
                               certs verdict why (pair? (ssl-staged-certificate-paths st))
                               (and (pair? certs) (ssl-staged-path-findings st (car (ssl-staged-certificate-paths st))))
                               (map ssl-finding-code (ssl-staged-hostname-findings st "client.example.com"))))
           (cond
             [(equal? why "no client certificate")
              (ssl-staged-abort! st 'certificate-required "need a certificate")
              (cons 'aborted facts)]
             [else
              (define-values (in out) (ssl-staged-continue! st))
              (write-bytes #"hello\n" out) (flush-output out)
              (begin0 (list* 'continued (ssl-peer-verified? in) facts)
                (close-output-port out) (close-input-port in))])))
        )
      ;; a client with a certificate: verified, hostname = SNI, path to the CA
      (check-equal? (plain-connect port (client-ctx protocol #:identity? #t)) "hello")
      (check-equal? (sync/timeout 10 reports)
                    (list 'continued #t 'server want "127.0.0.1" (list client-der) 'accept #f #t '() '()))
      ;; no certificate: the server aborts with certificate_required
      (define-values (in out) (tcp-connect "127.0.0.1" port))
      (define no-cert
        (with-handlers ([exn:fail? (lambda (e) (list 'client-exn (exn-message e)))])
          (define-values (sin sout) (ports->ssl-ports in out #:mode 'connect #:context (client-ctx protocol) #:close-original? #t))
          (read-line sin)))
      ;; (no #:hostname was given, so no SNI reached the server)
      (check-equal? (sync/timeout 10 reports) (list 'aborted 'server want #f '() 'accept-unverified "no client certificate" #f #f
                                                    '(no-certificate)))
      (check-true (or (eof-object? no-cert) (and (pair? no-cert) (regexp-match? #rx"certificate_required|closed|eof" (cadr no-cert))))
                  (format "client saw ~s" no-cert)))

    ;; the caller's decision outlives a renegotiation: a context that would
    ;; reject (verification on, no roots) does not get to overrule the
    ;; caller when the server renegotiates with the same chain
    (let ()
      (define sctx (server-ctx 'tls12 #:client-certs? #t))
      (define-values (c->s-in c->s-out) (make-pipe))
      (define-values (s->c-in s->c-out) (make-pipe))
      (define result (make-channel))
      (thread (lambda ()
                (channel-put result
                             (with-handlers ([exn:fail? (lambda (e) (list 'server-exn (exn-message e)))])
                               (define-values (in out) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context sctx))
                               (ssl-try-verify! in #t)
                               (write-bytes #"after\n" out) (flush-output out)
                               'ok))))
      (define cctx (ssl-make-client-context 'tls12))
      (ssl-set-verify! cctx #t)                                  ; verifying, but no roots: the policy rejects
      (define st (ports->ssl-ports/staged s->c-in c->s-out #:mode 'connect #:context cctx #:hostname "server.example.com"))
      (define-values (verdict why) (ssl-staged-recommendation st))
      (check-equal? verdict 'reject)
      (define-values (in out) (ssl-staged-continue! st #:verified? #t))
      (check-equal? (read-line in) "after")
      (check-true (ssl-peer-verified? in))
      (check-equal? (sync/timeout 10 result) 'ok)
      (close-output-port out) (close-input-port in))

    ;; session isolation, server side: a ticket a plain accept issued does not
    ;; resume on a staged accept and vice versa, while like resumes like
    (for ([protocol (in-list '(auto tls12))])
      (define ctx (server-ctx protocol))
      (define-values (port reports)
        (start-staged-server ctx (lambda (st)
                                   (define r (ssl-staged-resumed? st))
                                   (define-values (in out) (ssl-staged-continue! st))
                                   (write-bytes #"hello\n" out) (flush-output out)
                                   (close-output-port out) (close-input-port in)
                                   r)))
      ;; the same context on a plain listener
      (define pport (start-plain-server ctx))
      (define cctx (client-ctx protocol))
      ;; plain, then staged: the plain ticket does not open under the staged key
      (check-equal? (plain-connect pport cctx) "hello")
      (check-equal? (plain-connect port cctx) "hello")
      (check-false (sync/timeout 10 reports) (format "~a: a plain ticket resumed a staged accept" protocol))
      ;; staged, then staged: resumes
      (check-equal? (plain-connect port cctx) "hello")
      (check-true (sync/timeout 10 reports) (format "~a: a staged ticket did not resume a staged accept" protocol))
      ;; plain in between, then staged: the plain ticket again does not open
      (check-equal? (plain-connect pport cctx) "hello")
      (check-equal? (plain-connect port cctx) "hello")
      (check-false (sync/timeout 10 reports) (format "~a: a plain ticket resumed a staged accept (2)" protocol)))

    ;; session isolation, client side: a staged connect neither offers nor
    ;; caches a session
    (for ([protocol (in-list '(auto tls12))])
      (define port (start-plain-server (server-ctx protocol)))
      (define cctx (client-ctx protocol))
      ;; plain first: the session is cached; a staged connect does not offer it
      (check-equal? (plain-connect port cctx) "hello")
      (let ([st (ssl-connect/staged "127.0.0.1" port cctx)])
        (check-false (ssl-staged-resumed? st))
        (define-values (in out) (ssl-staged-continue! st))
        (check-equal? (read-line in) "hello")
        (close-output-port out) (close-input-port in))
      ;; staged after staged: still a full handshake
      (let ([st (ssl-connect/staged "127.0.0.1" port cctx)])
        (check-false (ssl-staged-resumed? st))
        (ssl-staged-abort! st)))

    ;; session isolation, server side, the other direction: a ticket a
    ;; staged accept issued does not resume on a plain accept of the same
    ;; context. A plain port does not say whether it resumed, so the probe is
    ;; the client certificate: the context asks for one, the first (ticket-
    ;; issuing) connection has none to show and the second has, so the plain
    ;; server sees the client's name after a full handshake and no name after
    ;; a resumption (the chain then comes from the ticket).
    (for ([protocol (in-list '(auto tls12))])
      (define ctx (server-ctx protocol #:client-certs? #t))
      (define-values (port reports)
        (start-staged-server ctx (lambda (st)
                                   (define-values (in out) (ssl-staged-continue! st))
                                   (write-bytes #"hello\n" out) (flush-output out)
                                   (close-output-port out) (close-input-port in)
                                   'served)))
      (define names (make-channel))
      (define pl (ssl-listen 0 8 #t "127.0.0.1" ctx))
      (define-values (pa pport pb pc) (ssl-addresses pl #t))
      (thread (lambda ()
                (let loop ()
                  (with-handlers ([exn:fail? void])
                    (define-values (in out) (ssl-accept pl))
                    (write-bytes #"hello\n" out) (flush-output out)
                    (channel-put names (ssl-peer-subject-name in))
                    (close-output-port out) (close-input-port in))
                  (loop))))
      ;; staged, then plain: a full handshake, the client's certificate is seen
      (let ([cctx (client-ctx protocol)])
        (check-equal? (plain-connect port cctx) "hello")
        (check-equal? (sync/timeout 10 reports) 'served)
        (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
        (check-equal? (plain-connect pport cctx) "hello")
        (check-equal? (sync/timeout 10 names) client-subject (format "~a: a staged ticket resumed a plain accept" protocol)))
      ;; control, plain then plain: the resumption shows no certificate
      (let ([cctx (client-ctx protocol)])
        (check-equal? (plain-connect pport cctx) "hello")
        (check-false (sync/timeout 10 names))
        (ssl-load-private-key! cctx client-key) (ssl-load-certificate-chain! cctx client-crt)
        (check-equal? (plain-connect pport cctx) "hello")
        (check-false (sync/timeout 10 names) (format "~a: a plain ticket did not resume a plain accept" protocol))))

    ;; session isolation, client side, the other direction: a staged connect
    ;; does not cache the session it is offered, so a plain connect after it
    ;; starts from nothing (and a plain connect after that resumes)
    (for ([protocol (in-list '(auto tls12))])
      (define-values (port reports)
        (start-staged-server (server-ctx protocol)
                             (lambda (st)
                               (define r (ssl-staged-resumed? st))
                               (define-values (in out) (ssl-staged-continue! st))
                               (write-bytes #"hello\n" out) (flush-output out)
                               (close-output-port out) (close-input-port in)
                               r)))
      (define cctx (client-ctx protocol))
      (let ([st (ssl-connect/staged "127.0.0.1" port cctx)])
        (define-values (in out) (ssl-staged-continue! st))
        (check-equal? (read-line in) "hello")
        (close-output-port out) (close-input-port in))
      (check-false (sync/timeout 10 reports))
      (check-equal? (plain-connect port cctx) "hello")
      (check-false (sync/timeout 10 reports) (format "~a: a plain connect resumed a staged connect's session" protocol))
      (check-equal? (plain-connect port cctx) "hello")
      (check-true (sync/timeout 10 reports) (format "~a: a plain connect did not resume a plain connect's session" protocol)))))
