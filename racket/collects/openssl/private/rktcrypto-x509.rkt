#lang racket/base

;; X.509 certificate parsing on top of the DER reader. Extracts everything
;; the TLS backend needs: the exact TBSCertificate span (handed to the C
;; signature verifier without copying), the signature algorithm and value,
;; the SubjectPublicKeyInfo (algorithm + key material), validity window,
;; subject/issuer DNs, and the extensions that matter for path validation
;; (basicConstraints, keyUsage, extendedKeyUsage, subjectAltName). Signature
;; verification and hostname matching live in rktcrypto-verify.rkt.

(require "rktcrypto-der.rkt"
         "rktcrypto-ffi.rkt"
         racket/string)

(provide (struct-out certificate)
         (struct-out pubkey)
         parse-certificate
         pem->der-list
         cert-signature-inputs
         certificate-self-signed?
         ec-curve-order)

;; A parsed certificate. `der` is the whole certificate; `tbs-start`/
;; `tbs-end` bound its TBSCertificate for signature verification.
(struct certificate
  (der tbs-start tbs-end
   sig-alg          ; symbol: 'rsa-pkcs1 'rsa-pss 'ecdsa 'ed25519 (+ digest in sig-digest)
   sig-digest       ; 'sha256 'sha384 'sha512 or #f
   signature        ; bytes (BIT STRING content, unused-bits octet dropped)
   pub              ; pubkey
   not-before not-after   ; strings (UTCTime/GeneralizedTime raw)
   subject issuer   ; assoc lists of (oid-string . string)
   san-dns          ; list of dNSName strings
   is-ca            ; boolean (basicConstraints CA)
   path-len         ; integer or #f
   key-usage        ; list of symbols or #f
   eku              ; list of oid-strings or #f
   san-other        ; other subjectAltName entries: list of (type . value), type in 'email 'ip 'uri 'dn 'other
   name-constraints ; #f or (cons permitted excluded), each a list of (type . value) general subtrees
   critical-unknown ; list of oid-strings of critical extensions this parser does not understand
   version)         ; X.509 version number: 1, 2 or 3
  #:transparent)

;; Public key: type is 'rsa 'ec 'ed25519; for RSA (n . e) big-endian
;; bytes; for EC the named curve symbol and the 0x04||x||y point bytes.
(struct pubkey (type rsa-n rsa-e ec-curve ec-point) #:transparent)

;; ---- OID constants ----
(define oid-rsa-encryption #"\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01")
(define oid-rsassa-pss     #"\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0a")
(define oid-sha256-rsa     #"\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b")
(define oid-sha384-rsa     #"\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0c")
(define oid-sha512-rsa     #"\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0d")
(define oid-ec-pubkey      #"\x2a\x86\x48\xce\x3d\x02\x01")
(define oid-ecdsa-sha256   #"\x2a\x86\x48\xce\x3d\x04\x03\x02")
(define oid-ecdsa-sha384   #"\x2a\x86\x48\xce\x3d\x04\x03\x03")
(define oid-ecdsa-sha512   #"\x2a\x86\x48\xce\x3d\x04\x03\x04")
(define oid-ed25519        #"\x2b\x65\x70")
(define oid-p256           #"\x2a\x86\x48\xce\x3d\x03\x01\x07")
(define oid-p384           #"\x2b\x81\x04\x00\x22")
(define oid-p521           #"\x2b\x81\x04\x00\x23")
(define oid-cn             #"\x55\x04\x03")
(define oid-ext-san        #"\x55\x1d\x11")
(define oid-ext-bc         #"\x55\x1d\x13")
(define oid-ext-ku         #"\x55\x1d\x0f")
(define oid-ext-eku        #"\x55\x1d\x25")
(define oid-ext-nc         #"\x55\x1d\x1e")   ; nameConstraints
(define oid-ext-skid       #"\x55\x1d\x0e")   ; subjectKeyIdentifier
(define oid-ext-akid       #"\x55\x1d\x23")   ; authorityKeyIdentifier
;; extensions that are understood (or safely ignorable) when marked critical
(define known-critical-exts
  (list oid-ext-san oid-ext-bc oid-ext-ku oid-ext-eku oid-ext-nc
        #"\x55\x1d\x20"     ; certificatePolicies (not evaluated: no policy processing is requested)
        #"\x55\x1d\x24"     ; policyConstraints   (same)
        #"\x55\x1d\x21"     ; policyMappings      (same)
        #"\x55\x1d\x36"     ; inhibitAnyPolicy    (same)
        #"\x55\x1d\x1f"     ; cRLDistributionPoints (no CRL processing)
        #"\x2b\x06\x01\x05\x05\x07\x01\x0e"))   ; proxyCertInfo (libssl lists it as supported)

(define (oid-symbol d)
  (cond
    [(der-oid=? d oid-sha256-rsa) (values 'rsa-pkcs1 'sha256)]
    [(der-oid=? d oid-sha384-rsa) (values 'rsa-pkcs1 'sha384)]
    [(der-oid=? d oid-sha512-rsa) (values 'rsa-pkcs1 'sha512)]
    [(der-oid=? d oid-rsassa-pss) (values 'rsa-pss #f)]  ; digest read from params
    [(der-oid=? d oid-ecdsa-sha256) (values 'ecdsa 'sha256)]
    [(der-oid=? d oid-ecdsa-sha384) (values 'ecdsa 'sha384)]
    [(der-oid=? d oid-ecdsa-sha512) (values 'ecdsa 'sha512)]
    [(der-oid=? d oid-ed25519) (values 'ed25519 #f)]
    [else (values 'unknown #f)]))

;; Digest OID inside RSASSA-PSS-params (hashAlgorithm [0]).
(define oid-sha256 #"\x60\x86\x48\x01\x65\x03\x04\x02\x01")
(define oid-sha384 #"\x60\x86\x48\x01\x65\x03\x04\x02\x02")
(define oid-sha512 #"\x60\x86\x48\x01\x65\x03\x04\x02\x03")

(define (pss-digest algid-seq)
  ;; AlgorithmIdentifier { OID rsassa-pss, params SEQUENCE { [0] hashAlg ... } }
  (define kids (der-children algid-seq))
  (cond
    [(and (>= (length kids) 2) (= #x30 (der-tag (cadr kids))))
     (let ([params (der-children (cadr kids))])
       (let loop ([ps params])
         (cond
           [(null? ps) 'sha256]
           [(and (der-tag-context? (car ps)) (= 0 (der-tag-number (car ps))))
            (let* ([h (der-explicit (car ps))]
                   [hoid (car (der-children h))])
              (cond [(der-oid=? hoid oid-sha384) 'sha384]
                    [(der-oid=? hoid oid-sha512) 'sha512]
                    [else 'sha256]))]
           [else (loop (cdr ps))])))]
    [else 'sha256]))

(define (parse-name seq)
  ;; Name ::= SEQUENCE OF RelativeDistinguishedName (SET OF AttrTypeAndValue)
  (for*/list ([rdn (in-list (der-children seq))]
              [atv (in-list (der-children rdn))])
    (define kids (der-children atv))
    (cons (bytes->oid-string (car kids))
          (subbytes (der-bytes (cadr kids)) (der-start (cadr kids)) (der-end (cadr kids))))))

(define (name->string name-alist)
  ;; A readable RFC2253-ish rendering, CN first.
  (string-join
   (for/list ([kv (in-list name-alist)])
     (string-append (attr-short (car kv)) "=" (bytes->string/latin-1 (cdr kv))))
   ", "))

(define (attr-short oid)
  (cond [(string=? oid "2.5.4.3") "CN"]
        [(string=? oid "2.5.4.10") "O"]
        [(string=? oid "2.5.4.11") "OU"]
        [(string=? oid "2.5.4.6") "C"]
        [(string=? oid "2.5.4.7") "L"]
        [(string=? oid "2.5.4.8") "ST"]
        [else oid]))

(define (bit-string-content d)
  ;; drop the leading unused-bits octet
  (subbytes (der-bytes d) (add1 (der-start d)) (der-end d)))

(define (parse-spki spki)
  (define kids (der-children spki))
  (define alg (car kids))
  (define key-bits (cadr kids))
  (define alg-oid (car (der-children alg)))
  (cond
    [(der-oid=? alg-oid oid-rsa-encryption)
     (define rsa (der-read (bit-string-content key-bits)))
     (define rk (der-children rsa))
     (define n (trim-int (int-bytes (car rk))))
     (define e (trim-int (int-bytes (cadr rk))))
     (pubkey 'rsa n e #f #f)]
    [(der-oid=? alg-oid oid-ec-pubkey)
     (define curve
       (let ([params (cadr (der-children alg))])
         (cond [(der-oid=? params oid-p256) 'p256]
               [(der-oid=? params oid-p384) 'p384]
               [(der-oid=? params oid-p521) 'p521]
               [else 'unknown])))
     (define point (bit-string-content key-bits))
     ;; the C verification functions read a point of the curve's fixed
     ;; length, so a key of any other shape is not a usable key
     (if (ec-point-ok? curve point)
         (pubkey 'ec #f #f curve point)
         (pubkey 'unknown #f #f #f #f))]
    [(der-oid=? alg-oid oid-ed25519)
     (define key (bit-string-content key-bits))
     (if (ed25519-public-key-ok? key)
         (pubkey 'ed25519 #f #f #f key)
         (pubkey 'unknown #f #f #f #f))]
    [else (pubkey 'unknown #f #f #f #f)]))

;; An uncompressed point of the curve's size (SEC 1 section 2.3.3):
;; 0x04, then two field elements. A curve that is not supported has
;; no size here; verification rejects such a key by its curve.
(define (ec-point-ok? curve point)
  (define len (case curve [(p256) 65] [(p384) 97] [(p521) 133] [else #f]))
  (or (not len)
      (and (= (bytes-length point) len)
           (= (bytes-ref point 0) 4))))

(define (ed25519-public-key-ok? key)
  (= (bytes-length key) 32))

(define (int-bytes d) (subbytes (der-bytes d) (der-start d) (der-end d)))
(define (trim-int bs)
  (let loop ([i 0])
    (if (and (< i (sub1 (bytes-length bs))) (zero? (bytes-ref bs i)))
        (loop (add1 i))
        (subbytes bs i))))

;; A GeneralName -> (type . value): dNSName/rfc822Name/URI as strings,
;; iPAddress as bytes (address, or address||mask in a constraint),
;; directoryName as a parsed name, anything else as 'other.
(define (parse-general-name gn)
  (case (and (der-tag-context? gn) (der-tag-number gn))
    [(1) (cons 'email (bytes->string/latin-1 (der-content gn)))]
    [(2) (cons 'dns (bytes->string/latin-1 (der-content gn)))]
    [(6) (cons 'uri (bytes->string/latin-1 (der-content gn)))]
    [(7) (cons 'ip (der-content gn))]
    [(4) (cons 'dn (parse-name (car (der-children gn))))]     ; [4] EXPLICIT Name
    [else (cons 'other #f)]))

(define (parse-extensions ext-explicit)
  ;; ext-explicit is the [3] EXPLICIT wrapper; inside is SEQUENCE OF Extension
  (define seq (der-explicit ext-explicit))
  (define san '()) (define san-other '()) (define is-ca #f) (define path-len #f)
  (define ku #f) (define eku #f) (define nc #f) (define critical-unknown '())
  (for ([ext (in-list (der-children seq))])
    (define kids (der-children ext))
    (define oid (car kids))
    ;; optional critical BOOLEAN then OCTET STRING
    (define critical? (and (= #x01 (der-tag (cadr kids)))
                           (not (zero? (bytes-ref (der-bytes (cadr kids)) (der-start (cadr kids)))))))
    (define val-oct (if (= #x01 (der-tag (cadr kids))) (caddr kids) (cadr kids)))
    (define val (der-read (subbytes (der-bytes val-oct) (der-start val-oct) (der-end val-oct))))
    (when (and critical? (not (for/or ([k (in-list known-critical-exts)]) (der-oid=? oid k))))
      (set! critical-unknown (cons (bytes->oid-string oid) critical-unknown)))
    (cond
      [(der-oid=? oid oid-ext-san)
       (define names (map parse-general-name (der-children val)))
       (set! san (for/list ([n (in-list names)] #:when (eq? (car n) 'dns)) (cdr n)))
       (set! san-other (for/list ([n (in-list names)] #:unless (eq? (car n) 'dns)) n))]
      [(der-oid=? oid oid-ext-nc)
       ;; NameConstraints ::= SEQUENCE { permitted [0] IMPLICIT GeneralSubtrees OPTIONAL,
       ;;                                excluded  [1] IMPLICIT GeneralSubtrees OPTIONAL }
       ;; GeneralSubtree ::= SEQUENCE { base GeneralName, minimum, maximum }
       (define (subtrees d)
         (for/list ([st (in-list (der-children d))])
           (parse-general-name (car (der-children st)))))
       (define permitted '()) (define excluded '())
       (for ([k (in-list (der-children val))])
         (case (and (der-tag-context? k) (der-tag-number k))
           [(0) (set! permitted (subtrees k))]
           [(1) (set! excluded (subtrees k))]))
       (set! nc (cons permitted excluded))]
      [(der-oid=? oid oid-ext-bc)
       (define bkids (der-children val))
       (when (and (pair? bkids) (= #x01 (der-tag (car bkids))))
         (set! is-ca (not (zero? (bytes-ref (der-bytes (car bkids)) (der-start (car bkids)))))))
       (for ([k (in-list bkids)] #:when (= #x02 (der-tag k)))
         (set! path-len (der-uint k)))]
      [(der-oid=? oid oid-ext-ku)
       (set! ku (parse-key-usage val))]
      [(der-oid=? oid oid-ext-eku)
       (set! eku (for/list ([o (in-list (der-children val))]) (bytes->oid-string o)))]))
  (values san is-ca path-len ku eku san-other nc critical-unknown))

(define ku-bits '(digital-signature non-repudiation key-encipherment
                  data-encipherment key-agreement key-cert-sign
                  crl-sign encipher-only decipher-only))
(define (parse-key-usage bitstr)
  ;; BIT STRING: first content octet = unused bits, then the bits MSB-first
  (define bs (der-bytes bitstr))
  (define start (add1 (der-start bitstr)))
  (for/list ([bit (in-naturals)]
             [name (in-list ku-bits)]
             #:when (let ([byte-i (+ start (quotient bit 8))])
                      (and (< byte-i (der-end bitstr))
                           (bitwise-bit-set? (bytes-ref bs byte-i) (- 7 (remainder bit 8))))))
    name))

;; Parses a DER certificate into a `certificate` struct.
(define (parse-certificate der-bytes*)
  (define cert (der-read der-bytes*))
  (define kids (der-children cert))
  (define tbs (car kids))
  (define sig-algid (cadr kids))
  (define sig-bits (caddr kids))
  (define tbs-kids (der-children tbs))
  ;; optional version [0]
  (define after-ver
    (if (and (pair? tbs-kids) (der-tag-context? (car tbs-kids))
             (= 0 (der-tag-number (car tbs-kids))))
        (cdr tbs-kids) tbs-kids))
  ;; serial, sigalg, issuer, validity, subject, spki, then optional [1][2][3]
  (define serial (car after-ver))
  (define _sig (cadr after-ver))
  (define issuer (caddr after-ver))
  (define validity (cadddr after-ver))
  (define subject (list-ref after-ver 4))
  (define spki (list-ref after-ver 5))
  (define rest (list-tail after-ver 6))
  (define val-kids (der-children validity))
  (define-values (sig-alg sig-digest0) (oid-symbol (car (der-children sig-algid))))
  (define sig-digest (if (eq? sig-alg 'rsa-pss) (pss-digest sig-algid) sig-digest0))
  (define-values (san is-ca path-len ku eku san-other nc critical-unknown)
    (let ([ext (for/or ([r (in-list rest)]
                        #:when (and (der-tag-context? r) (= 3 (der-tag-number r)))) r)])
      (if ext (parse-extensions ext) (values '() #f #f #f #f '() #f '()))))
  (certificate
   der-bytes* (der-start cert) (der-end tbs)   ; full TBSCertificate TLV (tag..end)
   sig-alg sig-digest
   (bit-string-content sig-bits)
   (parse-spki spki)
   (raw-time (car val-kids)) (raw-time (cadr val-kids))
   (parse-name subject) (parse-name issuer)
   san is-ca path-len ku eku san-other nc critical-unknown
   (if (and (pair? (der-children tbs)) (= #xA0 (der-tag (car (der-children tbs)))))
       (add1 (der-uint (car (der-children (car (der-children tbs))))))
       1)))

(define (raw-time d) (bytes->string/latin-1 (der-content d)))

;; ---- self-signed, as libssl decides it ----
;; OpenSSL 3 (crypto/x509/v3_purp.c, EXFLAG_SS) calls a certificate
;; self-signed when its subject equals its issuer, its authorityKeyIdentifier
;; (if any) matches the certificate itself (keyIdentifier against its own
;; subjectKeyIdentifier, authorityCertIssuer against its issuer name,
;; authorityCertSerialNumber against its serial number), and its signature
;; algorithm belongs to its public key's algorithm. The signature is not
;; verified: by default OpenSSL does not check a trust anchor's own
;; signature, so a pinned certificate signed with an algorithm this verifier
;; does not implement (sha1WithRSAEncryption, DSA, Ed448, ...) or with a
;; damaged signature is still usable as its own anchor.
(define (certificate-self-signed? c)
  (and (equal? (certificate-subject c) (certificate-issuer c))
       (let* ([kids (der-children (der-read (certificate-der c)))]
              [after-ver (tbs-after-version (der-children (car kids)))]
              [sig-family (alg-family (car (der-children (cadr kids))))]
              [key-family (alg-family (car (der-children (car (der-children (list-ref after-ver 5))))))])
         (and sig-family (eq? sig-family key-family)
              (akid-matches-self? c after-ver)))))

(define (tbs-after-version tbs-kids)
  (if (and (pair? tbs-kids) (der-tag-context? (car tbs-kids)) (= 0 (der-tag-number (car tbs-kids))))
      (cdr tbs-kids)
      tbs-kids))

;; The parsed extnValue of extension `oid` in a TBSCertificate (given its
;; fields after the version), or #f when the certificate has none.
(define (tbs-extension after-ver oid)
  (define ext (for/or ([r (in-list (list-tail after-ver 6))])
                (and (der-tag-context? r) (= 3 (der-tag-number r)) r)))
  (and ext
       (for/or ([e (in-list (der-children (der-explicit ext)))])
         (define ks (der-children e))
         (and (der-oid=? (car ks) oid)
              (der-read (der-content (if (= #x01 (der-tag (cadr ks))) (caddr ks) (cadr ks))))))))

;; AuthorityKeyIdentifier ::= SEQUENCE { keyIdentifier [0] OPTIONAL,
;;   authorityCertIssuer [1] GeneralNames OPTIONAL, authorityCertSerialNumber [2] OPTIONAL }
(define (akid-matches-self? c after-ver)
  (define akid (tbs-extension after-ver oid-ext-akid))
  (define skid (tbs-extension after-ver oid-ext-skid))
  (define serial (car after-ver))
  (or (not akid)
      (for/and ([k (in-list (der-children akid))])
        (case (der-tag k)
          [(#x80) (or (not skid) (equal? (der-content k) (der-content skid)))]
          [(#xa1) (for/and ([gn (in-list (der-children k))])
                    (define n (parse-general-name gn))
                    (or (not (eq? (car n) 'dn)) (equal? (cdr n) (certificate-issuer c))))]
          [(#x82) (equal? (der-content k) (der-content serial))]
          [else #t]))))

;; Algorithm family of a signature-algorithm or public-key-algorithm OID.
(define (alg-family oid)
  (define b (der-content oid))
  (define (prefix? p) (and (> (bytes-length b) (bytes-length p)) (equal? (subbytes b 0 (bytes-length p)) p)))
  (cond
    [(prefix? #"\x2a\x86\x48\x86\xf7\x0d\x01\x01") 'rsa]   ; 1.2.840.113549.1.1.n: rsaEncryption, RSASSA-PSS, *WithRSAEncryption
    [(prefix? #"\x2a\x86\x48\xce\x3d\x04") 'ec]            ; 1.2.840.10045.4.*: ecdsa-with-*
    [(equal? b #"\x2a\x86\x48\xce\x3d\x02\x01") 'ec]       ; 1.2.840.10045.2.1: id-ecPublicKey
    [(prefix? #"\x2a\x86\x48\xce\x38\x04") 'dsa]           ; 1.2.840.10040.4.n: id-dsa, dsa-with-sha1
    [(prefix? #"\x60\x86\x48\x01\x65\x03\x04\x03")       ; 2.16.840.1.101.3.4.3.n (NIST): 1-8 DSA, 9-12 ECDSA, 13-16 RSA (SHA-2/SHA-3)
     (define n (bytes-ref b (sub1 (bytes-length b))))
     (cond [(<= 1 n 8) 'dsa] [(<= 9 n 12) 'ec] [(<= 13 n 16) 'rsa] [else #f])]
    [(equal? b #"\x2b\x65\x70") 'ed25519]                     ; 1.3.101.112
    [(equal? b #"\x2b\x65\x71") 'ed448]                       ; 1.3.101.113
    [else #f]))

;; Convenience: returns (values tbs-bytes sig-alg sig-digest signature).
(define (cert-signature-inputs c)
  (values (subbytes (certificate-der c) (certificate-tbs-start c) (certificate-tbs-end c))
          (certificate-sig-alg c) (certificate-sig-digest c) (certificate-signature c)))

;; The certificate blocks of a PEM file (bytes), in order, as (cons
;; trusted? der). The labels are libssl's: CERTIFICATE, X509 CERTIFICATE
;; and TRUSTED CERTIFICATE; a TRUSTED CERTIFICATE is a certificate
;; followed by OpenSSL's auxiliary trust data. Other blocks (keys,
;; requests, CRLs) are skipped. Uses the C base64 decoder.
(define (pem-certificate-blocks pem)
  (define s (if (bytes? pem) pem (string->bytes/utf-8 pem)))
  (let loop ([pos 0] [acc '()])
    (define b (regexp-match-positions #rx#"-----BEGIN ([A-Z0-9 ]*)-----" s pos))
    (cond
      [(not b) (reverse acc)]
      [else
       (define label (subbytes s (caadr b) (cdadr b)))
       (define body-start (cdar b))
       (define e (regexp-match-positions #rx#"-----END [A-Z0-9 ]*-----" s body-start))
       (cond
         [(not e) (reverse acc)]
         [else
          (define keep? (regexp-match? #rx#"^(X509 |TRUSTED )?CERTIFICATE$" label))
          (define der (and keep? (base64-decode (subbytes s body-start (caar e)))))
          (loop (cdar e) (if der
                             (cons (cons (equal? label #"TRUSTED CERTIFICATE") der) acc)
                             acc))])])))

;; Splits a PEM file (bytes) into a list of DER certificates, one per
;; certificate block. The auxiliary trust data of a TRUSTED CERTIFICATE
;; is dropped; pem->trust-entries keeps it.
(define (pem->der-list pem)
  (for/list ([b (in-list (pem-certificate-blocks pem))])
    (define bs (cdr b))
    (if (car b)
        (with-handlers ([exn:fail? (lambda (_) bs)])      ; unparsable: left for the caller to reject
          (define-values (_ end) (der-read-at bs 0 (bytes-length bs)))
          (subbytes bs 0 end))
        bs)))

;; A certificate with OpenSSL auxiliary trust data (X509_CERT_AUX), as
;; `openssl x509 -addtrust/-addreject -trustout` writes it. trust and
;; reject are lists of purpose OIDs (dotted strings), or #f when absent.
;; rktcrypto-verify.rkt applies them as libssl's trust check does.
(struct trust-entry (der trust reject) #:transparent)

;; Like pem->der-list, but a TRUSTED CERTIFICATE whose auxiliary data
;; names trusted or rejected purposes yields a trust-entry. One whose
;; auxiliary data does not parse is dropped: a damaged restriction must
;; not turn into unrestricted trust.
(define (pem->trust-entries pem)
  (for*/list ([b (in-list (pem-certificate-blocks pem))]
              [v (in-value (if (car b) (parse-trusted-certificate (cdr b)) (cdr b)))]
              #:when v)
    v))

;; certificate || X509_CERT_AUX, where
;;   X509_CERT_AUX ::= SEQUENCE {
;;     trust  SEQUENCE OF OBJECT IDENTIFIER OPTIONAL,
;;     reject [0] IMPLICIT SEQUENCE OF OBJECT IDENTIFIER OPTIONAL,
;;     alias  UTF8String OPTIONAL,
;;     keyid  OCTET STRING OPTIONAL,
;;     other  [1] IMPLICIT SEQUENCE OF AlgorithmIdentifier OPTIONAL }
;; -> DER bytes (no purposes listed), a trust-entry, or #f (malformed)
(define (parse-trusted-certificate bs)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define len (bytes-length bs))
    (define-values (_ cert-end) (der-read-at bs 0 len))
    (cond
      [(= cert-end len) bs]
      [else
       (define-values (aux aux-end) (der-read-at bs cert-end len))
       (unless (and (= (der-tag aux) #x30) (= aux-end len))
         (error 'parse-trusted-certificate "bad auxiliary data"))
       (define (purposes d)
         (for/list ([o (in-list (der-children d))])
           (unless (= (der-tag o) #x06) (error 'parse-trusted-certificate "bad purpose"))
           (bytes->oid-string o)))
       (define kids (der-children aux))
       (define trust (for/first ([k (in-list kids)] #:when (= (der-tag k) #x30)) (purposes k)))
       (define reject (for/first ([k (in-list kids)] #:when (= (der-tag k) #xa0)) (purposes k)))
       (define der (subbytes bs 0 cert-end))
       (if (or trust reject) (trust-entry der trust reject) der)])))

(provide (struct-out trust-entry) pem->trust-entries)

(provide name->string)

;; Loads a private key from PEM bytes. Returns (cons type der/scalar):
;;   'rsa     -> PKCS#1 RSAPrivateKey DER (what rktcrypto_rsa_sign_msg wants)
;;   'p256 / 'p384 / 'p521 -> raw private scalar (32 / 48 / 66 bytes)
;;   'ed25519 -> 32-byte seed
;; Handles "RSA PRIVATE KEY" (PKCS#1), "EC PRIVATE KEY" (SEC1, curve from
;; its parameters), and "PRIVATE KEY" (PKCS#8 wrapping any of them).
(define (pem->private-key pem [password #f])
  (define s (if (bytes? pem) pem (string->bytes/utf-8 pem)))
  (define m (regexp-match #rx#"-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----(.*?)-----END" s))
  (unless m (error 'pem->private-key "no private key block found"))
  (define label (cadr m))
  (define der (or (base64-decode (caddr m)) (error 'pem->private-key "invalid base64 in private key block")))
  (cond
    [(regexp-match? #rx#"ENCRYPTED PRIVATE KEY" label)           ; PKCS#8 PBES2
     (unless password (error 'pem->private-key "encrypted private key requires a password"))
     (pkcs8->key (decrypt-pkcs8-pbes2 der password))]
    [(regexp-match? #rx#"RSA PRIVATE KEY" label) (cons 'rsa der)]
    [(regexp-match? #rx#"EC PRIVATE KEY" label) (ec-key-info->key (sec1->ec-key-info der) #t)]
    [else (pkcs8->key der)]))

;; ---- EC private keys: what the bytes say ----
;; An EC private key read without deciding anything about it:
;;   curve: 'p256, 'p384 or 'p521; the dotted OID string of a named curve
;;     this library does not implement; or 'unknown when the bytes name no
;;     curve
;;   curve-source: where the curve came from -- 'oid (namedCurve), 'explicit
;;     (specifiedCurve parameters, identified as P-256, P-384 or P-521),
;;     'implicit (implicitlyCA: NULL parameters, which name no curve), or
;;     'none (no parameters at all)
;;   scalar: the privateKey octets as encoded
;;   public-key: the publicKey [1] point octets, or #f when absent
;; In PKCS#8 the parameters may appear in the AlgorithmIdentifier, in the
;; SEC1 body's [0], or both; when the AlgorithmIdentifier names a curve, a
;; [0] must name the same one, or the key is malformed.
(struct ec-private-key-info (curve curve-source scalar public-key) #:transparent)

;; SEC1 ECPrivateKey ::= SEQUENCE { version INTEGER, privateKey OCTET STRING,
;;   parameters [0] EXPLICIT ECParameters OPTIONAL, publicKey [1] OPTIONAL }
;; outer-curve / outer-source: the curve of a PKCS#8 AlgorithmIdentifier
;; around it ('unknown / 'none for a bare SEC1 key).
(define (sec1->ec-key-info der [outer-curve 'unknown] [outer-source 'none])
  (define kids (der-children (der-read der)))
  (unless (and (>= (length kids) 2) (= #x04 (der-tag (cadr kids))))
    (error 'pem->private-key "malformed EC private key: no privateKey octet string"))
  (define raw (der-content (cadr kids)))
  (define (tagged n)   ; the element inside the [n] EXPLICIT field, #f when absent
    (for/first ([k (in-list (cddr kids))]
                #:when (and (der-tag-context? k) (= n (der-tag-number k))))
      (define cs (der-children k))
      (when (null? cs) (error 'pem->private-key "malformed EC private key: empty [~a]" n))
      (car cs)))
  (define params (tagged 0))
  (define pub (tagged 1))
  (when (and pub (not (and (= #x03 (der-tag pub)) (> (bytes-length (der-content pub)) 1))))
    (error 'pem->private-key "malformed EC private key: [1] is not a public key"))
  (define-values (curve source)
    (cond
      [params
       (define-values (c src) (ec-params-info params))
       ;; a curve named in both places must be the same curve (implicitlyCA
       ;; in [0] against a named outer curve does not count as the same)
       (when (and (memq outer-source '(oid explicit)) (not (equal? c outer-curve)))
         (error 'pem->private-key "malformed EC private key: the PKCS#8 and SEC1 parameters name different curves"))
       (values c src)]
      [else (values outer-curve outer-source)]))
  (ec-private-key-info curve source raw (and pub (bit-string-content pub))))

;; PKCS#8 PrivateKeyInfo with an id-ecPublicKey AlgorithmIdentifier -> ec-private-key-info
(define (pkcs8->ec-key-info der)
  (define kids (der-children (der-read der)))
  (define algid (cadr kids))
  (unless (der-oid=? (car (der-children algid)) oid-ec-pubkey)
    (error 'pem->private-key "not an EC private key"))
  (define params (let ([ks (der-children algid)]) (and (pair? (cdr ks)) (cadr ks))))
  (define-values (curve source) (if params (ec-params-info params) (values 'unknown 'none)))
  (sec1->ec-key-info (der-content (caddr kids)) curve source))

;; An EC private key as PEM ("EC PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED
;; PRIVATE KEY" with `password`) or DER (SEC1 or PKCS#8) -> ec-private-key-info.
;; Raises when the bytes are not an EC private key or do not parse, or when
;; explicit curve parameters describe a curve other than P-256/384/521.
(define (bytes->ec-key-info bs [password #f])
  (define m (regexp-match #rx#"-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----(.*?)-----END" bs))
  (cond
    [m
     (define label (cadr m))
     (define der (or (base64-decode (caddr m)) (error 'pem->private-key "invalid base64 in private key block")))
     (cond
       [(regexp-match? #rx#"ENCRYPTED PRIVATE KEY" label)
        (unless password (error 'pem->private-key "encrypted private key requires a password"))
        (pkcs8->ec-key-info (decrypt-pkcs8-pbes2 der password))]
       [(regexp-match? #rx#"EC PRIVATE KEY" label) (sec1->ec-key-info der)]
       [(regexp-match? #rx#"^PRIVATE KEY" label) (pkcs8->ec-key-info der)]
       [else (error 'pem->private-key "not an EC private key")])]
    [else
     (define kids (with-handlers ([exn:fail? (lambda (_) (error 'pem->private-key "not a PEM or DER private key"))])
                    (der-children (der-read bs))))
     (cond
       [(and (>= (length kids) 3) (= #x30 (der-tag (cadr kids)))) (pkcs8->ec-key-info bs)]
       [(and (>= (length kids) 2) (= #x02 (der-tag (car kids))) (= #x04 (der-tag (cadr kids)))) (sec1->ec-key-info bs)]
       [else (error 'pem->private-key "not an EC private key")])]))

;; The legacy key loaders' reading of an ec-private-key-info: (cons curve
;; scalar), the scalar padded to the field size. A key that names no curve
;; is read as P-256 only when it is a bare SEC1 structure (`standalone?`: an
;; "EC PRIVATE KEY" PEM block or SEC1 DER, not the inside of PKCS#8) whose
;; privateKey is 32 octets (RFC 5915 fixes the length) and whose [1] public
;; key is the P-256 point of the scalar, which identifies the curve. A key
;; with neither parameters nor a public key is refused, as OpenSSL 3.6 and
;; LibreSSL 3.3 refuse it: nothing in it tells the curve. (Before
;; ec-private-key->pem wrote [0] and [1] it wrote such keys, and they were
;; read as P-256; read-ec-private-key still reads them, reporting the curve
;; as 'unknown.)
(define (ec-key-info->key info standalone?)
  (define raw (ec-private-key-info-scalar info))
  (define pub (ec-private-key-info-public-key info))
  (define curve
    (match-curve (ec-private-key-info-curve info)
                 (lambda ()
                   (if (and standalone?
                            (eq? (ec-private-key-info-curve-source info) 'none)
                            (= 32 (bytes-length raw))
                            pub
                            (p256-public-key-of? raw pub))
                       'p256
                       (error 'pem->private-key "EC private key without a named curve")))))
  (define size (case curve [(p256) 32] [(p384) 48] [(p521) 66]))
  (when (> (bytes-length raw) size) (error 'pem->private-key "EC private key longer than the field"))
  (cons curve (if (< (bytes-length raw) size)
                  (bytes-append (make-bytes (- size (bytes-length raw)) 0) raw)
                  raw)))
(define (match-curve c none)
  (cond [(memq c '(p256 p384 p521)) c]
        [(string? c) (error 'pem->private-key "unsupported EC curve ~a" c)]
        [else (none)]))
;; Is `point` (SEC1 uncompressed 04||x||y or compressed 02/03||x) the P-256
;; public key of `scalar`?
(define (p256-public-key-of? scalar point)
  (define full (make-bytes 65))
  (and (eqv? 1 (rktcrypto_p256_pubkey full scalar))
       (case (and (positive? (bytes-length point)) (bytes-ref point 0))
         [(4) (equal? point full)]
         [(2 3) (and (= 33 (bytes-length point))
                     (equal? (subbytes point 1) (subbytes full 1 33))
                     (= (- (bytes-ref point 0) 2) (bitwise-and 1 (bytes-ref full 64))))]
         [else #f])))

;; Group order n of a supported curve, big-endian, from the reference
;; parameters below.
(define (ec-curve-order curve)
  (list-ref (cdr (or (assq curve explicit-curves) (raise-argument-error 'ec-curve-order "(or/c 'p256 'p384 'p521)" curve)))
            4))

;; ECParameters ::= CHOICE { namedCurve OID, specifiedCurve SpecifiedECDomain,
;; implicitlyCA NULL } (RFC 3279, SEC1 C.2) -> (values curve source), see
;; ec-private-key-info. macOS LibreSSL writes PKCS#8 EC keys with the curve
;; spelled out. An explicit curve is identified only when it is exactly
;; P-256, P-384 or P-521: prime, coefficients a and b, base point and order
;; must all match (a compressed base point is decompressed first); the
;; optional seed and cofactor are not compared. Any other explicit curve is
;; an error: there is no name to report for it.
(define (ec-params-info d)
  (case (der-tag d)
    [(#x06) (values (cond [(der-oid=? d oid-p256) 'p256]
                          [(der-oid=? d oid-p384) 'p384]
                          [(der-oid=? d oid-p521) 'p521]
                          [else (bytes->oid-string d)])
                    'oid)]
    [(#x30) (define k (specified-domain-key d))
            (values (or (and k (for/first ([c (in-list explicit-curves)] #:when (equal? k (cdr c))) (car c)))
                        (error 'pem->private-key "unsupported EC curve (explicit parameters)"))
                    'explicit)]
    [(#x05) (values 'unknown 'implicit)]
    [else (error 'pem->private-key "unsupported EC curve parameters")]))

;; SpecifiedECDomain ::= SEQUENCE { version, fieldID SEQ { prime-field OID, p INTEGER },
;;   curve SEQ { a OCTET STRING, b OCTET STRING, seed BIT STRING OPTIONAL },
;;   base OCTET STRING, order INTEGER, cofactor INTEGER OPTIONAL }
;; -> (list p a b base order), each with leading zero octets removed, or #f
;; when the structure does not have that shape.
(define (specified-domain-key d)
  (define (strip bs)
    (let loop ([i 0]) (if (and (< i (sub1 (bytes-length bs))) (zero? (bytes-ref bs i))) (loop (add1 i)) (subbytes bs i))))
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define ks (der-children d))
    (define field (der-children (list-ref ks 1)))
    (define curve (der-children (list-ref ks 2)))
    (unless (der-oid=? (car field) oid-prime-field) (error 'specified-domain-key "not a prime field"))
    (define p (strip (der-content (cadr field))))
    (define a (strip (der-content (car curve))))
    (define b (strip (der-content (cadr curve))))
    (define base (der-content (list-ref ks 3)))
    (list p a b
          (or (decompress-point base p a b) base)
          (strip (der-content (list-ref ks 4))))))

;; A compressed point 02/03 || x on y^2 = x^3 + ax + b over GF(p) ->
;; 04 || x || y, or #f when `pt` is not compressed or x is not on the curve.
;; The square root is (rhs)^((p+1)/4), valid for p = 3 mod 4 (P-256, P-384
;; and P-521 all are); for any other p this returns #f.
(define (decompress-point pt p-bs a-bs b-bs)
  (define (int bs) (for/fold ([v 0]) ([x (in-bytes bs)]) (+ (* v 256) x)))
  (define (int->bytes v len) (let ([out (make-bytes len 0)])
                               (for/fold ([v v]) ([i (in-range (sub1 len) -1 -1)])
                                 (bytes-set! out i (bitwise-and v 255)) (arithmetic-shift v -8))
                               out))
  (define (mod-expt b e m)
    (let loop ([b (modulo b m)] [e e] [r 1])
      (if (zero? e) r (loop (modulo (* b b) m) (arithmetic-shift e -1) (if (odd? e) (modulo (* r b) m) r)))))
  (define p (int p-bs))
  (define len (quotient (+ (integer-length p) 7) 8))
  (and (positive? (bytes-length pt))
       (memv (bytes-ref pt 0) '(2 3))
       (= (bytes-length pt) (add1 len))
       (= 3 (modulo p 4))
       (let* ([x (int (subbytes pt 1))]
              [rhs (modulo (+ (* x x x) (* (int a-bs) x) (int b-bs)) p)]
              [y0 (mod-expt rhs (quotient (+ p 1) 4) p)])
         (and (< x p)
              (= (modulo (* y0 y0) p) rhs)
              (let ([y (if (= (bitwise-and y0 1) (- (bytes-ref pt 0) 2)) y0 (modulo (- p y0) p))])
                (and (= (bitwise-and y 1) (- (bytes-ref pt 0) 2))   ; y = 0 has no odd root
                     (bytes-append (bytes 4) (int->bytes x len) (int->bytes y len))))))))

(define oid-prime-field #"\x2a\x86\x48\xce\x3d\x01\x01")   ; 1.2.840.10045.1.1
;; Reference values: `openssl ecparam -name <curve> -param_enc explicit -outform DER`
;; (OpenSSL 3.6.3), read with the same parser.
(define (hex->bytes h)
  (apply bytes (for/list ([i (in-range 0 (string-length h) 2)]) (string->number (substring h i (+ i 2)) 16))))
(define explicit-curves
  (for/list ([c (in-list (list (cons 'p256 (string-append
    "3081f7020101302c06072a8648ce3d0101022100ffffffff00000001000000000000000000000000ffffffffffffffff"
    "ffffffff305b0420ffffffff00000001000000000000000000000000fffffffffffffffffffffffc04205ac635d8aa3a"
    "93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b031500c49d360886e704936a6678e1139d26b7819f7e"
    "900441046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a"
    "7c0f9e162bce33576b315ececbb6406837bf51f5022100ffffffff00000000ffffffffffffffffbce6faada7179e84f3"
    "b9cac2fc632551020101")) (cons 'p384 (string-append
    "30820157020101303c06072a8648ce3d0101023100ffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    "fffffffffeffffffff0000000000000000ffffffff307b0430ffffffffffffffffffffffffffffffffffffffffffffff"
    "fffffffffffffffffeffffffff0000000000000000fffffffc0430b3312fa7e23ee7e4988e056be3f82d19181d9c6efe"
    "8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef031500a335926aa319a27a1d00896a6773a4827acd"
    "ac73046104aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e"
    "3872760ab73617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d"
    "7c90ea0e5f023100ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77a"
    "ecec196accc52973020101")) (cons 'p521 (string-append
    "308201c3020101304d06072a8648ce3d0101024201ffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff30819f044201ffffffff"
    "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    "fffffffffffffffffffffffffc04420051953eb9618e1c9a1f929a21a0b68540eea2da725b99b315f3b8b489918ef109"
    "e156193951ec7e937b1652c0bd3bb1bf073573df883d2c34f1ef451fd46b503f00031500d09e8800291cb85396cc6717"
    "393284aaa0da64ba0481850400c6858e06b70404e9cd9e3ecb662395b4429c648139053fb521f828af606b4d3dbaa14b"
    "5e77efe75928fe1dc127a2ffa8de3348b3c1856a429bf97e7e31c2e5bd66011839296a789a3bc0045c8a5fb42c7d1bd9"
    "98f54449579b446817afbd17273e662c97ee72995ef42640c550b9013fad0761353c7086a272c24088be94769fd16650"
    "024201fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148"
    "f709a5d03bb5c9b8899c47aebb6fb71e91386409020101"))))])
    (cons (car c) (or (specified-domain-key (der-read (hex->bytes (cdr c))))
                      (error 'explicit-curves "reference parameters for ~a do not parse" (car c))))))

;; PKCS#8 PrivateKeyInfo ::= SEQUENCE { version, algId SEQ{OID..}, key OCTET STRING }
(define (pkcs8->key der)
  (define kids (der-children (der-read der)))
  (define algid (cadr kids))
  (define alg-oid (car (der-children algid)))
  (define inner (der-content (caddr kids)))
  (cond
    [(der-oid=? alg-oid oid-rsa-encryption) (cons 'rsa inner)]
    [(der-oid=? alg-oid oid-ec-pubkey)
     ;; NULL (implicitlyCA) or absent parameters name no curve: the SEC1 body's
     ;; own [0] must then name it, or the key is rejected
     (ec-key-info->key (pkcs8->ec-key-info der) #f)]
    ;; RFC 8410: the key is an OCTET STRING holding CurvePrivateKey (the 32-byte seed)
    [(der-oid=? alg-oid oid-ed25519)
     (define seed (der-content (der-read inner)))
     (unless (= 32 (bytes-length seed)) (error 'pem->private-key "Ed25519 private key is not 32 bytes"))
     (cons 'ed25519 seed)]
    [else (error 'pem->private-key "unsupported PKCS#8 key algorithm")]))

;; ---- Encrypted PKCS#8 (PBES2 = PBKDF2 + AES-CBC), RFC 8018 §6.2 ----
;;   EncryptedPrivateKeyInfo ::= SEQUENCE { encAlg AlgorithmIdentifier, encData OCTET STRING }
;;   PBES2-params ::= SEQUENCE { keyDerivationFunc(PBKDF2), encryptionScheme(AES-CBC) }
;;   PBKDF2-params ::= SEQUENCE { salt OCTET STRING, iter INTEGER, [keyLen INTEGER], [prf SEQ] }
(define oid-pbes2       #"\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0d") ; 1.2.840.113549.1.5.13
(define oid-pbkdf2      #"\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0c") ; 1.2.840.113549.1.5.12
(define oid-aes128-cbc  #"\x60\x86\x48\x01\x65\x03\x04\x01\x02") ; 2.16.840.1.101.3.4.1.2
(define oid-aes192-cbc  #"\x60\x86\x48\x01\x65\x03\x04\x01\x16")
(define oid-aes256-cbc  #"\x60\x86\x48\x01\x65\x03\x04\x01\x2a")
(define oid-hmac-sha1   #"\x2a\x86\x48\x86\xf7\x0d\x02\x07") ; 1.2.840.113549.2.7
(define oid-hmac-sha256 #"\x2a\x86\x48\x86\xf7\x0d\x02\x09")
(define oid-hmac-sha384 #"\x2a\x86\x48\x86\xf7\x0d\x02\x0a")
(define oid-hmac-sha512 #"\x2a\x86\x48\x86\xf7\x0d\x02\x0b")
(define RKT-SHA1 14)                                          ; RKTCRYPTO_SHA1

(define (pbes2-prf->alg oid)
  (cond [(der-oid=? oid oid-hmac-sha256) SHA256]
        [(der-oid=? oid oid-hmac-sha384) SHA384]
        [(der-oid=? oid oid-hmac-sha512) SHA512]
        [(der-oid=? oid oid-hmac-sha1)   RKT-SHA1]
        [else (error 'pem->private-key "unsupported PBKDF2 PRF")]))
(define (pbes2-aes-keylen oid)
  (cond [(der-oid=? oid oid-aes128-cbc) 16]
        [(der-oid=? oid oid-aes192-cbc) 24]
        [(der-oid=? oid oid-aes256-cbc) 32]
        [else (error 'pem->private-key "unsupported PBES2 encryption scheme (only AES-CBC)")]))

;; The iteration count, IV and ciphertext come from the file. The
;; bound on the count keeps a file from making the caller compute for
;; an unbounded time. Counts in use are below 10^6 (OpenSSL writes
;; 2048 by default; current guidance for HMAC-SHA256 is 600000).
(define pbes2-max-iterations 10000000)
(define (check-pbe-iterations who iters)
  (unless (and (exact-integer? iters) (<= 1 iters pbes2-max-iterations))
    (error who "iteration count out of range")))
(define (check-pbes2-parameters who iters iv ct)
  (check-pbe-iterations who iters)
  (unless (= (bytes-length iv) 16)
    (error who "AES-CBC IV is not 16 bytes"))
  (unless (and (positive? (bytes-length ct)) (zero? (remainder (bytes-length ct) 16)))
    (error who "encrypted data is not a positive multiple of the block size")))

(define (decrypt-pkcs8-pbes2 der password)
  (define kids (der-children (der-read der)))
  (define enc-alg (car kids))
  (define ct (der-content (cadr kids)))
  (define ea (der-children enc-alg))
  (unless (der-oid=? (car ea) oid-pbes2) (error 'pem->private-key "only PBES2 encrypted keys are supported"))
  (define params (der-children (cadr ea)))                  ; [kdf, enc]
  (define kdf (der-children (car params)))                  ; [oid-pbkdf2, pbkdf2-params]
  (unless (der-oid=? (car kdf) oid-pbkdf2) (error 'pem->private-key "only PBKDF2 key derivation is supported"))
  (define pk (der-children (cadr kdf)))                      ; [salt, iter, opt keyLen, opt prf]
  (define salt (der-content (car pk)))
  (define iters (der-uint (cadr pk)))
  (define rest (cddr pk))
  (define explicit-keylen (for/or ([c (in-list rest)] #:when (= #x02 (der-tag c))) (der-uint c)))
  (define prf-alg (let ([p (for/or ([c (in-list rest)] #:when (= #x30 (der-tag c))) c)])
                    (if p (pbes2-prf->alg (car (der-children p))) RKT-SHA1)))  ; default hmacWithSHA1
  (define enc (der-children (cadr params)))                 ; [enc-oid, iv]
  (define keylen (pbes2-aes-keylen (car enc)))
  ;; RFC 8018: a keyLength, when present, is the key length of the
  ;; encryption scheme; the file must not choose another one
  (unless (or (not explicit-keylen) (eqv? explicit-keylen keylen))
    (error 'pem->private-key "PBKDF2 keyLength does not match the encryption scheme"))
  (define iv (der-content (cadr enc)))
  (check-pbes2-parameters 'pem->private-key iters iv ct)
  (define pw (if (bytes? password) password (string->bytes/utf-8 password)))
  (define dk (make-bytes keylen))
  (unless (eqv? 1 (rktcrypto_pbkdf2 prf-alg pw (bytes-length pw) salt (bytes-length salt) iters dk keylen))
    (error 'pem->private-key "PBKDF2 failed"))
  (define pt (make-bytes (bytes-length ct)))
  (rktcrypto_aes_cbc_decrypt dk keylen iv ct pt (bytes-length ct))
  ;; strip PKCS#7 padding — a wrong password almost always yields invalid padding
  (define n (bytes-ref pt (sub1 (bytes-length pt))))
  (unless (and (>= n 1) (<= n 16) (<= n (bytes-length pt))
               (for/and ([i (in-range (- (bytes-length pt) n) (bytes-length pt))]) (= (bytes-ref pt i) n)))
    (error 'pem->private-key "PKCS#8 decryption failed (wrong password?)"))
  (subbytes pt 0 (- (bytes-length pt) n)))

(provide ec-point-ok? ed25519-public-key-ok? check-pbes2-parameters check-pbe-iterations)
(provide pem->private-key pkcs8->key der->private-key
         (struct-out ec-private-key-info) bytes->ec-key-info)

;; A DER private key: PKCS#8 PrivateKeyInfo, PKCS#1 RSAPrivateKey or SEC1
;; ECPrivateKey, told apart by their shape (an AlgorithmIdentifier SEQUENCE
;; second, nine or more INTEGERs starting with 0, or version 1 + OCTET STRING).
(define (der->private-key der)
  (define kids (with-handlers ([exn:fail? (lambda (_) (error 'ssl-load-private-key! "not a DER private key"))])
                 (der-children (der-read der))))
  (cond
    [(and (>= (length kids) 3) (= #x30 (der-tag (cadr kids)))) (pkcs8->key der)]
    [(and (>= (length kids) 9) (andmap (lambda (k) (= #x02 (der-tag k))) kids)) (cons 'rsa der)]
    [(and (>= (length kids) 2) (= #x02 (der-tag (car kids))) (= #x04 (der-tag (cadr kids)))) (ec-key-info->key (sec1->ec-key-info der) #t)]
    [else (error 'ssl-load-private-key! "unrecognized DER private key structure")]))
