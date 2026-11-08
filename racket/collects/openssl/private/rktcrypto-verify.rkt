#lang racket/base

;; Signature verification for TLS: the CertificateVerify handshake message,
;; the X.509 certificate-chain path validation, and RFC 6125 hostname
;; matching. All the arithmetic (RSA, ECDSA, Ed25519) runs in the rktcrypto
;; C library; this module dispatches on the TLS SignatureScheme / X.509
;; signature OID and enforces the policy checks around it.

(require "rktcrypto-ffi.rkt"
         "rktcrypto-x509.rkt"
         racket/string
         racket/list)

(provide verify-certificate-verify
         verify-signature-over
         verify-chain-and-host
         verify-chain
         check-hostname
         (struct-out exn:tls:verify)
         ;; result layer
         validate-certificate-path
         validate-certificate-path/legacy
         raise-first-problem
         path-result-valid?
         (struct-out path-result)
         (struct-out path-entry)
         (struct-out path-anchor)
         (struct-out path-finding)
         (struct-out path-problem))

(struct exn:tls:verify exn:fail () #:transparent)
(define (verify-error fmt . args)
  (raise (exn:tls:verify (apply format fmt args) (current-continuation-marks))))

(define (be->int bs [s 0] [e (bytes-length bs)])
  (let loop ([i s] [a 0]) (if (= i e) a (loop (add1 i) (+ (* a 256) (bytes-ref bs i))))))

;; ---- SignatureScheme -> verify a signature over `content` with `pub` ----
;; pub is a `pubkey` struct from rktcrypto-x509.
(define (verify-signature-over scheme pub content sig)
  (case scheme
    ;; RSASSA-PKCS1-v1_5
    [(#x0401) (rsa-verify pub 0 SHA256 content sig)]
    [(#x0501) (rsa-verify pub 0 SHA384 content sig)]
    [(#x0601) (rsa-verify pub 0 SHA512 content sig)]
    ;; RSASSA-PSS
    [(#x0804) (rsa-verify pub 1 SHA256 content sig)]
    [(#x0805) (rsa-verify pub 1 SHA384 content sig)]
    [(#x0806) (rsa-verify pub 1 SHA512 content sig)]
    ;; ECDSA: the scheme names the hash; the curve is the key's (in TLS 1.2
    ;; any curve may be used with any hash; TLS 1.3 pins the pairing, which
    ;; verify-certificate-verify enforces)
    [(#x0403) (ec-verify pub content sig SHA256)]
    [(#x0503) (ec-verify pub content sig SHA384)]
    [(#x0603) (ec-verify pub content sig SHA512)]
    ;; EdDSA
    [(#x0807) (ed25519-verify* pub content sig)]
    [else (verify-error "unsupported signature scheme 0x~x" scheme)]))

(define (rsa-verify pub pss alg content sig)
  (unless (eq? (pubkey-type pub) 'rsa) (verify-error "RSA scheme with non-RSA key"))
  (define n (pubkey-rsa-n pub))
  (define e (pubkey-rsa-e pub))
  (eqv? 1 (rktcrypto_rsa_verify_msg pss alg n (bytes-length n) e (bytes-length e)
                                    content (bytes-length content) sig (bytes-length sig))))

;; ECDSA signature in TLS/X.509 is DER SEQUENCE{ r, s }; convert to raw r||s.
;; STRICT DER per X.690/Wycheproof: rejects indefinite length, non-minimal
;; length octets, trailing garbage, empty/negative/non-minimal INTEGERs, and any
;; leftover bytes — a lenient parser accepts these and permits signature
;; malleability (Wycheproof ecdsa_secp256r1: 22 such "invalid" vectors).
(define (ecdsa-der->raw sig fb)
  (define n (bytes-length sig))
  (define (u8 i) (if (< i n) (bytes-ref sig i) (verify-error "ECDSA sig truncated")))
  ;; minimal DER length at pos → (length next-pos): short form, or minimal
  ;; long form (0x81 LL.. with LL≥0x80 and no leading-zero octets); indefinite
  ;; (0x80) and non-minimal long form are rejected. Long form is REQUIRED once
  ;; the SEQUENCE body reaches 128 bytes — as it does for P-521 (~139-byte sig).
  (define (rd-len pos)
    (define b (u8 pos))
    (cond
      [(< b #x80) (values b (+ pos 1))]
      [(= b #x80) (verify-error "ECDSA sig: indefinite length")]
      [else
       (define k (- b #x80))
       (when (> k 3) (verify-error "ECDSA sig: length too large"))
       (when (zero? (u8 (+ pos 1))) (verify-error "ECDSA sig: non-minimal length octets"))
       (define val (for/fold ([v 0]) ([j (in-range k)]) (+ (* v 256) (u8 (+ pos 1 j)))))
       (when (< val #x80) (verify-error "ECDSA sig: non-minimal long-form length"))
       (values val (+ pos 1 k))]))
  (unless (= #x30 (u8 0)) (verify-error "ECDSA sig: not a SEQUENCE"))
  (define-values (seqlen body-start) (rd-len 1))
  (unless (= n (+ body-start seqlen)) (verify-error "ECDSA sig: SEQUENCE length mismatch / trailing data"))
  (define (rd pos)                       ; parse an INTEGER at pos → (value next-pos)
    (unless (= #x02 (u8 pos)) (verify-error "ECDSA sig: expected INTEGER"))
    (define len (u8 (+ pos 1)))
    (when (>= len #x80) (verify-error "ECDSA sig: indefinite/multi-byte INTEGER length"))
    (when (= len 0) (verify-error "ECDSA sig: empty INTEGER"))
    (define start (+ pos 2))
    (when (> (+ start len) n) (verify-error "ECDSA sig: INTEGER overruns buffer"))
    (define v (subbytes sig start (+ start len)))
    (when (>= (bytes-ref v 0) #x80) (verify-error "ECDSA sig: negative INTEGER"))
    (when (and (> len 1) (zero? (bytes-ref v 0)) (< (bytes-ref v 1) #x80))
      (verify-error "ECDSA sig: non-minimal INTEGER"))
    (values v (+ start len)))
  (define-values (r p1) (rd body-start))
  (define-values (s p2) (rd p1))
  (unless (= p2 n) (verify-error "ECDSA sig: trailing data after s"))
  (define (fix v) (let ([v (if (and (> (bytes-length v) 1) (zero? (bytes-ref v 0))) (subbytes v 1) v)])
                    (when (> (bytes-length v) fb)   ; > field size ⇒ not a valid scalar (trailing-byte malleability)
                      (verify-error "ECDSA sig: INTEGER exceeds field size"))
                    (if (< (bytes-length v) fb) (bytes-append (make-bytes (- fb (bytes-length v)) 0) v) v)))
  (bytes-append (fix r) (fix s)))

(define (ec-verify pub content sig alg)
  (unless (eq? (pubkey-type pub) 'ec) (verify-error "ECDSA scheme with non-EC key"))
  (define point (pubkey-ec-point pub))
  (define curve (pubkey-ec-curve pub))
  (define fb (case curve [(p256) 32] [(p384) 48] [(p521) 66]
               [else (verify-error "ECDSA key on an unsupported curve")]))
  (define raw (ecdsa-der->raw sig fb))
  (define h (digest alg content))
  (case curve
    [(p256) (eqv? 1 (rktcrypto_p256_ecdsa_verify_h raw h (bytes-length h) point))]
    [(p384) (eqv? 1 (rktcrypto_p384_ecdsa_verify_h raw h (bytes-length h) point))]
    [(p521) (eqv? 1 (rktcrypto_p521_ecdsa_verify_h raw h (bytes-length h) point))]))

(define (ed25519-verify* pub content sig)
  (unless (eq? (pubkey-type pub) 'ed25519) (verify-error "Ed25519 scheme with non-Ed key"))
  ;; C ABI is verify(sig[64], msg, msglen, pk[32]) — the fixed-size buffers mean
  ;; the length MUST be enforced here (was previously unchecked, so over/under-
  ;; length sigs were accepted), and sig/pk passed in that order (were swapped,
  ;; so every Ed25519 verification failed).
  (and (= 64 (bytes-length sig))
       (eqv? 1 (rktcrypto_ed25519_verify sig content (bytes-length content) (pubkey-ec-point pub)))))

;; ---- CertificateVerify ----
;; msg is the full handshake message; certs the peer chain (leaf first);
;; transcript-hash the Transcript-Hash over messages up to Certificate.
(define (verify-certificate-verify msg certs transcript-hash [side 'server])
  (when (null? certs) (verify-error "no certificate for CertificateVerify"))
  (define scheme (be->int msg 4 6))
  (define sig-len (be->int msg 6 8))
  (define sig (subbytes msg 8 (+ 8 sig-len)))
  (define context
    (bytes-append (make-bytes 64 #x20)
                  (if (eq? side 'server)
                      #"TLS 1.3, server CertificateVerify"
                      #"TLS 1.3, client CertificateVerify")
                  (bytes 0)
                  transcript-hash))
  (define pub (certificate-pub (parse-certificate (car certs))))
  ;; RFC 8446 4.2.3: ECDSA schemes are bound to a curve in TLS 1.3
  (define required-curve (case scheme [(#x0403) 'p256] [(#x0503) 'p384] [(#x0603) 'p521] [else #f]))
  (when (and required-curve (not (and (eq? (pubkey-type pub) 'ec) (eq? (pubkey-ec-curve pub) required-curve))))
    (verify-error "CertificateVerify scheme does not match the certificate's curve"))
  (unless (verify-signature-over scheme pub context sig)
    (verify-error "CertificateVerify signature invalid"))
  #t)

;; ---- X.509 chain path validation ----
;; Verifies one issued-by link: `cert` signed by `issuer-pub`.
(define (verify-cert-signature cert issuer-pub)
  (define-values (tbs sig-alg sig-digest sig) (cert-signature-inputs cert))
  (case sig-alg
    [(rsa-pkcs1)
     (rsa-verify issuer-pub 0 (digest->alg sig-digest) tbs sig)]
    [(rsa-pss)
     (rsa-verify issuer-pub 1 (digest->alg sig-digest) tbs sig)]
    [(ecdsa)
     (ec-verify-cert issuer-pub tbs sig sig-digest)]
    [(ed25519)
     (ed25519-verify* issuer-pub tbs sig)]
    [else (verify-error "unsupported certificate signature algorithm ~a" sig-alg)]))

(define (digest->alg d) (case d [(sha256) SHA256] [(sha384) SHA384] [(sha512) SHA512] [else SHA256]))

;; ECDSA over a certificate: digest may differ from the key's curve, so use
;; the precomputed-digest verify entry points.
(define (ec-verify-cert pub tbs sig sig-digest)
  (unless (eq? (pubkey-type pub) 'ec) (verify-error "ECDSA cert with non-EC issuer key"))
  (define curve (pubkey-ec-curve pub))
  (define point (pubkey-ec-point pub))
  (define fb (case curve [(p256) 32] [(p384) 48] [(p521) 66] [else (verify-error "bad curve")]))
  (define raw (ecdsa-der->raw sig fb))
  (define halg (digest->alg sig-digest))
  (define h (digest halg tbs))
  (case curve
    [(p256) (eqv? 1 (rktcrypto_p256_ecdsa_verify_h raw h (bytes-length h) point))]
    [(p384) (eqv? 1 (rktcrypto_p384_ecdsa_verify_h raw h (bytes-length h) point))]
    [(p521) (eqv? 1 (rktcrypto_p521_ecdsa_verify_h raw h (bytes-length h) point))]))

;; ---- validity time ----
(define (time->int t)
  ;; UTCTime YYMMDDHHMMSSZ or GeneralizedTime YYYYMMDDHHMMSSZ -> integer
  ;; YYYYMMDDHHMMSS, or #f when the string does not have that form
  (define digits (regexp-replace* #rx"[^0-9]" t ""))
  (cond
    [(>= (string-length digits) 14) (string->number (substring digits 0 14))]
    [(>= (string-length digits) 12)
     (define yy (string->number (substring digits 0 2)))
     (string->number (string-append (if (< yy 50) "20" "19") (substring digits 0 12)))]
    [else #f]))

(define (seconds->time-int secs)
  (define d (seconds->date secs #f))   ; UTC
  (+ (* (date-year d) 10000000000)
     (* (date-month d) 100000000)
     (* (date-day d) 1000000)
     (* (date-hour d) 10000)
     (* (date-minute d) 100)
     (date-second d)))
(require racket/date)

;; 'valid, 'not-yet-valid, 'expired, or 'unknown when a time in the
;; certificate is not recognized; `now` from seconds->time-int
(define (validity-status cert now)
  (define nb (time->int (certificate-not-before cert)))
  (define na (time->int (certificate-not-after cert)))
  (cond [(not (and nb na)) 'unknown]
        [(< now nb) 'not-yet-valid]
        [(> now na) 'expired]
        [else 'valid]))

(define (check-validity cert now)
  (case (validity-status cert now)
    [(unknown) (verify-error "certificate validity period not recognized")]
    [(not-yet-valid) (verify-error "certificate not yet valid")]
    [(expired) (verify-error "certificate expired")]
    [else (void)]))

;; ---- certificate policy checks (RFC 5280 section 6; the checks libssl's
;; X509 verifier applies for the sslserver / sslclient purposes) ----

(define oid-any-eku    "2.5.29.37.0")
(define oid-server-auth "1.3.6.1.5.5.7.3.1")
(define oid-client-auth "1.3.6.1.5.5.7.3.2")

;; A certificate may not carry a critical extension we do not understand.
(define (check-critical-extensions c)
  (unless (null? (certificate-critical-unknown c))
    (verify-error "unsupported critical extension ~a" (car (certificate-critical-unknown c)))))

;; Extended key usage, when present, must allow the purpose (anyEKU does);
;; applied to every certificate of the path, as libssl does.
(define (check-eku c purpose)
  (define eku (certificate-eku c))
  (when (and eku purpose)
    (define want (if (eq? purpose 'server) oid-server-auth oid-client-auth))
    ;; anyExtendedKeyUsage is not accepted for a TLS purpose (libssl's xku_reject)
    (unless (member want eku)
      (verify-error "certificate not valid for ~a authentication (extendedKeyUsage)" purpose))))

;; keyUsage of an end-entity certificate, when present: a server key must
;; allow digitalSignature, keyEncipherment or keyAgreement; a client key
;; digitalSignature.
(define (check-leaf-key-usage c purpose)
  (define ku (certificate-key-usage c))
  (when (and ku purpose)
    (unless (if (eq? purpose 'server)
                (or (memq 'digital-signature ku) (memq 'key-encipherment ku) (memq 'key-agreement ku))
                (memq 'digital-signature ku))
      (verify-error "certificate key not usable for ~a authentication (keyUsage)" purpose))))

;; An issuing certificate must be a CA and, if it has keyUsage, allow keyCertSign.
(define (check-issuer c what)
  ;; an X.509 v1 trust anchor has no extensions to check (libssl accepts
  ;; v1 self-signed roots as CAs)
  (unless (or (certificate-is-ca c) (and (string=? what "trust anchor") (= 1 (certificate-version c))))
    (verify-error "~a is not a CA" what))
  (define ku (certificate-key-usage c))
  (when (and ku (not (memq 'key-cert-sign ku)))
    (verify-error "~a may not sign certificates (keyUsage)" what)))

;; pathLenConstraint: at most `below` further CA certificates below this one.
(define (check-path-len c below what)
  (define n (certificate-path-len c))
  (when (and n (> below n))
    (verify-error "~a: path length constraint ~a exceeded" what n)))

;; ---- name constraints (RFC 5280 4.2.1.10) ----
;; Applied to every certificate below the constraining CA: its SAN names,
;; its subject (directoryName constraints; CN as a host name when there is
;; no dNSName SAN), and its subject emailAddress.
(define (host-under? name base)
  ;; dNSName constraint: equal, or a subdomain (a base starting with "."
  ;; matches subdomains only)
  (define n (string-downcase name)) (define b (string-downcase base))
  (cond [(string=? b "") #t]
        [(char=? (string-ref b 0) #\.) (and (> (string-length n) (string-length b))
                                            (string=? (substring n (- (string-length n) (string-length b))) b))]
        [else (or (string=? n b)
                  (and (> (string-length n) (add1 (string-length b)))
                       (string=? (substring n (- (string-length n) (string-length b) 1)) (string-append "." b))))]))
;; host constraint of rfc822Name / URI subtrees (RFC 5280 4.2.1.10): a
;; ".domain" base matches hosts under it, any other base only that host
(define (host-exact-or-suffix? host base)
  (define h (string-downcase host)) (define b (string-downcase base))
  (cond [(string=? b "") #t]
        [(char=? (string-ref b 0) #\.) (and (> (string-length h) (string-length b))
                                            (string=? (substring h (- (string-length h) (string-length b))) b))]
        [else (string=? h b)]))
(define (email-under? addr base)
  ;; rfc822Name constraint: a full mailbox (local part compared exactly,
  ;; host case-insensitively), a host, or a ".domain" suffix
  (define (split a) (let ([m (regexp-match #rx"^(.*)@([^@]*)$" a)]) (and m (values (cadr m) (caddr m)))))
  (define-values (local host) (let ([m (regexp-match #rx"^(.*)@([^@]*)$" addr)]) (if m (values (cadr m) (caddr m)) (values #f #f))))
  (cond [(regexp-match? #rx"@" base)
         (define-values (bl bh) (let ([m (regexp-match #rx"^(.*)@([^@]*)$" base)]) (values (cadr m) (caddr m))))
         (and local (string=? local bl) (string-ci=? host bh))]
        [else (and host (host-exact-or-suffix? host base))]))
(define (ip-under? addr base)
  ;; iPAddress constraint: address||mask of the same family
  (define n (bytes-length addr))
  (and (= (bytes-length base) (* 2 n))
       (for/and ([i (in-range n)])
         (= (bitwise-and (bytes-ref addr i) (bytes-ref base (+ n i)))
            (bitwise-and (bytes-ref base i) (bytes-ref base (+ n i)))))))
(define (dn-under? name base)
  ;; directoryName constraint: the base is a prefix of the name's attribute sequence
  (and (<= (length base) (length name))
       (for/and ([a (in-list base)] [b (in-list name)]) (equal? a b))))
(define (name-matches? type value constraint)
  (and (eq? type (car constraint))
       (case type
         [(dns) (host-under? value (cdr constraint))]
         [(email) (email-under? value (cdr constraint))]
         [(ip) (ip-under? value (cdr constraint))]
         [(dn) (dn-under? value (cdr constraint))]
         [(uri) (host-exact-or-suffix? (let ([m (regexp-match #rx"^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^/@]*@)?([^/:?#]*)" value)])
                                         (if m (cadr m) value))
                                       (cdr constraint))]
         [else #f])))
;; the names of a certificate subject to constraints: (type . value) list
(define (constrained-names c)
  (define dns (certificate-san-dns c))
  (define cn (let ([a (assoc "2.5.4.3" (certificate-subject c))]) (and a (bytes->string/latin-1 (cdr a)))))
  (define email-attr (let ([a (assoc "1.2.840.113549.1.9.1" (certificate-subject c))])
                       (and a (bytes->string/latin-1 (cdr a)))))
  (append (map (lambda (d) (cons 'dns d)) dns)
          ;; with no dNSName the CN is what check-hostname would match, so it is
          ;; constrained as a host name whatever it looks like (as libssl does)
          (if (and (null? dns) cn) (list (cons 'dns cn)) '())
          (if email-attr (list (cons 'email email-attr)) '())
          (list (cons 'dn (certificate-subject c)))
          (certificate-san-other c)))
(define (check-name-constraints ca below what)
  (define nc (certificate-name-constraints ca))
  (when nc
    (define permitted (car nc)) (define excluded (cdr nc))
    (for* ([c (in-list below)] [n (in-list (constrained-names c))])
      (define type (car n)) (define value (cdr n))
      (when (eq? type 'other)
        ;; a name of a kind we cannot evaluate, under a constraining CA
        (when (for/or ([p (in-list (append permitted excluded))]) (eq? (car p) 'other))
          (verify-error "~a: name constraints on an unsupported name type" what)))
      (define permitted-of-type (filter (lambda (p) (eq? (car p) type)) permitted))
      (when (and (pair? permitted-of-type)
                 (not (for/or ([p (in-list permitted-of-type)]) (name-matches? type value p))))
        (verify-error "~a: ~a ~a is outside the permitted names" what type value))
      (when (for/or ([x (in-list excluded)]) (name-matches? type value x))
        (verify-error "~a: ~a ~a is an excluded name" what type value)))))

;; ---- certification path validation ----
;;
;; validate-certificate-path builds a path from the peer's leaf to a
;; configured anchor and checks every certificate on it, and returns what it
;; found: the path, how each link's signature checked out, each
;; certificate's validity period and policy checks, and which anchor the
;; path ends at. It does not decide whether the peer is acceptable; a result
;; with problems is still a result. It raises only when it cannot run at
;; all: an empty chain, or a leaf that does not parse.
;;
;; peer-ders: DER byte strings the peer presented (leaf first; the rest in
;; any order, possibly with certificates that are not used). anchors: DER
;; byte strings. purpose: 'server, 'client or #f (no extendedKeyUsage /
;; keyUsage purpose checks). time: seconds, the moment the validity periods
;; are checked against. The path is built by issuer lookup: at each step an
;; anchor is preferred to a presented certificate, so a chain that includes
;; its root or a cross-signed version of one ends at the configured anchor.
;; Any certificate listed in `anchors` ends the path where it is reached,
;; the leaf included; the result reports what kind of certificate that
;; anchor is.

;; The result. `entries` is the path, leaf first; when `anchor` is not #f
;; the last entry is the anchor. `problems` lists every failed check in the
;; order they were made; it is empty exactly when the path reaches an
;; anchor and every check passed. `unparsable` lists inputs that did not
;; parse and were left out, each as (cons 'presented der) or (cons 'anchor
;; der). `time` is the moment the validity periods were checked against.
(struct path-result (entries anchor problems unparsable time) #:transparent)
;; One certificate on the path.
;;   role: 'leaf, 'intermediate or 'anchor (a leaf that is itself the anchor
;;     keeps role 'leaf; `path-result-anchor` says it is the anchor)
;;   signature: the signature on this certificate, checked with the public
;;     key of the next entry: 'valid; 'not-checked when there is no next
;;     entry to check it with (the anchor, or the last certificate before
;;     the path-length limit); and for the last entry of a path that
;;     reaches no anchor, 'no-issuer (no certificate names this one's
;;     issuer), 'invalid or 'unsupported (some do, and their keys do not
;;     verify the signature / use an algorithm not implemented here)
;;   rejected-issuers: (listof (cons der status)), the certificates tried as
;;     issuer, in order, before one verified (status 'invalid or 'unsupported)
;;   validity: 'valid, 'not-yet-valid, 'expired, or 'unknown when a time in
;;     the certificate is not in a recognized form
;;   findings: (listof path-finding), the checks made on this certificate
(struct path-entry (der role signature rejected-issuers not-before not-after validity findings) #:transparent)
;; The anchor the path ends at: its index in `entries`, its kind -- 'leaf
;; (the peer's own certificate is listed as an anchor), 'root (a
;; self-signed CA certificate) or 'intermediate (a CA certificate that is
;; not self-signed, ending a partial chain) -- and whether it is
;; self-signed in libssl's sense (certificate-self-signed?).
(struct path-anchor (index kind self-signed?) #:transparent)
;; check: 'validity 'critical-extensions 'extended-key-usage 'key-usage 'ca
;;   'path-length 'name-constraints
;; outcome: 'pass; 'fail (message says why); 'absent (the certificate does
;;   not carry the extension the check reads, so it imposes nothing);
;;   'not-evaluated (no purpose was given, so purpose checks were not made)
(struct path-finding (check outcome message) #:transparent)
;; A failed check: the entry index (#f for the path as a whole, check
;; 'path) and the message.
(struct path-problem (index check message) #:transparent)

(define (path-result-valid? r)
  (and (path-result-anchor r) (null? (path-result-problems r)) #t))

;; The signature on `c`, checked with `issuer`'s public key: 'valid,
;; 'invalid, or 'unsupported (the signature algorithm or the issuer key's
;; type or curve is not implemented here).
(define (cert-signature-status c issuer)
  (define pub (certificate-pub issuer))
  (define alg (certificate-sig-alg c))
  (cond
    [(not (memq alg '(rsa-pkcs1 rsa-pss ecdsa ed25519))) 'unsupported]
    [(and (memq alg '(rsa-pkcs1 rsa-pss ecdsa))
          (not (memq (certificate-sig-digest c) '(sha256 sha384 sha512))))
     'unsupported]
    [(eq? (pubkey-type pub) 'unknown) 'unsupported]
    [(and (eq? (pubkey-type pub) 'ec) (not (memq (pubkey-ec-curve pub) '(p256 p384 p521)))) 'unsupported]
    [(with-handlers ([exn:fail? (lambda (_) #f)]) (verify-cert-signature c pub)) 'valid]
    [else 'invalid]))

;; anchor-rule: 'listed -- any certificate listed among the anchors ends
;; the path where it is reached, the leaf included; 'self-signed -- only a
;; self-signed one does (libssl without X509_V_FLAG_PARTIAL_CHAIN, which the
;; legacy entry points follow): a listed certificate that is not
;; self-signed is used as an issuer and the path continues above it.
(define (build-path-result peer-ders anchors purpose secs anchor-rule)
  (when (null? peer-ders) (verify-error "empty certificate chain"))
  (define leaf (with-handlers ([exn:fail? (lambda (_) (verify-error "unparsable peer certificate"))])
                 (parse-certificate (car peer-ders))))
  (define (parse-all ders kind)
    (for/fold ([ok '()] [bad '()] #:result (values (reverse ok) (reverse bad)))
              ([d (in-list ders)])
      (define c (with-handlers ([exn:fail? (lambda (_) #f)]) (parse-certificate d)))
      (if c (values (cons c ok) bad) (values ok (cons (cons kind d) bad)))))
  (define-values (extras bad-extras) (parse-all (cdr peer-ders) 'presented))
  ;; an anchor that does not parse is left out, not fatal for every chain
  (define-values (anchor-certs bad-anchors) (parse-all anchors 'anchor))
  (define leaf-listed? (and (member (car peer-ders) anchors) #t))
  (define leaf-is-anchor?
    (and leaf-listed? (or (eq? anchor-rule 'listed) (certificate-self-signed? leaf))))
  ;; anchors that end a path, and (libssl rule) anchors usable only as
  ;; issuers on the way to one
  (define-values (anchors-ending anchors-through)
    (if (eq? anchor-rule 'listed)
        (values anchor-certs '())
        (partition certificate-self-signed? anchor-certs)))
  (define (dn c) (name->string (certificate-subject c)))
  (define (issuers-of c pool)
    (filter (lambda (i) (string=? (dn i) (name->string (certificate-issuer c)))) pool))
  ;; the first candidate in `pool` whose key verifies c's signature, and the
  ;; candidates tried before it -> (values issuer-or-#f rejected)
  (define (find-issuer c pool exclude)
    (let loop ([cs (issuers-of c pool)] [rejected '()])
      (cond
        [(null? cs) (values #f (reverse rejected))]
        [(memq (car cs) exclude) (loop (cdr cs) rejected)]
        [else
         (define st (cert-signature-status c (car cs)))
         (if (eq? st 'valid)
             (values (car cs) (reverse rejected))
             (loop (cdr cs) (cons (cons (car cs) st) rejected)))])))
  ;; links: (list cert signature rejected) per path certificate, leaf first
  (define-values (links anchor-reached? path-problem-msg)
    (if leaf-is-anchor?
        (values (list (list leaf 'not-checked '())) #t #f)
        (let loop ([c leaf] [acc '()] [depth 0])
          (cond
            [(> depth 8)
             (values (reverse (cons (list c 'not-checked '()) acc)) #f "certificate chain too long")]
            [else
             (define-values (a rejected-a) (find-issuer c anchors-ending '()))
             (cond
               [a (values (reverse (list* (list a 'not-checked '()) (list c 'valid rejected-a) acc)) #t #f)]
               [else
                (define on-path (cons c (map car acc)))
                (define-values (next rejected-x) (find-issuer c (append anchors-through extras) on-path))
                (define rejected (append rejected-a rejected-x))
                (cond
                  [next (loop next (cons (list c 'valid rejected) acc) (add1 depth))]
                  [else
                   (define sig (cond [(null? rejected) 'no-issuer]
                                     [(ormap (lambda (r) (eq? (cdr r) 'unsupported)) rejected) 'unsupported]
                                     [else 'invalid]))
                   (values (reverse (cons (list c sig rejected) acc)) #f
                           (if (null? (issuers-of c anchor-certs))
                               (format "no trusted anchor for issuer ~a" (name->string (certificate-issuer c)))
                               "top certificate not signed by trusted anchor"))])])]))))
  (define path (map car links))
  (define n (length path))
  (define anchor
    (and anchor-reached?
         (let* ([i (sub1 n)] [a (list-ref path i)] [ss? (certificate-self-signed? a)])
           (path-anchor i (cond [(zero? i) 'leaf] [ss? 'root] [else 'intermediate]) ss?))))
  ;; per-certificate checks. A self-issued intermediate (subject = issuer,
  ;; a CA's key rollover) does not count toward path length constraints and
  ;; is not itself subject to name constraints (RFC 5280 6.1.4).
  (define now (seconds->time-int secs))
  (define (self-issued? c) (equal? (certificate-subject c) (certificate-issuer c)))
  (define (run name thunk)
    (with-handlers ([exn:tls:verify? (lambda (e) (path-finding name 'fail (exn-message e)))])
      (thunk)
      (path-finding name 'pass #f)))
  (define entries
    (for/list ([c (in-list path)] [link (in-list links)] [i (in-naturals)])
      (define anchor? (and anchor-reached? (= i (sub1 n)) (> i 0)))
      (define what (cond [(= i 0) "certificate"] [anchor? "trust anchor"] [else "intermediate certificate"]))
      (define between (if (zero? i) '() (cdr (take path i))))   ; CA certificates strictly between the leaf and c
      (define findings
        (append
         (list (run 'validity (lambda () (check-validity c now)))
               (run 'critical-extensions (lambda () (check-critical-extensions c)))
               (cond [(not purpose) (path-finding 'extended-key-usage 'not-evaluated #f)]
                     [(not (certificate-eku c)) (path-finding 'extended-key-usage 'absent #f)]
                     [else (run 'extended-key-usage (lambda () (check-eku c purpose)))]))
         (if (= i 0)
             (list (cond [(not purpose) (path-finding 'key-usage 'not-evaluated #f)]
                         [(not (certificate-key-usage c)) (path-finding 'key-usage 'absent #f)]
                         [else (run 'key-usage (lambda () (check-leaf-key-usage c purpose)))]))
             (list (run 'ca (lambda () (check-issuer c what)))
                   (if (certificate-path-len c)
                       (run 'path-length
                            (lambda () (check-path-len c (for/sum ([b (in-list between)]) (if (self-issued? b) 0 1)) what)))
                       (path-finding 'path-length 'absent #f))
                   (if (certificate-name-constraints c)
                       (run 'name-constraints
                            (lambda () (check-name-constraints c (cons leaf (filter (lambda (b) (not (self-issued? b))) between)) what)))
                       (path-finding 'name-constraints 'absent #f))))))
      (path-entry (certificate-der c)
                  (cond [(= i 0) 'leaf] [anchor? 'anchor] [else 'intermediate])
                  (cadr link)
                  (for/list ([r (in-list (caddr link))]) (cons (certificate-der (car r)) (cdr r)))
                  (certificate-not-before c) (certificate-not-after c)
                  (validity-status c now)
                  findings)))
  (define problems
    (append
     (if path-problem-msg (list (path-problem #f 'path path-problem-msg)) '())
     (for*/list ([(e i) (in-parallel (in-list entries) (in-naturals))]
                 [f (in-list (path-entry-findings e))]
                 #:when (eq? (path-finding-outcome f) 'fail))
       (path-problem i (path-finding-check f) (path-finding-message f)))))
  (path-result entries anchor problems (append bad-extras bad-anchors) secs))

(define (validate-certificate-path peer-ders anchors #:purpose [purpose #f] #:time [secs (current-seconds)])
  (build-path-result peer-ders anchors purpose secs 'listed))

;; The result as validate-certificate-path reports it, and the result under
;; libssl's rule, which the legacy entry points enforce: only a self-signed
;; anchor ends a path (a listed certificate that is not self-signed, the
;; leaf or an intermediate, is used as an issuer and its own issuer must be
;; found), as OpenSSL and LibreSSL verify without partial chains. The
;; second is the first unless the path ends at an anchor that is not
;; self-signed.
(define (validate-certificate-path/legacy peer-ders anchors purpose [secs (current-seconds)])
  (define r (build-path-result peer-ders anchors purpose secs 'listed))
  (define a (path-result-anchor r))
  (values r
          (if (and a (not (path-anchor-self-signed? a)))
              (build-path-result peer-ders anchors purpose secs 'self-signed)
              r)))

;; Legacy entry point: raises exn:tls:verify with the first problem under
;; libssl's rule, and returns the validate-certificate-path result otherwise.
(define (verify-chain peer-ders anchors #:purpose [purpose #f])
  (define-values (r legacy) (validate-certificate-path/legacy peer-ders anchors purpose))
  (raise-first-problem legacy)
  r)

(define (raise-first-problem r)
  (define ps (path-result-problems r))
  (when (pair? ps)
    (raise (exn:tls:verify (path-problem-message (car ps)) (current-continuation-marks)))))

;; RFC 6125 hostname check against the leaf's SAN dNSNames (falling back to
;; CN only when no SAN is present).
(define (check-hostname cert host)
  (define ip (parse-ip-literal host))
  (cond
    [ip
     ;; an IP literal matches only an iPAddress subjectAltName
     (define ips (for/list ([n (in-list (certificate-san-other cert))] #:when (eq? (car n) 'ip)) (cdr n)))
     (unless (member ip ips)
       (verify-error "address ~a does not match certificate" host))]
    [else
     (define names
       (let ([san (certificate-san-dns cert)])
         (if (pair? san) san
             (let ([cn (assoc "2.5.4.3" (certificate-subject cert))])
               (if cn (list (bytes->string/latin-1 (cdr cn))) '())))))
     (define h (string-downcase host))
     (unless (for/or ([n (in-list names)]) (host-matches? (string-downcase n) h))
       (verify-error "hostname ~a does not match certificate (~a)" host names))]))

;; "1.2.3.4" -> 4 bytes, an IPv6 literal -> 16 bytes, else #f
(define (parse-ip-literal s)
  (cond
    [(regexp-match #rx"^([0-9]+)\\.([0-9]+)\\.([0-9]+)\\.([0-9]+)$" s)
     => (lambda (m)
          (define parts (map string->number (cdr m)))
          (and (andmap (lambda (p) (<= 0 p 255)) parts) (apply bytes parts)))]
    [(regexp-match? #rx"^[0-9A-Fa-f:]+$" s)
     (define halves (regexp-split #rx"::" s))
     (define (groups str) (if (string=? str "") '() (map (lambda (g) (string->number g 16)) (regexp-split #rx":" str))))
     (define gs
       (case (length halves)
         [(1) (groups (car halves))]
         [(2) (let* ([a (groups (car halves))] [b (groups (cadr halves))] [pad (- 8 (length a) (length b))])
                (and (>= pad 0) (append a (make-list pad 0) b)))]
         [else #f]))
     (and gs (= (length gs) 8) (andmap (lambda (g) (and g (<= 0 g 65535))) gs)
          (apply bytes-append (map (lambda (g) (bytes (arithmetic-shift g -8) (bitwise-and g 255))) gs)))]
    [else #f]))

(define (host-matches? pattern host)
  (cond
    [(string=? pattern host) #t]
    [(and (> (string-length pattern) 2)
          (char=? (string-ref pattern 0) #\*)
          (char=? (string-ref pattern 1) #\.))
     ;; wildcard: match exactly one leftmost label; the pattern must have at
     ;; least two labels after the "*" (RFC 6125 6.4.3: "*.com" is not valid)
     (define suffix (substring pattern 1))       ; ".example.com"
     (define suffix-labels (length (regexp-split #rx"[.]" (substring suffix 1))))
     (define dot (let loop ([i 0]) (cond [(>= i (string-length host)) #f]
                                         [(char=? (string-ref host i) #\.) i]
                                         [else (loop (add1 i))])))
     (and (>= suffix-labels 2)
          dot (string=? (substring host dot) suffix)
          (positive? dot))]
    [else #f]))

;; Convenience wrapper used by the client handshake.
(define (verify-chain-and-host peer-ders host anchors)
  (verify-chain peer-ders anchors)
  (when host (check-hostname (parse-certificate (car peer-ders)) host)))
