#lang racket/base
;; Packet protection (RFC 4253 §6, RFC 4344, RFC 5647, OpenSSH PROTOCOL): one `direction` for each
;; way, holding its keys, its position in the key stream and its counts. The sequence number belongs
;; to the caller: it runs on across key changes, or restarts under strict key exchange.
;;
;; Receiving takes two steps, since the length of a packet comes first: `direction-length` reads it
;; from the first bytes (not authenticated yet, so the caller must only bound it), then
;; `direction-open!` checks and decrypts the whole packet.

(require "interface.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide cipher-names mac-names
         cipher-needs-mac?
         cipher-key-length cipher-iv-length mac-key-length
         make-direction plain-direction
         direction-length direction-overhead
         direction-seal! direction-open!
         direction-packets direction-bytes)

;; kind: 'chachapoly | 'gcm | 'ctr; key and iv: lengths
(struct cipher (kind key iv))
(define ciphers
  (hash "chacha20-poly1305@openssh.com" (cipher 'chachapoly 64 0)
        "aes128-gcm@openssh.com" (cipher 'gcm 16 12)
        "aes256-gcm@openssh.com" (cipher 'gcm 32 12)
        "aes128-ctr" (cipher 'ctr 16 16)
        "aes192-ctr" (cipher 'ctr 24 16)
        "aes256-ctr" (cipher 'ctr 32 16)))
;; How a MAC name's tag is computed: kind 'hmac takes `algorithm` as the hash, kind 'umac as the tag's
;; bits (RFC 4418's UMAC-64 and UMAC-128). tag and key are lengths in bytes; they differ for UMAC.
(struct mac (kind algorithm tag key))
(define macs
  (hash "hmac-sha2-256-etm@openssh.com" (mac 'hmac 'sha256 32 32)
        "hmac-sha2-512-etm@openssh.com" (mac 'hmac 'sha512 64 64)
        "umac-64-etm@openssh.com" (mac 'umac 64 8 16)
        "umac-128-etm@openssh.com" (mac 'umac 128 16 16)))

;; in order of preference
(define cipher-names '("chacha20-poly1305@openssh.com" "aes256-gcm@openssh.com" "aes128-gcm@openssh.com"
                       "aes256-ctr" "aes192-ctr" "aes128-ctr"))
(define mac-names '("umac-128-etm@openssh.com" "umac-64-etm@openssh.com"
                    "hmac-sha2-256-etm@openssh.com" "hmac-sha2-512-etm@openssh.com"))

(define (cipher-needs-mac? name) (eq? 'ctr (cipher-kind (hash-ref ciphers name))))
(define (cipher-key-length name) (cipher-key (hash-ref ciphers name)))
(define (cipher-iv-length name) (cipher-iv (hash-ref ciphers name)))
(define (mac-key-length name) (mac-key (hash-ref macs name)))

;; kind: #f before the first key exchange. iv: 'gcm the 12-byte initial nonce, 'ctr the initial counter
;; as a number. used: 'gcm packets, 'ctr blocks under this key. packets, bytes: totals under this key.
(struct direction (crypto kind key iv mac mac-key [used #:mutable] [packets #:mutable] [bytes #:mutable]))

(define (plain-direction crypto) (direction crypto #f #f #f #f #f 0 0 0))
(define (make-direction crypto name key iv mac-name mac-key)
  (define kind (cipher-kind (hash-ref ciphers name)))
  (direction crypto kind key (if (eq? kind 'ctr) (bytes->nat iv) iv)
             (and (eq? kind 'ctr) (hash-ref macs mac-name)) mac-key 0 0 0))

;; bytes on the wire besides the 4 length bytes and the packet_length bytes they announce
(define (direction-overhead d)
  (case (direction-kind d)
    [(#f) 0]
    [(ctr) (mac-tag (direction-mac d))]
    [else 16]))

;; what padding must round up to, and whether the length field counts in it
(define (block-size d) (case (direction-kind d) [(#f chachapoly) 8] [else 16]))
(define (length-counts? d) (not (direction-kind d)))

;; the invocation counter is the last 8 bytes of the nonce and wraps on its own (RFC 5647 §7.1)
(define (gcm-nonce d)
  (define iv (direction-iv d))
  (define n (+ (integer-bytes->integer iv #f #t 4 12) (direction-used d)))
  (bytes-append (subbytes iv 0 4) (u64 (bitwise-and n #xFFFFFFFFFFFFFFFF))))
(define (ctr-block d) (nat->bytes (bitwise-and (+ (direction-iv d) (direction-used d)) (sub1 (expt 2 128))) 16))

(define (count! d used n)
  (set-direction-used! d (+ (direction-used d) used))
  (set-direction-packets! d (add1 (direction-packets d)))
  (set-direction-bytes! d (+ (direction-bytes d) n)))

;; payload -> the packet as sent
(define (direction-seal! d seq payload)
  (define c (direction-crypto d))
  (define block (block-size d))
  (define base (+ 1 (bytes-length payload) (if (length-counts? d) 4 0)))
  (define pad (let ([p (- block (modulo base block))]) (if (< p 4) (+ p block) p)))
  (define body-length (+ 1 (bytes-length payload) pad))
  (define packet (bytes-append (u32 body-length) (bytes pad) payload ((ssh-crypto-random-bytes c) pad)))
  (define end (bytes-length packet))
  (define out
    (case (direction-kind d)
      [(#f) packet]
      [(chachapoly) ((ssh-crypto-chachapoly-seal c) (direction-key d) seq packet)]
      [(gcm)
       (define len (subbytes packet 0 4))
       (bytes-append len ((ssh-crypto-gcm-seal c) (direction-key d) (gcm-nonce d) len packet 4 end))]
      [(ctr)
       (define sealed (bytes-append (subbytes packet 0 4) ((ssh-crypto-ctr-xor c) (direction-key d) (ctr-block d) packet 4 end)))
       (bytes-append sealed (packet-mac d seq sealed))]))
  (count! d (if (eq? 'ctr (direction-kind d)) (quotient body-length 16) 1) end)
  out)

;; Both forms cover the same bytes -- the packet's length field and its ciphertext, this being
;; encrypt-then-MAC -- and bind the sequence number: HMAC by hashing it first, UMAC as its nonce.
(define (packet-mac d seq sealed)
  (define m (direction-mac d))
  (case (mac-kind m)
    [(hmac) ((ssh-crypto-hmac (direction-crypto d)) (mac-algorithm m) (direction-mac-key d)
             (bytes-append (u32 seq) sealed))]
    [(umac) ((ssh-crypto-umac (direction-crypto d)) (mac-algorithm m) (direction-mac-key d)
             (integer->integer-bytes seq 8 #f #t) sealed)]))

;; the packet_length announced by the 4 bytes at start
(define (direction-length d seq bs start)
  (define b (if (eq? 'chachapoly (direction-kind d))
                ((ssh-crypto-chachapoly-length (direction-crypto d)) (direction-key d) seq bs start)
                (subbytes bs start (+ start 4))))
  (integer-bytes->integer b #f #t))

;; the whole packet, from its length field to the end of its tag -> payload. body-length: what
;; direction-length returned
(define (direction-open! d seq bs start body-length)
  (define c (direction-crypto d))
  (define block (block-size d))
  (define body-end (+ start 4 body-length))
  (define end (+ body-end (direction-overhead d)))
  ;; the length is public by now (the peer saw how much was read), and a wrong one fails before use
  (unless (and (>= body-length 5)
               (zero? (modulo (+ body-length (if (length-counts? d) 4 0)) block)))
    (ssh-fail DISCONNECT-PROTOCOL-ERROR "invalid packet length"))
  (define (bad) (ssh-fail DISCONNECT-MAC-ERROR "message authentication failed"))
  (define body
    (case (direction-kind d)
      [(#f) (subbytes bs (+ start 4) body-end)]
      [(chachapoly) (or ((ssh-crypto-chachapoly-open c) (direction-key d) seq bs start end) (bad))]
      [(gcm) (or ((ssh-crypto-gcm-open c) (direction-key d) (gcm-nonce d) (subbytes bs start (+ start 4)) bs (+ start 4) end) (bad))]
      [(ctr)
       (unless ((ssh-crypto-equal? c) (packet-mac d seq (subbytes bs start body-end)) (subbytes bs body-end end)) (bad))
       ((ssh-crypto-ctr-xor c) (direction-key d) (ctr-block d) bs (+ start 4) body-end)]))
  (count! d (if (eq? 'ctr (direction-kind d)) (quotient body-length 16) 1) (+ 4 body-length))
  (define pad (bytes-ref body 0))
  (unless (and (>= pad 4) (<= (+ 1 pad) body-length))
    (ssh-fail DISCONNECT-PROTOCOL-ERROR "invalid packet padding"))
  (subbytes body 1 (- body-length pad)))
