#lang racket/base
;; QUIC packet protection (RFC 9001 §5, §6): cipher suites, Initial keys, packet keys from the TLS
;; traffic secrets, key update, AEAD payload protection and header protection, the Retry integrity
;; tag; and what a server derives from its own keys: address validation tokens and stateless reset
;; tokens (RFC 9000 §8.1, §10.3). Computation only; the primitives come in through `crypto`, a
;; quic-crypto (interface.rkt).

(require "interface.rkt"
         "../../wire/util/packet.rkt")

(provide (struct-out cipher-suite)
         TLS_AES_128_GCM_SHA256
         TLS_AES_256_GCM_SHA384
         TLS_CHACHA20_POLY1305_SHA256
         suite-by-id
         (struct-out packet-keys)
         packet-keys-from-secret
         next-generation-keys
         INITIAL-SALT-V1
         initial-keys
         packet-nonce
         protect-packet
         unprotect-header
         open-payload
         retry-integrity-tag
         retry-integrity-ok?
         TOKEN-KEY-LENGTH
         seal-token
         open-token
         stateless-reset-token
         bytes=?/constant-time)

(define (hex s)
  (bytes->immutable-bytes
   (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16)))))

;; ---- cipher suites (RFC 8446 B.4) with the AEAD limits of RFC 9001 §6.6: confidentiality = packets
;; one key may protect, integrity = packets that may fail authentication under one key.
;; ChaCha20-Poly1305 has no confidentiality limit below 2^62 packets.
(struct cipher-suite (id hash aead key-length hash-length confidentiality-limit integrity-limit))

