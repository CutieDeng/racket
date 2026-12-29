#lang racket/base

;; TLS key schedules: the TLS 1.3 secret derivation (RFC 8446 §7.1), the
;; TLS 1.2 PRF, master secret and key block (RFC 5246 §5 and §6.3, RFC 7627),
;; Finished verify_data for both, the TLS 1.3 exporter (RFC 8446 §7.5), the
;; cipher-suite tables and the transcript hash.
;;
;; Pure functions over bytes; hashing and HKDF run in rktcrypto. A schedule
;; value is immutable: each stage returns a new value with more secrets set.

(require "../rktcrypto-ffi.rkt"
         "codec.rkt")

(provide (all-defined-out))

;; =====================================================================
;; Cipher suites
;; =====================================================================
(struct suite13 (id hash aead key-len iv-len) #:transparent)
(define (suite13-ref id)
  (case id
    [(#x1301) (suite13 id SHA256 AEAD-AES128-GCM 16 12)]        ; TLS_AES_128_GCM_SHA256
    [(#x1302) (suite13 id SHA384 AEAD-AES256-GCM 32 12)]        ; TLS_AES_256_GCM_SHA384
    [(#x1303) (suite13 id SHA256 AEAD-CHACHA20-POLY1305 32 12)] ; TLS_CHACHA20_POLY1305_SHA256
    [else #f]))
;; the client's offer order
(define SUITES13 (list #x1301 #x1302 #x1303))

;;   kx     : 'ecdhe | 'dhe
;;   sig    : 'rsa | 'ecdsa    (the server's key type; EdDSA keys serve the ECDSA suites, RFC 8422)
;;   cipher : an AEAD id, or 'aes-cbc
;;   mac    : #f for AEAD, else the HMAC digest id (SHA-1 only for the *-SHA suites)
;;   prf    : the PRF / transcript digest
(struct suite12 (id kx sig cipher mac key-len prf) #:transparent)
(define (suite12-ref id)
  (case id
    ;; ECDHE, AEAD
    [(#xC02F) (suite12 id 'ecdhe 'rsa   AEAD-AES128-GCM #f 16 SHA256)]        ; ECDHE-RSA-AES128-GCM-SHA256
    [(#xC02B) (suite12 id 'ecdhe 'ecdsa AEAD-AES128-GCM #f 16 SHA256)]        ; ECDHE-ECDSA-AES128-GCM-SHA256
    [(#xC030) (suite12 id 'ecdhe 'rsa   AEAD-AES256-GCM #f 32 SHA384)]        ; ECDHE-RSA-AES256-GCM-SHA384
    [(#xC02C) (suite12 id 'ecdhe 'ecdsa AEAD-AES256-GCM #f 32 SHA384)]        ; ECDHE-ECDSA-AES256-GCM-SHA384
    [(#xCCA8) (suite12 id 'ecdhe 'rsa   AEAD-CHACHA20-POLY1305 #f 32 SHA256)] ; ECDHE-RSA-CHACHA20-POLY1305
    [(#xCCA9) (suite12 id 'ecdhe 'ecdsa AEAD-CHACHA20-POLY1305 #f 32 SHA256)] ; ECDHE-ECDSA-CHACHA20-POLY1305
    ;; DHE, AEAD
    [(#x009E) (suite12 id 'dhe 'rsa AEAD-AES128-GCM #f 16 SHA256)]            ; DHE-RSA-AES128-GCM-SHA256
    [(#x009F) (suite12 id 'dhe 'rsa AEAD-AES256-GCM #f 32 SHA384)]            ; DHE-RSA-AES256-GCM-SHA384
    [(#xCCAA) (suite12 id 'dhe 'rsa AEAD-CHACHA20-POLY1305 #f 32 SHA256)]     ; DHE-RSA-CHACHA20-POLY1305
    ;; ECDHE, AES-CBC + HMAC
    [(#xC027) (suite12 id 'ecdhe 'rsa   'aes-cbc SHA256 16 SHA256)]           ; ECDHE-RSA-AES128-SHA256
    [(#xC028) (suite12 id 'ecdhe 'rsa   'aes-cbc SHA384 32 SHA384)]           ; ECDHE-RSA-AES256-SHA384
    [(#xC023) (suite12 id 'ecdhe 'ecdsa 'aes-cbc SHA256 16 SHA256)]           ; ECDHE-ECDSA-AES128-SHA256
    [(#xC024) (suite12 id 'ecdhe 'ecdsa 'aes-cbc SHA384 32 SHA384)]           ; ECDHE-ECDSA-AES256-SHA384
    [(#xC013) (suite12 id 'ecdhe 'rsa   'aes-cbc SHA1   16 SHA256)]           ; ECDHE-RSA-AES128-SHA
    [(#xC014) (suite12 id 'ecdhe 'rsa   'aes-cbc SHA1   32 SHA256)]           ; ECDHE-RSA-AES256-SHA
    [(#xC009) (suite12 id 'ecdhe 'ecdsa 'aes-cbc SHA1   16 SHA256)]           ; ECDHE-ECDSA-AES128-SHA
    [(#xC00A) (suite12 id 'ecdhe 'ecdsa 'aes-cbc SHA1   32 SHA256)]           ; ECDHE-ECDSA-AES256-SHA
    ;; DHE, AES-CBC + HMAC
    [(#x0067) (suite12 id 'dhe 'rsa 'aes-cbc SHA256 16 SHA256)]               ; DHE-RSA-AES128-SHA256
    [(#x006B) (suite12 id 'dhe 'rsa 'aes-cbc SHA256 32 SHA256)]               ; DHE-RSA-AES256-SHA256
    [(#x0033) (suite12 id 'dhe 'rsa 'aes-cbc SHA1   16 SHA256)]               ; DHE-RSA-AES128-SHA
    [(#x0039) (suite12 id 'dhe 'rsa 'aes-cbc SHA1   32 SHA256)]               ; DHE-RSA-AES256-SHA
    [else #f]))
;; the client's offer order: ECDHE before DHE, AEAD before CBC
(define SUITES12
  (list #xC02B #xC02F #xC02C #xC030 #xCCA9 #xCCA8
        #x009E #x009F #xCCAA
        #xC023 #xC027 #xC024 #xC028 #xC009 #xC013 #xC00A #xC014
        #x0067 #x006B #x0033 #x0039))
(define (suite12-dhe? s) (eq? (suite12-kx s) 'dhe))
(define (suite12-cbc? s) (eq? (suite12-cipher s) 'aes-cbc))
;; the fixed-IV length of the key block: none for CBC (explicit IVs), the
;; whole 12-byte nonce for ChaCha20-Poly1305, 4 bytes for GCM
(define (suite12-fixed-iv-len s)
  (cond [(suite12-cbc? s) 0]
        [(eqv? (suite12-cipher s) AEAD-CHACHA20-POLY1305) 12]
        [else 4]))
;; can a server holding `key` ((cons 'rsa der) / (cons 'p256 scalar) ...) serve `s`?
(define (suite12-servable? s key-type)
  (if (eq? (suite12-sig s) 'ecdsa)
      (and (memq key-type '(p256 p384 p521 ed25519)) #t)
      (eq? key-type 'rsa)))

;; =====================================================================
;; Transcript hash
;; =====================================================================
(struct transcript (alg data) #:transparent)
(define (make-transcript [alg #f]) (transcript alg #""))
(define (transcript-add t msg) (transcript (transcript-alg t) (bytes-append (transcript-data t) msg)))
(define (transcript-with-alg t alg) (transcript alg (transcript-data t)))
(define (transcript-hash t) (digest (transcript-alg t) (transcript-data t)))
;; RFC 8446 §4.4.1: after a HelloRetryRequest, ClientHello1 is replaced in the
;; transcript by a message_hash message holding its hash under `alg`
(define (transcript-collapse t alg)
  (transcript alg (encode-message-hash (digest alg (transcript-data t)))))

;; =====================================================================
;; TLS 1.3 key schedule (RFC 8446 §7.1)
;; =====================================================================
;; Secrets are set stage by stage; unset ones are #f.
(struct ks13 (alg early hs-secret c-hs s-hs master c-ap s-ap exp-master) #:transparent)

(define (empty-hash alg) (digest alg #""))

;; Early Secret, Handshake Secret and the handshake traffic secrets.
;; `psk` is #f for a fresh handshake (Early = HKDF-Extract(0, 0)) or the PSK;
;; `th` is the transcript hash through ServerHello.
(define (ks13-handshake alg ecdhe psk th)
  (define early (tls13-extract alg #f psk))
  (define derived (derive-secret alg early #"derived" (empty-hash alg)))
  (define hs (tls13-extract alg derived ecdhe))
  (ks13 alg early hs
        (derive-secret alg hs #"c hs traffic" th)
        (derive-secret alg hs #"s hs traffic" th)
        #f #f #f #f))
;; Master Secret, the application traffic secrets and the exporter master
;; secret; `th` is the transcript hash through server Finished.
(define (ks13-application k th)
  (define alg (ks13-alg k))
  (define derived (derive-secret alg (ks13-hs-secret k) #"derived" (empty-hash alg)))
  (define master (tls13-extract alg derived #f))
  (struct-copy ks13 k
               [master master]
               [c-ap (derive-secret alg master #"c ap traffic" th)]
               [s-ap (derive-secret alg master #"s ap traffic" th)]
               [exp-master (derive-secret alg master #"exp master" th)]))
;; resumption_master_secret; `th` is the transcript hash through client Finished
(define (ks13-resumption-master k th)
  (derive-secret (ks13-alg k) (ks13-master k) #"res master" th))
;; PSK = HKDF-Expand-Label(resumption_master, "resumption", ticket_nonce, Hash.len)
(define (ks13-psk alg res-master nonce)
  (expand-label alg res-master #"resumption" nonce (digest-size alg)))
;; binder_key = Derive-Secret(Early, "res binder", ""); binder = HMAC(finished_key(binder_key), th)
(define (ks13-binder alg psk truncated-th)
  (define early (tls13-extract alg #f psk))
  (define binder-key (derive-secret alg early #"res binder" (empty-hash alg)))
  (finished-verify-data alg binder-key truncated-th))
;; Finished.verify_data over the traffic secret `base-key`
(define (ks13-finished alg base-key th) (finished-verify-data alg base-key th))
;; -> (values key iv) for a traffic secret under suite `s`
(define (ks13-traffic-keys s secret)
  (traffic-keys (suite13-hash s) secret (suite13-key-len s) (suite13-iv-len s)))
;; secret_{N+1} = HKDF-Expand-Label(secret_N, "traffic upd", "", Hash.len) (RFC 8446 §7.2)
(define (ks13-next-secret alg secret)
  (expand-label alg secret #"traffic upd" #"" (digest-size alg)))
;; exporter (RFC 8446 §7.5):
;;   output = HKDF-Expand-Label(Derive-Secret(exporter_master, label, ""), "exporter", Hash(context), len)
(define (ks13-exporter alg exporter-master label context len)
  (define es (derive-secret alg exporter-master label (empty-hash alg)))
  (expand-label alg es #"exporter" (digest alg context) len))

;; NSS key log lines (SSLKEYLOGFILE) for the handshake and the application
;; stage of a schedule
(define hex-digits "0123456789abcdef")
(define (hex bs)
  (define out (make-string (* 2 (bytes-length bs))))
  (for ([b (in-bytes bs)] [i (in-naturals)])
    (string-set! out (* 2 i) (string-ref hex-digits (arithmetic-shift b -4)))
    (string-set! out (add1 (* 2 i)) (string-ref hex-digits (bitwise-and b 15))))
  out)
(define (keylog-line label client-random secret)
  (string-append label " " (hex client-random) " " (hex secret)))
(define (ks13-handshake-keylog k client-random)
  (list (keylog-line "CLIENT_HANDSHAKE_TRAFFIC_SECRET" client-random (ks13-c-hs k))
        (keylog-line "SERVER_HANDSHAKE_TRAFFIC_SECRET" client-random (ks13-s-hs k))))
(define (ks13-application-keylog k client-random)
  (list (keylog-line "CLIENT_TRAFFIC_SECRET_0" client-random (ks13-c-ap k))
        (keylog-line "SERVER_TRAFFIC_SECRET_0" client-random (ks13-s-ap k))
        (keylog-line "EXPORTER_SECRET" client-random (ks13-exp-master k))))

;; =====================================================================
;; TLS 1.2 PRF, master secret, key block, Finished (RFC 5246 §5, §6.3, §7.4.9)
;; =====================================================================
(define (p-hash alg secret seed out-len)
  ;; A(0) = seed; A(i) = HMAC(secret, A(i-1)); output = HMAC(secret, A(1) || seed) || ...
  (let loop ([a (hmac alg secret seed)] [acc #""])
    (if (>= (bytes-length acc) out-len)
        (subbytes acc 0 out-len)
        (loop (hmac alg secret a)
              (bytes-append acc (hmac alg secret (bytes-append a seed)))))))
(define (prf alg secret label seed out-len)
  (p-hash alg secret (bytes-append label seed) out-len))

(define (master-secret12 alg premaster client-random server-random)
  (prf alg premaster #"master secret" (bytes-append client-random server-random) 48))
;; RFC 7627 §4: the session hash is the transcript hash through ClientKeyExchange
(define (extended-master-secret12 alg premaster session-hash)
  (prf alg premaster #"extended master secret" session-hash 48))

;; the key block split per RFC 5246 §6.3: MAC keys (CBC suites), write keys, fixed IVs
(struct keys12 (client-mac server-mac client-key server-key client-iv server-iv) #:transparent)
(define (key-block12 s master client-random server-random)
  (define mac-len (if (suite12-mac s) (digest-size (suite12-mac s)) 0))
  (define key-len (suite12-key-len s))
  (define iv-len (suite12-fixed-iv-len s))
  (define kb (prf (suite12-prf s) master #"key expansion" (bytes-append server-random client-random)
                  (* 2 (+ mac-len key-len iv-len))))
  (define (slice start len) (subbytes kb start (+ start len)))
  (keys12 (slice 0 mac-len)
          (slice mac-len mac-len)
          (slice (* 2 mac-len) key-len)
          (slice (+ (* 2 mac-len) key-len) key-len)
          (slice (+ (* 2 mac-len) (* 2 key-len)) iv-len)
          (slice (+ (* 2 mac-len) (* 2 key-len) iv-len) iv-len)))

;; RFC 5705 §4: keying material exported from a TLS 1.2 connection.
;; `context` is bytes or #f; an empty context and no context give different
;; values (the context's 2-byte length is part of the seed when it is given).
;; This is what a tls-binding's `exporter` field calls with a caller's
;; arguments, outside any tls-step: bad arguments are reported as argument
;; errors here (`vec` would raise a tls-failure, which is not an exn).
(define (exporter12 alg master client-random server-random label context out-len)
  (unless (bytes? label) (raise-argument-error 'tls-exporter "bytes?" label))
  (unless (or (not context) (and (bytes? context) (<= (bytes-length context) 65535)))
    (raise-argument-error 'tls-exporter "(or/c #f (and/c bytes? (lambda (b) (<= (bytes-length b) 65535))))" context))
  (unless (exact-nonnegative-integer? out-len) (raise-argument-error 'tls-exporter "exact-nonnegative-integer?" out-len))
  (prf alg master label
       (bytes-append client-random server-random
                     (if context (vec 2 context) #""))
       out-len))

;; Finished.verify_data (12 bytes); `th` is the transcript hash under the suite's PRF digest
(define (verify-data12 alg master role th)
  (prf alg master (if (eq? role 'client) #"client finished" #"server finished") th 12))
(define (keylog-line12 client-random master)
  (keylog-line "CLIENT_RANDOM" client-random master))
