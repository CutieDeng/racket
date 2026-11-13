#lang racket/base
;; net/quic/wire/util: variable-length integers and packet numbers (RFC 9000 appendix A), packet
;; headers (the RFC 9001 appendix A packets), frames (every type round trip, the encoding errors of
;; §19), transport parameters (round trip, the client parameters of the RFC 9001 A.2 ClientHello, the
;; checks of §18.2).
(require rackunit
         racket/list
         net/quic/wire/util/error
         net/quic/wire/util/varint
         net/quic/wire/util/packet
         net/quic/wire/util/frame
         net/quic/wire/util/transport-params)

(define (hx s) (let ([s (regexp-replace* #rx"[^0-9a-fA-F]" s "")])
                 (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16)))))
(define (code-of thunk)
  (with-handlers ([exn:fail:quic? exn:fail:quic-code]) (thunk) 'no-error))

;; ---- variable-length integers (A.1)
(test-case "varint: RFC 9000 A.1 examples"
  (for ([pr (list (cons "c2197c5eff14e88c" 151288809941952652) (cons "9d7f3e7d" 494878333)
                  (cons "7bbd" 15293) (cons "25" 37) (cons "4025" 37))])
    (define c (make-cursor (hx (car pr))))
    (check-equal? (read-varint c) (cdr pr) (car pr))
    (check-true (cursor-done? c)))
  (check-equal? (varint->bytes 151288809941952652) (hx "c2197c5eff14e88c"))
  (check-equal? (varint->bytes 494878333) (hx "9d7f3e7d"))
  (check-equal? (varint->bytes 15293) (hx "7bbd"))
  (check-equal? (varint->bytes 37) (hx "25"))
  (check-equal? (varint->bytes 37 #:length 2) (hx "4025")))

(test-case "varint: lengths, bounds, round trip"
  (check-equal? (map varint-length (list 0 63 64 16383 16384 1073741823 1073741824 MAX-VARINT)) '(1 1 2 2 4 4 8 8))
  (check-exn exn:fail:contract? (λ () (varint->bytes (expt 2 62))))
  (check-exn exn:fail:contract? (λ () (varint->bytes 300 #:length 1)))
  (for ([n (list 0 1 63 64 1000 16383 16384 99999 1073741823 1073741824 (sub1 (expt 2 40)) MAX-VARINT)])
    (check-equal? (read-varint (make-cursor (varint->bytes n))) n))
  (check-equal? (code-of (λ () (read-varint (make-cursor (hx "c2197c"))))) FRAME_ENCODING_ERROR))

;; ---- packet numbers (A.2, A.3)
(test-case "packet numbers: RFC 9000 A.2 and A.3 examples"
  (check-equal? (packet-number-length #xac5c02 #xabe8b3) 2)
  (check-equal? (packet-number-length #xace8fe #xabe8b3) 3)
  (check-equal? (decode-packet-number #xa82f30ea #x9b32 16) #xa82f9b32)
  (check-equal? (packet-number-length 0 #f) 1)
  (check-equal? (encode-packet-number #xac5c02 2) (hx "5c02")))

(test-case "packet numbers: encode then decode with the length the sender picks"
  (for ([i (in-range 2000)])
    (define largest-acked (random 100000))
    (define pn (+ largest-acked 1 (random 30000)))
    (define len (packet-number-length pn largest-acked))
    (define received (+ largest-acked (random (add1 (- pn largest-acked)))))   ; the receiver has seen up to here
    (define truncated (for/fold ([v 0]) ([b (in-bytes (encode-packet-number pn len))]) (+ (* v 256) b)))
    (check-equal? (decode-packet-number (min received (sub1 pn)) truncated (* 8 len)) pn)))

;; ---- packet headers
(test-case "parse: RFC 9001 A.2 client Initial header (unprotected)"
  (define hdr (hx "c300000001088394c8f03e5157080000449e00000002"))
  (define dg (bytes-append hdr (make-bytes 1178 0)))   ; 4-byte packet number + 1162 payload + 16 tag = 1182
  (define-values (h next) (parse-packet dg 0 (bytes-length dg) #:short-dcid-length 8))
  (check-pred long-header? h)
  (check-equal? (long-header-type h) 'initial)
  (check-equal? (long-header-version h) QUIC-V1)
  (check-equal? (long-header-dcid h) (hx "8394c8f03e515708"))
  (check-equal? (long-header-scid h) #"")
  (check-equal? (long-header-token h) #"")
  (check-equal? (long-header-pn-offset h) 18)
  (check-equal? (long-header-end h) (+ 18 1182))
  (check-equal? next (bytes-length dg)))

(test-case "parse: RFC 9001 A.3 server Initial header and A.4 Retry"
  (define hdr (hx "c1000000010008f067a5502a4262b50040750001"))
  (define dg (bytes-append hdr (make-bytes 115 0)))
  (define-values (h next) (parse-packet dg 0 (bytes-length dg) #:short-dcid-length 0))
  (check-equal? (list (long-header-type h) (long-header-dcid h) (long-header-scid h) (long-header-pn-offset h) (long-header-end h))
                (list 'initial #"" (hx "f067a5502a4262b5") 18 (+ 18 #x75)))
  (define rt (hx "ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba"))
  (define-values (r _n) (parse-packet rt 0 (bytes-length rt) #:short-dcid-length 0))
  (check-pred retry? r)
  (check-equal? (list (retry-dcid r) (retry-scid r) (retry-token r) (retry-tag r) (retry-body-end r))
                (list #"" (hx "f067a5502a4262b5") #"token" (hx "04a265ba2eff4d829058fb3f0f2496ba") (- (bytes-length rt) 16)))
  (check-equal? (build-retry #"" (hx "f067a5502a4262b5") #"token" #:unused #x0f) (subbytes rt 0 (- (bytes-length rt) 16))))

(test-case "build and parse: long headers coalesced in one datagram, then a short header"
  (define-values (h1 o1) (build-long-header 'initial #"\1\2\3\4" #"\5\6" 7 2 30 #:token #"tok"))
  (define-values (h2 o2) (build-long-header 'handshake #"\1\2\3\4" #"\5\6" 300 2 20))
  (define-values (h3 o3) (build-short-header #"\1\2\3\4" 4000 2 #:key-phase 1))
  (define dg (bytes-append h1 (make-bytes 30 1) h2 (make-bytes 20 2) h3 (make-bytes 40 3)))
  (define-values (p1 n1) (parse-packet dg 0 (bytes-length dg) #:short-dcid-length 4))
  (check-equal? (list (long-header-type p1) (long-header-token p1) (long-header-pn-offset p1) n1)
                (list 'initial #"tok" o1 (+ (bytes-length h1) 30)))
  (define-values (p2 n2) (parse-packet dg n1 (bytes-length dg) #:short-dcid-length 4))
  (check-equal? (list (long-header-type p2) (- (long-header-pn-offset p2) n1) n2)
                (list 'handshake o2 (+ n1 (bytes-length h2) 20)))
  (define-values (p3 n3) (parse-packet dg n2 (bytes-length dg) #:short-dcid-length 4))
  (check-pred short-header? p3)
  (check-equal? (list (short-header-dcid p3) (- (short-header-pn-offset p3) n2) (bitwise-and (short-header-first p3) #x04))
                (list #"\1\2\3\4" o3 4)))

(test-case "parse: version negotiation, other versions, fixed bit 0, bad Length"
  (define vn (build-version-negotiation #"ab" #"cdef" (list QUIC-V1 #x6b3343cf) #:unused 5))
  (define-values (v _) (parse-packet vn 0 (bytes-length vn) #:short-dcid-length 0))
  (check-equal? v (version-negotiation #"ab" #"cdef" (list QUIC-V1 #x6b3343cf)))
  (define other (hx "c0 0a0a0a0a 04 01020304 00 00"))
  (define-values (u _u) (parse-packet other 0 (bytes-length other) #:short-dcid-length 0))
  (check-equal? u (unsupported-version #x0a0a0a0a (hx "01020304") #""))
  (define fixed0 (hx "80 00000001 00 00 00 05 0000000000"))
  (define-values (z _z) (parse-packet fixed0 0 (bytes-length fixed0) #:short-dcid-length 0))
  (check-false z)
  (define long-len (hx "c0 00000001 00 00 00 4050 0000"))   ; Length 0x50 with 2 bytes left
  (check-equal? (code-of (λ () (parse-packet long-len 0 (bytes-length long-len) #:short-dcid-length 0))) PROTOCOL_VIOLATION))

;; ---- frames
(define every-frame
  (list (padding 3) (ping)
        (ack (list (cons 95 100) (cons 80 90) (cons 0 5)) 25 #f)
        (ack (list (cons 7 7)) 0 (vector 10 0 2))
        (reset-stream 4 77 1000) (stop-sending 8 9)
        (crypto-frame 0 #"client hello") (crypto-frame 300 #"more")
        (new-token #"token bytes")
        (stream-frame 0 0 #"GET /" #f) (stream-frame 4 1200 #"" #t) (stream-frame 2 70000 (make-bytes 100 7) #t)
        (max-data 1000000) (max-stream-data 4 5000) (max-streams #t 100) (max-streams #f (expt 2 60))
        (data-blocked 99) (stream-data-blocked 8 10) (streams-blocked #t 3) (streams-blocked #f 0)
        (new-connection-id 3 1 #"12345678" (make-bytes 16 9)) (retire-connection-id 2)
        (path-challenge #"abcdefgh") (path-response #"hgfedcba")
        (connection-close #f FLOW_CONTROL_ERROR #x11 #"too much") (connection-close #t 258 #f #"")
        (handshake-done)))

(test-case "frames: every type round trip, one payload"
  (check-equal? (parse-frames (frames->bytes every-frame)) every-frame)
  (for ([f (in-list every-frame)])
    (check-equal? (bytes-length (frames->bytes (list f))) (frame-size f))))

(test-case "frames: padding runs merge, frame overhead sizes"
  (check-equal? (parse-frames (bytes-append (make-bytes 5 0) (frames->bytes (list (ping))) (make-bytes 2 0)))
                (list (padding 5) (ping) (padding 2)))
  (for ([args (list (list 4 0 10) (list 4 1200 1000) (list 1000 70000 2000))])
    (define f (stream-frame (first args) (second args) (make-bytes (third args) 1) #f))
    (check-equal? (frame-size f) (+ (apply stream-frame-overhead args) (third args))))
  (check-equal? (frame-size (crypto-frame 5000 (make-bytes 100 1))) (+ (crypto-frame-overhead 5000 100) 100)))

(test-case "frames: encoding errors (§19, §12.4)"
  (define (code hex) (code-of (λ () (parse-frames (hx hex)))))
  (check-equal? (code "") PROTOCOL_VIOLATION)                         ; no frames
  (check-equal? (code "1f") FRAME_ENCODING_ERROR)                     ; unknown type
  (check-equal? (code "4001") PROTOCOL_VIOLATION)                     ; PING type in 2 bytes
  (check-equal? (code "02 05 00 00 06") FRAME_ENCODING_ERROR)         ; First ACK Range above Largest
  (check-equal? (code "02 05 00 01 01 05 00") FRAME_ENCODING_ERROR)   ; a range below packet 0
  (check-equal? (code "07 00") FRAME_ENCODING_ERROR)                  ; empty NEW_TOKEN
  (check-equal? (code "18 01 00 00") FRAME_ENCODING_ERROR)            ; NEW_CONNECTION_ID of length 0
  (check-equal? (code (string-append "18 01 02 08 0102030405060708" (make-string 32 #\a))) FRAME_ENCODING_ERROR) ; Retire Prior To > seq
  (check-equal? (code "0e 00 ffffffffffffffff 02 6161") FRAME_ENCODING_ERROR)  ; STREAM past 2^62 - 1
  (check-equal? (code "12 d000000000000001") FRAME_ENCODING_ERROR)    ; MAX_STREAMS 2^60 + 1
  (check-equal? (code "06 00 05 616263") FRAME_ENCODING_ERROR)        ; CRYPTO shorter than its Length
  (check-equal? (code "1a 01020304") FRAME_ENCODING_ERROR))           ; PATH_CHALLENGE of 4 bytes

(test-case "frames: allowed per packet type (table 3) and ack-eliciting"
  (define allowed (λ (t) (for/list ([f (in-list every-frame)] #:when (frame-allowed-in? f t)) f)))
  (check-equal? (map frame-type-of (allowed 'initial)) (map frame-type-of (list (padding 3) (ping) (ack '((0 . 0)) 0 #f) (ack '((0 . 0)) 0 (vector 0 0 0)) (crypto-frame 0 #"") (crypto-frame 0 #"") (connection-close #f 0 0 #""))))
  (check-false (frame-allowed-in? (connection-close #t 0 #f #"") 'handshake))
  (for ([f (list (ack '((0 . 0)) 0 #f) (crypto-frame 0 #"") (new-token #"t") (path-response #"12345678") (handshake-done))])
    (check-false (frame-allowed-in? f '0rtt) (format "~a" f)))
  (check-true (frame-allowed-in? (stream-frame 0 0 #"" #f) '0rtt))
  (check-true (andmap (λ (f) (frame-allowed-in? f '1rtt)) every-frame))
  (check-equal? (for/list ([f (in-list every-frame)] #:unless (ack-eliciting? f)) (frame-type-of f)) '(#x00 #x02 #x03 #x1c #x1d)))

;; ---- transport parameters
(define server-tp
  (make-transport-params #:original-dcid #"\1\2\3\4\5\6\7\10" #:max-idle-timeout 30000
                         #:stateless-reset-token (make-bytes 16 #xab) #:max-udp-payload-size 1452
                         #:initial-max-data 1048576 #:initial-max-stream-data-bidi-local 262144
                         #:initial-max-stream-data-bidi-remote 262144 #:initial-max-stream-data-uni 65536
                         #:initial-max-streams-bidi 100 #:initial-max-streams-uni 3 #:ack-delay-exponent 8
                         #:max-ack-delay 40 #:disable-active-migration? #t
                         #:preferred-address (preferred-address #"\300\250\0\1" 4433 (make-bytes 16 0) 0 #"newcid" (make-bytes 16 7))
                         #:active-connection-id-limit 4 #:initial-scid #"server" #:retry-scid #"retry"))

(test-case "transport parameters: round trip, defaults left out"
  (check-equal? (decode-transport-params (encode-transport-params server-tp) #:from 'server) server-tp)
  (check-equal? (encode-transport-params default-transport-params) #"")
  (check-equal? (decode-transport-params #"" #:from 'client) default-transport-params))

(test-case "transport parameters: the client's in the RFC 9001 A.2 ClientHello"
  (define tp (decode-transport-params
              (hx "0408ffffffffffffffff 05048000ffff 07048000ffff 080110 0104 80007530 090110 0f08 8394c8f03e515708 0604 8000ffff")
              #:from 'client))
  (check-equal? (transport-params-initial-max-data tp) MAX-VARINT)
  (check-equal? (transport-params-initial-max-stream-data-bidi-local tp) 65535)
  (check-equal? (transport-params-initial-max-stream-data-bidi-remote tp) 65535)
  (check-equal? (transport-params-initial-max-stream-data-uni tp) 65535)
  (check-equal? (transport-params-initial-max-streams-bidi tp) 16)
  (check-equal? (transport-params-initial-max-streams-uni tp) 16)
  (check-equal? (transport-params-max-idle-timeout tp) 30000)
  (check-equal? (transport-params-initial-scid tp) (hx "8394c8f03e515708")))

(test-case "transport parameters: §18.2 checks"
  (define (code hex from) (code-of (λ () (decode-transport-params (hx hex) #:from from))))
  (check-equal? (code "0104 80007530 0102 4064" 'client) TRANSPORT_PARAMETER_ERROR)   ; twice
  (check-equal? (code "0302 44af" 'client) TRANSPORT_PARAMETER_ERROR)                  ; max_udp_payload_size 1199
  (check-equal? (code "0a01 15" 'client) TRANSPORT_PARAMETER_ERROR)                    ; ack_delay_exponent 21
  (check-equal? (code "0b04 80004000" 'client) TRANSPORT_PARAMETER_ERROR)              ; max_ack_delay 2^14
  (check-equal? (code "0e01 01" 'client) TRANSPORT_PARAMETER_ERROR)                    ; active_connection_id_limit 1
  (check-equal? (code "0808 d000000000000001" 'client) TRANSPORT_PARAMETER_ERROR)      ; 2^60 + 1 streams
  (check-equal? (code "0004 01020304" 'client) TRANSPORT_PARAMETER_ERROR)              ; server-only from a client
  (check-equal? (code "1004 01020304" 'client) TRANSPORT_PARAMETER_ERROR)
  (check-equal? (code "0204 01020304" 'server) TRANSPORT_PARAMETER_ERROR)              ; reset token of 4 bytes
  (check-equal? (code "0103 4064 00" 'client) TRANSPORT_PARAMETER_ERROR)               ; bytes after a value
  (check-equal? (code "0c01 00" 'client) TRANSPORT_PARAMETER_ERROR)                    ; disable_active_migration with a value
  (check-equal? (code "0f15 000000000000000000000000000000000000000000" 'client) TRANSPORT_PARAMETER_ERROR)   ; 21-byte CID
  (check-equal? (code "0108 80007530" 'client) TRANSPORT_PARAMETER_ERROR)              ; length past the end
  (check-equal? (code (string-append "0d" "29" "c0a80001 1151" (make-string 32 #\0) "0000" "00" (make-string 32 #\7)) 'server)
                TRANSPORT_PARAMETER_ERROR)                                             ; preferred_address with an empty CID
  (check-equal? (transport-params-max-idle-timeout (decode-transport-params (hx "1b02 4064 0104 80007530") #:from 'client)) 30000))   ; reserved ID 27 ignored
