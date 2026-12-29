#lang racket/base

;; Unit tests for openssl/private/tls/keysched: the TLS 1.3 schedule against
;; the RFC 8448 §3 vectors (handshake stage, master secret, traffic keys),
;; the TLS 1.2 PRF against the published SHA-256 vector, the key block
;; layout, Finished sizes, the transcript and the suite tables.

(require rackunit
         openssl/private/tls/keysched
         openssl/private/tls/codec
         openssl/private/rktcrypto-ffi)

(define (hex->bytes s)
  (define clean (regexp-replace* #rx"[^0-9a-fA-F]" s ""))
  (apply bytes (for/list ([i (in-range 0 (string-length clean) 2)])
                 (string->number (substring clean i (+ i 2)) 16))))

;; ---- suites ----
(check-equal? (suite13-hash (suite13-ref #x1302)) SHA384)
(check-equal? (suite13-key-len (suite13-ref #x1303)) 32)
(check-false (suite13-ref #xC02F))
(check-equal? (suite12-kx (suite12-ref #x009E)) 'dhe)
(check-equal? (suite12-cipher (suite12-ref #xC013)) 'aes-cbc)
(check-equal? (suite12-mac (suite12-ref #xC013)) SHA1)
(check-equal? (suite12-prf (suite12-ref #xC013)) SHA256)
(check-equal? (suite12-prf (suite12-ref #xC030)) SHA384)
(check-false (suite12-ref #x1301))
(check-equal? (length SUITES12) 21)
(check-true (and (andmap suite12-ref SUITES12) #t))
(check-equal? (suite12-fixed-iv-len (suite12-ref #xC02F)) 4)
(check-equal? (suite12-fixed-iv-len (suite12-ref #xCCA8)) 12)
(check-equal? (suite12-fixed-iv-len (suite12-ref #xC027)) 0)
(check-true (suite12-servable? (suite12-ref #xC02B) 'ed25519))
(check-false (suite12-servable? (suite12-ref #xC02B) 'rsa))
(check-true (suite12-servable? (suite12-ref #xC02F) 'rsa))
(check-false (suite12-servable? (suite12-ref #xC02F) 'p256))

;; ---- transcript ----
(define t0 (make-transcript SHA256))
(define t1 (transcript-add (transcript-add t0 #"ab") #"cd"))
(check-equal? (transcript-data t1) #"abcd")
(check-equal? (transcript-hash t1) (digest SHA256 #"abcd"))
(check-equal? (transcript-data t0) #"")                            ; the old value is unchanged
(check-equal? (transcript-hash (transcript-with-alg t1 SHA384)) (digest SHA384 #"abcd"))
(check-equal? (transcript-data (transcript-collapse t1 SHA256))
              (bytes-append (bytes 254 0 0 32) (digest SHA256 #"abcd")))
(check-equal? (transcript-alg (transcript-collapse t1 SHA384)) SHA384)

;; ---- RFC 8448 §3: simple 1-RTT handshake ----
(define rfc-ch
  (hex->bytes
   "01 00 00 c0 03 03 cb 34 ec b1 e7 81 63 ba 1c 38 c6 da cb 19 6a 6d ff a2 1a 8d 99 12 ec 18 a2 ef
    62 83 02 4d ec e7 00 00 06 13 01 13 03 13 02 01 00 00 91 00 00 00 0b 00 09 00 00 06 73 65 72
    76 65 72 ff 01 00 01 00 00 0a 00 14 00 12 00 1d 00 17 00 18 00 19 01 00 01 01 01 02 01 03 01
    04 00 23 00 00 00 33 00 26 00 24 00 1d 00 20 99 38 1d e5 60 e4 bd 43 d2 3d 8e 43 5a 7d ba fe
    b3 c0 6e 51 c1 3c ae 4d 54 13 69 1e 52 9a af 2c 00 2b 00 03 02 03 04 00 0d 00 20 00 1e 04 03
    05 03 06 03 02 03 08 04 08 05 08 06 04 01 05 01 06 01 02 01 04 02 05 02 06 02 02 02 00 2d 00
    02 01 01 00 1c 00 02 40 01"))
(define rfc-sh
  (hex->bytes
   "02 00 00 56 03 03 a6 af 06 a4 12 18 60 dc 5e 6e 60 24 9c d3 4c 95 93 0c 8a c5 cb 14 34 da c1
    55 77 2e d3 e2 69 28 00 13 01 00 00 2e 00 33 00 24 00 1d 00 20 c9 82 88 76 11 20 95 fe 66 76
    2b db f7 c6 72 e1 56 d6 cc 25 3b 83 3d f1 dd 69 b1 b0 4e 75 1f 0f 00 2b 00 02 03 04"))
(define rfc-shared (hex->bytes "8b d4 05 4f b5 5b 9d 63 fd fb ac f9 f0 4b 9f 0d 35 e6 d6 3f 53 75 63 ef d4 62 72 90 0f 89 49 2d"))
(define th-sh (transcript-hash (transcript-add (transcript-add (make-transcript SHA256) rfc-ch) rfc-sh)))
(define k (ks13-handshake SHA256 rfc-shared #f th-sh))
(check-equal? (ks13-early k)
              (hex->bytes "33 ad 0a 1c 60 7e c0 3b 09 e6 cd 98 93 68 0c e2 10 ad f3 00 aa 1f 26 60 e1 b2 2e 10 f1 70 f9 2a"))
(check-equal? (ks13-hs-secret k)
              (hex->bytes "1d c8 26 e9 36 06 aa 6f dc 0a ad c1 2f 74 1b 01 04 6a a6 b9 9f 69 1e d2 21 a9 f0 ca 04 3f be ac"))
(check-equal? (ks13-c-hs k)
              (hex->bytes "b3 ed db 12 6e 06 7f 35 a7 80 b3 ab f4 5e 2d 8f 3b 1a 95 07 38 f5 2e 96 00 74 6a 0e 27 a5 5a 21"))
(check-equal? (ks13-s-hs k)
              (hex->bytes "b6 7b 7d 69 0c c1 6c 4e 75 e5 42 13 cb 2d 37 b4 e9 c9 12 bc de d9 10 5d 42 be fd 59 d3 91 ad 38"))
(check-false (ks13-master k))
(let-values ([(key iv) (ks13-traffic-keys (suite13-ref #x1301) (ks13-s-hs k))])
  (check-equal? key (hex->bytes "3f ce 51 60 09 c2 17 27 d0 f2 e4 e8 6e e4 03 bc"))
  (check-equal? iv (hex->bytes "5d 31 3e b2 67 12 76 ee 13 00 0b 30")))
(let-values ([(key iv) (ks13-traffic-keys (suite13-ref #x1301) (ks13-c-hs k))])
  (check-equal? key (hex->bytes "db fa a6 93 d1 76 2c 5b 66 6a f5 d9 50 25 8d 01"))
  (check-equal? iv (hex->bytes "5b d3 c7 1b 83 6e 0b 76 bb 73 26 5f")))
;; the master secret does not depend on the transcript
(define k2 (ks13-application k (make-bytes 32 0)))
(check-equal? (ks13-master k2)
              (hex->bytes "18 df 06 84 3d 13 a0 8b f2 a4 49 84 4c 5f 8a 47 80 01 bc 4d 4c 62 79 84 d5 a4 1d a8 d0 40 29 19"))
(check-equal? (bytes-length (ks13-c-ap k2)) 32)
(check-equal? (bytes-length (ks13-exp-master k2)) 32)
(check-false (ks13-master k))                                       ; the earlier value is unchanged
;; the remaining derivations have the right sizes and are deterministic
(check-equal? (bytes-length (ks13-resumption-master k2 (make-bytes 32 1))) 32)
(check-equal? (bytes-length (ks13-psk SHA384 (make-bytes 48 1) (bytes 0 0))) 48)
(check-equal? (ks13-finished SHA256 (ks13-s-hs k) th-sh) (finished-verify-data SHA256 (ks13-s-hs k) th-sh))
(check-equal? (bytes-length (ks13-binder SHA256 (make-bytes 32 2) th-sh)) 32)
(check-equal? (bytes-length (ks13-next-secret SHA256 (ks13-c-ap k2))) 32)
(check-not-equal? (ks13-next-secret SHA256 (ks13-c-ap k2)) (ks13-c-ap k2))
(check-equal? (bytes-length (ks13-exporter SHA256 (ks13-exp-master k2) #"EXPORTER-Channel-Binding" #"" 32)) 32)
(check-not-equal? (ks13-exporter SHA256 (ks13-exp-master k2) #"EXPORTER-Channel-Binding" #"" 32)
                  (ks13-exporter SHA256 (ks13-exp-master k2) #"EXPORTER-Channel-Binding" #"x" 32))
;; key log lines
(define cr (subbytes rfc-ch 6 38))
(check-equal? (ks13-handshake-keylog k cr)
              (list (string-append "CLIENT_HANDSHAKE_TRAFFIC_SECRET " (hex cr) " b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21")
                    (string-append "SERVER_HANDSHAKE_TRAFFIC_SECRET " (hex cr) " b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38")))
(check-equal? (length (ks13-application-keylog k2 cr)) 3)
(check-equal? (hex (bytes 0 15 255)) "000fff")

;; ---- TLS 1.2 PRF (SHA-256 test vector) ----
(check-equal? (subbytes (prf SHA256 (hex->bytes "9bbe436ba940f017b17652849a71db35") #"test label"
                             (hex->bytes "a0ba9f936cda311827a6f796ffd5198c") 100)
                        0 32)
              (hex->bytes "e3f229ba727be17b8d122620557cd453c2aab21d07c3d495329b52d4e61edb5a"))
(check-equal? (bytes-length (prf SHA384 (make-bytes 48 1) #"l" #"s" 200)) 200)
(check-equal? (prf SHA256 #"k" #"l" #"s" 10) (subbytes (prf SHA256 #"k" #"l" #"s" 64) 0 10))
(check-equal? (bytes-length (master-secret12 SHA256 (make-bytes 32 1) (make-bytes 32 2) (make-bytes 32 3))) 48)
(check-equal? (bytes-length (extended-master-secret12 SHA384 (make-bytes 48 1) (make-bytes 48 2))) 48)
(check-not-equal? (master-secret12 SHA256 (make-bytes 32 1) (make-bytes 32 2) (make-bytes 32 3))
                  (master-secret12 SHA256 (make-bytes 32 1) (make-bytes 32 3) (make-bytes 32 2)))
;; key block layout
(define master (make-bytes 48 7))
(define crnd (make-bytes 32 1))
(define srnd (make-bytes 32 2))
(let ([kb (key-block12 (suite12-ref #xC02F) master crnd srnd)])
  (check-equal? (keys12-client-mac kb) #"")
  (check-equal? (bytes-length (keys12-client-key kb)) 16)
  (check-equal? (bytes-length (keys12-server-key kb)) 16)
  (check-equal? (bytes-length (keys12-client-iv kb)) 4)
  (check-equal? (bytes-length (keys12-server-iv kb)) 4)
  (define raw (prf SHA256 master #"key expansion" (bytes-append srnd crnd) 40))
  (check-equal? (bytes-append (keys12-client-key kb) (keys12-server-key kb) (keys12-client-iv kb) (keys12-server-iv kb)) raw))
(let ([kb (key-block12 (suite12-ref #xC028) master crnd srnd)])
  (check-equal? (bytes-length (keys12-client-mac kb)) 48)
  (check-equal? (bytes-length (keys12-server-mac kb)) 48)
  (check-equal? (bytes-length (keys12-client-key kb)) 32)
  (check-equal? (keys12-client-iv kb) #"")
  (define raw (prf SHA384 master #"key expansion" (bytes-append srnd crnd) 160))
  (check-equal? (bytes-append (keys12-client-mac kb) (keys12-server-mac kb) (keys12-client-key kb) (keys12-server-key kb)) raw))
(let ([kb (key-block12 (suite12-ref #xCCA8) master crnd srnd)])
  (check-equal? (bytes-length (keys12-client-iv kb)) 12))
(check-equal? (bytes-length (verify-data12 SHA256 master 'client (make-bytes 32 0))) 12)
(check-not-equal? (verify-data12 SHA256 master 'client (make-bytes 32 0)) (verify-data12 SHA256 master 'server (make-bytes 32 0)))
(check-equal? (verify-data12 SHA256 master 'client (make-bytes 32 0))
              (prf SHA256 master #"client finished" (make-bytes 32 0) 12))
(check-equal? (keylog-line12 (bytes 1) (bytes 2 3)) "CLIENT_RANDOM 01 0203")
