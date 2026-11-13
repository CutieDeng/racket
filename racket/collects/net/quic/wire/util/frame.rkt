#lang racket/base
;; QUIC frames (RFC 9000 §19): parse a packet payload into frames, encode frames, and the per-frame
;; facts the connection needs: ack-eliciting (§13.2.1), allowed in which packet type (§12.4, table 3),
;; size on the wire. Validity that depends on connection state (stream direction, limits) is checked
;; by the connection, not here.

(require "error.rkt"
         "varint.rkt")

(provide (struct-out padding) (struct-out ping) (struct-out ack) (struct-out reset-stream)
         (struct-out stop-sending) (struct-out crypto-frame) (struct-out new-token) (struct-out stream-frame)
         (struct-out max-data) (struct-out max-stream-data) (struct-out max-streams) (struct-out data-blocked)
         (struct-out stream-data-blocked) (struct-out streams-blocked) (struct-out new-connection-id)
         (struct-out retire-connection-id) (struct-out path-challenge) (struct-out path-response)
         (struct-out connection-close) (struct-out handshake-done)
         MAX-STREAMS-LIMIT
         parse-frames
         write-frame
         frames->bytes
         frame-size
         frame-type-of
         ack-eliciting?
         frame-allowed-in?
         stream-frame-overhead
         crypto-frame-overhead)

