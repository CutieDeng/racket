#lang racket/base
;; What a server endpoint sends without a connection (RFC 9000 §6, §8.1, §10.3): Version
;; Negotiation, Retry with an address validation token, Stateless Reset; and the check of a token a
;; client brings back in its Initial. Computation only; keys and randomness come in through the
;; quic-crypto interface and the endpoint's own keys.
;;
;; address: the client's address as bytes (the endpoint encodes it: IP and port for a Retry token,
;; the IP alone for a NEW_TOKEN one, which is for later connections from other ports); tokens are
;; bound to it.

(require "../../wire/util/packet.rkt"
         "../../wire/util/frame.rkt"
         "../../wire/util/error.rkt"
         "../../crypto/util/interface.rkt"
         "../../crypto/util/protection.rkt")

(provide version-negotiation-datagram
         retry-datagram
         refusal-datagram
         make-new-token
         check-token
         check-token*
         RETRY-TOKEN-LIFETIME
         stateless-reset-datagram
         MIN-STATELESS-RESET-SIZE)

;; For a datagram whose long header has a version we do not speak: our versions, and a reserved
;; version 0x?a?a?a?a so clients see that unknown versions are ignored (§6.3, §15).
(define (version-negotiation-datagram crypto client-dcid client-scid)
  (define r ((quic-crypto-random-bytes crypto) 2))
  (define grease (bitwise-ior #x0a0a0a0a (* #x10101010 (bitwise-and (bytes-ref r 0) #x0f))))
  (build-version-negotiation client-scid client-dcid (list QUIC-V1 grease)
                             #:unused (bitwise-and (bytes-ref r 1) #x7f)))

;; For a client's Initial (DCID dcid, SCID client-scid) that a server does not take: an Initial packet
;; with CONNECTION_CLOSE, code CONNECTION_REFUSED (§5.2.2). Much smaller than the Initial it answers.
(define (refusal-datagram crypto dcid client-scid)
  (define-values (client-keys server-keys) (initial-keys crypto dcid))
  (define payload (frames->bytes (list (connection-close #f CONNECTION_REFUSED 0 #""))))
  (define-values (header pn-offset)
    (build-long-header 'initial client-scid ((quic-crypto-random-bytes crypto) 8) 0 1
                       (+ (bytes-length payload) 16)))   ; 16: the AEAD tag
  (protect-packet crypto server-keys header pn-offset 0 payload))

;; ---- tokens: 1 byte kind ('R' for Retry, 'N' for NEW_TOKEN), 8 bytes issue time (ms), and for a
;; Retry token the original Destination Connection ID; sealed under the endpoint's token key with
;; the client's address as aad (crypto/util/protection.rkt)

(define (time->bytes t) (integer->integer-bytes (exact-floor t) 8 #f #t))
(define (exact-floor t) (inexact->exact (floor t)))

;; Retry (§8.1.2, §17.2.5): the client's Initial had DCID odcid and SCID client-scid; the server
;; picks retry-scid, which the client uses as the DCID of its next Initial.
(define (retry-datagram crypto token-key address odcid client-scid retry-scid now)
  (define token (seal-token crypto token-key address (bytes-append #"R" (time->bytes now) odcid)))
  (define r ((quic-crypto-random-bytes crypto) 1))
  (define body (build-retry client-scid retry-scid token #:unused (bitwise-and (bytes-ref r 0) #x0f)))
  (bytes-append body (retry-integrity-tag crypto odcid body)))

;; a token for NEW_TOKEN (§8.1.3), for later connections from the same address
(define (make-new-token crypto token-key address now)
  (seal-token crypto token-key address (bytes-append #"N" (time->bytes now))))

;; how long a Retry token is good for (ms)
(define RETRY-TOKEN-LIFETIME 10000)

;; A token from a client's Initial: #f when it is not ours, not for this address, or older than its
;; lifetime (ms); (list 'retry odcid) for a Retry token; '(new-token) for a NEW_TOKEN token.
(define (check-token crypto token-key address token now
                     #:retry-lifetime [retry-lifetime RETRY-TOKEN-LIFETIME] #:new-token-lifetime [new-lifetime 86400000])
  (define-values (kind odcid issued)
    (check-token* crypto token-key address token now #:retry-lifetime retry-lifetime #:new-token-lifetime new-lifetime))
  (case kind
    [(retry) (list 'retry odcid)]
    [(new-token) '(new-token)]
    [else #f]))

;; The same check with the time the token was issued (ms), for an endpoint that lets a Retry token
;; be used once (RFC 9000 §8.1.4): (values 'retry odcid issued), (values 'new-token #f issued), or
;; (values #f #f #f).
(define (check-token* crypto token-key address token now
                      #:retry-lifetime [retry-lifetime RETRY-TOKEN-LIFETIME] #:new-token-lifetime [new-lifetime 86400000])
  (define plain (and (positive? (bytes-length token)) (open-token crypto token-key address token)))
  (cond
    [(not (and plain (>= (bytes-length plain) 9))) (values #f #f #f)]
    [else
     (define issued (integer-bytes->integer plain #f #t 1 9))
     (define age (- now issued))
     (case (integer->char (bytes-ref plain 0))
       [(#\R) (if (<= 0 age retry-lifetime) (values 'retry (subbytes plain 9) issued) (values #f #f #f))]
       [(#\N) (if (and (<= 0 age new-lifetime) (= (bytes-length plain) 9)) (values 'new-token #f issued) (values #f #f #f))]
       [else (values #f #f #f)])]))

;; ---- stateless reset (§10.3): looks like a short header packet; ends with the token for the
;; connection ID the received packet carried. Smaller than the packet that caused it, so two
;; endpoints cannot loop (§10.3.3); none for a packet too small for that.
(define MIN-STATELESS-RESET-SIZE 21)

;; received-size: size of the datagram that caused it. Returns bytes, or #f.
(define (stateless-reset-datagram crypto reset-key cid received-size)
  (define size (min (sub1 received-size) 43))
  (cond
    [(< size MIN-STATELESS-RESET-SIZE) #f]
    [else
     (define filler ((quic-crypto-random-bytes crypto) (- size 16)))
     ;; first byte: 0b01xxxxxx (short header form, fixed bit set)
     (bytes-set! filler 0 (bitwise-ior #x40 (bitwise-and (bytes-ref filler 0) #x3f)))
     (bytes-append filler (stateless-reset-token crypto reset-key cid))]))
