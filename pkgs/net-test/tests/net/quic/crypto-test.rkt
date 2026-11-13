#lang racket/base
;; net/quic crypto: packet protection util (crypto/util/protection.rkt) on the rktcrypto component.
;; RFC 9001 appendix A (A.1 keys, A.2 client Initial, A.3 server Initial, A.4 Retry, A.5 ChaCha20
;; short header) protected and unprotected through the util with headers built by wire/util; the
;; vectors were extracted from the RFC text by script (as in racket/src/crypto/tests/
;; test-quic-rfc9001.rkt), not typed in. Then round trips for every suite, tampering, key update,
;; tokens and stateless reset tokens.

(require rackunit
         net/quic/wire/util/packet
         net/quic/crypto/util/interface
         net/quic/crypto/util/protection
         net/quic/crypto/component/rktcrypto)

(define (hex s)
  (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))))

(define crypto (make-rktcrypto-quic-crypto))
(define cid (hex "8394c8f03e515708"))

(define client-crypto
  (hex (string-append
   "060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47f06a2b69484c000004130113"
   "02010000c000000010000e00000b6578616d706c652e636f6dff01000100000a00080006001d00170018001000070005"
   "04616c706e000500050100000000003300260024001d00209370b2c9caa47fbabaf4559fedba753de171fa71f50f1ce1"
   "5d43e994ec74d748002b0003020304000d0010000e0403050306030203080408050806002d00020101001c0002400100"
   "3900320408ffffffffffffffff05048000ffff07048000ffff0801100104800075300901100f088394c8f03e51570806"
   "048000ffff")))
(define client-packet
  (hex (string-append
   "c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11d242b123dc9bd8bab936b47d92ec356c"
   "0bab7df5976d27cd449f63300099f3991c260ec4c60d17b31f8429157bb35a1282a643a8d2262cad67500cadb8e7378c"
   "8eb7539ec4d4905fed1bee1fc8aafba17c750e2c7ace01e6005f80fcb7df621230c83711b39343fa028cea7f7fb5ff89"
   "eac2308249a02252155e2347b63d58c5457afd84d05dfffdb20392844ae812154682e9cf012f9021a6f0be17ddd0c208"
   "4dce25ff9b06cde535d0f920a2db1bf362c23e596d11a4f5a6cf3948838a3aec4e15daf8500a6ef69ec4e3feb6b1d98e"
   "610ac8b7ec3faf6ad760b7bad1db4ba3485e8a94dc250ae3fdb41ed15fb6a8e5eba0fc3dd60bc8e30c5c4287e53805db"
   "059ae0648db2f64264ed5e39be2e20d82df566da8dd5998ccabdae053060ae6c7b4378e846d29f37ed7b4ea9ec5d82e7"
   "961b7f25a9323851f681d582363aa5f89937f5a67258bf63ad6f1a0b1d96dbd4faddfcefc5266ba6611722395c906556"
   "be52afe3f565636ad1b17d508b73d8743eeb524be22b3dcbc2c7468d54119c7468449a13d8e3b95811a198f3491de3e7"
   "fe942b330407abf82a4ed7c1b311663ac69890f4157015853d91e923037c227a33cdd5ec281ca3f79c44546b9d90ca00"
   "f064c99e3dd97911d39fe9c5d0b23a229a234cb36186c4819e8b9c5927726632291d6a418211cc2962e20fe47feb3edf"
   "330f2c603a9d48c0fcb5699dbfe5896425c5bac4aee82e57a85aaf4e2513e4f05796b07ba2ee47d80506f8d2c25e50fd"
   "14de71e6c418559302f939b0e1abd576f279c4b2e0feb85c1f28ff18f58891ffef132eef2fa09346aee33c28eb130ff2"
   "8f5b766953334113211996d20011a198e3fc433f9f2541010ae17c1bf202580f6047472fb36857fe843b19f5984009dd"
   "c324044e847a4f4a0ab34f719595de37252d6235365e9b84392b061085349d73203a4a13e96f5432ec0fd4a1ee65accd"
   "d5e3904df54c1da510b0ff20dcc0c77fcb2c0e0eb605cb0504db87632cf3d8b4dae6e705769d1de354270123cb11450e"
   "fc60ac47683d7b8d0f811365565fd98c4c8eb936bcab8d069fc33bd801b03adea2e1fbc5aa463d08ca19896d2bf59a07"
   "1b851e6c239052172f296bfb5e72404790a2181014f3b94a4e97d117b438130368cc39dbb2d198065ae3986547926cd2"
   "162f40a29f0c3c8745c0f50fba3852e566d44575c29d39a03f0cda721984b6f440591f355e12d439ff150aab7613499d"
   "bd49adabc8676eef023b15b65bfc5ca06948109f23f350db82123535eb8a7433bdabcb909271a6ecbcb58b936a88cd4e"
   "8f2e6ff5800175f113253d8fa9ca8885c2f552e657dc603f252e1a8e308f76f0be79e2fb8f5d5fbbe2e30ecadd220723"
   "c8c0aea8078cdfcb3868263ff8f0940054da48781893a7e49ad5aff4af300cd804a6b6279ab3ff3afb64491c85194aab"
   "760d58a606654f9f4400e8b38591356fbf6425aca26dc85244259ff2b19c41b9f96f3ca9ec1dde434da7d2d392b905dd"
   "f3d1f9af93d1af5950bd493f5aa731b4056df31bd267b6b90a079831aaf579be0a39013137aac6d404f518cfd4684064"
   "7e78bfe706ca4cf5e9c5453e9f7cfd2b8b4c8d169a44e55c88d4a9a7f9474241e221af44860018ab0856972e194cd934")))
