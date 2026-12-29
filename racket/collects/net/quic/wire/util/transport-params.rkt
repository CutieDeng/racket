#lang racket/base
;; QUIC transport parameters (RFC 9000 §18): the quic_transport_parameters extension body.
;; Decoding checks what §18.2 and §7.4 require of the encoding and the values; checks that need the
;; connection (the connection IDs against the packets, §7.3) are the connection's.

(require "error.rkt"
         "varint.rkt")

(provide (struct-out transport-params)
         (struct-out preferred-address)
         make-transport-params
         default-transport-params
         encode-transport-params
         decode-transport-params)

;; Field defaults are the RFC's defaults for an absent parameter. Times in milliseconds.
;; original-dcid, stateless-reset-token, preferred-address, retry-scid: server only.
(struct transport-params
  (original-dcid max-idle-timeout stateless-reset-token max-udp-payload-size
   initial-max-data initial-max-stream-data-bidi-local initial-max-stream-data-bidi-remote
   initial-max-stream-data-uni initial-max-streams-bidi initial-max-streams-uni
   ack-delay-exponent max-ack-delay disable-active-migration? preferred-address
   active-connection-id-limit initial-scid retry-scid)
  #:transparent)

;; ipv4 / ipv6: 4 / 16 bytes (all zero: no address of that family)
(struct preferred-address (ipv4 ipv4-port ipv6 ipv6-port cid reset-token) #:transparent)

(define (make-transport-params #:original-dcid [odcid #f]
                               #:max-idle-timeout [idle 0]
                               #:stateless-reset-token [srt #f]
                               #:max-udp-payload-size [mups 65527]
                               #:initial-max-data [md 0]
                               #:initial-max-stream-data-bidi-local [bl 0]
                               #:initial-max-stream-data-bidi-remote [br 0]
                               #:initial-max-stream-data-uni [u 0]
                               #:initial-max-streams-bidi [sb 0]
                               #:initial-max-streams-uni [su 0]
                               #:ack-delay-exponent [ade 3]
                               #:max-ack-delay [mad 25]
                               #:disable-active-migration? [dam #f]
                               #:preferred-address [pa #f]
                               #:active-connection-id-limit [acl 2]
                               #:initial-scid [iscid #f]
                               #:retry-scid [rscid #f])
  (transport-params odcid idle srt mups md bl br u sb su ade mad dam pa acl iscid rscid))

(define default-transport-params (make-transport-params))

;; ---- encoding (parameters equal to their default are left out, except the connection IDs)

(define (encode-transport-params tp)
  (define out (open-output-bytes))
  (define (param id value-bytes)
    (write-varint id out) (write-varint (bytes-length value-bytes) out) (write-bytes value-bytes out))
  (define (vparam id v default) (unless (eqv? v default) (param id (varint->bytes v))))
  (define d default-transport-params)
  (when (transport-params-original-dcid tp) (param #x00 (transport-params-original-dcid tp)))
  (vparam #x01 (transport-params-max-idle-timeout tp) 0)
  (when (transport-params-stateless-reset-token tp) (param #x02 (transport-params-stateless-reset-token tp)))
  (vparam #x03 (transport-params-max-udp-payload-size tp) (transport-params-max-udp-payload-size d))
  (vparam #x04 (transport-params-initial-max-data tp) 0)
  (vparam #x05 (transport-params-initial-max-stream-data-bidi-local tp) 0)
  (vparam #x06 (transport-params-initial-max-stream-data-bidi-remote tp) 0)
  (vparam #x07 (transport-params-initial-max-stream-data-uni tp) 0)
  (vparam #x08 (transport-params-initial-max-streams-bidi tp) 0)
  (vparam #x09 (transport-params-initial-max-streams-uni tp) 0)
  (vparam #x0a (transport-params-ack-delay-exponent tp) 3)
  (vparam #x0b (transport-params-max-ack-delay tp) 25)
  (when (transport-params-disable-active-migration? tp) (param #x0c #""))
  (define pa (transport-params-preferred-address tp))
  (when pa
    (param #x0d (bytes-append (preferred-address-ipv4 pa) (integer->integer-bytes (preferred-address-ipv4-port pa) 2 #f #t)
                              (preferred-address-ipv6 pa) (integer->integer-bytes (preferred-address-ipv6-port pa) 2 #f #t)
                              (bytes (bytes-length (preferred-address-cid pa))) (preferred-address-cid pa)
                              (preferred-address-reset-token pa))))
  (vparam #x0e (transport-params-active-connection-id-limit tp) 2)
  (when (transport-params-initial-scid tp) (param #x0f (transport-params-initial-scid tp)))
  (when (transport-params-retry-scid tp) (param #x10 (transport-params-retry-scid tp)))
  (get-output-bytes out))

;; ---- decoding

(define (tp-error fmt . args) (apply raise-quic-error TRANSPORT_PARAMETER_ERROR #f fmt args))

;; from: 'client or 'server, the endpoint that sent them
(define (decode-transport-params bs #:from from)
  (define c (make-cursor bs #:error-code TRANSPORT_PARAMETER_ERROR))
  (define seen (make-hasheqv))
  (define fields (make-hasheqv))
  (let loop ()
    (unless (cursor-done? c)
      (define id (read-varint c "parameter ID"))
      (define len (read-varint c "parameter length"))
      (define v (make-cursor (read-bytes* c len "parameter value") #:error-code TRANSPORT_PARAMETER_ERROR))
      (when (hash-ref seen id #f) (tp-error "parameter 0x~x appears twice" id))
      (hash-set! seen id #t)
      (define (varint-value)
        (define n (read-varint v "parameter value"))
        (unless (cursor-done? v) (tp-error "parameter 0x~x: ~a bytes after its value" id (cursor-remaining v)))
        n)
      (define (cid-value)
        (when (> len 20) (tp-error "parameter 0x~x: connection ID of ~a bytes" id len))
        (read-rest v))
      (define (server-only)
        (when (eq? from 'client) (tp-error "client sent the server-only parameter 0x~x" id)))
      (case id
        [(#x00) (server-only) (hash-set! fields 'odcid (cid-value))]
        [(#x01) (hash-set! fields 'idle (varint-value))]
        [(#x02) (server-only)
         (unless (= len 16) (tp-error "stateless_reset_token of ~a bytes" len))
         (hash-set! fields 'srt (read-rest v))]
        [(#x03) (define n (varint-value))
                (when (< n 1200) (tp-error "max_udp_payload_size ~a below 1200" n))
                (hash-set! fields 'mups n)]
        [(#x04) (hash-set! fields 'md (varint-value))]
        [(#x05) (hash-set! fields 'bl (varint-value))]
        [(#x06) (hash-set! fields 'br (varint-value))]
        [(#x07) (hash-set! fields 'u (varint-value))]
        [(#x08 #x09)
         (define n (varint-value))
         (when (> n (expt 2 60)) (tp-error "initial_max_streams ~a above 2^60" n))
         (hash-set! fields (if (= id #x08) 'sb 'su) n)]
        [(#x0a) (define n (varint-value))
                (when (> n 20) (tp-error "ack_delay_exponent ~a above 20" n))
                (hash-set! fields 'ade n)]
        [(#x0b) (define n (varint-value))
                (when (>= n (expt 2 14)) (tp-error "max_ack_delay ~a not below 2^14" n))
                (hash-set! fields 'mad n)]
        [(#x0c) (unless (zero? len) (tp-error "disable_active_migration with a value"))
                (hash-set! fields 'dam #t)]
        [(#x0d) (server-only)
         (define ipv4 (read-bytes* v 4)) (define p4 (read-uint v 2))
         (define ipv6 (read-bytes* v 16)) (define p6 (read-uint v 2))
         (define cl (read-u8 v))
         (unless (<= 1 cl 20) (tp-error "preferred_address with a connection ID of ~a bytes" cl))
         (define cid (read-bytes* v cl))
         (define token (read-bytes* v 16))
         (unless (cursor-done? v) (tp-error "preferred_address: trailing bytes"))
         (hash-set! fields 'pa (preferred-address ipv4 p4 ipv6 p6 cid token))]
        [(#x0e) (define n (varint-value))
                (when (< n 2) (tp-error "active_connection_id_limit ~a below 2" n))
                (hash-set! fields 'acl n)]
        [(#x0f) (hash-set! fields 'iscid (cid-value))]
        [(#x10) (server-only) (hash-set! fields 'rscid (cid-value))]
        [else (void)])   ; unknown and reserved parameters are ignored (§18.1)
      (loop)))
  (define d default-transport-params)
  (define (f k default) (hash-ref fields k default))
  (transport-params (f 'odcid #f) (f 'idle 0) (f 'srt #f) (f 'mups (transport-params-max-udp-payload-size d))
                    (f 'md 0) (f 'bl 0) (f 'br 0) (f 'u 0) (f 'sb 0) (f 'su 0) (f 'ade 3) (f 'mad 25)
                    (f 'dam #f) (f 'pa #f) (f 'acl 2) (f 'iscid #f) (f 'rscid #f)))
