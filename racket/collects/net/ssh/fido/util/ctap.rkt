#lang racket/base
;; CTAP2 requests and answers, the PIN protocols, and how a key of a security device becomes an SSH key.

(require "cbor.rkt"
         "../../crypto/util/interface.rkt"
         "../../wire/util/codec.rkt")

(provide status-text
         status-code
         request
         ;; answers
         auth-data
         (struct-out credential)
         der->ecdsa-blob
         ;; PIN
         pin-exchange
         pin-hash-encrypted
         pin-token
         pin-authenticate)

(define codes
  (hash #x01 'invalid-command #x02 'invalid-parameter #x03 'invalid-length #x05 'timeout #x06 'channel-busy #x11 'cbor-type #x12 'invalid-cbor #x14 'missing-parameter
        #x19 'credential-excluded #x21 'processing #x22 'invalid-credential #x26 'unsupported-algorithm #x27 'operation-denied #x28 'key-store-full #x2B 'unsupported-option
        #x2C 'invalid-option #x2D 'keepalive-cancel #x2E 'no-credentials #x2F 'user-action-timeout #x30 'not-allowed #x31 'pin-invalid #x32 'pin-blocked #x33 'pin-auth-invalid
        #x34 'pin-auth-blocked #x35 'pin-not-set #x36 'pin-required #x37 'pin-policy #x39 'request-too-large #x3A 'action-timeout #x3B 'up-required #x3C 'uv-blocked))
(define (status-code n) (hash-ref codes n n))
(define (status-text n)
  (case (status-code n)
    [(no-credentials) "the device does not have this key"] [(operation-denied) "refused at the device"] [(user-action-timeout action-timeout timeout) "nobody touched the device in time"]
    [(pin-invalid) "wrong PIN"] [(pin-blocked) "the PIN is blocked; the device must be reset"] [(pin-auth-blocked) "too many wrong PINs; take the device out and put it in again"]
    [(pin-not-set) "the device has no PIN"] [(pin-required) "a PIN is needed"] [(key-store-full) "the device has no room for more keys"] [(unsupported-algorithm) "the device does not support this kind of key"]
    [(credential-excluded) "the device has such a key already"]
    [else (format "device error ~a" (status-code n))]))

;; the request's bytes; parameters: hash, or #f for none; entries that are #f are left out
(define (request command parameters)
  (bytes-append (bytes command)
                (if parameters (cbor-encode (for/hash ([(k v) (in-hash parameters)] #:unless (eq? v 'absent)) (values k v))) #"")))

;; id: bytes; type, key: as in ssh-public; flags, counter: of the authenticator data
(struct credential (id type key))
;; -> (values rp-id-hash flags counter credential-or-#f), or #f four times when malformed
(define (auth-data bs)
  (define n (bytes-length bs))
  (define (bad) (values #f #f #f #f))
  (cond
    [(< n 37) (bad)]
    [else
     (define flags (bytes-ref bs 32))
     (define counter (integer-bytes->integer bs #f #t 33 37))
     (cond
       [(not (bitwise-bit-set? flags 6)) (values (subbytes bs 0 32) flags counter #f)]
       [(< n 55) (bad)]
       [else
        (define len (integer-bytes->integer bs #f #t 53 55))
        (cond
          [(> (+ 55 len) n) (bad)]
          [else
           (define-values (cose end) (cbor-decode bs (+ 55 len)))
           (define c (cose->credential (subbytes bs 55 (+ 55 len)) cose))
           (if c (values (subbytes bs 0 32) flags counter c) (bad))])])]))
(define (coordinates h) (define x (hash-ref h -2 #f)) (define y (hash-ref h -3 #f))
  (and (bytes? x) (bytes? y) (= 32 (bytes-length x) (bytes-length y)) (bytes-append #"\4" x y)))
(provide cose->credential)
(define (cose->credential id h)
  (and (hash? h)
       (cond
         [(and (equal? 2 (hash-ref h 1 #f)) (equal? 1 (hash-ref h -1 #f)) (coordinates h))
          => (lambda (p) (credential id "sk-ecdsa-sha2-nistp256@openssh.com" (list 'p256 p)))]
         [(and (equal? 1 (hash-ref h 1 #f)) (equal? 6 (hash-ref h -1 #f)) (bytes? (hash-ref h -2 #f)) (= 32 (bytes-length (hash-ref h -2))))
          (credential id "sk-ssh-ed25519@openssh.com" (list 'ed25519 (hash-ref h -2)))]
         [else #f])))

;; an ECDSA signature as devices give it (DER: SEQUENCE of two INTEGERs) -> as SSH has it, or #f
(define (der->ecdsa-blob bs)
  (define n (bytes-length bs))
  (define (int at)
    (and (< (add1 at) n) (= 2 (bytes-ref bs at))
         (let* ([len (bytes-ref bs (add1 at))] [end (+ at 2 len)])
           (and (<= 1 len 33) (<= end n) (cons (strip-zeros (subbytes bs (+ at 2) end)) end)))))
  (and (> n 2) (= #x30 (bytes-ref bs 0)) (= (bytes-ref bs 1) (- n 2))
       (let* ([r (int 2)] [s (and r (int (cdr r)))])
         (and s (= (cdr s) n) (<= (bytes-length (car r)) 32) (<= (bytes-length (car s)) 32)
              (bytes-append (mpint-bytes (car r)) (mpint-bytes (car s)))))))

;; ================================ PIN protocols one and two (CTAP 2.1 §6.5)

(define zero-iv (make-bytes 16 0))
(define (hkdf c ikm info)      ; 32 bytes
  (define prk ((ssh-crypto-hmac c) 'sha256 (make-bytes 32 0) ikm))
  ((ssh-crypto-hmac c) 'sha256 prk (bytes-append info (bytes 1))))
;; device-key: COSE key -> (values our-COSE-key encryption-key), or #f twice for a bad key
(define (pin-exchange c protocol device-key)
  (define point (and (hash? device-key) (coordinates device-key)))
  (define-values (priv pub) ((ssh-crypto-kex-generate c) 'p256))
  (define z (and point ((ssh-crypto-kex-shared c) 'p256 priv point)))
  (if z
      (values (hash 1 2 3 -25 -1 1 -2 (subbytes pub 1 33) -3 (subbytes pub 33 65))
              (if (= protocol 1) ((ssh-crypto-digest c) 'sha256 z) (hkdf c z #"CTAP2 AES key")))
      (values #f #f)))
(define (pin-hash-encrypted c protocol key pin)
  (define h (subbytes ((ssh-crypto-digest c) 'sha256 (string->bytes/utf-8 (string-normalize-nfc pin))) 0 16))
  (define iv (if (= protocol 1) zero-iv ((ssh-crypto-random-bytes c) 16)))
  (bytes-append (if (= protocol 1) #"" iv) ((ssh-crypto-cbc-encrypt c) key iv h)))
;; -> the token, or #f when malformed
(define (pin-token c protocol key encrypted)
  (define n (and (bytes? encrypted) (bytes-length encrypted)))
  (cond [(and n (= protocol 1) (memv n '(16 32))) ((ssh-crypto-cbc-decrypt c) key zero-iv encrypted)]
        [(and n (= protocol 2) (= n 48)) ((ssh-crypto-cbc-decrypt c) key (subbytes encrypted 0 16) (subbytes encrypted 16))]
        [else #f]))
(define (pin-authenticate c protocol token message)
  (define h ((ssh-crypto-hmac c) 'sha256 token message))
  (if (= protocol 1) (subbytes h 0 16) h))
