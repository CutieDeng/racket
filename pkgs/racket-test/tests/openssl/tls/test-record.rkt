#lang racket/base

;; Unit tests for openssl/private/tls/record: plaintext framing and
;; fragmentation, incremental reading, TLS 1.3 protection (checked against
;; the rktcrypto record primitive directly), the TLS 1.3 plaintext rules once
;; keys are installed, TLS 1.2 GCM / ChaCha20-Poly1305 (checked against the
;; raw AEAD with independently built nonces) and AES-CBC in both framings,
;; tampering detection and the size limits.

(require rackunit
         openssl/private/tls/record
         openssl/private/tls/codec
         openssl/private/rktcrypto-ffi)

(define-syntax-rule (failure-of expr)
  (with-handlers ([tls-failure? tls-failure-alert]) expr 'no-failure))

;; every whole record in the reader -> (values records reader*)
(define (drain r)
  (let loop ([r r] [acc '()])
    (define-values (rec r*) (reader-next r))
    (if rec (loop r* (cons rec acc)) (values (reverse acc) r*))))
;; feed `bs` in pieces of `step` bytes, collecting records as they complete
(define (feed-stepwise r bs step)
  (let loop ([off 0] [r r] [acc '()])
    (cond
      [(>= off (bytes-length bs)) (values acc r)]
      [else
       (define end (min (bytes-length bs) (+ off step)))
       (define-values (recs r*) (drain (reader-feed r (subbytes bs off end))))
       (loop end r* (append acc recs))])))
(define (seal-all w type payloads [random #f])
  (for/fold ([out #""] [w w]) ([p (in-list payloads)])
    (define-values (bs w*) (writer-seal w type p random))
    (values (bytes-append out bs) w*)))

;; ---- plaintext ----
(let-values ([(bs w) (writer-seal plaintext-writer CT-HANDSHAKE #"abc")])
  (check-equal? bs (bytes 22 3 3 0 3 97 98 99))
  (check-equal? (writer-seq w) 0))
(let-values ([(bs w) (writer-seal plaintext-writer CT-APPLICATION-DATA (make-bytes 40000 1))])
  (check-equal? (bytes-length bs) (+ 40000 15))                   ; three records
  (check-equal? (be->int bs 3 5) 16384)
  (check-equal? (be->int bs (+ 5 16384 3) (+ 5 16384 5)) 16384)
  (check-equal? (be->int bs (+ 10 32768 3) (+ 10 32768 5)) (- 40000 32768)))
(let-values ([(bs w) (writer-seal plaintext-writer CT-APPLICATION-DATA #"")])
  (check-equal? bs (bytes 23 3 3 0 0)))

(let*-values ([(r0) (make-reader 'tls13)]
              [(bs _) (seal-all plaintext-writer CT-HANDSHAKE (list #"one" #"two" #""))]
              [(recs r1) (drain (reader-feed r0 bs))])
  (check-equal? recs (list (record 22 #"one") (record 22 #"two") (record 22 #"")))
  (check-equal? (reader-pending-length r1) 0)
  (check-equal? (reader-buf r1) #"")
  ;; byte by byte, and in uneven pieces
  (let-values ([(recs r) (feed-stepwise r0 bs 1)]) (check-equal? recs (list (record 22 #"one") (record 22 #"two") (record 22 #""))))
  (let-values ([(recs r) (feed-stepwise r0 bs 7)]) (check-equal? recs (list (record 22 #"one") (record 22 #"two") (record 22 #""))))
  ;; a partial record stays buffered
  (let*-values ([(r) (reader-feed r0 (subbytes bs 0 6))]
                [(rec r) (reader-next r)])
    (check-false rec)
    (check-equal? (reader-pending-length r) 6)
    (let-values ([(recs r) (drain (reader-feed r (subbytes bs 6)))])
      (check-equal? (length recs) 3))))
;; header length limits
(check-equal? (failure-of (reader-next (reader-feed (make-reader 'tls13) (bytes 23 3 3 #x41 1)))) ALERT-RECORD-OVERFLOW)
(check-equal? (failure-of (reader-next (reader-feed (make-reader 'tls13) (bytes 23 3 3 #x41 0)))) 'no-failure)
(check-equal? (failure-of (reader-next (reader-feed (make-reader 'tls12) (bytes 23 3 3 #x48 1)))) ALERT-RECORD-OVERFLOW)
(check-equal? (failure-of (reader-next (reader-feed (make-reader 'tls12) (bytes 23 3 3 #x48 0)))) 'no-failure)
(check-equal? (failure-of (reader-next (reader-feed (reader-with-mode (make-reader 'tls13) 'tls12) (bytes 23 3 3 #x48 0)))) 'no-failure)

;; ---- TLS 1.3 protection ----
(define key13 (random-bytes 16))
(define iv13 (random-bytes 12))
(define c13 (cipher13 AEAD-AES128-GCM key13 iv13))
(define w13 (writer-with-cipher plaintext-writer c13))
(define payloads (list #"handshake" #"app data" (bytes 1 0) #"" (make-bytes 16384 9)))
(define types (list CT-HANDSHAKE CT-APPLICATION-DATA CT-ALERT CT-APPLICATION-DATA CT-APPLICATION-DATA))
(define-values (wire13 w13*)
  (for/fold ([out #""] [w w13]) ([p (in-list payloads)] [t (in-list types)])
    (define-values (bs w*) (writer-seal w t p))
    (values (bytes-append out bs) w*)))
(check-equal? (writer-seq w13*) 5)
;; the same bytes as the primitive sealed in sequence
(check-equal? wire13
              (apply bytes-append
                     (for/list ([p (in-list payloads)] [t (in-list types)] [i (in-naturals)])
                       (tls13-seal AEAD-AES128-GCM key13 iv13 i (bytes-append p (bytes t))))))
(let-values ([(recs r) (drain (reader-feed (reader-with-cipher (make-reader 'tls13) c13) wire13))])
  (check-equal? recs (for/list ([p (in-list payloads)] [t (in-list types)]) (record t p)))
  (check-equal? (reader-seq r) 5))
(let-values ([(recs r) (feed-stepwise (reader-with-cipher (make-reader 'tls13) c13) wire13 1000)])
  (check-equal? (length recs) 5))
;; a flipped ciphertext byte, and a record decrypted out of sequence
(let ([bad (bytes-copy wire13)])
  (bytes-set! bad 9 (bitwise-xor 1 (bytes-ref bad 9)))
  (check-equal? (failure-of (reader-next (reader-feed (reader-with-cipher (make-reader 'tls13) c13) bad))) ALERT-BAD-RECORD-MAC))
(check-equal? (failure-of (reader-next (reader-feed (struct-copy reader (reader-with-cipher (make-reader 'tls13) c13) [seq 1]) wire13)))
              ALERT-BAD-RECORD-MAC)
;; padding is stripped; an all-zero inner plaintext has no content type;
;; an oversize inner content is record_overflow
(let ([r (reader-with-cipher (make-reader 'tls13) c13)])
  (let-values ([(rec r*) (reader-next (reader-feed r (tls13-seal AEAD-AES128-GCM key13 iv13 0 (bytes-append #"x" (bytes 23) (make-bytes 10 0)))))])
    (check-equal? rec (record 23 #"x")))
  (check-equal? (failure-of (reader-next (reader-feed r (tls13-seal AEAD-AES128-GCM key13 iv13 0 (make-bytes 5 0))))) ALERT-UNEXPECTED-MESSAGE)
  (check-equal? (failure-of (reader-next (reader-feed r (tls13-seal AEAD-AES128-GCM key13 iv13 0 (bytes-append (make-bytes 16385 1) (bytes 23))))))
                ALERT-RECORD-OVERFLOW)
  (let-values ([(rec r*) (reader-next (reader-feed r (tls13-seal AEAD-AES128-GCM key13 iv13 0 (bytes-append (make-bytes 16384 1) (bytes 23)))))])
    (check-equal? (bytes-length (record-payload rec)) 16384)))
;; plaintext records once keys are installed: only the middlebox CCS, and
;; only until the handshake is done
(let ([r (reader-with-cipher (make-reader 'tls13) c13)]
      [ccs (plaintext-record CT-CHANGE-CIPHER-SPEC CCS-BODY)])
  (let-values ([(rec r*) (reader-next (reader-feed r ccs))])
    (check-equal? rec (record 20 CCS-BODY))
    (check-equal? (reader-seq r*) 0))
  (check-equal? (failure-of (reader-next (reader-feed (reader-finish-handshake r) ccs))) ALERT-UNEXPECTED-MESSAGE)
  (check-equal? (failure-of (reader-next (reader-feed r (plaintext-record CT-CHANGE-CIPHER-SPEC (bytes 2))))) ALERT-UNEXPECTED-MESSAGE)
  (check-equal? (failure-of (reader-next (reader-feed r (plaintext-record CT-HANDSHAKE #"x")))) ALERT-UNEXPECTED-MESSAGE)
  (check-equal? (failure-of (reader-next (reader-feed r (plaintext-record CT-ALERT (bytes 2 0))))) ALERT-UNEXPECTED-MESSAGE))
;; installing a cipher keeps buffered input and restarts the sequence number
(let*-values ([(enc _) (writer-seal w13 CT-HANDSHAKE #"after")]
              [(r) (reader-feed (make-reader 'tls13) (bytes-append (plaintext-record CT-HANDSHAKE #"before") enc))]
              [(rec1 r) (reader-next r)]
              [(r) (reader-with-cipher r c13)]
              [(rec2 r) (reader-next r)])
  (check-equal? rec1 (record 22 #"before"))
  (check-equal? rec2 (record 22 #"after"))
  (check-equal? (reader-seq r) 1))
(check-equal? (writer-seq (writer-with-cipher w13* c13)) 0)
;; fragmentation under a cipher: three sealed records
(let*-values ([(bs w) (writer-seal w13 CT-APPLICATION-DATA (make-bytes 40000 2))]
              [(recs r) (drain (reader-feed (reader-with-cipher (make-reader 'tls13) c13) bs))])
  (check-equal? (writer-seq w) 3)
  (check-equal? (map (lambda (r) (bytes-length (record-payload r))) recs) '(16384 16384 7232))
  (check-equal? (apply bytes-append (map record-payload recs)) (make-bytes 40000 2)))
;; the other suites
(for ([aead (list AEAD-AES256-GCM AEAD-CHACHA20-POLY1305)])
  (define c (cipher13 aead (random-bytes 32) (random-bytes 12)))
  (let*-values ([(bs w) (seal-all (writer-with-cipher plaintext-writer c) CT-APPLICATION-DATA (list #"a" #"bb"))]
                [(recs r) (drain (reader-feed (reader-with-cipher (make-reader 'tls13) c) bs))])
    (check-equal? recs (list (record 23 #"a") (record 23 #"bb")))))

;; ---- TLS 1.2 AEAD ----
(define gcm-key (random-bytes 16))
(define gcm-fixed (random-bytes 4))
(define gcm (cipher12-aead AEAD-AES128-GCM gcm-key gcm-fixed))
(let*-values ([(bs w) (seal-all (writer-with-cipher plaintext-writer gcm) CT-APPLICATION-DATA (list #"first" #"second"))]
              [(recs r) (drain (reader-feed (reader-with-cipher (make-reader 'tls12) gcm) bs))])
  (check-equal? recs (list (record 23 #"first") (record 23 #"second")))
  (check-equal? (writer-seq w) 2)
  (check-equal? (reader-seq r) 2)
  ;; layout: header, explicit nonce = sequence number, then AEAD(nonce = fixed || explicit, aad = seq type 0303 len)
  (check-equal? (subbytes bs 0 5) (bytes 23 3 3 0 (+ 8 5 16)))
  (check-equal? (subbytes bs 5 13) (u64 0))
  (check-equal? (subbytes bs 13 (+ 13 5 16))
                (aead-seal AEAD-AES128-GCM gcm-key (bytes-append gcm-fixed (u64 0)) (aad12 0 23 5) #"first"))
  (define second (subbytes bs (+ 13 5 16)))
  (check-equal? (subbytes second 5 13) (u64 1))
  (check-equal? (subbytes second 13)
                (aead-seal AEAD-AES128-GCM gcm-key (bytes-append gcm-fixed (u64 1)) (aad12 1 23 6) #"second"))
  ;; tampering, truncation
  (let ([bad (bytes-copy bs)])
    (bytes-set! bad 14 (bitwise-xor 1 (bytes-ref bad 14)))
    (check-equal? (failure-of (reader-next (reader-feed (reader-with-cipher (make-reader 'tls12) gcm) bad))) ALERT-BAD-RECORD-MAC))
  (check-equal? (failure-of (reader-next (reader-feed (reader-with-cipher (make-reader 'tls12) gcm) (bytes 23 3 3 0 7 1 2 3 4 5 6 7))))
                ALERT-BAD-RECORD-MAC))
(define chacha-key (random-bytes 32))
(define chacha-fixed (random-bytes 12))
(define chacha (cipher12-aead AEAD-CHACHA20-POLY1305 chacha-key chacha-fixed))
(let*-values ([(bs w) (seal-all (writer-with-cipher plaintext-writer chacha) CT-HANDSHAKE (list #"fin" #"more"))]
              [(recs r) (drain (reader-feed (reader-with-cipher (make-reader 'tls12) chacha) bs))])
  (check-equal? recs (list (record 22 #"fin") (record 22 #"more")))
  ;; no explicit nonce; nonce = fixed IV xor (0^32 || seq)
  (check-equal? (subbytes bs 0 5) (bytes 22 3 3 0 (+ 3 16)))
  (check-equal? (subbytes bs 5 (+ 5 3 16))
                (aead-seal AEAD-CHACHA20-POLY1305 chacha-key (xor-iv chacha-fixed 0) (aad12 0 22 3) #"fin"))
  (check-equal? (subbytes bs (+ 10 3 16))
                (aead-seal AEAD-CHACHA20-POLY1305 chacha-key (xor-iv chacha-fixed 1) (aad12 1 22 4) #"more")))
(check-equal? (xor-iv (make-bytes 12 0) #x0102) (bytes 0 0 0 0 0 0 0 0 0 0 1 2))
(check-equal? (xor-iv (make-bytes 12 255) 1) (bytes-append (make-bytes 11 255) (bytes 254)))

;; ---- TLS 1.2 AES-CBC with HMAC ----
(define (fixed-iv n) (make-bytes n #x5a))
(for* ([mac-alg (list SHA1 SHA256 SHA384)]
       [key-len '(16 32)]
       [etm? '(#t #f)])
  (define key (random-bytes key-len))
  (define mac-key (random-bytes (digest-size mac-alg)))
  (define c (cipher12-cbc key mac-key mac-alg etm?))
  (define frags (list #"" #"a" (make-bytes 15 1) (make-bytes 16 2) (make-bytes 17 3) (make-bytes 1000 4) (make-bytes 16384 5)))
  (let*-values ([(bs w) (seal-all (writer-with-cipher plaintext-writer c) CT-APPLICATION-DATA frags fixed-iv)]
                [(recs r) (drain (reader-feed (reader-with-cipher (make-reader 'tls12) c) bs))])
    (check-equal? recs (for/list ([f (in-list frags)]) (record 23 f)) (format "cbc ~a ~a ~a" mac-alg key-len etm?))
    (check-equal? (writer-seq w) (length frags))
    (check-equal? (reader-seq r) (length frags)))
  ;; the record body: IV first; every ciphertext a multiple of 16; the MAC
  ;; outside the encryption for EtM, inside for MtE
  (let*-values ([(bs w) (writer-seal (writer-with-cipher plaintext-writer c) CT-APPLICATION-DATA #"hello" fixed-iv)])
    (define body (subbytes bs 5))
    (define mac-len (digest-size mac-alg))
    (check-equal? (subbytes body 0 16) (fixed-iv 16))
    (cond
      [etm?
       (define ct (subbytes body 0 (- (bytes-length body) mac-len)))
       (check-equal? (modulo (- (bytes-length ct) 16) 16) 0)
       (check-equal? (subbytes body (- (bytes-length body) mac-len))
                     (hmac mac-alg mac-key (bytes-append (aad12 0 23 (bytes-length ct)) ct)))
       (check-equal? (bytes-length ct) 32)]                        ; IV + one block ("hello" + 11 padding bytes)
      [else
       (check-equal? (modulo (bytes-length body) 16) 0)
       ;; decrypt and check fragment || MAC || padding
       (define ct (subbytes body 16))
       (define pt (make-bytes (bytes-length ct)))
       (rktcrypto_aes_cbc_decrypt key key-len (subbytes body 0 16) ct pt (bytes-length ct))
       (check-equal? (subbytes pt 0 5) #"hello")
       (check-equal? (subbytes pt 5 (+ 5 mac-len)) (hmac mac-alg mac-key (bytes-append (aad12 0 23 5) #"hello")))
       (define padlen (bytes-ref pt (sub1 (bytes-length pt))))
       (check-equal? (subbytes pt (+ 5 mac-len)) (make-bytes (add1 padlen) padlen))])
    ;; a flipped byte anywhere fails authentication
    (for ([i (list 5 20 (sub1 (bytes-length bs)))])
      (define bad (bytes-copy bs))
      (bytes-set! bad i (bitwise-xor 1 (bytes-ref bad i)))
      (check-equal? (failure-of (reader-next (reader-feed (reader-with-cipher (make-reader 'tls12) c) bad)))
                    ALERT-BAD-RECORD-MAC (format "cbc tamper ~a ~a ~a @~a" mac-alg key-len etm? i)))
    ;; too short to hold IV + block + MAC
    (check-equal? (failure-of (reader-next (reader-feed (reader-with-cipher (make-reader 'tls12) c) (plaintext-record 23 (make-bytes 32 0)))))
                  ALERT-BAD-RECORD-MAC)))
;; hmac/fixed-blocks equals HMAC for every length up to the bound
(for ([alg (list SHA1 SHA256 SHA384)])
  (define k (random-bytes 20))
  (for ([n (in-range 0 300 7)])
    (define m (make-bytes n 3))
    (check-equal? (hmac/fixed-blocks alg k m 300) (hmac alg k m))))
;; MtE: the fragment length is recovered from the padding; a wrong padding
;; byte is rejected
(let* ([c (cipher12-cbc (make-bytes 16 1) (make-bytes 32 2) SHA256 #f)]
       [body (cbc-seal c 0 23 #"payload" (fixed-iv 16))])
  (check-equal? (cbc-open c 0 23 body) #"payload")
  (check-false (cbc-open c 1 23 body))                              ; wrong sequence number
  (check-false (cbc-open c 0 22 body)))                             ; wrong content type

;; ---- byte compatibility with the previous engine's CBC protection ----
;; Each side opens what the other sealed, for every MAC, key size, framing,
;; fragment size and sequence number. (Goes away with rktcrypto-tls12.rkt.)
(dynamic-require 'openssl/private/rktcrypto-tls12 #f)
(define old-ns (module->namespace 'openssl/private/rktcrypto-tls12))
(define old-cbc-seal (eval 'cbc-seal old-ns))
(define old-cbc-open (eval 'cbc-open old-ns))
(for* ([mac-alg (list SHA1 SHA256 SHA384)] [key-len '(16 32)] [etm? '(#t #f)]
       [n '(0 1 15 16 17 1000 16384)] [seq '(0 1 77)])
  (define key (random-bytes key-len))
  (define mac-key (random-bytes (digest-size mac-alg)))
  (define c (cipher12-cbc key mac-key mac-alg etm?))
  (define frag (make-bytes n 42))
  (check-equal? (old-cbc-open key mac-key mac-alg etm? seq 23 (cbc-seal c seq 23 frag (random-bytes 16))) frag
                (format "old opens new: ~a ~a ~a ~a ~a" mac-alg key-len etm? n seq))
  (check-equal? (cbc-open c seq 23 (old-cbc-seal key mac-key mac-alg etm? seq 23 frag)) frag
                (format "new opens old: ~a ~a ~a ~a ~a" mac-alg key-len etm? n seq)))
