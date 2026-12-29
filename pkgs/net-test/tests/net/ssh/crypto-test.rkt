#lang racket/base
;; net/ssh crypto on the rktcrypto component: key exchanges between both sides, signatures, packet
;; protection for every cipher and MAC (round trip, tampering, counters), key derivation, bcrypt.

(require rackunit
         racket/runtime-path
         net/ssh/crypto/util/interface
         net/ssh/crypto/util/packet
         net/ssh/crypto/util/kdf
         net/ssh/crypto/component/rktcrypto
         net/ssh/wire/util/codec
         net/ssh/wire/util/error
         (only-in openssl/private/rktcrypto-ffi
                  rktcrypto_sntrup761_keypair_derand rktcrypto_sntrup761_enc_derand rktcrypto_sntrup761_decaps))

(define c (make-rktcrypto-ssh-crypto))
(define random-bytes (ssh-crypto-random-bytes c))
(define (hex s) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))))

(define (bytes-fill! bs v s e) (for ([i (in-range s e)]) (bytes-set! bs i v)))
(define-runtime-path sntrup761-vector "sntrup761-vector.rktd")
;; the coins of sntrup761-vector.rktd: byte i is (7 i + 11) mod 256
(define (build-coins n) (apply bytes (for/list ([i (in-range n)]) (modulo (+ (* 7 i) 11) 256))))

