#lang racket
;; Public openssl/x509 read API: parse the mtls/ocsp vectors and check the
;; exposed fields + PEM/DER round-trip.
(require racket/runtime-path openssl/x509 net/base64
         (only-in file/sha1 hex-string->bytes)
         (only-in (file "../../../collects/openssl/private/rktcrypto-verify.rkt") verify-chain)
         (only-in (file "../../../collects/openssl/private/rktcrypto-ffi.rkt") rktcrypto_p256_ecdsa_verify)
         (only-in (file "../../../collects/openssl/private/rktcrypto-der.rkt")
                  der-read der-children der-content der-start der-end der-bytes)
         (only-in (file "../../../collects/openssl/private/rktcrypto-x509.rkt")
                  pem->private-key der->private-key ec-curve-order))
(define-runtime-path mtls "mtls-vectors")
(define-runtime-path anchors "anchor-vectors")
(define-runtime-path pkcs8-vec "pkcs8-vectors")
(define-runtime-path ocsp "ocsp-vectors")

(define failures 0)
(define (check! name ok?) (printf "  ~a: ~a\n" (if ok? "ok" "FAIL") name) (unless ok? (set! failures (add1 failures))))

(printf "openssl/x509 read API:\n")
(define leaf (read-certificate (build-path mtls "server.pem")))
(define ca (read-certificate (build-path mtls "ca.pem")))