;; n: how many PADDING bytes in a row (parsed runs are merged)
(struct padding (n) #:transparent)
(struct ping () #:transparent)
;; ranges: list of (cons smallest largest), largest first, not overlapping; delay: the ACK Delay field
;; as sent (scaled by ack_delay_exponent); ecn: #f or (vector ect0 ect1 ce)
(struct ack (ranges delay ecn) #:transparent)
(struct reset-stream (id code final-size) #:transparent)
(struct stop-sending (id code) #:transparent)
(struct crypto-frame (offset data) #:transparent)
(struct new-token (token) #:transparent)
(struct stream-frame (id offset data fin?) #:transparent)
(struct max-data (n) #:transparent)
(struct max-stream-data (id n) #:transparent)
(struct max-streams (bidi? n) #:transparent)
(struct data-blocked (n) #:transparent)
(struct stream-data-blocked (id n) #:transparent)
(struct streams-blocked (bidi? n) #:transparent)
(struct new-connection-id (seq retire-prior-to cid reset-token) #:transparent)
(struct retire-connection-id (seq) #:transparent)
(struct path-challenge (data) #:transparent)
(struct path-response (data) #:transparent)
;; app?: 0x1d (application error, no frame type); frame-type: for 0x1c, the frame that caused it (0 if none)
(struct connection-close (app? code frame-type reason) #:transparent)
(struct handshake-done () #:transparent)

(define MAX-STREAMS-LIMIT (expt 2 60))   ; §19.11

;; ---- parsing

(define (bad type fmt . args) (apply raise-quic-error FRAME_ENCODING_ERROR type fmt args))

;; payload: the decrypted packet payload. Returns the frames in order. A payload without frames is a
;; PROTOCOL_VIOLATION (§12.4).
(define (parse-frames payload [start 0] [end (bytes-length payload)])
  (define c (make-cursor payload start end))
  (when (cursor-done? c) (raise-quic-error PROTOCOL_VIOLATION #f "packet without frames"))
  (let loop ([acc '()])
    (cond
      [(cursor-done? c) (reverse acc)]
      [else
       (define p0 (cursor-pos c))
       (define type (read-varint c "frame type"))
       ;; §12.4: the shortest encoding of the frame type
       (unless (= (- (cursor-pos c) p0) (varint-length type))
         (raise-quic-error PROTOCOL_VIOLATION type "frame type 0x~x not in its shortest encoding" type))
       (define f (parse-frame type c))
       (loop (if (and (padding? f) (pair? acc) (padding? (car acc)))
                 (cons (padding (+ (padding-n f) (padding-n (car acc)))) (cdr acc))
                 (cons f acc)))])))

(define (read-length-bytes c type what)
  (read-bytes* c (read-varint c what) what))

(define (parse-frame type c)
  (case type
    [(#x00) (padding 1)]
    [(#x01) (ping)]
    [(#x02 #x03)
     (define largest (read-varint c "Largest Acknowledged"))
     (define delay (read-varint c "ACK Delay"))
     (define count (read-varint c "ACK Range Count"))
     (define first-range (read-varint c "First ACK Range"))
     (when (> first-range largest) (bad type "First ACK Range ~a above Largest Acknowledged ~a" first-range largest))
     (define ranges
       (let loop ([smallest (- largest first-range)] [acc (list (cons (- largest first-range) largest))] [k count])
         (cond
           [(zero? k) (reverse acc)]
           [else
            (define gap (read-varint c "Gap"))
            (define len (read-varint c "ACK Range Length"))
            (define hi (- smallest gap 2))
            (define lo (- hi len))
            (when (< lo 0) (bad type "ACK range below packet number 0"))
            (loop lo (cons (cons lo hi) acc) (sub1 k))])))
     (define ecn (and (= type #x03) (vector (read-varint c "ECT0 Count") (read-varint c "ECT1 Count") (read-varint c "ECN-CE Count"))))
     (ack ranges delay ecn)]
    [(#x04) (reset-stream (read-varint c "Stream ID") (read-varint c "Application Protocol Error Code") (read-varint c "Final Size"))]
    [(#x05) (stop-sending (read-varint c "Stream ID") (read-varint c "Application Protocol Error Code"))]
    [(#x06)
     (define offset (read-varint c "Offset"))
     (define data (read-length-bytes c type "Crypto Data"))
     (when (> (+ offset (bytes-length data)) MAX-VARINT) (bad type "CRYPTO data past 2^62 - 1"))
     (crypto-frame offset data)]
    [(#x07)
     (define token (read-length-bytes c type "Token"))
     (when (zero? (bytes-length token)) (bad type "empty NEW_TOKEN"))
     (new-token token)]
    [(#x08 #x09 #x0a #x0b #x0c #x0d #x0e #x0f)
     (define id (read-varint c "Stream ID"))
     (define offset (if (bitwise-bit-set? type 2) (read-varint c "Offset") 0))
     (define data (if (bitwise-bit-set? type 1) (read-length-bytes c type "Stream Data") (read-rest c)))
     (when (> (+ offset (bytes-length data)) MAX-VARINT) (bad type "STREAM data past 2^62 - 1"))
     (stream-frame id offset data (bitwise-bit-set? type 0))]
    [(#x10) (max-data (read-varint c "Maximum Data"))]
    [(#x11) (max-stream-data (read-varint c "Stream ID") (read-varint c "Maximum Stream Data"))]
    [(#x12 #x13)
     (define n (read-varint c "Maximum Streams"))
     (when (> n MAX-STREAMS-LIMIT) (bad type "MAX_STREAMS above 2^60"))
     (max-streams (= type #x12) n)]
    [(#x14) (data-blocked (read-varint c "Maximum Data"))]
    [(#x15) (stream-data-blocked (read-varint c "Stream ID") (read-varint c "Maximum Stream Data"))]
    [(#x16 #x17)
     (define n (read-varint c "Maximum Streams"))
     (when (> n MAX-STREAMS-LIMIT) (bad type "STREAMS_BLOCKED above 2^60"))
     (streams-blocked (= type #x16) n)]
    [(#x18)
     (define seq (read-varint c "Sequence Number"))
     (define rpt (read-varint c "Retire Prior To"))
     (define len (read-u8 c "Length"))
     (unless (<= 1 len 20) (bad type "connection ID length ~a" len))
     (when (> rpt seq) (bad type "Retire Prior To ~a above Sequence Number ~a" rpt seq))
     (new-connection-id seq rpt (read-bytes* c len "Connection ID") (read-bytes* c 16 "Stateless Reset Token"))]
    [(#x19) (retire-connection-id (read-varint c "Sequence Number"))]
    [(#x1a) (path-challenge (read-bytes* c 8 "Data"))]
    [(#x1b) (path-response (read-bytes* c 8 "Data"))]
    [(#x1c) (connection-close #f (read-varint c "Error Code") (read-varint c "Frame Type") (read-length-bytes c type "Reason Phrase"))]
    [(#x1d) (connection-close #t (read-varint c "Error Code") #f (read-length-bytes c type "Reason Phrase"))]
    [(#x1e) (handshake-done)]
    [else (bad type "unknown frame type 0x~x" type)]))

;; ---- encoding

(define (frame-type-of f)
  (cond
    [(padding? f) #x00] [(ping? f) #x01] [(ack? f) (if (ack-ecn f) #x03 #x02)]
    [(reset-stream? f) #x04] [(stop-sending? f) #x05] [(crypto-frame? f) #x06] [(new-token? f) #x07]
    [(stream-frame? f) (bitwise-ior #x08 (if (zero? (stream-frame-offset f)) 0 4) 2 (if (stream-frame-fin? f) 1 0))]
    [(max-data? f) #x10] [(max-stream-data? f) #x11] [(max-streams? f) (if (max-streams-bidi? f) #x12 #x13)]
    [(data-blocked? f) #x14] [(stream-data-blocked? f) #x15] [(streams-blocked? f) (if (streams-blocked-bidi? f) #x16 #x17)]
    [(new-connection-id? f) #x18] [(retire-connection-id? f) #x19] [(path-challenge? f) #x1a] [(path-response? f) #x1b]
    [(connection-close? f) (if (connection-close-app? f) #x1d #x1c)] [(handshake-done? f) #x1e]
    [else (raise-argument-error 'frame-type-of "frame?" f)]))

;; STREAM frames always carry their Length here, so a packet can hold frames after them
(define (write-frame f out)
  (define (v n) (write-varint n out))
  (define (lb bs) (v (bytes-length bs)) (write-bytes bs out))
  (define type (frame-type-of f))
  (cond
    [(padding? f) (write-bytes (make-bytes (padding-n f) 0) out)]
    [else
     (v type)
     (cond
       [(ack? f)
        (define rs (ack-ranges f))
        (define largest (cdr (car rs)))
        (v largest) (v (ack-delay f)) (v (sub1 (length rs))) (v (- largest (car (car rs))))
        (let loop ([prev-lo (car (car rs))] [rs (cdr rs)])
          (unless (null? rs)
            (v (- prev-lo (cdr (car rs)) 2)) (v (- (cdr (car rs)) (car (car rs))))
            (loop (car (car rs)) (cdr rs))))
        (define ecn (ack-ecn f))
        (when ecn (for ([n (in-vector ecn)]) (v n)))]
       [(reset-stream? f) (v (reset-stream-id f)) (v (reset-stream-code f)) (v (reset-stream-final-size f))]
       [(stop-sending? f) (v (stop-sending-id f)) (v (stop-sending-code f))]
       [(crypto-frame? f) (v (crypto-frame-offset f)) (lb (crypto-frame-data f))]
       [(new-token? f) (lb (new-token-token f))]
       [(stream-frame? f)
        (v (stream-frame-id f))
        (unless (zero? (stream-frame-offset f)) (v (stream-frame-offset f)))
        (lb (stream-frame-data f))]
       [(max-data? f) (v (max-data-n f))]
       [(max-stream-data? f) (v (max-stream-data-id f)) (v (max-stream-data-n f))]
       [(max-streams? f) (v (max-streams-n f))]
       [(data-blocked? f) (v (data-blocked-n f))]
       [(stream-data-blocked? f) (v (stream-data-blocked-id f)) (v (stream-data-blocked-n f))]
       [(streams-blocked? f) (v (streams-blocked-n f))]
       [(new-connection-id? f)
        (v (new-connection-id-seq f)) (v (new-connection-id-retire-prior-to f))
        (write-byte (bytes-length (new-connection-id-cid f)) out) (write-bytes (new-connection-id-cid f) out)
        (write-bytes (new-connection-id-reset-token f) out)]
       [(retire-connection-id? f) (v (retire-connection-id-seq f))]
       [(path-challenge? f) (write-bytes (path-challenge-data f) out)]
       [(path-response? f) (write-bytes (path-response-data f) out)]
       [(connection-close? f)
        (v (connection-close-code f))
        (unless (connection-close-app? f) (v (or (connection-close-frame-type f) 0)))
        (lb (connection-close-reason f))]
       [else (void)])]))

(define (frames->bytes fs)
  (define out (open-output-bytes))
  (for ([f (in-list fs)]) (write-frame f out))
  (get-output-bytes out))

(define (frame-size f) (bytes-length (frames->bytes (list f))))

;; bytes a STREAM / CRYPTO frame takes besides its data, to cut data so a frame fits a packet
(define (stream-frame-overhead id offset len)
  (+ 1 (varint-length id) (if (zero? offset) 0 (varint-length offset)) (varint-length len)))
(define (crypto-frame-overhead offset len)
  (+ 1 (varint-length offset) (varint-length len)))

;; ---- facts

;; §13.2.1: all frames but ACK, PADDING and CONNECTION_CLOSE
(define (ack-eliciting? f)
  (not (or (ack? f) (padding? f) (connection-close? f))))

;; §12.4 table 3; packet-type: 'initial 'handshake '0rtt '1rtt
(define (frame-allowed-in? f packet-type)
  (case packet-type
    [(initial handshake)
     (or (padding? f) (ping? f) (ack? f) (crypto-frame? f)
         (and (connection-close? f) (not (connection-close-app? f))))]
    [(0rtt)
     (not (or (ack? f) (crypto-frame? f) (new-token? f) (path-response? f) (handshake-done? f)))]
    [(1rtt) #t]
    [else (raise-argument-error 'frame-allowed-in? "(or/c 'initial 'handshake '0rtt '1rtt)" packet-type)]))
