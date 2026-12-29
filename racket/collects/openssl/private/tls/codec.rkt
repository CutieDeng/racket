#lang racket/base

;; TLS handshake message and extension codec: RFC 8446 (TLS 1.3), RFC 5246
;; (TLS 1.2) and the extension RFCs the engine uses (6066, 7301, 7366, 7627,
;; 5077, 5746, 8422, 7919).
;;
;; Pure: no I/O, no parameters, no randomness. Encoders take structs and
;; return bytes; decoders take a message body (without the 4-byte handshake
;; header) and return structs. Nothing in the state machines reads a field
;; by byte offset: every field goes through a decoder here.
;;
;; Failure: a malformed input is reported with `tls-fail`, which raises a
;; `tls-failure` value naming the alert to send. The machine's step function
;; catches it in one place and turns it into the alert record and the
;; `fatal` event. Decoders check every length against the bytes they were
;; given, so peer input never causes a Racket contract error.

(provide (all-defined-out))

;; =====================================================================
;; Failure
;; =====================================================================
(struct tls-failure (alert message) #:transparent)
(define (tls-fail alert message) (raise (tls-failure alert message)))
(define (decode-fail message) (tls-fail ALERT-DECODE-ERROR message))

;; =====================================================================
;; Protocol constants
;; =====================================================================
;; record content types
(define CT-CHANGE-CIPHER-SPEC 20)
(define CT-ALERT 21)
(define CT-HANDSHAKE 22)
(define CT-APPLICATION-DATA 23)

;; handshake message types
(define HS-HELLO-REQUEST 0)
(define HS-CLIENT-HELLO 1)
(define HS-SERVER-HELLO 2)
(define HS-NEW-SESSION-TICKET 4)
(define HS-END-OF-EARLY-DATA 5)
(define HS-ENCRYPTED-EXTENSIONS 8)
(define HS-CERTIFICATE 11)
(define HS-SERVER-KEY-EXCHANGE 12)
(define HS-CERTIFICATE-REQUEST 13)
(define HS-SERVER-HELLO-DONE 14)
(define HS-CERTIFICATE-VERIFY 15)
(define HS-CLIENT-KEY-EXCHANGE 16)
(define HS-FINISHED 20)
(define HS-CERTIFICATE-STATUS 22)
(define HS-KEY-UPDATE 24)
(define HS-MESSAGE-HASH 254)

;; alert levels and descriptions
(define ALERT-LEVEL-WARNING 1)
(define ALERT-LEVEL-FATAL 2)
(define ALERT-CLOSE-NOTIFY 0)
(define ALERT-UNEXPECTED-MESSAGE 10)
(define ALERT-BAD-RECORD-MAC 20)
(define ALERT-RECORD-OVERFLOW 22)
(define ALERT-HANDSHAKE-FAILURE 40)
(define ALERT-BAD-CERTIFICATE 42)
(define ALERT-UNSUPPORTED-CERTIFICATE 43)
(define ALERT-CERTIFICATE-REVOKED 44)
(define ALERT-CERTIFICATE-EXPIRED 45)
(define ALERT-CERTIFICATE-UNKNOWN 46)
(define ALERT-ILLEGAL-PARAMETER 47)
(define ALERT-UNKNOWN-CA 48)
(define ALERT-ACCESS-DENIED 49)
(define ALERT-DECODE-ERROR 50)
(define ALERT-DECRYPT-ERROR 51)
(define ALERT-PROTOCOL-VERSION 70)
(define ALERT-INSUFFICIENT-SECURITY 71)
(define ALERT-INTERNAL-ERROR 80)
(define ALERT-INAPPROPRIATE-FALLBACK 86)
(define ALERT-USER-CANCELED 90)
(define ALERT-NO-RENEGOTIATION 100)
(define ALERT-MISSING-EXTENSION 109)
(define ALERT-UNSUPPORTED-EXTENSION 110)
(define ALERT-UNRECOGNIZED-NAME 112)
(define ALERT-BAD-CERTIFICATE-STATUS-RESPONSE 113)
(define ALERT-UNKNOWN-PSK-IDENTITY 115)
(define ALERT-CERTIFICATE-REQUIRED 116)
(define ALERT-NO-APPLICATION-PROTOCOL 120)

(define (alert-name code)
  (case code
    [(0) "close_notify"] [(10) "unexpected_message"] [(20) "bad_record_mac"]
    [(21) "decryption_failed"] [(22) "record_overflow"] [(30) "decompression_failure"]
    [(40) "handshake_failure"] [(41) "no_certificate"] [(42) "bad_certificate"]
    [(43) "unsupported_certificate"] [(44) "certificate_revoked"] [(45) "certificate_expired"]
    [(46) "certificate_unknown"] [(47) "illegal_parameter"] [(48) "unknown_ca"]
    [(49) "access_denied"] [(50) "decode_error"] [(51) "decrypt_error"]
    [(60) "export_restriction"] [(70) "protocol_version"] [(71) "insufficient_security"]
    [(80) "internal_error"] [(86) "inappropriate_fallback"] [(90) "user_canceled"]
    [(100) "no_renegotiation"] [(109) "missing_extension"] [(110) "unsupported_extension"]
    [(111) "certificate_unobtainable"] [(112) "unrecognized_name"]
    [(113) "bad_certificate_status_response"] [(114) "bad_certificate_hash_value"]
    [(115) "unknown_psk_identity"] [(116) "certificate_required"]
    [(120) "no_application_protocol"]
    [else "unknown"]))

;; extension types
(define EXT-SERVER-NAME 0)
(define EXT-STATUS-REQUEST 5)
(define EXT-SUPPORTED-GROUPS 10)
(define EXT-EC-POINT-FORMATS 11)
(define EXT-SIGNATURE-ALGORITHMS 13)
(define EXT-ALPN 16)
(define EXT-PADDING 21)
(define EXT-ENCRYPT-THEN-MAC 22)
(define EXT-EXTENDED-MASTER-SECRET 23)
(define EXT-SESSION-TICKET 35)
(define EXT-PRE-SHARED-KEY 41)
(define EXT-EARLY-DATA 42)
(define EXT-SUPPORTED-VERSIONS 43)
(define EXT-COOKIE 44)
(define EXT-PSK-KEY-EXCHANGE-MODES 45)
(define EXT-CERTIFICATE-AUTHORITIES 47)
(define EXT-POST-HANDSHAKE-AUTH 49)
(define EXT-KEY-SHARE 51)
(define EXT-ENCRYPTED-CLIENT-HELLO #xfe0d)
(define EXT-RENEGOTIATION-INFO #xff01)
;; TLS_EMPTY_RENEGOTIATION_INFO_SCSV (RFC 5746 §3.3), a cipher suite value
(define SCSV-RENEGOTIATION #x00FF)

;; protocol versions
(define VERSION-TLS10 #x0301)
(define VERSION-TLS12 #x0303)
(define VERSION-TLS13 #x0304)

;; named groups
(define GROUP-X25519 #x001d)
(define GROUP-P256 #x0017)
(define GROUP-P384 #x0018)
(define GROUP-P521 #x0019)
(define GROUP-FFDHE2048 #x0100)
(define GROUP-FFDHE3072 #x0101)
(define GROUP-FFDHE4096 #x0102)

;; signature schemes
(define SIG-RSA-PKCS1-SHA256 #x0401)
(define SIG-RSA-PKCS1-SHA384 #x0501)
(define SIG-RSA-PKCS1-SHA512 #x0601)
(define SIG-ECDSA-P256-SHA256 #x0403)
(define SIG-ECDSA-P384-SHA384 #x0503)
(define SIG-ECDSA-P521-SHA512 #x0603)
(define SIG-RSA-PSS-RSAE-SHA256 #x0804)
(define SIG-RSA-PSS-RSAE-SHA384 #x0805)
(define SIG-RSA-PSS-RSAE-SHA512 #x0806)
(define SIG-ED25519 #x0807)

;; psk_key_exchange_modes
(define PSK-DHE-KE 1)

;; RFC 8446 §4.1.3: the ServerHello.random of a HelloRetryRequest
(define HRR-RANDOM
  (bytes #xCF #x21 #xAD #x74 #xE5 #x9A #x61 #x11 #xBE #x1D #x8C #x02 #x1E #x65 #xB8 #x91
         #xC2 #xA2 #x11 #x16 #x7A #xBB #x8C #x5E #x07 #x9E #x09 #xE2 #xC8 #xA8 #x33 #x9C))
;; RFC 8446 §4.1.3: the last 8 bytes of ServerHello.random when a TLS 1.3
;; server negotiates TLS 1.2 or TLS 1.1 or below
(define DOWNGRADE-TLS12 #"\x44\x4f\x57\x4e\x47\x52\x44\x01")
(define DOWNGRADE-TLS11 #"\x44\x4f\x57\x4e\x47\x52\x44\x00")

(define CCS-BODY (bytes 1))

;; =====================================================================
;; Byte building
;; =====================================================================
(define (u8 n) (bytes n))
(define (u16 n) (bytes (bitwise-and (arithmetic-shift n -8) 255) (bitwise-and n 255)))
(define (u24 n)
  (bytes (bitwise-and (arithmetic-shift n -16) 255)
         (bitwise-and (arithmetic-shift n -8) 255)
         (bitwise-and n 255)))
(define (u32 n)
  (bytes (bitwise-and (arithmetic-shift n -24) 255)
         (bitwise-and (arithmetic-shift n -16) 255)
         (bitwise-and (arithmetic-shift n -8) 255)
         (bitwise-and n 255)))
(define (u64 n) (integer->integer-bytes n 8 #f #t))

;; length-prefixed vector with a 1-, 2- or 3-byte length. A value that
;; does not fit is a TLS failure (internal_error), like every other failure
;; of a step: what is encoded can have a length the peer chose (a ticket, a
;; cookie, a certificate list echoed into a ticket), and tls-step must not
;; raise a plain exception for it.
(define (vec len-bytes bs)
  (define n (bytes-length bs))
  (unless (< n (arithmetic-shift 1 (* 8 len-bytes)))
    (tls-fail ALERT-INTERNAL-ERROR (format "value does not fit a ~a-byte length: ~a bytes" len-bytes n)))
  (bytes-append (case len-bytes [(1) (u8 n)] [(2) (u16 n)] [(3) (u24 n)]) bs))

(define (be->int bs [start 0] [end (bytes-length bs)])
  (let loop ([i start] [a 0])
    (if (= i end) a (loop (add1 i) (+ (* a 256) (bytes-ref bs i))))))

(define (bytes-join bss) (apply bytes-append bss))
(define (u16-list->bytes ns) (bytes-join (map u16 ns)))

;; =====================================================================
;; Decoding cursor
;; =====================================================================
;; A position over a byte string, bounded by `end`. `label` names the field
;; or message in failure messages. The position is mutable, and a cursor
;; never escapes the decoder that opened it.
(struct cursor (bs [pos #:mutable] end label))

(define (open-cursor bs label [start 0] [end (bytes-length bs)])
  (cursor bs start end label))
(define (cursor-left c) (- (cursor-end c) (cursor-pos c)))
(define (cursor-done? c) (= (cursor-pos c) (cursor-end c)))
(define (cursor-rest c) (subbytes (cursor-bs c) (cursor-pos c) (cursor-end c)))

;; the start position of the next `n` bytes, which must be available
(define (take! c n)
  (when (> n (cursor-left c)) (decode-fail (format "truncated ~a" (cursor-label c))))
  (define p (cursor-pos c))
  (set-cursor-pos! c (+ p n))
  p)
(define (read-u8 c) (bytes-ref (cursor-bs c) (take! c 1)))
(define (read-uint c n) (let ([p (take! c n)]) (be->int (cursor-bs c) p (+ p n))))
(define (read-u16 c) (read-uint c 2))
(define (read-u24 c) (read-uint c 3))
(define (read-u32 c) (read-uint c 4))
(define (read-fixed c n) (let ([p (take! c n)]) (subbytes (cursor-bs c) p (+ p n))))
(define (read-vec c len-bytes) (read-fixed c (read-uint c len-bytes)))
;; a cursor over the contents of the next length-prefixed field
(define (read-sub c len-bytes label)
  (define n (read-uint c len-bytes))
  (define p (take! c n))
  (cursor (cursor-bs c) p (+ p n) label))
(define (expect-end c)
  (unless (cursor-done? c)
    (decode-fail (format "trailing bytes in ~a" (cursor-label c)))))
(define (read-u16-list c)
  (let loop ([acc '()])
    (if (cursor-done? c) (reverse acc) (loop (cons (read-u16 c) acc)))))
(define (read-u8-list c)
  (let loop ([acc '()])
    (if (cursor-done? c) (reverse acc) (loop (cons (read-u8 c) acc)))))
;; a list of length-prefixed items filling the cursor
(define (read-vec-list c len-bytes)
  (let loop ([acc '()])
    (if (cursor-done? c) (reverse acc) (loop (cons (read-vec c len-bytes) acc)))))

;; =====================================================================
;; Handshake framing
;; =====================================================================
;; The longest handshake message accepted by default (tls-config's
;; handshake-limit). The bytes of a message are held until it is complete,
;; before the peer has authenticated, and the 24-bit length allows 16 MB.
;; libssl accepts a ClientHello of about this length, and certificate chains
;; of 100 KB.
(define HANDSHAKE-MAX-LENGTH (* 128 1024))

(define (encode-handshake type body)
  (bytes-append (u8 type) (u24 (bytes-length body)) body))
(define (handshake-type raw) (bytes-ref raw 0))
(define (handshake-body raw) (subbytes raw 4))

;; One complete message from the handshake byte stream buffered in `buf`
;; from `start`: (values raw-message end) with the 4-byte header included
;; (the transcript needs it verbatim), or (values #f start) when the buffer
;; holds less than a whole message. A message longer than `limit` bytes is
;; refused as soon as its header is there, which bounds the reassembly buffer.
(define (next-handshake-message buf [start 0] #:limit [limit HANDSHAKE-MAX-LENGTH])
  (define have (- (bytes-length buf) start))
  (cond
    [(< have 4) (values #f start)]
    [else
     (define len (be->int buf (+ start 1) (+ start 4)))
     (when (> len limit) (decode-fail "handshake message too large"))
     (if (< have (+ 4 len))
         (values #f start)
         (values (subbytes buf start (+ start 4 len)) (+ start 4 len)))]))

;; =====================================================================
;; Extensions
;; =====================================================================
(struct ext (type body) #:transparent)

(define (encode-ext e) (bytes-append (u16 (ext-type e)) (vec 2 (ext-body e))))
(define (encode-extensions exts) (vec 2 (bytes-join (map encode-ext exts))))
;; `c` is a cursor over the contents of an extension block (after its length)
(define (decode-extensions c label)
  (let loop ([acc '()])
    (cond
      [(cursor-done? c) (reverse acc)]
      [else
       (define type (read-u16 c))
       (define body (read-vec c 2))
       ;; RFC 8446 §4.2: at most one extension of each type per block
       (when (find-ext acc type)
         (tls-fail ALERT-ILLEGAL-PARAMETER (format "duplicate extension ~a in ~a" type label)))
       (loop (cons (ext type body) acc))])))
;; the body of the extension of `type`, or #f
(define (find-ext exts type)
  (for/first ([e (in-list exts)] #:when (eqv? (ext-type e) type)) (ext-body e)))
(define (has-ext? exts type) (and (find-ext exts type) #t))

;; ---- typed extension bodies ----
;; Each `make-ext-…` returns an `ext`; each `parse-…` takes a body.

;; server_name (RFC 6066 §3): one host_name entry
(define (make-ext-server-name host)
  (define name (if (string? host) (string->bytes/utf-8 host) host))
  (ext EXT-SERVER-NAME (vec 2 (bytes-append (u8 0) (vec 2 name)))))
;; -> the first host_name as a string, or #f when the list names none
(define (parse-server-name body)
  (define c (open-cursor body "server_name"))
  (define l (read-sub c 2 "server_name list"))
  (expect-end c)
  (let loop ()
    (cond
      [(cursor-done? l) #f]
      [else
       (define type (read-u8 l))
       (define name (read-vec l 2))
       (cond
         [(= type 0)
          ;; RFC 6066 §3: a host_name is non-empty and has no NUL
          (when (or (zero? (bytes-length name)) (for/or ([b (in-bytes name)]) (zero? b)))
            (tls-fail ALERT-ILLEGAL-PARAMETER "invalid server_name"))
          (bytes->string/latin-1 name)]
         [else (loop)])])))

;; status_request (RFC 6066 §8) in ClientHello: OCSP, no responders, no extensions
(define (make-ext-status-request)
  (ext EXT-STATUS-REQUEST (bytes-append (u8 1) (vec 2 #"") (vec 2 #""))))
;; -> #t when the client asks for an OCSP staple
(define (parse-status-request body)
  (define c (open-cursor body "status_request"))
  (and (positive? (cursor-left c)) (= 1 (read-u8 c))))
;; status_request in a TLS 1.3 CertificateEntry: CertificateStatus
(define (make-ext-certificate-status ocsp-der)
  (ext EXT-STATUS-REQUEST (bytes-append (u8 1) (vec 3 ocsp-der))))
;; -> the OCSP response DER, or #f for a status type other than ocsp
(define (parse-certificate-status body)
  (define c (open-cursor body "CertificateStatus"))
  (define type (read-u8 c))
  (define resp (read-vec c 3))
  (expect-end c)
  (and (= type 1) resp))

;; supported_groups (RFC 8422 §5.1.1 / RFC 8446 §4.2.7)
(define (make-ext-supported-groups groups)
  (ext EXT-SUPPORTED-GROUPS (vec 2 (u16-list->bytes groups))))
(define (parse-u16-vec2 body label)
  (define c (open-cursor body label))
  (define l (read-sub c 2 label))
  (expect-end c)
  (read-u16-list l))
(define (parse-supported-groups body) (parse-u16-vec2 body "supported_groups"))

;; ec_point_formats (RFC 8422 §5.1.2): uncompressed only
(define (make-ext-ec-point-formats) (ext EXT-EC-POINT-FORMATS (vec 1 (bytes 0))))

;; signature_algorithms (RFC 8446 §4.2.3)
(define (make-ext-signature-algorithms schemes)
  (ext EXT-SIGNATURE-ALGORITHMS (vec 2 (u16-list->bytes schemes))))
(define (parse-signature-algorithms body) (parse-u16-vec2 body "signature_algorithms"))

;; application_layer_protocol_negotiation (RFC 7301)
(define (make-ext-alpn protocols)
  (ext EXT-ALPN (vec 2 (bytes-join (for/list ([p (in-list protocols)]) (vec 1 p))))))
(define (parse-alpn-list body)
  (define c (open-cursor body "alpn"))
  (define l (read-sub c 2 "alpn protocol list"))
  (expect-end c)
  (define names (read-vec-list l 1))
  (when (ormap (lambda (n) (zero? (bytes-length n))) names)
    (tls-fail ALERT-ILLEGAL-PARAMETER "empty ALPN protocol name"))
  names)
;; the server's reply names exactly one protocol
(define (parse-alpn-selected body)
  (define names (parse-alpn-list body))
  (unless (= 1 (length names))
    (tls-fail ALERT-ILLEGAL-PARAMETER "ALPN reply does not name exactly one protocol"))
  (car names))

;; empty-bodied extensions: encrypt_then_mac, extended_master_secret,
;; post_handshake_auth
(define (make-ext-empty type) (ext type #""))
(define (check-ext-empty body label)
  (unless (zero? (bytes-length body))
    (decode-fail (format "~a extension with a body" label))))

;; SessionTicket (RFC 5077 §3.2): the ticket itself, empty to ask for one
(define (make-ext-session-ticket ticket) (ext EXT-SESSION-TICKET ticket))

;; pre_shared_key (RFC 8446 §4.2.11)
;; identities: list of (cons identity-bytes obfuscated-age); binders: list of bytes
(define (encode-psk-binders binders)
  (vec 2 (bytes-join (for/list ([b (in-list binders)]) (vec 1 b)))))
(define (psk-binders-encoded-length binders)
  (+ 2 (for/sum ([b (in-list binders)]) (+ 1 (bytes-length b)))))
(define (make-ext-pre-shared-key identities binders)
  (ext EXT-PRE-SHARED-KEY
       (bytes-append
        (vec 2 (bytes-join (for/list ([i (in-list identities)])
                             (bytes-append (vec 2 (car i)) (u32 (cdr i))))))
        (encode-psk-binders binders))))
;; -> (values identities binders)
(define (parse-pre-shared-key body)
  (define c (open-cursor body "pre_shared_key"))
  (define ids (read-sub c 2 "psk identities"))
  (define identities
    (let loop ([acc '()])
      (if (cursor-done? ids)
          (reverse acc)
          (let* ([id (read-vec ids 2)] [age (read-u32 ids)])
            (loop (cons (cons id age) acc))))))
  (define bl (read-sub c 2 "psk binders"))
  (define binders (read-vec-list bl 1))
  (expect-end c)
  (when (null? identities) (tls-fail ALERT-ILLEGAL-PARAMETER "pre_shared_key without identities"))
  (unless (= (length identities) (length binders))
    (tls-fail ALERT-ILLEGAL-PARAMETER "pre_shared_key identity and binder counts differ"))
  (values identities binders))
;; the number of bytes the binders list occupies at the end of a ClientHello
;; that carries this pre_shared_key body (the extension must be the last one,
;; so these are the message's last bytes; RFC 8446 §4.2.11.2)
(define (psk-binders-length body)
  (define c (open-cursor body "pre_shared_key"))
  (read-sub c 2 "psk identities")
  (cursor-left c))
;; the ClientHello bytes a binder covers: everything before the binders list
(define (client-hello-truncate raw binders-length)
  (subbytes raw 0 (- (bytes-length raw) binders-length)))
;; the server's reply: the selected identity's index
(define (make-ext-pre-shared-key-selected index) (ext EXT-PRE-SHARED-KEY (u16 index)))
(define (parse-pre-shared-key-selected body)
  (define c (open-cursor body "pre_shared_key"))
  (begin0 (read-u16 c) (expect-end c)))

;; supported_versions (RFC 8446 §4.2.1)
(define (make-ext-supported-versions/client versions)
  (ext EXT-SUPPORTED-VERSIONS (vec 1 (u16-list->bytes versions))))
(define (parse-supported-versions/client body)
  (define c (open-cursor body "supported_versions"))
  (define l (read-sub c 1 "supported_versions"))
  (expect-end c)
  (read-u16-list l))
(define (make-ext-supported-versions/server version)
  (ext EXT-SUPPORTED-VERSIONS (u16 version)))
(define (parse-supported-versions/server body)
  (define c (open-cursor body "supported_versions"))
  (begin0 (read-u16 c) (expect-end c)))

;; cookie (RFC 8446 §4.2.2)
(define (make-ext-cookie cookie) (ext EXT-COOKIE (vec 2 cookie)))
(define (parse-cookie body)
  (define c (open-cursor body "cookie"))
  (begin0 (read-vec c 2) (expect-end c)))

;; psk_key_exchange_modes (RFC 8446 §4.2.9)
(define (make-ext-psk-key-exchange-modes modes)
  (ext EXT-PSK-KEY-EXCHANGE-MODES (vec 1 (apply bytes modes))))
(define (parse-psk-key-exchange-modes body)
  (define c (open-cursor body "psk_key_exchange_modes"))
  (define l (read-sub c 1 "psk_key_exchange_modes"))
  (expect-end c)
  (read-u8-list l))

;; certificate_authorities (RFC 8446 §4.2.4): DER Names
(define (make-ext-certificate-authorities names)
  (ext EXT-CERTIFICATE-AUTHORITIES (vec 2 (bytes-join (for/list ([n (in-list names)]) (vec 2 n))))))
(define (parse-certificate-authorities body)
  (define c (open-cursor body "certificate_authorities"))
  (define l (read-sub c 2 "certificate_authorities"))
  (expect-end c)
  (read-vec-list l 2))

;; key_share (RFC 8446 §4.2.8); entries: list of (cons group public)
(define (encode-key-share-entry group public) (bytes-append (u16 group) (vec 2 public)))
(define (make-ext-key-share/client entries)
  (ext EXT-KEY-SHARE (vec 2 (bytes-join (for/list ([e (in-list entries)])
                                           (encode-key-share-entry (car e) (cdr e)))))))
(define (parse-key-share/client body)
  (define c (open-cursor body "key_share"))
  (define l (read-sub c 2 "key_share list"))
  (expect-end c)
  (let loop ([acc '()])
    (if (cursor-done? l)
        (reverse acc)
        (let* ([g (read-u16 l)] [k (read-vec l 2)])
          (loop (cons (cons g k) acc))))))
(define (make-ext-key-share/server group public)
  (ext EXT-KEY-SHARE (encode-key-share-entry group public)))
;; -> (values group public)
(define (parse-key-share/server body)
  (define c (open-cursor body "key_share"))
  (define g (read-u16 c))
  (define k (read-vec c 2))
  (expect-end c)
  (values g k))
(define (make-ext-key-share/hrr group) (ext EXT-KEY-SHARE (u16 group)))
(define (parse-key-share/hrr body)
  (define c (open-cursor body "key_share"))
  (begin0 (read-u16 c) (expect-end c)))

;; renegotiation_info (RFC 5746 §3.2)
(define (make-ext-renegotiation-info data) (ext EXT-RENEGOTIATION-INFO (vec 1 data)))
(define (parse-renegotiation-info body)
  (define c (open-cursor body "renegotiation_info"))
  (begin0 (read-vec c 1) (expect-end c)))

;; =====================================================================
;; Handshake messages
;; =====================================================================
;; ---- ClientHello (RFC 8446 §4.1.2) ----
(struct client-hello (version random session-id cipher-suites compression extensions)
  #:transparent)
(define (encode-client-hello m)
  (encode-handshake
   HS-CLIENT-HELLO
   (bytes-append (u16 (client-hello-version m))
                 (client-hello-random m)
                 (vec 1 (client-hello-session-id m))
                 (vec 2 (u16-list->bytes (client-hello-cipher-suites m)))
                 (vec 1 (client-hello-compression m))
                 (encode-extensions (client-hello-extensions m)))))
(define (decode-client-hello body)
  (define c (open-cursor body "ClientHello"))
  (define version (read-u16 c))
  (define random (read-fixed c 32))
  (define sid (read-vec c 1))
  (when (> (bytes-length sid) 32) (tls-fail ALERT-ILLEGAL-PARAMETER "ClientHello session id longer than 32"))
  (define suites (read-u16-list (read-sub c 2 "cipher_suites")))
  (define comp (read-vec c 1))
  (when (zero? (bytes-length comp)) (tls-fail ALERT-ILLEGAL-PARAMETER "ClientHello without compression methods"))
  ;; the extensions block is absent in a legacy ClientHello
  (define exts (if (cursor-done? c) '() (decode-extensions (read-sub c 2 "extensions") "ClientHello")))
  (expect-end c)
  (client-hello version random sid suites comp exts))

;; ---- ServerHello (RFC 8446 §4.1.3), also HelloRetryRequest ----
(struct server-hello (version random session-id cipher-suite compression extensions)
  #:transparent)
(define (encode-server-hello m)
  (encode-handshake
   HS-SERVER-HELLO
   (bytes-append (u16 (server-hello-version m))
                 (server-hello-random m)
                 (vec 1 (server-hello-session-id m))
                 (u16 (server-hello-cipher-suite m))
                 (u8 (server-hello-compression m))
                 (encode-extensions (server-hello-extensions m)))))
(define (decode-server-hello body)
  (define c (open-cursor body "ServerHello"))
  (define version (read-u16 c))
  (define random (read-fixed c 32))
  (define sid (read-vec c 1))
  (when (> (bytes-length sid) 32) (tls-fail ALERT-ILLEGAL-PARAMETER "ServerHello session id longer than 32"))
  (define suite (read-u16 c))
  (define comp (read-u8 c))
  (define exts (if (cursor-done? c) '() (decode-extensions (read-sub c 2 "extensions") "ServerHello")))
  (expect-end c)
  (server-hello version random sid suite comp exts))
(define (server-hello-hrr? m) (equal? (server-hello-random m) HRR-RANDOM))

;; ---- EncryptedExtensions (RFC 8446 §4.3.1) ----
(struct encrypted-extensions (extensions) #:transparent)
(define (encode-encrypted-extensions m)
  (encode-handshake HS-ENCRYPTED-EXTENSIONS (encode-extensions (encrypted-extensions-extensions m))))
(define (decode-encrypted-extensions body)
  (define c (open-cursor body "EncryptedExtensions"))
  (define exts (decode-extensions (read-sub c 2 "extensions") "EncryptedExtensions"))
  (expect-end c)
  (encrypted-extensions exts))

;; ---- Certificate, TLS 1.3 form (RFC 8446 §4.4.2) ----
(struct cert-entry (der extensions) #:transparent)
(struct certificate13 (context entries) #:transparent)
(define (encode-certificate13 m)
  (encode-handshake
   HS-CERTIFICATE
   (bytes-append (vec 1 (certificate13-context m))
                 (vec 3 (bytes-join (for/list ([e (in-list (certificate13-entries m))])
                                      (bytes-append (vec 3 (cert-entry-der e))
                                                    (encode-extensions (cert-entry-extensions e)))))))))
(define (decode-certificate13 body)
  (define c (open-cursor body "Certificate"))
  (define ctx (read-vec c 1))
  (define l (read-sub c 3 "certificate_list"))
  (define entries
    (let loop ([acc '()])
      (if (cursor-done? l)
          (reverse acc)
          (let* ([der (read-vec l 3)]
                 [exts (decode-extensions (read-sub l 2 "CertificateEntry extensions") "CertificateEntry")])
            (loop (cons (cert-entry der exts) acc))))))
  (expect-end c)
  (certificate13 ctx entries))
(define (certificate13-ders m) (map cert-entry-der (certificate13-entries m)))
;; the leaf entry's OCSP staple, or #f
(define (certificate13-staple m)
  (define es (certificate13-entries m))
  (and (pair? es)
       (let ([b (find-ext (cert-entry-extensions (car es)) EXT-STATUS-REQUEST)])
         (and b (parse-certificate-status b)))))

;; ---- Certificate, TLS 1.2 form (RFC 5246 §7.4.2) ----
(struct certificate12 (ders) #:transparent)
(define (encode-certificate12 m)
  (encode-handshake
   HS-CERTIFICATE
   (vec 3 (bytes-join (for/list ([d (in-list (certificate12-ders m))]) (vec 3 d))))))
(define (decode-certificate12 body)
  (define c (open-cursor body "Certificate"))
  (define l (read-sub c 3 "certificate_list"))
  (expect-end c)
  (certificate12 (read-vec-list l 3)))

;; ---- CertificateVerify (RFC 8446 §4.4.3, RFC 5246 §7.4.8) ----
(struct certificate-verify (scheme signature) #:transparent)
(define (encode-certificate-verify m)
  (encode-handshake HS-CERTIFICATE-VERIFY
                    (bytes-append (u16 (certificate-verify-scheme m))
                                  (vec 2 (certificate-verify-signature m)))))
(define (decode-certificate-verify body)
  (define c (open-cursor body "CertificateVerify"))
  (define scheme (read-u16 c))
  (define sig (read-vec c 2))
  (expect-end c)
  (certificate-verify scheme sig))
;; the signed content of a TLS 1.3 CertificateVerify (RFC 8446 §4.4.3)
(define (certificate-verify-content role transcript-hash)
  (bytes-append (make-bytes 64 #x20)
                (if (eq? role 'server)
                    #"TLS 1.3, server CertificateVerify"
                    #"TLS 1.3, client CertificateVerify")
                (bytes 0)
                transcript-hash))

;; ---- Finished ----
(struct finished (data) #:transparent)
(define (encode-finished m) (encode-handshake HS-FINISHED (finished-data m)))
(define (decode-finished body) (finished body))

;; ---- NewSessionTicket, TLS 1.3 form (RFC 8446 §4.6.1) ----
(struct new-session-ticket13 (lifetime age-add nonce ticket extensions) #:transparent)
;; The ticket field has a 2-byte length (RFC 8446 §4.6.1, RFC 5077 §3.3): a
;; server does not issue a ticket above TICKET-FIELD-MAX. A client offers a
;; ticket back inside a ClientHello extension, whose 2-byte lengths also
;; cover everything else in the hello, so a client neither keeps nor offers
;; a ticket above SESSION-TICKET-MAX (half the field: the rest of the hello
;; has as much room again).
(define TICKET-FIELD-MAX 65535)
(define SESSION-TICKET-MAX 32768)

(define (encode-new-session-ticket13 m)
  (encode-handshake
   HS-NEW-SESSION-TICKET
   (bytes-append (u32 (new-session-ticket13-lifetime m))
                 (u32 (new-session-ticket13-age-add m))
                 (vec 1 (new-session-ticket13-nonce m))
                 (vec 2 (new-session-ticket13-ticket m))
                 (encode-extensions (new-session-ticket13-extensions m)))))
(define (decode-new-session-ticket13 body)
  (define c (open-cursor body "NewSessionTicket"))
  (define lifetime (read-u32 c))
  (define age-add (read-u32 c))
  (define nonce (read-vec c 1))
  (define ticket (read-vec c 2))
  (define exts (decode-extensions (read-sub c 2 "extensions") "NewSessionTicket"))
  (expect-end c)
  (when (zero? (bytes-length ticket)) (tls-fail ALERT-ILLEGAL-PARAMETER "empty session ticket"))
  (new-session-ticket13 lifetime age-add nonce ticket exts))

;; ---- NewSessionTicket, TLS 1.2 form (RFC 5077 §3.3) ----
(struct new-session-ticket12 (lifetime-hint ticket) #:transparent)
(define (encode-new-session-ticket12 m)
  (encode-handshake HS-NEW-SESSION-TICKET
                    (bytes-append (u32 (new-session-ticket12-lifetime-hint m))
                                  (vec 2 (new-session-ticket12-ticket m)))))
(define (decode-new-session-ticket12 body)
  (define c (open-cursor body "NewSessionTicket"))
  (define hint (read-u32 c))
  (define ticket (read-vec c 2))
  (expect-end c)
  (new-session-ticket12 hint ticket))

;; ---- KeyUpdate (RFC 8446 §4.6.3) ----
(struct key-update (request?) #:transparent)
(define (encode-key-update m) (encode-handshake HS-KEY-UPDATE (u8 (if (key-update-request? m) 1 0))))
(define (decode-key-update body)
  (define c (open-cursor body "KeyUpdate"))
  (define r (read-u8 c))
  (expect-end c)
  (unless (<= r 1) (tls-fail ALERT-ILLEGAL-PARAMETER "KeyUpdate with an unknown request_update"))
  (key-update (= r 1)))

;; ---- CertificateRequest, TLS 1.3 form (RFC 8446 §4.3.2) ----
(struct certificate-request13 (context extensions) #:transparent)
(define (encode-certificate-request13 m)
  (encode-handshake HS-CERTIFICATE-REQUEST
                    (bytes-append (vec 1 (certificate-request13-context m))
                                  (encode-extensions (certificate-request13-extensions m)))))
(define (decode-certificate-request13 body)
  (define c (open-cursor body "CertificateRequest"))
  (define ctx (read-vec c 1))
  (define exts (decode-extensions (read-sub c 2 "extensions") "CertificateRequest"))
  (expect-end c)
  (certificate-request13 ctx exts))

;; ---- CertificateRequest, TLS 1.2 form (RFC 5246 §7.4.4) ----
(struct certificate-request12 (cert-types sigalgs ca-names) #:transparent)
(define (encode-certificate-request12 m)
  (encode-handshake
   HS-CERTIFICATE-REQUEST
   (bytes-append (vec 1 (apply bytes (certificate-request12-cert-types m)))
                 (vec 2 (u16-list->bytes (certificate-request12-sigalgs m)))
                 (vec 2 (bytes-join (for/list ([n (in-list (certificate-request12-ca-names m))]) (vec 2 n)))))))
(define (decode-certificate-request12 body)
  (define c (open-cursor body "CertificateRequest"))
  (define types (read-u8-list (read-sub c 1 "certificate_types")))
  (define sigalgs (read-u16-list (read-sub c 2 "supported_signature_algorithms")))
  (define names (read-vec-list (read-sub c 2 "certificate_authorities") 2))
  (expect-end c)
  (certificate-request12 types sigalgs names))

;; ---- ServerKeyExchange (RFC 5246 §7.4.3, RFC 8422 §5.4) ----
;; params: the key-exchange parameters as sent (the signed bytes) with their
;; parsed form: (ecdhe-params group public) or (dhe-params p g public)
(struct ecdhe-params (group public) #:transparent)
(struct dhe-params (p g public) #:transparent)
(struct server-key-exchange (params params-raw scheme signature) #:transparent)
(define (encode-kx-params p)
  (cond
    [(ecdhe-params? p)
     (bytes-append (u8 3) (u16 (ecdhe-params-group p)) (vec 1 (ecdhe-params-public p)))]
    [else
     (bytes-append (vec 2 (dhe-params-p p)) (vec 2 (dhe-params-g p)) (vec 2 (dhe-params-public p)))]))
(define (encode-server-key-exchange params scheme signature)
  (encode-handshake HS-SERVER-KEY-EXCHANGE
                    (bytes-append (encode-kx-params params) (u16 scheme) (vec 2 signature))))
;; kx: 'ecdhe or 'dhe, from the negotiated cipher suite
(define (decode-server-key-exchange body kx)
  (define c (open-cursor body "ServerKeyExchange"))
  (define start (cursor-pos c))
  (define params
    (case kx
      [(ecdhe)
       (define curve-type (read-u8 c))
       (unless (= curve-type 3) (tls-fail ALERT-ILLEGAL-PARAMETER "ServerKeyExchange: not a named curve"))
       (define group (read-u16 c))
       (define public (read-vec c 1))
       (ecdhe-params group public)]
      [else
       (define p (read-vec c 2))
       (define g (read-vec c 2))
       (define ys (read-vec c 2))
       (dhe-params p g ys)]))
  (define raw (subbytes body start (cursor-pos c)))
  (define scheme (read-u16 c))
  (define sig (read-vec c 2))
  (expect-end c)
  (server-key-exchange params raw scheme sig))
;; the content a ServerKeyExchange signature covers (RFC 5246 §7.4.3)
(define (server-key-exchange-signed-content client-random server-random params-raw)
  (bytes-append client-random server-random params-raw))

;; ---- ClientKeyExchange (RFC 5246 §7.4.7, RFC 8422 §5.7) ----
(struct client-key-exchange (public) #:transparent)
(define (encode-client-key-exchange m kx)
  (encode-handshake HS-CLIENT-KEY-EXCHANGE
                    (vec (if (eq? kx 'ecdhe) 1 2) (client-key-exchange-public m))))
(define (decode-client-key-exchange body kx)
  (define c (open-cursor body "ClientKeyExchange"))
  (define public (read-vec c (if (eq? kx 'ecdhe) 1 2)))
  (expect-end c)
  (client-key-exchange public))

;; ---- CertificateStatus (RFC 6066 §8) ----
(struct certificate-status (ocsp) #:transparent)
(define (encode-certificate-status m)
  (encode-handshake HS-CERTIFICATE-STATUS (bytes-append (u8 1) (vec 3 (certificate-status-ocsp m)))))
(define (decode-certificate-status body)
  (define c (open-cursor body "CertificateStatus"))
  (define type (read-u8 c))
  (unless (= type 1) (tls-fail ALERT-ILLEGAL-PARAMETER "CertificateStatus with a status type other than ocsp"))
  (define resp (read-vec c 3))
  (expect-end c)
  (certificate-status resp))

;; ---- empty messages ----
(define (encode-server-hello-done) (encode-handshake HS-SERVER-HELLO-DONE #""))
(define (encode-hello-request) (encode-handshake HS-HELLO-REQUEST #""))
(define (check-empty-body body label)
  (unless (zero? (bytes-length body)) (decode-fail (format "~a with a body" label))))

;; the synthetic message that replaces ClientHello1 in the transcript after a
;; HelloRetryRequest (RFC 8446 §4.4.1)
(define (encode-message-hash hash) (encode-handshake HS-MESSAGE-HASH hash))

;; =====================================================================
;; Alerts
;; =====================================================================
(define (encode-alert level description) (bytes level description))
;; -> (values level description)
(define (decode-alert body)
  (unless (= (bytes-length body) 2) (decode-fail "alert is not two bytes"))
  (values (bytes-ref body 0) (bytes-ref body 1)))
