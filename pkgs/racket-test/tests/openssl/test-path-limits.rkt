#lang racket/base

;; The bounds on building a certification path -- signature checks and search
;; steps -- and the alert sent for each kind of failure. Certificates that all
;; issued each other end the search at a bound; cross-signed chains as they
;; occur (a new root signed by an old one, CAs that certify each other, a
;; renewed CA key) verify under the default bounds. The bounds can be set per
;; call and per context.

(require rackunit
         racket/list
         racket/port
         racket/runtime-path
         openssl
         (only-in openssl/private/rktcrypto-verify verify-chain)
         openssl/private/rktcrypto-x509
         (only-in openssl/private/rktcrypto-driver make-policy)
         (only-in openssl/private/tls/core tls-peer-identity tls-reject? tls-reject-alert tls-reject-message)
         (only-in openssl/x509 validate-certificate-path path-result-valid? path-result-problems
                  path-problem-message)
         "local-server.rkt")

(define-runtime-path policy-dir "policy")
(define (der name)
  (car (pem->der-list (call-with-input-file (build-path policy-dir name) port->bytes))))

;; the limits' keywords, given only when set: so that the other checks also
;; run on a version without them
(define (verify chain anchors #:checks [checks #f] #:steps [steps #f])
  (with-handlers ([exn:fail? exn-message])
    (keyword-apply verify-chain
                   (append (if checks '(#:path-signature-checks) '()) (if steps '(#:path-steps) '()) '(#:purpose))
                   (append (if checks (list checks) '()) (if steps (list steps) '()) '(server))
                   (list chain anchors))))

;; Certificates with chosen issuer name, subject and keys. The builder is not
;; exported: the public constructors make a new key for every certificate.
(dynamic-require 'openssl/private/rktcrypto-x509-build #f)
(define build-ns (module->namespace 'openssl/private/rktcrypto-x509-build))
(define-values (assemble-cert p256-priv)
  (parameterize ([current-namespace build-ns])
    (values (namespace-variable-value 'assemble-cert) (namespace-variable-value 'p256-priv))))
(define (dn-of cn)
  (define cn-attr (bytes-append #"\6\3\x55\4\3" (bytes #x0c (string-length cn)) (string->bytes/latin-1 cn)))
  (define (tlv tag c) (bytes-append (bytes tag (bytes-length c)) c))
  (tlv #x30 (tlv #x31 (tlv #x30 cn-attr))))
(define (ca-cert issuer issuer-key subject subject-key)
  (assemble-cert (dn-of issuer) subject subject-key issuer-key 365 '() #t))
(define (leaf-cert issuer issuer-key)
  (assemble-cert (dn-of issuer) "leaf" (p256-priv) issuer-key 365 '("leaf.test") #f))
(define keys (make-hash))
(define (key name) (hash-ref! keys name p256-priv))
;; a certificate for `subject` signed by `issuer`, each with its own key
(define (ca issuer subject) (ca-cert issuer (key issuer) subject (key subject)))

(module+ test
  ;; =====================================================================
  ;; certificates that all issued each other: one name, one key
  ;; =====================================================================
  (define (tangle k) (cons (leaf-cert "X" (key "X")) (for/list ([i (in-range k)]) (ca "X" "X"))))
  (define others (for/list ([i (in-range 100)]) (ca (format "Root ~a" i) (format "Root ~a" i))))
  (define start (current-inexact-milliseconds))
  (define eight (tangle 8))
  (define seven (tangle 7))
  (for ([anchors (in-list (list '() others))])
    (check-equal? (verify seven anchors) "certificate chain too complex")
    (check-equal? (verify eight anchors) "certificate chain too complex"))
  ;; the search is bounded by its steps, whatever the signature bound is
  (check-equal? (verify seven others #:checks +inf.0) "certificate chain too complex")
  (check-equal? (verify (tangle 4) others) "no trusted anchor for issuer CN=X")
  (check-equal? (verify (tangle 4) others #:steps +inf.0) "no trusted anchor for issuer CN=X")
  (check-equal? (verify (tangle 4) others #:steps 30) "certificate chain too complex")
  (check-equal? (verify (tangle 4) others #:checks 3) "certificate chain too complex")
  ;; one of them is an anchor: found, whatever the rest is
  (check-equal? (verify eight (cons (last eight) others)) #t)
  (check-true (< (- (current-inexact-milliseconds) start) 20000))

  ;; =====================================================================
  ;; cross-signed chains
  ;; =====================================================================
  ;; a new root, presented self-signed and signed by the old root, which is
  ;; the only one trusted here
  (define (check-verifies name chain anchors #:steps [steps #f])
    (check-equal? (verify chain anchors) #t name)
    (define reversed (cons (car chain) (reverse (cdr chain))))
    (check-equal? (verify reversed anchors) #t (string-append name ", in the other order"))
    (when steps
      (check-equal? (verify chain anchors #:steps steps) #t name)
      (check-equal? (verify reversed anchors #:steps steps) #t name)))
  (let* ([leaf (leaf-cert "Inter" (key "Inter"))]
         [chain (list leaf (ca "New" "Inter") (ca "New" "New") (ca "Old" "New"))])
    (check-verifies "new root cross-signed by the old one" chain (list (ca "Old" "Old")) #:steps 20)
    (check-verifies "the new root trusted" chain (list (ca "New" "New")) #:steps 20)
    (check-verifies "both trusted, among others" chain
                    (append others (list (ca "Old" "Old") (ca "New" "New"))) #:steps 20))
  ;; five CAs, each certified by every other one (a bridge); one is trusted
  (let* ([names '("A" "B" "C" "D" "E")]
         [mesh (for*/list ([i (in-list names)] [s (in-list names)] #:unless (equal? i s)) (ca i s))])
    (for* ([issuer (in-list names)] [root (in-list names)])
      (check-equal? (verify (cons (leaf-cert issuer (key issuer)) mesh) (list (ca root root))) #t
                    (format "mesh, from ~a to ~a" issuer root))))
  ;; a CA whose key was renewed six times: one name, each key certified by the
  ;; one before and the one after
  (let* ([k (for/list ([i (in-range 7)]) (key i))]
         [links (append* (for/list ([a (in-list k)] [b (in-list (cdr k))])
                           (list (ca-cert "Renewed" a "Renewed" b) (ca-cert "Renewed" b "Renewed" a))))])
    (check-verifies "renewed CA key" (cons (leaf-cert "Renewed" (last k)) (for/list ([a (in-list k)] [b (in-list (cdr k))])
                                                                           (ca-cert "Renewed" a "Renewed" b)))
                    (list (ca-cert "Renewed" (car k) "Renewed" (car k))))
    (check-verifies "renewed CA key, certified both ways" (cons (leaf-cert "Renewed" (fourth k)) (take links 8))
                    (list (ca-cert "Renewed" (car k) "Renewed" (car k)))))
  ;; the longest chain the search follows
  (let ([names (for/list ([i (in-range 9)]) (format "L~a" i))])
    (check-verifies "nine CAs in a row"
                    (cons (leaf-cert "L8" (key "L8")) (for/list ([i (in-list names)] [s (in-list (cdr names))]) (ca i s)))
                    (list (ca "L0" "L0"))))

  ;; =====================================================================
  ;; the reporting API: signature checks while it looks for issuers
  ;; =====================================================================
  (let* ([leaf (leaf-cert "Y" (key "Y"))]
         [wrong (for/list ([i (in-range 100)]) (ca-cert "Y" (key "other") "Y" (key "other")))]
         [good (ca "Y" "Y")]
         [messages (lambda (r) (map path-problem-message (path-result-problems r)))])
    (check-true (path-result-valid? (validate-certificate-path (list leaf) (append (take wrong 10) (list good)))))
    (define r (validate-certificate-path (list* leaf (append wrong (list good))) '()))
    (check-false (path-result-valid? r))
    (check-equal? (messages r) '("certificate chain too complex"))
    (check-true (path-result-valid? (validate-certificate-path (list leaf) (append wrong (list good))
                                                               #:path-signature-checks 200)))
    (check-equal? (messages (validate-certificate-path (list leaf) (append (take wrong 10) (list good))
                                                       #:path-signature-checks 5))
                  '("certificate chain too complex")))

  ;; =====================================================================
  ;; the alert for each kind of failure
  ;; =====================================================================
  (define (rejection chain anchors . opts)
    (define decision
      ((make-policy 'client (apply hash 'verify? #t 'trust-anchors anchors opts))
       (tls-peer-identity 'client 'tls13 chain #f #f #f 'handshake)))
    (and (tls-reject? decision) (tls-reject-alert decision)))
  (define root (der "root.crt"))
  (define (names . l) (map der l))
  (check-false (rejection (names "leaf-ip.crt" "inter-plain.crt") (list root)))
  (check-equal? (rejection (names "leaf-ip.crt" "inter-plain.crt") '()) 48 "no anchor: unknown_ca")
  (check-equal? (rejection (names "leaf-ip.crt") (list root)) 48)
  (check-equal? (rejection (list (leaf-cert "Y" (key "other"))) (list (ca "Y" "Y"))) 48 "not signed by the anchor")
  (check-equal? (rejection (names "leaf-p0.crt" "inter-p0-sub.crt" "inter-p0.crt") (list root)) 48 "path length")
  (check-equal? (rejection (names "leaf-noku.crt" "inter-noku.crt") (list root)) 43 "keyUsage of an issuer")
  (check-equal? (rejection (names "leaf-clientauth.crt") (list root)) 43 "extendedKeyUsage")
  (check-equal? (rejection (names "leaf-critical.crt") (list root)) 43 "critical extension")
  (check-equal? (rejection (names "leaf-nc-bad.crt" "inter-nc.crt") (list root)) 42 "name constraints")
  (check-equal? (rejection (list #"\0\0") (list root)) 42 "unparsable")
  (check-equal? (rejection eight others) 46 "too complex: certificate_unknown")
  (check-equal? (rejection (list (assemble-cert (dn-of "Y") "leaf" (p256-priv) (key "Y") -1 '() #f)) (list (ca "Y" "Y")))
                45 "expired")

  ;; =====================================================================
  ;; the bounds of a context
  ;; =====================================================================
  (define (client . limits)
    (define ctx (ssl-make-client-context 'auto))
    (ssl-load-verify-root-certificates! ctx cacert)
    (ssl-set-verify! ctx #t)
    (for ([set-limits! (in-list limits)]) (set-limits! ctx))
    ctx)
  (define (server . limits)
    (define ctx (ssl-make-server-context 'auto))
    (ssl-load-private-key! ctx server-key)
    (ssl-load-certificate-chain! ctx server-crt)
    (ssl-load-verify-root-certificates! ctx cacert)
    (for ([set-limits! (in-list limits)]) (set-limits! ctx))
    ctx)
  (define (attempt sctx cctx)
    (define-values (port results) (start-server sctx))
    (define line (with-handlers ([exn:fail? exn-message])
                   (connect-and-read port cctx "server.example.com")))
    (list line (server-result results)))
  (check-equal? (car (attempt (server) (client))) "hello")
  (for ([limits (in-list (list (lambda (c) (ssl-set-peer-limits! c #:path-steps 0))
                               (lambda (c) (ssl-set-peer-limits! c #:path-signature-checks 0))))])
    (define r (attempt (server) (client limits)))
    (check-regexp-match #rx"certificate chain too complex" (car r))
    (check-regexp-match #rx"certificate_unknown" (cadr (cadr r))))
  ;; the length of a handshake message, on both sides: the ClientHello is
  ;; longer than 100 bytes, the certificate message longer than 200 and all
  ;; are shorter than 5000
  (define ((message-bytes n) c) (ssl-set-peer-limits! c #:handshake-message-bytes n))
  (let ([r (attempt (server) (client (message-bytes 200)))])
    (check-regexp-match #rx"handshake message too large" (car r))
    (check-regexp-match #rx"decode_error" (cadr (cadr r))))
  (let ([r (attempt (server (message-bytes 100)) (client))])
    (check-regexp-match #rx"decode_error" (car r))
    (check-regexp-match #rx"handshake message too large" (cadr (cadr r))))
  (check-equal? (car (attempt (server (message-bytes 5000)) (client (message-bytes 5000)))) "hello")
  (check-equal? (car (attempt (server (message-bytes +inf.0)) (client (message-bytes +inf.0)))) "hello")
  ;; a limit that is not given keeps its value; +inf.0 is no limit
  (check-regexp-match #rx"too complex"
                      (car (attempt (server) (client (lambda (c) (ssl-set-peer-limits! c #:path-steps 0))
                                                     (lambda (c) (ssl-set-peer-limits! c #:client-auth-requests 1))))))
  (check-equal? (car (attempt (server) (client (lambda (c) (ssl-set-peer-limits! c #:path-steps 0))
                                               (lambda (c) (ssl-set-peer-limits! c #:path-steps +inf.0
                                                                                 #:path-signature-checks +inf.0)))))
                "hello")
  ;; a server checks the client's chain under its own context's bounds
  (let ([c (client)])
    (ssl-load-private-key! c client-key)
    (ssl-load-certificate-chain! c client-crt)
    (check-equal? (take (cadr (attempt (server (lambda (s) (ssl-set-verify! s #t))) c)) 2) '(ok #t))
    (check-regexp-match #rx"too complex"
                        (cadr (cadr (attempt (server (lambda (s) (ssl-set-verify! s #t))
                                                     (lambda (s) (ssl-set-peer-limits! s #:path-steps 0)))
                                             c)))))
  ;; not on a sealed context, and only for sensible values
  (let ([c (ssl-make-client-context 'auto)])
    (check-exn exn:fail:contract? (lambda () (ssl-set-peer-limits! c #:path-steps -1)))
    (check-exn exn:fail:contract? (lambda () (ssl-set-peer-limits! c #:path-steps 1.5)))
    (check-exn exn:fail:contract? (lambda () (ssl-set-peer-limits! c #:handshake-message-bytes 0)))
    (ssl-seal-context! c)
    (check-exn exn:fail? (lambda () (ssl-set-peer-limits! c #:path-steps 10)))))
