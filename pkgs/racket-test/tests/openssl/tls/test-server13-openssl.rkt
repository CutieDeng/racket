#lang racket/base

;; The TLS 1.3 server machine against OpenSSL 3's s_client over TCP: a
;; plain handshake OpenSSL verifies against our CA, with ALPN and a line
;; of traffic; and a client certificate the server requires (OpenSSL
;; completes the chain with the CA). Skipped when no OpenSSL 3 binary is
;; found. In-memory resumption is covered by test-machine13.rkt.

(require rackunit
         racket/file
         racket/runtime-path
         racket/tcp
         racket/port
         racket/string
         racket/system
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/rktcrypto-x509)

(define-runtime-path fixtures "..")
(define (fx n) (path->string (build-path fixtures n)))
(define server-ders (pem->der-list (file->bytes (build-path fixtures "server_crt.pem"))))
(define server-key (pem->private-key (file->bytes (build-path fixtures "server_key.pem"))))
(define client-ders (pem->der-list (file->bytes (build-path fixtures "client_crt.pem"))))
(define ticket-key (make-bytes 32 4))

(define openssl
  (for/first ([p (append (list "/opt/homebrew/opt/openssl@3/bin/openssl" "/usr/local/opt/openssl@3/bin/openssl")
                         (let ([f (find-executable-path "openssl")]) (if f (list (path->string f)) '())))]
              #:when (and (file-exists? p)
                          (regexp-match? #rx"^OpenSSL 3" (with-output-to-string (lambda () (system* p "version"))))))
    p))

(struct driver (box in out) #:mutable)
(define (driver-m d) (unbox (driver-box d)))
(define (step! d input)
  (define-values (m out evs) (tls-step (driver-m d) input))
  (set-box! (driver-box d) m)
  (write-bytes out (driver-out d)) (flush-output (driver-out d))
  evs)
(define (run-until! d stop?)
  (let loop ([acc '()])
    (cond
      [(stop? (driver-m d) acc) acc]
      [else
       (define buf (make-bytes 4096))
       (define got (sync/timeout 10 (read-bytes-avail!-evt buf (driver-in d))))
       (unless got (error 'run-until! "no data for 10 s"))
       (when (eof-object? got) (error 'run-until! "transport EOF"))
       (loop (append acc (step! d (tls-input-bytes (subbytes buf 0 got)))))])))
(define (phase? p) (lambda (m acc) (eq? (machine-phase m) p)))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (app-bytes evs) (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? evs))))

;; accept one TCP connection and drive the server machine to open;
;; -> (list driver identity handshake-events) or (list 'exn message)
(define (serve listener config)
  (with-handlers ([exn:fail? (lambda (e) (list 'exn (exn-message e)))])
    (define-values (in out) (tcp-accept listener))
    (define d (driver (box (make-tls-server config)) in out))
    (step! d (tls-input-bytes #""))
    (define evs (run-until! d (phase? 'awaiting-decision)))
    (define id (find-event tls-peer-identity? evs))
    (define est-evs (step! d (tls-input-decide (tls-accept #t))))
    (list d id (append evs est-evs))))

(define (serve-thread listener config)
  (define done (make-channel))
  (thread (lambda () (channel-put done (serve listener config))))
  done)
(define (listen) (let ([l (tcp-listen 0 4 #t "127.0.0.1")]) (define-values (h p ph pp) (tcp-addresses l #t)) (values l p)))
(define (shutdown sp . ports) (for ([p ports]) (if (output-port? p) (close-output-port p) (close-input-port p)))
  (subprocess-kill sp #t) (subprocess-wait sp))

(cond
  [(not openssl) (eprintf "test-server13-openssl: no OpenSSL 3 binary found, skipped\n")]
  [else
   ;; ---- plain handshake, ALPN, the client's line arrives ----
   (let ()
     (define-values (l port) (listen))
     (define done (serve-thread l (make-tls-config #:identity (cons server-ders server-key)
                                                   #:alpn (list #"h2" #"http/1.1") #:ticket-key ticket-key)))
     (define-values (sp out in err)
       (subprocess #f #f #f openssl "s_client" "-connect" (format "127.0.0.1:~a" port)
                   "-CAfile" (fx "cacert.pem") "-servername" "localhost" "-verify_return_error" "-ign_eof" "-alpn" "h2"))
     (write-bytes #"hello from openssl\n" in) (flush-output in)
     (define res (channel-get done))
     (check-false (eq? (car res) 'exn) (format "server error: ~a" res))
     (define-values (d id est-evs) (apply values res))
     (check-equal? (tls-peer-identity-peer-certs id) '())
     (check-equal? (tls-established-alpn (find-event tls-established? est-evs)) #"h2")
     (define evs (if (regexp-match? #rx#"\n" (app-bytes est-evs)) est-evs
                     (run-until! d (lambda (m acc) (regexp-match? #rx#"\n" (app-bytes acc))))))
     (check-equal? (app-bytes evs) #"hello from openssl\n")
     (step! d (tls-input-send #"server reply\n"))
     (step! d (tls-input-close))
     (shutdown sp in out err))
   ;; ---- a required client certificate ----
   (let ()
     (define-values (l port) (listen))
     (define done (serve-thread l (make-tls-config #:identity (cons server-ders server-key)
                                                   #:ticket-key ticket-key #:client-cert 'require)))
     (define-values (sp out in err)
       (subprocess #f #f #f openssl "s_client" "-connect" (format "127.0.0.1:~a" port)
                   "-CAfile" (fx "cacert.pem") "-servername" "localhost" "-ign_eof"
                   "-cert" (fx "client_crt.pem") "-key" (fx "client_key.pem")))
     (write-bytes #"authenticated\n" in) (flush-output in)
     (define res (channel-get done))
     (check-false (eq? (car res) 'exn) (format "client-cert server error: ~a" res))
     (define-values (d id est-evs) (apply values res))
     (check-equal? (car (tls-peer-identity-peer-certs id)) (car client-ders))   ; leaf; OpenSSL appends the CA
     (define evs (if (regexp-match? #rx#"\n" (app-bytes est-evs)) est-evs
                     (run-until! d (lambda (m acc) (regexp-match? #rx#"\n" (app-bytes acc))))))
     (check-equal? (app-bytes evs) #"authenticated\n")
     (shutdown sp in out err))])
