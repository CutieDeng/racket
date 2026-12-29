#lang racket/base

;; TLS record layer: framing, fragmentation and record protection for
;; TLS 1.3 (RFC 8446 §5) and TLS 1.2 (RFC 5246 §6.2; AEAD per RFC 5288 and
;; RFC 7905; AES-CBC with HMAC per RFC 5246 §6.2.3.2, encrypt-then-MAC per
;; RFC 7366).
;;
;; Pure: a reader or a writer is an immutable value holding the cipher, the
;; sequence number and (for the reader) the unconsumed input. Feeding bytes
;; or sealing a payload returns a new value. The AEAD, CBC and HMAC
;; computations run in rktcrypto. Nothing here decides what a record means:
;; the state machines interpret the content types.

(require "../rktcrypto-ffi.rkt"
         "codec.rkt")

(provide (all-defined-out))

;; =====================================================================
;; Ciphers
;; =====================================================================
;; TLS 1.3: one AEAD key and IV; the nonce is the IV XOR the sequence number
(struct cipher13 (aead key iv) #:transparent)
;; TLS 1.2 AEAD: GCM carries an 8-byte explicit nonce in each record after a
;; 4-byte fixed IV; ChaCha20-Poly1305 XORs the 12-byte fixed IV with the
;; sequence number (RFC 7905) and sends no explicit nonce
(struct cipher12-aead (aead key fixed-iv) #:transparent)
;; TLS 1.2 AES-CBC with HMAC; etm? selects encrypt-then-MAC framing
(struct cipher12-cbc (key mac-key mac-alg etm?) #:transparent)

(define (cipher12-aead-explicit-nonce? c)
  (not (eqv? (cipher12-aead-aead c) AEAD-CHACHA20-POLY1305)))

(define MAX-PLAINTEXT 16384)                   ; RFC 8446 §5.1, RFC 5246 §6.2.1
;; the largest record body accepted: 2^14 + 256 under TLS 1.3 (RFC 8446
;; §5.2), 2^14 + 2048 under TLS 1.2 (RFC 5246 §6.2.3)
(define (max-ciphertext mode) (if (eq? mode 'tls13) 16640 18432))

(struct record (type payload) #:transparent)

;; =====================================================================
;; TLS 1.2 record protection
;; =====================================================================
;; additional data / MAC header: seq(8) type(1) version(2) length(2)
(define (aad12 seq type len)
  (bytes-append (u64 seq) (u8 type) (u16 VERSION-TLS12) (u16 len)))
;; RFC 7905: nonce = fixed IV XOR (0^32 || seq)
(define (xor-iv fixed seq)
  (define n (bytes-copy fixed))
  (define s (u64 seq))
  (for ([i (in-range 8)])
    (bytes-set! n (+ 4 i) (bitwise-xor (bytes-ref n (+ 4 i)) (bytes-ref s i))))
  n)

;; HMAC whose number of hash compressions depends only on `max-len`, an
;; upper bound on the message length, not on the actual length: the
;; Lucky 13 countermeasure for the MAC-then-encrypt path, where the message
;; length is the record length minus the secret padding length. The inner
;; hash takes 1 + ceil((len + 1 + L) / B) compressions (B block, L length
;; field); after the real computation the shortfall to the maximum is burnt
;; on a throwaway context. The outer hash is fixed-length.
(define (hmac/fixed-blocks alg key msg max-len)
  (define bs (rktcrypto_digest_block_size alg))
  (define ll (if (= bs 128) 16 8))
  (define k (if (> (bytes-length key) bs) (digest alg key) key))
  (define kb (bytes-append k (make-bytes (- bs (bytes-length k)) 0)))
  (define (xor-with c)
    (define o (bytes-copy kb))
    (for ([i (in-range bs)]) (bytes-set! o i (bitwise-xor (bytes-ref kb i) c)))
    o)
  (define inner (digest-parts alg (list (xor-with #x36) msg)))
  (define (blocks n) (quotient (+ n 1 ll bs -1) bs))
  (digest-burn alg (max 0 (- (blocks max-len) (blocks (bytes-length msg)))))
  (digest-parts alg (list (xor-with #x5c) inner)))

;; AES-CBC with HMAC, two framings (RFC 7366 encrypt-then-MAC when etm?):
;;   EtM: IV(16) || CBC(fragment || padding) || MAC, MAC over
;;        aad(len(IV || ciphertext)) || IV || ciphertext: the MAC covers only
;;        public-length data, so verification time does not depend on the
;;        padding, which is examined only after the MAC verified.
;;   MtE: IV(16) || CBC(fragment || MAC || padding || padding_length), MAC over
;;        aad(len(fragment)) || fragment. The padding check scans a fixed
;;        256-byte window with no data-dependent branches, a MAC is always
;;        computed, and its compression count is equalized to the record's
;;        maximum (hmac/fixed-blocks).
;; `iv` is the 16-byte random IV for this record.
(define (cbc-seal c seq type frag iv)
  (define key (cipher12-cbc-key c))
  (define mac-key (cipher12-cbc-mac-key c))
  (define mac-alg (cipher12-cbc-mac-alg c))
  (define (pad bs)                                ; bs || padding, a multiple of 16
    (define padlen (- 15 (modulo (bytes-length bs) 16)))     ; 0..15
    (bytes-append bs (make-bytes (add1 padlen) padlen)))
  (define (encrypt padded)
    (define out (make-bytes (bytes-length padded)))
    (rktcrypto_aes_cbc_encrypt key (bytes-length key) iv padded out (bytes-length padded))
    out)
  (cond
    [(cipher12-cbc-etm? c)
     (define ct (bytes-append iv (encrypt (pad frag))))
     (bytes-append ct (hmac mac-alg mac-key (bytes-append (aad12 seq type (bytes-length ct)) ct)))]
    [else
     (define mac (hmac mac-alg mac-key (bytes-append (aad12 seq type (bytes-length frag)) frag)))
     (bytes-append iv (encrypt (pad (bytes-append frag mac))))]))

;; -> the fragment, or #f when the padding or the MAC is wrong
(define (cbc-open c seq type body)
  (define key (cipher12-cbc-key c))
  (define mac-key (cipher12-cbc-mac-key c))
  (define mac-alg (cipher12-cbc-mac-alg c))
  (define mac-len (digest-size mac-alg))
  (define n (bytes-length body))
  (define (decrypt iv ct)
    (define pt (make-bytes (bytes-length ct)))
    (rktcrypto_aes_cbc_decrypt key (bytes-length key) iv ct pt (bytes-length ct))
    pt)
  ;; the padding length is the last byte; every byte in the last padlen+1
  ;; positions must equal it; a fixed 256-byte window is scanned, each
  ;; position masked by whether it lies inside the padding
  (define (padding-ok? pt)
    (define ptlen (bytes-length pt))
    (define padlen (bytes-ref pt (sub1 ptlen)))
    (define in-range? (<= (+ padlen 1) ptlen))
    (define start (max 0 (- ptlen 256)))
    (define bad
      (for/fold ([bad 0]) ([i (in-range start ptlen)])
        (define inside (if (>= i (- ptlen padlen 1)) #xff 0))
        (bitwise-ior bad (bitwise-and inside (bitwise-xor (bytes-ref pt i) padlen)))))
    (and in-range? (zero? bad) padlen))
  (cond
    [(cipher12-cbc-etm? c)
     (and (>= n (+ 16 16 mac-len))
          (let* ([ct (subbytes body 0 (- n mac-len))]
                 [got-mac (subbytes body (- n mac-len))]
                 [exp-mac (hmac mac-alg mac-key (bytes-append (aad12 seq type (bytes-length ct)) ct))])
            (and (ct-equal? got-mac exp-mac)
                 (zero? (modulo (bytes-length ct) 16))
                 (let* ([pt (decrypt (subbytes ct 0 16) (subbytes ct 16))]
                        [padlen (padding-ok? pt)])
                   (and padlen (subbytes pt 0 (- (bytes-length pt) padlen 1)))))))]
    [else
     (and (>= n (+ 16 16)) (zero? (modulo n 16))
          (>= (- n 16) (+ mac-len 1))              ; room for the MAC and the padding length byte
          (let* ([pt (decrypt (subbytes body 0 16) (subbytes body 16))]
                 [ptlen (bytes-length pt)]
                 [padlen (padding-ok? pt)]
                 [len-ok? (and padlen (<= (+ padlen 1 mac-len) ptlen))]
                 [frag-len (if len-ok? (- ptlen padlen 1 mac-len) (max 0 (- ptlen mac-len)))]
                 [frag (subbytes pt 0 frag-len)]
                 [got-mac (subbytes pt frag-len (+ frag-len mac-len))]
                 ;; the MAC input is 13 + frag-len bytes; frag-len is at most
                 ;; ptlen - mac-len, and the compression count is equalized to that
                 [exp-mac (hmac/fixed-blocks mac-alg mac-key (bytes-append (aad12 seq type frag-len) frag)
                                             (+ 13 (- ptlen mac-len)))]
                 [mac-ok? (ct-equal? got-mac exp-mac)])
            (and len-ok? mac-ok? frag)))]))

;; one whole TLS 1.2 record (header included) for payload[start, end);
;; `random` supplies the CBC IV. An AEAD record is sealed straight from the
;; payload into the record buffer: no intermediate copy.
(define (seal12 c seq type payload start end random)
  (define len (- end start))
  (cond
    [(cipher12-cbc? c) (plaintext-record type (cbc-seal c seq type (subbytes payload start end) (random 16)))]
    [else
     (define aead (cipher12-aead-aead c))
     (define key (cipher12-aead-key c))
     (define tag (rktcrypto_aead_tag_size aead))
     (define a (aad12 seq type len))
     (define explicit? (cipher12-aead-explicit-nonce? c))
     (define body-len (+ (if explicit? 8 0) len tag))
     (define out (make-bytes (+ 5 body-len)))
     (write-record-header! out type body-len)
     (define nonce
       (cond
         [explicit? (define explicit (u64 seq))
                    (bytes-copy! out 5 explicit)
                    (bytes-append (cipher12-aead-fixed-iv c) explicit)]
         [else (xor-iv (cipher12-aead-fixed-iv c) seq)]))
     (unless (aead-seal! aead key nonce a payload start end out (if explicit? 13 5))
       (error 'record "AEAD seal failed"))
     out]))

;; -> the fragment of a whole record (header included), or #f when
;; authentication fails
(define (open12 c seq type whole)
  (cond
    [(cipher12-cbc? c) (cbc-open c seq type (subbytes whole 5))]
    [else
     (define aead (cipher12-aead-aead c))
     (define key (cipher12-aead-key c))
     (define tag (rktcrypto_aead_tag_size aead))
     (define end (bytes-length whole))
     (define explicit? (cipher12-aead-explicit-nonce? c))
     (define start (if explicit? 13 5))
     (and (>= end (+ start tag))
          (let ([nonce (if explicit?
                           (bytes-append (cipher12-aead-fixed-iv c) (subbytes whole 5 13))
                           (xor-iv (cipher12-aead-fixed-iv c) seq))])
            (aead-open/range aead key nonce (aad12 seq type (- end start tag)) whole start end)))]))

;; =====================================================================
;; Writer
;; =====================================================================
;; cipher: #f (plaintext), cipher13, cipher12-aead or cipher12-cbc
(struct writer (cipher seq) #:transparent)
(define plaintext-writer (writer #f 0))
;; installing a cipher restarts the sequence number (RFC 8446 §5.3, RFC 5246 §6.1)
(define (writer-with-cipher w cipher) (writer cipher 0))

(define (write-record-header! out type len)
  (bytes-set! out 0 type) (bytes-set! out 1 3) (bytes-set! out 2 3)
  (bytes-set! out 3 (arithmetic-shift len -8)) (bytes-set! out 4 (bitwise-and len 255)))
(define (plaintext-record type payload)
  (define out (make-bytes (+ 5 (bytes-length payload))))
  (write-record-header! out type (bytes-length payload))
  (bytes-copy! out 5 payload)
  out)
(define (plaintext-record/range type payload start end)
  (define out (make-bytes (+ 5 (- end start))))
  (write-record-header! out type (- end start))
  (bytes-copy! out 5 payload start end)
  out)

;; one record for payload[start, end) -> (values record-bytes writer*)
(define (seal-one w type payload start end random)
  (define c (writer-cipher w))
  (define seq (writer-seq w))
  (cond
    [(not c) (values (plaintext-record/range type payload start end) w)]
    [(cipher13? c)
     ;; TLSInnerPlaintext = content || type, no padding; outer type application_data
     (define inner (make-bytes (add1 (- end start))))
     (bytes-copy! inner 0 payload start end)
     (bytes-set! inner (- end start) type)
     (values (tls13-seal (cipher13-aead c) (cipher13-key c) (cipher13-iv c) seq inner)
             (writer c (add1 seq)))]
    [else
     (values (seal12 c seq type payload start end random)
             (writer c (add1 seq)))]))

;; -> (values (listof bytes) writer*): the records carrying `payload`, split
;; into fragments of at most 2^14 bytes, each sealed straight from `payload`.
;; `random` : n -> bytes, used for CBC IVs.
(define (writer-seal* w type payload [random #f])
  (define n (bytes-length payload))
  (cond
    [(<= n MAX-PLAINTEXT)
     (define-values (rec w*) (seal-one w type payload 0 n random))
     (values (list rec) w*)]
    [else
     (let loop ([off 0] [w w] [acc '()])
       (cond
         [(>= off n) (values (reverse acc) w)]
         [else
          (define end (min n (+ off MAX-PLAINTEXT)))
          (define-values (rec w*) (seal-one w type payload off end random))
          (loop end w* (cons rec acc))]))]))
;; the same, the records joined into one byte string
(define (writer-seal w type payload [random #f])
  (define-values (recs w*) (writer-seal* w type payload random))
  (values (if (and (pair? recs) (null? (cdr recs))) (car recs) (bytes-join recs)) w*))

;; =====================================================================
;; Reader
;; =====================================================================
;; mode: 'tls13 or 'tls12 (the record size limit and, under a cipher13, the
;; TLS 1.3 plaintext rules); buf/start: the unconsumed input;
;; handshake-done?: TLS 1.3 application keys installed, so a plaintext
;; ChangeCipherSpec is no longer tolerated
(struct reader (mode cipher seq buf start handshake-done?) #:transparent)
(define (make-reader mode) (reader mode #f 0 #"" 0 #f))
(define (reader-with-cipher r cipher) (struct-copy reader r [cipher cipher] [seq 0]))
(define (reader-with-mode r mode) (struct-copy reader r [mode mode]))
(define (reader-finish-handshake r) (struct-copy reader r [handshake-done? #t]))
(define (reader-pending-length r) (- (bytes-length (reader-buf r)) (reader-start r)))
(define (reader-pending r) (subbytes (reader-buf r) (reader-start r)))

(define (reader-feed r bs)
  (cond
    [(zero? (bytes-length bs)) r]
    [(zero? (reader-pending-length r)) (struct-copy reader r [buf bs] [start 0])]
    [else (struct-copy reader r [buf (bytes-append (reader-pending r) bs)] [start 0])]))

;; TLSInnerPlaintext -> (values content-type content): strip the zero
;; padding, then the content-type byte
(define (strip-inner inner)
  (let loop ([i (sub1 (bytes-length inner))])
    (cond
      [(< i 0) (tls-fail ALERT-UNEXPECTED-MESSAGE "record without a content type")]
      [(zero? (bytes-ref inner i)) (loop (sub1 i))]
      [(> i MAX-PLAINTEXT) (tls-fail ALERT-RECORD-OVERFLOW "record_overflow")]
      [else (values (bytes-ref inner i) (subbytes inner 0 i))])))

;; one whole raw record (header included) -> (values record seq*) under the
;; reader's cipher
(define (open-record r type whole)
  (define c (reader-cipher r))
  (define seq (reader-seq r))
  (cond
    [(not c) (values (record type (subbytes whole 5)) seq)]
    [(cipher13? c)
     (cond
       [(not (= type CT-APPLICATION-DATA))
        ;; RFC 8446 §5: with keys installed every record is protected; the one
        ;; plaintext record still allowed is the middlebox ChangeCipherSpec,
        ;; and only until the handshake completes
        (if (and (= type CT-CHANGE-CIPHER-SPEC) (not (reader-handshake-done? r)) (equal? (subbytes whole 5) CCS-BODY))
            (values (record type (subbytes whole 5)) seq)
            (tls-fail ALERT-UNEXPECTED-MESSAGE
                  (format "unprotected record of type ~a after keys were installed" type)))]
       [else
        (define inner (tls13-open (cipher13-aead c) (cipher13-key c) (cipher13-iv c) seq whole))
        (unless inner (tls-fail ALERT-BAD-RECORD-MAC "bad_record_mac"))
        (define-values (ctype content) (strip-inner inner))
        (values (record ctype content) (add1 seq))])]
    [else
     (define pt (open12 c seq type whole))
     (unless pt (tls-fail ALERT-BAD-RECORD-MAC "bad_record_mac"))
     (when (> (bytes-length pt) MAX-PLAINTEXT) (tls-fail ALERT-RECORD-OVERFLOW "record_overflow"))
     (values (record type pt) (add1 seq))]))

;; -> (values record reader*) for the next whole record in the buffer, or
;; (values #f reader) when more input is needed
(define (reader-next r)
  (define buf (reader-buf r))
  (define start (reader-start r))
  (define have (- (bytes-length buf) start))
  (cond
    [(< have 5) (values #f r)]
    [else
     (define type (bytes-ref buf start))
     (define len (be->int buf (+ start 3) (+ start 5)))
     (when (> len (if (reader-cipher r) (max-ciphertext (reader-mode r)) MAX-PLAINTEXT))
       (tls-fail ALERT-RECORD-OVERFLOW "record_overflow"))
     ;; once keys are in place the record version is fixed at 0x0303 (TLS 1.3
     ;; authenticates the header; a TLS 1.2 header is checked here)
     (when (and (reader-cipher r) (not (and (= (bytes-ref buf (+ start 1)) 3) (= (bytes-ref buf (+ start 2)) 3))))
       (tls-fail ALERT-PROTOCOL-VERSION "record version is not 0x0303"))
     (cond
       [(< have (+ 5 len)) (values #f r)]
       [else
        (define end (+ start 5 len))
        (define-values (rec seq*) (open-record r type (subbytes buf start end)))
        (values rec
                (if (= end (bytes-length buf))
                    (struct-copy reader r [buf #""] [start 0] [seq seq*])
                    (struct-copy reader r [start end] [seq seq*])))])]))
