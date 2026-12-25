#lang racket/base

;; The public `openssl` API (ssl-connect / ssl-listen / ports->ssl-ports and
;; friends) implemented on the in-tree rktcrypto TLS engine -- no libssl, no
;; dynamically loaded OpenSSL. This is the module `openssl/main` uses; it
;; keeps the exact export surface of the historical `openssl/mzssl` so that
;; net/http-client, net/git-checkout, net/url-connect and user code are
;; unaffected by the backend swap.

(require racket/contract/base
         racket/tcp
         racket/port
         racket/list
         racket/string
         (rename-in racket/contract/base [-> c->])
         (only-in ffi/unsafe/atomic start-atomic end-atomic)
         (only-in "rktcrypto-errors.rkt" exn:tls exn:tls? exn:tls-alert with-transport-errors)
         (only-in "tls/core.rkt"
                  tls-peer-identity-role tls-peer-identity-version tls-peer-identity-peer-certs
                  tls-peer-identity-resumed? tls-peer-identity-server-name tls-peer-identity-ocsp-staple
                  tls-accept? tls-accept-verified? tls-reject? tls-reject-message)
         "rktcrypto-driver.rkt"
         "rktcrypto-x509.rkt"
         "rktcrypto-verify.rkt"
         "rktcrypto-ffi.rkt"
         (only-in "rktcrypto-win32-store.rkt" win32-store-ders)
         (only-in "rktcrypto-pkcs12.rkt" pkcs12-parse)
         (only-in "rktcrypto-x509-build.rkt" cert-subject-name-tlv)
         (only-in "rktcrypto-macos-trust.rkt" macos-trust-available?))

