#lang racket/base

;; The second ClientHello, after a HelloRetryRequest (RFC 8446 section 4.1.2).
;; The server accepts it only when nothing but the key share, the PSK and the
;; padding differs from the first one, and never falls back to TLS 1.2 there;
;; the client sends such a ClientHello, whatever session it offers. In
;; memory, no ports.

(require rackunit
         racket/file
         racket/list
         racket/runtime-path
         openssl/private/tls/machine
         openssl/private/tls/codec
         openssl/private/tls/keysched
         openssl/private/rktcrypto-x509)

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define identity (cons (pem->der-list (fixture "server_crt.pem")) (pem->private-key (fixture "server_key.pem"))))

(define (hello-of out) (decode-client-hello (handshake-body (subbytes out 5))))
(define (hello-record ch)
  (define raw (encode-client-hello ch))
  (bytes-append (bytes CT-HANDSHAKE 3 3) (u16 (bytes-length raw)) raw))
(define (replace-ext exts type body)
  (for/list ([e (in-list exts)]) (if (= (ext-type e) type) (ext type body) e)))
(define (remove-ext exts type) (filter (lambda (e) (not (= (ext-type e) type))) exts))
(define (alerts evs) (map tls-fatal-alert (filter tls-fatal? evs)))

;; =====================================================================
;; the server: it takes P-256 only, the client sends a share for X25519
;; =====================================================================
(define (server-config #:versions [versions '(tls13 tls12)])
  (make-tls-config #:identity identity #:groups (list GROUP-P256) #:alpn (list #"h2") #:versions versions))

;; Runs up to the client's second ClientHello and gives the server what `f`
;; makes of it; `f1` edits the first one. -> (values state events)
(define (second-hello f #:first [f1 values] #:server [cfg (server-config)])
  (define-values (c out _) (tls-start (make-tls-client (make-tls-config #:server-name "localhost" #:alpn (list #"h2")))))
  (define-values (s1 hrr s-evs1) (tls-step (make-tls-server cfg) (tls-input-bytes (hello-record (f1 (hello-of out))))))
  (check-equal? (machine-state s1) 'wait-client-hello-2)
  (define-values (c1 out2 _2) (tls-step c (tls-input-bytes hrr)))
  (define-values (s2 s-out s-evs2) (tls-step s1 (tls-input-bytes (hello-record (f (hello-of out2))))))
  (values (machine-state s2) s-evs2 (machine-version s2)))
(define ((edit-exts f) ch) (struct-copy client-hello ch [extensions (f (client-hello-extensions ch))]))

(define-syntax-rule (check-accepted name f arg ...)
  (let-values ([(state evs version) (second-hello f arg ...)])
    (check-equal? (list state (alerts evs) version) '(wait-client-finished () tls13) name)))
(define-syntax-rule (check-refused name f arg ...)
  (let-values ([(state evs version) (second-hello f arg ...)])
    (check-equal? (list state (alerts evs)) (list 'closed (list ALERT-ILLEGAL-PARAMETER)) name)))

;; what may differ
(check-accepted "the client's own second ClientHello" values)
(check-accepted "extensions in another order" (edit-exts reverse))
(check-accepted "padding added" (edit-exts (lambda (l) (append l (list (ext EXT-PADDING (make-bytes 40)))))))
(check-accepted "padding removed" values
                #:first (edit-exts (lambda (l) (append l (list (ext EXT-PADDING (make-bytes 40)))))))
(check-accepted "encrypted_client_hello sealed anew"
                (edit-exts (lambda (l) (append l (list (ext EXT-ENCRYPTED-CLIENT-HELLO #"two")))))
                #:first (edit-exts (lambda (l) (append l (list (ext EXT-ENCRYPTED-CLIENT-HELLO #"one"))))))
(check-accepted "early_data dropped" values
                #:first (edit-exts (lambda (l) (append l (list (ext EXT-EARLY-DATA #""))))))

;; what may not
(define tls12-only
  (edit-exts (lambda (l) (replace-ext l EXT-SUPPORTED-VERSIONS
                                      (ext-body (make-ext-supported-versions/client (list VERSION-TLS12)))))))
(check-refused "TLS 1.2 only, in supported_versions" tls12-only)
(check-refused "TLS 1.2 only, without supported_versions" (edit-exts (lambda (l) (remove-ext l EXT-SUPPORTED-VERSIONS))))
(check-refused "TLS 1.2 only, with a TLS 1.2 suite only"
               (lambda (ch) (struct-copy client-hello (tls12-only ch) [cipher-suites (list #xC02F)])))
(check-refused "legacy_version" (lambda (ch) (struct-copy client-hello ch [version #x0304])))
(check-refused "random" (lambda (ch) (struct-copy client-hello ch [random (make-bytes 32 5)])))
(check-refused "session id" (lambda (ch) (struct-copy client-hello ch [session-id (make-bytes 32 5)])))
(check-refused "no session id" (lambda (ch) (struct-copy client-hello ch [session-id #""])))
(check-refused "a suite less"
               (lambda (ch) (struct-copy client-hello ch [cipher-suites (drop-right (client-hello-cipher-suites ch) 1)])))
(check-refused "suites in another order"
               (lambda (ch) (struct-copy client-hello ch [cipher-suites (reverse (client-hello-cipher-suites ch))])))
(check-refused "compression methods" (lambda (ch) (struct-copy client-hello ch [compression (bytes 0 1)])))
(check-refused "another server name"
               (edit-exts (lambda (l) (replace-ext l EXT-SERVER-NAME (ext-body (make-ext-server-name "other"))))))
(check-refused "another ALPN list"
               (edit-exts (lambda (l) (replace-ext l EXT-ALPN (ext-body (make-ext-alpn (list #"h2" #"h3")))))))
(check-refused "other groups"
               (edit-exts (lambda (l) (replace-ext l EXT-SUPPORTED-GROUPS
                                                   (ext-body (make-ext-supported-groups (list GROUP-P256)))))))
(check-refused "an extension less" (edit-exts (lambda (l) (remove-ext l EXT-POST-HANDSHAKE-AUTH))))
(check-refused "an unknown extension more" (edit-exts (lambda (l) (append l (list (ext #x7a7a #""))))))
(check-refused "a cookie we did not send" (edit-exts (lambda (l) (append l (list (make-ext-cookie #"c"))))))
(check-refused "early_data" (edit-exts (lambda (l) (append l (list (ext EXT-EARLY-DATA #""))))))
(check-refused "early_data in both" (edit-exts (lambda (l) (append l (list (ext EXT-EARLY-DATA #"")))))
               #:first (edit-exts (lambda (l) (append l (list (ext EXT-EARLY-DATA #""))))))
;; the same for a server without TLS 1.2
(check-refused "TLS 1.2 only, to a TLS 1.3 server" tls12-only #:server (server-config #:versions '(tls13)))

;; a second ClientHello without a usable share
(let-values ([(state evs version)
              (second-hello (edit-exts (lambda (l) (replace-ext l EXT-KEY-SHARE (ext-body (make-ext-key-share/client '()))))))])
  (check-equal? (list state (alerts evs)) (list 'closed (list ALERT-ILLEGAL-PARAMETER))))

;; =====================================================================
;; the client: whatever session it offers
;; =====================================================================
(define now (current-inexact-milliseconds))
(define session13 (tls-session13 #x1301 (make-bytes 32 1) (make-bytes 60 2) now 7 7200 #f "localhost" '()))
(define session12 (tls-session12 (make-bytes 60 3) (make-bytes 48 4) #xC02F #t #f "localhost" '()))
(for* ([session (in-list (list #f session13 session12))]
       [suite (in-list '(#x1301 #x1302))]          ; #x1302: another hash than session13's, its PSK is dropped
       [cookie (in-list (list #f #"cookie"))])
  (define label (format "session ~a, suite ~x, cookie ~s" (and session (if (tls-session13? session) 13 12)) suite cookie))
  (define-values (c out _)
    (tls-start (make-tls-client (make-tls-config #:server-name "localhost" #:alpn (list #"h2") #:session session))))
  (define ch1 (hello-of out))
  (define hrr
    (let ([raw (encode-server-hello
                (server-hello VERSION-TLS12 HRR-RANDOM (client-hello-session-id ch1) suite 0
                              (append (list (make-ext-supported-versions/server VERSION-TLS13)
                                            (make-ext-key-share/hrr GROUP-P256))
                                      (if cookie (list (make-ext-cookie cookie)) '()))))])
      (bytes-append (bytes CT-HANDSHAKE 3 3) (u16 (bytes-length raw)) raw)))
  (define-values (c1 out2 evs) (tls-step c (tls-input-bytes hrr)))
  (check-equal? (alerts evs) '() label)
  (define ch2 (hello-of out2))
  (check-equal? (client-hello-random ch2) (client-hello-random ch1) label)
  (check-equal? (client-hello-session-id ch2) (client-hello-session-id ch1) label)
  (check-equal? (client-hello-cipher-suites ch2) (client-hello-cipher-suites ch1) label)
  (define (repeated ch) (for/fold ([l (client-hello-extensions ch)])
                                  ([t (in-list (list EXT-KEY-SHARE EXT-PRE-SHARED-KEY EXT-COOKIE))])
                          (remove-ext l t)))
  (check-equal? (repeated ch2) (repeated ch1) label)
  (define e2 (client-hello-extensions ch2))
  (check-equal? (let ([b (find-ext e2 EXT-COOKIE)]) (and b (parse-cookie b))) cookie label)
  (check-equal? (and (has-ext? e2 EXT-PRE-SHARED-KEY) #t) (and (eq? session session13) (= suite #x1301)) label)
  (when (eq? session session12)
    (check-equal? (find-ext e2 EXT-SESSION-TICKET) (make-bytes 60 3) label)))
