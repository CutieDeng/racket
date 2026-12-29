#lang racket/base
;; RFC 9001 Appendix A: QUIC packet protection, byte-exact. Covers the pieces a
;; QUIC stack takes from rktcrypto: HKDF-Extract and HKDF-Expand-Label for the
;; Initial secrets and the "quic key/iv/hp/ku" keys (A.1), AEAD payload
;; protection plus header protection with rktcrypto_quic_hp_mask for AES-128-GCM
;; long headers (A.2 client Initial, A.3 server Initial), the Retry integrity tag
;; (A.4, RFC 9001 5.8), and ChaCha20-Poly1305 with a short header (A.5).
;; The vectors were extracted from the RFC text by script, not typed in.
(require racket/format
         (only-in "../../../collects/openssl/private/rktcrypto-ffi.rkt"
                  rktcrypto-available? tls13-extract expand-label aead-seal quic-hp-mask
                  SHA256 AEAD-AES128-GCM AEAD-CHACHA20-POLY1305))

(define (hx s) (list->bytes (for/list ([i (in-range 0 (string-length s) 2)])
                              (string->number (substring s i (+ i 2)) 16))))
(define (bytes->hex b) (apply string-append (for/list ([x (in-bytes b)])
                          (~r x #:base 16 #:min-width 2 #:pad-string "0"))))
(define fails 0)
(define (chk name got want)
  (define ok (equal? got (if (string? want) (hx want) want)))
  (printf "  ~a ~a\n" (if ok "ok:" "FAIL:") name)
  (unless ok
    (set! fails (add1 fails))
    (printf "      got  ~a\n      want ~a\n" (if (bytes? got) (bytes->hex got) got)
            (if (bytes? want) (bytes->hex want) want))))

(define (xor-bytes a b) (apply bytes (for/list ([x (in-bytes a)] [y (in-bytes b)]) (bitwise-xor x y))))
;; nonce = iv XOR packet number (left-padded to the iv length), RFC 9001 5.3
(define (packet-nonce iv pn)
  (define n (bytes-length iv))
  (xor-bytes iv (list->bytes (for/list ([i (in-range n)])
                               (bitwise-and (arithmetic-shift pn (* -8 (- n 1 i))) #xff)))))

;; Protect one packet: header (with the packet number field unprotected, pn-len
;; bytes at the end), payload; returns header-protected header || ciphertext.
(define (protect aead key iv hp header pn pn-len payload long?)
  (define ct (aead-seal aead key (packet-nonce iv pn) header payload))
  (define pn-off (- (bytes-length header) pn-len))
  (define sample (subbytes ct (- 4 pn-len) (+ (- 4 pn-len) 16)))
  (define mask (quic-hp-mask aead hp sample))
  (define h (bytes-copy header))
  (bytes-set! h 0 (bitwise-xor (bytes-ref h 0) (bitwise-and (bytes-ref mask 0) (if long? #x0f #x1f))))
  (for ([i (in-range pn-len)])
    (bytes-set! h (+ pn-off i) (bitwise-xor (bytes-ref h (+ pn-off i)) (bytes-ref mask (add1 i)))))
  (values (bytes-append h ct) sample mask))

(cond
  [(not rktcrypto-available?) (printf "rfc9001: SKIP (librktcrypto not available)\n")]
  [else
   (printf "RFC 9001 Appendix A, QUIC packet protection (byte-exact):\n")

   ;; ---- A.1 keys
   (define initial-salt (hx "38762cf7f55934b34d179ae6a4c80cadccbb7f0a"))
   (define cid (hx "8394c8f03e515708"))
   (define initial (tls13-extract SHA256 initial-salt cid))
   (chk "A.1 initial_secret" initial "7db5df06e7a69e432496adedb00851923595221596ae2ae9fb8115c1e9ed0a44")
   (define (keys secret key-len)
     (values (expand-label SHA256 secret #"quic key" #"" key-len)
             (expand-label SHA256 secret #"quic iv" #"" 12)
             (expand-label SHA256 secret #"quic hp" #"" key-len)))
   (define c-secret (expand-label SHA256 initial #"client in" #"" 32))
   (chk "A.1 client_initial_secret" c-secret "c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea")
   (define-values (c-key c-iv c-hp) (keys c-secret 16))
   (chk "A.1 client key" c-key "1f369613dd76d5467730efcbe3b1a22d")
   (chk "A.1 client iv" c-iv "fa044b2f42a3fd3b46fb255c")
   (chk "A.1 client hp" c-hp "9f50449e04a0e810283a1e9933adedd2")
   (define s-secret (expand-label SHA256 initial #"server in" #"" 32))
   (chk "A.1 server_initial_secret" s-secret "3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b")
   (define-values (s-key s-iv s-hp) (keys s-secret 16))
   (chk "A.1 server key" s-key "cf3a5331653c364c88f0f379b6067e37")
   (chk "A.1 server iv" s-iv "0ac1493ca1905853b0bba03e")
   (chk "A.1 server hp" s-hp "c206b8d9b9f0f37644430b490eeaa314")

   ;; ---- A.2 client Initial: CRYPTO frame + PADDING to 1162 bytes, 4-byte packet number 2
(define client-crypto
  (hx (string-append
      "060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47f06a2b69484c000004130113"
      "02010000c000000010000e00000b6578616d706c652e636f6dff01000100000a00080006001d00170018001000070005"
      "04616c706e000500050100000000003300260024001d00209370b2c9caa47fbabaf4559fedba753de171fa71f50f1ce1"
      "5d43e994ec74d748002b0003020304000d0010000e0403050306030203080408050806002d00020101001c0002400100"
      "3900320408ffffffffffffffff05048000ffff07048000ffff0801100104800075300901100f088394c8f03e51570806"
      "048000ffff")))
(define client-packet
  (hx (string-append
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
   (define client-payload (bytes-append client-crypto (make-bytes (- 1162 (bytes-length client-crypto)) 0)))
   (define-values (c-pkt c-sample c-mask)
     (protect AEAD-AES128-GCM c-key c-iv c-hp (hx "c300000001088394c8f03e5157080000449e00000002") 2 4 client-payload #t))
   (chk "A.2 sample" c-sample "d1b1c98dd7689fb8ec11d242b123dc9b")
   (chk "A.2 mask = AES-ECB(hp, sample)[0..4]" c-mask "437b9aec36")
   (chk "A.2 protected header" (subbytes c-pkt 0 22) "c000000001088394c8f03e5157080000449e7b9aec34")
   (chk "A.2 protected packet (1200 bytes)" c-pkt client-packet)

   ;; ---- A.3 server Initial: ACK + CRYPTO, 2-byte packet number 1
(define server-payload
  (hx (string-append
      "02000000000600405a020000560303eefce7f7b37ba1d1632e96677825ddf73988cfc79825df566dc5430b9a045a1200"
      "130100002e00330024001d00209d3c940d89690b84d08a60993c144eca684d1081287c834d5311bcf32bb9da1a002b00"
      "020304")))
(define server-packet
  (hx (string-append
      "cf000000010008f067a5502a4262b5004075c0d95a482cd0991cd25b0aac406a5816b6394100f37a1c69797554780bb3"
      "8cc5a99f5ede4cf73c3ec2493a1839b3dbcba3f6ea46c5b7684df3548e7ddeb9c3bf9c73cc3f3bded74b562bfb19fb84"
      "022f8ef4cdd93795d77d06edbb7aaf2f58891850abbdca3d20398c276456cbc42158407dd074ee")))
   (define-values (s-pkt s-sample s-mask)
     (protect AEAD-AES128-GCM s-key s-iv s-hp (hx "c1000000010008f067a5502a4262b50040750001") 1 2 server-payload #t))
   (chk "A.3 sample" s-sample "2cd0991cd25b0aac406a5816b6394100")
   (chk "A.3 mask" s-mask "2ec0d8356a")
   (chk "A.3 protected header" (subbytes s-pkt 0 20) "cf000000010008f067a5502a4262b5004075c0d9")
   (chk "A.3 protected packet" s-pkt server-packet)

   ;; ---- A.4 Retry: integrity tag = AES-128-GCM(K, N, AAD = pseudo-packet, "") (RFC 9001 5.8)
(define retry-packet
  (hx (string-append
      "ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba")))
   (define retry-key (hx "be0c690b9f66575a1d766b54e368c84e"))
   (define retry-nonce (hx "461599d35d632bf2239825bb"))
   (define retry-body (subbytes retry-packet 0 (- (bytes-length retry-packet) 16)))
   (define pseudo (bytes-append (bytes (bytes-length cid)) cid retry-body))
   (chk "A.4 Retry integrity tag" (aead-seal AEAD-AES128-GCM retry-key retry-nonce pseudo #"")
        (subbytes retry-packet (- (bytes-length retry-packet) 16)))

   ;; ---- A.5 ChaCha20-Poly1305, short header, PING frame, packet number 654360564 sent as 3 bytes
   (define secret (hx "9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b"))
   (define-values (cc-key cc-iv cc-hp) (keys secret 32))
   (chk "A.5 key" cc-key "c6d98ff3441c3fe1b2182094f69caa2ed4b716b65488960a7a984979fb23e1c8")
   (chk "A.5 iv" cc-iv "e0459b3474bdd0e44a41c144")
   (chk "A.5 hp" cc-hp "25a282b9e82f06f21f488917a4fc8f1b73573685608597d0efcb076b0ab7a7a4")
   (chk "A.5 ku" (expand-label SHA256 secret #"quic ku" #"" 32)
        "1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9")
   (chk "A.5 nonce" (packet-nonce cc-iv 654360564) "e0459b3474bdd0e46d417eb0")
   (define-values (cc-pkt cc-sample cc-mask)
     (protect AEAD-CHACHA20-POLY1305 cc-key cc-iv cc-hp (hx "4200bff4") 654360564 3 (bytes 1) #f))
   (chk "A.5 sample" cc-sample "5e5cd55c41f69080575d7999c25a5bfb")
   (chk "A.5 mask = ChaCha20(hp, counter, nonce)[0..4]" cc-mask "aefefe7d03")
   (chk "A.5 protected packet (21 bytes)" cc-pkt "4cfe4189655e5cd55c41f69080575d7999c25a5bfb")

   ;; ---- argument checks
   (chk "AES-128 hp key of 32 bytes is refused" (quic-hp-mask AEAD-AES128-GCM (make-bytes 32) c-sample) #f)
   (chk "ChaCha20 hp key of 16 bytes is refused" (quic-hp-mask AEAD-CHACHA20-POLY1305 (make-bytes 16) c-sample) #f)
   (chk "XChaCha20-Poly1305 (no QUIC suite) is refused" (quic-hp-mask 2 (make-bytes 32) c-sample) #f)

   (printf "rfc9001: ~a failure(s)\n" fails)
   (unless (zero? fails) (exit 1))])