(define protocol-symbol/c
  (or/c 'secure 'auto 'sslv2-or-v3 'sslv2 'sslv3 'tls 'tls11 'tls12 'tls13))
(define (alpn-protocol-bytes/c v) (and (bytes? v) (< 0 (bytes-length v) 256)))
(define verify-source/c
  (or/c path-string?
        (list/c 'directory path-string?)
        (list/c 'win32-store string?)
        (list/c 'macosx-keychain (or/c #f path-string?))))

(define work-limit/c (or/c exact-nonnegative-integer? +inf.0))   ; +inf.0: no limit

;; ---- context ----
(struct ssl-context (mutable) #:mutable)   ; base
(struct ssl-client-context ssl-context () )
(struct ssl-server-context ssl-context () )

;; The actual settings live in a hash carried by `mutable` so both context
;; kinds share one representation.
(define (new-context kind protocol)
  ;; the driver has no SSL 2.0 / 3.0 (see make-config-from for the rest)
  (when (memq protocol '(sslv2 sslv3))
    (error (if (eq? kind 'client) 'ssl-make-client-context 'ssl-make-server-context)
           "requested protocol not supported\n  requested: ~e" protocol))
  (define h (make-hasheq))
  (hash-set! h 'protocol protocol)
  (hash-set! h 'cert-ders '())
  (hash-set! h 'private-key #f)
  (hash-set! h 'verify? #f)          ; ssl-set-verify!: require + verify the peer certificate
  (hash-set! h 'try-verify? #f)      ; ssl-try-verify!: request it, verify if presented
  (hash-set! h 'verify-hostname? #f)
  (hash-set! h 'trust-anchors '())
  (hash-set! h 'alpn '())
  (hash-set! h 'server-alpn '())
  (hash-set! h 'alpn-allow-no-match? #t)
  (hash-set! h 'client-ca-names '())        ; DER Names sent in CertificateRequest
  (hash-set! h 'sni-callback #f)
  (hash-set! h 'sealed? #f)
  (hash-set! h 'keylogger #f)
  (hash-set! h 'ticket-key (random-bytes 32))  ; A2: key for the server's self-contained resumption tickets
  (hash-set! h 'staged-ticket-key (random-bytes 32))  ; ... and the key staged handshakes use (design §17.4)
  (hash-set! h 'verify-cache (box (hasheq)))          ; chain verdicts, keyed by the anchors list (see the driver)
  (hash-set! h 'result-cache (box (hash)))            ; path-validation results by chain, for resumed sessions (see the driver)
  (hash-set! h 'path-signature-checks default-path-signature-checks) ; ssl-set-peer-limits!
  (hash-set! h 'path-steps default-path-steps)
  (hash-set! h 'client-auth-limit default-client-auth-limit)
  (hash-set! h 'handshake-limit default-handshake-limit)
  (hash-set! h 'session-cache (box (hash)))           ; A2: client caches host -> the last resumable session
  (case kind
    [(client) (ssl-client-context h)]
    [(server) (ssl-server-context h)]))

(define (cx-ref c k [d #f]) (hash-ref (ssl-context-mutable c) k d))
(define (cx-set! c k v)
  (when (hash-ref (ssl-context-mutable c) 'sealed? #f)
    (error 'ssl "context is sealed"))
  (hash-set! (ssl-context-mutable c) k v))

(define (ssl-make-client-context [protocol 'auto]
                                 #:private-key [pk #f] #:certificate-chain [cc #f])
  (define c (new-context 'client protocol))
  (when cc (ssl-load-certificate-chain! c cc))
  (when pk (load-private-key-spec c pk))
  ;; 'secure means a verifying context, as in the libssl-based
  ;; implementation; callers such as `net/url` and `raco pkg` rely on it
  (when (eq? protocol 'secure) (secure-client-context! c))
  c)

(define (ssl-make-server-context [protocol 'auto]
                                 #:private-key [pk #f] #:certificate-chain [cc #f])
  (define c (new-context 'server protocol))
  (when cc (ssl-load-certificate-chain! c cc))
  (when pk (load-private-key-spec c pk))
  c)

;; As documented: one context per value of (ssl-default-verify-sources),
;; so that net/url's many 'secure connections share its loaded anchors and
;; its chain-verdict cache
(define secure-context-cache (make-hash))   ; sources -> context
(define (ssl-secure-client-context)
  (hash-ref! secure-context-cache (ssl-default-verify-sources) (lambda () (ssl-make-client-context 'secure))))

(define (secure-client-context! c)
  (cx-set! c 'verify? #t)
  (cx-set! c 'verify-hostname? #t)
  (ssl-load-default-verify-sources! c)
  ;; sealed so that later changes cannot weaken it
  (ssl-seal-context! c))

(define (ssl-seal-context! c) (hash-set! (ssl-context-mutable c) 'sealed? #t))

;; ---- loaders ----
(define (read-file-bytes p) (call-with-input-file p port->bytes))

(define (ssl-load-certificate-chain! c/l path)
  (define c (->context c/l))
  (cx-set! c 'cert-ders (pem->der-list (read-file-bytes path))))

(define (load-private-key-spec c spec)
  (cond
    [(and (list? spec) (eq? (car spec) 'pem)) (ssl-load-private-key! c (cadr spec))]
    [(and (list? spec) (eq? (car spec) 'pem-data)) (cx-set! c 'private-key (pem->private-key (cadr spec)))]
    [(and (list? spec) (eq? (car spec) 'der)) (ssl-load-private-key! c (cadr spec) #t #t)]
    [else (void)]))

;; #:password decrypts an encrypted PKCS#8 (PBES2) key file.
;; asn1? selects DER input (PKCS#8, PKCS#1 RSA or SEC1 EC); rsa? is kept for
;; the historical signature and ignored, the key's own type decides.
(define (ssl-load-private-key! c/l path-or-data [rsa? #t] [asn1? #f] #:password [password #f])
  (define c (->context c/l))
  (define bs (if (and (list? path-or-data) (eq? (car path-or-data) 'data))
                 (cadr path-or-data)
                 (read-file-bytes path-or-data)))
  (cx-set! c 'private-key (if asn1? (der->private-key bs) (pem->private-key bs password))))

;; Load a PKCS#12 (.p12/.pfx) identity bundle — both the private key and the
;; certificate chain — into a context (handy for a client-auth identity).
(define (ssl-load-pkcs12! c/l path-or-data #:password [password #f])
  (define c (->context c/l))
  (define bs (if (and (list? path-or-data) (eq? (car path-or-data) 'data))
                 (cadr path-or-data)
                 (read-file-bytes path-or-data)))
  (define-values (key certs) (pkcs12-parse bs (or password "")))
  (when key (cx-set! c 'private-key key))
  (when (pair? certs) (cx-set! c 'cert-ders certs)))

(define (ssl-load-verify-root-certificates! c/l path)
  (define c (->context c/l))
  (cx-set! c 'trust-anchors
           (append (cx-ref c 'trust-anchors) (pem->trust-entries (read-file-bytes path)))))

;; Certificates that must not appear in any verified path, whatever else
;; is trusted: each is recorded as rejected for every purpose (a trust
;; entry whose reject list is anyExtendedKeyUsage) and is matched by
;; subject and public key, so a copy that a peer presents is rejected too.
;; A file without certificates, or with one that does not parse, is an
;; error rather than an empty distrust list.
(define (ssl-load-distrusted-certificates! c/l path)
  (define c (->context c/l))
  (define ders (pem->der-list (read-file-bytes path)))
  (when (null? ders)
    (error 'ssl-load-distrusted-certificates! "no certificates in file: ~e" path))
  (for ([d (in-list ders)])
    (with-handlers ([exn:fail? (lambda (e)
                                 (error 'ssl-load-distrusted-certificates!
                                        "unparsable certificate in file: ~e" path))])
      (parse-certificate d)))
  (cx-set! c 'trust-anchors
           (append (cx-ref c 'trust-anchors)
                   (for/list ([d (in-list ders)]) (trust-entry d #f (list "2.5.29.37.0"))))))

(define (ssl-load-verify-source! c src #:try? [try? #f])
  (with-handlers ([exn:fail? (lambda (e) (unless try? (raise e)))])
    (cond
      [(path-string? src) (ssl-load-verify-root-certificates! c src)]
      [(and (pair? src) (eq? (car src) 'directory)) (load-directory-anchors c (cadr src))]
      [(and (pair? src) (eq? (car src) 'macosx-keychain) (not (cadr src))) (use-system-trust! c)]
      [(and (pair? src) (eq? (car src) 'macosx-keychain)) (load-macosx-anchors c (cadr src))]
      [(and (pair? src) (eq? (car src) 'win32-store)) (load-win32-anchors c (cadr src))]
      [else (void)])))

(define ssl-default-verify-sources
  (make-parameter
   (case (system-type 'os*)
     [(macosx) (list '(macosx-keychain #f))]
     [(windows) (list '(win32-store "ROOT"))]
     [else (filter (lambda (p) (and (path-string? p) (file-exists? p)))
                   '("/etc/ssl/certs/ca-certificates.crt"
                     "/etc/pki/tls/certs/ca-bundle.crt"
                     "/etc/ssl/cert.pem"))])))

;; A directory of certificate files (what libssl calls a CApath): every
;; regular file that holds PEM certificates is loaded; files that do not
;; parse are skipped. libssl looked certificates up by hashed file names;
;; loading everything serves the same purpose without the naming scheme.
(define (load-directory-anchors c dir)
  (define ders
    (for*/list ([f (in-list (directory-list dir #:build? #t))]
                #:when (file-exists? f)
                [d (in-list (with-handlers ([exn:fail? (lambda (_) '())])
                              (pem->trust-entries (read-file-bytes f))))])
      d))
  (cx-set! c 'trust-anchors (append (cx-ref c 'trust-anchors) ders)))

;; The default sources are loaded once and reused: exporting the macOS
;; keychain spawns a process and a file is read and parsed; a 'secure
;; context is made per connection by net/url and raco pkg. Entries expire
;; after ten minutes so an updated root store is picked up.
(define default-anchor-cache (make-hash))     ; source -> (cons loaded-at-ms ders)
(define (ssl-load-default-verify-sources! c)
  (for ([src (in-list (ssl-default-verify-sources))])
    (define now (current-inexact-milliseconds))
    (define hit (hash-ref default-anchor-cache src #f))
    (cond
      [(and hit (< (- now (car hit)) 600000))
       (cx-set! c 'trust-anchors (append (cx-ref c 'trust-anchors) (cdr hit)))]
      [else
       (define before (cx-ref c 'trust-anchors))
       (ssl-load-verify-source! c src #:try? #t)
       (define loaded (list-tail (cx-ref c 'trust-anchors) (length before)))
       (hash-set! default-anchor-cache src (cons now loaded))])))

;; macOS, (macosx-keychain #f): the system decides, with everything it
;; knows about trust (roots and trust settings at every scope, blocked and
;; revoked CAs); see rktcrypto-macos-trust.rkt. Recorded as 'system among
;; the anchors, which verify-chain consults after the loaded roots.
(define (use-system-trust! c)
  (unless macos-trust-available?
    (error 'ssl-load-verify-source! "system trust evaluation is not available on this platform"))
  (unless (memq 'system (cx-ref c 'trust-anchors))
    (cx-set! c 'trust-anchors (append (cx-ref c 'trust-anchors) (list 'system)))))

;; macOS, (macosx-keychain path): export the keychain's certificates as PEM
;; via /usr/bin/security, then parse; they are roots like any loaded file.
(define (load-macosx-anchors c keychain)
  (define-values (sp out in err)
    (subprocess #f #f #f "/usr/bin/security" "find-certificate" "-a" "-p" keychain))
  (close-output-port in)
  (define pem (port->bytes out))
  (close-input-port out) (close-input-port err)
  (subprocess-wait sp)
  (cx-set! c 'trust-anchors (append (cx-ref c 'trust-anchors) (pem->trust-entries pem))))

;; Windows: the system store already hands out DER, so no PEM step.
(define (load-win32-anchors c storename)
  (cx-set! c 'trust-anchors
           (append (cx-ref c 'trust-anchors)
                   (win32-store-ders 'ssl-load-verify-source! storename))))

;; The CAs a server names in its CertificateRequest (certificate_authorities),
;; which clients use to pick a certificate; loading does not make them
;; trusted for verification (that is ssl-load-verify-root-certificates!).
(define (ssl-load-suggested-certificate-authorities! c/l path)
  (define c (->context c/l))
  (cx-set! c 'client-ca-names
           (append (cx-ref c 'client-ca-names)
                   (map cert-subject-name-tlv (pem->der-list (read-file-bytes path))))))

;; ---- verify / options ----
;; Verification mode, as with libssl's SSL_VERIFY_* flags: `ssl-set-verify!`
;; = require the peer's certificate (SSL_VERIFY_PEER |
;; SSL_VERIFY_FAIL_IF_NO_PEER_CERT), `ssl-try-verify!` = request it but
;; proceed without one (SSL_VERIFY_PEER). Either mode rejects a presented
;; certificate that does not verify. Turning one on turns the other off;
;; on a client both mean "verify the server".
(define (ssl-set-verify! c/l on?) (set-verify-mode! 'ssl-set-verify! c/l (if on? 'require 'none)))
(define (ssl-try-verify! c/l on?) (set-verify-mode! 'ssl-try-verify! c/l (if on? 'try 'none)))
(define (set-verify-mode! who c/l mode)
  (cond
    [(or (input-port? c/l) (output-port? c/l))
     ;; On an established connection a TLS 1.3 server asks the client to
     ;; authenticate now (post-handshake authentication, RFC 8446 4.6.2) and a
     ;; TLS 1.2 server renegotiates (RFC 5746, what libssl did); both wait for
     ;; the answer, so `ssl-peer-verified?` reflects it on return. The ports'
     ;; context is left alone: it is shared with the listener, so changing it
     ;; would affect every later connection.
     (unless (eq? mode 'none)
       (define obj (port-obj c/l))
       (with-handlers ([exn:fail? (lambda (e) (error who "failed (~a)" (exn-message e)))])
         (dconn-request-client-auth! (ssl-port-obj-conn obj) (eq? mode 'require)
                                        (cx-ref (ssl-port-obj-ctx obj) 'trust-anchors)
                                        (cons (cx-ref (ssl-port-obj-ctx obj) 'path-signature-checks)
                                              (cx-ref (ssl-port-obj-ctx obj) 'path-steps)))))]
    [else
     (define c (->context c/l))
     (cx-set! c 'verify? (eq? mode 'require))
     (cx-set! c 'try-verify? (eq? mode 'try))]))
(define (ssl-set-verify-hostname! c on?) (cx-set! c 'verify-hostname? (and on? #t)))
;; Bounds on the work and memory a peer can cause (see default-path-steps,
;; default-client-auth-limit and default-handshake-limit); a limit not given stays as it is.
(define (ssl-set-peer-limits! c/l
                              #:path-signature-checks [checks #f]
                              #:path-steps [steps #f]
                              #:client-auth-requests [auths #f]
                              #:handshake-message-bytes [message-bytes #f])
  (define c (->context c/l))
  (when checks (cx-set! c 'path-signature-checks checks))
  (when steps (cx-set! c 'path-steps steps))
  (when auths (cx-set! c 'client-auth-limit auths))
  (when message-bytes (cx-set! c 'handshake-limit message-bytes)))
;; ssl-set-ciphers!: translate an OpenSSL cipher string into an ordered list of
;; the suite ids this backend supports (TLS 1.3 #x1301/1302/1303, and the
;; TLS 1.2 ECDHE/DHE suites with AES-GCM, ChaCha20-Poly1305 or AES-CBC+HMAC).
;; Stored as 'suite-policy and threaded to the handshake, which offers
;; (client) / accepts (server) only these, in this order. Unknown tokens
;; match nothing. Supported syntax: ":"-separated tokens, "!"/"-" removal,
;; "+" within a token for intersection ("AES+EDH"), "@..." suffixes ignored.
(define cipher-name-table
  ;; canonical / OpenSSL names -> suite id
  (hash "TLS_AES_128_GCM_SHA256" #x1301 "TLS_AES_256_GCM_SHA384" #x1302
        "TLS_CHACHA20_POLY1305_SHA256" #x1303
        "ECDHE-ECDSA-AES128-GCM-SHA256" #xC02B "ECDHE-RSA-AES128-GCM-SHA256" #xC02F
        "ECDHE-ECDSA-AES256-GCM-SHA384" #xC02C "ECDHE-RSA-AES256-GCM-SHA384" #xC030
        "ECDHE-ECDSA-CHACHA20-POLY1305" #xCCA9 "ECDHE-RSA-CHACHA20-POLY1305" #xCCA8
        "DHE-RSA-AES128-GCM-SHA256" #x009E "DHE-RSA-AES256-GCM-SHA384" #x009F
        "DHE-RSA-CHACHA20-POLY1305" #xCCAA
        "ECDHE-RSA-AES128-SHA256" #xC027 "ECDHE-RSA-AES256-SHA384" #xC028
        "ECDHE-ECDSA-AES128-SHA256" #xC023 "ECDHE-ECDSA-AES256-SHA384" #xC024
        "ECDHE-RSA-AES128-SHA" #xC013 "ECDHE-RSA-AES256-SHA" #xC014
        "ECDHE-ECDSA-AES128-SHA" #xC009 "ECDHE-ECDSA-AES256-SHA" #xC00A
        "DHE-RSA-AES128-SHA256" #x0067 "DHE-RSA-AES256-SHA256" #x006B
        "DHE-RSA-AES128-SHA" #x0033 "DHE-RSA-AES256-SHA" #x0039))
;; Default preference: TLS 1.3, then ECDHE+AEAD, DHE+AEAD, ECDHE+CBC, DHE+CBC.
(define ALL-SUITES '(#x1302 #x1303 #x1301
                     #xC030 #xC02C #xCCA8 #xCCA9 #xC02F #xC02B
                     #x009F #xCCAA #x009E
                     #xC028 #xC024 #xC027 #xC023 #xC014 #xC00A #xC013 #xC009
                     #x006B #x0067 #x0039 #x0033))
;; properties of a suite, for the alias groups below
(define (suite-props id)
  (define name (for/first ([(n i) (in-hash cipher-name-table)] #:when (= i id)) n))
  (define (has? rx) (regexp-match? rx name))
  (define tls13? (has? #rx"^TLS_"))
  (list (cond [tls13? 'tls13] [(has? #rx"^ECDHE") 'ecdhe] [else 'dhe])                 ; key exchange
        (cond [tls13? 'any] [(has? #rx"ECDSA") 'ecdsa] [else 'rsa])                    ; authentication
        (cond [(has? #rx"GCM") 'aesgcm] [(has? #rx"CHACHA") 'chacha20] [else 'aescbc]) ; cipher
        (cond [(has? #rx"AES_?128") 'aes128] [(has? #rx"AES_?256") 'aes256] [else 'none])
        (cond [(has? #rx"GCM|CHACHA") 'aead] [(has? #rx"SHA256$") 'sha256]
              [(has? #rx"SHA384$") 'sha384] [else 'sha1])))                            ; MAC
(define (suites-with . props)
  (filter (lambda (id) (for/and ([p (in-list props)]) (memq p (suite-props id)))) ALL-SUITES))
(define (cipher-alias->ids tok)
  ;; expand an OpenSSL alias/group token to a list of suite ids (default order)
  (case (string-upcase tok)
    [("ALL" "HIGH" "DEFAULT") ALL-SUITES]
    [("COMPLEMENTOFDEFAULT") '()]            ; everything here is in DEFAULT
    [("ECDHE" "EECDH" "KECDHE" "KEECDH") (append (suites-with 'tls13) (suites-with 'ecdhe))]
    [("DHE" "EDH" "KDHE" "KEDH" "DH") (suites-with 'dhe)]
    [("AEAD") (suites-with 'aead)]
    [("AESGCM" "AES-GCM") (suites-with 'aesgcm)]
    [("AESCBC" "AES-CBC" "CBC") (suites-with 'aescbc)]
    [("AES128" "AES128-GCM") (suites-with 'aes128)]
    [("AES256" "AES256-GCM") (suites-with 'aes256)]
    [("AES") (append (suites-with 'aes128) (suites-with 'aes256))]
    [("CHACHA20" "CHACHA20-POLY1305" "CHACHA") (suites-with 'chacha20)]
    [("SHA" "SHA1") (suites-with 'sha1)]
    [("SHA256") (suites-with 'sha256)]
    [("SHA384") (suites-with 'sha384)]
    [("ARSA" "RSA") (append (suites-with 'tls13) (suites-with 'rsa))]
    [("AECDSA" "ECDSA") (append (suites-with 'tls13) (suites-with 'ecdsa))]
    [("TLSV1.3") (suites-with 'tls13)]
    [("TLSV1.2") (filter (lambda (id) (not (memq 'tls13 (suite-props id)))) ALL-SUITES)]
    [else (let ([id (hash-ref cipher-name-table (string-upcase tok)
                              (lambda () (hash-ref cipher-name-table tok #f)))])
            (if id (list id) '()))]))
;; "A+B+C": suites that match every part
(define (cipher-token->ids tok)
  (define parts (filter (lambda (t) (> (string-length t) 0)) (regexp-split #rx"[+]" tok)))
  (cond
    [(null? parts) '()]
    [else
     (for/fold ([ids (cipher-alias->ids (car parts))]) ([p (in-list (cdr parts))])
       (define keep (cipher-alias->ids p))
       (filter (lambda (id) (memv id keep)) ids))]))
(define (parse-cipher-policy str)
  ;; -> ordered list of allowed suite ids, or #f for "no constraint" (default)
  (define s (string-trim str))
  (cond
    [(or (string=? s "") (string-ci=? s "DEFAULT") (string-ci=? s "ALL") (string-ci=? s "HIGH")) #f]
    [else
     (define toks (filter (lambda (t) (> (string-length t) 0))
                          (regexp-split #rx"[:, ]+" s)))
     ;; "!" removes permanently (later tokens cannot add the suite back), "-"
     ;; removes until re-added, as in the openssl ciphers syntax
     (let loop ([toks toks] [acc '()] [killed '()])
       (cond
         [(null? toks) (reverse acc)]
         [else
          (define raw (car toks))
          ;; strip @STRENGTH/@SECLEVEL
          (define t0 (regexp-replace #rx"@.*$" raw ""))
          (cond
            [(regexp-match? #rx"^!" t0)
             (define ids (cipher-token->ids (substring t0 1)))
             (loop (cdr toks) (filter (lambda (x) (not (memv x ids))) acc) (append ids killed))]
            [(regexp-match? #rx"^-" t0)
             (define ids (cipher-token->ids (substring t0 1)))
             (loop (cdr toks) (filter (lambda (x) (not (memv x ids))) acc) killed)]
            [else
             (define ids (filter (lambda (x) (not (memv x killed))) (cipher-token->ids t0)))
             (loop (cdr toks) (append (reverse (filter (lambda (x) (not (memv x acc))) ids)) acc) killed)])]))]))
(define (ssl-set-ciphers! c str)
  (define pol (parse-cipher-policy str))
  ;; a specification that matches no implemented suite is an error here, as
  ;; it was with libssl ("no cipher match"), rather than at connect time
  (when (and pol (null? pol))
    (error 'ssl-set-ciphers! "no cipher match: ~e" str))
  (cx-set! c 'suite-policy pol))
(define (ssl-set-server-alpn! c protos [allow-no-match? #t])
  (cx-set! c 'server-alpn protos)
  (cx-set! c 'alpn-allow-no-match? (and allow-no-match? #t)))
(define (ssl-set-server-name-identification-callback! c proc) (cx-set! c 'sni-callback proc))
(define (ssl-set-keylogger! c lg) (cx-set! c 'keylogger lg))
(define (ssl-server-context-enable-dhe! c [p 'auto]) (void))
(define (ssl-server-context-enable-ecdhe! c [n 'auto]) (void))
;; A3 revocation (OCSP stapling). Client: request + verify a stapled OCSP
;; response, aborting on a revoked status. Server: staple this DER OCSPResponse.
(define (ssl-set-revocation-check! c on?) (cx-set! c 'check-revocation (and on? #t)))
(define (ssl-set-ocsp-staple! c der) (cx-set! c 'ocsp-staple der))

;; Turn a keylogger (a logger) into a line emitter for the engine, or #f.
;; Lines are the NSS Key Log format; as documented (and as the libssl-based
;; module did) each is logged at level 'debug, topic 'openssl-keylogger,
;; with the line as the message's data (a byte string), so a receiver can
;; write it for Wireshark.
(define (keylog-emitter lg)
  (and lg (lambda (line) (log-message lg 'debug 'openssl-keylogger line (string->bytes/utf-8 line)))))

(define (->context c/l)
  (cond [(ssl-context? c/l) c/l]
        [(ssl-listener? c/l) (ssl-listener-ctx c/l)]
        [(ssl-port-obj? c/l) (ssl-port-obj-ctx c/l)]
        [(port-obj c/l) => ssl-port-obj-ctx]
        [else (error 'ssl "not a context/listener/port: ~e" c/l)]))

;; =====================================================================
;; SSL ports
;; =====================================================================
;; We wrap a driver connection (dconn) in a Racket input/output port pair. Reads/writes are
;; blocking, which is sufficient for the threaded client/server model that
;; ports->ssl-ports is used in.
(struct ssl-port-obj (conn ctx in-orig out-orig close-original? [in #:mutable] [out #:mutable]))

;; global registry: map a wrapped port -> ssl-port-obj (for ssl-port? etc.).
;; Guarded with atomic mode so parallel OS threads (`make-parallel-thread-pool`)
;; never race on the underlying weak eq-hashtable.
(define port->obj (make-weak-hasheq))
(define (register-port! p obj) (start-atomic) (hash-set! port->obj p obj) (end-atomic))
(define (port-obj p) (start-atomic) (begin0 (hash-ref port->obj p #f) (end-atomic)))
(define (ssl-port? p) (and (port-obj p) #t))

(define (make-ssl-input conn name on-close)
  ;; A1: the read proc returns a count, eof, or an evt (result 0) when no whole
  ;; TLS record is buffered yet — so the SSL input port is `sync`-able and works
  ;; with non-blocking reads (read-bytes-avail!*), not just blocking reads.
  ;; dconn-read-in! honors any already-buffered plaintext first.
  (define (read-in bstr) (dconn-read-in! conn bstr))
  ;; Closing the input port must not send close_notify: TLS shutdown is a
  ;; write-direction action, and it belongs to the output port's close.
  ;; With no peek procedure, Racket CS derives peeking and progress events
  ;; from the read procedure; Racket BC does not, and the port would then be
  ;; rejected by read-bytes-evt and the other racket/port events. On BC the
  ;; same derivation comes from make-input-port/read-to-peek.
  ;;
  ;; The derivation on CS is documented as not thread-safe: two threads that
  ;; read one SSL input port can lose or mix bytes (about 3 runs in 8000 of a
  ;; two-reader stress test). read-to-peek on CS removes that, at a cost
  ;; measured over a pair of pipes: read-bytes-line 355 -> 4.1 MiB/s,
  ;; read-byte 58 -> 4.1, peek-then-read 580 -> 261, large reads unchanged.
  ;; So CS keeps the derived peek, and the documentation says that an SSL
  ;; input port is for one reading thread at a time.
  (if (eq? (system-type 'vm) 'racket)
      (make-input-port/read-to-peek name read-in #f on-close)
      (make-input-port name read-in #f on-close)))

(define WRITE-CHUNK 65536)
(define (make-ssl-output conn name on-close shutdown? close-original?)
  ;; Every write goes out as a TLS record at once, so the buffer mode is
  ;; nominal; it is kept so `file-stream-buffer-mode` works on SSL ports as
  ;; it did with the libssl-based implementation.
  (define buffer-mode 'block)
  (make-output-port name (wrap-evt (dconn-out conn) (lambda (_) #t))
                    (lambda (bstr start end non-block? breakable?)
                      (cond
                        ;; breakable?: the caller had breaks enabled; the waits
                        ;; for the transport then enable them (a blocking write only)
                        [(= start end) (dconn-flush! conn #:breakable? (and breakable? (not non-block?))) 0]     ; a flush request: push what a non-blocking write left
                        [non-block? (dconn-write-bytes conn (subbytes bstr start (min end (+ start WRITE-CHUNK))) #:block? #f)]
                        ;; A blocking write hands the engine WRITE-CHUNK bytes
                        ;; at a time, so that a break leaves at most one chunk
                        ;; accepted in pending-out. `committed?` distinguishes
                        ;; a break before `tls-step` sealed this chunk (accepted
                        ;; `pos`) from a break while flushing this chunk's tail
                        ;; (accepted `next`), so `do-write-bytes`'s next call
                        ;; starts at `accepted` and immediately raises the
                        ;; re-posted break without re-encrypting any chunk.
                        ;; Any accepted byte counts, including all of them (a
                        ;; break while flushing the last chunk's records): the
                        ;; break is raised only when nothing was accepted.
                        ;; Where the re-posted break surfaces: on CS, when not
                        ;; all bytes were accepted, at the start of
                        ;; `do-write-bytes`'s next call (before anything is
                        ;; fed); when all were, `write-bytes` returns and the
                        ;; break comes at the next break check. On BC,
                        ;; user_write_bytes raises it as soon as this procedure
                        ;; returns. The re-posted break keeps its kind
                        ;; (terminate, hang-up). The handler covers one chunk,
                        ;; and the loop runs outside it, in tail position (a
                        ;; handler per chunk nested before; the inner one
                        ;; raised for `accepted` = `end` and the outer one then
                        ;; reported the chunks before the last one, which
                        ;; caused no duplicate: the next call raised before
                        ;; feeding).
                        [else
                         (let loop ([pos start])
                           (cond
                             [(= pos end) (- end start)]
                             [else
                              (define next (min end (+ pos WRITE-CHUNK)))
                              (define committed? (box #f))
                              (define interrupted
                                (with-handlers ([exn:break?
                                                 (lambda (e)
                                                   (define accepted (if (unbox committed?) next pos))
                                                   (cond
                                                     [(> accepted start)
                                                      (break-thread (current-thread)
                                                                    (cond
                                                                      [(exn:break:terminate? e) 'terminate]
                                                                      [(exn:break:hang-up? e) 'hang-up]
                                                                      [else #f]))
                                                      (- accepted start)]
                                                     [else (raise e)]))])
                                  (dconn-write-bytes conn (subbytes bstr pos next)
                                                     #:block? #t #:breakable? breakable?
                                                     #:committed? committed?)
                                  #f))
                              (or interrupted (loop next))]))]))
                    ;; close_notify only when shutdown-on-close? was given (the
                    ;; libssl-based behavior); otherwise the write side just ends.
                    ;; When the program keeps the underlying ports, a peer that
                    ;; closed first gets none: it need not read any more, and the
                    ;; alert would stay in front of what the program sends next.
                    ;; When that fails (the transport is gone), nothing more
                    ;; can be sent: the side counts as closed for the original
                    ;; ports, which would stay open otherwise, and closing
                    ;; again sends nothing
                    (lambda ()
                      (with-handlers ([exn:fail? (lambda (e)
                                                   (dconn-abandon-write! conn)
                                                   (on-close)
                                                   (raise e))])
                        (dconn-flush! conn)
                        (if shutdown?
                            (dconn-close-notify conn #:after-peer? close-original?)
                            (dconn-abandon-write! conn)))
                      (on-close))
                    #f #f #f #f void 1
                    (case-lambda
                      [() buffer-mode]
                      [(mode) (set! buffer-mode mode)])))

(define (ports->ssl-ports i o
                          #:mode [mode 'connect]
                          #:context [ctx #f]
                          #:encrypt [encrypt 'auto]
                          #:close-original? [close? #f]
                          #:shutdown-on-close? [shutdown? #f]
                          #:error/ssl [error/ssl error]
                          #:hostname [hostname #f]
                          #:alpn [alpn '()])
  (wrap-ports 'ports->ssl-ports i o mode ctx encrypt close? shutdown? error/ssl hostname alpn))

;; A handshake failure is reported as "<who>: connect failed (<reason>)" /
;; "accept failed", the form the libssl-based implementation used and that
;; callers match on. With the default `error/ssl`, a TLS error keeps its
;; `exn:tls` class (a network error, so retry logic still applies).
(define (handshake-failed who mode error/ssl e)
  (define dir (if (eq? mode 'connect) "connect" "accept"))
  (define msg (exn-message e))
  (cond
    [(eq? error/ssl error)
     (define full (format "~a: ~a failed (~a)" who dir msg))
     (raise (if (exn:tls? e)
                (exn:tls full (exn-continuation-marks e) (exn:tls-alert e))
                (exn:fail full (exn-continuation-marks e))))]
    [else (error/ssl who "~a failed (~a)" dir msg)]))

(define (wrap-ports who i o mode ctx encrypt close? shutdown? error/ssl hostname alpn)
  (define context (handshake-context who mode ctx encrypt))
  (define opts (connection-opts mode context error/ssl hostname alpn #f))
  (define conn
    (with-handlers ([exn:fail? (lambda (e) (handshake-failed who mode error/ssl e))])
      (check-hostname-given who mode context hostname)
      (if (eq? mode 'connect) (driver-connect i o opts) (driver-accept i o opts))))
  (conn->ports i o conn context close? shutdown?))

(define (handshake-context who mode ctx encrypt)
  (unless ssl-available?
    (error who "~a" ssl-load-fail-reason))
  (or ctx (if (eq? mode 'connect)
              (ssl-make-client-context encrypt)
              (ssl-make-server-context encrypt))))

(define (check-hostname-given who mode context hostname)
  (when (and (eq? mode 'connect) (cx-ref context 'verify-hostname?) (not hostname))
    (raise (exn:fail "hostname not provided for verification" (current-continuation-marks)))))

;; The driver's settings for one connection, from the context. A staged
;; handshake (design §17.4) keeps its sessions apart from the others': a
;; staged client neither offers nor caches a session, and a staged server
;; issues tickets under the context's second ticket key, so a session whose
;; identity decision the caller made is never resumed by a handshake the
;; library decides, nor the other way round.
(define (connection-opts mode context error/ssl hostname alpn staged?)
  (cond
    [(eq? mode 'connect)
     (define cache (and (not staged?) (cx-ref context 'session-cache)))
     (hash 'host hostname
           'protocol (cx-ref context 'protocol)
           'alpn (if (pair? alpn) alpn (cx-ref context 'alpn))
           'verify? (cx-ref context 'verify?)
           'try-verify? (cx-ref context 'try-verify?)
           'verify-hostname? (cx-ref context 'verify-hostname?)
           'trust-anchors (cx-ref context 'trust-anchors)
           'verify-cache (cx-ref context 'verify-cache)
           'result-cache (cx-ref context 'result-cache)
           'path-signature-checks (cx-ref context 'path-signature-checks)
           'path-steps (cx-ref context 'path-steps)
           'client-auth-limit (cx-ref context 'client-auth-limit)
           'handshake-limit (cx-ref context 'handshake-limit)
           'keylog (keylog-emitter (cx-ref context 'keylogger))
           'suite-policy (cx-ref context 'suite-policy)
           'check-revocation (cx-ref context 'check-revocation)
           'client-cert-ders (cx-ref context 'cert-ders)   ; A4 client auth
           'client-key (cx-ref context 'private-key)
           ;; A2: a prior connect to this host on this context cached a
           ;; session here; re-offer it, and store a fresh one when it comes
           'offer-session (and cache hostname (hash-ref (unbox cache) hostname #f))
           'session-sink (and cache hostname
                              (lambda (s)
                                (let loop ()
                                  (define t (unbox cache))
                                  (unless (box-cas! cache t (hash-set t hostname s))
                                    (loop))))))]
    [else
     (define key (cx-ref context 'private-key))
     (unless key (error/ssl "ssl-accept: server context has no private key"))
     (define sni-cb (cx-ref context 'sni-callback))
     (define (sni-select name)
       (and sni-cb
            (let ([c2 (sni-cb name)])
              (and c2 (cx-ref c2 'private-key)
                   (cons (cx-ref c2 'cert-ders) (cx-ref c2 'private-key))))))
     (hash 'cert-ders (cx-ref context 'cert-ders)
           'key key
           'protocol (cx-ref context 'protocol)
           'sni-select sni-select
           'keylog (keylog-emitter (cx-ref context 'keylogger))
           'suite-policy (cx-ref context 'suite-policy)
           'ocsp-staple (cx-ref context 'ocsp-staple)
           ;; ssl-set-verify! requests + requires a client certificate;
           ;; ssl-try-verify! only requests one
           'request-client-cert (or (cx-ref context 'verify?) (cx-ref context 'try-verify?))
           'require-client-cert (cx-ref context 'verify?)
           'trust-anchors (cx-ref context 'trust-anchors)
           'verify-cache (cx-ref context 'verify-cache)
           'result-cache (cx-ref context 'result-cache)
           'path-signature-checks (cx-ref context 'path-signature-checks)
           'path-steps (cx-ref context 'path-steps)
           'handshake-limit (cx-ref context 'handshake-limit)
           'client-ca-names (cx-ref context 'client-ca-names)
           'alpn-allow-no-match? (cx-ref context 'alpn-allow-no-match?)
           'ticket-key (cx-ref context (if staged? 'staged-ticket-key 'ticket-key))   ; A2: self-contained resumption tickets
           'alpn (let ([sa (cx-ref context 'server-alpn)])
                   (if (pair? sa) sa alpn)))]))

(define (conn->ports i o conn context close? shutdown?)
  (define name (object-name i))
  ;; The two SSL ports share one transport: closing just the output port
  ;; must not FIN the underlying TCP stream while the input port is still
  ;; draining the response (servers treat an early client FIN as an abort),
  ;; so the original ports close only after BOTH SSL ports are closed.
  ;; The closed sides are bits in a box updated by compare-and-swap, not a
  ;; mutable field under a lock: a thread killed while closing one side
  ;; cannot leave a lock taken that the other side's close would wait for.
  ;; They are not a count: a port's close procedure can be called more than
  ;; once (by two threads that close it at the same time, or again after it
  ;; failed). The original ports are closed by every call that finds both
  ;; sides closed, so also after a thread was killed on the way there.
  (define closed-sides (box 0))
  (define (side-closed! side)
    (define both? (let loop ()
                    (define n0 (unbox closed-sides))
                    (define n (bitwise-ior n0 side))
                    (if (box-cas! closed-sides n0 n) (= n 3) (loop))))
    (when (and close? both?)
      (close-input-port i)
      (close-output-port o)))
  (define in (make-ssl-input conn name (lambda () (side-closed! 1))))
  (define out (make-ssl-output conn name (lambda () (side-closed! 2)) shutdown? close?))
  (define obj (ssl-port-obj conn context i o close? in out))
  (register-port! in obj) (register-port! out obj)
  (values in out))

;; ---- connect / listen / accept ----
;; (use i o) with the TCP ports of a new connection from (open), which are
;; closed when `use` escapes by an exception or a break: the caller never
;; sees them. open/enable-break is `open` in the variant that either opens
;; the ports or raises a break: with the breaks disabled otherwise, no break
;; can fall between the opening and the handler.
(define (call-with-new-ports open open/enable-break use)
  (define breaks? (break-enabled))
  (parameterize-break #f
    (define-values (i o) (if breaks? (open/enable-break) (open)))
    (with-handlers ([(lambda (e) #t) (lambda (e) (close-input-port i) (close-output-port o) (raise e))])
      (parameterize-break breaks? (use i o)))))

(define (ssl-connect host port [ctx-or-proto 'auto] #:alpn [alpn '()])
  (do-ssl-connect host port ctx-or-proto alpn tcp-connect))
(define (ssl-connect/enable-break host port [ctx-or-proto 'auto] #:alpn [alpn '()])
  (do-ssl-connect host port ctx-or-proto alpn tcp-connect/enable-break))

(define (do-ssl-connect host port ctx-or-proto alpn connect)
  (define ctx (if (ssl-context? ctx-or-proto) ctx-or-proto (ssl-make-client-context ctx-or-proto)))
  (call-with-new-ports
   (lambda () (connect host port)) (lambda () (tcp-connect/enable-break host port))
   (lambda (i o) (wrap-ports 'ssl-connect i o 'connect ctx 'auto #t #f error host alpn))))

(struct ssl-listener (tcp ctx)
  #:property prop:evt (lambda (l) (wrap-evt (ssl-listener-tcp l) (lambda (_) l))))

(define (ssl-listen port [backlog 4] [reuse? #f] [hostname #f] [ctx-or-proto 'auto])
  (unless ssl-available?
    (error 'ssl-listen "~a" ssl-load-fail-reason))
  (define ctx (if (ssl-context? ctx-or-proto) ctx-or-proto (ssl-make-server-context ctx-or-proto)))
  (ssl-listener (tcp-listen port backlog reuse? hostname) ctx))

(define (ssl-close l) (tcp-close (ssl-listener-tcp l)))

(define (do-accept who accept l)
  (call-with-new-ports
   (lambda () (accept (ssl-listener-tcp l))) (lambda () (tcp-accept/enable-break (ssl-listener-tcp l)))
   (lambda (i o) (wrap-ports who i o 'accept (ssl-listener-ctx l) 'auto #t #f error #f '()))))
(define (ssl-accept l) (do-accept 'ssl-accept tcp-accept l))
(define (ssl-accept/enable-break l) (do-accept 'ssl-accept/enable-break tcp-accept/enable-break l))

;; =====================================================================
;; Staged handshakes (design §17)
;; =====================================================================
;; The handshake stops where the peer's identity is settled -- its
;; certificate chain received and its possession of the leaf key proven
;; (CertificateVerify / ServerKeyExchange; on resumption, Finished) -- and
;; returns to the caller, which inspects the chain and then continues or
;; aborts. The context's verification switches, hostname check and
;; revocation check are not applied; the ssl-staged-... queries compute them
;; on request, with the same policy a plain handshake would use. The driver
;; itself stops at the machine's peer-identity event, so no thread is needed.
(struct ssl-staged (who mode conn context opts host i o close? shutdown? error/ssl
                        [state #:mutable]))   ; state: 'pending 'continued 'aborted

(define (ports->ssl-ports/staged i o
                                 #:mode [mode 'connect]
                                 #:context [ctx #f]
                                 #:encrypt [encrypt 'auto]
                                 #:close-original? [close? #f]
                                 #:shutdown-on-close? [shutdown? #f]
                                 #:error/ssl [error/ssl error]
                                 #:hostname [hostname #f]
                                 #:alpn [alpn '()])
  (stage 'ports->ssl-ports/staged i o mode ctx encrypt close? shutdown? error/ssl hostname alpn))

(define (ssl-connect/staged host port [ctx-or-proto 'auto] #:alpn [alpn '()])
  (define ctx (if (ssl-context? ctx-or-proto) ctx-or-proto (ssl-make-client-context ctx-or-proto)))
  (call-with-new-ports
   (lambda () (tcp-connect host port)) (lambda () (tcp-connect/enable-break host port))
   (lambda (i o) (stage 'ssl-connect/staged i o 'connect ctx 'auto #t #f error host alpn))))

(define (ssl-accept/staged l)
  (call-with-new-ports
   (lambda () (tcp-accept (ssl-listener-tcp l))) (lambda () (tcp-accept/enable-break (ssl-listener-tcp l)))
   (lambda (i o) (stage 'ssl-accept/staged i o 'accept (ssl-listener-ctx l) 'auto #t #f error #f '()))))

;; a failure before the decision point closes the original ports when they
;; are ours to close and raises as ports->ssl-ports would
(define (stage who i o mode ctx encrypt close? shutdown? error/ssl hostname alpn)
  (define (close-original!) (when close? (close-input-port i) (close-output-port o)))
  (with-handlers ([(lambda (e) #t) (lambda (e) (close-original!) (raise e))])
    (define context (handshake-context who mode ctx encrypt))
    (define opts (connection-opts mode context error/ssl hostname alpn #t))
    (define conn
      (with-handlers ([exn:fail? (lambda (e) (handshake-failed who mode error/ssl e))])
        (if (eq? mode 'connect)
            (driver-connect i o opts #:staged? #t)
            (driver-accept i o opts #:staged? #t))))
    (unless (dconn-staged-pending? conn)
      (error who "handshake finished without a decision point"))
    (ssl-staged who mode conn context opts hostname i o close? shutdown? error/ssl 'pending)))

(define (staged-once! who st next)
  (unless (eq? (ssl-staged-state st) 'pending)
    (error who "staged handshake already ~a" (ssl-staged-state st)))
  (set-ssl-staged-state! st next))
(define (staged-close-original! st)
  (when (ssl-staged-close? st)
    (close-input-port (ssl-staged-i st))
    (close-output-port (ssl-staged-o st))))

;; Continues the handshake; verified? is what ssl-peer-verified? reports.
;; Whatever ends it early, a break included, closes the original ports when
;; they are ours to close: the handshake can be neither continued nor aborted
;; after that. Breaks are disabled between the change of the state and the
;; handler that closes the ports.
(define (ssl-staged-continue! st #:verified? [verified? #t])
  (define breaks? (break-enabled))
  (parameterize-break #f
    (staged-once! 'ssl-staged-continue! st 'continued)
    (with-handlers ([(lambda (e) #t)
                     (lambda (e)
                       (staged-close-original! st)
                       (parameterize-break breaks?
                         (if (exn:fail? e)
                             (handshake-failed (ssl-staged-who st) (ssl-staged-mode st) (ssl-staged-error/ssl st) e)
                             (raise e))))])
      (parameterize-break breaks?
        (dconn-staged-continue! (ssl-staged-conn st) (and verified? #t)))))
  (conn->ports (ssl-staged-i st) (ssl-staged-o st) (ssl-staged-conn st) (ssl-staged-context st)
               (ssl-staged-close? st) (ssl-staged-shutdown? st)))

;; TLS alert descriptions a caller may abort with (RFC 8446 6.2, RFC 5246 7.2.2)
(define abort-alerts
  '((handshake-failure . 40) (bad-certificate . 42) (unsupported-certificate . 43)
    (certificate-revoked . 44) (certificate-expired . 45) (certificate-unknown . 46)
    (unknown-ca . 48) (access-denied . 49) (certificate-required . 116)))
(define abort-alert/c (apply or/c (map car abort-alerts)))

;; Sends `alert` to the peer and ends the handshake.
(define (ssl-staged-abort! st [alert 'bad-certificate] [message "rejected by the application"])
  (define breaks? (break-enabled))
  (parameterize-break #f
    (staged-once! 'ssl-staged-abort! st 'aborted)
    (dynamic-wind
     void
     (lambda ()
       (parameterize-break breaks?
         (dconn-staged-abort! (ssl-staged-conn st) (cdr (assq alert abort-alerts)) message)))
     (lambda () (staged-close-original! st)))))

;; findings, as the staged queries report them
(define ssl-finding? finding?)
(define ssl-finding-code finding-code)
(define ssl-finding-index finding-index)
(define ssl-finding-message finding-message)

;; ---- what the caller decides on ----
(define (staged-info st) (dconn-staged-info (ssl-staged-conn st)))
(define (ssl-staged-role st) (tls-peer-identity-role (staged-info st)))
(define (ssl-staged-peer-certificates st) (tls-peer-identity-peer-certs (staged-info st)))
(define (ssl-staged-resumed? st) (and (tls-peer-identity-resumed? (staged-info st)) #t))
(define (ssl-staged-protocol-version st) (tls-peer-identity-version (staged-info st)))
(define (ssl-staged-ocsp-response st) (tls-peer-identity-ocsp-staple (staged-info st)))
;; a client's: the host it connects to; a server's: the name the client asked for (SNI)
(define (ssl-staged-hostname st)
  (if (eq? (ssl-staged-mode st) 'connect)
      (ssl-staged-host st)
      (tls-peer-identity-server-name (staged-info st))))
(define (staged-purpose st) (if (eq? (ssl-staged-mode st) 'connect) 'server 'client))

;; Certification paths of the peer's chain to the trust anchors loaded into
;; `trust` (the handshake's context by default), each a list of DER
;; certificates, leaf first; the first is the one the library verifies.
;; When `trust` uses the system's trust evaluation and the system trusts the
;; chain, the path the system built comes after the others.
(define (ssl-staged-certificate-paths st #:trust [trust (ssl-staged-context st)] #:limit [limit 16])
  (define anchors (cx-ref trust 'trust-anchors))
  (define-values (paths failure truncated?)
    (chain-paths (ssl-staged-peer-certificates st) anchors
                 #:purpose (staged-purpose st) #:limit limit
                 #:path-signature-checks (cx-ref trust 'path-signature-checks)
                 #:path-steps (cx-ref trust 'path-steps)))
  (define system-path
    (and (memq 'system anchors)
         (< (length paths) limit)
         (let-values ([(ok? chain) (ssl-staged-system-trust st)])
           (and ok? (pair? chain) chain))))
  (if (and system-path (not (member system-path paths)))
      (append paths (list system-path))
      paths))

;; The system's own verdict on the peer's chain (macOS), whatever `trust`
;; has loaded: (values #t chain) with the chain the system built, leaf
;; first, or (values #f reason).
(define (ssl-staged-system-trust st)
  (system-trust-evaluate (ssl-staged-peer-certificates st)
                         #:purpose (staged-purpose st)
                         #:ocsp (ssl-staged-ocsp-response st)))

;; Every problem the library's checks find in one path: findings, '() for none.
(define (ssl-staged-path-findings st path #:trust [trust (ssl-staged-context st)])
  (path-findings path (cx-ref trust 'trust-anchors) #:purpose (staged-purpose st)))

;; Whether the leaf certificate matches `host` (RFC 6125): '() or one finding.
(define (ssl-staged-hostname-findings st [host (ssl-staged-hostname st)])
  (define certs (ssl-staged-peer-certificates st))
  (cond
    [(null? certs) (list (finding 'no-certificate 0 "peer sent no certificate"))]
    [(not host) (list (finding 'hostname 0 "no hostname to check"))]
    [else
     (with-handlers ([exn:fail? (lambda (e) (list (finding 'hostname 0 (exn-message e))))])
       (check-hostname (parse-certificate (car certs)) host)
       '())]))

;; What the library would do with the handshake's context -- the very
;; policy a non-staged handshake applies -- as a verdict ('accept,
;; 'accept-unverified: continue with ssl-peer-verified? #f, or 'reject) and,
;; for anything but 'accept, the reason.
(define (ssl-staged-recommendation st)
  (define info (staged-info st))
  (define decision ((make-policy (ssl-staged-role st) (ssl-staged-opts st)) info))
  (cond
    [(tls-reject? decision) (values 'reject (tls-reject-message decision))]
    [(tls-accept-verified? decision) (values 'accept #f)]
    [(null? (tls-peer-identity-peer-certs info))
     (values 'accept-unverified (if (eq? (ssl-staged-role st) 'client) "peer sent no certificate" "no client certificate"))]
    [else (values 'accept-unverified "peer certificate not verified")]))

;; How the connection of an SSL port stands: 'open; 'close-notify, the peer
;; ended it with a close_notify alert; 'eof, the transport ended without one,
;; so the data read may be incomplete; 'error, it ended with a fatal alert or
;; is unusable. An input port returns eof in the second and the third case.
(define (ssl-port-status p)
  (dconn-status (ssl-port-obj-conn (port-obj p))))

(define (ssl-abandon-port p)
  (define obj (port-obj p))
  (when obj
    (cond [(input-port? p) (close-input-port p)]
          [else
           ;; Abandon means: stop writing without a TLS shutdown, so the
           ;; peer keeps sending and the read direction stays usable
           ;; (net/http-client abandons the request side before reading).
           (dconn-abandon-write! (ssl-port-obj-conn obj))
           (close-output-port p)])))

(define (ssl-addresses p [port-numbers? #f])
  (define obj (port-obj p))
  (cond
    [(ssl-listener? p) (tcp-addresses (ssl-listener-tcp p) port-numbers?)]
    [obj (tcp-addresses (ssl-port-obj-in-orig obj) port-numbers?)]
    [else (error 'ssl-addresses "not an ssl port/listener")]))

;; ---- peer / info accessors ----
(define (ssl-get-alpn-selected p)
  (define obj (port-obj p)) (and obj (dconn-alpn (ssl-port-obj-conn obj))))
(define (ssl-protocol-version p)   ; 'tls13 / 'tls12, the ssl-protocol-symbol/c symbols
  (define obj (port-obj p)) (and obj (dconn-protocol (ssl-port-obj-conn obj))))
(define (peer-leaf p)
  (define obj (port-obj p))
  (define certs (and obj (dconn-peer-certs (ssl-port-obj-conn obj))))
  (and (pair? certs) (parse-certificate (car certs))))
;; The verification result belongs to the connection (recorded at the end of
;; its handshake), not to the context: changing the context's switches after
;; the fact does not change what was verified.
(define (ssl-peer-verified? p)
  (define obj (port-obj p))
  (and obj (dconn-verified? (ssl-port-obj-conn obj))))
;; The peer's certificate chain as it was presented (DER, leaf first; '()
;; when the peer sent none), and the path-validation result for it (a
;; `path-result` from validate-certificate-path in openssl/x509; #f when the
;; peer sent no certificate). They are available on every connection,
;; whatever the context's verification settings. On a resumed session they
;; are the original handshake's (the same result object, while the context
;; still keeps it; see the driver's result cache). The result reports what
;; was found; it does not change what ssl-peer-verified? says.
(define (ssl-peer-certificate-chain p)
  (define obj (port-obj p))
  (or (and obj (dconn-peer-certs (ssl-port-obj-conn obj))) '()))
(define (ssl-peer-verify-result p)
  (define obj (port-obj p))
  (and obj (dconn-verify-result (ssl-port-obj-conn obj))))
(define (ssl-peer-certificate-hostnames p)
  (define leaf (peer-leaf p))
  (if leaf
      (let ([san (certificate-san-dns leaf)])
        (if (pair? san) san
            (let ([cn (assoc "2.5.4.3" (certificate-subject leaf))])
              (if cn (list (bytes->string/latin-1 (cdr cn))) '()))))
      '()))
(define (ssl-peer-check-hostname p host)
  (define leaf (peer-leaf p))
  (and leaf (with-handlers ([exn:fail? (lambda (_) #f)]) (check-hostname leaf host) #t)))
;; Names are rendered as `X509_NAME_oneline` did ("/C=US/O=.../CN=..."),
;; the form the libssl-based implementation returned and callers compare
;; against.
(define (name->oneline name-alist)
  (apply string-append
         (for/list ([kv (in-list name-alist)])
           (string-append "/" (oneline-attr (car kv)) "=" (bytes->string/latin-1 (cdr kv))))))
(define (oneline-attr oid)
  (case oid
    [("2.5.4.3") "CN"] [("2.5.4.4") "SN"] [("2.5.4.5") "serialNumber"]
    [("2.5.4.6") "C"] [("2.5.4.7") "L"] [("2.5.4.8") "ST"] [("2.5.4.9") "street"]
    [("2.5.4.10") "O"] [("2.5.4.11") "OU"] [("2.5.4.12") "title"]
    [("2.5.4.17") "postalCode"] [("2.5.4.42") "GN"] [("2.5.4.46") "dnQualifier"]
    [("1.2.840.113549.1.9.1") "emailAddress"]
    [("0.9.2342.19200300.100.1.25") "DC"] [("0.9.2342.19200300.100.1.1") "UID"]
    [else oid]))
(define (ssl-peer-subject-name p)
  (define leaf (peer-leaf p))
  (and leaf (string->bytes/utf-8 (name->oneline (certificate-subject leaf)))))
(define (ssl-peer-issuer-name p)
  (define leaf (peer-leaf p))
  (and leaf (string->bytes/utf-8 (name->oneline (certificate-issuer leaf)))))

(define (ssl-channel-binding p kind)
  (define obj (port-obj p))
  (unless obj (error 'ssl-channel-binding "not an SSL port"))
  (dconn-channel-binding (ssl-port-obj-conn obj) kind))

;; RFC 8446 §4.6.3: rotate this connection's TLS 1.3 keys and ask the peer to too.
(define (ssl-key-update! p)
  (define obj (port-obj p))
  (unless obj (error 'ssl-key-update! "not an SSL port"))
  (dconn-request-key-update (ssl-port-obj-conn obj)))
;; RFC 9266 §3, as documented: tls-exporter for TLS 1.3, tls-unique for TLS 1.2
(define (ssl-default-channel-binding p)
  (define kind (if (eq? (ssl-protocol-version p) 'tls12) 'tls-unique 'tls-exporter))
  (list kind (ssl-channel-binding p kind)))

;; ---- misc provides expected by consumers ----
;; #f on builds without librktcrypto (Windows): `net/http-client` then
;; falls back to the platform TLS (win32-ssl/SChannel) for https.
(define ssl-available? rktcrypto-available?)
(define ssl-load-fail-reason
  (if ssl-available?
      #f
      "librktcrypto is not part of this Racket build, so the openssl module's TLS is unavailable"))
;; Protocol enumerations (functions, matching the historical API): every
;; symbol a context can be made with (see make-config-from and new-context).
;; 'tls and 'tls11 are in the list because they are accepted, as requests
;; for TLS 1.2 alone; the engine has no TLS 1.0 or 1.1.
(define the-supported-protocols '(secure auto sslv2-or-v3 tls tls11 tls12 tls13))
(define (supported-client-protocols) the-supported-protocols)
(define (supported-server-protocols) the-supported-protocols)
(define (ssl-max-client-protocol) 'tls13)
(define (ssl-max-server-protocol) 'tls13)
(define ssl-dh4096-param-bytes #"")   ; as with libssl: deprecated, kept for callers that pass it along

(provide
 ssl-dh4096-param-bytes
 (rename-out [protocol-symbol/c ssl-protocol-symbol/c])
 ssl-max-client-protocol ssl-max-server-protocol
 supported-client-protocols supported-server-protocols
 (contract-out
  [ssl-available? boolean?]
  [ssl-load-fail-reason (or/c #f string?)]
  [ssl-make-client-context (->* () (protocol-symbol/c
                                     #:private-key (or/c (list/c 'pem path-string?) (list/c 'pem-data bytes?) (list/c 'der path-string?) #f)
                                     #:certificate-chain (or/c path-string? #f)) ssl-client-context?)]
  [ssl-secure-client-context (c-> ssl-client-context?)]
  [ssl-make-server-context (->* () (protocol-symbol/c
                                     #:private-key (or/c (list/c 'pem path-string?) (list/c 'pem-data bytes?) (list/c 'der path-string?) #f)
                                     #:certificate-chain (or/c path-string? #f)) ssl-server-context?)]
  [ssl-server-context-enable-dhe! (->* (ssl-server-context?) ((or/c 'auto path-string? bytes?)) void?)]
  [ssl-server-context-enable-ecdhe! (->* (ssl-server-context?) (symbol?) void?)]
  [ssl-client-context? (c-> any/c boolean?)]
  [ssl-server-context? (c-> any/c boolean?)]
  [ssl-context? (c-> any/c boolean?)]
  [ssl-load-certificate-chain! (c-> (or/c ssl-context? ssl-listener?) path-string? void?)]
  [ssl-load-private-key! (->* ((or/c ssl-context? ssl-listener?) (or/c path-string? (list/c 'data bytes?))) (any/c any/c #:password (or/c string? bytes? #f)) void?)]
  [ssl-load-pkcs12! (->* ((or/c ssl-context? ssl-listener?) (or/c path-string? (list/c 'data bytes?))) (#:password (or/c string? bytes? #f)) void?)]
  [ssl-load-verify-root-certificates! (c-> (or/c ssl-context? ssl-listener? ssl-port?) path-string? void?)]
  [ssl-load-distrusted-certificates! (c-> (or/c ssl-context? ssl-listener? ssl-port?) path-string? void?)]
  [ssl-load-verify-source! (->* (ssl-context? verify-source/c) (#:try? any/c) void?)]
  [ssl-load-suggested-certificate-authorities! (c-> (or/c ssl-context? ssl-listener?) path-string? void?)]
  [ssl-set-ciphers! (c-> ssl-context? string? void?)]
  [ssl-set-server-name-identification-callback! (c-> ssl-server-context? (c-> string? (or/c ssl-server-context? #f)) void?)]
  [ssl-set-server-alpn! (->* [ssl-server-context? (listof alpn-protocol-bytes/c)] [boolean?] void?)]
  [ssl-seal-context! (c-> ssl-context? void?)]
  [ssl-default-verify-sources (parameter/c (listof verify-source/c))]
  [ssl-load-default-verify-sources! (c-> ssl-context? void?)]
  [ssl-set-verify! (c-> (or/c ssl-context? ssl-listener? ssl-port?) any/c void?)]
  [ssl-try-verify! (c-> (or/c ssl-context? ssl-listener? ssl-port?) any/c void?)]
  [ssl-set-verify-hostname! (c-> ssl-context? any/c void?)]
  [ssl-set-peer-limits! (->* ((or/c ssl-context? ssl-listener?))
                             (#:path-signature-checks work-limit/c
                              #:path-steps work-limit/c
                              #:client-auth-requests work-limit/c
                              #:handshake-message-bytes (or/c exact-positive-integer? +inf.0))
                             void?)]
  [ssl-set-keylogger! (c-> ssl-context? (or/c #f logger?) void?)]
  [ssl-set-revocation-check! (c-> ssl-context? any/c void?)]
  [ssl-set-ocsp-staple! (c-> ssl-context? bytes? void?)]
  [ssl-peer-verified? (c-> ssl-port? boolean?)]
  [ssl-peer-certificate-chain (c-> ssl-port? (listof bytes?))]
  [ssl-peer-verify-result (c-> ssl-port? (or/c path-result? #f))]
  [ssl-peer-certificate-hostnames (c-> ssl-port? (listof string?))]
  [ssl-peer-check-hostname (c-> ssl-port? string? boolean?)]
  [ssl-peer-subject-name (c-> ssl-port? (or/c bytes? #f))]
  [ssl-peer-issuer-name (c-> ssl-port? (or/c bytes? #f))]
  [ssl-channel-binding (c-> ssl-port? (or/c 'tls-exporter 'tls-unique 'tls-server-end-point) bytes?)]
  [ssl-default-channel-binding (c-> ssl-port? (list/c symbol? bytes?))]
  [ssl-key-update! (c-> ssl-port? void?)]
  [ssl-protocol-version (c-> ssl-port? (or/c symbol? #f))]
  [ssl-get-alpn-selected (c-> ssl-port? (or/c bytes? #f))]
  [ports->ssl-ports (->* [input-port? output-port?]
                         [#:mode (or/c 'connect 'accept)
                          #:context ssl-context?
                          #:encrypt protocol-symbol/c
                          #:close-original? any/c
                          #:shutdown-on-close? any/c
                          #:error/ssl procedure?
                          #:hostname (or/c string? #f)
                          #:alpn (listof alpn-protocol-bytes/c)]
                         (values input-port? output-port?))]
  [ssl-listen (->* [listen-port-number?] [exact-nonnegative-integer? any/c (or/c string? #f)
                    (or/c ssl-server-context? protocol-symbol/c)] ssl-listener?)]
  [ssl-close (c-> ssl-listener? void?)]
  [ssl-accept (c-> ssl-listener? (values input-port? output-port?))]
  [ssl-accept/enable-break (c-> ssl-listener? (values input-port? output-port?))]
  [ssl-connect (->* [string? (integer-in 1 (sub1 (expt 2 16)))]
                    [(or/c ssl-client-context? protocol-symbol/c) #:alpn (listof alpn-protocol-bytes/c)]
                    (values input-port? output-port?))]
  [ssl-connect/enable-break (->* [string? (integer-in 1 (sub1 (expt 2 16)))]
                                 [(or/c ssl-client-context? protocol-symbol/c) #:alpn (listof alpn-protocol-bytes/c)]
                                 (values input-port? output-port?))]
  ;; staged handshakes
  [ssl-staged? (c-> any/c boolean?)]
  [ports->ssl-ports/staged (->* [input-port? output-port?]
                                [#:mode (or/c 'connect 'accept)
                                 #:context ssl-context?
                                 #:encrypt protocol-symbol/c
                                 #:close-original? any/c
                                 #:shutdown-on-close? any/c
                                 #:error/ssl procedure?
                                 #:hostname (or/c string? #f)
                                 #:alpn (listof alpn-protocol-bytes/c)]
                                ssl-staged?)]
  [ssl-connect/staged (->* [string? (integer-in 1 (sub1 (expt 2 16)))]
                           [(or/c ssl-client-context? protocol-symbol/c) #:alpn (listof alpn-protocol-bytes/c)]
                           ssl-staged?)]
  [ssl-accept/staged (c-> ssl-listener? ssl-staged?)]
  [ssl-staged-continue! (->* [ssl-staged?] [#:verified? any/c] (values input-port? output-port?))]
  [ssl-staged-abort! (->* [ssl-staged?] [abort-alert/c string?] void?)]
  [ssl-staged-role (c-> ssl-staged? (or/c 'client 'server))]
  [ssl-staged-context (c-> ssl-staged? ssl-context?)]
  [ssl-staged-peer-certificates (c-> ssl-staged? (listof bytes?))]
  [ssl-staged-resumed? (c-> ssl-staged? boolean?)]
  [ssl-staged-protocol-version (c-> ssl-staged? (or/c 'tls13 'tls12))]
  [ssl-staged-hostname (c-> ssl-staged? (or/c string? #f))]
  [ssl-staged-ocsp-response (c-> ssl-staged? (or/c bytes? #f))]
  [ssl-staged-certificate-paths (->* [ssl-staged?] [#:trust ssl-context? #:limit exact-positive-integer?]
                                     (listof (listof bytes?)))]
  [ssl-staged-path-findings (->* [ssl-staged? (non-empty-listof bytes?)] [#:trust ssl-context?]
                                 (listof ssl-finding?))]
  [ssl-staged-hostname-findings (->* [ssl-staged?] [(or/c string? #f)] (listof ssl-finding?))]
  [ssl-staged-system-trust (c-> ssl-staged? (values boolean? (or/c (listof bytes?) string?)))]
  [ssl-staged-recommendation (c-> ssl-staged? (values (or/c 'accept 'accept-unverified 'reject)
                                                      (or/c string? #f)))]
  [ssl-finding? (c-> any/c boolean?)]
  [ssl-finding-code (c-> ssl-finding? symbol?)]
  [ssl-finding-index (c-> ssl-finding? exact-nonnegative-integer?)]
  [ssl-finding-message (c-> ssl-finding? string?)]
  [ssl-listener? (c-> any/c boolean?)]
  [ssl-addresses (->* [(or/c ssl-listener? ssl-port?)] [any/c] any)]
  [ssl-abandon-port (c-> ssl-port? void?)]
  [ssl-port-status (c-> ssl-port? (or/c 'open 'close-notify 'eof 'error))]
  [ssl-port? (c-> any/c boolean?)]))
