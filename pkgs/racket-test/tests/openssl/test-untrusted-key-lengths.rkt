#lang racket/base
;; Lengths that come from outside and reach C functions that read or
;; write a fixed number of bytes:
;;  - the public key of a certificate (an EC point, an Ed25519 key);
;;  - the key length, IV and data of an encrypted private key.
;; Each must be checked before the call. A missing check does not show
;; as a wrong result in general (the C side reads past the byte
;; string), so these tests check the rejection itself.
(require rackunit
         racket/list
         (only-in net/base64 base64-encode)
         (only-in openssl/x509 create-self-signed-certificate)
         openssl/private/rktcrypto-der
         (only-in openssl/private/rktcrypto-ffi rktcrypto_ed25519_pubkey rktcrypto_ed25519_sign)
         (prefix-in i: openssl/private/rktcrypto-x509)
         openssl/private/rktcrypto-verify)

;; ----------------------------------------
;; DER construction

(define (len-bytes n)
  (cond [(< n 128) (bytes n)]
        [(< n 256) (bytes #x81 n)]
        [else (bytes #x82 (quotient n 256) (remainder n 256))]))
(define (tlv tag . parts)
  (define c (apply bytes-append parts))
  (bytes-append (bytes tag) (len-bytes (bytes-length c)) c))
(define (raw d) (tlv (der-tag d) (der-content d)))

;; `cert-der` with the key bits of its SubjectPublicKeyInfo replaced
;; by `bits` (without the unused-bits octet)
(define (replace-key-bits cert-der bits)
  (define kids (der-children (der-read cert-der)))
  (define new-tbs-kids
    (for/list ([k (in-list (der-children (car kids)))] [i (in-naturals)])
      (cond
        [(= i 6) ; version serial sigalg issuer validity subject SPKI
         (tlv #x30 (raw (car (der-children k))) (tlv #x03 (bytes 0) bits))]
        [else (raw k)])))
  (tlv #x30 (apply tlv #x30 new-tbs-kids) (raw (cadr kids)) (raw (caddr kids))))

(define (key-bits cert-der)
  (define spki (list-ref (der-children (car (der-children (der-read cert-der)))) 6))
  (subbytes (der-content (cadr (der-children spki))) 1))

;; ----------------------------------------
;; EC point of a certificate

(define-values (p256-cert p256-priv) (create-self-signed-certificate #:common-name "key-lengths"))
(define p256-point (key-bits p256-cert))

(test-case "a certificate's P-256 point of the right shape is an EC key"
  (check-equal? (bytes-length p256-point) 65)
  (define pub (i:certificate-pub (i:parse-certificate p256-cert)))
  (check-eq? (i:pubkey-type pub) 'ec)
  (check-equal? (i:pubkey-ec-point pub) p256-point))

(test-case "a certificate's EC point of another length or form is not a usable key"
  (for ([bits (in-list (list #""
                             (subbytes p256-point 0 1)
                             (subbytes p256-point 0 33)
                             (subbytes p256-point 0 64)
                             (bytes-append p256-point (bytes 0))
                             ;; compressed and hybrid forms have the C functions
                             ;; read 65 bytes, too
                             (bytes-append (bytes 2) (subbytes p256-point 1 33))
                             (bytes-append (bytes 6) (subbytes p256-point 1))))])
    (define pub (i:certificate-pub (i:parse-certificate (replace-key-bits p256-cert bits))))
    (check-eq? (i:pubkey-type pub) 'unknown (format "~a key bytes" (bytes-length bits)))))

(test-case "signature verification rejects an EC key of the wrong length"
  ;; a `pubkey` that was not made by the certificate parser
  (define msg #"message")
  (for ([curve (in-list '(p256 p384 p521))]
        [scheme (in-list '(#x0403 #x0503 #x0603))]
        [len (in-list '(65 97 133))])
    (for ([n (in-list (list 0 1 (sub1 len) (add1 len)))])
      (define pub (i:pubkey 'ec #f #f curve (make-bytes n 4)))
      (check-false
       (with-handlers ([exn:fail? (lambda (e) #f)])
         (verify-signature-over scheme pub msg (make-bytes 8 0)))
       (format "~a with ~a bytes" curve n)))))

;; ----------------------------------------
;; Ed25519 key

(test-case "signature verification rejects an Ed25519 key that is not 32 bytes"
  (define seed (make-bytes 32 7))
  (define pk (make-bytes 32))
  (rktcrypto_ed25519_pubkey pk seed)
  (define msg #"message")
  (define sig (make-bytes 64))
  (rktcrypto_ed25519_sign sig msg (bytes-length msg) seed)
  (check-true (verify-signature-over #x0807 (i:pubkey 'ed25519 #f #f #f pk) msg sig))
  (for ([n (in-list '(0 1 24 31 33 64))])
    (define key (if (<= n 32) (subbytes pk 0 n) (bytes-append pk (make-bytes (- n 32) 0))))
    (check-false
     (with-handlers ([exn:fail? (lambda (e) #f)])
       (verify-signature-over #x0807 (i:pubkey 'ed25519 #f #f #f key) msg sig))
     (format "~a bytes" n))))

;; ----------------------------------------
;; Encrypted private key (PBES2: PBKDF2 and AES-CBC)

(define oid-pbes2  (tlv 6 #"\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0d"))
(define oid-pbkdf2 (tlv 6 #"\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0c"))
(define oid-aes256 (tlv 6 #"\x60\x86\x48\x01\x65\x03\x04\x01\x2a"))

(define (uint n)
  (define bs (let loop ([n n] [acc '()])
               (if (zero? n) (if (null? acc) '(0) acc) (loop (quotient n 256) (cons (remainder n 256) acc)))))
  (tlv 2 (apply bytes (if (>= (car bs) 128) (cons 0 bs) bs))))

(define (encrypted-key #:key-length [key-length #f]
                       #:iterations [iterations 1]
                       #:iv-length [iv-length 16]
                       #:data-length [data-length 32])
  (define kdf (tlv #x30 oid-pbkdf2
                   (apply tlv #x30
                          (tlv 4 (make-bytes 8 1))
                          (uint iterations)
                          (if key-length (list (uint key-length)) '()))))
  (define enc (tlv #x30 oid-aes256 (tlv 4 (make-bytes iv-length 0))))
  (define doc (tlv #x30 (tlv #x30 oid-pbes2 (tlv #x30 kdf enc))
                   (tlv 4 (make-bytes data-length 7))))
  (bytes-append #"-----BEGIN ENCRYPTED PRIVATE KEY-----\n" (base64-encode doc #"\n")
                #"-----END ENCRYPTED PRIVATE KEY-----\n"))

(define (load-error pem)
  (with-handlers ([exn:fail? exn-message])
    (i:pem->private-key pem "pw")
    #f))

(test-case "an encrypted key with well-formed parameters gets to decryption"
  ;; the data is not a key, so decryption reports a wrong password
  (check-regexp-match #rx"wrong password" (load-error (encrypted-key)))
  (check-regexp-match #rx"wrong password" (load-error (encrypted-key #:key-length 32))))

(test-case "a keyLength other than the cipher's is rejected"
  (for ([n (in-list '(0 1 16 24 31 33 40 240 241 1000 2000 65535))])
    (check-regexp-match #rx"keyLength" (load-error (encrypted-key #:key-length n))
                        (format "keyLength ~a" n))))

(test-case "an IV that is not one block is rejected"
  (for ([n (in-list '(0 1 8 15 17 32))])
    (check-regexp-match #rx"IV" (load-error (encrypted-key #:iv-length n))
                        (format "IV of ~a bytes" n))))

(test-case "data that is not a positive number of blocks is rejected"
  (for ([n (in-list '(0 1 15 17 33))])
    (check-regexp-match #rx"block size" (load-error (encrypted-key #:data-length n))
                        (format "~a bytes" n))))

(test-case "an iteration count out of range is rejected"
  (for ([n (list 0 100000000 (expt 2 31) (expt 2 64))])
    (check-regexp-match #rx"iteration count" (load-error (encrypted-key #:iterations n))
                        (format "~a iterations" n))))