(define TLS_AES_128_GCM_SHA256 (cipher-suite #x1301 'sha256 'aes-128-gcm 16 32 (expt 2 23) (expt 2 52)))
(define TLS_AES_256_GCM_SHA384 (cipher-suite #x1302 'sha384 'aes-256-gcm 32 48 (expt 2 23) (expt 2 52)))
(define TLS_CHACHA20_POLY1305_SHA256 (cipher-suite #x1303 'sha256 'chacha20-poly1305 32 32 (expt 2 62) (expt 2 36)))

(define (suite-by-id id)
  (case id
    [(#x1301) TLS_AES_128_GCM_SHA256]
    [(#x1302) TLS_AES_256_GCM_SHA384]
    [(#x1303) TLS_CHACHA20_POLY1305_SHA256]
    [else #f]))

;; ---- keys (RFC 9001 §5.1). secret is kept for the next key update; hp does not change on update.
(struct packet-keys (suite secret key iv hp))

(define (packet-keys-from-secret crypto suite secret #:hp [hp #f])
  (define (label l n) ((quic-crypto-expand-label crypto) (cipher-suite-hash suite) secret l #"" n))
  (define kl (cipher-suite-key-length suite))
  (packet-keys suite secret (label #"quic key" kl) (label #"quic iv" 12) (or hp (label #"quic hp" kl))))

;; RFC 9001 §6.1: the keys of the next key phase
(define (next-generation-keys crypto keys)
  (define suite (packet-keys-suite keys))
  (define next ((quic-crypto-expand-label crypto) (cipher-suite-hash suite) (packet-keys-secret keys)
                                                  #"quic ku" #"" (cipher-suite-hash-length suite)))
  (packet-keys-from-secret crypto suite next #:hp (packet-keys-hp keys)))

(define INITIAL-SALT-V1 (hex "38762cf7f55934b34d179ae6a4c80cadccbb7f0a"))

;; RFC 9001 §5.2: from the Destination Connection ID of the client's first Initial packet;
;; returns (values client-keys server-keys)
(define (initial-keys crypto dcid)
  (define initial ((quic-crypto-hkdf-extract crypto) 'sha256 INITIAL-SALT-V1 dcid))
  (define (side l)
    (packet-keys-from-secret crypto TLS_AES_128_GCM_SHA256
                             ((quic-crypto-expand-label crypto) 'sha256 initial l #"" 32)))
  (values (side #"client in") (side #"server in")))

;; ---- payload and header protection (RFC 9001 §5.3, §5.4)

;; the IV XOR the packet number, left-padded to the IV length
(define (packet-nonce iv pn)
  (define n (bytes-copy iv))
  (define len (bytes-length n))
  (for ([i (in-range 8)])
    (define j (- len 1 i))
    (bytes-set! n j (bitwise-xor (bytes-ref n j) (bitwise-and (arithmetic-shift pn (* -8 i)) #xff))))
  n)

;; the bits of the first byte under header protection: 4 in a long header, 5 in a short one
(define (protected-bits first) (if (bitwise-bit-set? first 7) #x0f #x1f))

;; the sample starts 4 bytes after the start of the packet number field (§5.4.2)
(define (header-mask crypto keys bs pn-offset)
  ((quic-crypto-hp-mask crypto) (cipher-suite-aead (packet-keys-suite keys)) (packet-keys-hp keys)
                                (subbytes bs (+ pn-offset 4) (+ pn-offset 20))))

;; header: from build-long-header or build-short-header, ending with the packet number in clear at
;; pn-offset (its length in the low bits of the first byte); pn: the full packet number; payload: the
;; frames, at least 4 - pn-length bytes so that there is a sample. Returns the protected packet.
(define (protect-packet crypto keys header pn-offset pn payload)
  (define pn-len (add1 (bitwise-and (bytes-ref header 0) 3)))
  (unless (= (bytes-length header) (+ pn-offset pn-len))
    (raise-arguments-error 'protect-packet "header does not end with the packet number"
                           "header length" (bytes-length header) "pn-offset" pn-offset "pn length" pn-len))
  (unless (>= (+ pn-len (bytes-length payload)) 4)
    (raise-arguments-error 'protect-packet "payload too short for a header protection sample"
                           "payload length" (bytes-length payload) "pn length" pn-len))
  (define ct ((quic-crypto-aead-seal crypto) (cipher-suite-aead (packet-keys-suite keys)) (packet-keys-key keys)
                                             (packet-nonce (packet-keys-iv keys) pn) header payload))
  (define pkt (bytes-append header ct))
  (define mask (header-mask crypto keys pkt pn-offset))
  (define first (bytes-ref pkt 0))
  (bytes-set! pkt 0 (bitwise-xor first (bitwise-and (bytes-ref mask 0) (protected-bits first))))
  (for ([i (in-range pn-len)])
    (define j (+ pn-offset i))
    (bytes-set! pkt j (bitwise-xor (bytes-ref pkt j) (bytes-ref mask (add1 i)))))
  pkt)

;; The packet from `start` to `end` in bs, its packet number at pn-offset (from parse-packet).
;; Returns (values first-byte pn-length truncated-pn) with header protection removed, or
;; (values #f #f #f) for a packet too short to sample, which is discarded (§5.4.2). bs is not changed.
;; The caller decodes the packet number (decode-packet-number) and, for a short header, picks the
;; keys by the Key Phase bit, then calls open-payload.
(define (unprotect-header crypto keys bs start pn-offset end)
  (cond
    [(< (- end pn-offset) 20) (values #f #f #f)]
    [else
     (define mask (header-mask crypto keys bs pn-offset))
     (define first0 (bytes-ref bs start))
     (define first (bitwise-xor first0 (bitwise-and (bytes-ref mask 0) (protected-bits first0))))
     (define pn-len (add1 (bitwise-and first 3)))
     (define truncated
       (for/fold ([v 0]) ([i (in-range pn-len)])
         (bitwise-ior (arithmetic-shift v 8) (bitwise-xor (bytes-ref bs (+ pn-offset i)) (bytes-ref mask (add1 i))))))
     (values first pn-len truncated)]))

;; The frames of that packet, or #f when it fails authentication. first, pn-len: from unprotect-header;
;; pn: the decoded packet number.
(define (open-payload crypto keys bs start pn-offset end first pn-len pn)
  (define header (subbytes bs start (+ pn-offset pn-len)))
  (bytes-set! header 0 first)
  (bytes-copy! header (- pn-offset start) (encode-packet-number pn pn-len))
  ((quic-crypto-aead-open crypto) (cipher-suite-aead (packet-keys-suite keys)) (packet-keys-key keys)
                                  (packet-nonce (packet-keys-iv keys) pn) header
                                  (subbytes bs (+ pn-offset pn-len) end)))

;; ---- Retry integrity (RFC 9001 §5.8): AES-128-GCM over the Retry pseudo-packet, empty plaintext

(define RETRY-KEY-V1 (hex "be0c690b9f66575a1d766b54e368c84e"))
(define RETRY-NONCE-V1 (hex "461599d35d632bf2239825bb"))

(define (retry-pseudo-packet odcid body) (bytes-append (bytes (bytes-length odcid)) odcid body))

;; body: the Retry packet without its tag (build-retry); odcid: the Destination Connection ID of the
;; client's Initial that the Retry answers
(define (retry-integrity-tag crypto odcid body)
  ((quic-crypto-aead-seal crypto) 'aes-128-gcm RETRY-KEY-V1 RETRY-NONCE-V1 (retry-pseudo-packet odcid body) #""))

;; r: a retry from parse-packet on bs
(define (retry-integrity-ok? crypto odcid bs r)
  (equal? #"" ((quic-crypto-aead-open crypto) 'aes-128-gcm RETRY-KEY-V1 RETRY-NONCE-V1
                                              (retry-pseudo-packet odcid (subbytes bs (retry-start r) (retry-body-end r)))
                                              (retry-tag r))))

;; ---- a server's tokens (RFC 9000 §8.1.3, §8.1.4): its own format, so it only has to be opaque and
;; unforgeable. AES-128-GCM under the server's token key with a random 12-byte nonce (keep a key for
;; well under 2^32 tokens); aad binds the token to what the server checks on use, such as the
;; client's address. Token: nonce || ciphertext || tag.

(define TOKEN-KEY-LENGTH 16)

(define (seal-token crypto key aad plaintext)
  (define nonce ((quic-crypto-random-bytes crypto) 12))
  (bytes-append nonce ((quic-crypto-aead-seal crypto) 'aes-128-gcm key nonce aad plaintext)))

;; the plaintext, or #f for a token this key did not seal with this aad
(define (open-token crypto key aad token)
  (and (>= (bytes-length token) 28)
       ((quic-crypto-aead-open crypto) 'aes-128-gcm key (subbytes token 0 12) aad (subbytes token 12))))

;; RFC 9000 §10.3.2: a function of a static key and the connection ID, so a server that lost its
;; state can still send it; HMAC-SHA256 (HKDF-Extract with the key as salt), first 16 bytes
(define (stateless-reset-token crypto static-key cid)
  (subbytes ((quic-crypto-hkdf-extract crypto) 'sha256 static-key cid) 0 16))

;; equal lengths compared without a data-dependent exit (RFC 9000 §10.3.1 for reset tokens)
(define (bytes=?/constant-time a b)
  (and (= (bytes-length a) (bytes-length b))
       (zero? (for/fold ([d 0]) ([x (in-bytes a)] [y (in-bytes b)]) (bitwise-ior d (bitwise-xor x y))))))
