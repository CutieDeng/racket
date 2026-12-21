#lang racket/base
;; WebSocket frames (RFC 6455 §5): the header, masking, writing frames, close frame payloads and
;; close codes (§7.4).

(require racket/fixnum
         "../../wire/util/buffer.rkt"
         "utf8.rkt")

(provide (struct-out ws-frame-header)
         ws-opcode-continuation ws-opcode-text ws-opcode-binary ws-opcode-close ws-opcode-ping ws-opcode-pong
         ws-control-opcode?
         ws-known-opcode?
         ws-parse-frame-header
         ws-mask!
         ws-write-frame!
         ws-frame->bytes
         ws-close-code-sendable?
         ws-close-code-receivable?
         ws-close-payload
         ws-parse-close-payload)

(define ws-opcode-continuation 0)
(define ws-opcode-text 1)
(define ws-opcode-binary 2)
(define ws-opcode-close 8)
(define ws-opcode-ping 9)
(define ws-opcode-pong 10)

(define (ws-control-opcode? op) (fx>= op 8))
(define (ws-known-opcode? op) (or (fx<= op 2) (fx<= 8 op 10)))

;; fin?: boolean; rsv: the three RSV bits as 0..7; opcode: 0..15; mask: #f or 4 bytes;
;; length: payload length (may be up to 2^64-1 as sent; §5.2 requires the top bit to be 0)
(struct ws-frame-header (fin? rsv opcode mask length) #:transparent
  #:sealed)

;; (values header size) from buf[start, end), or (values #f 0) when the header is not all there
(define (ws-parse-frame-header buf [start 0] [end (bytes-length buf)])
  (cond
    [(fx< (fx- end start) 2) (values #f 0)]
    [else
     (define b0 (bytes-ref buf start))
     (define b1 (bytes-ref buf (fx+ start 1)))
     (define masked? (fx= (fxand b1 #x80) #x80))
     (define len7 (fxand b1 #x7F))
     (define ext (case len7 [(126) 2] [(127) 8] [else 0]))
     (define size (fx+ 2 (fx+ ext (if masked? 4 0))))
     (cond
       [(fx< (fx- end start) size) (values #f 0)]
       [else
        (define len
          (case len7
            [(126) (integer-bytes->integer buf #f #t (fx+ start 2) (fx+ start 4))]
            [(127) (integer-bytes->integer buf #f #t (fx+ start 2) (fx+ start 10))]
            [else len7]))
        (define mask (and masked? (subbytes buf (fx+ start (fx+ 2 ext)) (fx+ start size))))
        (values (ws-frame-header (fx= (fxand b0 #x80) #x80) (fxand (fxrshift b0 4) 7) (fxand b0 #x0F) mask len)
                size)])]))

;; XOR bs[start, end) in place with the mask key, starting at key byte (offset mod 4) (§5.3)
(define (ws-mask! bs start end key [offset 0])
  (define k0 (bytes-ref key 0))
  (define k1 (bytes-ref key 1))
  (define k2 (bytes-ref key 2))
  (define k3 (bytes-ref key 3))
  (let loop ([i start] [j (fxand offset 3)])
    (when (fx< i end)
      (bytes-set! bs i (fxxor (bytes-ref bs i) (case j [(0) k0] [(1) k1] [(2) k2] [else k3])))
      (loop (fx+ i 1) (fxand (fx+ j 1) 3)))))

;; Append a frame to the byte buffer b: header (with the shortest length form) and payload
;; bs[start, end), masked with key when key is 4 bytes
(define (ws-write-frame! b fin? opcode bs [start 0] [end (bytes-length bs)] #:mask [key #f])
  (define n (fx- end start))
  (byte-buffer-add-byte! b (fxior (if fin? #x80 0) opcode))
  (define m (if key #x80 0))
  (cond
    [(fx< n 126) (byte-buffer-add-byte! b (fxior m n))]
    [(fx<= n #xFFFF)
     (byte-buffer-add-byte! b (fxior m 126))
     (byte-buffer-add! b (integer->integer-bytes n 2 #f #t))]
    [else
     (byte-buffer-add-byte! b (fxior m 127))
     (byte-buffer-add! b (integer->integer-bytes n 8 #f #t))])
  (when key (byte-buffer-add! b key))
  (define at (byte-buffer-length b))
  (byte-buffer-add! b bs start end)
  (when key (ws-mask! (byte-buffer-bytes b) at (fx+ at n) key 0)))

(define (ws-frame->bytes fin? opcode bs #:mask [key #f])
  (define b (make-byte-buffer (+ 14 (bytes-length bs))))
  (ws-write-frame! b fin? opcode bs #:mask key)
  (byte-buffer->bytes b))

;; Codes an endpoint may put in a Close frame (§7.4.1, §7.4.2, IANA registry): 1000-1003,
;; 1007-1014, 3000-4999. 1004, 1005, 1006 and 1015 are reserved and never sent.
(define (ws-close-code-sendable? code)
  (and (exact-integer? code)
       (or (<= 1000 code 1003) (<= 1007 code 1014) (<= 3000 code 4999))))

(define (ws-close-code-receivable? code) (ws-close-code-sendable? code))

;; payload of a Close frame: code (2 bytes) and reason (at most 123 bytes of UTF-8); code #f gives
;; an empty payload
(define (ws-close-payload code [reason #""])
  (cond
    [(not code) #""]
    [else (bytes-append (integer->integer-bytes code 2 #f #t) reason)]))

;; (values code reason-bytes) of a received Close payload: code 1005 and #"" when empty;
;; (values 'bad-length #f) for a 1-byte payload, (values 'bad-code #f), (values 'bad-utf8 #f)
(define (ws-parse-close-payload bs)
  (define n (bytes-length bs))
  (cond
    [(fx= n 0) (values 1005 #"")]
    [(fx= n 1) (values 'bad-length #f)]
    [else
     (define code (integer-bytes->integer bs #f #t 0 2))
     (cond
       [(not (ws-close-code-receivable? code)) (values 'bad-code #f)]
       [(not (utf8-valid? bs 2 n)) (values 'bad-utf8 #f)]
       [else (values code (subbytes bs 2 n))])]))
