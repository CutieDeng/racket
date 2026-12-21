#lang racket/base

;; FFI bindings to the in-tree rktcrypto library for the TLS backend.
;;
;; On Unix and macOS, librktcrypto is a static library linked into the
;; Racket executable (alongside rktio), and its symbols are exported from
;; the running process, so `(ffi-lib #f)` resolves them with no dynamic
;; library to load -- this is what makes the TLS backend work on a machine
;; with no OpenSSL installed. On Windows the executable is built with MSVC,
;; which cannot compile librktcrypto's C (__int128 and friends), so the
;; library ships as a separate clang-built "librktcrypto.dll" in the
;; distribution's DLL directory and is loaded here by name; when the DLL is
;; absent the backend degrades to `ssl-available?` = #f as before. All
;; heavy cryptography (key schedule, AEAD record protection, signatures,
;; big numbers) happens in C behind these bindings; the Racket side is the
;; protocol state machine.

(require ffi/unsafe
         ffi/unsafe/define)

(provide (protect-out (all-defined-out)))

(define (has-rktcrypto? lib)
  (and lib
       (get-ffi-obj 'rktcrypto_system_random lib _fpointer (lambda () #f))
       #t))

(define rktcrypto-lib
  (let ([in-process (ffi-lib #f)])
    (cond
      [(has-rktcrypto? in-process) in-process]
      [(eq? 'windows (system-type))
       (let ([dll (ffi-lib "librktcrypto" #:fail (lambda () #f))])
         (and (has-rktcrypto? dll) dll))]
      [else #f])))

(define-ffi-definer define-rkt (or rktcrypto-lib (ffi-lib #f))
  #:default-make-fail make-not-available)

;; Whether librktcrypto is actually reachable in this build; without it
;; (e.g. a Windows layout missing the DLL), every binding below raises
;; when called.
(define rktcrypto-available?
  (and rktcrypto-lib #t))

;; ---- digest algorithm ids (rktcrypto.h) ----
(define SHA256 2)
(define SHA384 3)
(define SHA512 4)
(define SHA1 14)     ; legacy; only the HMAC of the TLS 1.2 *-SHA cipher suites

;; ---- AEAD ids ----
(define AEAD-CHACHA20-POLY1305 1)
(define AEAD-AES256-GCM 3)
(define AEAD-AES128-GCM 4)

(define-rkt rktcrypto_digest_size (_fun _int -> _intptr))
(define-rkt rktcrypto_digest_oneshot
  (_fun _int _bytes _intptr _intptr _bytes _intptr _intptr -> _int))

(define-rkt rktcrypto_hmac
  (_fun _int _bytes _intptr _bytes _intptr _bytes -> _void))
(define-rkt rktcrypto_umac
  (_fun _int _bytes _intptr _bytes _intptr _bytes _intptr _bytes -> _int))
;; incremental digests (init / update / final over a caller-held context)
(define-rkt rktcrypto_digest_ctx_size (_fun _int -> _intptr))
(define-rkt rktcrypto_digest_block_size (_fun _int -> _intptr))
(define-rkt rktcrypto_digest_init (_fun _int _bytes _intptr _intptr -> _int))
(define-rkt rktcrypto_digest_update (_fun _int _bytes _intptr _bytes _intptr _intptr -> _int))
(define-rkt rktcrypto_digest_final (_fun _int _bytes _intptr _bytes _intptr _intptr -> _int))

(define-rkt rktcrypto_hkdf_extract
  (_fun _int _bytes _intptr _bytes _intptr _bytes -> _void))
(define-rkt rktcrypto_hkdf_expand
  (_fun _int _bytes _intptr _bytes _intptr _bytes _intptr -> _int))

;; PBKDF2 (RFC 8018) and raw AES-CBC — used to load encrypted PKCS#8 (PBES2).
(define-rkt rktcrypto_pbkdf2
  (_fun _int _bytes _intptr _bytes _intptr _uint32 _bytes _intptr -> _int))
(define-rkt rktcrypto_aes_cbc_decrypt
  (_fun _bytes _intptr _bytes _bytes _bytes _intptr -> _void))
;; 3DES-CBC / RC2-CBC (whole 8-byte blocks; encrypt flag) — legacy PKCS#12 PBE.
(define-rkt rktcrypto_des3_cbc
  (_fun _bytes _bytes _bytes _bytes _intptr _int -> _void))
(define-rkt rktcrypto_rc2_cbc
  (_fun _bytes _intptr _intptr _bytes _bytes _bytes _intptr _int -> _void))
;; CMS SignedData verification (single signer, embedded content+cert).
(define-rkt rktcrypto_cms_verify
  (_fun _bytes _intptr -> _int))
;; RSAES-OAEP-SHA256 public-key encrypt (n,e) — CMS EnvelopedData key transport.
(define-rkt rktcrypto_rsa_oaep_encrypt_pub
  (_fun _bytes _intptr _bytes _intptr _bytes _intptr _bytes -> _int))
;; AES-CBC encrypt (whole 16-byte blocks; caller pads).
(define-rkt rktcrypto_aes_cbc_encrypt
  (_fun _bytes _intptr _bytes _bytes _bytes _intptr -> _void))

(define-rkt rktcrypto_tls13_expand_label
  (_fun _int _bytes _intptr _bytes _intptr _bytes _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_tls13_extract
  (_fun _int _bytes _intptr _bytes _intptr _bytes -> _void))
(define-rkt rktcrypto_tls13_derive_secret
  (_fun _int _bytes _bytes _intptr _bytes _bytes -> _int))
(define-rkt rktcrypto_tls13_traffic_keys
  (_fun _int _bytes _bytes _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_tls13_finished_key
  (_fun _int _bytes _bytes -> _int))
(define-rkt rktcrypto_tls13_verify_data
  (_fun _int _bytes _bytes _bytes -> _void))
(define-rkt rktcrypto_tls13_record_seal
  (_fun _int _bytes _intptr _bytes _intptr _uint64 _bytes _intptr _bytes -> _intptr))
(define-rkt rktcrypto_tls13_record_open
  (_fun _int _bytes _intptr _bytes _intptr _uint64 _bytes _intptr _bytes -> _intptr))

(define-rkt rktcrypto_aead_key_size (_fun _int -> _intptr))
(define-rkt rktcrypto_aead_nonce_size (_fun _int -> _intptr))
(define-rkt rktcrypto_aead_tag_size (_fun _int -> _intptr))
(define-rkt rktcrypto_aead_seal
  (_fun _int _bytes _intptr _bytes _intptr
        _bytes _intptr _intptr _bytes _intptr _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_aead_open
  (_fun _int _bytes _intptr _bytes _intptr
        _bytes _intptr _intptr _bytes _intptr _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_quic_hp_mask
  (_fun _int _bytes _intptr _bytes _bytes -> _int))

;; ---- key exchange ----
(define-rkt rktcrypto_x25519 (_fun _bytes _bytes _bytes -> _int))
;; finite-field DH over a caller-supplied prime (TLS 1.2 DHE)
(define-rkt rktcrypto_dh_keygen
  (_fun _bytes _intptr _bytes _intptr _int _bytes (privlen : (_ptr o _intptr)) _bytes
        -> (r : _int) -> (values r privlen)))
(define-rkt rktcrypto_dh_derive
  (_fun _bytes _intptr _bytes _intptr _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p256_pubkey (_fun _bytes _bytes -> _int))
(define-rkt rktcrypto_p256_ecdh (_fun _bytes _bytes _bytes -> _int))
(define-rkt rktcrypto_p384_pubkey (_fun _bytes _bytes -> _int))
(define-rkt rktcrypto_p384_ecdh (_fun _bytes _bytes _bytes -> _int))
(define-rkt rktcrypto_p521_pubkey (_fun _bytes _bytes -> _int))
(define-rkt rktcrypto_p521_ecdh (_fun _bytes _bytes _bytes -> _int))

;; ---- signatures ----
(define-rkt rktcrypto_p256_ecdsa_sign (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p256_ecdsa_verify (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p384_ecdsa_sign (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p384_ecdsa_verify (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p521_ecdsa_sign (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p521_ecdsa_verify (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p256_ecdsa_verify_h (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p384_ecdsa_verify_h (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_p521_ecdsa_verify_h (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_ed25519_pubkey (_fun _bytes _bytes -> _int))
(define-rkt rktcrypto_ed25519_sign (_fun _bytes _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_ed25519_verify (_fun _bytes _bytes _intptr _bytes -> _int))

(define-rkt rktcrypto_rsa_verify_msg
  (_fun _int _int _bytes _intptr _bytes _intptr _bytes _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_rsa_sign_msg
  (_fun _int _int _bytes _intptr _bytes _intptr _bytes -> _intptr))

;; ---- SSH (net/ssh/crypto/component/rktcrypto.rkt) ----
;; the _pointer arguments take addresses inside byte strings (ptr-add)
(define-rkt rktcrypto_aes_ctr
  (_fun _bytes _intptr _bytes _pointer _bytes _intptr -> _void))
(define-rkt rktcrypto_ssh_chachapoly_length
  (_fun _bytes _uint32 _bytes _intptr _bytes -> _void))
(define-rkt rktcrypto_ssh_chachapoly_seal
  (_fun _bytes _uint32 _bytes _intptr _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_ssh_chachapoly_open
  (_fun _bytes _uint32 _bytes _intptr _intptr _bytes _intptr -> _int))
(define-rkt rktcrypto_bcrypt_pbkdf
  (_fun _bytes _intptr _bytes _intptr _int _bytes _intptr -> _int))

;; ML-DSA with a context string (the hybrid signature keys)
(define-rkt rktcrypto_mldsa44_keypair_derand (_fun _bytes _bytes _bytes -> _int))
(define-rkt rktcrypto_mldsa87_keypair_derand (_fun _bytes _bytes _bytes -> _int))
(define-rkt rktcrypto_mldsa44_sign_ctx (_fun _bytes _bytes _intptr _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_mldsa87_sign_ctx (_fun _bytes _bytes _intptr _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_mldsa44_verify_ctx (_fun _bytes _bytes _intptr _bytes _intptr _bytes -> _int))
(define-rkt rktcrypto_mldsa87_verify_ctx (_fun _bytes _bytes _intptr _bytes _intptr _bytes -> _int))


;; sntrup761, the KEM of the sntrup761x25519-sha512 key exchange
(define-rkt rktcrypto_sntrup761_keypair (_fun _bytes _bytes -> _int))
(define-rkt rktcrypto_sntrup761_encaps (_fun _bytes _bytes _bytes -> _int))
(define-rkt rktcrypto_sntrup761_decaps (_fun _bytes _bytes _bytes -> _int))
(define-rkt rktcrypto_sntrup761_keypair_derand (_fun _bytes _bytes _bytes _intptr -> _int))
(define-rkt rktcrypto_sntrup761_enc_derand (_fun _bytes _bytes _bytes _bytes -> _int))

;; ---- PEM / base64 ----
(define-rkt rktcrypto_base64_decode (_fun _bytes _intptr _bytes -> _intptr))

(define-rkt rktcrypto_random_bytes (_fun _bytes _intptr _intptr -> _int))
(define-rkt rktcrypto_ct_bytes_equal (_fun _bytes _intptr _bytes _intptr _intptr -> _int))
(define-rkt rktcrypto_tls13_selftest (_fun -> _int))

;; ---- convenience wrappers ----

(define (digest-size alg) (rktcrypto_digest_size alg))

(define (digest alg data)
  (define out (make-bytes (digest-size alg)))
  (rktcrypto_digest_oneshot alg data 0 (bytes-length data) out 0 (bytes-length out))
  out)

(define (hmac alg key data)
  (define out (make-bytes (digest-size alg)))
  (rktcrypto_hmac alg key (bytes-length key) data (bytes-length data) out)
  out)

;; UMAC (RFC 4418) over AES-128: `bits` is 32, 64, 96 or 128, `key` is 16 bytes and `nonce` 1 to 16
;; (SSH's umac-64 and umac-128 pass the packet's sequence number as an 8-byte nonce).
(define (umac bits key nonce data)
  (define out (make-bytes (quotient bits 8)))
  (unless (eqv? 1 (rktcrypto_umac bits key (bytes-length key) nonce (bytes-length nonce) data (bytes-length data) out))
    (error 'umac "wrong argument"))
  out)

;; Hash of the concatenation of `parts`, fed incrementally.
(define (digest-parts alg parts)
  (define ctx (make-bytes (rktcrypto_digest_ctx_size alg)))
  (define out (make-bytes (digest-size alg)))
  (rktcrypto_digest_init alg ctx (bytes-length ctx) (bytes-length out))
  (for ([p (in-list parts)])
    (rktcrypto_digest_update alg ctx (bytes-length ctx) p 0 (bytes-length p)))
  (rktcrypto_digest_final alg ctx (bytes-length ctx) out 0 (bytes-length out))
  out)
;; Runs the compression function `n` times on a throwaway context (timing
;; padding: makes a caller's total number of compressions independent of
;; a secret length).
(define (digest-burn alg n)
  (define bs (rktcrypto_digest_block_size alg))
  (define ctx (make-bytes (rktcrypto_digest_ctx_size alg)))
  (define data (make-bytes (* n bs) 0))
  (rktcrypto_digest_init alg ctx (bytes-length ctx) (digest-size alg))
  (rktcrypto_digest_update alg ctx (bytes-length ctx) data 0 (bytes-length data)))

(define (random-bytes n)
  (define out (make-bytes n))
  (unless (eqv? 1 (rktcrypto_random_bytes out 0 n))
    (error 'random-bytes "entropy failure"))
  out)

(define (ct-equal? a b)
  (and (= (bytes-length a) (bytes-length b))
       (eqv? 1 (rktcrypto_ct_bytes_equal a 0 b 0 (bytes-length a)))))

;; HKDF-Expand-Label with a bytes label/context; returns a fresh byte string.
(define (expand-label alg secret label context outlen)
  (define out (make-bytes outlen))
  (unless (eqv? 1 (rktcrypto_tls13_expand_label
                   alg secret (bytes-length secret)
                   label (bytes-length label)
                   context (if context (bytes-length context) 0)
                   out outlen))
    (error 'expand-label "failed"))
  out)

;; HKDF-Extract with TLS argument order (salt, ikm); #f means zeros.
(define (tls13-extract alg salt ikm)
  (define out (make-bytes (digest-size alg)))
  (rktcrypto_tls13_extract alg salt (if salt (bytes-length salt) 0)
                           ikm (if ikm (bytes-length ikm) 0) out)
  out)

(define (derive-secret alg secret label transcript-hash)
  (define out (make-bytes (digest-size alg)))
  (unless (eqv? 1 (rktcrypto_tls13_derive_secret alg secret label (bytes-length label)
                                                 transcript-hash out))
    (error 'derive-secret "failed"))
  out)

(define (traffic-keys alg secret key-len iv-len)
  (define key (make-bytes key-len))
  (define iv (make-bytes iv-len))
  (unless (eqv? 1 (rktcrypto_tls13_traffic_keys alg secret key key-len iv iv-len))
    (error 'traffic-keys "failed"))
  (values key iv))

(define (finished-verify-data alg base-key transcript-hash)
  (define fk (make-bytes (digest-size alg)))
  (unless (eqv? 1 (rktcrypto_tls13_finished_key alg base-key fk))
    (error 'finished-key "failed"))
  (define out (make-bytes (digest-size alg)))
  (rktcrypto_tls13_verify_data alg fk transcript-hash out)
  out)

;; Seals one TLS 1.3 record; inner = content || content-type byte.
;; Returns the full record (header + ciphertext + tag).
(define (tls13-seal aead key iv seq inner)
  (define tag (rktcrypto_aead_tag_size aead))
  (define out (make-bytes (+ 5 (bytes-length inner) tag)))
  (define n (rktcrypto_tls13_record_seal aead key (bytes-length key)
                                         iv (bytes-length iv) seq
                                         inner (bytes-length inner) out))
  (if (= n (bytes-length out)) out (error 'tls13-seal "failed")))

;; Opens one TLS 1.3 record (full record bytes); returns the inner
;; plaintext (content || content-type || padding) or #f.
(define (tls13-open aead key iv seq rec)
  (define tag (rktcrypto_aead_tag_size aead))
  (define n (- (bytes-length rec) 5 tag))
  (and (>= n 0)
       (let* ([out (make-bytes (max n 1))]
              [got (rktcrypto_tls13_record_open aead key (bytes-length key)
                                                iv (bytes-length iv) seq
                                                rec (bytes-length rec) out)])
         (and (= got n) (if (= n (bytes-length out)) out (subbytes out 0 n))))))

;; Raw AEAD for the TLS 1.2 record layer (explicit-nonce GCM etc.).
(define (aead-seal aead key nonce aad pt)
  (define tag (rktcrypto_aead_tag_size aead))
  (define out (make-bytes (+ (bytes-length pt) tag)))
  (and (eqv? 1 (rktcrypto_aead_seal aead key (bytes-length key)
                                    nonce (bytes-length nonce)
                                    aad 0 (bytes-length aad)
                                    pt 0 (bytes-length pt)
                                    out 0))
       out))

;; QUIC header-protection mask (RFC 9001 5.4): 5 bytes from a 16-byte sample,
;; or #f for another AEAD or a wrong key size.
(define (quic-hp-mask aead hp-key sample)
  (define mask (make-bytes 5))
  (and (= (bytes-length sample) 16)
       (eqv? 1 (rktcrypto_quic_hp_mask aead hp-key (bytes-length hp-key) sample mask))
       mask))

(define (aead-open aead key nonce aad ct+tag)
  (define tag (rktcrypto_aead_tag_size aead))
  (define n (- (bytes-length ct+tag) tag))
  (and (>= n 0)
       (let ([out (make-bytes (max n 1))])
         (and (eqv? 1 (rktcrypto_aead_open aead key (bytes-length key)
                                           nonce (bytes-length nonce)
                                           aad 0 (bytes-length aad)
                                           ct+tag 0 (bytes-length ct+tag)
                                           out 0))
              (if (= n (bytes-length out)) out (subbytes out 0 n))))))

;; The same two over ranges, for a record layer that seals straight from the
;; application's buffer into the record and opens the record in place:
;; seal pt[start, end) into out at out-start (which must leave room for the
;; tag) -> boolean; open ct+tag[start, end) -> plaintext or #f.
(define (aead-seal! aead key nonce aad pt start end out out-start)
  (eqv? 1 (rktcrypto_aead_seal aead key (bytes-length key)
                               nonce (bytes-length nonce)
                               aad 0 (bytes-length aad)
                               pt start end
                               out out-start)))
(define (aead-open/range aead key nonce aad ct start end)
  (define tag (rktcrypto_aead_tag_size aead))
  (define n (- end start tag))
  (and (>= n 0)
       (let ([out (make-bytes (max n 1))])
         (and (eqv? 1 (rktcrypto_aead_open aead key (bytes-length key)
                                           nonce (bytes-length nonce)
                                           aad 0 (bytes-length aad)
                                           ct start end
                                           out 0))
              (if (= n (bytes-length out)) out (subbytes out 0 n))))))

(define (base64-decode bs)
  (define out (make-bytes (bytes-length bs)))
  (define n (rktcrypto_base64_decode bs (bytes-length bs) out))
  (and (>= n 0) (subbytes out 0 n)))
