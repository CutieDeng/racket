#lang racket
;; The result layer of openssl/x509: validate-certificate-path and
;; read-ec-private-key report what they find (the path and every check's
;; outcome; what a key's bytes say) and raise only when they cannot run.
;; The legacy entry points (verify-chain, pem->private-key) keep their
;; behavior on top of them.
(require racket/runtime-path openssl/x509 net/base64
         (only-in file/sha1 hex-string->bytes bytes->hex-string)
         (only-in (file "../../../collects/openssl/private/rktcrypto-verify.rkt")
                  verify-chain validate-certificate-path/legacy)
         (only-in (file "../../../collects/openssl/private/rktcrypto-der.rkt")
                  der-read der-children der-content der-tag)
         (only-in (file "../../../collects/openssl/private/rktcrypto-x509.rkt")
                  pem->private-key der->private-key))
(define-runtime-path pkcs8-vec "pkcs8-vectors")
(define-runtime-path ec-vec "ec-key-vectors")

(define failures 0)
(define (check! name ok?) (printf "  ~a: ~a\n" (if ok? "ok" "FAIL") name) (unless ok? (set! failures (add1 failures))))
(define (raises? thunk [rx #rx""])
  (with-handlers ([exn:fail? (lambda (e) (regexp-match? rx (exn-message e)))]) (thunk) #f))
(define (legacy-ok? chain anchors)
  (with-handlers ([exn:fail? (lambda (_) #f)]) (verify-chain chain anchors) #t))

(printf "result layer: certification paths\n")
(define-values (ca ca-key) (create-self-signed-certificate #:common-name "Result CA" #:ca? #t))
(define-values (leaf _leaf-key) (create-certificate #:ca-cert-der ca #:ca-key ca-key #:common-name "leaf.example"
                                                    #:dns-names '("leaf.example")))
(define-values (inter inter-key) (create-certificate #:ca-cert-der ca #:ca-key ca-key #:common-name "Result Intermediate"
                                                     #:ca? #t))
(define-values (leaf2 _leaf2-key) (create-certificate #:ca-cert-der inter #:ca-key inter-key #:common-name "leaf2.example"))
;; a different key under the same name as the CA
(define-values (ca-other _k) (create-self-signed-certificate #:common-name "Result CA" #:ca? #t))

(define (roles r) (map path-entry-role (path-result-entries r)))
(define (sigs r) (map path-entry-signature (path-result-entries r)))
(define (ders r) (map path-entry-der (path-result-entries r)))
(define (anchor-of r) (let ([a (path-result-anchor r)]) (and a (list (path-anchor-index a) (path-anchor-kind a) (path-anchor-self-signed? a)))))
(define (first-problem r) (let ([p (path-result-problems r)])
                            (and (pair? p) (list (path-problem-index (car p)) (path-problem-check (car p)) (path-problem-message (car p))))))

(let ([r (validate-certificate-path (list leaf) (list ca) #:purpose 'server)])
  (check! "complete path: valid, leaf then anchor" (and (path-result-valid? r) (equal? (roles r) '(leaf anchor))))
  (check! "complete path: link signatures valid / anchor not checked" (equal? (sigs r) '(valid not-checked)))
  (check! "complete path: the anchor is the configured root" (and (equal? (anchor-of r) '(1 root #t)) (equal? (ders r) (list leaf ca))))
  (check! "complete path: every finding passes or does not apply"
          (for*/and ([e (path-result-entries r)] [f (path-entry-findings e)])
            (memq (path-finding-outcome f) '(pass absent))))
  (check! "complete path: validity recorded" (andmap (lambda (e) (eq? 'valid (path-entry-validity e))) (path-result-entries r))))

(let ([r (validate-certificate-path (list leaf) '())])
  (check! "no anchors: no anchor, path problem first"
          (and (not (path-result-anchor r)) (not (path-result-valid? r))
               (match (first-problem r) [(list #f 'path (regexp #rx"no trusted anchor")) #t] [_ #f])))
  (check! "no anchors: the leaf's signature has no issuer to check it" (equal? (sigs r) '(no-issuer)))
  (check! "no anchors: purpose checks not evaluated without a purpose"
          (equal? '(not-evaluated not-evaluated)
                  (for/list ([f (path-entry-findings (car (path-result-entries r)))]
                             #:when (memq (path-finding-check f) '(extended-key-usage key-usage)))
                    (path-finding-outcome f))))
  (check! "no anchors: legacy verify-chain raises the same message"
          (raises? (lambda () (verify-chain (list leaf) '())) #rx"no trusted anchor")))

;; a CA-issued leaf listed as an anchor: the result says so; the legacy
;; entry point keeps libssl's rule (a leaf anchor must be self-signed)
(let ([r (validate-certificate-path (list leaf) (list leaf))])
  (check! "pinned CA-issued leaf: path ends at the leaf, reported as not self-signed"
          (and (path-result-valid? r) (equal? (anchor-of r) '(0 leaf #f)) (equal? (roles r) '(leaf))))
  (check! "pinned CA-issued leaf: legacy verify-chain still refuses it" (not (legacy-ok? (list leaf) (list leaf)))))
(let ([r (validate-certificate-path (list ca) (list ca))])
  (check! "pinned self-signed certificate: leaf anchor, self-signed" (equal? (anchor-of r) '(0 leaf #t)))
  (check! "pinned self-signed certificate: legacy accepts it" (legacy-ok? (list ca) (list ca))))

(let ([partial (validate-certificate-path (list leaf2 inter) (list inter))]
      [full (validate-certificate-path (list leaf2 inter) (list ca))])
  (check! "intermediate as anchor: partial path, anchor kind intermediate"
          (and (path-result-valid? partial) (equal? (anchor-of partial) '(1 intermediate #f)) (equal? (roles partial) '(leaf anchor))))
  ;; libssl rule in the legacy entry points: only a self-signed anchor ends
  ;; a path; a listed intermediate is used as an issuer and the path continues
  (check! "intermediate as the only anchor: legacy verify-chain refuses it"
          (raises? (lambda () (verify-chain (list leaf2 inter) (list inter))) #rx"no trusted anchor for issuer"))
  (let-values ([(r legacy) (validate-certificate-path/legacy (list leaf2) (list inter ca) #f)])
    (check! "intermediate and root as anchors: the result ends at the intermediate, the legacy path at the root"
            (and (equal? (anchor-of r) '(1 intermediate #f))
                 (path-result-valid? legacy)
                 (equal? (roles legacy) '(leaf intermediate anchor))
                 (equal? (anchor-of legacy) '(2 root #t))
                 (equal? (ders legacy) (list leaf2 inter ca))
                 (legacy-ok? (list leaf2) (list inter ca)))))
  (check! "full path through the intermediate"
          (and (path-result-valid? full) (equal? (roles full) '(leaf intermediate anchor))
               (equal? (anchor-of full) '(2 root #t)) (equal? (sigs full) '(valid valid not-checked)))))

(let ([r (validate-certificate-path (list leaf) (list ca-other))])
  (check! "anchor with the issuer's name but another key: signature invalid, candidate listed"
          (and (not (path-result-anchor r)) (equal? (sigs r) '(invalid))
               (equal? (path-entry-rejected-issuers (car (path-result-entries r))) (list (cons ca-other 'invalid)))
               (match (first-problem r) [(list #f 'path "top certificate not signed by trusted anchor") #t] [_ #f]))))

;; the outer signatureAlgorithm of the leaf changed to ecdsa-with-SHA224
;; (same length; not implemented here) / its signature damaged
(define (replace-last bs from to)
  (define ps (regexp-match-positions* (regexp-quote from) bs))
  (define p (last ps))
  (bytes-append (subbytes bs 0 (car p)) to (subbytes bs (cdr p))))
(let* ([sha224 (replace-last leaf #"\x06\x08\x2a\x86\x48\xce\x3d\x04\x03\x02" #"\x06\x08\x2a\x86\x48\xce\x3d\x04\x03\x01")]
       [damaged (let ([b (bytes-copy leaf)]) (bytes-set! b (sub1 (bytes-length b)) (bitwise-xor 1 (bytes-ref b (sub1 (bytes-length b))))) b)]
       [r1 (validate-certificate-path (list sha224) (list ca))]
       [r2 (validate-certificate-path (list damaged) (list ca))])
  (check! "signature algorithm not implemented: link reported unsupported"
          (and (equal? (sigs r1) '(unsupported))
               (equal? (path-entry-rejected-issuers (car (path-result-entries r1))) (list (cons ca 'unsupported)))))
  (check! "damaged signature: link reported invalid" (equal? (sigs r2) '(invalid))))

(let* ([future (+ (current-seconds) (* 200 365 86400))]
       [r (validate-certificate-path (list leaf) (list ca) #:time future)]
       [r0 (validate-certificate-path (list leaf) (list ca) #:time 0)])
  (check! "#:time after notAfter: expired, reported per certificate"
          (and (equal? (map path-entry-validity (path-result-entries r)) '(expired expired))
               (equal? (first-problem r) '(0 validity "certificate expired"))
               (= future (path-result-time r))))
  (check! "#:time before notBefore: not yet valid"
          (equal? (map path-entry-validity (path-result-entries r0)) '(not-yet-valid not-yet-valid))))

(let ([r (validate-certificate-path (list leaf #"junk") (list #"junk2" ca))])
  (check! "inputs that do not parse are listed and left out"
          (and (path-result-valid? r)
               (equal? (path-result-unparsable r) (list (cons 'presented #"junk") (cons 'anchor #"junk2"))))))
(check! "an unparsable leaf raises" (raises? (lambda () (validate-certificate-path (list #"junk") (list ca)))))
(check! "an empty chain is a contract error"
        (with-handlers ([exn:fail:contract? (lambda (_) #t)]) (validate-certificate-path '() (list ca)) #f))
(check! "certificates are accepted in place of DER"
        (path-result-valid? (validate-certificate-path (list (read-certificate leaf)) (list (read-certificate ca)))))

(printf "result layer: EC private keys\n")
(define (pem label der) (string-append "-----BEGIN " label "-----\n"
                                       (bytes->string/latin-1 (base64-encode der)) "-----END " label "-----\n"))
(define (pem-body->der bs) (base64-decode (cadr (regexp-match #rx#"-----BEGIN [A-Z ]+-----(.*)-----END" bs))))
(define (tlv tag c)
  (define n (bytes-length c))
  (bytes-append (bytes tag) (cond [(< n 128) (bytes n)] [(< n 256) (bytes #x81 n)] [else (bytes #x82 (quotient n 256) (remainder n 256))]) c))
(define (info-of k) (list (ec-private-key-info-curve k) (ec-private-key-info-curve-source k)))

(define-values (_c k) (create-self-signed-certificate #:common-name "key.example"))
(let ([i (read-ec-private-key (string->bytes/latin-1 (ec-private-key->pem k)))])
  (check! "SEC1 with a named curve: P-256 from the OID, scalar and public key as encoded"
          (and (equal? (info-of i) '(p256 oid)) (equal? (ec-private-key-info-scalar i) k)
               (let ([pub (ec-private-key-info-public-key i)]) (and (= 65 (bytes-length pub)) (= 4 (bytes-ref pub 0)))))))
(check! "PKCS#8 with a named curve" (equal? '(p256 oid) (info-of (read-ec-private-key (string->bytes/latin-1 (ec-private-key->pkcs8-pem k))))))
(let* ([bare (bytes-append #"\x30\x25\x02\x01\x01\x04\x20" k)]
       [i (read-ec-private-key (string->bytes/latin-1 (pem "EC PRIVATE KEY" bare)))])
  (check! "SEC1 naming no curve: curve unknown, source none, no public key"
          (and (equal? (info-of i) '(unknown none)) (not (ec-private-key-info-public-key i))))
  (check! "the same key through DER" (equal? '(unknown none) (info-of (read-ec-private-key bare))))
  (check! "legacy loader refuses that key (no curve, no public key)"
          (and (raises? (lambda () (pem->private-key (pem "EC PRIVATE KEY" bare))) #rx"without a named curve")
               (raises? (lambda () (der->private-key bare)) #rx"without a named curve"))))
(let ([i (read-ec-private-key (build-path pkcs8-vec "secp256k1-sec1.pem"))])
  (check! "a named curve not implemented here is reported by its OID"
          (equal? (info-of i) '("1.3.132.0.10" oid)))
  (check! "legacy loader refuses it"
          (raises? (lambda () (pem->private-key (file->bytes (build-path pkcs8-vec "secp256k1-sec1.pem")))) #rx"unsupported EC curve")))
(let* ([k1 (pem-body->der (file->bytes (build-path pkcs8-vec "secp256k1-sec1.pem")))]
       [scalar-only (tlv #x30 (subbytes k1 2 39))]
       [pkcs8 (lambda (sec1 params) (tlv #x30 (bytes-append #"\x02\x01\x00" (tlv #x30 (bytes-append #"\x06\x07\x2a\x86\x48\xce\x3d\x02\x01" params)) (tlv #x04 sec1))))])
  (check! "PKCS#8 with NULL parameters: implicitlyCA, no curve"
          (equal? '(unknown implicit) (info-of (read-ec-private-key (pkcs8 scalar-only #"\x05\x00")))))
  (check! "PKCS#8 without parameters: no curve" (equal? '(unknown none) (info-of (read-ec-private-key (pkcs8 scalar-only #"")))))
  (define p384-in-0 (tlv #x30 (bytes-append (subbytes k1 2 39) (tlv #xa0 #"\x06\x05\x2b\x81\x04\x00\x22"))))
  (check! "PKCS#8 naming P-256 around a SEC1 [0] naming P-384 is malformed (both readers)"
          (and (raises? (lambda () (read-ec-private-key (pkcs8 p384-in-0 #"\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07"))) #rx"different curves")
               (raises? (lambda () (pem->private-key (pem "PRIVATE KEY" (pkcs8 p384-in-0 #"\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07")))) #rx"different curves"))))

;; explicit parameters with a compressed base point (OpenSSL 3.6.3
;; `ecparam -param_enc explicit -conv_form compressed -genkey`), against the
;; same key re-encoded with a named curve
(for ([c '(("prime256v1" p256) ("secp384r1" p384) ("secp521r1" p521))])
  (define explicit (file->bytes (build-path ec-vec (format "~a-explicit-compressed.pem" (car c)))))
  (define named (file->bytes (build-path ec-vec (format "~a-named.pem" (car c)))))
  (define i (read-ec-private-key explicit))
  (check! (format "~a explicit parameters, compressed base: identified, source explicit" (car c))
          (equal? (info-of i) (list (cadr c) 'explicit)))
  (check! (format "~a explicit parameters: the legacy loader reads the same key as the named form" (car c))
          (equal? (pem->private-key explicit) (pem->private-key named))))
;; the same parameters with the other y (wrong prefix) and with a changed
;; coefficient b describe no supported curve: an error, there is no name to report
(let* ([der (pem-body->der (file->bytes (build-path ec-vec "prime256v1-explicit-compressed.pem")))]
       [base-pos (caar (regexp-match-positions #rx#"\x04\x21[\x02\x03]" der))]
       [flip (let ([b (bytes-copy der)]) (bytes-set! b (+ base-pos 2) (bitwise-xor 1 (bytes-ref b (+ base-pos 2)))) b)]
       [b-pos (caar (regexp-match-positions (regexp-quote (hex-string->bytes "5ac635d8aa3a93e7")) der))]
       [bad-b (let ([b (bytes-copy der)]) (bytes-set! b b-pos (bitwise-xor 1 (bytes-ref b b-pos))) b)])
  (check! "explicit parameters with the wrong y parity: unsupported curve"
          (raises? (lambda () (read-ec-private-key flip)) #rx"unsupported EC curve \\(explicit"))
  (check! "explicit parameters of another curve: unsupported curve"
          (raises? (lambda () (read-ec-private-key bad-b)) #rx"unsupported EC curve \\(explicit")))
(check! "an RSA key is not an EC key"
        (raises? (lambda () (read-ec-private-key (build-path pkcs8-vec "rsa-plain.pem"))) #rx"not an EC private key"))

(printf "result layer: ~a failure(s)\n" failures)
(when (> failures 0) (error 'test-result-api "~a check(s) failed" failures))
