#lang racket/base
;; Channels (RFC 4254), without I/O, the same for client and server. The operations send payloads with
;; the procedure given to make-mux; mux-receive! returns the events that a payload causes.
;;
;; Flow control: the peer may send as much as the caller has announced and consumed. The caller tells
;; mux-consumed! when the application has taken data; it hears of channel-writable when a window that
;; was used up opens again.
;;
;; A channel is gone, and its number free, when CLOSE has gone both ways; channel-closed is its last
;; event. A CLOSE from the peer is answered at once.

(require "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/message.rkt")

(provide (struct-out channel-asked)
         (struct-out channel-opened)
         (struct-out channel-open-failed)
         (struct-out channel-data)
         (struct-out channel-ended)
         (struct-out channel-closed)
         (struct-out channel-writable)
         (struct-out channel-requested)
         (struct-out channel-replied)
         (struct-out global-requested)
         (struct-out global-replied)
         OPEN-PROHIBITED OPEN-CONNECT-FAILED OPEN-UNKNOWN-TYPE OPEN-RESOURCE-SHORTAGE
         make-mux
         mux?
         mux-receive!
         mux-open!
         mux-accept!
         mux-reject!
         mux-send!
         mux-sendable
         mux-eof!
         mux-close!
         mux-consumed!
         mux-request!
         mux-reply!
         mux-global-request!
         mux-global-reply!
         mux-channel-count)

(define OPEN-PROHIBITED 1)
(define OPEN-CONNECT-FAILED 2)
(define OPEN-UNKNOWN-TYPE 3)
(define OPEN-RESOURCE-SHORTAGE 4)

