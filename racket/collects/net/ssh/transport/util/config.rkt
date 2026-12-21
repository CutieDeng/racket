#lang racket/base
;; Configuration of the transport: algorithms in order of preference, limits, rekeying.

(require "../../crypto/util/packet.rkt")

(provide (struct-out transport-config)
         make-transport-config
         kex-names host-key-names compression-names
         (struct-out kex-method) kex-method-of
         gex-group-sizes)

;; exchange: for ssh-crypto; hash; style of the public values and the secret:
;;   'ec: strings, secret an mpint; 'hybrid: strings, secret a string; 'dh: mpints;
;;   'gex: mpints as 'dh, but the group comes from the server (RFC 4419) rather than the name, so
;;   `exchange` is #f and the exchange hash carries the requested sizes and the group as well
(struct kex-method (exchange hash style))
(define methods
  (hash "mlkem768x25519-sha256" (kex-method 'mlkem768x25519 'sha256 'hybrid)
        "sntrup761x25519-sha512" (kex-method 'sntrup761x25519 'sha512 'hybrid)
        "sntrup761x25519-sha512@openssh.com" (kex-method 'sntrup761x25519 'sha512 'hybrid)
        "mlkem768nistp256-sha256" (kex-method 'mlkem768p256 'sha256 'hybrid)
        "curve25519-sha256" (kex-method 'x25519 'sha256 'ec)
        "curve25519-sha256@libssh.org" (kex-method 'x25519 'sha256 'ec)
        "ecdh-sha2-nistp256" (kex-method 'p256 'sha256 'ec)
        "ecdh-sha2-nistp384" (kex-method 'p384 'sha384 'ec)
        "ecdh-sha2-nistp521" (kex-method 'p521 'sha512 'ec)
        "diffie-hellman-group-exchange-sha256" (kex-method #f 'sha256 'gex)
        "diffie-hellman-group18-sha512" (kex-method 'modp8192 'sha512 'dh)
        "diffie-hellman-group16-sha512" (kex-method 'modp4096 'sha512 'dh)
        "diffie-hellman-group14-sha256" (kex-method 'modp2048 'sha256 'dh)))
(define (kex-method-of name) (hash-ref methods name))

(define kex-names '("mlkem768x25519-sha256" "sntrup761x25519-sha512" "sntrup761x25519-sha512@openssh.com"
                    "mlkem768nistp256-sha256"
                    "curve25519-sha256" "curve25519-sha256@libssh.org"
                    "ecdh-sha2-nistp256" "ecdh-sha2-nistp384" "ecdh-sha2-nistp521"
                    "diffie-hellman-group-exchange-sha256"
                    "diffie-hellman-group16-sha512" "diffie-hellman-group18-sha512"
                    "diffie-hellman-group14-sha256"))
(define host-key-names
  '("ssh-mldsa44-ed25519-cert" "ssh-mldsa87-p384-cert"
    "ssh-ed25519-cert-v01@openssh.com" "ecdsa-sha2-nistp256-cert-v01@openssh.com" "ecdsa-sha2-nistp384-cert-v01@openssh.com"
    "ecdsa-sha2-nistp521-cert-v01@openssh.com" "rsa-sha2-512-cert-v01@openssh.com" "rsa-sha2-256-cert-v01@openssh.com"
    "ssh-mldsa44-ed25519" "ssh-mldsa87-p384"
    "ssh-ed25519" "ecdsa-sha2-nistp256" "ecdsa-sha2-nistp384" "ecdsa-sha2-nistp521" "rsa-sha2-512" "rsa-sha2-256"))
(define compression-names '("none" "zlib@openssh.com"))

;; The prime sizes a server will serve for the group exchange, largest first. Each is an RFC 3526 MODP
;; group with generator 2, which openssl/private/tls/crypto derives; they are safe primes, as RFC 4419
;; asks for. A server picks from this list rather than from a file of its own primes (OpenSSH's moduli).
(define gex-group-sizes '(8192 4096 3072 2048))

;; software: the identification after "SSH-2.0-"
;; kex, host-keys, ciphers, macs, compression: names in order of preference. For a server, host-keys is
;;   ignored: the keys it has decide.
;; max-packet: largest packet_length accepted; banner-limit: bytes a server may send before its
;;   identification line; max-inflated: largest payload after decompression
;; min-rsa-bits: shorter RSA host keys are refused
;; gex-bits: for diffie-hellman-group-exchange-sha256, the (min preferred max) prime sizes a client
;;   asks for and a server will serve; a group outside min..max is refused on both sides
;; rekey-bytes, rekey-packets (either direction), rekey-seconds (#f: never): when to exchange keys again
(struct transport-config (software kex host-keys ciphers macs compression max-packet banner-limit max-inflated
                                   min-rsa-bits gex-bits rekey-bytes rekey-packets rekey-seconds)
  #:transparent)

(define (make-transport-config #:software [software "Racket_net_ssh"]
                               #:kex [kex kex-names]
                               #:host-keys [host-keys host-key-names]
                               #:ciphers [ciphers cipher-names]
                               #:macs [macs mac-names]
                               #:compression [compression '("none")]
                               #:max-packet [max-packet 262144]
                               #:banner-limit [banner-limit 65536]
                               #:max-inflated [max-inflated 262144]
                               #:min-rsa-bits [min-rsa-bits 2048]
                               #:gex-bits [gex-bits '(2048 3072 8192)]
                               #:rekey-bytes [rekey-bytes (expt 2 30)]
                               #:rekey-packets [rekey-packets (expt 2 31)]
                               #:rekey-seconds [rekey-seconds 3600])
  (define who 'make-transport-config)
  (define (check-names what names known)
    (unless (and (list? names) (pair? names)) (raise-arguments-error who "expected a nonempty list of names" what names))
    (for ([n names]) (unless (member n known) (raise-arguments-error who "unknown algorithm" what n))))
  (check-names "kex" kex kex-names)
  (check-names "host-keys" host-keys host-key-names)
  (check-names "ciphers" ciphers cipher-names)
  (check-names "macs" macs mac-names)
  (check-names "compression" compression compression-names)
  ;; RFC 4253 §4.2: printable US-ASCII, no space or minus in the software version
  (unless (and (string? software) (regexp-match? #px"^[!-,.-~]{1,200}$" software))
    (raise-argument-error who "a software version: printable ASCII without spaces and minus signs" software))
  (for ([v (list max-packet banner-limit max-inflated rekey-bytes rekey-packets)]) (unless (exact-positive-integer? v) (raise-argument-error who "exact-positive-integer?" v)))
  (unless (>= max-packet 35000) (raise-argument-error who "a packet limit of at least 35000 (RFC 4253 §6.1)" max-packet))
  ;; a sequence number may not repeat under one key
  (unless (<= rekey-packets (expt 2 31)) (raise-argument-error who "at most 2^31 packets" rekey-packets))
  (unless (or (not rekey-seconds) (and (real? rekey-seconds) (positive? rekey-seconds))) (raise-argument-error who "(or/c #f positive real)" rekey-seconds))
  ;; The middle value is what a client asks the server to aim for, and needs to be no group of this
  ;; library's: a server answers with the group of its own that comes closest, and ignores this value
  ;; of its own configuration. 2048 is the smallest prime this library will take, where RFC 4419 2
  ;; allows 1024.
  (unless (and (list? gex-bits) (= 3 (length gex-bits)) (andmap exact-positive-integer? gex-bits)
               (apply <= gex-bits) (>= (car gex-bits) 2048) (<= (caddr gex-bits) 8192))
    (raise-argument-error who "(list min preferred max), rising, at least 2048 and at most 8192" gex-bits))
  (transport-config software kex host-keys ciphers macs compression max-packet banner-limit max-inflated
                    min-rsa-bits gex-bits rekey-bytes rekey-packets rekey-seconds))
