#lang racket/base
;; Public keys, certificates and signatures as SSH encodes them (RFC 4253 §6.6, RFC 5656 §3, RFC 8332,
;; RFC 8709, OpenSSH PROTOCOL.certkeys and PROTOCOL.u2f). The hybrid keys: composite.rkt.

(require racket/list
         racket/string
         "../../crypto/util/interface.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt"
         "composite.rkt")

(provide (struct-out ssh-public)
         (struct-out ssh-cert)
         parse-public-blob
         crypto-key->public
         signature-algorithm->key-type
         algorithm-certificate?
         algorithm-certificate
         algorithm-plain
         algorithms-for-key
         make-signature
         encode-signature
         verify-signature
         (struct-out signature-info)
         public-rsa-bits
         key-problem
         public-fingerprint
         certificate-problem
         pattern-match?
         base64)

;; type: the key's own type name, without the suffix of certificates; blob: as sent (a certificate's whole
;; blob); key: for ssh-crypto-verify; application: of a security key, else #f; cert: an ssh-cert or #f
(struct ssh-public (type blob key application cert) #:transparent)
;; kind: 'user | 'host; after, before: seconds since 1970, valid from after until before (exclusive);
;; critical, extensions: hashes from names to data; ca: ssh-public; signed: what the CA signed
(struct ssh-cert (serial kind id principals after before critical extensions ca signed signature) #:transparent)

(define (malformed what) (ssh-fail DISCONNECT-PROTOCOL-ERROR "malformed ~a" what))

(define CERT "-cert-v01@openssh.com")
;; types without a vendor's name have certificates without one, in the same format (draft-ietf-sshm-cert)
(define (algorithm-certificate? name)
  (or (hash-has-key? composite-certificates name)
      (and (string-suffix? name CERT)
           ;; what OpenSSH 10.4 and 10.5 used belongs to their own key type
           (not (hash-has-key? composite-types (substring name 0 (- (string-length name) (string-length CERT))))))))
(define composite-certificates (for/hash ([name (in-hash-keys composite-types)]) (values (string-append name "-cert") name)))
;; "ssh-ed25519-cert-v01@openssh.com" -> "ssh-ed25519"; security keys: "sk-ssh-ed25519-cert-v01@openssh.com" ->
;; "sk-ssh-ed25519@openssh.com"
(define (algorithm-plain name)
  (cond
    [(hash-ref composite-certificates name #f)]
    [(algorithm-certificate? name)
     (define base (substring name 0 (- (string-length name) (string-length CERT))))
     (if (or (string-prefix? base "sk-") (string-prefix? base "webauthn-sk-")) (string-append base "@openssh.com") base)]
    [else name]))

;; signature algorithm -> the key type it is made with
(define (signature-algorithm->key-type name)
  (define plain (algorithm-plain name))
  (cond
    [(member plain '("rsa-sha2-256" "rsa-sha2-512")) "ssh-rsa"]
    [(hash-ref webauthn-algorithms plain #f)]
    [else plain]))

(define curves (hash "ecdsa-sha2-nistp256" '(p256 #"nistp256" 65) "ecdsa-sha2-nistp384" '(p384 #"nistp384" 97)
                     "ecdsa-sha2-nistp521" '(p521 #"nistp521" 133)))
;; a security key's own type names -> the curve it carries (PROTOCOL.u2f)
(define sk-curves '(("sk-ecdsa-sha2-nistp256@openssh.com" . "ecdsa-sha2-nistp256")
                    ("sk-ecdsa-sha2-nistp384@openssh.com" . "ecdsa-sha2-nistp384")))
;; A key enrolled in a browser signs over WebAuthn's clientData instead of the data itself; the key is the
;; same, so these are signature algorithm names only, never key types (PROTOCOL.u2f, "webauthn-sk-ecdsa-*").
(define webauthn-algorithms
  (for/hash ([p (in-list sk-curves)]) (values (string-append "webauthn-" (car p)) (car p))))

;; "ssh-ed25519" -> "ssh-ed25519-cert-v01@openssh.com"; the inverse of algorithm-plain
(define (algorithm-certificate name)
  (if (hash-has-key? composite-types name)
      (string-append name "-cert")
      (string-append (car (regexp-match #rx"^[^@]*" name)) CERT)))

;; signature algorithms for a public key, preferred first; the certificate forms for a certificate
(define (algorithms-for-key pub)
  (define plain (if (equal? "ssh-rsa" (ssh-public-type pub)) '("rsa-sha2-512" "rsa-sha2-256") (list (ssh-public-type pub))))
  (if (ssh-public-cert pub) (map algorithm-certificate plain) plain))

;; the key fields that follow the type name -> (values key application)
(define (read-key-fields r type)
  (define (point curve)
    (unless (equal? (rd-string r) (cadr curve)) (malformed "public key"))
    (define q (rd-string r))
    (unless (and (= (bytes-length q) (caddr curve)) (= 4 (bytes-ref q 0))) (malformed "public key"))
    (list (car curve) q))
  (define (edwards)
    (define q (rd-string r))
    (unless (= 32 (bytes-length q)) (malformed "public key"))
    (list 'ed25519 q))
  (cond
    [(equal? type "ssh-ed25519") (values (edwards) #f)]
    [(equal? type "ssh-rsa")
     (define e (rd-mpint-bytes r)) (define n (rd-mpint-bytes r))
     ;; bounds for the C side: an odd exponent of at most 64 bits, an odd modulus of 1024 to 16384 bits
     (unless (and (<= 1 (bytes-length e) 8) (odd? (bytes-ref e (sub1 (bytes-length e)))) (> (bytes->nat e) 1)
                  (<= 128 (bytes-length n) 2048) (odd? (bytes-ref n (sub1 (bytes-length n)))))
       (malformed "RSA public key"))
     (values (list 'rsa e n) #f)]
    [(hash-ref curves type #f) => (lambda (curve) (values (point curve) #f))]
    [(equal? type "sk-ssh-ed25519@openssh.com") (let* ([k (edwards)] [app (rd-string r)]) (values k app))]
    [(assoc type sk-curves)
     => (lambda (p) (let* ([k (point (hash-ref curves (cdr p)))] [app (rd-string r)]) (values k app)))]
    [(hash-ref composite-types type #f)
     => (lambda (t) (values (list t (or (wire->composite-public t (rd-string r)) (malformed "public key"))) #f))]
    [else (ssh-fail DISCONNECT-PROTOCOL-ERROR "unsupported key type ~a" type)]))

(define (options bs)
  (define r (make-reader bs))
  (let loop ([acc (hash)] [last #f])
    (cond
      [(zero? (reader-left r)) acc]
      [else
       (define name (rd-text r)) (define data (rd-string r))
       ;; in order, without duplicates
       (when (and last (not (string<? last name))) (malformed "certificate options"))
       (loop (hash-set acc name data) name)])))

(define (parse-public-blob blob)
  (define r (make-reader blob))
  (define name (rd-text r))
  (cond
    [(algorithm-certificate? name)
     (define type (algorithm-plain name))
     (rd-string r)                        ; nonce
     (define-values (key app) (read-key-fields r type))
     (define serial (rd-u64 r))
     (define kind (case (rd-u32 r) [(1) 'user] [(2) 'host] [else (malformed "certificate kind")]))
     (define id (rd-string r))
     (define principals
       (let ([p (make-reader (rd-string r))]) (let loop () (if (zero? (reader-left p)) '() (let ([s (rd-text p)]) (cons s (loop)))))))
     (define after (rd-u64 r)) (define before (rd-u64 r))
     (define critical (options (rd-string r)))
     (define extensions (options (rd-string r)))
     (rd-string r)                        ; reserved
     (define ca-blob (rd-string r))
     (define signed (subbytes blob 0 (reader-pos r)))
     (define signature (rd-string r))
     (rd-end r)
     (define ca-type (rd-text (make-reader ca-blob)))
     (when (algorithm-certificate? ca-type) (malformed "certificate: signed by a certificate"))
     (ssh-public type blob key app
                 (ssh-cert serial kind id principals after before critical extensions (parse-public-blob ca-blob) signed signature))]
    [else
     (define-values (key app) (read-key-fields r name))
     (rd-end r)
     (ssh-public name blob key app #f)]))

;; the public half (from ssh-crypto-public-key) as an ssh-public
(define (crypto-key->public key)
  (define-values (type fields)
    (case (car key)
      [(ed25519) (values "ssh-ed25519" (sstring (cadr key)))]
      [(rsa) (values "ssh-rsa" (bytes-append (mpint-bytes (cadr key)) (mpint-bytes (caddr key))))]
      [(mldsa44-ed25519 mldsa87-p384) (values (composite-type-name (car key)) (sstring (composite-public->wire (car key) (cadr key))))]
      [else
       (define type (case (car key) [(p256) "ecdsa-sha2-nistp256"] [(p384) "ecdsa-sha2-nistp384"] [(p521) "ecdsa-sha2-nistp521"]))
       (values type (bytes-append (sstring (cadr (hash-ref curves type))) (sstring (cadr key))))]))
  (ssh-public type (bytes-append (sstring type) fields) key #f #f))

(define (public-rsa-bits pub)
  (and (equal? "ssh-rsa" (ssh-public-type pub)) (integer-length (bytes->nat (caddr (ssh-public-key pub))))))

;; -> #f, or a string that says why the library cannot make or check signatures of this key
(define (key-problem crypto pub) ((ssh-crypto-key-problem crypto) (ssh-public-key pub)))

;; ---- signatures

(define (scheme-of algorithm)
  (cond [(member algorithm '("ssh-ed25519" "sk-ssh-ed25519@openssh.com")) 'ed25519]
        [(equal? algorithm "rsa-sha2-256") 'rsa-sha256]
        [(equal? algorithm "rsa-sha2-512") 'rsa-sha512]
        [(or (hash-ref curves algorithm #f) (assoc algorithm sk-curves) (hash-ref webauthn-algorithms algorithm #f)) 'ecdsa]
        [else (hash-ref composite-types algorithm #f)]))

;; raw: as ssh-crypto-sign gives it -> the signature blob
(define (encode-signature algorithm raw)
  (define plain (algorithm-plain algorithm))
  (bytes-append
   (sstring plain)
   (sstring (case (scheme-of plain)
              [(ecdsa)
               (define n (quotient (bytes-length raw) 2))
               (bytes-append (mpint-bytes (subbytes raw 0 n)) (mpint-bytes (subbytes raw n)))]
              [(mldsa44-ed25519 mldsa87-p384) (composite-signature->wire (scheme-of plain) raw)]
              [else raw]))))
;; private: a private key of ssh-crypto; algorithm: may be a certificate's
(define (make-signature crypto private algorithm data)
  (encode-signature algorithm ((ssh-crypto-sign crypto) (scheme-of (algorithm-plain algorithm)) private data)))

;; what a valid signature says besides being valid. flags and counter: of a security key (bit 0: the
;; user was present, bit 2: the user was verified), else #f. origin, client-data and extensions: of a
;; WebAuthn signature, else #f -- origin is the page the browser signed for, as the browser wrote it
;; and as the signature covers it, client-data is WebAuthn's own JSON with that origin and the
;; challenge inside, and extensions is the authenticator's extension data, empty unless flag 7 is set.
;; Nothing here is judged: which origins a key may be used from is the caller's policy, as it is in
;; OpenSSH, which checks the same signature and keeps none of this.
(struct signature-info (flags counter origin client-data extensions) #:transparent)

;; -> signature-info, or #f. algorithm: the negotiated or announced one, which the signature must be
;; made with. A security key's signature without user presence is returned as valid with bit 0 clear:
;; whether that is enough is the caller's policy.
(define (verify-signature crypto pub algorithm data blob)
  (with-handlers ([exn:fail:ssh? (lambda (e) #f)])
    (define plain (algorithm-plain algorithm))
    (define scheme (scheme-of plain))
    (define r (make-reader blob))
    (define key (ssh-public-key pub))
    (and scheme
         (equal? (signature-algorithm->key-type algorithm) (ssh-public-type pub))
         (equal? (rd-text r) plain)
         (let* ([body (rd-string r)]
                [sk? (and (ssh-public-application pub) #t)]
                [flags (and sk? (rd-u8 r))]
                [counter (and sk? (rd-u32 r))]
                [web? (and (hash-ref webauthn-algorithms plain #f) #t)]
                [origin (and web? (rd-text r))]
                [client-data (and web? (rd-string r))]
                [extensions (if web? (rd-string r) #"")]
                [sha256 (lambda (b) ((ssh-crypto-digest crypto) 'sha256 b))])
           (rd-end r)
           (define raw
             (case scheme
               [(ecdsa)
                (define n (case (car key) [(p256) 32] [(p384) 48] [else 66]))
                (define s (make-reader body))
                (define a (left-pad (rd-mpint-bytes s) n)) (define b (left-pad (rd-mpint-bytes s) n))
                (rd-end s)
                (and a b (bytes-append a b))]
               [(ed25519) body]
               [(mldsa44-ed25519 mldsa87-p384) (wire->composite-signature scheme body)]
               ;; some signers drop leading zeros
               [else (left-pad body (bytes-length (caddr key)))]))
;; PROTOCOL.u2f: the browser signs its own clientData, whose preamble must carry this very data as the
           ;; challenge and the origin as sent. The attested-data bit may not be set, and the extension-data bit
           ;; says whether extensions follow.
           (define web-ok?
             (and web?
                  (not (regexp-match? #rx"\"" origin))
                  (zero? (bitwise-and flags #x40))
                  (eq? (zero? (bitwise-and flags #x80)) (zero? (bytes-length extensions)))
                  (let ([preamble (bytes-append #"{\"type\":\"webauthn.get\",\"challenge\":\""
                                                (string->bytes/latin-1 (base64 data #:pad? #f #:url? #t))
                                                #"\",\"origin\":\"" (string->bytes/utf-8 origin) #"\"")])
                    (and (>= (bytes-length client-data) (bytes-length preamble))
                         (equal? preamble (subbytes client-data 0 (bytes-length preamble)))))))
           (define message
             (cond
               [web? (bytes-append (sha256 (ssh-public-application pub)) (bytes flags) (u32 counter) extensions (sha256 client-data))]
               [sk? (bytes-append (sha256 (ssh-public-application pub)) (bytes flags) (u32 counter) (sha256 data))]
               [else data]))
           (and raw (or (not web?) web-ok?) ((ssh-crypto-verify crypto) scheme key message raw)
                (signature-info flags counter origin (and web? client-data) (and web? extensions)))))))

;; ---- certificates

;; Is this certificate usable now, as `kind`, for `principal` (a host name or a user name)? -> #f, or a
;; string that says what is wrong. Whether the CA is trusted is the caller's question; the answer here
;; covers the CA's signature. known-critical: names of critical options the caller enforces.
(define (certificate-problem crypto pub kind principal now-seconds #:known-critical [known '()] #:min-rsa-bits [min-rsa 2048])
  (define c (ssh-public-cert pub))
  (define ca (ssh-cert-ca c))
  (define ca-algorithm
    (with-handlers ([exn:fail:ssh? (lambda (e) "")]) (rd-text (make-reader (ssh-cert-signature c)))))
  (cond
    [(not (eq? kind (ssh-cert-kind c))) (format "it is not a ~a certificate" kind)]
    [(and (public-rsa-bits ca) (< (public-rsa-bits ca) min-rsa)) "its CA key is too short"]
    [(key-problem crypto ca) => (lambda (p) (string-append "its CA key cannot be used: " p))]
    ;; before anything else in it is looked at: until here it can be from anyone
    [(not (verify-signature crypto ca ca-algorithm (ssh-cert-signed c) (ssh-cert-signature c)))
     "its signature is invalid"]
    [(< now-seconds (ssh-cert-after c)) "it is not valid yet"]
    [(>= now-seconds (ssh-cert-before c)) "it has expired"]
    ;; an empty list means any name; OpenSSH refuses it for hosts and users alike
    [(null? (ssh-cert-principals c)) "it names no principals"]
    [(not (for/or ([p (ssh-cert-principals c)])
            (if (eq? kind 'host) (pattern-match? p principal) (string=? p principal))))
     (format "it is not for ~a" principal)]
    [(for/first ([k (in-hash-keys (ssh-cert-critical c))] #:unless (member k known)) k)
     => (lambda (k) (format "it has the unsupported critical option ~a" k))]
    [(and (public-rsa-bits pub) (< (public-rsa-bits pub) min-rsa)) "its key is too short"]
    [(key-problem crypto pub) => (lambda (p) (string-append "its key cannot be used: " p))]
    [else #f]))

;; "*.example.com" in host certificates; * and ? as in known_hosts
(define (pattern-match? pattern name)
  (define p (string-downcase pattern)) (define s (string-downcase name))
  (define pn (string-length p)) (define sn (string-length s))
  ;; star, back: where to go on after a mismatch, behind the last * with one character more given to it. Earlier stars
  ;; need no second try, so the time is at most the product of the lengths.
  (let loop ([i 0] [j 0] [star #f] [back 0])
    (cond
      [(and (< i pn) (char=? #\* (string-ref p i))) (loop (add1 i) j (add1 i) j)]
      [(= j sn) (= i pn)]
      [(and (< i pn) (let ([c (string-ref p i)]) (or (char=? c #\?) (char=? c (string-ref s j))))) (loop (add1 i) (add1 j) star back)]
      [star (loop star (add1 back) star (add1 back))]
      [else #f])))

;; ---- fingerprints

(define alphabet #"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
(define url-alphabet #"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
(define (base64 bs #:pad? [pad? #t] #:url? [url? #f])
  (define n (bytes-length bs))
  (define (at i) (if (< i n) (bytes-ref bs i) 0))
  (define out (open-output-bytes))
  (for ([i (in-range 0 n 3)])
    (define v (+ (* 65536 (at i)) (* 256 (at (+ i 1))) (at (+ i 2))))
    (define have (min 3 (- n i)))
    (for ([k 4])
      (cond [(<= k have) (write-byte (bytes-ref (if url? url-alphabet alphabet) (bitwise-and 63 (arithmetic-shift v (* -6 (- 3 k))))) out)]
            [pad? (write-bytes #"=" out)])))
  (bytes->string/latin-1 (get-output-bytes out)))

;; as ssh-keygen -l shows it; a certificate has the fingerprint of its key
(define (public-fingerprint crypto pub)
  (define blob (if (ssh-public-cert pub) (plain-blob pub) (ssh-public-blob pub)))
  (string-append "SHA256:" (base64 ((ssh-crypto-digest crypto) 'sha256 blob) #:pad? #f)))
(define (plain-blob pub)
  (cond
    [(ssh-public-application pub)
     => (lambda (app)
          (define key (ssh-public-key pub))
          (bytes-append (sstring (ssh-public-type pub))
                        (if (eq? 'ed25519 (car key)) #"" (sstring (cadr (hash-ref curves (cdr (assoc (ssh-public-type pub) sk-curves))))))
                        (sstring (cadr key)) (sstring app)))]
    [else (ssh-public-blob (crypto-key->public (ssh-public-key pub)))]))
