#lang racket/base
;; QUIC packet headers (RFC 9000 §17) and packet numbers (§17.1, appendix A.2 and A.3).
;;
;; Parsing works on a received datagram before header protection is removed: it reads what is not
;; protected and reports where the protected packet number starts and where the packet ends, so a
;; datagram with coalesced packets (§12.2) is walked packet by packet. The low bits of the first byte
;; and the packet number are header-protected; crypto/util removes that protection.

(require "error.rkt"
         "varint.rkt")

(provide QUIC-V1
         MAX-CID-LENGTH
         (struct-out long-header)
         (struct-out short-header)
         (struct-out version-negotiation)
         (struct-out retry)
         (struct-out unsupported-version)
         parse-packet
         build-long-header
         build-short-header
         build-version-negotiation
         build-retry
         packet-number-length
         encode-packet-number
         decode-packet-number)

(define QUIC-V1 #x00000001)
(define MAX-CID-LENGTH 20)

;; type: 'initial | '0rtt | 'handshake. first: the first byte as received (protected bits included).
;; pn-offset: offset of the packet number in the datagram; end: offset just past this packet.
(struct long-header (type first version dcid scid token pn-offset end) #:transparent)
;; 1-RTT; the packet runs to the end of the datagram
(struct short-header (first dcid pn-offset end) #:transparent)
(struct version-negotiation (dcid scid versions) #:transparent)
;; token: the Retry Token; tag: the 16-byte Retry Integrity Tag; body-end: offset where the tag starts
(struct retry (first version dcid scid token tag start body-end) #:transparent)
;; a long header with a version other than v1: only the version-independent fields (RFC 8999)
(struct unsupported-version (version dcid scid) #:transparent)

(define type-names #(initial 0rtt handshake retry))

;; Parse the packet starting at `start`. short-dcid-length: the length of the connection IDs this
;; endpoint issued (short headers do not carry it). Returns (values header next-start), or
;; (values #f end) for a packet to discard (fixed bit 0, RFC 9000 §17.2; anything after it in the
;; datagram is discarded too, since its length is unknown).
(define (parse-packet bs start end #:short-dcid-length dcid-len)
  (define c (make-cursor bs start end #:error-code PROTOCOL_VIOLATION))
  (define first (read-u8 c "first byte"))
  (cond
    [(zero? (bitwise-and first #x80))   ; short header
     (if (zero? (bitwise-and first #x40))
         (values #f end)
         (let ([dcid (read-bytes* c dcid-len "Destination Connection ID")])
           (values (short-header first dcid (cursor-pos c) end) end)))]
    [else
     (define version (read-uint c 4 "version"))
     ;; version-independent part (RFC 8999 §5.1): connection IDs of up to 255 bytes
     (define dcid (read-bytes* c (read-u8 c "DCID length") "Destination Connection ID"))
     (define scid (read-bytes* c (read-u8 c "SCID length") "Source Connection ID"))
     (cond
       [(zero? version)
        (unless (zero? (modulo (cursor-remaining c) 4))
          (raise-quic-error PROTOCOL_VIOLATION #f "version negotiation packet: ~a bytes of versions" (cursor-remaining c)))
        (values (version-negotiation dcid scid (for/list ([i (in-range (quotient (cursor-remaining c) 4))]) (read-uint c 4)))
                end)]
       [(not (= version QUIC-V1)) (values (unsupported-version version dcid scid) end)]
       [(zero? (bitwise-and first #x40)) (values #f end)]
       [(or (> (bytes-length dcid) MAX-CID-LENGTH) (> (bytes-length scid) MAX-CID-LENGTH)) (values #f end)]   ; §17.2: discard
       [else
        (define type (vector-ref type-names (bitwise-and (arithmetic-shift first -4) 3)))
        (cond
          [(eq? type 'retry)
           (when (< (cursor-remaining c) 16) (raise-quic-error PROTOCOL_VIOLATION #f "Retry shorter than its integrity tag"))
           (define body-end (- end 16))
           (define token (read-bytes* c (- body-end (cursor-pos c))))
           (values (retry first version dcid scid token (read-bytes* c 16) start body-end) end)]
          [else
           (define token (if (eq? type 'initial) (read-bytes* c (read-varint c "Token Length") "Token") #""))
           (define len (read-varint c "Length"))
           (when (> len (cursor-remaining c))
             (raise-quic-error PROTOCOL_VIOLATION #f "Length ~a past the datagram end (~a left)" len (cursor-remaining c)))
           (when (< len 1) (raise-quic-error PROTOCOL_VIOLATION #f "Length ~a" len))
           (define pn-offset (cursor-pos c))
           (values (long-header type first version dcid scid token pn-offset (+ pn-offset len))
                   (+ pn-offset len))])])]))

;; ---- building (the caller applies packet and header protection afterwards)

(define (check-cid who cid)
  (unless (<= (bytes-length cid) MAX-CID-LENGTH) (raise-argument-error who "connection ID of at most 20 bytes" cid)))

;; Header of a long-header packet up to and including the packet number. payload-length: bytes after
;; the packet number (frames plus the AEAD tag). Returns (values header pn-offset).
;; The Length field always takes 2 bytes or more, so a sender can size the packet before encrypting.
(define (build-long-header type dcid scid pn pn-len payload-length #:token [token #""] #:version [version QUIC-V1])
  (check-cid 'build-long-header dcid) (check-cid 'build-long-header scid)
  (define type-bits (case type [(initial) 0] [(0rtt) 1] [(handshake) 2]
                      [else (raise-argument-error 'build-long-header "(or/c 'initial '0rtt 'handshake)" type)]))
  (unless (memv pn-len '(1 2 3 4)) (raise-argument-error 'build-long-header "(or/c 1 2 3 4)" pn-len))
  (define out (open-output-bytes))
  (write-byte (bitwise-ior #xc0 (arithmetic-shift type-bits 4) (sub1 pn-len)) out)
  (write-bytes (integer->integer-bytes version 4 #f #t) out)
  (write-byte (bytes-length dcid) out) (write-bytes dcid out)
  (write-byte (bytes-length scid) out) (write-bytes scid out)
  (when (eq? type 'initial) (write-varint (bytes-length token) out) (write-bytes token out))
  (define len (+ pn-len payload-length))
  (write-varint len out #:length (max 2 (varint-length len)))
  (define pn-offset (bytes-length (get-output-bytes out)))
  (write-bytes (encode-packet-number pn pn-len) out)
  (values (get-output-bytes out) pn-offset))

;; 1-RTT header: spin and key phase bits; returns (values header pn-offset)
(define (build-short-header dcid pn pn-len #:key-phase [kp 0] #:spin [spin 0])
  (unless (memv pn-len '(1 2 3 4)) (raise-argument-error 'build-short-header "(or/c 1 2 3 4)" pn-len))
  (define first (bitwise-ior #x40 (arithmetic-shift spin 5) (arithmetic-shift kp 2) (sub1 pn-len)))
  (values (bytes-append (bytes first) dcid (encode-packet-number pn pn-len)) (+ 1 (bytes-length dcid))))

;; unused: the 7 low bits of the first byte, chosen by the caller (RFC 9000 §17.2.1: arbitrary)
(define (build-version-negotiation dcid scid versions #:unused [unused 0])
  (apply bytes-append
         (bytes (bitwise-ior #x80 (bitwise-and unused #x7f)) 0 0 0 0)
         (bytes (bytes-length dcid)) dcid (bytes (bytes-length scid)) scid
         (for/list ([v (in-list versions)]) (integer->integer-bytes v 4 #f #t))))

;; Retry without its integrity tag (crypto/util computes the tag over a pseudo-packet with the
;; original DCID and appends it). unused: the 4 low bits of the first byte.
(define (build-retry dcid scid token #:unused [unused 0] #:version [version QUIC-V1])
  (check-cid 'build-retry dcid) (check-cid 'build-retry scid)
  (bytes-append (bytes (bitwise-ior #xf0 (bitwise-and unused #x0f)))
                (integer->integer-bytes version 4 #f #t)
                (bytes (bytes-length dcid)) dcid (bytes (bytes-length scid)) scid token))

;; ---- packet numbers

;; bytes needed to send `pn` when the peer has acknowledged up to `largest-acked` (#f: nothing yet):
;; twice the range of unacknowledged packets must fit (RFC 9000 §17.1, appendix A.2)
(define (packet-number-length pn largest-acked)
  (define num-unacked (if largest-acked (- pn largest-acked) (add1 pn)))
  (define min-bits (add1 (integer-length num-unacked)))
  (max 1 (min 4 (quotient (+ min-bits 7) 8))))

(define (encode-packet-number pn len)
  (define v (bitwise-and pn (sub1 (arithmetic-shift 1 (* 8 len)))))
  (apply bytes (for/list ([i (in-range (sub1 len) -1 -1)]) (bitwise-and (arithmetic-shift v (* -8 i)) #xff))))

;; appendix A.3; largest-pn: the largest packet number received in this space, -1 for none
(define (decode-packet-number largest-pn truncated nbits)
  (define expected (add1 largest-pn))
  (define win (arithmetic-shift 1 nbits))
  (define hwin (quotient win 2))
  (define candidate (bitwise-ior (bitwise-and expected (bitwise-not (sub1 win))) truncated))
  (cond
    [(and (<= candidate (- expected hwin)) (< candidate (- (expt 2 62) win))) (+ candidate win)]
    [(and (> candidate (+ expected hwin)) (>= candidate win)) (- candidate win)]
    [else candidate]))
