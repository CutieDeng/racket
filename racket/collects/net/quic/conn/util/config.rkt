#lang racket/base
;; Configuration of a QUIC connection: the transport parameters this endpoint sends (without the
;; connection IDs, which the connection fills in) and the engine's own choices. A plain struct with
;; constant defaults; the caller passes it explicitly.

(require "../../wire/util/transport-params.rkt"
         "../../stream/util/recv-buffer.rkt")

(provide (struct-out quic-config)
         make-quic-config
         default-quic-config)

;; params: transport-params (connection ID fields ignored); cid-length: bytes of the connection IDs
;; this endpoint issues (4 to 20); early-data?: 0-RTT (client: offer it with a ticket; server: accept
;; it); ecn?: mark packets ECT(0) and validate; pmtud?: probe for datagrams larger than 1200 up to
;; max-datagram-size; max-ack-ranges: ranges kept for ACK frames; crypto-buffer-limit: CRYPTO data
;; buffered ahead of what TLS has consumed (CRYPTO_BUFFER_EXCEEDED beyond it); reassembly-factor:
;; received data not read yet takes at most this many times the flow-control window in memory (at
;; least 3; stream/util/recv-buffer.rkt): with the default parameters 4 x 1 MB for a connection
(struct quic-config (params cid-length early-data? ecn? pmtud? max-datagram-size
                     max-ack-ranges crypto-buffer-limit reassembly-factor))

(define default-params
  (make-transport-params #:max-idle-timeout 30000
                         #:initial-max-data (* 1024 1024)
                         #:initial-max-stream-data-bidi-local (* 256 1024)
                         #:initial-max-stream-data-bidi-remote (* 256 1024)
                         #:initial-max-stream-data-uni (* 256 1024)
                         #:initial-max-streams-bidi 100
                         #:initial-max-streams-uni 100
                         #:active-connection-id-limit 4))

(define (make-quic-config #:params [params default-params]
                          #:cid-length [cid-length 8]
                          #:early-data? [early-data? #f]
                          #:ecn? [ecn? #t]
                          #:pmtud? [pmtud? #t]
                          #:max-datagram-size [mds 1452]
                          #:max-ack-ranges [max-ack-ranges 32]
                          #:crypto-buffer-limit [cbl 65536]
                          #:reassembly-factor [reassembly-factor DEFAULT-REASSEMBLY-FACTOR])
  (unless (<= 4 cid-length 20) (raise-argument-error 'make-quic-config "(integer-in 4 20)" cid-length))
  (unless (>= mds 1200) (raise-argument-error 'make-quic-config "(>=/c 1200)" mds))
  (unless (and (real? reassembly-factor) (>= reassembly-factor MIN-REASSEMBLY-FACTOR))
    (raise-argument-error 'make-quic-config (format "(>=/c ~a)" MIN-REASSEMBLY-FACTOR) reassembly-factor))
  (quic-config params cid-length early-data? ecn? pmtud? mds max-ack-ranges cbl reassembly-factor))

(define default-quic-config (make-quic-config))