(define server-payload
  (hex (string-append
   "02000000000600405a020000560303eefce7f7b37ba1d1632e96677825ddf73988cfc79825df566dc5430b9a045a1200"
   "130100002e00330024001d00209d3c940d89690b84d08a60993c144eca684d1081287c834d5311bcf32bb9da1a002b00"
   "020304")))
(define server-packet
  (hex (string-append
   "cf000000010008f067a5502a4262b5004075c0d95a482cd0991cd25b0aac406a5816b6394100f37a1c69797554780bb3"
   "8cc5a99f5ede4cf73c3ec2493a1839b3dbcba3f6ea46c5b7684df3548e7ddeb9c3bf9c73cc3f3bded74b562bfb19fb84"
   "022f8ef4cdd93795d77d06edbb7aaf2f58891850abbdca3d20398c276456cbc42158407dd074ee")))
(define retry-packet
  (hex (string-append
   "ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba")))

;; parse the one packet of bs, remove its protection with keys; (values first pn payload) or #f
(define (unprotect bs keys largest-pn #:short-dcid-length [dl 0])
  (define-values (h next) (parse-packet bs 0 (bytes-length bs) #:short-dcid-length dl))
  (define-values (pn-offset end)
    (if (long-header? h) (values (long-header-pn-offset h) (long-header-end h))
        (values (short-header-pn-offset h) (short-header-end h))))
  (define-values (first pn-len truncated) (unprotect-header crypto keys bs 0 pn-offset end))
  (and first
       (let* ([pn (decode-packet-number largest-pn truncated (* 8 pn-len))]
              [payload (open-payload crypto keys bs 0 pn-offset end first pn-len pn)])
         (and payload (list first pn payload)))))

(test-case "A.1: Initial keys"
  (define-values (c s) (initial-keys crypto cid))
  (check-equal? (packet-keys-secret c) (hex "c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea"))
  (check-equal? (packet-keys-key c) (hex "1f369613dd76d5467730efcbe3b1a22d"))
  (check-equal? (packet-keys-iv c) (hex "fa044b2f42a3fd3b46fb255c"))
  (check-equal? (packet-keys-hp c) (hex "9f50449e04a0e810283a1e9933adedd2"))
  (check-equal? (packet-keys-secret s) (hex "3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b"))
  (check-equal? (packet-keys-key s) (hex "cf3a5331653c364c88f0f379b6067e37"))
  (check-equal? (packet-keys-iv s) (hex "0ac1493ca1905853b0bba03e"))
  (check-equal? (packet-keys-hp s) (hex "c206b8d9b9f0f37644430b490eeaa314"))
  (check-eq? (packet-keys-suite c) TLS_AES_128_GCM_SHA256))

(test-case "A.2: client Initial, protected and unprotected"
  (define-values (c s) (initial-keys crypto cid))
  (define payload (bytes-append client-crypto (make-bytes (- 1162 (bytes-length client-crypto)) 0)))
  (define-values (header pn-offset) (build-long-header 'initial cid #"" 2 4 (+ 1162 16)))
  (check-equal? header (hex "c300000001088394c8f03e5157080000449e00000002"))
  (check-equal? (protect-packet crypto c header pn-offset 2 payload) client-packet)
  ;; the server derives the client's keys from the same DCID
  (define-values (c2 s2) (initial-keys crypto cid))
  (check-equal? (unprotect client-packet c2 -1) (list #xc3 2 payload))
  (check-false (unprotect client-packet s2 -1) "server keys do not open the client's packet"))

(test-case "A.3: server Initial, protected and unprotected"
  (define-values (c s) (initial-keys crypto cid))
  (define-values (header pn-offset) (build-long-header 'initial #"" (hex "f067a5502a4262b5") 1 2 (+ (bytes-length server-payload) 16)))
  (check-equal? header (hex "c1000000010008f067a5502a4262b50040750001"))
  (check-equal? (protect-packet crypto s header pn-offset 1 server-payload) server-packet)
  (check-equal? (unprotect server-packet s 0) (list #xc1 1 server-payload)))

(test-case "A.4: Retry integrity tag"
  (define body (build-retry #"" (hex "f067a5502a4262b5") #"token" #:unused #x0f))
  (check-equal? (bytes-append body (retry-integrity-tag crypto cid body)) retry-packet)
  (define-values (r next) (parse-packet retry-packet 0 (bytes-length retry-packet) #:short-dcid-length 0))
  (check-true (retry-integrity-ok? crypto cid retry-packet r))
  (check-false (retry-integrity-ok? crypto (hex "8394c8f03e515709") retry-packet r) "another original DCID")
  (define bad (bytes-copy retry-packet))
  (bytes-set! bad 20 (bitwise-xor (bytes-ref bad 20) 1))   ; a token byte
  (define-values (r2 next2) (parse-packet bad 0 (bytes-length bad) #:short-dcid-length 0))
  (check-false (retry-integrity-ok? crypto cid bad r2) "changed token"))

(test-case "A.5: ChaCha20-Poly1305 short header, key update secret"
  (define secret (hex "9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b"))
  (define k (packet-keys-from-secret crypto TLS_CHACHA20_POLY1305_SHA256 secret))
  (check-equal? (packet-keys-key k) (hex "c6d98ff3441c3fe1b2182094f69caa2ed4b716b65488960a7a984979fb23e1c8"))
  (check-equal? (packet-keys-iv k) (hex "e0459b3474bdd0e44a41c144"))
  (check-equal? (packet-keys-hp k) (hex "25a282b9e82f06f21f488917a4fc8f1b73573685608597d0efcb076b0ab7a7a4"))
  (check-equal? (packet-keys-secret (next-generation-keys crypto k))
                (hex "1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9"))
  (check-equal? (packet-nonce (packet-keys-iv k) 654360564) (hex "e0459b3474bdd0e46d417eb0"))
  (define-values (header pn-offset) (build-short-header #"" 654360564 3))
  (check-equal? header (hex "4200bff4"))
  (define pkt (protect-packet crypto k header pn-offset 654360564 (bytes 1)))
  (check-equal? pkt (hex "4cfe4189655e5cd55c41f69080575d7999c25a5bfb"))
  (check-equal? (unprotect pkt k 654360563) (list #x42 654360564 (bytes 1))))

(define suites (list TLS_AES_128_GCM_SHA256 TLS_AES_256_GCM_SHA384 TLS_CHACHA20_POLY1305_SHA256))
(define (random-keys suite) (packet-keys-from-secret crypto suite ((quic-crypto-random-bytes crypto) (cipher-suite-hash-length suite))))

(test-case "round trips: every suite, long and short headers, every packet number length"
  (for* ([suite (in-list suites)] [pn-len (in-range 1 5)] [short? '(#f #t)])
    (define k (random-keys suite))
    (define pn (+ 1000 pn-len))
    (define payload (bytes-append #"\x01" (make-bytes 30 0)))
    (define dcid (hex "0102030405060708"))
    (define-values (header pn-offset)
      (if short?
          (build-short-header dcid pn pn-len #:key-phase 1)
          (build-long-header 'handshake dcid #"\xaa" pn pn-len (+ (bytes-length payload) 16))))
    (define pkt (protect-packet crypto k header pn-offset pn payload))
    (check-equal? (unprotect pkt k (sub1 pn) #:short-dcid-length 8) (list (bytes-ref header 0) pn payload)
                  (format "~a pn-len ~a short ~a" (cipher-suite-id suite) pn-len short?))))

;; RFC 9001 5.4.1: the mask covers the 4 low bits of a long header's first byte and the 5 low bits of
;; a short header's. The appendix A masks all have bit 4 clear, so this is checked against masks
;; computed here, over enough packets that bit 4 is set in some (all clear: probability 2^-64).
(test-case "header protection covers exactly the low 4 (long) or 5 (short) bits of the first byte"
  (define seen-bit4 (make-hasheq))
  (for* ([short? '(#f #t)] [i (in-range 64)])
    (define k (random-keys TLS_AES_128_GCM_SHA256))
    (define-values (header pn-offset)
      (if short?
          (build-short-header #"\x01\x02" 9 2)
          (build-long-header 'handshake #"\x01\x02" #"" 9 2 (+ 20 16))))
    (define pkt (protect-packet crypto k header pn-offset 9 (make-bytes 20 0)))
    (define mask ((quic-crypto-hp-mask crypto) 'aes-128-gcm (packet-keys-hp k) (subbytes pkt (+ pn-offset 4) (+ pn-offset 20))))
    (define bits (if short? #x1f #x0f))
    (check-equal? (bitwise-xor (bytes-ref pkt 0) (bytes-ref header 0)) (bitwise-and (bytes-ref mask 0) bits))
    (check-equal? (bitwise-xor (bytes-ref pkt pn-offset) (bytes-ref header pn-offset)) (bytes-ref mask 1))
    (check-equal? (bitwise-xor (bytes-ref pkt (+ pn-offset 1)) (bytes-ref header (+ pn-offset 1))) (bytes-ref mask 2))
    (check-equal? (subbytes pkt 1 pn-offset) (subbytes header 1 pn-offset) "the rest of the header is not masked")
    (when (bitwise-bit-set? (bytes-ref mask 0) 4) (hash-set! seen-bit4 short? #t)))
  (check-equal? (hash-count seen-bit4) 2))

(test-case "tampering, wrong keys and short packets are rejected"
  (define k (random-keys TLS_AES_128_GCM_SHA256))
  (define payload (make-bytes 40 1))
  (define-values (header pn-offset) (build-short-header (hex "0102030405060708") 7 2))
  (define pkt (protect-packet crypto k header pn-offset 7 payload))
  (for ([i (in-range (bytes-length pkt))])
    (define bad (bytes-copy pkt))
    (bytes-set! bad i (bitwise-xor (bytes-ref bad i) #x40))
    ;; flipping the fixed bit makes the packet one to discard before decryption
    (unless (= i 0)
      (check-false (unprotect bad k 6 #:short-dcid-length 8) (format "byte ~a changed" i))))
  (check-false (unprotect pkt (random-keys TLS_AES_128_GCM_SHA256) 6 #:short-dcid-length 8) "other keys")
  (check-false (unprotect pkt (next-generation-keys crypto k) 6 #:short-dcid-length 8) "next key phase")
  ;; fewer than 20 bytes from the packet number on: no sample, discarded
  (define-values (f l t) (unprotect-header crypto k (subbytes pkt 0 (+ pn-offset 19)) 0 pn-offset (+ pn-offset 19)))
  (check-false f)
  (check-exn #rx"too short" (lambda () (protect-packet crypto k header pn-offset 7 (bytes 1))))
  (check-exn #rx"does not end" (lambda () (protect-packet crypto k (bytes-append header #"x") pn-offset 7 payload))))

(test-case "key update keeps the header protection key"
  (define k0 (random-keys TLS_AES_256_GCM_SHA384))
  (define k1 (next-generation-keys crypto k0))
  (define k2 (next-generation-keys crypto k1))
  (check-equal? (packet-keys-hp k1) (packet-keys-hp k0))
  (check-equal? (packet-keys-hp k2) (packet-keys-hp k0))
  (check-not-equal? (packet-keys-key k1) (packet-keys-key k0))
  (check-not-equal? (packet-keys-iv k2) (packet-keys-iv k1))
  (check-equal? (bytes-length (packet-keys-secret k2)) 48)
  (check-equal? (bytes-length (packet-keys-key k2)) 32))

(test-case "suites and AEAD limits (RFC 9001 6.6)"
  (check-eq? (suite-by-id #x1301) TLS_AES_128_GCM_SHA256)
  (check-eq? (suite-by-id #x1302) TLS_AES_256_GCM_SHA384)
  (check-eq? (suite-by-id #x1303) TLS_CHACHA20_POLY1305_SHA256)
  (check-false (suite-by-id #x1304))
  (check-equal? (cipher-suite-confidentiality-limit TLS_AES_128_GCM_SHA256) (expt 2 23))
  (check-equal? (cipher-suite-integrity-limit TLS_AES_128_GCM_SHA256) (expt 2 52))
  (check-equal? (cipher-suite-integrity-limit TLS_CHACHA20_POLY1305_SHA256) (expt 2 36)))

(test-case "tokens"
  (define key ((quic-crypto-random-bytes crypto) TOKEN-KEY-LENGTH))
  (define t1 (seal-token crypto key #"\x7f\x00\x00\x01" #"payload"))
  (define t2 (seal-token crypto key #"\x7f\x00\x00\x01" #"payload"))
  (check-not-equal? t1 t2 "random nonce")
  (check-equal? (open-token crypto key #"\x7f\x00\x00\x01" t1) #"payload")
  (check-false (open-token crypto key #"\x7f\x00\x00\x02" t1) "another address")
  (check-false (open-token crypto ((quic-crypto-random-bytes crypto) TOKEN-KEY-LENGTH) #"\x7f\x00\x00\x01" t1) "another key")
  (check-false (open-token crypto key #"\x7f\x00\x00\x01" (subbytes t1 0 27)) "truncated")
  (define bad (bytes-copy t1))
  (bytes-set! bad 13 (bitwise-xor (bytes-ref bad 13) 1))
  (check-false (open-token crypto key #"\x7f\x00\x00\x01" bad) "changed"))

(test-case "stateless reset tokens and constant-time comparison"
  ;; HMAC-SHA256, RFC 4231 test case 2, first 16 bytes
  (check-equal? (stateless-reset-token crypto #"Jefe" #"what do ya want for nothing?")
                (hex "5bdcc146bf60754e6a042426089575c7"))
  (define key ((quic-crypto-random-bytes crypto) 32))
  (check-equal? (stateless-reset-token crypto key #"\x01\x02") (stateless-reset-token crypto key #"\x01\x02"))
  (check-not-equal? (stateless-reset-token crypto key #"\x01\x02") (stateless-reset-token crypto key #"\x01\x03"))
  (check-true (bytes=?/constant-time #"abc" #"abc"))
  (check-false (bytes=?/constant-time #"abc" #"abd"))
  (check-false (bytes=?/constant-time #"abc" #"ab"))
  (check-true (bytes=?/constant-time #"" #"")))
