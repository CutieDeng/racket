#lang racket/base
(require rackunit
         racket/port
         racket/runtime-path
         openssl/private/rktcrypto-verify
         openssl/private/rktcrypto-x509)

;; Certification-path policy (RFC 5280 section 6, as libssl's verifier
;; applies it for TLS peers): path length constraints, keyUsage of
;; issuers and end entities, extendedKeyUsage per purpose, name
;; constraints, unknown critical extensions; plus path building from an
;; unordered chain with an extra certificate, and IP-address SANs. The
;; certificates come from generate-policy-certs.sh.

(define-runtime-path policy-dir "policy")
(define (der name)
  (car (pem->der-list (call-with-input-file (build-path policy-dir name) port->bytes))))
(define root (der "root.crt"))

(define (verifies? chain #:purpose [purpose 'server] #:anchors [anchors (list root)])
  (with-handlers ([exn:fail? (lambda (e) (exn-message e))])
    (verify-chain chain anchors #:purpose purpose)
    #t))

(module+ test
  ;; a well-formed chain
  (check-true (verifies? (list (der "leaf-ip.crt") (der "inter-plain.crt"))))
  ;; the same chain presented out of order and with an unrelated extra certificate
  (check-true (verifies? (list (der "leaf-ip.crt") (der "inter-noku.crt") (der "inter-plain.crt"))))
  ;; the root included in the chain
  (check-true (verifies? (list (der "leaf-ip.crt") (der "inter-plain.crt") root)))
  ;; path length constraint violated (pathlen:0 CA with a CA below it)
  (check-regexp-match #rx"path length"
                      (verifies? (list (der "leaf-p0.crt") (der "inter-p0-sub.crt") (der "inter-p0.crt"))))
  ;; issuer whose keyUsage lacks keyCertSign
  (check-regexp-match #rx"keyUsage"
                      (verifies? (list (der "leaf-noku.crt") (der "inter-noku.crt"))))
  ;; extendedKeyUsage: clientAuth-only certificate as a server, fine as a client
  (check-regexp-match #rx"extendedKeyUsage" (verifies? (list (der "leaf-clientauth.crt")) #:purpose 'server))
  (check-true (verifies? (list (der "leaf-clientauth.crt")) #:purpose 'client))
  ;; name constraints
  (check-true (verifies? (list (der "leaf-nc-ok.crt") (der "inter-nc.crt"))))
  (check-regexp-match #rx"permitted names"
                      (verifies? (list (der "leaf-nc-bad.crt") (der "inter-nc.crt"))))
  ;; unknown critical extension
  (check-regexp-match #rx"critical extension" (verifies? (list (der "leaf-critical.crt"))))
  ;; untrusted: no anchor
  (check-regexp-match #rx"no trusted anchor" (verifies? (list (der "leaf-ip.crt")) #:anchors '()))
  ;; self-issued intermediate (key rollover) under a pathlen:1 root: not counted
  (check-true (verifies? (list (der "leaf-si.crt") (der "inter-si2.crt") (der "inter-si.crt"))
                         #:anchors (list (der "root-p1.crt"))))
  ;; X.509 v1 self-signed root as the anchor
  (check-true (verifies? (list (der "leaf-v1.crt")) #:anchors (list (der "root-v1.crt"))))
  ;; a self-signed end entity pinned as its own anchor
  (check-true (verifies? (list (der "selfsigned.crt")) #:anchors (list (der "selfsigned.crt"))))
  ;; anyExtendedKeyUsage does not satisfy serverAuth (as libssl)
  (check-regexp-match #rx"extendedKeyUsage"
                      (verifies? (list (der "leaf-anyeku.crt") (der "inter-anyeku.crt"))))
  ;; name constraints reach a CN used as the host name (no SAN), whatever it looks like
  (check-regexp-match #rx"permitted names"
                      (verifies? (list (der "leaf-nc-cn.crt") (der "inter-nc.crt"))))
  ;; rfc822Name constraint: exact host unless the base starts with a dot
  (check-true (verifies? (list (der "leaf-nc-email-ok.crt") (der "inter-nc-email.crt")) #:purpose #f))
  (check-regexp-match #rx"permitted names"
                      (verifies? (list (der "leaf-nc-email-bad.crt") (der "inter-nc-email.crt")) #:purpose #f))
  ;; a critical inhibitAnyPolicy is understood (ignored: no policy processing)
  (check-true (verifies? (list (der "leaf-iap.crt") (der "inter-iap.crt"))))
  ;; an unparsable anchor is skipped, not fatal
  (check-true (verifies? (list (der "leaf-ip.crt") (der "inter-plain.crt")) #:anchors (list #"\0\0\0" root)))
  ;; wildcard: "*.test" is too broad to match anything; "*.example.test" matches one label
  (define leaf-wild (parse-certificate (der "leaf-wild.crt")))
  (check-exn exn:fail? (lambda () (check-hostname leaf-wild "evil.test")))
  (check-not-exn (lambda () (check-hostname leaf-wild "a.example.test")))
  (check-exn exn:fail? (lambda () (check-hostname leaf-wild "a.b.example.test")))
  ;; IP-address SANs
  (define leaf-ip (parse-certificate (der "leaf-ip.crt")))
  (check-not-exn (lambda () (check-hostname leaf-ip "127.0.0.1")))
  (check-not-exn (lambda () (check-hostname leaf-ip "::1")))
  (check-not-exn (lambda () (check-hostname leaf-ip "leaf-ip.example.test")))
  (check-exn exn:fail? (lambda () (check-hostname leaf-ip "127.0.0.2")))
  (check-exn exn:fail? (lambda () (check-hostname leaf-ip "other.example.test")))

  ;; ---- paths and findings without a verdict (chain-paths / path-findings) ----
  (define leaf (der "leaf-ip.crt"))
  (define inter (der "inter-plain.crt"))
  (define (paths chain anchors #:purpose [purpose 'server] #:limit [limit 16])
    (define-values (ps failure truncated?) (chain-paths chain anchors #:purpose purpose #:limit limit))
    ps)
  (define (failure-code chain anchors)
    (define-values (ps failure truncated?) (chain-paths chain anchors #:purpose 'server))
    (and failure (finding-code failure)))
  (define (codes path anchors #:purpose [purpose 'server])
    (for/list ([f (in-list (path-findings path anchors #:purpose purpose))])
      (list (finding-code f) (finding-index f))))
  ;; one path, also from an unordered chain with an unrelated certificate
  (check-equal? (paths (list leaf inter) (list root)) (list (list leaf inter root)))
  (check-equal? (paths (list leaf (der "inter-noku.crt") inter) (list root)) (list (list leaf inter root)))
  ;; with the intermediate also loaded: it is not self-signed, so it does not
  ;; end a path (libssl without partial chains); the path goes on to the root,
  ;; once (the loaded and the presented copy are one certificate)
  (check-equal? (paths (list leaf inter) (list root inter)) (list (list leaf inter root)))
  (check-equal? (paths (list leaf inter) (list root inter) #:limit 1) (list (list leaf inter root)))
  (check-equal? (paths (list leaf) (list root inter)) (list (list leaf inter root)))
  (check-equal? (paths (list leaf inter) (list inter)) '())
  (check-equal? (failure-code (list leaf inter) (list inter)) 'unknown-issuer)
  (check-regexp-match #rx"no trusted anchor for issuer"
                      (verifies? (list leaf inter) #:anchors (list inter)))
  ;; trust settings that name the purpose do end a path there: the shorter
  ;; path first, as verify-chain uses it
  (let ([trusted-inter (trust-entry inter '("1.3.6.1.5.5.7.3.1") #f)])
    (check-equal? (paths (list leaf inter) (list root trusted-inter))
                  (list (list leaf inter) (list leaf inter root)))
    (check-equal? (paths (list leaf inter) (list trusted-inter)) (list (list leaf inter)))
    (check-true (verifies? (list leaf inter) #:anchors (list trusted-inter)))
    ;; ... for that purpose only
    (check-equal? (paths (list leaf inter) (list trusted-inter) #:purpose 'client) '()))
  ;; a CA-issued leaf loaded as its own anchor is not a complete path, with
  ;; trust settings that name the purpose either (`openssl verify -CAfile
  ;; leaf-t-server.pem leaf.crt`: unable to get local issuer certificate)
  (check-equal? (paths (list leaf inter) (list leaf)) '())
  (check-equal? (paths (list leaf inter) (list (trust-entry leaf '("1.3.6.1.5.5.7.3.1") #f))) '())
  (check-equal? (paths (list leaf inter) (list root (trust-entry leaf '("1.3.6.1.5.5.7.3.1") #f)))
                (list (list leaf inter root)))
  ;; a chain that includes its root, and a pinned self-signed certificate:
  ;; each path once
  (check-equal? (paths (list leaf inter root) (list root)) (list (list leaf inter root)))
  (check-equal? (paths (list root) (list root)) (list (list root)))
  (check-equal? (paths (list leaf inter) (list root leaf)) (list (list leaf inter root)))
  ;; no path: the reason verify-chain would give
  (check-equal? (paths (list leaf) (list root)) '())
  (check-equal? (failure-code (list leaf) (list root)) 'unknown-issuer)
  (check-equal? (failure-code (list leaf inter) '()) 'unknown-issuer)
  ;; every problem of a path, not just the first
  (check-equal? (codes (list (der "leaf-clientauth.crt") root) (list root)) '((extended-key-usage 0)))
  (check-equal? (codes (list (der "leaf-clientauth.crt") root) (list root) #:purpose 'client) '())
  (check-equal? (codes (list (der "leaf-noku.crt") (der "inter-noku.crt") root) (list root))
                '((issuer-key-usage 1)))
  (check-equal? (codes (list (der "leaf-p0.crt") (der "inter-p0-sub.crt") (der "inter-p0.crt") root) (list root))
                '((path-length 2)))
  ;; a distrusted intermediate: verify-chain rejects, chain-paths still shows
  ;; the path and path-findings says why
  (define distrust-inter (trust-entry inter #f '("2.5.29.37.0")))
  (check-regexp-match #rx"rejected" (verifies? (list leaf inter) #:anchors (list root distrust-inter)))
  (check-equal? (paths (list leaf inter) (list root distrust-inter)) (list (list leaf inter root)))
  (check-equal? (codes (list leaf inter root) (list root distrust-inter)) '((rejected 1)))
  (check-equal? (codes (list (der "leaf-clientauth.crt") root) (list distrust-inter root))
                '((extended-key-usage 0)))
  ;; bounded work: many copies of the intermediate (each its own candidate)
  (define copies (for/list ([i (in-range 200)]) (bytes-copy inter)))
  (define start (current-inexact-milliseconds))
  (define-values (many many-failure many-truncated?) (chain-paths (cons leaf copies) (list root) #:limit 1000))
  (check-true (< 0 (length many) 64))
  (check-true many-truncated?)
  (check-equal? (finding-code many-failure) 'too-complex)
  (check-true (verifies? (cons leaf copies)))
  (check-true (< (- (current-inexact-milliseconds) start) 5000)))