(check! "subject CN" (equal? "leaf.example" (certificate-subject-common-name leaf)))
(check! "issuer CN"  (equal? "mTLS CA" (certificate-issuer-common-name leaf)))
(check! "SAN dNSName" (equal? '("leaf.example") (certificate-dns-names leaf)))
(check! "leaf not a CA" (not (certificate-ca? leaf)))
(check! "CA is a CA" (certificate-ca? ca))
(check! "public key type EC" (eq? 'ec (certificate-public-key-type leaf)))
(check! "serial is positive" (positive? (certificate-serial-number leaf)))
(check! "validity ordered + spans now"
        (let ([f (certificate-valid-from leaf)] [t (certificate-valid-to leaf)] [now (current-seconds)])
          (and (< f t) (<= f now) (<= now t))))
(check! "subject assoc has friendly label"
        (equal? "leaf.example" (cond [(assoc "CN" (certificate-subject leaf)) => cdr] [else #f])))
(check! "PEM->DER->PEM->DER round-trips"
        (let* ([der (certificate-der leaf)] [pem (der->pem der)])
          (equal? der (pem->der pem))))
;; parse a DER-form cert too (ocsp leaf.der)
(check! "reads DER directly"
        (let ([c (read-certificate (build-path ocsp "leaf.der"))])
          (and (certificate? c) (string? (certificate-not-before c)))))

;; --- B3 certificate construction: build a self-signed cert, read it back, verify ---
(define-values (cder cpriv) (create-self-signed-certificate #:common-name "built.example"
                                                            #:dns-names '("built.example") #:ca? #t))
(define built (read-certificate cder))
(check! "built cert: subject CN" (equal? "built.example" (certificate-subject-common-name built)))
(check! "built cert: SAN dNSName" (equal? '("built.example") (certificate-dns-names built)))
(check! "built cert: is a CA" (certificate-ca? built))
(check! "built cert: EC public key" (eq? 'ec (certificate-public-key-type built)))
(check! "built cert: private scalar 32 bytes" (= 32 (bytes-length cpriv)))
(check! "built cert: validity spans now"
        (let ([f (certificate-valid-from built)] [t (certificate-valid-to built)] [now (current-seconds)])
          (and (<= f now) (<= now t))))
(check! "built cert: self-signature verifies"
        (with-handlers ([exn:fail? (lambda (_) #f)]) (verify-chain (list cder) (list cder)) #t))
(check! "built cert: PEM round-trip" (equal? cder (pem->der (der->pem cder))))

;; --- B3 CSR (PKCS#10): build a CSR and verify its self-signature ---
(let ()
  (define-values (csr cpriv2) (create-certificate-request #:common-name "req.example"))
  (define (raw-tlv d)
    (define vlen (- (der-end d) (der-start d)))
    (define h (cond [(< vlen 128) 2] [(< vlen 256) 3] [(< vlen 65536) 4] [else 5]))
    (subbytes (der-bytes d) (- (der-start d) h) (der-end d)))
  (define (der-sig->raw s)
    (define ints (der-children (der-read s)))
    (define (fix v) (let ([v (if (and (> (bytes-length v) 32) (zero? (bytes-ref v 0))) (subbytes v 1) v)])
                      (bytes-append (make-bytes (- 32 (bytes-length v)) 0) v)))
    (bytes-append (fix (der-content (car ints))) (fix (der-content (cadr ints)))))
  (define kids (der-children (der-read csr)))
  (define cri (car kids))
  (define cri-tlv (raw-tlv cri))
  (define spki (list-ref (der-children cri) 2))
  (define pubpt (subbytes (der-content (cadr (der-children spki))) 1))   ; 04||x||y
  (define sig-der (subbytes (der-content (caddr kids)) 1))               ; BIT STRING content
  (check! "CSR has 3 top-level elements" (= 3 (length kids)))
  (check! "CSR version v1" (= 0 (bytes-ref (der-content (car (der-children cri))) 0)))
  (check! "CSR self-signature verifies"
          (= 1 (rktcrypto_p256_ecdsa_verify (der-sig->raw sig-der) cri-tlv (bytes-length cri-tlv) pubpt))))

;; --- B3 CA-issued certificate: a CA issues a leaf, chain verifies to the CA ---
(let ()
  (define-values (ca-der ca-key) (create-self-signed-certificate #:common-name "Build CA" #:ca? #t))
  (define-values (leaf-der leaf-key)
    (create-certificate #:ca-cert-der ca-der #:ca-key ca-key
                        #:common-name "leaf.built" #:dns-names '("leaf.built")))
  (define leaf (read-certificate leaf-der))
  (check! "issued leaf: subject CN" (equal? "leaf.built" (certificate-subject-common-name leaf)))
  (check! "issued leaf: issuer CN is the CA" (equal? "Build CA" (certificate-issuer-common-name leaf)))
  (check! "issued leaf: chain verifies to CA"
          (with-handlers ([exn:fail? (lambda (_) #f)]) (verify-chain (list leaf-der) (list ca-der)) #t))
  (check! "issued leaf: wrong anchor rejected"
          (with-handlers ([exn:fail? (lambda (_) #t)]) (verify-chain (list leaf-der) (list leaf-der)) #f)))

;; --- B3 key export formats: SEC1 and PKCS#8 PEM both parse back to the scalar ---
(let ()
  (define-values (_cd k) (create-self-signed-certificate #:common-name "keyfmt"))
  (check! "SEC1 EC key PEM round-trips"
          (equal? (cons 'p256 k) (pem->private-key (ec-private-key->pem k))))
  (check! "PKCS#8 EC key PEM round-trips"
          (equal? (cons 'p256 k) (pem->private-key (ec-private-key->pkcs8-pem k))))
  ;; RFC 5915: standalone SEC1 names its curve in [0] and carries the public
  ;; key in [1], as OpenSSL writes it (and as OpenSSL needs it to load).
  (check! "SEC1 EC key PEM carries [0] prime256v1 and [1] public key"
          (let* ([pem (ec-private-key->pem k)]
                 [der (base64-decode (string->bytes/latin-1
                                      (cadr (regexp-match #rx"-----BEGIN [A-Z ]+-----(.*)-----END" pem))))])
            (and (regexp-match? (regexp-quote #"\xa0\x0a\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07") der)
                 (regexp-match? (regexp-quote #"\xa1\x44\x03\x42\x00\x04") der))))
  ;; A SEC1 key with neither parameters nor a public key -- what
  ;; ec-private-key->pem wrote before -- names no curve; the loader refuses
  ;; it, as OpenSSL 3.6 and LibreSSL 3.3 do (read-ec-private-key reports it).
  (check! "SEC1 EC key with neither [0] nor [1] (earlier writer output) is refused"
          (with-handlers ([exn:fail? (lambda (e) (regexp-match? #rx"without a named curve" (exn-message e)))])
            (pem->private-key
             (string-append "-----BEGIN EC PRIVATE KEY-----\n"
                            (bytes->string/latin-1 (base64-encode (bytes-append #"\x30\x25\x02\x01\x01\x04\x20" k)))
                            "-----END EC PRIVATE KEY-----\n"))
            #f))
  (check! "ec-private-key->pem rejects a scalar that is not 32 bytes"
          (with-handlers ([exn:fail:contract? (lambda (_) #t)]) (ec-private-key->pem (make-bytes 31 1)) #f)))


;; --- a certificate that is its own trust anchor (libssl: self-signed, judged
;;     by names, key identifiers and algorithm family, signature not checked) ---
(let ()
  (define (alone-ok? d) (with-handlers ([exn:fail? (lambda (_) #f)]) (verify-chain (list d) (list d)) #t))
  (define sha1 (pem->der (file->string (build-path anchors "self-signed-sha1-rsa.pem"))))
  (define self-issued (pem->der (file->string (build-path anchors "self-issued-other-key.pem"))))
  (define-values (ecd _k) (create-self-signed-certificate #:common-name "pin.example"))
  (define damaged (let ([b (bytes-copy ecd)]) ; flip a bit in the last signature octet
                    (bytes-set! b (sub1 (bytes-length b)) (bitwise-xor 1 (bytes-ref b (sub1 (bytes-length b))))) b))
  (check! "pinned self-signed sha1WithRSA certificate is its own anchor" (alone-ok? sha1))
  (check! "pinned self-signed certificate with a damaged signature is its own anchor" (alone-ok? damaged))
  (check! "self-issued certificate from another key is not its own anchor" (not (alone-ok? self-issued))))

;; --- SEC1 / PKCS#8 keys that name no curve ---
;; A bare SEC1 key without [0] is read as P-256 only if privateKey is 32 octets
;; and its [1] public key (if any) is the P-256 point; inside PKCS#8 the
;; AlgorithmIdentifier or the SEC1 [0] must name the curve.
(let ()
  (define (tlv tag c) (bytes-append (bytes tag (bytes-length c)) c))   ; short-form lengths suffice here
  (define (pem label der) (string-append "-----BEGIN " label "-----\n"
                                         (bytes->string/latin-1 (base64-encode der)) "-----END " label "-----\n"))
  (define (pem-body->der bs) (base64-decode (cadr (regexp-match #rx#"-----BEGIN [A-Z ]+-----(.*)-----END" bs))))
  ;; SEC1 as OpenSSL and ec-private-key->pem write it: 30 L | 02 01 01 | 04 20 k (ends at 39) | a0 .. | a1 ..
  (define (drop-params sec1)
    (unless (and (= #x30 (bytes-ref sec1 0)) (= #xa0 (bytes-ref sec1 39))) (error 'drop-params "unexpected SEC1 layout"))
    (define end0 (+ 39 2 (bytes-ref sec1 40)))
    (tlv #x30 (bytes-append (subbytes sec1 2 39) (subbytes sec1 end0))))
  (define (pkcs8 sec1 params)
    (tlv #x30 (bytes-append #"\x02\x01\x00"
                            (tlv #x30 (bytes-append #"\x06\x07\x2a\x86\x48\xce\x3d\x02\x01" params))
                            (tlv #x04 sec1))))
  (define (refused pem-or-der #:der? [der? #f])
    (with-handlers ([exn:fail? exn-message])
      (if der? (der->private-key pem-or-der) (pem->private-key pem-or-der))
      #f))
  (define k1 (pem-body->der (file->bytes (build-path pkcs8-vec "secp256k1-sec1.pem"))))
  (define k1-bare (drop-params k1))                      ; no [0], keeps [1]
  (define k1-scalar-only (tlv #x30 (subbytes k1 2 39)))  ; version + privateKey: no [0], no [1]
  (check! "secp256k1 SEC1 (named) is refused"
          (regexp-match? #rx"unsupported EC curve" (or (refused (pem "EC PRIVATE KEY" k1)) "")))
  (check! "secp256k1 SEC1 without [0] is not read as P-256 (its [1] is not the P-256 point)"
          (regexp-match? #rx"without a named curve" (or (refused (pem "EC PRIVATE KEY" k1-bare)) "")))
  (check! "the same, through the DER entry point"
          (regexp-match? #rx"without a named curve" (or (refused k1-bare #:der? #t) "")))
  ;; the PKCS#8 bodies carry neither [0] nor [1], so only "no fallback inside
  ;; PKCS#8" can refuse them (a 32-byte scalar would otherwise read as P-256)
  (check! "PKCS#8 with NULL parameters and a SEC1 body naming no curve is refused"
          (regexp-match? #rx"without a named curve" (or (refused (pem "PRIVATE KEY" (pkcs8 k1-scalar-only #"\x05\x00"))) "")))
  (check! "PKCS#8 with absent parameters and a SEC1 body naming no curve is refused"
          (regexp-match? #rx"without a named curve" (or (refused (pem "PRIVATE KEY" (pkcs8 k1-scalar-only #""))) "")))
  (check! "SEC1 whose [1] is an empty BIT STRING is reported as malformed"
          (regexp-match? #rx"malformed" (or (refused (pem "EC PRIVATE KEY"
                                                        (tlv #x30 (bytes-append (subbytes k1 2 39) #"\xa1\x02\x03\x00"))))
                                            "")))
  (define-values (_c k) (create-self-signed-certificate #:common-name "bare.example"))
  (define p256-bare (drop-params (pem-body->der (string->bytes/latin-1 (ec-private-key->pem k)))))
  (check! "P-256 SEC1 without [0] but with a matching [1] reads as P-256 (PEM and DER)"
          (and (equal? (cons 'p256 k) (pem->private-key (pem "EC PRIVATE KEY" p256-bare)))
               (equal? (cons 'p256 k) (der->private-key p256-bare)))))

;; --- the key writers accept exactly 0 < k < n ---
(let ()
  (define n (ec-curve-order 'p256))
  (define (int->32 v) (apply bytes (for/list ([i (in-range 31 -1 -1)]) (bitwise-and 255 (arithmetic-shift v (* -8 i))))))
  (define nv (for/fold ([v 0]) ([b (in-bytes n)]) (+ (* v 256) b)))
  (define (refused? f k) (with-handlers ([exn:fail:contract? (lambda (_) #t)]) (f k) #f))
  ;; independent value: `openssl ecparam -name prime256v1 -param_enc explicit` | asn1parse (order)
  (check! "P-256 order from the reference parameters"
          (equal? n (hex-string->bytes "FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551")))
  (check! "ec-private-key->pem refuses 0, n, n+1 and 2^256-1"
          (for/and ([v (list 0 nv (add1 nv) (sub1 (expt 2 256)))]) (refused? ec-private-key->pem (int->32 v))))
  (check! "ec-private-key->pem accepts n-1 and it reads back"
          (equal? (cons 'p256 (int->32 (sub1 nv))) (pem->private-key (ec-private-key->pem (int->32 (sub1 nv))))))
  (check! "ec-private-key->pkcs8-pem refuses a 31-byte scalar and n"
          (and (refused? ec-private-key->pkcs8-pem (make-bytes 31 1)) (refused? ec-private-key->pkcs8-pem n))))

(printf "openssl/x509: ~a failure(s)\n" failures)
(when (> failures 0) (error 'test-x509-api "~a check(s) failed" failures))
