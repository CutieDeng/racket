#lang racket/base

;; The TLS 1.3 client machine against hand-built ServerHello /
;; HelloRetryRequest / alert records, its determinism under an injected
;; random source, and the shape of its ClientHello. (Handshakes against a
;; peer are in test-machine13.rkt and test-client13-openssl.rkt.)

(require rackunit
         racket/file
         racket/runtime-path
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/tls/record
         openssl/private/tls/keysched
         openssl/private/rktcrypto-x509
         openssl/private/rktcrypto-verify
         openssl/private/rktcrypto-ffi)

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define ca-ders (pem->der-list (fixture "cacert.pem")))
(define server-ders (pem->der-list (fixture "server_crt.pem")))
(define server-key (pem->private-key (fixture "server_key.pem")))
(define client-ders (pem->der-list (fixture "client_crt.pem")))
(define client-key (pem->private-key (fixture "client_key.pem")))

;; ---- a blocking driver for the client machine ----
(struct driver (box in out) #:mutable)
(define (make-driver m in out) (driver (box m) in out))
(define (driver-m d) (unbox (driver-box d)))
(define (step! d input)
  (define-values (m out evs) (tls-step (driver-m d) input))
  (set-box! (driver-box d) m)
  (write-bytes out (driver-out d))
  (flush-output (driver-out d))
  evs)
;; one transport read (at most `n` bytes) fed to the machine
(define (read-step! d [n 4096])
  (define buf (make-bytes n))
  (define got (read-bytes-avail! buf (driver-in d)))
  (if (eof-object? got) 'eof (step! d (tls-input-bytes (subbytes buf 0 got)))))
;; read and step until `stop?` holds of the machine and the events so far
(define (run-until! d stop? #:read-size [n 4096])
  (let loop ([acc '()])
    (cond
      [(stop? (driver-m d) acc) acc]
      [else
       (define evs (read-step! d n))
       (when (eq? evs 'eof) (error 'run-until! "transport EOF; events so far: ~a" acc))
       (loop (append acc evs))])))
(define (phase? p) (lambda (m acc) (eq? (machine-phase m) p)))
(define (event? pred) (lambda (m acc) (ormap pred acc)))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (count-events pred evs) (for/sum ([e (in-list evs)]) (if (pred e) 1 0)))

(define (chain-ok? certs) (with-handlers ([exn:fail? (lambda (e) #f)]) (verify-chain certs ca-ders #:purpose 'server) #t))

;; =====================================================================
;; hand-built server records
;; =====================================================================
(define (fresh-client [cfg (make-tls-config #:server-name "h")])
  (define m (make-tls-client cfg))
  (define-values (m1 out evs) (tls-start m))
  (define ch (decode-client-hello (handshake-body (subbytes out 5))))
  (values m1 ch))
(define (sh-record random suite exts #:sid sid #:version [version VERSION-TLS12])
  (plaintext-record CT-HANDSHAKE (encode-server-hello (server-hello version random sid suite 0 exts))))
(define (alert-of out) (and (>= (bytes-length out) 7) (= (bytes-ref out 0) CT-ALERT) (bytes-ref out 6)))
(let-values ([(m ch) (fresh-client)])
  (define sid (client-hello-session-id ch))
  (define sv (make-ext-supported-versions/server VERSION-TLS13))
  (define share (let ([ks (parse-key-share/client (find-ext (client-hello-extensions ch) EXT-KEY-SHARE))])
                  (make-ext-key-share/server (car (car ks)) (cdr (car ks)))))
  ;; legacy_version
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #x1301 (list sv share) #:sid sid #:version #x0302)))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER)
    (check-equal? (map tls-fatal-alert (filter tls-fatal? evs)) (list ALERT-ILLEGAL-PARAMETER))
    (check-equal? (machine-phase m2) 'closed))
  ;; a suite we did not offer
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #xC02F (list sv share) #:sid sid)))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER))
  ;; session id not echoed
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #x1301 (list sv share) #:sid #"")))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER))
  ;; no key_share
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (make-bytes 32 1) #x1301 (list sv) #:sid sid)))])
    (check-equal? (alert-of out) ALERT-MISSING-EXTENSION))
  ;; TLS 1.2 chosen with the downgrade sentinel
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (sh-record (bytes-append (make-bytes 24 1) DOWNGRADE-TLS12) #xC02F '() #:sid sid)))])
    (check-equal? (alert-of out) ALERT-ILLEGAL-PARAMETER)
    (check-regexp-match #rx"downgrade" (tls-fatal-message (find-event tls-fatal? evs))))
  ;; a peer alert: no answer, closed
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record CT-ALERT (bytes 2 ALERT-HANDSHAKE-FAILURE))))])
    (check-equal? out #"")
    (check-equal? evs (list (tls-fatal ALERT-HANDSHAKE-FAILURE "received handshake_failure" #f)))
    (check-equal? (machine-phase m2) 'closed))
  ;; application data before the handshake
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record CT-APPLICATION-DATA #"x")))])
    (check-equal? (alert-of out) ALERT-UNEXPECTED-MESSAGE))
  ;; a middlebox ChangeCipherSpec is ignored; a record of an unknown type is not
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record CT-CHANGE-CIPHER-SPEC CCS-BODY)))])
    (check-equal? out #"") (check-equal? evs (list (tls-need-input))))
  (let-values ([(m2 out evs) (tls-step m (tls-input-bytes (plaintext-record 99 #"x")))])
    (check-equal? (alert-of out) ALERT-UNEXPECTED-MESSAGE))
  ;; the old value is untouched by all of the above
  (check-equal? (machine-phase m) 'handshake))

;; HelloRetryRequest: a new share for the named group, the cookie echoed,
;; the same session id; a second HRR is refused
(let-values ([(m ch) (fresh-client (make-tls-config #:server-name "h" #:groups (list GROUP-X25519 GROUP-P256)))])
  (define sid (client-hello-session-id ch))
  (define hrr (sh-record HRR-RANDOM #x1302
                         (list (make-ext-supported-versions/server VERSION-TLS13)
                               (make-ext-key-share/hrr GROUP-P256)
                               (make-ext-cookie #"c00kie"))
                         #:sid sid))
  (define-values (m2 out evs) (tls-step m (tls-input-bytes hrr)))
  (check-equal? evs (list (tls-need-input)))
  (check-equal? (machine-state m2) 'wait-server-hello-2)
  (define ch2 (decode-client-hello (handshake-body (subbytes out 5))))
  (check-equal? (client-hello-session-id ch2) sid)
  (check-equal? (client-hello-random ch2) (client-hello-random ch))
  (check-equal? (client-hello-cipher-suites ch2) (client-hello-cipher-suites ch))
  (define shares (parse-key-share/client (find-ext (client-hello-extensions ch2) EXT-KEY-SHARE)))
  (check-equal? (map car shares) (list GROUP-P256))
  (check-equal? (bytes-length (cdr (car shares))) 65)
  (check-equal? (parse-cookie (find-ext (client-hello-extensions ch2) EXT-COOKIE)) #"c00kie")
  ;; the extension order is the original one with the cookie inserted before server_name
  (check-equal? (map ext-type (client-hello-extensions ch2))
                (list EXT-SUPPORTED-VERSIONS EXT-SUPPORTED-GROUPS EXT-EC-POINT-FORMATS EXT-SIGNATURE-ALGORITHMS
                      EXT-KEY-SHARE EXT-EXTENDED-MASTER-SECRET EXT-RENEGOTIATION-INFO EXT-ENCRYPT-THEN-MAC
                      EXT-POST-HANDSHAKE-AUTH EXT-COOKIE EXT-SERVER-NAME EXT-SESSION-TICKET
                      EXT-PSK-KEY-EXCHANGE-MODES))
  (let-values ([(m3 out3 evs3) (tls-step m2 (tls-input-bytes hrr))])
    (check-equal? (alert-of out3) ALERT-UNEXPECTED-MESSAGE))
  ;; a group already supplied, or not offered
  (for ([g (list GROUP-X25519 GROUP-P521)])
    (let-values ([(m3 out3 evs3) (tls-step m (tls-input-bytes (sh-record HRR-RANDOM #x1301 (list (make-ext-supported-versions/server VERSION-TLS13) (make-ext-key-share/hrr g)) #:sid sid)))])
      (check-equal? (alert-of out3) ALERT-ILLEGAL-PARAMETER)))
  ;; an HRR that changes nothing
  (let-values ([(m3 out3 evs3) (tls-step m (tls-input-bytes (sh-record HRR-RANDOM #x1301 (list (make-ext-supported-versions/server VERSION-TLS13)) #:sid sid)))])
    (check-equal? (alert-of out3) ALERT-ILLEGAL-PARAMETER)))

;; =====================================================================
;; determinism: the same injected randomness gives the same ClientHello
;; =====================================================================
(define (counter-random)
  (define i 0)
  (lambda (n) (begin0 (make-bytes n (modulo (+ i 1) 256)) (set! i (add1 i)))))
(let ()
  (define (first-flight) (let-values ([(m out evs) (tls-start (make-tls-client (make-tls-config #:server-name "h" #:alpn (list #"x") #:random-bytes (counter-random))))]) out))
  (check-equal? (first-flight) (first-flight))
  (check-not-equal? (first-flight)
                    (let-values ([(m out evs) (tls-start (make-tls-client (make-tls-config #:server-name "h" #:alpn (list #"x"))))]) out)))
;; the ClientHello's shape
(let-values ([(m ch) (fresh-client (make-tls-config #:server-name "example.com" #:alpn (list #"h2") #:ocsp-request? #t #:ticket12 #""))])
  (check-equal? (client-hello-version ch) VERSION-TLS12)
  (check-equal? (bytes-length (client-hello-session-id ch)) 32)
  (check-equal? (client-hello-cipher-suites ch) (append SUITES13 SUITES12))
  (check-equal? (client-hello-compression ch) (bytes 0))
  (check-equal? (map ext-type (client-hello-extensions ch))
                (list EXT-SUPPORTED-VERSIONS EXT-SUPPORTED-GROUPS EXT-EC-POINT-FORMATS EXT-STATUS-REQUEST EXT-SIGNATURE-ALGORITHMS
                      EXT-KEY-SHARE EXT-EXTENDED-MASTER-SECRET EXT-RENEGOTIATION-INFO EXT-ENCRYPT-THEN-MAC
                      EXT-POST-HANDSHAKE-AUTH EXT-SERVER-NAME EXT-ALPN EXT-SESSION-TICKET
                      EXT-PSK-KEY-EXCHANGE-MODES))
  ;; psk_dhe_ke, also without a PSK: a server sends no ticket to a client
  ;; that does not name a mode (RFC 8446 section 4.2.9)
  (check-equal? (parse-psk-key-exchange-modes (find-ext (client-hello-extensions ch) EXT-PSK-KEY-EXCHANGE-MODES)) (list PSK-DHE-KE))
  (check-equal? (parse-supported-versions/client (find-ext (client-hello-extensions ch) EXT-SUPPORTED-VERSIONS)) (list VERSION-TLS13 VERSION-TLS12))
  (check-equal? (parse-supported-groups (find-ext (client-hello-extensions ch) EXT-SUPPORTED-GROUPS))
                (list GROUP-X25519 GROUP-P256 GROUP-P384 GROUP-P521 GROUP-FFDHE2048 GROUP-FFDHE3072 GROUP-FFDHE4096))
  (check-equal? (parse-server-name (find-ext (client-hello-extensions ch) EXT-SERVER-NAME)) "example.com"))
(let-values ([(m ch) (fresh-client (make-tls-config #:versions '(tls13) #:server-name "h"))])
  (check-equal? (client-hello-cipher-suites ch) SUITES13)
  (check-equal? (parse-supported-versions/client (find-ext (client-hello-extensions ch) EXT-SUPPORTED-VERSIONS)) (list VERSION-TLS13))
  (check-equal? (parse-supported-groups (find-ext (client-hello-extensions ch) EXT-SUPPORTED-GROUPS)) (list GROUP-X25519 GROUP-P256 GROUP-P384 GROUP-P521))
  (check-true (has-ext? (client-hello-extensions ch) EXT-PSK-KEY-EXCHANGE-MODES))
  (check-false (has-ext? (client-hello-extensions ch) EXT-ENCRYPT-THEN-MAC)))
;; it says nothing to a client of TLS 1.2 only
(let-values ([(m ch) (fresh-client (make-tls-config #:versions '(tls12) #:server-name "h"))])
  (check-false (has-ext? (client-hello-extensions ch) EXT-PSK-KEY-EXCHANGE-MODES)))
