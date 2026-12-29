#lang racket/base
(require rackunit
         racket/tcp
         racket/port
         racket/file
         openssl
         openssl/x509
         "local-server.rkt")

;; ssl-peer-certificate-chain and ssl-peer-verify-result: every connection
;; records the chain the peer presented and the path-validation result for
;; it, whatever the context enforces. The result reports what was found;
;; ssl-peer-verified? keeps its own (libssl) rules.

(define (pem-ders path) (map certificate-der (list (read-certificate path))))
(define server-der (car (pem-ders server-crt)))
(define client-der (car (pem-ders client-crt)))
(define ca-der (car (pem-ders cacert)))

;; One server connection; the server reports what it saw of the client.
(define (serve server-ctx)
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_a port _b _c) (tcp-addresses listener #t))
  (define ch (make-channel))
  (thread
   (lambda ()
     (define-values (ti to) (tcp-accept listener))
     (channel-put
      ch
      (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
        (define-values (in out) (ports->ssl-ports ti to #:mode 'accept #:context server-ctx #:close-original? #t))
        (define seen (list (ssl-peer-verified? in) (ssl-peer-certificate-chain in) (ssl-peer-verify-result in)))
        (write-bytes #"hello\n" out) (flush-output out)
        (close-output-port out) (close-input-port in)
        seen))
     (tcp-close listener)))
  (values port ch))

;; Connects; returns (list verified? chain result) as the client saw them,
;; and the server's observation.
(define (connect client-ctx [server-ctx (server-context)])
  (define-values (port ch) (serve server-ctx))
  (define-values (ti to) (tcp-connect "127.0.0.1" port))
  (define-values (in out) (ports->ssl-ports ti to #:mode 'connect #:context client-ctx
                                            #:hostname "server.example.com" #:close-original? #t))
  (define seen (list (ssl-peer-verified? in) (ssl-peer-certificate-chain in) (ssl-peer-verify-result in)))
  (read-line in)
  (close-input-port in) (close-output-port out)
  (values seen (sync/timeout 10 ch)))

(define (server-context #:verify [verify! #f])
  (define ctx (ssl-make-server-context 'auto))
  (ssl-load-private-key! ctx server-key)
  (ssl-load-certificate-chain! ctx server-crt)
  (when verify!
    (ssl-load-verify-root-certificates! ctx cacert)
    (verify! ctx #t))
  ctx)

(define (client-context #:protocol [protocol 'auto] #:anchors [anchors #f] #:verify? [verify? #f]
                        #:identity? [identity? #f])
  (define ctx (ssl-make-client-context protocol))
  (when anchors (ssl-load-verify-root-certificates! ctx anchors))
  (when verify? (ssl-set-verify! ctx #t))
  (when identity?
    (ssl-load-private-key! ctx client-key)
    (ssl-load-certificate-chain! ctx client-crt))
  ctx)

;; After the handshake, the server asks for the client's certificate on the
;; established connection (TLS 1.3 post-handshake authentication; TLS 1.2
;; renegotiation). Returns what the server port reports before and after.
(define (authenticate-later protocol)
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_a port _b _c) (tcp-addresses listener #t))
  (define ch (make-channel))
  (thread
   (lambda ()
     (define-values (ti to) (tcp-accept listener))
     (channel-put
      ch
      (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
        (define ctx (server-context))
        (ssl-load-verify-root-certificates! ctx cacert)
        (define-values (in out) (ports->ssl-ports ti to #:mode 'accept #:context ctx #:close-original? #t))
        (read-line in)
        (define before (list (ssl-peer-certificate-chain in) (ssl-peer-verify-result in)))
        (ssl-try-verify! in #t)
        (define after (list (ssl-peer-verified? in) (ssl-peer-certificate-chain in) (ssl-peer-verify-result in)))
        (write-bytes #"after\n" out) (flush-output out)
        (close-output-port out) (close-input-port in)
        (list before after)))
     (tcp-close listener)))
  (define-values (ti to) (tcp-connect "127.0.0.1" port))
  (define-values (in out) (ports->ssl-ports ti to #:mode 'connect #:context (client-context #:protocol protocol #:identity? #t)
                                            #:hostname "server.example.com" #:close-original? #t))
  (write-bytes #"before\n" out) (flush-output out)
  (read-line in)
  (close-output-port out) (close-input-port in)
  (sync/timeout 10 ch))

;; A server whose certificate is issued by an intermediate CA, made here:
;; CA -> intermediate -> server.example.com. Returns the server context and
;; the PEM files of the intermediate and the CA.
(define (intermediate-pki)
  (define-values (ca ca-key) (create-self-signed-certificate #:common-name "Result Test CA" #:ca? #t))
  (define-values (inter inter-key) (create-certificate #:ca-cert-der ca #:ca-key ca-key
                                                       #:common-name "Result Test Intermediate" #:ca? #t))
  (define-values (leaf leaf-key) (create-certificate #:ca-cert-der inter #:ca-key inter-key
                                                     #:common-name "server.example.com"
                                                     #:dns-names '("server.example.com")))
  (define (temp content)
    (define p (make-temporary-file "verify-result-~a.pem"))
    (call-with-output-file p #:exists 'truncate (lambda (o) (write-string content o)))
    p)
  (define key-file (temp (ec-private-key->pem leaf-key)))
  (define chain-file (temp (string-append (der->pem leaf) (der->pem inter))))
  (define ctx (ssl-make-server-context 'auto))
  (ssl-load-private-key! ctx key-file)
  (ssl-load-certificate-chain! ctx chain-file)
  (define inter-file (temp (der->pem inter)))
  (define both-file (temp (string-append (der->pem inter) (der->pem ca))))
  (values ctx inter-file both-file (list key-file chain-file inter-file both-file)))

(define (anchor-of r) (let ([a (path-result-anchor r)]) (and a (list (path-anchor-kind a) (path-anchor-self-signed? a)))))

(module+ test
  (for ([protocol '(auto tls12)])
    ;; no anchors, not enforcing: the handshake completes; the result says
    ;; why the chain does not validate
    (let-values ([(seen _s) (connect (client-context #:protocol protocol))])
      (define r (caddr seen))
      (check-equal? (car seen) #f (format "~a, no anchors: not verified" protocol))
      (check-equal? (cadr seen) (list server-der) (format "~a, no anchors: the chain as presented" protocol))
      (check-pred path-result? r)
      (check-false (path-result-anchor r) (format "~a, no anchors: no anchor reached" protocol))
      (check-regexp-match #rx"no trusted anchor" (path-problem-message (car (path-result-problems r)))))

    ;; the test CA as anchor, enforcing: verified, and the result agrees
    (let-values ([(seen _s) (connect (client-context #:protocol protocol #:anchors cacert #:verify? #t))])
      (define r (caddr seen))
      (check-equal? (car seen) #t (format "~a, CA anchor: verified" protocol))
      (check-true (path-result-valid? r))
      (check-equal? (map path-entry-der (path-result-entries r)) (list server-der ca-der))
      (check-equal? (anchor-of r) '(root #t)))

    ;; the server's own (CA-issued) certificate as the only anchor, not
    ;; enforcing: the result reports a path that ends at the leaf, which is
    ;; not self-signed; ssl-peer-verified? keeps libssl's rule and says #f
    (let-values ([(seen _s) (connect (client-context #:protocol protocol #:anchors server-crt))])
      (define r (caddr seen))
      (check-equal? (car seen) #f (format "~a, pinned CA-issued leaf: not verified (libssl rule)" protocol))
      (check-true (path-result-valid? r) (format "~a, pinned CA-issued leaf: the path ends at it" protocol))
      (check-equal? (anchor-of r) '(leaf #f)))

    ;; server side: a client certificate under ssl-try-verify!
    (let-values ([(_seen server) (connect (client-context #:protocol protocol #:identity? #t)
                                          (server-context #:verify ssl-try-verify!))])
      (check-equal? (car server) #t (format "~a, server: client verified" protocol))
      (check-equal? (cadr server) (list client-der) (format "~a, server: client chain as presented" protocol))
      (check-true (path-result-valid? (caddr server)))
      (check-equal? (anchor-of (caddr server)) '(root #t)))

    ;; server side: no client certificate
    (let-values ([(_seen server) (connect (client-context #:protocol protocol)
                                          (server-context #:verify ssl-try-verify!))])
      (check-equal? server (list #f '() #f) (format "~a, server: no client certificate" protocol)))

    ;; the client's certificate obtained after the handshake is recorded too
    (let ([r (authenticate-later protocol)])
      (check-equal? (car r) (list '() #f) (format "~a, later authentication: nothing before" protocol))
      (check-equal? (car (cadr r)) #t (format "~a, later authentication: verified" protocol))
      (check-equal? (cadr (cadr r)) (list client-der) (format "~a, later authentication: client chain" protocol))
      (check-true (path-result-valid? (caddr (cadr r))))
      (check-equal? (anchor-of (caddr (cadr r))) '(root #t))))

  ;; a resumed session, which exchanges no certificates, reports the chain
  ;; and the result object of the handshake that authenticated it, on both
  ;; sides (a full handshake makes a new result, so eq? also shows that the
  ;; second connection resumed)
  (for ([protocol '(auto tls12)])
    (define cc (client-context #:protocol protocol #:anchors cacert #:verify? #t #:identity? #t))
    (define sc (server-context #:verify ssl-try-verify!))
    (define-values (c1 s1) (connect cc sc))
    (define-values (c2 s2) (connect cc sc))
    (check-pred path-result? (caddr c1))
    (check-eq? (caddr c2) (caddr c1) (format "~a, resumed: the client reports the original result" protocol))
    (check-equal? (cadr c2) (list server-der))
    (check-pred path-result? (caddr s1))
    (check-eq? (caddr s2) (caddr s1) (format "~a, resumed: the server reports the original result" protocol))
    (check-equal? (cadr s2) (list client-der))
    ;; another context starts over
    (define-values (c3 _s3) (connect (client-context #:protocol protocol #:anchors cacert #:verify? #t) sc))
    (check-false (eq? (caddr c3) (caddr c1))))

  ;; trust settings in the result: a distrusted certificate on the path is a
  ;; problem, and a distrusted anchor is not an anchor
  (let* ([ctx (client-context #:anchors cacert)])
    (ssl-load-distrusted-certificates! ctx server-crt)
    (define-values (seen _s) (connect ctx))
    (define r (caddr seen))
    (check-equal? (car seen) #f "distrusted leaf, not enforcing: not verified")
    (check-false (path-result-valid? r))
    (check-equal? (map path-problem-check (path-result-problems r)) '(trust-settings))
    (check-equal? (map path-problem-index (path-result-problems r)) '(0)))
  (let* ([ctx (client-context #:anchors cacert)])
    (ssl-load-distrusted-certificates! ctx cacert)
    (define-values (seen _s) (connect ctx))
    (check-false (path-result-anchor (caddr seen)) "distrusted root: no anchor"))

  ;; the client trusts only the intermediate (not self-signed). The result
  ;; reports a partial chain; ssl-set-verify! and ssl-peer-verified? follow
  ;; libssl, where only a self-signed anchor ends a path.
  (define-values (pki-server inter-file both-file pki-files) (intermediate-pki))
  (let ([c (client-context #:anchors inter-file #:verify? #t)])
    (check-exn #rx"no trusted anchor" (lambda () (connect c pki-server))
               "intermediate as the only anchor: ssl-set-verify! rejects"))
  (let-values ([(seen _s) (connect (client-context #:anchors inter-file) pki-server)])
    (check-equal? (car seen) #f "intermediate as the only anchor: not verified")
    (check-true (path-result-valid? (caddr seen)) "intermediate as the only anchor: the path ends there")
    (check-equal? (anchor-of (caddr seen)) '(intermediate #f)))
  ;; with the root loaded as well, the connection verifies through it
  (let-values ([(seen _s) (connect (client-context #:anchors both-file #:verify? #t) pki-server)])
    (check-equal? (car seen) #t "intermediate and root as anchors: verified")
    (check-equal? (length (cadr seen)) 2 "the server presents its certificate and the intermediate"))
  (for-each delete-file pki-files))
