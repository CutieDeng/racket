#lang racket/base
;; Interop with OpenSSL's QUIC (3.5 and later), run only when PLT_QUIC_INTEROP is set; OpenSSL from
;; OPENSSL_PREFIX (default /opt/homebrew/opt/openssl@3.6, or /usr when that is missing):
;;  - our client against ossl-server.c (OpenSSL's QUIC server API, compiled here): stream echo,
;;    several streams, a key update started by us, no migration when the server disables it;
;;  - `openssl s_client -quic` against our server: a line echoed, also with Retry.
;; usage: PLT_QUIC_INTEROP=1 racket openssl.rkt

(require racket/port
         racket/file
         racket/runtime-path
         racket/system
         openssl/rkttls
         net/quic/udp/util/interface
         net/quic/udp/component/ffi
         net/quic/crypto/component/rktcrypto
         net/quic/tls/util/interface
         net/quic/tls/component/rkttls
         net/quic/conn/util/conn
         net/quic/endpoint/component/endpoint)

(define-runtime-path here ".")
(define certs (build-path here 'up "certs"))
(define (cert f) (path->string (build-path certs f)))

(define prefix
  (or (getenv "OPENSSL_PREFIX")
      (if (directory-exists? "/opt/homebrew/opt/openssl@3.6") "/opt/homebrew/opt/openssl@3.6" "/usr")))
(define openssl (path->string (build-path prefix "bin" "openssl")))

(define passed 0)
(define failed 0)
(define (check what ok? [detail ""])
  (cond [ok? (set! passed (add1 passed)) (printf "  ok   ~a\n" what)]
        [else (set! failed (add1 failed)) (printf "  FAIL ~a ~a\n" what detail)]))

(define-syntax-rule (guard what body ...)
  (with-handlers ([exn:fail? (lambda (e) (check what #f (exn-message e)))]) body ...))

(define udp (make-ffi-quic-udp))
(define crypto (make-rktcrypto-quic-crypto))

;; ---- our client, OpenSSL's server

(define (with-ossl-server port proc)
  (define dir (make-temporary-directory))
  (define exe (path->string (build-path dir "ossl-server")))
  (unless (system* (find-executable-path "cc") (path->string (build-path here "ossl-server.c"))
                   (format "-I~a/include" prefix) (format "-L~a/lib" prefix) "-lssl" "-lcrypto" "-o" exe)
    (error 'interop "cannot build ossl-server.c against ~a" prefix))
  (define-values (sp out in err)
    (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
      (putenv "DYLD_LIBRARY_PATH" (format "~a/lib" prefix))
      (putenv "LD_LIBRARY_PATH" (format "~a/lib" prefix))
      (subprocess #f #f #f exe (number->string port) (cert "server.crt") (cert "server.key"))))
  (close-output-port in)
  (define log (open-output-bytes))
  (define drain (thread (lambda () (copy-port err log))))
  (sleep 0.5)
  (dynamic-wind
   void
   (lambda () (proc))
   (lambda ()
     (subprocess-kill sp #t)
     (thread-wait drain)
     (close-input-port out) (close-input-port err)
     (printf "  (ossl-server: ~a)\n" (regexp-replace* #rx"\n" (bytes->string/utf-8 (get-output-bytes log) #\?) "; "))
     (delete-directory/files dir))))

(define (echo qc data)
  (define-values (in o) (quic-connection-open-stream qc))
  (define w (thread (lambda () (write-bytes data o) (close-output-port o))))
  (begin0 (port->bytes in) (thread-wait w)))

(define (client-against-openssl)
  (printf "our client, OpenSSL's server\n")
  (with-ossl-server
   24501
   (lambda ()
     (define ep (make-quic-endpoint #:udp udp #:crypto crypto
                                    #:tls (make-rkttls-quic-tls (rkttls-client-context #:trust (list (cert "ca.crt")) #:alpn '("h3")))))
     (guard "handshake"
       (define qc (quic-connect ep "127.0.0.1" 24501 #:server-name "localhost" #:timeout 5))
       (define info (quic-connection-tls-info qc))
       (check (format "handshake (~a, ~a)" (tls-info-group info) (tls-info-suite info)) (equal? (tls-info-alpn info) "h3"))
       (define big (make-bytes 300000 66))
       (check "300 KB echoed" (equal? (echo qc big) big))
       (check "five more streams" (for/and ([i 5]) (equal? (echo qc (make-bytes (* 1000 (add1 i)) i)) (make-bytes (* 1000 (add1 i)) i))))
       (quic-endpoint-call ep #:connection qc (lambda () (conn-update-keys! (quic-connection-engine qc))))
       (check "echo after our key update" (equal? (echo qc #"new keys") #"new keys"))
       (check "the server answered the update"
              (= 1 (quic-endpoint-call ep (lambda () (conn-key-phase (quic-connection-engine qc))))))
       ;; OpenSSL's server (3.6) sends disable_active_migration: the client must not move (RFC 9000 9)
       (check "no migration where the server disabled it"
              (with-handlers ([exn:fail:contract? (lambda (e) (regexp-match? #rx"disabled active migration" (exn-message e)))])
                (quic-connection-migrate qc)
                (equal? (echo qc #"moved") #"moved")))
       (quic-connection-close qc))
     (sleep 0.2)
     (quic-endpoint-close ep))))

;; ---- OpenSSL's client, our server

(define (s-client port)
  (define-values (sp out in err)
    (subprocess #f #f #f openssl "s_client" "-quic" "-alpn" "h3" "-connect" (format "127.0.0.1:~a" port)
                "-servername" "localhost" "-CAfile" (cert "ca.crt") "-quiet"))
  (write-bytes #"hello from openssl\n" in)
  (flush-output in)
  (define got (make-channel))
  (thread (lambda () (channel-put got (read-line out))))
  (define line (sync/timeout 10 got))
  (close-output-port in)
  (subprocess-kill sp #t)
  (close-input-port out) (close-input-port err)
  line)

(define (openssl-against-server #:retry? retry? port)
  (printf "OpenSSL's client, our server~a\n" (if retry? ", with Retry" ""))
  (define ep (make-quic-endpoint #:udp udp #:crypto crypto #:server? #t #:retry? retry? #:ip (bytes 127 0 0 1) #:port port
                                 #:tls (make-rkttls-quic-tls (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("h3")))))
  (thread (lambda ()
            (define qc (quic-accept ep))
            (define-values (in out) (quic-connection-accept-stream qc))
            (define line (read-line in))
            (write-string (format "echo: ~a\n" line) out)
            (close-output-port out)))
  (guard "s_client"
    (check "s_client gets the echo" (equal? (s-client port) "echo: hello from openssl")))
  (quic-endpoint-close ep))

(cond
  [(not (getenv "PLT_QUIC_INTEROP")) (printf "openssl interop: skipped (set PLT_QUIC_INTEROP=1)\n")]
  [(not (and ffi-udp-available? (file-exists? openssl))) (printf "openssl interop: skipped (no UDP functions or no ~a)\n" openssl)]
  [else
   (printf "~a\n" (with-output-to-string (lambda () (system* openssl "version"))))
   (client-against-openssl)
   (openssl-against-server #:retry? #f 24502)
   (openssl-against-server #:retry? #t 24503)
   (printf "openssl interop: ~a passed, ~a failed\n" passed failed)
   (unless (zero? failed) (exit 1))])