;; id: our number of the channel. The peer opens a channel: answer with mux-accept! or mux-reject!
(struct channel-asked (id type data) #:transparent)
(struct channel-opened (id data) #:transparent)
(struct channel-open-failed (id code description) #:transparent)
;; code: #f, or the data type of extended data (1: stderr)
(struct channel-data (id code bytes) #:transparent)
(struct channel-ended (id) #:transparent)
(struct channel-closed (id) #:transparent)
(struct channel-writable (id) #:transparent)
;; reply?: then answer with mux-reply!, in the order of the requests
(struct channel-requested (id name data reply?) #:transparent)
(struct channel-replied (id tag ok?) #:transparent)
;; reply?: then answer with mux-global-reply!, in order
(struct global-requested (name data reply?) #:transparent)
;; data: bytes, or #f for a refusal
(struct global-replied (tag data) #:transparent)

;; remote: the peer's number; state: 'opening (we asked) 'asked (the peer did) 'open
;; send-window, send-max: what the peer lets us send; window: what we announced at first; left: what the
;; peer may still send; consumed: taken by the application, not yet announced again; tags: of our requests
;; that wait for an answer, oldest first; owed: how many of the peer's requests wait for ours; theirs?: the peer opened it
(struct channel (id theirs? [remote #:mutable] [state #:mutable] [send-window #:mutable] [send-max #:mutable]
                    window [left #:mutable] [consumed #:mutable]
                    [eof-sent? #:mutable] [eof-got? #:mutable] [close-sent? #:mutable]
                    [tags #:mutable] [owed #:mutable]))

;; output: payload -> void; window, max-packet: announced for new channels; max-channels: that the peer may have open at
;; once, theirs: how many it has; max-owed: requests of the peer that may wait for our answers at once, on one channel
;; or for the connection
(struct mux (output window max-packet max-channels max-owed channels [theirs #:mutable] [next-id #:mutable] [tags #:mutable] [owed #:mutable]))

(define (make-mux output #:window [window 2097152] #:max-packet [max-packet 32768] #:max-channels [max-channels 1000] #:max-owed [max-owed 1000])
  (mux output window max-packet max-channels max-owed (make-hasheqv) 0 0 '() 0))

(define (mux-channel-count m) (hash-count (mux-channels m)))
(define (protocol-error fmt . args) (apply ssh-fail DISCONNECT-PROTOCOL-ERROR fmt args))
(define (send! m message) ((mux-output m) (encode-message message)))

(define (new-channel! m state remote send-window send-max)
  (define id
    (let loop ([id (mux-next-id m)]) (if (hash-ref (mux-channels m) id #f) (loop (bitwise-and (add1 id) #xFFFFFFFF)) id)))
  (set-mux-next-id! m (bitwise-and (add1 id) #xFFFFFFFF))
  (define theirs? (eq? state 'asked))
  (define ch (channel id theirs? remote state send-window send-max (mux-window m) (mux-window m) 0 #f #f #f '() 0))
  (hash-set! (mux-channels m) id ch)
  (when theirs? (set-mux-theirs! m (add1 (mux-theirs m))))
  ch)
(define (remove-channel! m ch)
  (hash-remove! (mux-channels m) (channel-id ch))
  (when (channel-theirs? ch) (set-mux-theirs! m (sub1 (mux-theirs m)))))

;; for the caller's operations: the channel, or #f when it is gone or going, so that late operations of the
;; application do nothing
(define (live m id)
  (define ch (hash-ref (mux-channels m) id #f))
  (and ch (eq? 'open (channel-state ch)) (not (channel-close-sent? ch)) ch))

;; ================================ operations

;; -> the channel's id; channel-opened or channel-open-failed follows
(define (mux-open! m type data)
  (define ch (new-channel! m 'opening #f 0 0))
  (send! m (msg:channel-open type (channel-id ch) (mux-window m) (mux-max-packet m) data))
  (channel-id ch))

(define (asked m id)
  (define ch (hash-ref (mux-channels m) id #f))
  (unless (and ch (eq? 'asked (channel-state ch))) (raise-arguments-error 'mux "the channel was not asked for" "id" id))
  ch)
(define (mux-accept! m id [data #""])
  (define ch (asked m id))
  (set-channel-state! ch 'open)
  (send! m (msg:channel-open-confirmation (channel-remote ch) id (channel-window ch) (mux-max-packet m) data)))
(define (mux-reject! m id code description)
  (define ch (asked m id))
  (remove-channel! m ch)
  (send! m (msg:channel-open-failure (channel-remote ch) code (string->bytes/utf-8 description) #"")))

;; how many bytes the channel takes now
(define (mux-sendable m id)
  (define ch (live m id))
  (if (and ch (not (channel-eof-sent? ch))) (channel-send-window ch) 0))

;; -> how many bytes were sent: fewer than given when the window is used up
(define (mux-send! m id bs [start 0] [end (bytes-length bs)] [code #f])
  (define ch (live m id))
  (define total (min (- end start) (mux-sendable m id)))
  (let loop ([start start] [left total])
    (when (positive? left)
      (define n (min left (channel-send-max ch)))
      ((mux-output m) (encode-channel-data (channel-remote ch) bs start (+ start n) code))
      (set-channel-send-window! ch (- (channel-send-window ch) n))
      (loop (+ start n) (- left n))))
  total)

(define (mux-eof! m id)
  (define ch (live m id))
  (when (and ch (not (channel-eof-sent? ch)))
    (set-channel-eof-sent?! ch #t)
    (send! m (msg:channel-eof (channel-remote ch)))))

(define (mux-close! m id)
  (define ch (live m id))
  (when ch
    (set-channel-close-sent?! ch #t)
    (send! m (msg:channel-close (channel-remote ch)))))

;; the application took n bytes. They are announced to the peer in steps of half a window
(define (mux-consumed! m id n)
  (define ch (live m id))
  (when ch
    (set-channel-consumed! ch (+ n (channel-consumed ch)))
    (when (and (not (channel-eof-got? ch)) (>= (channel-consumed ch) (quotient (channel-window ch) 2)))
      (send! m (msg:channel-window-adjust (channel-remote ch) (channel-consumed ch)))
      (set-channel-left! ch (+ (channel-left ch) (channel-consumed ch)))
      (set-channel-consumed! ch 0))))

;; tag: any value but #f to ask for an answer, which comes as channel-replied. -> #f when the channel is gone
(define (mux-request! m id name data [tag #f])
  (define ch (live m id))
  (cond
    [ch
     (send! m (msg:channel-request (channel-remote ch) name (and tag #t) data))
     (when tag (set-channel-tags! ch (append (channel-tags ch) (list tag))))
     #t]
    [else #f]))
(define (mux-reply! m id ok?)
  (define ch (live m id))
  (when ch
    (unless (positive? (channel-owed ch)) (raise-arguments-error 'mux-reply! "no request waits for an answer" "id" id))
    (set-channel-owed! ch (sub1 (channel-owed ch)))
    (send! m (if ok? (msg:channel-success (channel-remote ch)) (msg:channel-failure (channel-remote ch))))))

(define (mux-global-request! m name data [tag #f])
  (send! m (msg:global-request name (and tag #t) data))
  (when tag (set-mux-tags! m (append (mux-tags m) (list tag)))))
;; data: bytes for a success, or #f
(define (mux-global-reply! m data)
  (unless (positive? (mux-owed m)) (raise-arguments-error 'mux-global-reply! "no request waits for an answer"))
  (set-mux-owed! m (sub1 (mux-owed m)))
  (send! m (if data (msg:request-success data) (msg:request-failure))))

;; ================================ received messages

;; payload: a message numbered 80 or above -> events, or #f when the message is not one of RFC 4254
(define (mux-receive! m payload)
  (case (message-number payload)
    [(80)
     (define r (decode-msg:global-request payload))
     (define reply? (msg:global-request-reply? r))
     (when reply?
       (set-mux-owed! m (add1 (mux-owed m)))
       (when (> (mux-owed m) (mux-max-owed m)) (protocol-error "too many unanswered requests")))
     (list (global-requested (msg:global-request-name r) (msg:global-request-data r) reply?))]
    [(81) (global-answer m (msg:request-success-data (decode-msg:request-success payload)))]
    [(82) (decode-msg:request-failure payload) (global-answer m #f)]
    [(90)
     (define o (decode-msg:channel-open payload))
     (cond
       [(>= (mux-theirs m) (mux-max-channels m))
        (send! m (msg:channel-open-failure (msg:channel-open-sender o) OPEN-RESOURCE-SHORTAGE #"too many channels" #""))
        '()]
       [else
        (define ch (new-channel! m 'asked (msg:channel-open-sender o) (msg:channel-open-window o) (packet-size (msg:channel-open-max-packet o))))
        (list (channel-asked (channel-id ch) (msg:channel-open-type o) (msg:channel-open-data o)))])]
    [(91)
     (define o (decode-msg:channel-open-confirmation payload))
     (define ch (opening m (msg:channel-open-confirmation-recipient o)))
     (set-channel-state! ch 'open)
     (set-channel-remote! ch (msg:channel-open-confirmation-sender o))
     (set-channel-send-window! ch (msg:channel-open-confirmation-window o))
     (set-channel-send-max! ch (packet-size (msg:channel-open-confirmation-max-packet o)))
     (list (channel-opened (channel-id ch) (msg:channel-open-confirmation-data o)))]
    [(92)
     (define f (decode-msg:channel-open-failure payload))
     (define ch (opening m (msg:channel-open-failure-recipient f)))
     (remove-channel! m ch)
     (list (channel-open-failed (channel-id ch) (msg:channel-open-failure-code f) (bytes->string/utf-8 (msg:channel-open-failure-description f) #\uFFFD)))]
    [(93)
     (define w (decode-msg:channel-window-adjust payload))
     (define ch (open-channel m (msg:channel-window-adjust-recipient w)))
     (define before (channel-send-window ch))
     (define after (+ before (msg:channel-window-adjust-count w)))
     (when (> after #xFFFFFFFF) (protocol-error "window too large"))
     (set-channel-send-window! ch after)
     (if (and (zero? before) (positive? after) (not (channel-eof-sent? ch)) (not (channel-close-sent? ch))) (list (channel-writable (channel-id ch))) '())]
    [(94) (define d (decode-msg:channel-data payload)) (got-data m (msg:channel-data-recipient d) #f (msg:channel-data-data d))]
    [(95) (define d (decode-msg:channel-extended-data payload))
          (got-data m (msg:channel-extended-data-recipient d) (msg:channel-extended-data-code d) (msg:channel-extended-data-data d))]
    [(96)
     (define ch (open-channel m (msg:channel-eof-recipient (decode-msg:channel-eof payload))))
     (when (channel-eof-got? ch) (protocol-error "EOF twice on a channel"))
     (set-channel-eof-got?! ch #t)
     (if (channel-close-sent? ch) '() (list (channel-ended (channel-id ch))))]
    [(97)
     (define ch (open-channel m (msg:channel-close-recipient (decode-msg:channel-close payload))))
     (unless (channel-close-sent? ch) (send! m (msg:channel-close (channel-remote ch))))
     (remove-channel! m ch)
     (list (channel-closed (channel-id ch)))]
    [(98)
     (define r (decode-msg:channel-request payload))
     (define ch (open-channel m (msg:channel-request-recipient r)))
     (cond
       ;; the peer has not seen our CLOSE yet; it will get no answer after it
       [(channel-close-sent? ch) '()]
       [else
        (define reply? (msg:channel-request-reply? r))
        (when reply?
          (set-channel-owed! ch (add1 (channel-owed ch)))
          (when (> (channel-owed ch) (mux-max-owed m)) (protocol-error "too many unanswered requests")))
        (list (channel-requested (channel-id ch) (msg:channel-request-name r) (msg:channel-request-data r) reply?))])]
    [(99) (channel-answer m (msg:channel-success-recipient (decode-msg:channel-success payload)) #t)]
    [(100) (channel-answer m (msg:channel-failure-recipient (decode-msg:channel-failure payload)) #f)]
    [else #f]))

;; what we put into one packet, whatever the peer would take (RFC 4253 §6.1: 32768 always works)
(define (packet-size announced)
  (when (zero? announced) (protocol-error "maximum packet size 0"))
  (min announced 32768))

(define (opening m id)
  (define ch (hash-ref (mux-channels m) id #f))
  (unless (and ch (eq? 'opening (channel-state ch))) (protocol-error "answer for a channel that was not asked for"))
  ch)
(define (open-channel m id)
  (define ch (hash-ref (mux-channels m) id #f))
  (unless (and ch (eq? 'open (channel-state ch))) (protocol-error "message for channel ~a, which is not open" id))
  ch)

(define (got-data m id code data)
  (define ch (open-channel m id))
  (define n (bytes-length data))
  (when (channel-eof-got? ch) (protocol-error "data after EOF"))
  (when (> n (channel-left ch)) (protocol-error "more data than the window allows"))
  (set-channel-left! ch (- (channel-left ch) n))
  (if (or (zero? n) (channel-close-sent? ch)) '() (list (channel-data id code data))))

(define (channel-answer m id ok?)
  (define ch (open-channel m id))
  (define tags (channel-tags ch))
  (when (null? tags) (protocol-error "answer without a request"))
  (set-channel-tags! ch (cdr tags))
  (if (channel-close-sent? ch) '() (list (channel-replied id (car tags) ok?))))
(define (global-answer m data)
  (define tags (mux-tags m))
  (when (null? tags) (protocol-error "answer without a request"))
  (set-mux-tags! m (cdr tags))
  (list (global-replied (car tags) data)))
