#lang racket/base

;; Unit tests for openssl/private/tls/codec: round trips for every message
;; and extension, failure reporting on malformed input, handshake framing,
;; and the RFC 8448 §3 ClientHello / ServerHello as wire-format known answers.

(require rackunit
         openssl/private/tls/codec)

(define (hex->bytes s)
  (define clean (regexp-replace* #rx"[^0-9a-fA-F]" s ""))
  (apply bytes (for/list ([i (in-range 0 (string-length clean) 2)])
                 (string->number (substring clean i (+ i 2)) 16))))

;; the alert a tls-failure names, or 'no-failure
(define-syntax-rule (failure-of expr)
  (with-handlers ([tls-failure? tls-failure-alert]) expr 'no-failure))

;; ---- byte helpers ----
(check-equal? (u16 #x0304) (bytes 3 4))
(check-equal? (u24 #x010203) (bytes 1 2 3))
(check-equal? (u32 #x01020304) (bytes 1 2 3 4))
(check-equal? (u64 258) (bytes 0 0 0 0 0 0 1 2))
(check-equal? (vec 1 #"ab") (bytes 2 97 98))
(check-equal? (vec 2 #"ab") (bytes 0 2 97 98))
(check-equal? (vec 3 #"") (bytes 0 0 0))
;; a value that does not fit its length field is a TLS failure (internal_error)
(check-exn (lambda (e) (and (tls-failure? e) (= (tls-failure-alert e) ALERT-INTERNAL-ERROR)))
           (lambda () (vec 1 (make-bytes 256 0))))
(check-equal? (be->int (bytes 1 2 3)) #x010203)
(check-equal? (be->int (bytes 1 2 3) 1) #x0203)

;; ---- cursor ----
(let ([c (open-cursor (bytes 0 5 104 101 108 108 111 33) "t")])
  (check-equal? (read-vec c 2) #"hello")
  (check-equal? (failure-of (read-u16 c)) ALERT-DECODE-ERROR)   ; one byte left
  (check-equal? (read-u8 c) 33)
  (check-true (cursor-done? c)))
(check-equal? (failure-of (let ([c (open-cursor (bytes 1 2) "t")]) (read-u8 c) (expect-end c)))
              ALERT-DECODE-ERROR)
(check-equal? (let ([c (open-cursor (bytes 0 4 0 1 0 2) "t")]) (read-u16-list (read-sub c 2 "l")))
              '(1 2))
(check-equal? (failure-of (let ([c (open-cursor (bytes 0 3 0 1 0) "t")]) (read-u16-list (read-sub c 2 "l"))))
              ALERT-DECODE-ERROR)

;; ---- handshake framing ----
(define m1 (encode-handshake HS-FINISHED #"abc"))
(define m2 (encode-handshake HS-KEY-UPDATE (bytes 1)))
(check-equal? m1 (bytes 20 0 0 3 97 98 99))
(check-equal? (handshake-type m1) HS-FINISHED)
(check-equal? (handshake-body m1) #"abc")
(let*-values ([(both) (bytes-append m1 m2)]
              [(a end1) (next-handshake-message both)]
              [(b end2) (next-handshake-message both end1)]
              [(c end3) (next-handshake-message both end2)])
  (check-equal? a m1) (check-equal? end1 7)
  (check-equal? b m2) (check-equal? end2 12)
  (check-false c) (check-equal? end3 12))
(let-values ([(m end) (next-handshake-message (subbytes m1 0 5))]) (check-false m) (check-equal? end 0))
(let-values ([(m end) (next-handshake-message (bytes 20 0))]) (check-false m) (check-equal? end 0))
(check-equal? (failure-of (next-handshake-message (bytes-append (u8 11) (u24 (add1 HANDSHAKE-MAX-LENGTH)))))
              ALERT-DECODE-ERROR)
(let-values ([(m end) (next-handshake-message (bytes-append (u8 11) (u24 HANDSHAKE-MAX-LENGTH)))])
  (check-false m))
(let-values ([(m end) (next-handshake-message m1 #:limit 3)]) (check-equal? m m1))
(check-equal? (failure-of (next-handshake-message (subbytes m1 0 4) #:limit 2)) ALERT-DECODE-ERROR)
(let-values ([(m end) (next-handshake-message (bytes 11 255 255 255) #:limit +inf.0)]) (check-false m))

;; ---- extensions ----
(define exts (list (make-ext-supported-versions/client (list VERSION-TLS13 VERSION-TLS12))
                   (make-ext-supported-groups (list GROUP-X25519 GROUP-P256))
                   (make-ext-server-name "example.com")
                   (make-ext-alpn (list #"h2" #"http/1.1"))
                   (make-ext-empty EXT-EXTENDED-MASTER-SECRET)))
(define enc-exts (encode-extensions exts))
(define dec-exts (decode-extensions (open-cursor enc-exts "x" 2) "x"))
(check-equal? dec-exts exts)
(check-equal? (parse-supported-versions/client (find-ext dec-exts EXT-SUPPORTED-VERSIONS)) '(#x0304 #x0303))
(check-equal? (parse-supported-groups (find-ext dec-exts EXT-SUPPORTED-GROUPS)) '(#x1d #x17))
(check-equal? (parse-server-name (find-ext dec-exts EXT-SERVER-NAME)) "example.com")
(check-equal? (parse-alpn-list (find-ext dec-exts EXT-ALPN)) (list #"h2" #"http/1.1"))
(check-true (has-ext? dec-exts EXT-EXTENDED-MASTER-SECRET))
(check-false (has-ext? dec-exts EXT-COOKIE))
(check-false (find-ext dec-exts EXT-COOKIE))
(check-equal? (find-ext dec-exts EXT-EXTENDED-MASTER-SECRET) #"")
;; duplicates and truncation
(define dup (bytes-append (encode-ext (make-ext-cookie #"a")) (encode-ext (make-ext-cookie #"b"))))
(check-equal? (failure-of (decode-extensions (open-cursor dup "x") "x")) ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (decode-extensions (open-cursor (bytes 0 44 0 5 97 98) "x") "x")) ALERT-DECODE-ERROR)
(check-equal? (decode-extensions (open-cursor #"" "x") "x") '())

;; typed extension bodies
(check-equal? (parse-server-name (ext-body (make-ext-server-name #"h.example"))) "h.example")
(check-false (parse-server-name (vec 2 (bytes-append (u8 1) (vec 2 #"x")))))   ; no host_name entry
(check-true (parse-status-request (ext-body (make-ext-status-request))))
(check-equal? (parse-certificate-status (ext-body (make-ext-certificate-status #"OCSP"))) #"OCSP")
(check-false (parse-certificate-status (bytes-append (u8 2) (vec 3 #"x"))))
(check-equal? (parse-signature-algorithms (ext-body (make-ext-signature-algorithms (list #x0403 #x0807))))
              '(#x0403 #x0807))
(check-equal? (parse-alpn-selected (ext-body (make-ext-alpn (list #"h2")))) #"h2")
(check-equal? (failure-of (parse-alpn-selected (ext-body (make-ext-alpn (list #"h2" #"x"))))) ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (parse-alpn-list (ext-body (make-ext-alpn (list #""))))) ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (check-ext-empty #"x" "encrypt_then_mac")) ALERT-DECODE-ERROR)
(check-equal? (ext-body (make-ext-session-ticket #"tick")) #"tick")
(let-values ([(ids binders) (parse-pre-shared-key
                             (ext-body (make-ext-pre-shared-key (list (cons #"id1" 7) (cons #"id2" 9))
                                                                (list (make-bytes 32 1) (make-bytes 48 2)))))])
  (check-equal? ids (list (cons #"id1" 7) (cons #"id2" 9)))
  (check-equal? binders (list (make-bytes 32 1) (make-bytes 48 2))))
(check-equal? (failure-of (parse-pre-shared-key (ext-body (make-ext-pre-shared-key '() '()))))
              ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (parse-pre-shared-key (ext-body (make-ext-pre-shared-key (list (cons #"a" 1)) '()))))
              ALERT-ILLEGAL-PARAMETER)
(let* ([binders (list (make-bytes 32 0))]
       [body (ext-body (make-ext-pre-shared-key (list (cons #"ticket" 5)) binders))])
  (check-equal? (psk-binders-length body) (psk-binders-encoded-length binders))
  (check-equal? (psk-binders-length body) 35)
  (check-equal? (encode-psk-binders binders) (subbytes body (- (bytes-length body) 35))))
(check-equal? (client-hello-truncate #"abcdef" 2) #"abcd")
(check-equal? (parse-pre-shared-key-selected (ext-body (make-ext-pre-shared-key-selected 3))) 3)
(check-equal? (parse-supported-versions/server (ext-body (make-ext-supported-versions/server VERSION-TLS13))) #x0304)
(check-equal? (failure-of (parse-supported-versions/server (bytes 3 4 0))) ALERT-DECODE-ERROR)
(check-equal? (parse-cookie (ext-body (make-ext-cookie #"c00kie"))) #"c00kie")
(check-equal? (parse-psk-key-exchange-modes (ext-body (make-ext-psk-key-exchange-modes (list 1 0)))) '(1 0))
(check-equal? (parse-certificate-authorities (ext-body (make-ext-certificate-authorities (list #"ca1" #"ca22"))))
              (list #"ca1" #"ca22"))
(check-equal? (parse-key-share/client (ext-body (make-ext-key-share/client (list (cons GROUP-X25519 (make-bytes 32 1))
                                                                                  (cons GROUP-P256 (make-bytes 65 4))))))
              (list (cons #x1d (make-bytes 32 1)) (cons #x17 (make-bytes 65 4))))
(let-values ([(g k) (parse-key-share/server (ext-body (make-ext-key-share/server GROUP-P384 #"pub")))])
  (check-equal? g GROUP-P384) (check-equal? k #"pub"))
(check-equal? (parse-key-share/hrr (ext-body (make-ext-key-share/hrr GROUP-P521))) GROUP-P521)
(check-equal? (parse-renegotiation-info (ext-body (make-ext-renegotiation-info #"vd"))) #"vd")
(check-equal? (parse-renegotiation-info (ext-body (make-ext-renegotiation-info #""))) #"")

;; ---- ClientHello ----
(define ch (client-hello VERSION-TLS12 (make-bytes 32 7) (make-bytes 32 9) (list #x1301 #xC02B) (bytes 0) exts))
(define ch-raw (encode-client-hello ch))
(check-equal? (handshake-type ch-raw) HS-CLIENT-HELLO)
(check-equal? (decode-client-hello (handshake-body ch-raw)) ch)
;; a legacy ClientHello without an extensions block
(check-equal? (decode-client-hello (bytes-append (u16 #x0303) (make-bytes 32 1) (vec 1 #"") (vec 2 (u16 #xC02F)) (vec 1 (bytes 0))))
              (client-hello #x0303 (make-bytes 32 1) #"" '(#xC02F) (bytes 0) '()))
(check-equal? (failure-of (decode-client-hello (bytes-append (u16 #x0303) (make-bytes 32 1) (vec 1 (make-bytes 33 0))
                                                             (vec 2 (u16 #xC02F)) (vec 1 (bytes 0)))))
              ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (decode-client-hello (bytes-append (u16 #x0303) (make-bytes 32 1) (vec 1 #"")
                                                             (vec 2 (u16 #xC02F)) (vec 1 #""))))
              ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (decode-client-hello (subbytes (handshake-body ch-raw) 0 40))) ALERT-DECODE-ERROR)
(check-equal? (failure-of (decode-client-hello (bytes-append (handshake-body ch-raw) (bytes 0)))) ALERT-DECODE-ERROR)

;; RFC 8448 §3: the client's ClientHello, decoded then re-encoded byte for byte
(define rfc8448-ch
  (hex->bytes
   "01 00 00 c0 03 03 cb 34 ec b1 e7 81 63 ba 1c 38 c6 da cb 19 6a 6d ff a2 1a 8d 99 12 ec 18 a2 ef
    62 83 02 4d ec e7 00 00 06 13 01 13 03 13 02 01 00 00 91 00 00 00 0b 00 09 00 00 06 73 65 72
    76 65 72 ff 01 00 01 00 00 0a 00 14 00 12 00 1d 00 17 00 18 00 19 01 00 01 01 01 02 01 03 01
    04 00 23 00 00 00 33 00 26 00 24 00 1d 00 20 99 38 1d e5 60 e4 bd 43 d2 3d 8e 43 5a 7d ba fe
    b3 c0 6e 51 c1 3c ae 4d 54 13 69 1e 52 9a af 2c 00 2b 00 03 02 03 04 00 0d 00 20 00 1e 04 03
    05 03 06 03 02 03 08 04 08 05 08 06 04 01 05 01 06 01 02 01 04 02 05 02 06 02 02 02 00 2d 00
    02 01 01 00 1c 00 02 40 01"))
(define rfc-ch (decode-client-hello (handshake-body rfc8448-ch)))
(check-equal? (client-hello-version rfc-ch) #x0303)
(check-equal? (client-hello-session-id rfc-ch) #"")
(check-equal? (client-hello-cipher-suites rfc-ch) '(#x1301 #x1303 #x1302))
(check-equal? (client-hello-compression rfc-ch) (bytes 0))
(check-equal? (map ext-type (client-hello-extensions rfc-ch)) '(0 #xff01 10 35 51 43 13 45 28))
(check-equal? (parse-server-name (find-ext (client-hello-extensions rfc-ch) EXT-SERVER-NAME)) "server")
(check-equal? (parse-supported-groups (find-ext (client-hello-extensions rfc-ch) EXT-SUPPORTED-GROUPS))
              '(#x1d #x17 #x18 #x19 #x100 #x101 #x102 #x103 #x104))
(check-equal? (parse-supported-versions/client (find-ext (client-hello-extensions rfc-ch) EXT-SUPPORTED-VERSIONS)) '(#x0304))
(check-equal? (parse-psk-key-exchange-modes (find-ext (client-hello-extensions rfc-ch) EXT-PSK-KEY-EXCHANGE-MODES)) '(1))
(check-equal? (length (parse-signature-algorithms (find-ext (client-hello-extensions rfc-ch) EXT-SIGNATURE-ALGORITHMS))) 15)
(check-equal? (parse-key-share/client (find-ext (client-hello-extensions rfc-ch) EXT-KEY-SHARE))
              (list (cons #x1d (hex->bytes "99 38 1d e5 60 e4 bd 43 d2 3d 8e 43 5a 7d ba fe b3 c0 6e 51 c1 3c ae 4d 54 13 69 1e 52 9a af 2c"))))
(check-equal? (encode-client-hello rfc-ch) rfc8448-ch)

;; ---- ServerHello ----
(define sh (server-hello VERSION-TLS12 (make-bytes 32 3) (make-bytes 32 9) #x1302 0
                         (list (make-ext-supported-versions/server VERSION-TLS13)
                               (make-ext-key-share/server GROUP-X25519 (make-bytes 32 5)))))
(define sh-raw (encode-server-hello sh))
(check-equal? (handshake-type sh-raw) HS-SERVER-HELLO)
(check-equal? (decode-server-hello (handshake-body sh-raw)) sh)
(check-false (server-hello-hrr? sh))
(check-true (server-hello-hrr? (struct-copy server-hello sh [random HRR-RANDOM])))
(check-equal? (decode-server-hello (bytes-append (u16 #x0303) (make-bytes 32 1) (vec 1 #"") (u16 #xC02F) (u8 0)))
              (server-hello #x0303 (make-bytes 32 1) #"" #xC02F 0 '()))
(check-equal? (failure-of (decode-server-hello (bytes-append (u16 #x0303) (make-bytes 32 1) (vec 1 #"") (u16 #xC02F))))
              ALERT-DECODE-ERROR)
(define rfc8448-sh
  (hex->bytes
   "02 00 00 56 03 03 a6 af 06 a4 12 18 60 dc 5e 6e 60 24 9c d3 4c 95 93 0c 8a c5 cb 14 34 da c1
    55 77 2e d3 e2 69 28 00 13 01 00 00 2e 00 33 00 24 00 1d 00 20 c9 82 88 76 11 20 95 fe 66 76
    2b db f7 c6 72 e1 56 d6 cc 25 3b 83 3d f1 dd 69 b1 b0 4e 75 1f 0f 00 2b 00 02 03 04"))
(define rfc-sh (decode-server-hello (handshake-body rfc8448-sh)))
(check-equal? (server-hello-cipher-suite rfc-sh) #x1301)
(check-equal? (parse-supported-versions/server (find-ext (server-hello-extensions rfc-sh) EXT-SUPPORTED-VERSIONS)) #x0304)
(let-values ([(g k) (parse-key-share/server (find-ext (server-hello-extensions rfc-sh) EXT-KEY-SHARE))])
  (check-equal? g #x1d)
  (check-equal? k (hex->bytes "c9 82 88 76 11 20 95 fe 66 76 2b db f7 c6 72 e1 56 d6 cc 25 3b 83 3d f1 dd 69 b1 b0 4e 75 1f 0f")))
(check-equal? (encode-server-hello rfc-sh) rfc8448-sh)

;; ---- EncryptedExtensions ----
(define ee (encrypted-extensions (list (make-ext-alpn (list #"h2")) (make-ext-supported-groups (list GROUP-X25519)))))
(check-equal? (decode-encrypted-extensions (handshake-body (encode-encrypted-extensions ee))) ee)
(check-equal? (decode-encrypted-extensions (handshake-body (encode-encrypted-extensions (encrypted-extensions '()))))
              (encrypted-extensions '()))

;; ---- Certificate ----
(define c13 (certificate13 #"ctx" (list (cert-entry #"leaf-der" (list (make-ext-certificate-status #"ocsp-der")))
                                        (cert-entry #"issuer-der" '()))))
(define c13-raw (encode-certificate13 c13))
(check-equal? (handshake-type c13-raw) HS-CERTIFICATE)
(check-equal? (decode-certificate13 (handshake-body c13-raw)) c13)
(check-equal? (certificate13-ders c13) (list #"leaf-der" #"issuer-der"))
(check-equal? (certificate13-staple c13) #"ocsp-der")
(check-false (certificate13-staple (certificate13 #"" (list (cert-entry #"x" '())))))
(check-false (certificate13-staple (certificate13 #"" '())))
(check-equal? (decode-certificate13 (handshake-body (encode-certificate13 (certificate13 #"" '()))))
              (certificate13 #"" '()))
(define c12 (certificate12 (list #"leaf" #"inter" #"root")))
(check-equal? (decode-certificate12 (handshake-body (encode-certificate12 c12))) c12)
(check-equal? (decode-certificate12 (handshake-body (encode-certificate12 (certificate12 '())))) (certificate12 '()))
(check-equal? (failure-of (decode-certificate12 (bytes 0 0 5 0 0 1))) ALERT-DECODE-ERROR)

;; ---- CertificateVerify, Finished ----
(define cv (certificate-verify SIG-ED25519 (make-bytes 64 6)))
(check-equal? (decode-certificate-verify (handshake-body (encode-certificate-verify cv))) cv)
(check-equal? (failure-of (decode-certificate-verify (bytes 8 7 0 3 1 2))) ALERT-DECODE-ERROR)
(check-equal? (certificate-verify-content 'server (make-bytes 32 1))
              (bytes-append (make-bytes 64 32) #"TLS 1.3, server CertificateVerify" (bytes 0) (make-bytes 32 1)))
(check-equal? (certificate-verify-content 'client (make-bytes 48 2))
              (bytes-append (make-bytes 64 32) #"TLS 1.3, client CertificateVerify" (bytes 0) (make-bytes 48 2)))
(check-equal? (decode-finished (handshake-body (encode-finished (finished (make-bytes 32 4))))) (finished (make-bytes 32 4)))

;; ---- NewSessionTicket ----
(define nst13 (new-session-ticket13 7200 #x01020304 (bytes 0 1) (make-bytes 40 8) '()))
(check-equal? (decode-new-session-ticket13 (handshake-body (encode-new-session-ticket13 nst13))) nst13)
(check-equal? (failure-of (decode-new-session-ticket13 (handshake-body (encode-new-session-ticket13 (struct-copy new-session-ticket13 nst13 [ticket #""])))))
              ALERT-ILLEGAL-PARAMETER)
(define nst12 (new-session-ticket12 7200 (make-bytes 90 1)))
(check-equal? (decode-new-session-ticket12 (handshake-body (encode-new-session-ticket12 nst12))) nst12)

;; ---- KeyUpdate ----
(check-equal? (decode-key-update (handshake-body (encode-key-update (key-update #t)))) (key-update #t))
(check-equal? (decode-key-update (handshake-body (encode-key-update (key-update #f)))) (key-update #f))
(check-equal? (failure-of (decode-key-update (bytes 2))) ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (decode-key-update (bytes 1 0))) ALERT-DECODE-ERROR)

;; ---- CertificateRequest ----
(define cr13 (certificate-request13 (make-bytes 32 5)
                                    (list (make-ext-signature-algorithms (list #x0403 #x0804))
                                          (make-ext-certificate-authorities (list #"ca")))))
(check-equal? (decode-certificate-request13 (handshake-body (encode-certificate-request13 cr13))) cr13)
(define cr12 (certificate-request12 '(1 64) '(#x0403 #x0401) (list #"ca-a" #"ca-b")))
(check-equal? (decode-certificate-request12 (handshake-body (encode-certificate-request12 cr12))) cr12)
(check-equal? (decode-certificate-request12 (handshake-body (encode-certificate-request12 (certificate-request12 '() '() '()))))
              (certificate-request12 '() '() '()))

;; ---- ServerKeyExchange / ClientKeyExchange ----
(define ecp (ecdhe-params GROUP-X25519 (make-bytes 32 2)))
(define ske-raw (encode-server-key-exchange ecp SIG-RSA-PSS-RSAE-SHA256 (make-bytes 256 3)))
(define ske (decode-server-key-exchange (handshake-body ske-raw) 'ecdhe))
(check-equal? (server-key-exchange-params ske) ecp)
(check-equal? (server-key-exchange-params-raw ske) (encode-kx-params ecp))
(check-equal? (server-key-exchange-params-raw ske) (bytes-append (bytes 3 0 #x1d 32) (make-bytes 32 2)))
(check-equal? (server-key-exchange-scheme ske) #x0804)
(check-equal? (server-key-exchange-signature ske) (make-bytes 256 3))
(check-equal? (failure-of (decode-server-key-exchange (bytes-append (bytes 1 0 #x1d 1 0) (u16 #x0804) (vec 2 #"s")) 'ecdhe))
              ALERT-ILLEGAL-PARAMETER)
(define dhp (dhe-params (make-bytes 256 255) (bytes 2) (make-bytes 256 1)))
(define ske2 (decode-server-key-exchange (handshake-body (encode-server-key-exchange dhp #x0401 #"sig")) 'dhe))
(check-equal? (server-key-exchange-params ske2) dhp)
(check-equal? (server-key-exchange-params-raw ske2) (encode-kx-params dhp))
(check-equal? (server-key-exchange-signed-content (make-bytes 32 1) (make-bytes 32 2) #"params")
              (bytes-append (make-bytes 32 1) (make-bytes 32 2) #"params"))
(check-equal? (encode-client-key-exchange (client-key-exchange #"pub") 'ecdhe) (bytes 16 0 0 4 3 112 117 98))
(check-equal? (encode-client-key-exchange (client-key-exchange #"pub") 'dhe) (bytes 16 0 0 5 0 3 112 117 98))
(check-equal? (decode-client-key-exchange (bytes 3 112 117 98) 'ecdhe) (client-key-exchange #"pub"))
(check-equal? (decode-client-key-exchange (bytes 0 3 112 117 98) 'dhe) (client-key-exchange #"pub"))
(check-equal? (failure-of (decode-client-key-exchange (bytes 3 112 117 98 0) 'ecdhe)) ALERT-DECODE-ERROR)

;; ---- CertificateStatus, empty messages, message_hash ----
(check-equal? (decode-certificate-status (handshake-body (encode-certificate-status (certificate-status #"ocsp"))))
              (certificate-status #"ocsp"))
(check-equal? (failure-of (decode-certificate-status (bytes-append (bytes 2) (vec 3 #"x")))) ALERT-ILLEGAL-PARAMETER)
(check-equal? (encode-server-hello-done) (bytes 14 0 0 0))
(check-equal? (encode-hello-request) (bytes 0 0 0 0))
(check-equal? (failure-of (check-empty-body #"" "ServerHelloDone")) 'no-failure)
(check-equal? (failure-of (check-empty-body #"x" "ServerHelloDone")) ALERT-DECODE-ERROR)
(check-equal? (encode-message-hash (make-bytes 32 1)) (bytes-append (bytes 254 0 0 32) (make-bytes 32 1)))

;; ---- alerts ----
(check-equal? (encode-alert ALERT-LEVEL-FATAL ALERT-HANDSHAKE-FAILURE) (bytes 2 40))
(let-values ([(level desc) (decode-alert (bytes 1 0))])
  (check-equal? level 1) (check-equal? desc 0))
(check-equal? (failure-of (decode-alert (bytes 2))) ALERT-DECODE-ERROR)
(check-equal? (alert-name 120) "no_application_protocol")
(check-equal? (alert-name 1) "unknown")
