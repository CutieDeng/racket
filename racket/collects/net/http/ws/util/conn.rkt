#lang racket/base
;; The WebSocket connection engine (RFC 6455 §5, §6, §7), for either end. No I/O: the caller passes
;; in received bytes and the current time, takes out the bytes to send, and asks when the next timer
;; falls due. A websocket component (H5) or an application's own event loop runs it.
;;
;; Input. ws-conn-receive! parses what it can and returns events and the index after the bytes it
;; used; a frame header that is not all there stays with the caller. Events:
;;  - ws-message: a whole message, text (a string, or bytes with #:text 'bytes) or binary (bytes);
;;  - ws-ping, ws-pong: control frames received (a ping is answered with a pong by the engine);
;;  - ws-closed: the last event. code and reason are the peer's when it sent a Close (code 1005
;;    when it gave none), else the engine's: 1002 protocol error, 1007 bad UTF-8, 1009 over a
;;    limit, 1006 when the connection ended, timed out or the peer did not answer a Close. clean?
;;    is #t when both Close frames were exchanged.
;; Checks on every frame: RSV bits 0 (no extension is negotiated), known opcode, masked from a
;; client and unmasked from a server, control frames not fragmented and at most 125 bytes,
;; continuation only inside a fragmented message and a new message only outside one, the 64-bit
;; length with its top bit 0, the limits of ws-config, and UTF-8 of text as it arrives (a bad byte
;; fails the connection without waiting for the rest of the message, §8.1).
;;
;; On a violation the engine fails the connection (§7.1.7): it queues a Close with the code (unless
;; it already sent one) and the state becomes 'closed: write what is queued, then close. On a Close
;; from the peer it answers with a Close carrying the same code (none when the peer gave none) and
;; the state becomes 'closed; a server closes the TCP connection first (§7.1.1).
;;
;; Output. ws-conn-send! queues a message or a fragment of one (#:fin? #f; the next sends of the same
;; type continue it); ws-conn-ping!, ws-conn-pong!, ws-conn-close! (state 'closing until the peer's
;; Close arrives or the close timeout passes). Data frames are not sent after a Close.
;;
;; Timers (ms; any monotonic origin): a ping after ping-interval without receiving anything; give up
;; after idle-timeout without receiving anything (any frame counts, so a peer that answers pings
;; stays); after sending a Close, give up waiting for the peer's after close-timeout.

(require racket/fixnum
         "../../wire/util/buffer.rkt"
         "config.rkt"
         "frame.rkt"
         "utf8.rkt")

(provide (struct-out ws-message)
         (struct-out ws-ping)
         (struct-out ws-pong)
         (struct-out ws-closed)
         make-ws-conn
         ws-conn?
         ws-conn-receive!
         ws-conn-eof!
         ws-conn-timeout!
         ws-conn-next-deadline
         ws-conn-send!
         ws-conn-ping!
         ws-conn-pong!
         ws-conn-close!
         ws-conn-take-output!
         ws-conn-output-pending?
         ws-conn-output-length
         ws-conn-state)

;; ---- events

