#lang racket/base

;; Self-contained TLS 1.3 session tickets for the server (RFC 8446 §4.6.1):
;; the session is encrypted under the server's ticket key and sent to the
;; client as the ticket, so resumption needs no table on the server. A
;; ticket that does not open under the current key is ignored, and the
;; handshake proceeds without resumption.
;;
;; ticket = nonce(12) || AES-256-GCM(key, nonce, aad = "", payload)
;; payload = suite(2) issued-ms(8) lifetime(4) alpn<1> server-name<2>
;;           peer-certs<3 of <3>> psk<1>

(require "codec.rkt"
         "../rktcrypto-ffi.rkt")

(provide (struct-out ticket13)
         seal-ticket13
         open-ticket13
         TICKET-KEY-LENGTH)

(define TICKET-AEAD AEAD-AES256-GCM)
(define TICKET-KEY-LENGTH 32)
(define TICKET-NONCE-LENGTH 12)

(struct ticket13 (suite psk issued-ms lifetime alpn server-name peer-certs) #:transparent)

(define (ticket13->bytes t)
  (bytes-append (u16 (ticket13-suite t))
                (u64 (ticket13-issued-ms t))
                (u32 (ticket13-lifetime t))
                (vec 1 (or (ticket13-alpn t) #""))
                (vec 2 (let ([n (ticket13-server-name t)]) (if n (string->bytes/utf-8 n) #"")))
                (vec 3 (bytes-join (for/list ([d (in-list (ticket13-peer-certs t))]) (vec 3 d))))
                (vec 1 (ticket13-psk t))))

;; -> ticket13, or #f when the bytes are not a payload this module wrote
(define (bytes->ticket13 bs)
  (with-handlers ([tls-failure? (lambda (e) #f)])
    (define c (open-cursor bs "ticket"))
    (define suite (read-u16 c))
    (define issued (read-uint c 8))
    (define lifetime (read-u32 c))
    (define alpn (read-vec c 1))
    (define name (read-vec c 2))
    (define certs (read-vec-list (read-sub c 3 "ticket peer certificates") 3))
    (define psk (read-vec c 1))
    (expect-end c)
    (ticket13 suite psk issued lifetime
              (if (zero? (bytes-length alpn)) #f alpn)
              (if (zero? (bytes-length name)) #f (bytes->string/utf-8 name #\?))
              certs)))

;; `nonce` is 12 fresh random bytes
(define (seal-ticket13 key nonce t)
  (bytes-append nonce (or (aead-seal TICKET-AEAD key nonce #"" (ticket13->bytes t))
                          (error 'seal-ticket13 "AEAD seal failed"))))

;; -> ticket13 or #f
(define (open-ticket13 key bs)
  (and (> (bytes-length bs) (+ TICKET-NONCE-LENGTH (rktcrypto_aead_tag_size TICKET-AEAD)))
       (let ([pt (aead-open TICKET-AEAD key (subbytes bs 0 TICKET-NONCE-LENGTH) #"" (subbytes bs TICKET-NONCE-LENGTH))])
         (and pt (bytes->ticket13 pt)))))
