#lang racket/base
(require rackunit
         racket/port
         racket/file
         racket/tcp
         racket/runtime-path
         openssl
         openssl/private/rktcrypto-verify
         openssl/private/rktcrypto-x509
         openssl/private/rktcrypto-macos-trust)

;; macOS: `(macosx-keychain #f)`, the default verify source, hands chains
;; that the loaded roots do not validate to the system's trust evaluation,
;; so that what the system distrusts (blocked or revoked CAs, "Never Trust"
;; settings) is rejected -- racket/racket#5643, where only the system's
;; root list was used. A chain is accepted if the loaded roots or the
;; system accept it; explicitly distrusted certificates are rejected
;; either way. The network checks are skipped without a connection.

(define-runtime-path policy-dir "policy")
(define-runtime-path server-key "server_key.pem")
(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path cacert "cacert.pem")
(define (der name) (car (pem->der-list (call-with-input-file (build-path policy-dir name) port->bytes))))

(define (outcome chain anchors)
  (with-handlers ([exn:fail? exn-message])
    (verify-chain chain anchors #:purpose 'server)
    'ok))

(define (reachable? host)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (define result (make-channel))
    (define t (thread (lambda ()
                        (define-values (i o) (tcp-connect host 443))
                        (close-input-port i) (close-output-port o)
                        (channel-put result #t))))
    (begin0 (sync/timeout 10 result) (kill-thread t))))

(define (secure-connect host [setup void])
  (define ctx (ssl-make-client-context 'auto))
  (ssl-load-default-verify-sources! ctx)
  (ssl-set-verify! ctx #t)
  (ssl-set-verify-hostname! ctx #t)
  (setup ctx)
  (with-handlers ([exn:fail? exn-message])
    (define-values (i o) (ssl-connect host 443 ctx))
    (close-input-port i) (close-output-port o)
    'ok))

(module+ test
  (cond
    [(not macos-trust-available?)
     (printf "system trust evaluation is macOS only; skipped\n")]
    [else
     (check-equal? (ssl-default-verify-sources) '((macosx-keychain #f)))

     ;; ---- offline ----
     (define chain (list (der "leaf-ip.crt") (der "inter-plain.crt")))
     (define root (der "root.crt"))
     ;; the test root is not one the system trusts
     (check-regexp-match #rx"^system trust: " (outcome chain '(system)))
     (define-values (ok? why) (system-trust-evaluate chain))
     (check-false ok?)
     (check-pred string? why)
     ;; a loaded root still counts
     (check-equal? (outcome chain (list 'system root)) 'ok)
     ;; explicit distrust is not overridden by asking the system
     (define distrusted (trust-entry (der "inter-plain.crt") #f '("2.5.29.37.0")))
     (check-regexp-match #rx"rejected by trust settings.*; system trust: "
                         (outcome chain (list 'system root distrusted)))

     ;; through a connection: a local server under the test CA
     (define server-ctx (ssl-make-server-context 'auto))
     (ssl-load-private-key! server-ctx server-key)
     (ssl-load-certificate-chain! server-ctx server-crt)
     (define listener (tcp-listen 0 4 #t "127.0.0.1"))
     (define-values (a port-no b c) (tcp-addresses listener #t))
     (thread (lambda ()
               (let loop ()
                 (define-values (ti to) (tcp-accept listener))
                 (thread (lambda ()
                           (with-handlers ([exn:fail? (lambda (e) (close-input-port ti) (close-output-port to))])
                             (define-values (in out)
                               (ports->ssl-ports ti to #:mode 'accept #:context server-ctx #:close-original? #t))
                             (write-bytes #"hello\n" out)
                             (close-output-port out) (close-input-port in))))
                 (loop))))
     (define (local-connect setup)
       (define ctx (ssl-make-client-context 'auto))
       (setup ctx)
       (ssl-set-verify! ctx #t)
       (ssl-set-verify-hostname! ctx #t)
       (define-values (ti to) (tcp-connect "127.0.0.1" port-no))
       (with-handlers ([exn:fail? (lambda (e) (close-input-port ti) (close-output-port to) (exn-message e))])
         (define-values (in out)
           (ports->ssl-ports ti to #:mode 'connect #:context ctx #:hostname "server.example.com"
                             #:close-original? #t))
         (begin0 (read-line in) (close-input-port in) (close-output-port out))))
     (check-regexp-match #rx"system trust"
                         (local-connect (lambda (c) (ssl-load-verify-source! c '(macosx-keychain #f)))))
     (check-equal? (local-connect (lambda (c)
                                    (ssl-load-verify-source! c '(macosx-keychain #f))
                                    (ssl-load-verify-source! c '(macosx-keychain #f))
                                    (ssl-load-verify-root-certificates! c cacert)))
                   "hello")

     ;; ---- network ----
     (cond
       [(not (reachable? "example.com"))
        (printf "no network; network checks skipped\n")]
       [else
        (check-equal? (secure-connect "example.com") 'ok)
        ;; the path-validation result of a peer that the system trusts ends at
        ;; the root of the chain the system built
        (let ([ctx (ssl-make-client-context 'auto)])
          (ssl-load-default-verify-sources! ctx)
          (ssl-set-verify! ctx #t)
          (define-values (i o) (ssl-connect "example.com" 443 ctx))
          (define r (ssl-peer-verify-result i))
          (check-true (ssl-peer-verified? i))
          (check-true (path-result-valid? r))
          (check-equal? (path-anchor-kind (path-result-anchor r)) 'root)
          (close-input-port i) (close-output-port o))
        (check-regexp-match #rx"system trust" (secure-connect "untrusted-root.badssl.com"))
        ;; an intermediate the system blocks (racket/racket#5643); the site
        ;; exists to demonstrate the incident and may go away
        (when (reachable? "dv-g3b-emudhra.we-have-a-problem.com")
          (check-regexp-match #rx"system trust" (secure-connect "dv-g3b-emudhra.we-have-a-problem.com")))
        ;; explicit distrust of the server's intermediate, which the system
        ;; trusts; the chain comes from a handshake that does not verify
        (define st (ssl-connect/staged "example.com" 443 (ssl-make-client-context 'auto)))
        (define presented (ssl-staged-peer-certificates st))
        (ssl-staged-abort! st)
        (define-values (sys-ok? sys-chain) (system-trust-evaluate presented))
        (check-true sys-ok?)
        (check-true (>= (length sys-chain) 2))
        (define inter-file (make-temporary-file))
        (call-with-output-file inter-file #:exists 'truncate
          (lambda (o) (write-bytes (der->pem (cadr sys-chain)) o)))
        (check-regexp-match #rx"rejected by trust settings"
                            (secure-connect "example.com"
                                            (lambda (c) (ssl-load-distrusted-certificates! c inter-file))))
        (delete-file inter-file)])]))

(define (der->pem d)
  (bytes-append #"-----BEGIN CERTIFICATE-----\n"
                ((dynamic-require 'net/base64 'base64-encode) d #"\n")
                #"-----END CERTIFICATE-----\n"))