;; type: 'text or 'binary
(struct ws-message (type data) #:transparent
  #:sealed)
(struct ws-ping (data) #:transparent
  #:sealed)
(struct ws-pong (data) #:transparent
  #:sealed)
;; code: exact integer; reason: string; clean?: boolean
(struct ws-closed (code reason clean?) #:transparent
  #:sealed)

;; ---- state

(struct ws-conn (role config mask-key
                      [out #:mutable]
                      [state #:mutable]              ; 'open, 'closing, 'closed
                      ;; the frame being read
                      [header #:mutable]             ; ws-frame-header, or #f between frames
                      [remaining #:mutable]          ; payload bytes still to come
                      [mask-offset #:mutable]        ; payload bytes of this frame already unmasked
                      [control #:mutable]            ; byte buffer for a control frame's payload
                      ;; the message being read
                      [message-type #:mutable]       ; #f, 'text or 'binary
                      [message #:mutable]            ; byte buffer
                      [fragments #:mutable]
                      [utf8 #:mutable]
                      ;; the message being sent
                      [send-type #:mutable]          ; #f, or the type of an unfinished message
                      [send-utf8 #:mutable]
                      ;; timers
                      [last-received #:mutable]
                      [next-ping #:mutable]
                      [close-deadline #:mutable]
                      [pings #:mutable])
  #:sealed)

;; role: 'server or 'client; mask-key: for a client, a procedure of no arguments returning 4 bytes
;; (random per frame, §5.3; the caller supplies it so that this module stays pure)
(define (make-ws-conn role [config default-ws-config] [now 0] #:mask-key [mask-key #f])
  (unless (memq role '(server client)) (raise-argument-error 'make-ws-conn "(or/c 'server 'client)" role))
  (unless (ws-config? config) (raise-argument-error 'make-ws-conn "ws-config?" config))
  (when (and (eq? role 'client) (not (procedure? mask-key)))
    (raise-arguments-error 'make-ws-conn "a client needs #:mask-key"))
  (define c (ws-conn role config (and (eq? role 'client) mask-key) (make-byte-buffer 1024)
                     'open #f 0 0 (make-byte-buffer 128) #f (make-byte-buffer 1024) 0 utf8-initial-state
                     #f utf8-initial-state now #f #f 0))
  (reset-ping! c now)
  c)

(define (seconds->ms s) (* 1000 s))

(define (reset-ping! c now)
  (define p (ws-config-ping-interval (ws-conn-config c)))
  (set-ws-conn-next-ping! c (and p (+ now (seconds->ms p)))))

;; ---- input

(define (ws-conn-receive! c buf start end now)
  (when (fx< start end)
    (set-ws-conn-last-received! c now)
    (reset-ping! c now))
  (let loop ([i start] [events '()])
    (cond
      [(eq? (ws-conn-state c) 'closed) (values (reverse events) end)]
      [(not (ws-conn-header c))
       (define-values (h size) (ws-parse-frame-header buf i end))
       (cond
         [(not h) (values (reverse events) i)]
         [else
          (define bad (check-header c h))
          (cond
            [bad (values (reverse (cons (fail! c (car bad) (cdr bad)) events)) end)]
            [else
             (start-frame! c h)
             (define evs (if (zero? (ws-frame-header-length h)) (finish-frame! c) '()))
             (loop (fx+ i size) (append (reverse evs) events))])])]
      [(fx= i end) (values (reverse events) i)]
      [else
       (define h (ws-conn-header c))
       (define n (min (ws-conn-remaining c) (fx- end i)))
       (define target (if (ws-control-opcode? (ws-frame-header-opcode h)) (ws-conn-control c) (ws-conn-message c)))
       (define at (byte-buffer-length target))
       (byte-buffer-add! target buf i (fx+ i n))
       (define key (ws-frame-header-mask h))
       (when key (ws-mask! (byte-buffer-bytes target) at (fx+ at n) key (ws-conn-mask-offset c)))
       (set-ws-conn-mask-offset! c (+ (ws-conn-mask-offset c) n))
       (set-ws-conn-remaining! c (- (ws-conn-remaining c) n))
       (cond
         [(and (eq? (ws-conn-message-type c) 'text)
               (not (ws-control-opcode? (ws-frame-header-opcode h)))
               (not (let ([s (utf8-step (ws-conn-utf8 c) (byte-buffer-bytes target) at (fx+ at n))])
                      (and s (begin (set-ws-conn-utf8! c s) #t)))))
          (values (reverse (cons (fail! c 1007 "invalid UTF-8 in a text message") events)) end)]
         [(zero? (ws-conn-remaining c))
          (define evs (finish-frame! c))
          (loop (fx+ i n) (append (reverse evs) events))]
         [else (loop (fx+ i n) events)])])))

;; #f, or (cons code message) for a header that fails the connection
(define (check-header c h)
  (define cfg (ws-conn-config c))
  (define op (ws-frame-header-opcode h))
  (define len (ws-frame-header-length h))
  (cond
    [(not (fx= (ws-frame-header-rsv h) 0)) (cons 1002 "RSV bits set without an extension")]
    [(not (ws-known-opcode? op)) (cons 1002 (format "reserved opcode ~a" op))]
    [(and (eq? (ws-conn-role c) 'server) (not (ws-frame-header-mask h))) (cons 1002 "an unmasked frame from a client")]
    [(and (eq? (ws-conn-role c) 'client) (ws-frame-header-mask h)) (cons 1002 "a masked frame from a server")]
    [(>= len (expt 2 63)) (cons 1002 "the top bit of the 64-bit length is set")]
    [(ws-control-opcode? op)
     (cond
       [(not (ws-frame-header-fin? h)) (cons 1002 "a fragmented control frame")]
       [(> len 125) (cons 1002 "a control frame over 125 bytes")]
       [else #f])]
    [(and (fx= op ws-opcode-continuation) (not (ws-conn-message-type c))) (cons 1002 "a continuation frame outside a message")]
    [(and (not (fx= op ws-opcode-continuation)) (ws-conn-message-type c)) (cons 1002 "a new message inside a fragmented one")]
    [(> len (ws-config-max-frame cfg)) (cons 1009 (format "a frame of ~a bytes; the limit is ~a" len (ws-config-max-frame cfg)))]
    [(> (+ len (byte-buffer-length (ws-conn-message c))) (ws-config-max-message cfg))
     (cons 1009 (format "a message over ~a bytes" (ws-config-max-message cfg)))]
    [(>= (ws-conn-fragments c) (ws-config-max-fragments cfg))
     (cons 1009 (format "a message in more than ~a frames" (ws-config-max-fragments cfg)))]
    [else #f]))

(define (start-frame! c h)
  (define op (ws-frame-header-opcode h))
  (set-ws-conn-header! c h)
  (set-ws-conn-remaining! c (ws-frame-header-length h))
  (set-ws-conn-mask-offset! c 0)
  (cond
    [(ws-control-opcode? op) (byte-buffer-clear! (ws-conn-control c))]
    [else
     (unless (ws-conn-message-type c)
       (set-ws-conn-message-type! c (if (fx= op ws-opcode-text) 'text 'binary))
       (set-ws-conn-utf8! c utf8-initial-state))
     (set-ws-conn-fragments! c (add1 (ws-conn-fragments c)))]))

;; the events of the frame just read in full
(define (finish-frame! c)
  (define h (ws-conn-header c))
  (define op (ws-frame-header-opcode h))
  (set-ws-conn-header! c #f)
  (cond
    [(fx= op ws-opcode-ping)
     (define data (byte-buffer->bytes (ws-conn-control c)))
     (when (eq? (ws-conn-state c) 'open) (write-frame! c ws-opcode-pong data))
     (list (ws-ping data))]
    [(fx= op ws-opcode-pong) (list (ws-pong (byte-buffer->bytes (ws-conn-control c))))]
    [(fx= op ws-opcode-close) (list (peer-close! c (byte-buffer->bytes (ws-conn-control c))))]
    [(not (ws-frame-header-fin? h)) '()]
    [(eq? (ws-conn-message-type c) 'text)
     (cond
       [(not (utf8-complete? (ws-conn-utf8 c))) (list (fail! c 1007 "a text message ends inside a character"))]
       [else
        (define data (byte-buffer-take! (ws-conn-message c)))
        (end-message! c)
        (list (ws-message 'text (if (eq? (ws-config-text (ws-conn-config c)) 'string) (bytes->string/utf-8 data) data)))])]
    [else
     (define data (byte-buffer-take! (ws-conn-message c)))
     (end-message! c)
     (list (ws-message 'binary data))]))

(define (end-message! c)
  (set-ws-conn-message-type! c #f)
  (set-ws-conn-fragments! c 0)
  (when (> (bytes-length (byte-buffer-bytes (ws-conn-message c))) keep-capacity)
    (set-ws-conn-message! c (make-byte-buffer 1024))))

;; A buffer that grew past this for one large message is replaced after it, so that an idle
;; connection does not keep the memory of its largest message.
(define keep-capacity 65536)

(define (peer-close! c payload)
  (define-values (code reason) (ws-parse-close-payload payload))
  (case code
    [(bad-length) (fail! c 1002 "a Close payload of 1 byte")]
    [(bad-code) (fail! c 1002 (format "Close code ~a is not allowed" (integer-bytes->integer payload #f #t 0 2)))]
    [(bad-utf8) (fail! c 1007 "invalid UTF-8 in a Close reason")]
    [else
     (when (eq? (ws-conn-state c) 'open)
       (write-frame! c ws-opcode-close (ws-close-payload (and (not (= code 1005)) code))))
     (set-ws-conn-state! c 'closed)
     (ws-closed code (bytes->string/utf-8 reason) #t)]))

;; fail the connection: a Close with code unless one was sent; the ws-closed event
(define (fail! c code message)
  (when (eq? (ws-conn-state c) 'open)
    (write-frame! c ws-opcode-close (ws-close-payload code (truncate-utf8 (string->bytes/utf-8 message) 123))))
  (set-ws-conn-state! c 'closed)
  (ws-closed code message #f))

(define (truncate-utf8 bs n)
  (if (<= (bytes-length bs) n)
      bs
      (let loop ([k n])
        (if (utf8-valid? bs 0 k) (subbytes bs 0 k) (loop (sub1 k))))))

;; the input ended
(define (ws-conn-eof! c now)
  (cond
    [(eq? (ws-conn-state c) 'closed) '()]
    [else
     (set-ws-conn-state! c 'closed)
     (list (ws-closed 1006 "the connection ended without a Close" #f))]))

;; ---- timers

(define (ws-conn-next-deadline c now)
  (define cfg (ws-conn-config c))
  (case (ws-conn-state c)
    [(closed) #f]
    [(closing) (ws-conn-close-deadline c)]
    [else
     (define idle (ws-config-idle-timeout cfg))
     (define ds (filter values (list (ws-conn-next-ping c)
                                     (and idle (+ (ws-conn-last-received c) (seconds->ms idle))))))
     (and (pair? ds) (apply min ds))]))

(define (ws-conn-timeout! c now)
  (define cfg (ws-conn-config c))
  (case (ws-conn-state c)
    [(closed) '()]
    [(closing)
     (cond
       [(>= now (ws-conn-close-deadline c))
        (set-ws-conn-state! c 'closed)
        (list (ws-closed 1006 "no Close from the peer in time" #f))]
       [else '()])]
    [else
     (define idle (ws-config-idle-timeout cfg))
     (cond
       [(and idle (>= now (+ (ws-conn-last-received c) (seconds->ms idle))))
        (set-ws-conn-state! c 'closed)
        (list (ws-closed 1006 (format "nothing received for ~a s" idle) #f))]
       [(and (ws-conn-next-ping c) (>= now (ws-conn-next-ping c)))
        (set-ws-conn-pings! c (add1 (ws-conn-pings c)))
        (write-frame! c ws-opcode-ping (string->bytes/utf-8 (number->string (ws-conn-pings c))))
        (reset-ping! c now)
        '()]
       [else '()])]))

;; ---- output

(define (write-frame! c op data [start 0] [end (bytes-length data)] #:fin? [fin? #t])
  (ws-write-frame! (ws-conn-out c) fin? op data start end #:mask (and (ws-conn-mask-key c) ((ws-conn-mask-key c)))))

;; data: for 'text a string or UTF-8 bytes, for 'binary bytes. #:fin? #f leaves the message open:
;; the next sends of the same type continue it. With fragment-size the payload goes in frames of at
;; most that size.
(define (ws-conn-send! c type data #:fin? [fin? #t])
  (define who 'ws-conn-send!)
  (unless (memq type '(text binary)) (raise-argument-error who "(or/c 'text 'binary)" type))
  (unless (eq? (ws-conn-state c) 'open)
    (raise-arguments-error who "the connection is closing or closed" "state" (ws-conn-state c)))
  (when (and (ws-conn-send-type c) (not (eq? type (ws-conn-send-type c))))
    (raise-arguments-error who "a message of another type is unfinished" "unfinished" (ws-conn-send-type c)))
  (define bs (cond
               [(and (eq? type 'text) (string? data)) (string->bytes/utf-8 data)]
               [(bytes? data) data]
               [else (raise-argument-error who (if (eq? type 'text) "(or/c string? bytes?)" "bytes?") data)]))
  (when (eq? type 'text)
    (define s (utf8-step (ws-conn-send-utf8 c) bs))
    (unless s (raise-arguments-error who "the text is not UTF-8"))
    (when (and fin? (not (utf8-complete? s))) (raise-arguments-error who "the text message ends inside a character"))
    (set-ws-conn-send-utf8! c (if fin? utf8-initial-state s)))
  (define first-op (if (ws-conn-send-type c) ws-opcode-continuation (if (eq? type 'text) ws-opcode-text ws-opcode-binary)))
  (define size (or (ws-config-fragment-size (ws-conn-config c)) (max 1 (bytes-length bs))))
  (define n (bytes-length bs))
  (let loop ([i 0] [op first-op])
    (define e (min n (+ i size)))
    (define last? (= e n))
    (write-frame! c op bs i e #:fin? (and fin? last?))
    (unless last? (loop e ws-opcode-continuation)))
  (set-ws-conn-send-type! c (if fin? #f type)))

(define (check-control who c data)
  (unless (bytes? data) (raise-argument-error who "bytes?" data))
  (unless (<= (bytes-length data) 125) (raise-arguments-error who "a control payload is at most 125 bytes" "length" (bytes-length data))))

(define (ws-conn-ping! c [data #""])
  (check-control 'ws-conn-ping! c data)
  (when (eq? (ws-conn-state c) 'open) (write-frame! c ws-opcode-ping data)))

(define (ws-conn-pong! c [data #""])
  (check-control 'ws-conn-pong! c data)
  (when (eq? (ws-conn-state c) 'open) (write-frame! c ws-opcode-pong data)))

;; Start the closing handshake. code #f sends a Close without a code. Does nothing unless open.
(define (ws-conn-close! c now #:code [code 1000] #:reason [reason ""])
  (define who 'ws-conn-close!)
  (unless (or (not code) (ws-close-code-sendable? code))
    (raise-argument-error who "(or/c #f a sendable close code)" code))
  (define r (if (string? reason) (string->bytes/utf-8 reason) reason))
  (unless (and (bytes? r) (<= (bytes-length r) 123) (utf8-valid? r))
    (raise-argument-error who "a reason of at most 123 bytes of UTF-8" reason))
  (when (and (not code) (positive? (bytes-length r)))
    (raise-arguments-error who "a reason needs a code"))
  (when (eq? (ws-conn-state c) 'open)
    (write-frame! c ws-opcode-close (ws-close-payload code r))
    (set-ws-conn-state! c 'closing)
    (set-ws-conn-close-deadline! c (+ now (seconds->ms (ws-config-close-timeout (ws-conn-config c)))))))

(define (ws-conn-take-output! c)
  (begin0 (byte-buffer-take! (ws-conn-out c))
          (when (> (bytes-length (byte-buffer-bytes (ws-conn-out c))) keep-capacity)
            (set-ws-conn-out! c (make-byte-buffer 1024)))))
(define (ws-conn-output-pending? c) (positive? (byte-buffer-length (ws-conn-out c))))
(define (ws-conn-output-length c) (byte-buffer-length (ws-conn-out c)))