(test-case "key exchanges agree; invalid peer values are refused"
  (for ([x '(mlkem768x25519 sntrup761x25519 x25519 p256 p384 p521 modp2048 modp4096)])
    (for ([i (if (eq? x 'modp4096) 1 4)])
      (define-values (priv pub) ((ssh-crypto-kex-generate c) x))
      (define-values (pub2 s2) ((ssh-crypto-kex-respond c) x pub))
      (check-equal? ((ssh-crypto-kex-shared c) x priv pub2) s2 (format "~a" x)))
    (define-values (priv pub) ((ssh-crypto-kex-generate c) x))
    (define-values (pub2 s2) ((ssh-crypto-kex-respond c) x pub))
    (define (refused bad-init bad-reply)
      (define-values (p s) ((ssh-crypto-kex-respond c) x bad-init))
      (check-false s (format "~a respond" x))
      (check-false ((ssh-crypto-kex-shared c) x priv bad-reply) (format "~a shared" x)))
    (refused #"" #"")
    (unless (memq x '(modp2048 modp4096)) (refused (subbytes pub 1) (subbytes pub2 1)))
    (case x
      [(x25519) (refused (make-bytes 32 0) (bytes-append #"\1" (make-bytes 31 0)))]
      [(modp2048 modp4096) (refused #"\1" #"\0\1") (refused (make-bytes (bytes-length pub) 255) (make-bytes (add1 (bytes-length pub)) 1))]
      [(sntrup761x25519)
       ;; the X25519 half must still be refused; a damaged ciphertext is not (see the next case)
       (define low (bytes-copy pub)) (bytes-fill! low 0 1158 1190)
       (define low2 (bytes-copy pub2)) (bytes-fill! low2 0 1039 1071)
       (refused low low2)]
      [(mlkem768x25519)
       (define low (bytes-copy pub)) (bytes-fill! low 0 1184 1216)
       (define low2 (bytes-copy pub2)) (bytes-fill! low2 0 1088 1120)
       (refused low low2)
       (define big (bytes-copy pub)) (bytes-copy! big 0 #"\377\377\377")   ; coefficients >= q
       (define-values (p s) ((ssh-crypto-kex-respond c) x big))
       (check-false s)]
      [else (define off (bytes-copy pub)) (bytes-set! off 40 (bitwise-xor 1 (bytes-ref off 40)))   ; not on the curve
            (define off2 (bytes-copy pub2)) (bytes-set! off2 40 (bitwise-xor 1 (bytes-ref off2 40)))
            (refused off off2)])))

(test-case "sntrup761, as OpenSSH computes it"
  ;; the vector was made with OpenSSH's own sntrup761.c; ours must give the same bytes from the same coins
  (define v (with-input-from-file sntrup761-vector read))
  (define (field name) (cadr (assq name v)))
  (define coins (hex (field 'encaps-coins)))
  (define expected-pk (hex (field 'public-key)))
  (define expected-sk (hex (field 'secret-key)))
  (define pk (make-bytes 1158)) (define sk (make-bytes 1763))
  ;; the key pair takes the coins three times over: g, f, rho
  (define keypair-coins (subbytes (build-coins 6279) 0 6279))
  (check-equal? (rktcrypto_sntrup761_keypair_derand pk sk keypair-coins 6279) 1)
  (check-equal? pk expected-pk "public key")
  (check-equal? sk expected-sk "secret key")
  (define ct (make-bytes 1039)) (define ss (make-bytes 32))
  (check-equal? (rktcrypto_sntrup761_enc_derand ct ss pk coins) 1)
  (check-equal? ct (hex (field 'ciphertext)) "ciphertext")
  (check-equal? ss (hex (field 'shared-secret)) "shared secret")
  (define back (make-bytes 32))
  (check-equal? (rktcrypto_sntrup761_decaps back ct sk) 1)
  (check-equal? back ss "decapsulated")
  ;; too few coins, rather than silently taking fewer
  (check-equal? (rktcrypto_sntrup761_keypair_derand pk sk keypair-coins 6278) 0))

(test-case "sntrup761 refuses a damaged ciphertext at the exchange hash"
  ;; the KEM answers a damaged ciphertext with an unpredictable secret instead of an error, so what the two
  ;; sides derive differs and the exchange fails where the signature over the hash is checked
  (define-values (priv pub) ((ssh-crypto-kex-generate c) 'sntrup761x25519))
  (define-values (reply secret) ((ssh-crypto-kex-respond c) 'sntrup761x25519 pub))
  (check-equal? ((ssh-crypto-kex-shared c) 'sntrup761x25519 priv reply) secret)
  (check-equal? (bytes-length pub) 1190) (check-equal? (bytes-length reply) 1071)
  (check-equal? (bytes-length secret) 64)                 ; SHA-512 of both secrets
  (for ([i (list 0 500 1038)])                            ; in the KEM part only; the X25519 part is checked
    (define bad (bytes-copy reply))
    (bytes-set! bad i (bitwise-xor 1 (bytes-ref bad i)))
    (define other ((ssh-crypto-kex-shared c) 'sntrup761x25519 priv bad))
    (check-not-false other)
    (check-not-equal? other secret (format "byte ~a" i))))

(test-case "signatures"
  (for ([type '(ed25519 p256 p384 p521)])
    (define priv
      (if (eq? type 'ed25519) (random-bytes 32) (let-values ([(k p) ((ssh-crypto-kex-generate c) type)]) k)))
    (define key (cons type priv))
    (define pub ((ssh-crypto-public-key c) key))
    (define scheme (if (eq? type 'ed25519) 'ed25519 'ecdsa))
    (define sig ((ssh-crypto-sign c) scheme key #"message"))
    (define verify (ssh-crypto-verify c))
    (check-true (verify scheme pub #"message" sig))
    (check-false (verify scheme pub #"messagf" sig))
    (check-false (verify scheme pub #"message" (subbytes sig 1)))
    (check-false (verify scheme pub #"message" (make-bytes (bytes-length sig) 0)))
    (check-false (verify scheme (list 'rsa #"\1\0\1" (make-bytes 256 255)) #"message" sig))))

;; ML-DSA with an elliptic curve: valid only when both halves are
(test-case "hybrid signatures"
  (define verify (ssh-crypto-verify c)) (define sign (ssh-crypto-sign c))
  (define (key type) (cons type (bytes-append (random-bytes 32) (if (eq? type 'mldsa44-ed25519) (random-bytes 32) (let-values ([(k p) ((ssh-crypto-kex-generate c) 'p384)]) k)))))
  (for ([type '(mldsa44-ed25519 mldsa87-p384)] [other '(mldsa87-p384 mldsa44-ed25519)] [ml-pub '(1312 2592)] [ml-sig '(2420 4627)] [ec '(ed25519 p384)] [size '(2484 4723)])
    (define k (key type)) (define k2 (key type))
    (define pub ((ssh-crypto-public-key c) k)) (define pub2 ((ssh-crypto-public-key c) k2))
    (define sig (sign type k #"message")) (define sig2 (sign type k2 #"message"))
    (check-equal? (bytes-length sig) size)
    (check-true (verify type pub #"message" sig)) (check-false (verify type pub #"messagf" sig)) (check-false (verify type pub2 #"message" sig))
    ;; one half by another key
    (check-false (verify type pub #"message" (bytes-append (subbytes sig 0 ml-sig) (subbytes sig2 ml-sig))))
    (check-false (verify type pub #"message" (bytes-append (subbytes sig2 0 ml-sig) (subbytes sig ml-sig))))
    ;; the same with the public key: each half does verify, so it is the other one that fails
    (define (mixed a b) (list type (bytes-append (subbytes (cadr a) 0 ml-pub) (subbytes (cadr b) ml-pub))))
    (check-true (verify type (mixed pub pub2) #"message" (sign type (cons type (bytes-append (subbytes (cdr k) 0 32) (subbytes (cdr k2) 32))) #"message")))
    (check-false (verify type (mixed pub pub2) #"message" sig)) (check-false (verify type (mixed pub2 pub) #"message" sig))
    ;; the curve's half is no signature of the message by the curve's key alone
    (define ec-pub (list ec (subbytes (cadr pub) ml-pub))) (define ec-scheme (if (eq? ec 'ed25519) 'ed25519 'ecdsa))
    (check-false (verify ec-scheme ec-pub #"message" (subbytes sig ml-sig)))
    (for ([bad (list (subbytes sig 1) (bytes-append sig #"\0") (make-bytes size 0) #"")]) (check-false (verify type pub #"message" bad)))
    (check-false (verify type (list type (subbytes (cadr pub) 1)) #"message" sig))
    ;; a length is refused even where the bytes that are there are right
    (check-false (verify type pub #"message" (bytes-append sig (make-bytes 100 0)))) (check-false (verify type (list type (bytes-append (cadr pub) #"\0")) #"message" sig))
    (check-false (verify type ec-pub #"message" sig)) (check-false (verify other pub #"message" sig))
    (for ([n '(0 32 63 81)]) (check-exn exn:fail? (lambda () (sign type (cons type (make-bytes n 1)) #"message"))))
    ;; both make another signature each time (ML-DSA is hedged)
    (check-false (equal? sig (sign type k #"message")))))

(test-case "UMAC against RFC 4418's own vectors"
  ;; the Appendix's table, with the verified erratum 3507 for 'a' * 2^25, which the RFC gets wrong;
  ;; it has no 128-bit tags, and those are checked against OpenSSH instead (openssh-test.rkt)
  (define umac (ssh-crypto-umac c))
  (define key #"abcdefghijklmnop")
  (define nonce #"bcdefghi")
  (define (repeat unit n) (apply bytes-append (for/list ([i n]) unit)))
  (for ([m (in-list (list #"" (repeat #"a" 3) (repeat #"a" 1024) (repeat #"a" 32768)
                          (repeat #"a" (expt 2 20)) (repeat #"a" (expt 2 25))
                          #"abc" (repeat #"abc" 500)))]
        [tag (in-list '("6E155FAD26900BE1" "44B5CB542F220104" "26BF2F5D60118BD9" "27F8EF643B0D118D"
                        "A4477E87E9F55853" "FACA46F856E9B45F" "D4D7B9F6BD4FBFCF" "D4CF26DDEFD5C01A"))])
    (check-equal? (umac 64 key nonce m) (hex tag) (format "~a bytes" (bytes-length m))))
  ;; the nonce's low bit picks which half of one enciphered block pads a 64-bit tag, so neighbouring
  ;; sequence numbers must still give different tags, while a 128-bit tag uses the whole block
  (check-false (equal? (umac 64 key #"\0\0\0\0\0\0\0\0" #"x") (umac 64 key #"\0\0\0\0\0\0\0\1" #"x")))
  (check-equal? (bytes-length (umac 128 key nonce #"x")) 16)
  (check-false (equal? (umac 128 key #"\0\0\0\0\0\0\0\0" #"x") (umac 128 key #"\0\0\0\0\0\0\0\1" #"x")))
  ;; every argument it will not take
  (for ([bad '(32 96 0 65)]) (check-exn exn:fail? (lambda () (umac bad key nonce #"x"))))
  (check-exn exn:fail? (lambda () (umac 64 (subbytes key 1) nonce #"x")))
  (check-exn exn:fail? (lambda () (umac 64 key (subbytes nonce 1) #"x"))))

(test-case "packet protection"
  (for* ([name cipher-names] [mac (if (cipher-needs-mac? name) mac-names '(#f))])
    (define key (random-bytes (cipher-key-length name)))
    (define iv (let ([v (random-bytes (cipher-iv-length name))])
                 (for ([i (in-range (min 4 (bytes-length v)) (bytes-length v))]) (bytes-set! v i 255))   ; counters wrap
                 v))
    (define mk (and mac (random-bytes (mac-key-length mac))))
    (define (make) (make-direction c name key iv mac mk))
    (define out (make)) (define in (make))
    (for ([n '(0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 31 100 1000 32768)] [seq (in-naturals #xFFFFFFF0)])
      (define s (bitwise-and seq #xFFFFFFFF))
      (define payload (random-bytes n))
      (define p (bytes-append #"xyz" (direction-seal! out s payload)))
      (define len (direction-length in s p 3))
      (check-equal? (bytes-length p) (+ 3 4 len (direction-overhead in)))
      (check-equal? (direction-open! in s p 3 len) payload (format "~a ~a ~a" name mac n)))
    (check-equal? (direction-packets out) 22)
    ;; any changed byte after the length, a wrong sequence number (where it counts), a replay
    (define p (direction-seal! (make) 5 #"payload"))
    (define len (direction-length (make) 5 p 0))
    (for ([i (in-range 4 (bytes-length p))])
      (define q (bytes-copy p)) (bytes-set! q i (bitwise-xor 128 (bytes-ref q i)))
      (check-exn (lambda (e) (and (exn:fail:ssh? e) (= 5 (exn:fail:ssh-code e)))) (lambda () (direction-open! (make) 5 q 0 len))))
    (define d (make))
    (check-equal? (direction-open! d 5 p 0 len) #"payload")
    (check-exn exn:fail:ssh? (lambda () (direction-open! d 6 p 0 len)))
    ;; the length is authenticated: the same bytes read under another length fail
    (when (> len 16) (check-exn exn:fail:ssh? (lambda () (direction-open! (make) 5 p 0 (- len 16)))))))

(test-case "plain packets"
  (define d (plain-direction c))
  (for ([n 40])
    (define p (direction-seal! d 0 (make-bytes n 1)))
    (check-equal? (modulo (bytes-length p) 8) 0)
    (check-true (>= (bytes-length p) 16))
    (check-equal? (direction-open! d 0 p 0 (direction-length d 0 p 0)) (make-bytes n 1)))
  (for ([bad '(#"\0\0\0\14\3aaaaaaaaaaa" #"\0\0\0\14\14aaaaaaaaaaa" #"\0\0\0\13\4aaaaaaaaaa" #"\0\0\0\4\4aaa")])
    (check-exn exn:fail:ssh? (lambda () (direction-open! d 0 bad 0 (direction-length d 0 bad 0))))))

(test-case "bcrypt_pbkdf and key derivation"
  (check-equal? ((ssh-crypto-bcrypt-pbkdf c) #"password" #"salt" 4 32)
                (hex "5bbf0cc293587f1c3635555c27796598d47e579071bf427e9d8fbe842aba34d9"))
  (define sha (lambda (b) ((ssh-crypto-digest c) 'sha256 b)))
  (define k1 (sha #"KHAS"))
  (define k2 (sha (bytes-append #"KH" k1)))
  (check-equal? (derive-key c 'sha256 #"K" #"H" #"A" #"S" 64) (bytes-append k1 k2))
  (check-equal? (derive-key c 'sha256 #"K" #"H" #"A" #"S" 12) (subbytes k1 0 12)))

(test-case "the exponent of a group exchange grows with the group"
  ;; only the sizes matter here, so the modulus need not be a prime
  (for ([bits '(2048 3072 4096 6144 7680 8192)] [exponent '(225 275 325 375 400 400)])
    (define-values (priv pub) ((ssh-crypto-kex-generate c) (list 'gex (make-bytes (quotient bits 8) 255) (bytes 2))))
    (check-equal? (bytes-length priv) (quotient (+ exponent 7) 8) (format "~a bits" bits))))
