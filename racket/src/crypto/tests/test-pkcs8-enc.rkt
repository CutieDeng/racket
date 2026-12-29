#lang racket
;; C2: encrypted PKCS#8 (PBES2 = PBKDF2 + AES-CBC, RFC 8018) private-key loading.
;; Ground truth: the vectors under pkcs8-vectors/ were produced by `openssl pkcs8
;; -topk8 -v2 <aes-cbc>`; decrypting each with its password must yield exactly the
;; key in the matching *-plain.pem (unencrypted PKCS#8).
(require racket/runtime-path net/base64
         (only-in "../../../collects/openssl/private/rktcrypto-x509.rkt" pem->private-key))

(define-runtime-path vec-dir "pkcs8-vectors")
(define pw "secret123")
(define fails 0)
(define (check! name ok?) (printf "  ~a ~a\n" (if ok? "ok:" "FAIL:") name) (unless ok? (set! fails (add1 fails))))
(define (load name [password #f]) (pem->private-key (file->bytes (build-path vec-dir name)) password))

(printf "encrypted PKCS#8 (PBES2) loading:\n")

;; each encrypted key must decrypt to the same (type . material) as its plaintext
(for ([pair (in-list '(("ec-plain.pem"  "ec-aes256.pem")
                        ("ec-plain.pem"  "ec-aes128.pem")
                        ("rsa-plain.pem" "rsa-aes256.pem")))])
  (define plain (load (car pair)))
  (define dec   (load (cadr pair) pw))
  (check! (format "~a decrypts to the plaintext key" (cadr pair))
          (and (eq? (car plain) (car dec)) (equal? (cdr plain) (cdr dec)))))

;; wrong password must be rejected (PKCS#7 padding check), not silently mis-load
(check! "wrong password is rejected"
        (with-handlers ([exn:fail? (lambda (_) #t)]) (load "ec-aes256.pem" "wrongpw") #f))

;; a missing password on an encrypted key must error clearly
(check! "encrypted key without a password errors"
        (with-handlers ([exn:fail? (lambda (_) #t)]) (load "ec-aes256.pem" #f) #f))

;; unencrypted keys still load with no password (no regression)
(check! "unencrypted EC PKCS#8 still loads"  (eq? 'p256 (car (load "ec-plain.pem"))))
(check! "unencrypted RSA PKCS#8 still loads" (eq? 'rsa (car (load "rsa-plain.pem"))))

;; The EC vectors (written by LibreSSL) give the curve as explicit parameters,
;; not an OID. They load because the parameters are exactly P-256; change one
;; octet of the field prime and the key must be refused, not read as P-256.
(let* ([pem (file->bytes (build-path vec-dir "ec-plain.pem"))]
       [der (base64-decode (cadr (regexp-match #rx#"-----BEGIN PRIVATE KEY-----(.*?)-----END" pem)))]
       [prime-field-oid #"\x06\x07\x2a\x86\x48\xce\x3d\x01\x01"]
       [at (caar (regexp-match-positions (regexp-quote prime-field-oid) der))]
       [last-prime-octet (+ at (bytes-length prime-field-oid) 3 31)]   ; after 02 21 00
       [bad (bytes-copy der)])
  (check! "explicit parameters: the vector spells out P-256"
          (equal? (subbytes der (+ at 9) (+ at 12)) #"\x02\x21\x00"))
  (bytes-set! bad last-prime-octet (bitwise-xor 1 (bytes-ref bad last-prime-octet)))
  (check! "explicit parameters for another curve are rejected"
          (with-handlers ([exn:fail? (lambda (e) (regexp-match? #rx"unsupported EC curve" (exn-message e)))])
            (pem->private-key (bytes-append #"-----BEGIN PRIVATE KEY-----\n" (base64-encode bad)
                                            #"-----END PRIVATE KEY-----\n"))
            #f)))

(printf (if (zero? fails) "pkcs8-enc: 0 failure(s)\n" (format "pkcs8-enc: ~a FAILURE(S)\n" fails)))
(exit (if (zero? fails) 0 1))
