#lang racket
;; A2 (1.2): TLS 1.2 SessionTicket resumption (RFC 5077) end to end, our client
;; (1.2-only) <-> our server, over in-memory pipes on SHARED contexts so the
;; server ticket store and the client ticket cache persist across connections.
;; The second connection resumes: in an abbreviated handshake the server sends
;; no Certificate. The proof is read off the wire: the plaintext handshake
;; messages the server sends before its ChangeCipherSpec. (The resumed client
;; port still reports the server's identity: since b0b3ff1e75 a resumed session
;; carries the originally verified chain, as with libssl.)
(require openssl
         (only-in "../../../collects/openssl/private/rktcrypto-x509-build.rkt"
                  create-self-signed-certificate ec-private-key->pkcs8-pem)
         net/base64)

;; Handshake message types in the server's plaintext flight, i.e. before its
;; ChangeCipherSpec: a full TLS 1.2 handshake has Certificate (11); an
;; abbreviated one is ServerHello, [NewSessionTicket], then CCS.
(define (server-plaintext-hs-types wire)
  (define hs   ; handshake record bodies up to the first ChangeCipherSpec, joined
    (let loop ([i 0] [acc #""])
      (if (> (+ i 5) (bytes-length wire))
          acc
          (let* ([type (bytes-ref wire i)]
                 [len (+ (* 256 (bytes-ref wire (+ i 3))) (bytes-ref wire (+ i 4)))]
                 [body (subbytes wire (+ i 5) (min (bytes-length wire) (+ i 5 len)))])
            (cond [(= type 20) acc]
                  [(= type 22) (loop (+ i 5 len) (bytes-append acc body))]
                  [else (loop (+ i 5 len) acc)])))))
  (let loop ([j 0] [acc '()])
    (if (> (+ j 4) (bytes-length hs))
        (reverse acc)
        (loop (+ j 4 (+ (* 65536 (bytes-ref hs (+ j 1))) (* 256 (bytes-ref hs (+ j 2))) (bytes-ref hs (+ j 3))))
              (cons (bytes-ref hs j) acc)))))

(define fails 0)
(define (check! name ok?) (printf "  ~a ~a\n" (if ok? "ok:" "FAIL:") name) (unless ok? (set! fails (add1 fails))))

(define-values (cert-der key) (create-self-signed-certificate #:common-name "t12.test"))
(define cert-pem (make-temporary-file "t12c~a.pem"))
(define key-pem  (make-temporary-file "t12k~a.pem"))
(void (call-with-output-file cert-pem #:exists 'replace
        (lambda (o) (fprintf o "-----BEGIN CERTIFICATE-----\n") (write-bytes (base64-encode cert-der #"\n") o)
                    (fprintf o "-----END CERTIFICATE-----\n"))))
(void (call-with-output-file key-pem #:exists 'replace (lambda (o) (write-string (ec-private-key->pkcs8-pem key) o))))

(define server-ctx (ssl-make-server-context 'tls12))
(ssl-load-certificate-chain! server-ctx cert-pem)
(ssl-load-private-key! server-ctx key-pem)
(define client-ctx (ssl-make-client-context 'tls12))   ; 1.2-only -> no 1.3 offer

;; one connection on the shared contexts; returns the server outcome, the data,
;; the client input port and the server's plaintext handshake message types
(define (one-connection)
  (define-values (c->s-in c->s-out) (make-pipe))
  (define-values (s->c-in s->c-out) (make-pipe))      ; what the client reads
  (define-values (tap-in tap-out) (make-pipe))        ; what the server writes
  (define wire (open-output-bytes))
  (thread (lambda () (copy-port tap-in s->c-out wire)))
  (define done (make-channel))
  (thread (lambda ()
            (with-handlers ([(lambda (_) #t) (lambda (e) (channel-put done (cons 'err e)))])
              (define-values (si so) (ports->ssl-ports c->s-in tap-out #:mode 'accept #:context server-ctx))
              (write-bytes #"DATA" so) (flush-output so)
              (channel-put done 'ok))))
  (define-values (ci co) (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context client-ctx #:hostname "t12.test"))
  (define got (read-bytes 4 ci))
  (values (sync/timeout 10 done) got ci (server-plaintext-hs-types (get-output-bytes wire))))

(printf "A2 TLS 1.2 SessionTicket resumption (loopback):\n")

(define-values (s1 d1 ci1 hs1) (one-connection))
(check! "conn 1 full handshake + data" (and (eq? s1 'ok) (equal? d1 #"DATA")))
(check! "conn 1 presents the server certificate" (regexp-match? #rx#"CN=t12.test" (or (ssl-peer-subject-name ci1) #"")))
(check! "conn 1 is a full handshake (server sent Certificate)" (memv 11 hs1))

(define-values (s2 d2 ci2 hs2) (one-connection))
(check! "conn 2 resumed handshake + data" (and (eq? s2 'ok) (equal? d2 #"DATA")))
(check! "conn 2 is abbreviated (server sent ServerHello, no Certificate)"
        (and (memv 2 hs2) (not (memv 11 hs2))))
(check! "conn 2 reports the server identity from the cached session"
        (regexp-match? #rx#"CN=t12.test" (or (ssl-peer-subject-name ci2) #"")))
(check! "conn 2 carries conn 1's chain and path-validation result object"
        (and (pair? (ssl-peer-certificate-chain ci2))
             (equal? (ssl-peer-certificate-chain ci1) (ssl-peer-certificate-chain ci2))
             (ssl-peer-verify-result ci1)
             (eq? (ssl-peer-verify-result ci1) (ssl-peer-verify-result ci2))))

(delete-file cert-pem) (delete-file key-pem)
(printf (if (zero? fails) "tls12-resume: 0 failure(s)\n" (format "tls12-resume: ~a FAILURE(S)\n" fails)))
(exit (if (zero? fails) 0 1))
