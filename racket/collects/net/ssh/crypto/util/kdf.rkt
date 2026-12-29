#lang racket/base
;; The exchange hash and the keys made from it (RFC 4253 §7.2, §8; RFC 5656 §4).

(require "interface.rkt"
         "../../wire/util/codec.rkt")

(provide exchange-hash
         derive-key)

;; versions: identification lines without CR LF; kexinits: whole payloads; the public values and the
;; secret already encoded as the exchange method says (string or mpint)
;; group: empty for an exchange whose group the method's name fixes; the group exchange (RFC 4419 3)
;; puts the sizes the client asked for and the group the server served here, between the host key and
;; the public values
(define (exchange-hash c hash #:client-version v-c #:server-version v-s #:client-kexinit i-c #:server-kexinit i-s
                       #:host-key k-s #:group [group #""] #:client-public q-c #:server-public q-s #:secret k)
  ((ssh-crypto-digest c) hash (bytes-append (sstring v-c) (sstring v-s) (sstring i-c) (sstring i-s) (sstring k-s)
                                            group q-c q-s k)))

;; letter: #"A" .. #"F"; k: the encoded secret
(define (derive-key c hash k h letter session-id len)
  (define digest (ssh-crypto-digest c))
  (define prefix (bytes-append k h))
  (let loop ([acc (digest hash (bytes-append prefix letter session-id))])
    (if (>= (bytes-length acc) len)
        (subbytes acc 0 len)
        (loop (bytes-append acc (digest hash (bytes-append prefix acc)))))))
