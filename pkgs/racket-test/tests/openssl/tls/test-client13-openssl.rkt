#lang racket/base

;; The TLS 1.3 client machine against OpenSSL 3's s_server over TCP: a plain
;; handshake with ALPN and SNI, reversed-echo traffic, session tickets and
;; resumption, HelloRetryRequest (the server insists on P-384), the
;; ChaCha20 suite, KeyUpdate, a required client certificate (sent, and
;; missing), and a TLS 1.2-only server (negotiated down to 1.2). Skipped
;; when no OpenSSL 3 binary is found.

(require rackunit
         racket/file
         racket/runtime-path
         racket/tcp
         racket/port
         racket/string
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/rktcrypto-x509)

(define-runtime-path fixtures "..")
(define (fixture-path n) (path->string (build-path fixtures n)))
(define server-ders (pem->der-list (file->bytes (build-path fixtures "server_crt.pem"))))
(define client-ders (pem->der-list (file->bytes (build-path fixtures "client_crt.pem"))))
(define client-key (pem->private-key (file->bytes (build-path fixtures "client_key.pem"))))

(define openssl
  (for/first ([p (append (list "/opt/homebrew/opt/openssl@3/bin/openssl" "/usr/local/opt/openssl@3/bin/openssl")
                         (let ([f (find-executable-path "openssl")]) (if f (list (path->string f)) '())))]
              #:when (and (file-exists? p)
                          (regexp-match? #rx"^OpenSSL 3"
                                         (with-output-to-string (lambda () (system* p "version"))))))
    p))
(require racket/system)

(define (start-s_server . args)
  (define-values (sp out in err)
    (apply subprocess #f #f #f openssl "s_server" "-accept" "127.0.0.1:0"
           "-cert" (fixture-path "server_crt.pem") "-key" (fixture-path "server_key.pem") "-rev" args))
  (define port
    (let loop ([n 0])
      (define line (read-line out))
      (cond
        [(eof-object? line) (error 'start-s_server "s_server exited: ~a" (port->string err))]
        [(regexp-match #rx"^ACCEPT [^:]*:([0-9]+)" line) => (lambda (m) (string->number (cadr m)))]
        [(> n 50) (error 'start-s_server "no ACCEPT line")]
        [else (loop (add1 n))])))
  (thread (lambda () (copy-port out (open-output-nowhere))))   ; keep the pipes drained
  (thread (lambda () (copy-port err (open-output-nowhere))))
  (values sp port in))
(define (stop-s_server sp) (subprocess-kill sp #t) (subprocess-wait sp))

;; ---- driver over TCP; records the states the machine passes through ----
(struct driver (box in out states) #:mutable)
(define (connect-driver port cfg)
  (define-values (in out) (tcp-connect "127.0.0.1" port))
  (define d (driver (box (make-tls-client cfg)) in out '()))
  (step! d (tls-input-bytes #""))
  d)
(define (driver-m d) (unbox (driver-box d)))
(define (step! d input)
  (define-values (m out evs) (tls-step (driver-m d) input))
  (set-box! (driver-box d) m)
  (set-driver-states! d (cons (machine-state m) (driver-states d)))
  (write-bytes out (driver-out d))
  (flush-output (driver-out d))
  evs)
(define (run-until! d stop?)
  (let loop ([acc '()])
    (cond
      [(stop? (driver-m d) acc) acc]
      [else
       (define buf (make-bytes 4096))
       (define got (sync/timeout 10 (read-bytes-avail!-evt buf (driver-in d))))
       (unless got (error 'run-until! "no data for 10 s; events so far: ~a" acc))
       (when (eof-object? got) (error 'run-until! "transport EOF; events so far: ~a" acc))
       (loop (append acc (step! d (tls-input-bytes (subbytes buf 0 got)))))])))
(define (phase? p) (lambda (m acc) (eq? (machine-phase m) p)))
(define (event? pred) (lambda (m acc) (ormap pred acc)))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (app-bytes evs) (apply bytes-append (map tls-app-data-bytes (filter tls-app-data? evs))))
(define (finish! d)
  (step! d (tls-input-close))
  (close-output-port (driver-out d))
  (close-input-port (driver-in d)))

;; a handshake with `cfg`, accepted; -> (values driver identity established)
(define (handshake port cfg)
  (define d (connect-driver port cfg))
  (define evs (run-until! d (phase? 'awaiting-decision)))
  (define id (find-event tls-peer-identity? evs))
  ;; on 1.3 the accept opens at once; on 1.2 the client opens after the
  ;; server's Finished, so run on until established
  (define a (step! d (tls-input-decide (tls-accept #t))))
  (define est (or (find-event tls-established? a)
                  (find-event tls-established? (run-until! d (lambda (m acc) (ormap tls-established? acc))))))
  (values d id est))
;; send a line, get it back reversed
(define (check-echo d text)
  (step! d (tls-input-send (bytes-append text #"\n")))
  (define evs (run-until! d (lambda (m acc) (regexp-match? #rx#"\n$" (app-bytes acc)))))
  (check-equal? (app-bytes evs) (bytes-append (list->bytes (reverse (bytes->list text))) #"\n"))
  evs)

(cond
  [(not openssl) (eprintf "test-client13-openssl: no OpenSSL 3 binary found, skipped\n")]
  [else
   ;; ---- plain, ALPN, tickets, resumption, KeyUpdate ----
   (let-values ([(sp port in) (start-s_server "-alpn" "h2,http/1.1" "-num_tickets" "2")])
     (define cfg (make-tls-config #:server-name "localhost" #:alpn (list #"http/1.1" #"h2")))
     (define-values (d id est) (handshake port cfg))
     (check-equal? (tls-peer-identity-peer-certs id) server-ders)
     (check-false (tls-peer-identity-resumed? id))
     (check-equal? (tls-established-version est) 'tls13)
     (check-equal? (tls-established-suite est) #x1301)
     (check-equal? (tls-established-alpn est) #"h2")         ; s_server selects by its own preference
     (define evs (check-echo d #"hello openssl"))
     (define tickets (filter tls-session-ticket? evs))
     (check-equal? (length tickets) 2)
     ;; KeyUpdate both ways
     (step! d (tls-input-key-update #t))
     (define evs2 (check-echo d #"after key update"))
     (check-true (and (find-event tls-key-updated? evs2) #t))
     (finish! d)
     ;; resumption with the first ticket
     (define session (tls-session-ticket-session (car tickets)))
     (check-equal? (tls-session13-peer-certs session) server-ders)
     (define-values (d2 id2 est2) (handshake port (make-tls-config #:server-name "localhost" #:alpn (list #"http/1.1" #"h2") #:session session)))
     (check-true (tls-peer-identity-resumed? id2))
     (check-equal? (tls-peer-identity-peer-certs id2) server-ders)
     (check-true (tls-established-resumed? est2))
     (check-equal? (tls-established-alpn est2) #"h2")
     (check-echo d2 #"resumed")
     (finish! d2)
     (stop-s_server sp))

   ;; ---- HelloRetryRequest: the server accepts only P-384 ----
   (let-values ([(sp port in) (start-s_server "-groups" "P-384")])
     (define-values (d id est) (handshake port (make-tls-config #:server-name "localhost")))
     (check-true (and (memq 'wait-server-hello-2 (driver-states d)) #t))
     (check-equal? (tls-established-suite est) #x1301)
     (check-echo d #"after hrr")
     (finish! d)
     ;; with a cookie as well
     (define-values (d2 id2 est2) (handshake port (make-tls-config #:server-name "localhost" #:groups (list GROUP-X25519 GROUP-P384))))
     (check-true (and (memq 'wait-server-hello-2 (driver-states d2)) #t))
     (check-echo d2 #"again")
     (finish! d2)
     (stop-s_server sp))

   ;; ---- ChaCha20-Poly1305, AES-256 ----
   (let-values ([(sp port in) (start-s_server "-ciphersuites" "TLS_CHACHA20_POLY1305_SHA256")])
     (define-values (d id est) (handshake port (make-tls-config #:server-name "localhost")))
     (check-equal? (tls-established-suite est) #x1303)
     (check-echo d #"chacha")
     (finish! d)
     (stop-s_server sp))
   (let-values ([(sp port in) (start-s_server "-ciphersuites" "TLS_AES_256_GCM_SHA384")])
     (define-values (d id est) (handshake port (make-tls-config #:server-name "localhost")))
     (check-equal? (tls-established-suite est) #x1302)
     (check-equal? (tls-binding-alg (tls-established-binding est)) 3)   ; SHA-384
     (check-echo d #"aes256")
     (finish! d)
     (stop-s_server sp))

   ;; ---- client certificate required ----
   (let-values ([(sp port in) (start-s_server "-Verify" "1" "-CAfile" (fixture-path "cacert.pem"))])
     (define-values (d id est) (handshake port (make-tls-config #:server-name "localhost" #:identity (cons client-ders client-key))))
     (check-echo d #"authenticated")
     (finish! d)
     ;; without an identity the server rejects after our empty Certificate
     (define d2 (connect-driver port (make-tls-config #:server-name "localhost")))
     (run-until! d2 (phase? 'awaiting-decision))
     (step! d2 (tls-input-decide (tls-accept #t)))
     (define evs (run-until! d2 (phase? 'closed)))
     (define f (find-event tls-fatal? evs))
     (check-true (tls-fatal? f))
     (check-false (tls-fatal-sent? f))
     (check-equal? (tls-fatal-alert f) ALERT-CERTIFICATE-REQUIRED)
     (close-output-port (driver-out d2)) (close-input-port (driver-in d2))
     (stop-s_server sp))

   ;; ---- a TLS 1.2-only server: the combined ClientHello negotiates 1.2 ----
   (let-values ([(sp port in) (start-s_server "-tls1_2" "-alpn" "h2")])
     (define-values (d id est) (handshake port (make-tls-config #:server-name "localhost" #:alpn (list #"h2"))))
     (check-equal? (tls-peer-identity-version id) 'tls12)
     (check-equal? (tls-established-version est) 'tls12)
     (check-equal? (tls-established-alpn est) #"h2")
     (check-echo d #"over tls 1.2")
     (finish! d)
     (stop-s_server sp))])
