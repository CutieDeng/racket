#lang racket/base
;; ssh-crypto (crypto/util/interface.rkt) on rktcrypto, the in-tree C cryptography library, through
;; the FFI bindings in openssl/private/rktcrypto-ffi.rkt. The C functions trust the lengths they are
;; given, so every length that can come from a peer or a key file is checked here.

(require openssl/private/rktcrypto-ffi
         openssl/private/rktcrypto-der
         (only-in openssl/private/tls/crypto dh-prime dh-generate dh-privbits)
         (only-in racket/crypto/kem mlkem768-generate-key mlkem768-encaps mlkem768-decaps)
         (only-in ffi/unsafe ptr-add)
         "../util/interface.rkt"
         "../../wire/util/codec.rkt")

(provide make-rktcrypto-ssh-crypto)

(define (hash-id h)
  (case h
    [(sha1) SHA1] [(sha256) SHA256] [(sha384) SHA384] [(sha512) SHA512]
    [else (raise-argument-error 'ssh-crypto "a hash name" h)]))

(define (check-range who bs start end)
  (unless (<= 0 start end (bytes-length bs)) (raise-arguments-error who "range out of bounds" "start" start "end" end)))
(define (check-key who key . lengths)
  (unless (memv (bytes-length key) lengths) (raise-arguments-error who "wrong key length" "length" (bytes-length key))))

;; ---- packet protection

(define (gcm-id key) (if (= 16 (bytes-length key)) AEAD-AES128-GCM AEAD-AES256-GCM))
(define (gcm-seal key nonce aad bs start end)
  (check-key 'gcm-seal key 16 32) (check-key 'gcm-seal nonce 12) (check-range 'gcm-seal bs start end)
  (define out (make-bytes (+ 16 (- end start))))
  (unless (aead-seal! (gcm-id key) key nonce aad bs start end out 0) (error 'gcm-seal "failed"))
  out)
(define (gcm-open key nonce aad bs start end)
  (check-key 'gcm-open key 16 32) (check-key 'gcm-open nonce 12) (check-range 'gcm-open bs start end)
  (aead-open/range (gcm-id key) key nonce aad bs start end))

;; UMAC-64 and UMAC-128 (RFC 4418) with the packet's sequence number as the nonce.
(define (ssh-umac bits key nonce bs)
  (unless (memv bits '(64 128)) (raise-argument-error 'ssh-umac "64 or 128" bits))
  (check-key 'ssh-umac key 16) (check-key 'ssh-umac nonce 8)
  (umac bits key nonce bs))

(define (ctr-xor key counter bs start end)
  (check-key 'ctr-xor key 16 24 32) (check-key 'ctr-xor counter 16) (check-range 'ctr-xor bs start end)
  (define out (make-bytes (- end start)))
  (rktcrypto_aes_ctr key (bytes-length key) counter (ptr-add bs start) out (- end start))
  out)

(define (chachapoly-seal key seq packet)
  (check-key 'chachapoly-seal key 64)
  (define out (make-bytes (+ 16 (bytes-length packet))))
  (unless (eqv? 1 (rktcrypto_ssh_chachapoly_seal key seq packet 0 (bytes-length packet) out 0)) (error 'chachapoly-seal "failed"))
  out)
(define (chachapoly-length key seq bs start)
  (check-key 'chachapoly-length key 64) (check-range 'chachapoly-length bs start (+ start 4))
  (define out (make-bytes 4))
  (rktcrypto_ssh_chachapoly_length key seq bs start out)
  out)
(define (chachapoly-open key seq bs start end)
  (check-key 'chachapoly-open key 64) (check-range 'chachapoly-open bs start end)
  (define n (- end start 20))
  (and (>= n 0)
       (let ([out (make-bytes n)])
         (and (eqv? 1 (rktcrypto_ssh_chachapoly_open key seq bs start end out 0)) out))))

;; ---- key exchange

(define x25519-base (bytes-append (bytes 9) (make-bytes 31 0)))
(define (x25519-shared priv peer)
  (and (= 32 (bytes-length peer))
       (let ([out (make-bytes 32)]) (and (eqv? 1 (rktcrypto_x25519 out priv peer)) out))))
(define (x25519-public priv)
  (define out (make-bytes 32))
  (rktcrypto_x25519 out priv x25519-base)
  out)

;; type -> (values scalar-length pubkey ecdh sign verify)
(define (curve type)
  (case type
    [(p256) (values 32 rktcrypto_p256_pubkey rktcrypto_p256_ecdh rktcrypto_p256_ecdsa_sign rktcrypto_p256_ecdsa_verify)]
    [(p384) (values 48 rktcrypto_p384_pubkey rktcrypto_p384_ecdh rktcrypto_p384_ecdsa_sign rktcrypto_p384_ecdsa_verify)]
    [(p521) (values 66 rktcrypto_p521_pubkey rktcrypto_p521_ecdh rktcrypto_p521_ecdsa_sign rktcrypto_p521_ecdsa_verify)]
    [else (raise-argument-error 'ssh-crypto "a curve name" type)]))
(define (curve-public type priv)
  (define-values (n pubkey ecdh sign verify) (curve type))
  (define out (make-bytes (add1 (* 2 n))))
  (and (= n (bytes-length priv)) (eqv? 1 (pubkey out priv)) out))
(define (curve-generate type)
  (define-values (n pubkey ecdh sign verify) (curve type))
  (let loop ()
    (define priv (random-bytes n))
    (when (eq? type 'p521) (bytes-set! priv 0 (bitwise-and 1 (bytes-ref priv 0))))
    (define pub (curve-public type priv))   ; fails for a scalar outside [1, n-1]
    (if pub (values priv pub) (loop))))
(define (point-ok? type pub)
  (define-values (n pubkey ecdh sign verify) (curve type))
  (and (= (bytes-length pub) (add1 (* 2 n))) (= 4 (bytes-ref pub 0))))
;; the C side checks that the point is on the curve
(define (curve-shared type priv peer)
  (define-values (n pubkey ecdh sign verify) (curve type))
  (define out (make-bytes n))
  (and (point-ok? type peer) (eqv? 1 (ecdh out priv peer)) out))

(define (modp-prime x) (dh-prime 'modp (case x [(modp2048) 2048] [(modp4096) 4096] [(modp8192) 8192])))
;; the C side rejects peer values outside [2, p-2]
(define (dh-prime-shared p priv peer)
  (define v (strip-zeros peer))
  (define out (make-bytes (bytes-length p)))
  (and (<= 1 (bytes-length v) (bytes-length p))
       (eqv? 1 (rktcrypto_dh_derive p (bytes-length p) priv (bytes-length priv) v (bytes-length v) out))
       out))
(define (modp-shared x priv peer) (dh-prime-shared (modp-prime x) priv peer))

;; The group exchange (RFC 4419) names no group: the exchange argument is (list 'gex p g), carrying the
;; group itself, p and g as they went over the wire. The transport has checked the size of p and the
;; range of g by then; the exponent is as long as it is for a built-in group of that size.
(define (gex-group x) (and (pair? x) (eq? 'gex (car x)) (cdr x)))
(define (gex-generate p g)
  (define priv (make-bytes 64))
  (define pub (make-bytes (bytes-length p)))
  (define-values (ok privlen)
    (rktcrypto_dh_keygen p (bytes-length p) g (bytes-length g) (dh-privbits p) priv pub))
  (unless (eqv? ok 1) (error 'kex-generate "the group exchange's key generation failed"))
  (values (subbytes priv 0 privlen) pub))

;; ML-KEM-768 with X25519: values are the ML-KEM part followed by the X25519 part, and the secret is
;; the SHA-256 of both secrets (draft-ietf-sshm-mlkem-hybrid-kex)
(define MLKEM-EK 1184)
(define MLKEM-DK 2400)
(define MLKEM-CT 1088)
(define P256-POINT 65)
(define (hybrid-secret a b) (digest SHA256 (bytes-append a b)))

;; sntrup761 with X25519, likewise, but the secret is the SHA-512 of both (draft-ietf-sshm-ntruprime-ssh)
(define NTRU-PK 1158)
(define NTRU-SK 1763)
(define NTRU-CT 1039)
(define (ntru-secret a b) (digest SHA512 (bytes-append a b)))
;; FIPS 203 §7.2: every 12-bit coefficient of the peer's key must be below q
(define (mlkem-key-ok? bs)
  (for/and ([i (in-range 0 1152 3)])
    (define a (bytes-ref bs i)) (define b (bytes-ref bs (+ i 1))) (define c (bytes-ref bs (+ i 2)))
    (and (< (+ a (* 256 (bitwise-and b 15))) 3329) (< (+ (arithmetic-shift b -4) (* 16 c)) 3329))))

(define (kex-generate x)
  (cond
    [(gex-group x) => (lambda (pg) (gex-generate (car pg) (cadr pg)))]
    [else (kex-generate* x)]))
(define (kex-generate* x)
  (case x
    [(x25519) (let ([priv (random-bytes 32)]) (values priv (x25519-public priv)))]
    [(p256 p384 p521) (curve-generate x)]
    [(modp2048 modp4096 modp8192) (dh-generate (modp-prime x))]
    [(mlkem768x25519)
     (define-values (ek dk) (mlkem768-generate-key))
     (define priv (random-bytes 32))
     (values (bytes-append dk priv) (bytes-append ek (x25519-public priv)))]
    ;; the same, with P-256 in place of X25519: the point goes out uncompressed, without a length
    [(mlkem768p256)
     (define-values (ek dk) (mlkem768-generate-key))
     (define-values (priv pub) (curve-generate 'p256))
     (values (bytes-append dk priv) (bytes-append ek pub))]
    [(sntrup761x25519)
     (define pk (make-bytes NTRU-PK)) (define sk (make-bytes NTRU-SK))
     (unless (eqv? 1 (rktcrypto_sntrup761_keypair pk sk)) (error 'kex-generate "no random bytes"))
     (define priv (random-bytes 32))
     (values (bytes-append sk priv) (bytes-append pk (x25519-public priv)))]
    [else (raise-argument-error 'kex-generate "an exchange name" x)]))

(define (kex-shared x priv peer)
  (cond
    [(gex-group x) => (lambda (pg) (dh-prime-shared (car pg) priv peer))]
    [else (kex-shared* x priv peer)]))
(define (kex-shared* x priv peer)
  (case x
    [(x25519) (x25519-shared priv peer)]
    [(p256 p384 p521) (curve-shared x priv peer)]
    [(modp2048 modp4096 modp8192) (modp-shared x priv peer)]
    [(mlkem768x25519)
     (and (= (bytes-length peer) (+ MLKEM-CT 32))
          (let ([b (x25519-shared (subbytes priv MLKEM-DK) (subbytes peer MLKEM-CT))])
            (and b (hybrid-secret (mlkem768-decaps (subbytes peer 0 MLKEM-CT) (subbytes priv 0 MLKEM-DK)) b))))]
    [(mlkem768p256)
     (and (= (bytes-length peer) (+ MLKEM-CT P256-POINT))
          (let ([b (curve-shared 'p256 (subbytes priv MLKEM-DK) (subbytes peer MLKEM-CT))])
            (and b (hybrid-secret (mlkem768-decaps (subbytes peer 0 MLKEM-CT) (subbytes priv 0 MLKEM-DK)) b))))]
    [(sntrup761x25519)
     (and (= (bytes-length peer) (+ NTRU-CT 32))
          (let ([b (x25519-shared (subbytes priv NTRU-SK) (subbytes peer NTRU-CT))])
            (and b
                 (let ([a (make-bytes 32)])
                   ;; a wrong ciphertext gives an unpredictable secret here, and the exchange fails at the hash
                   (rktcrypto_sntrup761_decaps a (subbytes peer 0 NTRU-CT) (subbytes priv 0 NTRU-SK))
                   (begin0 (ntru-secret a b) (bytes-fill! a 0))))))]
    [else (raise-argument-error 'kex-shared "an exchange name" x)]))

;; A built-in finite-field group, for a server that serves one in the group exchange: RFC 3526's MODP
;; groups, which are safe primes with generator 2.
(define (dh-group bits)
  (if (memv bits '(2048 3072 4096 8192))
      (values (dh-prime 'modp bits) (bytes 2))
      (values #f #f)))

;; A group exchange is a list, which matches no clause below and so takes the last one: generate a key
;; of that group and derive the secret, which is all the finite-field exchanges do.
(define (kex-respond x peer)
  (case x
    [(sntrup761x25519)
     (cond
       [(= (bytes-length peer) (+ NTRU-PK 32))
        (define priv (random-bytes 32))
        (define b (x25519-shared priv (subbytes peer NTRU-PK)))
        (cond
          [b (define ct (make-bytes NTRU-CT)) (define a (make-bytes 32))
             (unless (eqv? 1 (rktcrypto_sntrup761_encaps ct a (subbytes peer 0 NTRU-PK))) (error 'kex-respond "no random bytes"))
             (begin0 (values (bytes-append ct (x25519-public priv)) (ntru-secret a b)) (bytes-fill! a 0))]
          [else (values #f #f)])]
       [else (values #f #f)])]
    [(mlkem768x25519)
     (cond
       [(and (= (bytes-length peer) (+ MLKEM-EK 32)) (mlkem-key-ok? peer))
        (define priv (random-bytes 32))
        (define b (x25519-shared priv (subbytes peer MLKEM-EK)))
        (cond
          [b (define-values (ct a) (mlkem768-encaps (subbytes peer 0 MLKEM-EK)))
             (values (bytes-append ct (x25519-public priv)) (hybrid-secret a b))]
          [else (values #f #f)])]
       [else (values #f #f)])]
    [(mlkem768p256)
     (cond
       [(and (= (bytes-length peer) (+ MLKEM-EK P256-POINT)) (mlkem-key-ok? peer))
        (define-values (priv pub) (curve-generate 'p256))
        (define b (curve-shared 'p256 priv (subbytes peer MLKEM-EK)))
        (cond
          [b (define-values (ct a) (mlkem768-encaps (subbytes peer 0 MLKEM-EK)))
             (values (bytes-append ct pub) (hybrid-secret a b))]
          [else (values #f #f)])]
       [else (values #f #f)])]
    [else
     (define-values (priv pub) (kex-generate x))
     (define s (kex-shared x priv peer))
     (if s (values pub s) (values #f #f))]))

;; ---- signatures

(define (public-key key)
  (define data (cdr key))
  (case (car key)
    [(ed25519)
     (check-key 'public-key data 32)
     (define out (make-bytes 32))
     (rktcrypto_ed25519_pubkey out data)
     (list 'ed25519 out)]
    [(p256 p384 p521) (list (car key) (or (curve-public (car key) data) (error 'public-key "invalid private key")))]
    [(rsa)
     (define kids (der-children (der-read data)))
     (define (int d) (strip-zeros (der-content d)))
     (list 'rsa (int (caddr kids)) (int (cadr kids)))]
    [(mldsa44-ed25519 mldsa87-p384) (composite-public (car key) data)]
    [else (raise-argument-error 'public-key "a private key" (car key))]))

;; ML-DSA together with an elliptic curve (draft-ietf-sshm-composite-sigs, after draft-ietf-lamps-pq-composite-sigs).
;; Both sign the same message, which names the combination, so neither signature can be passed off as one of a key alone.
;; type -> (values label keypair-from-seed sign verify public-length private-length signature-length)
(define (composite type)
  (case type
    [(mldsa44-ed25519) (values #"COMPSIG-MLDSA44-Ed25519-SHA512" rktcrypto_mldsa44_keypair_derand rktcrypto_mldsa44_sign_ctx rktcrypto_mldsa44_verify_ctx
                               1312 2560 2420)]
    [(mldsa87-p384) (values #"COMPSIG-MLDSA87-ECDSA-P384-SHA512" rktcrypto_mldsa87_keypair_derand rktcrypto_mldsa87_sign_ctx rktcrypto_mldsa87_verify_ctx
                            2592 4896 4627)]))
(define (composite-message label msg) (bytes-append #"CompositeAlgorithmSignatures2025" label #"\0" (digest SHA512 msg)))
(define (composite-halves type data)
  (check-key type data (if (eq? type 'mldsa44-ed25519) 64 80))
  (values (subbytes data 0 32) (if (eq? type 'mldsa44-ed25519) (cons 'ed25519 (subbytes data 32)) (cons 'p384 (subbytes data 32)))))
;; the seed is what is kept; the ML-DSA key is made from it each time -> (values public private)
(define (composite-expand type seed)
  (define-values (label keypair ml-sign ml-verify pub-n priv-n sig-n) (composite type))
  (define pub (make-bytes pub-n)) (define priv (make-bytes priv-n))
  (unless (eqv? 1 (keypair pub priv seed)) (error 'ssh-crypto "ML-DSA key generation failed"))
  (values pub priv))
(define (composite-public type data)
  (define-values (seed other) (composite-halves type data))
  (define-values (pub priv) (composite-expand type seed))
  (bytes-fill! priv 0)
  (list type (bytes-append pub (cadr (public-key other)))))
(define (composite-sign type data msg)
  (define-values (label keypair ml-sign ml-verify pub-n priv-n sig-n) (composite type))
  (define-values (seed other) (composite-halves type data))
  (define-values (pub priv) (composite-expand type seed))
  (define m (composite-message label msg))
  (define sig (make-bytes sig-n))
  (define done (ml-sign sig m (bytes-length m) label (bytes-length label) priv))
  (bytes-fill! priv 0)
  (unless (eqv? 1 done) (error 'sign "ML-DSA signing failed"))
  (bytes-append sig (sign (if (eq? 'ed25519 (car other)) 'ed25519 'ecdsa) other m)))
(define (composite-verify type pub msg sig)
  (define-values (label keypair ml-sign ml-verify pub-n priv-n sig-n) (composite type))
  (define ed? (eq? type 'mldsa44-ed25519))
  (define m (composite-message label msg))
  (and (= (bytes-length pub) (+ pub-n (if ed? 32 97))) (= (bytes-length sig) (+ sig-n (if ed? 64 96)))
       (eqv? 1 (ml-verify sig m (bytes-length m) label (bytes-length label) pub))
       (verify (if ed? 'ed25519 'ecdsa) (list (if ed? 'ed25519 'p384) (subbytes pub pub-n)) m (subbytes sig sig-n))))

(define (rsa-hash scheme) (if (eq? scheme 'rsa-sha512) SHA512 SHA256))

(define (sign scheme key msg)
  (define data (cdr key))
  (define n (bytes-length msg))
  (case scheme
    [(ed25519)
     (check-key 'sign data 32)
     (define sig (make-bytes 64))
     (rktcrypto_ed25519_sign sig msg n data)
     sig]
    [(ecdsa)
     (define-values (size pubkey ecdh ec-sign verify) (curve (car key)))
     (check-key 'sign data size)
     (define sig (make-bytes (* 2 size)))
     (unless (eqv? 1 (ec-sign sig msg n data)) (error 'sign "ECDSA signing failed"))
     sig]
    [(rsa-sha256 rsa-sha512)
     (define modulus (caddr (public-key key)))
     (define size (bytes-length modulus))
     (define sig (make-bytes (max 1024 size)))
     (define got (rktcrypto_rsa_sign_msg 0 (rsa-hash scheme) data (bytes-length data) msg n sig))
     (unless (= got size)
       (error 'sign (if (rsa-size-ok? size) "RSA signing failed" (unsupported-rsa modulus))))
     (subbytes sig 0 got)]
    [(mldsa44-ed25519 mldsa87-p384) (composite-sign scheme data msg)]
    [else (raise-argument-error 'sign "a signature scheme" scheme)]))

;; The library takes RSA keys up to some size, and only says no beyond it. So it is asked, for each size once, to check a
;; signature that it must accept: with the exponent 1, a signature is the padded hash itself.
(define rsa-sizes (make-hasheqv))        ; bytes of the modulus -> boolean
(define (rsa-size-ok? n)
  (define (try n)
    (define prefix (bytes #x30 #x31 #x30 #x0d #x06 #x09 #x60 #x86 #x48 #x01 #x65 #x03 #x04 #x02 #x01 #x05 #x00 #x04 #x20))
    (define tail (bytes-append #"\0" prefix (digest SHA256 #"")))
    (define padded (bytes-append #"\0\1" (make-bytes (- n 2 (bytes-length tail)) 255) tail))
    (verify 'rsa-sha256 (list 'rsa #"\1" (make-bytes n 255)) #"" padded))
  (hash-ref! rsa-sizes n (lambda ()
                           ;; if it does not accept a common size either, this says nothing about the size
                           (or (and (>= n 64) (try n)) (not (try 256))))))
(define (key-problem pub)
  (define n (and (eq? 'rsa (car pub)) (caddr pub)))
  (and n (not (rsa-size-ok? (bytes-length n)))
       (unsupported-rsa n)))
(define (unsupported-rsa n)
  (format "RSA keys of ~a bits are not supported"
          (if (equal? n #"") 0 (+ (* 8 (sub1 (bytes-length n))) (integer-length (bytes-ref n 0))))))

(define (verify scheme pub msg sig)
  (define n (bytes-length msg))
  (case scheme
    [(ed25519)
     (and (eq? 'ed25519 (car pub)) (= 64 (bytes-length sig)) (= 32 (bytes-length (cadr pub)))
          (eqv? 1 (rktcrypto_ed25519_verify sig msg n (cadr pub))))]
    [(ecdsa)
     (and (memq (car pub) '(p256 p384 p521))
          (let-values ([(size pubkey ecdh ec-sign ec-verify) (curve (car pub))])
            (and (= (* 2 size) (bytes-length sig)) (point-ok? (car pub) (cadr pub))
                 (eqv? 1 (ec-verify sig msg n (cadr pub))))))]
    [(rsa-sha256 rsa-sha512)
     (and (eq? 'rsa (car pub))
          (let ([e (cadr pub)] [m (caddr pub)])
            (and (= (bytes-length sig) (bytes-length m))
                 (eqv? 1 (rktcrypto_rsa_verify_msg 0 (rsa-hash scheme) m (bytes-length m) e (bytes-length e)
                                                   msg n sig (bytes-length sig))))))]
    [(mldsa44-ed25519 mldsa87-p384) (and (eq? scheme (car pub)) (composite-verify scheme (cadr pub) msg sig))]
    [else (raise-argument-error 'verify "a signature scheme" scheme)]))

(define (bcrypt-pbkdf password salt rounds len)
  (define out (make-bytes len))
  (unless (eqv? 1 (rktcrypto_bcrypt_pbkdf password (bytes-length password) salt (bytes-length salt) rounds out len))
    (error 'bcrypt-pbkdf "invalid parameters"))
  out)

(define ((cbc run) key iv bs)
  (check-key 'aes-cbc key 16 24 32) (check-key 'aes-cbc iv 16)
  (unless (zero? (modulo (bytes-length bs) 16)) (raise-arguments-error 'aes-cbc "not whole blocks" "length" (bytes-length bs)))
  (define out (make-bytes (bytes-length bs)))
  (run key (bytes-length key) iv bs out (bytes-length bs))
  out)

(define (make-rktcrypto-ssh-crypto)
  (unless rktcrypto-available?
    (raise (exn:fail:unsupported "make-rktcrypto-ssh-crypto: librktcrypto is not available in this Racket"
                                 (current-continuation-marks))))
  (ssh-crypto random-bytes
              (lambda (h bs) (digest (hash-id h) bs))
              (lambda (h key bs) (hmac (hash-id h) key bs))
              ssh-umac
              ct-equal?
              gcm-seal gcm-open ctr-xor chachapoly-seal chachapoly-length chachapoly-open
              kex-generate kex-shared kex-respond dh-group
              public-key sign verify key-problem bcrypt-pbkdf
              (cbc rktcrypto_aes_cbc_encrypt) (cbc rktcrypto_aes_cbc_decrypt)))
