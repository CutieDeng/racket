#lang racket/base
;; The streams of one QUIC connection (RFC 9000 §2 - §4, §19): stream IDs and stream limits, the
;; sending and receiving state machines (§3), stream and connection flow control (§4), and the
;; frames that carry them. One `streams` per connection, made by make-streams and changed in place.
;;
;; The connection engine hands received frames in (streams-handle-frame!), takes frames to send
;; (streams-next-frames!), and reports which of those were acknowledged or lost; nothing here knows
;; packets. The application side opens, writes, finishes, reads, resets and stops streams, and takes
;; events (streams-take-events!):
;;   (list 'new-stream id)  (list 'readable id)  (list 'writable id)  (list 'reset id code)
;;   (list 'stop-sending id code)  (list 'streams-available bidi?)
;;   (list 'stream-closed id): both directions are done and the stream is forgotten
;; Errors of the peer raise exn:fail:quic; misuse by the application raises exn:fail:contract.

(require "ranges.rkt"
         "recv-buffer.rkt"
         "send-buffer.rkt"
         "../../wire/util/error.rkt"
         "../../wire/util/varint.rkt"
         "../../wire/util/frame.rkt"
         "../../wire/util/transport-params.rkt")

(provide make-streams
         streams?
         stream-id-server?
         stream-id-uni?
         make-stream-id
         streams-set-peer-params!
         streams-early-rejected!
         streams-handle-frame!
         streams-next-frames!
         streams-pending?
         streams-on-frame-acked!
         streams-on-frame-lost!
         streams-open!
         streams-write!
         streams-finish!
         streams-read!
         streams-reset!
         streams-stop-sending!
         streams-take-events!
         streams-send-buffered
         streams-readable
         streams-stream-state
         streams-count
         streams-data-sent
         streams-data-received
         streams-send-max-data
         streams-recv-max-data)

(define (stream-id-server? id) (bitwise-bit-set? id 0))
(define (stream-id-uni? id) (bitwise-bit-set? id 1))
(define (stream-index id) (arithmetic-shift id -2))
(define (make-stream-id index server? uni?) (+ (* 4 index) (if server? 1 0) (if uni? 2 0)))

;; send: send-buffer or #f (receive-only); send-state: 'ready 'send 'data-sent 'data-recvd
;; 'reset-sent 'reset-recvd. recv: recv-buffer or #f (send-only); recv-state: 'recv 'size-known
;; 'data-recvd 'data-read 'reset-recvd 'reset-read.
(struct stream (id
                send [send-state #:mutable]
                [send-limit #:mutable]        ; the peer's MAX_STREAM_DATA
                [blocked-at #:mutable]        ; the limit a STREAM_DATA_BLOCKED was sent for, or #f
                [reset-code #:mutable] [reset-final #:mutable]
                recv [recv-state #:mutable]
                [recv-limit #:mutable]        ; our MAX_STREAM_DATA
                recv-window
                [stop-code #:mutable]         ; our STOP_SENDING code, or #f
                [peer-reset-code #:mutable])) ; the peer's RESET_STREAM code, or #f

(struct streams (server? table local-tp reassembly-factor
                 [peer-tp #:mutable]
                 ;; streams the peer opens: our limits, how many it opened, how many closed
                 [peer-bidi-limit #:mutable] [peer-uni-limit #:mutable]
                 [peer-bidi-opened #:mutable] [peer-uni-opened #:mutable]
                 [peer-bidi-closed #:mutable] [peer-uni-closed #:mutable]
                 ;; streams we open: the peer's limits, how many we opened
                 [local-bidi-limit #:mutable] [local-uni-limit #:mutable]
                 [local-bidi-opened #:mutable] [local-uni-opened #:mutable]
                 [bidi-blocked-at #:mutable] [uni-blocked-at #:mutable]
                 ;; connection flow control
                 [send-max-data #:mutable] [data-sent #:mutable] [data-blocked-at #:mutable]
                 [recv-max-data #:mutable] [data-received #:mutable] [data-consumed #:mutable]
                 [dirty #:mutable]            ; control frames to send, oldest first
                 [send-queue #:mutable]       ; streams with data to send, in turn
                 [events #:mutable]))         ; newest first

;; local-params: this endpoint's transport parameters (what it grants the peer); reassembly-factor:
;; see recv-buffer.rkt
(define (make-streams #:server? server? #:local-params tp
                      #:reassembly-factor [reassembly-factor DEFAULT-REASSEMBLY-FACTOR])
  (streams server? (make-hasheqv) tp reassembly-factor #f
           (transport-params-initial-max-streams-bidi tp) (transport-params-initial-max-streams-uni tp)
           0 0 0 0
           0 0 0 0 #f #f
           0 0 #f
           (transport-params-initial-max-data tp) 0 0
           '() '() '()))

(define (local-initiated? m id) (eq? (stream-id-server? id) (streams-server? m)))

(define (push-event! m ev)
  (unless (member ev (streams-events m)) (set-streams-events! m (cons ev (streams-events m)))))

(define (streams-take-events! m)
  (begin0 (reverse (streams-events m)) (set-streams-events! m '())))

(define (dirty! m item)
  (unless (member item (streams-dirty m)) (set-streams-dirty! m (append (streams-dirty m) (list item)))))

(define (enqueue! m id)
  (unless (memv id (streams-send-queue m)) (set-streams-send-queue! m (append (streams-send-queue m) (list id)))))

;; ---- peer transport parameters (limits on what we send)

;; Called with the peer's transport parameters (for 0-RTT first with the remembered ones, then with
;; the new ones; limits only grow, except across streams-early-rejected!).
(define (streams-set-peer-params! m tp)
  (set-streams-peer-tp! m tp)
  (set-streams-send-max-data! m (max (streams-send-max-data m) (transport-params-initial-max-data tp)))
  (set-streams-local-bidi-limit! m (max (streams-local-bidi-limit m) (transport-params-initial-max-streams-bidi tp)))
  (set-streams-local-uni-limit! m (max (streams-local-uni-limit m) (transport-params-initial-max-streams-uni tp)))
  (for ([s (in-hash-values (streams-table m))] #:when (stream-send s))
    (set-stream-send-limit! s (max (stream-send-limit s) (peer-initial-send-limit m (stream-id s)))))
  (requeue-all! m)
  ;; more streams open than allowed: only after streams-early-rejected!
  (when (> (streams-local-bidi-opened m) (streams-local-bidi-limit m)) (note-streams-blocked! m #t))
  (when (> (streams-local-uni-opened m) (streams-local-uni-limit m)) (note-streams-blocked! m #f))
  (push-event! m (list 'streams-available #t))
  (push-event! m (list 'streams-available #f)))

;; Client: the server rejected 0-RTT, so it processed none of what was sent so far and the limits
;; remembered from an earlier connection do not hold (RFC 9000 §7.4.1). The streams the application
;; opened stay open, but for the transport nothing has been sent on them: their data goes again as
;; new data, under the limits in tp (the server's new transport parameters; #f: not known yet, then
;; nothing is allowed until streams-set-peer-params!). A stream with an ID beyond the new stream limit
;; waits for MAX_STREAMS. The caller reports the 0-RTT packets lost first, so that the control
;; frames they carried go again.
(define (streams-early-rejected! m tp)
  (set-streams-peer-tp! m #f)
  (set-streams-send-max-data! m 0)
  (set-streams-local-bidi-limit! m 0)
  (set-streams-local-uni-limit! m 0)
  (set-streams-bidi-blocked-at! m #f)
  (set-streams-uni-blocked-at! m #f)
  (set-streams-data-blocked-at! m #f)
  (for ([s (in-hash-values (streams-table m))] #:when (stream-send s))
    (define sb (stream-send s))
    (send-buffer-rewind! sb)
    (set-stream-send-limit! s 0)
    (set-stream-blocked-at! s #f)
    (case (stream-send-state s)
      [(send data-sent) (set-stream-send-state! s 'ready)]
      [(reset-sent) (set-stream-reset-final! s (send-buffer-next-offset sb))]
      [else (void)]))
  (set-streams-data-sent! m (for/sum ([s (in-hash-values (streams-table m))] #:when (stream-send s))
                              (send-buffer-next-offset (stream-send s))))
  (when tp (streams-set-peer-params! m tp)))

;; Whether the peer's stream limit allows frames for stream id. Always so for a stream opened under
;; the limit; not for one opened for 0-RTT that was rejected, when the new limit is lower.
(define (within-stream-limit? m id)
  (or (not (local-initiated? m id))
      (< (stream-index id) (if (stream-id-uni? id) (streams-local-uni-limit m) (streams-local-bidi-limit m)))))

;; STREAMS_BLOCKED, once per limit (§4.6)
(define (note-streams-blocked! m bidi?)
  (define limit (if bidi? (streams-local-bidi-limit m) (streams-local-uni-limit m)))
  (unless (eqv? limit (if bidi? (streams-bidi-blocked-at m) (streams-uni-blocked-at m)))
    (if bidi? (set-streams-bidi-blocked-at! m limit) (set-streams-uni-blocked-at! m limit))
    (dirty! m (if bidi? 'streams-blocked-bidi 'streams-blocked-uni))))

;; what the peer allows us to send on a new stream (RFC 9000 §18.2)
(define (peer-initial-send-limit m id)
  (define tp (streams-peer-tp m))
  (cond
    [(not tp) 0]
    [(stream-id-uni? id) (transport-params-initial-max-stream-data-uni tp)]
    [(local-initiated? m id) (transport-params-initial-max-stream-data-bidi-remote tp)]
    [else (transport-params-initial-max-stream-data-bidi-local tp)]))

;; what we allow the peer to send on a new stream
(define (local-initial-recv-window m id)
  (define tp (streams-local-tp m))
  (cond
    [(stream-id-uni? id) (transport-params-initial-max-stream-data-uni tp)]
    [(local-initiated? m id) (transport-params-initial-max-stream-data-bidi-local tp)]
    [else (transport-params-initial-max-stream-data-bidi-remote tp)]))

(define (new-stream! m id)
  (define local? (local-initiated? m id))
  (define uni? (stream-id-uni? id))
  (define has-send? (or (not uni?) local?))
  (define has-recv? (or (not uni?) (not local?)))
  (define window (local-initial-recv-window m id))
  (define s (stream id
                    (and has-send? (make-send-buffer)) (and has-send? 'ready)
                    (peer-initial-send-limit m id) #f #f #f
                    (and has-recv? (make-recv-buffer #:reassembly-factor (streams-reassembly-factor m))) (and has-recv? 'recv)
                    window window #f #f))
  (hash-set! (streams-table m) id s)
  s)

;; ---- application: opening

;; Opens a stream; returns its ID, or #f when the peer's limit is reached (STREAMS_BLOCKED is sent
;; and a 'streams-available event follows when the limit is raised).
(define (streams-open! m #:bidi? bidi?)
  (define opened (if bidi? (streams-local-bidi-opened m) (streams-local-uni-opened m)))
  (define limit (if bidi? (streams-local-bidi-limit m) (streams-local-uni-limit m)))
  (cond
    [(< opened limit)
     (if bidi? (set-streams-local-bidi-opened! m (add1 opened)) (set-streams-local-uni-opened! m (add1 opened)))
     (stream-id (new-stream! m (make-stream-id opened (streams-server? m) (not bidi?))))]
    [else (note-streams-blocked! m bidi?) #f]))

;; ---- received frames

(define (state-error id fmt . args) (apply raise-quic-error STREAM_STATE_ERROR #f (string-append "stream ~a: " fmt) id args))

;; The stream a frame of the peer refers to, opening peer streams up to it (§3.2), or #f for a stream
;; already closed. side: 'recv for frames about the peer's sending (STREAM, RESET_STREAM,
;; STREAM_DATA_BLOCKED), 'send for frames about ours (STOP_SENDING, MAX_STREAM_DATA).
(define (stream-for-frame m id side)
  ;; direction first: it does not depend on whether the stream is open
  (when (stream-id-uni? id)
    (case side
      [(recv) (when (local-initiated? m id) (state-error id "send-only, but the peer sent on it"))]
      [(send) (unless (local-initiated? m id) (state-error id "receive-only, but the peer controls our sending on it"))]))
  (define s
    (cond
      [(hash-ref (streams-table m) id #f)]
      [(local-initiated? m id)
       (define opened (if (stream-id-uni? id) (streams-local-uni-opened m) (streams-local-bidi-opened m)))
       (if (< (stream-index id) opened) #f (state-error id "not opened yet"))]
      [else
       (define uni? (stream-id-uni? id))
       (define opened (if uni? (streams-peer-uni-opened m) (streams-peer-bidi-opened m)))
       (define limit (if uni? (streams-peer-uni-limit m) (streams-peer-bidi-limit m)))
       (define index (stream-index id))
       (cond
         [(< index opened) #f]
         [(>= index limit)
          (raise-quic-error STREAM_LIMIT_ERROR #f "stream ~a beyond the limit of ~a ~a streams" id limit (if uni? "unidirectional" "bidirectional"))]
         [else
          (for ([i (in-range opened (add1 index))])
            (define nid (make-stream-id i (not (streams-server? m)) uni?))
            (new-stream! m nid)
            (push-event! m (list 'new-stream nid)))
          (if uni? (set-streams-peer-uni-opened! m (add1 index)) (set-streams-peer-bidi-opened! m (add1 index)))
          (hash-ref (streams-table m) id)])]))
  s)

(define (flow-error fmt . args) (apply raise-quic-error FLOW_CONTROL_ERROR #f fmt args))

;; frames other than these are not about streams and are ignored
(define (streams-handle-frame! m f)
  (cond
    [(stream-frame? f) (on-stream! m f)]
    [(reset-stream? f) (on-reset-stream! m f)]
    [(stop-sending? f) (on-stop-sending! m f)]
    [(max-data? f)
     (when (> (max-data-n f) (streams-send-max-data m))
       (set-streams-send-max-data! m (max-data-n f))
       (requeue-all! m))]
    [(max-stream-data? f)
     (define s (stream-for-frame m (max-stream-data-id f) 'send))
     (when (and s (> (max-stream-data-n f) (stream-send-limit s)))
       (set-stream-send-limit! s (max-stream-data-n f))
       (when (send-active? s) (enqueue! m (stream-id s))))]
    [(max-streams? f)
     (define bidi? (max-streams-bidi? f))
     (when (> (max-streams-n f) (if bidi? (streams-local-bidi-limit m) (streams-local-uni-limit m)))
       (define opened (if bidi? (streams-local-bidi-opened m) (streams-local-uni-opened m)))
       (define waiting? (> opened (if bidi? (streams-local-bidi-limit m) (streams-local-uni-limit m))))
       (if bidi? (set-streams-local-bidi-limit! m (max-streams-n f)) (set-streams-local-uni-limit! m (max-streams-n f)))
       (when waiting?   ; streams opened under a higher limit (streams-early-rejected!)
         (requeue-all! m)
         (when (> opened (max-streams-n f)) (note-streams-blocked! m bidi?)))
       (push-event! m (list 'streams-available bidi?)))]
    [(stream-data-blocked? f) (stream-for-frame m (stream-data-blocked-id f) 'recv) (void)]
    [else (void)]))   ; DATA_BLOCKED, STREAMS_BLOCKED: nothing to do, limits grow as data is read

(define (on-stream! m f)
  (define s (stream-for-frame m (stream-frame-id f) 'recv))
  (when s
    (define b (stream-recv s))
    (define end (+ (stream-frame-offset f) (bytes-length (stream-frame-data f))))
    (when (> end (stream-recv-limit s))
      (flow-error "stream ~a: data up to ~a beyond MAX_STREAM_DATA ~a" (stream-id s) end (stream-recv-limit s)))
    ;; after a reset the buffer checks the data and keeps none of it (recv-buffer-discard!)
    (define delta (recv-buffer-insert! b (stream-frame-offset f) (stream-frame-data f) (stream-frame-fin? f)))
    (account-received! m delta)
    (when (memq (stream-recv-state s) '(recv size-known))
      (when (recv-buffer-final-size b) (set-stream-recv-state! s 'size-known))
      (when (recv-buffer-complete? b) (set-stream-recv-state! s 'data-recvd))
      (cond
        [(stream-stop-code s) (discard-received! m s)]
        [(or (positive? (recv-buffer-readable b)) (recv-buffer-complete? b))
         (push-event! m (list 'readable (stream-id s)))]))))

(define (account-received! m delta)
  (set-streams-data-received! m (+ (streams-data-received m) delta))
  (when (> (streams-data-received m) (streams-recv-max-data m))
    (flow-error "~a bytes received beyond MAX_DATA ~a" (streams-data-received m) (streams-recv-max-data m))))

(define (on-reset-stream! m f)
  (define s (stream-for-frame m (reset-stream-id f) 'recv))
  (when s
    (define b (stream-recv s))
    (define final (reset-stream-final-size f))
    (when (> final (stream-recv-limit s))
      (flow-error "stream ~a: final size ~a beyond MAX_STREAM_DATA ~a" (stream-id s) final (stream-recv-limit s)))
    (account-received! m (recv-buffer-set-final-size! b final))
    (when (memq (stream-recv-state s) '(recv size-known))
      ;; what was not read counts as consumed (§4.5)
      (consume! m (- final (recv-buffer-read-offset b)))
      ;; also the chunks past a gap, which reading in order does not reach
      (recv-buffer-discard! b)
      (cond
        [(stream-stop-code s) (set-stream-recv-state! s 'reset-read) (maybe-close! m s)]
        [else
         (set-stream-recv-state! s 'reset-recvd)
         (set-stream-peer-reset-code! s (reset-stream-code f))
         (push-event! m (list 'reset (stream-id s) (reset-stream-code f)))]))))

(define (on-stop-sending! m f)
  (define s (stream-for-frame m (stop-sending-id f) 'send))
  (when (and s (memq (stream-send-state s) '(ready send data-sent)))
    (push-event! m (list 'stop-sending (stream-id s) (stop-sending-code f)))
    (reset-send! m s (stop-sending-code f))))

;; ---- application: data

(define (stream-of who m id)
  (or (hash-ref (streams-table m) id #f) (raise-arguments-error who "no such stream" "id" id)))

(define (send-active? s) (memq (stream-send-state s) '(ready send data-sent)))

(define (streams-write! m id bs)
  (define s (stream-of 'streams-write! m id))
  (unless (and (stream-send s) (memq (stream-send-state s) '(ready send)) (not (send-buffer-finished? (stream-send s))))
    (raise-arguments-error 'streams-write! "stream not writable" "id" id "state" (stream-send-state s)))
  (send-buffer-write! (stream-send s) bs)
  (enqueue! m id))

(define (streams-finish! m id)
  (define s (stream-of 'streams-finish! m id))
  (unless (and (stream-send s) (memq (stream-send-state s) '(ready send)))
    (raise-arguments-error 'streams-finish! "stream not writable" "id" id "state" (stream-send-state s)))
  (send-buffer-finish! (stream-send s))
  (enqueue! m id))

;; Up to n bytes. Returns (values bytes status): status 'open, 'fin (everything read; bytes may be
;; the last of it), or (list 'reset code) (the peer abandoned the stream; the reset is now read).
(define (streams-read! m id n)
  (define s (stream-of 'streams-read! m id))
  (define b (stream-recv s))
  (unless b (raise-arguments-error 'streams-read! "send-only stream" "id" id))
  (case (stream-recv-state s)
    [(reset-recvd reset-read)
     (define code (stream-peer-reset-code s))
     (set-stream-recv-state! s 'reset-read)
     (maybe-close! m s)
     (values #"" (list 'reset code))]
    [(data-read) (values #"" 'fin)]
    [else
     (define data (recv-buffer-read! b n))
     (consume! m (bytes-length data))
     (maybe-raise-stream-limit! m s)
     (cond
       [(recv-buffer-finished? b)
        (set-stream-recv-state! s 'data-read)
        (maybe-close! m s)
        (values data 'fin)]
       [else (values data 'open)])]))

(define (consume! m n)
  (set-streams-data-consumed! m (+ (streams-data-consumed m) n))
  (define window (transport-params-initial-max-data (streams-local-tp m)))
  (when (>= (* 2 (- (+ (streams-data-consumed m) window) (streams-recv-max-data m))) window)
    (set-streams-recv-max-data! m (+ (streams-data-consumed m) window))
    (dirty! m 'max-data)))

(define (maybe-raise-stream-limit! m s)
  (when (eq? (stream-recv-state s) 'recv)
    (define read (recv-buffer-read-offset (stream-recv s)))
    (define window (stream-recv-window s))
    (when (>= (* 2 (- (+ read window) (stream-recv-limit s))) window)
      (set-stream-recv-limit! s (+ read window))
      (dirty! m (cons 'max-stream-data (stream-id s))))))

;; drop received data unread (after STOP_SENDING); it counts as consumed
(define (discard-received! m s)
  (define b (stream-recv s))
  (consume! m (bytes-length (recv-buffer-read! b (recv-buffer-buffered b))))
  (when (recv-buffer-complete? b)
    (set-stream-recv-state! s 'data-read)
    (maybe-close! m s)))

;; ---- application: abandoning

(define (streams-reset! m id code)
  (define s (stream-of 'streams-reset! m id))
  (unless (stream-send s) (raise-arguments-error 'streams-reset! "receive-only stream" "id" id))
  (when (send-active? s) (reset-send! m s code)))

(define (reset-send! m s code)
  (set-stream-send-state! s 'reset-sent)
  (set-stream-reset-code! s code)
  (set-stream-reset-final! s (send-buffer-next-offset (stream-send s)))
  (set-streams-send-queue! m (remv (stream-id s) (streams-send-queue m)))
  (dirty! m (cons 'reset (stream-id s))))

(define (streams-stop-sending! m id code)
  (define s (stream-of 'streams-stop-sending! m id))
  (unless (stream-recv s) (raise-arguments-error 'streams-stop-sending! "send-only stream" "id" id))
  (when (and (memq (stream-recv-state s) '(recv size-known)) (not (stream-stop-code s)))
    (set-stream-stop-code! s code)
    (dirty! m (cons 'stop id))
    (discard-received! m s)))

;; ---- closing (§3.5): a stream whose both directions are done leaves the table; a peer stream that
;; closes makes room for another (MAX_STREAMS)

(define (maybe-close! m s)
  (when (and (or (not (stream-send s)) (memq (stream-send-state s) '(data-recvd reset-recvd)))
             (or (not (stream-recv s)) (memq (stream-recv-state s) '(data-read reset-read))))
    (define id (stream-id s))
    (hash-remove! (streams-table m) id)
    (set-streams-send-queue! m (remv id (streams-send-queue m)))
    (push-event! m (list 'stream-closed id))
    (unless (local-initiated? m id)
      (define uni? (stream-id-uni? id))
      (define tp (streams-local-tp m))
      (define initial (if uni? (transport-params-initial-max-streams-uni tp) (transport-params-initial-max-streams-bidi tp)))
      (define closed (add1 (if uni? (streams-peer-uni-closed m) (streams-peer-bidi-closed m))))
      (if uni? (set-streams-peer-uni-closed! m closed) (set-streams-peer-bidi-closed! m closed))
      (define limit (if uni? (streams-peer-uni-limit m) (streams-peer-bidi-limit m)))
      (define new (min MAX-STREAMS-LIMIT (+ closed initial)))
      (when (and (> new limit) (>= (* 2 (- new limit)) initial))
        (if uni? (set-streams-peer-uni-limit! m new) (set-streams-peer-bidi-limit! m new))
        (dirty! m (if uni? 'max-streams-uni 'max-streams-bidi))))))

;; ---- frames to send

(define (requeue-all! m)
  (for ([s (in-hash-values (streams-table m))] #:when (and (stream-send s) (send-active? s)))
    (enqueue! m (stream-id s))))

(define (streams-pending? m)
  (or (for/or ([item (in-list (streams-dirty m))]) (not (held-back? m item)))
      (for/or ([id (in-list (streams-send-queue m))])
        (define s (hash-ref (streams-table m) id #f))
        (and s (send-active? s) (within-stream-limit? m id)
             (send-buffer-pending? (stream-send s) (new-data-limit m s))))))

;; new data allowed on s: the stream limit and the connection's remaining credit
(define (new-data-limit m s)
  (min (stream-send-limit s)
       (+ (send-buffer-next-offset (stream-send s)) (- (streams-send-max-data m) (streams-data-sent m)))))

;; a control item for a stream the peer's stream limit does not allow yet
(define (held-back? m item) (and (pair? item) (not (within-stream-limit? m (cdr item)))))

;; the frame for a control item, or #f when it no longer applies
(define (control-frame m item)
  (define (live id) (hash-ref (streams-table m) id #f))
  (cond
    [(eq? item 'max-data) (max-data (streams-recv-max-data m))]
    [(eq? item 'max-streams-bidi) (max-streams #t (streams-peer-bidi-limit m))]
    [(eq? item 'max-streams-uni) (max-streams #f (streams-peer-uni-limit m))]
    [(eq? item 'data-blocked)
     (and (= (streams-data-sent m) (streams-send-max-data m)) (data-blocked (streams-send-max-data m)))]
    [(eq? item 'streams-blocked-bidi)
     (and (>= (streams-local-bidi-opened m) (streams-local-bidi-limit m)) (streams-blocked #t (streams-local-bidi-limit m)))]
    [(eq? item 'streams-blocked-uni)
     (and (>= (streams-local-uni-opened m) (streams-local-uni-limit m)) (streams-blocked #f (streams-local-uni-limit m)))]
    [else
     (define s (live (cdr item)))
     (and s
          (case (car item)
            [(max-stream-data) (and (eq? (stream-recv-state s) 'recv) (not (stream-stop-code s))
                                    (max-stream-data (stream-id s) (stream-recv-limit s)))]
            [(stream-data-blocked) (and (send-active? s) (= (send-buffer-next-offset (stream-send s)) (stream-send-limit s))
                                        (stream-data-blocked (stream-id s) (stream-send-limit s)))]
            [(reset) (and (eq? (stream-send-state s) 'reset-sent)
                          (reset-stream (stream-id s) (stream-reset-code s) (stream-reset-final s)))]
            [(stop) (and (memq (stream-recv-state s) '(recv size-known)) (stream-stop-code s)
                         (stop-sending (stream-id s) (stream-stop-code s)))]
            [else #f]))]))

;; Frames to send, at most `budget` bytes in all: control frames first, then STREAM frames, one
;; stream after another.
(define (streams-next-frames! m budget)
  (define out '())
  (define left budget)
  (define (emit! f) (set! out (cons f out)) (set! left (- left (frame-size f))))
  ;; control frames: the ones that fit go, the rest wait
  (set-streams-dirty!
   m
   (for/fold ([keep '()] #:result (reverse keep)) ([item (in-list (streams-dirty m))])
     (define held? (held-back? m item))
     (define f (and (not held?) (control-frame m item)))
     (cond
       [held? (cons item keep)]
       [(not f) keep]
       [(<= (frame-size f) left) (emit! f) keep]
       [else (cons item keep)])))
  ;; STREAM frames
  (let loop ([queue (streams-send-queue m)] [later '()])
    (cond
      [(null? queue) (set-streams-send-queue! m (reverse later))]
      [else
       (define id (car queue))
       (define s (hash-ref (streams-table m) id #f))
       (define sb (and s (send-active? s) (stream-send s)))
       (define limit (and sb (new-data-limit m s)))
       (cond
         [(not sb) (loop (cdr queue) later)]
         [(not (within-stream-limit? m id)) (loop (cdr queue) later)]   ; queued again when the limit is raised
         [(not (send-buffer-pending? sb limit))
          (note-blocked! m s)
          (loop (cdr queue) later)]
         [else
          (define max-len (- left (stream-frame-overhead id MAX-VARINT left)))
          (cond
            [(< max-len 1) (set-streams-send-queue! m (append (reverse later) queue))]
            [else
             (define before (send-buffer-next-offset sb))
             (define-values (offset data fin?) (send-buffer-next! sb max-len limit))
             (cond
               [(not offset) (set-streams-send-queue! m (append (reverse later) queue))]
               [else
                (set-streams-data-sent! m (+ (streams-data-sent m) (- (send-buffer-next-offset sb) before)))
                (when (eq? (stream-send-state s) 'ready) (set-stream-send-state! s 'send))
                (when (send-buffer-all-sent? sb) (set-stream-send-state! s 'data-sent))
                (emit! (stream-frame id offset data fin?))
                (if (send-buffer-pending? sb (new-data-limit m s))
                    (loop (cdr queue) (cons id later))   ; its turn again after the others
                    (begin (note-blocked! m s) (loop (cdr queue) later)))])])])]))
  (reverse out))

;; data waiting that flow control holds back: say so once per limit (§4.1)
(define (note-blocked! m s)
  (define sb (stream-send s))
  (when (< (send-buffer-next-offset sb) (send-buffer-written sb))
    (define next (send-buffer-next-offset sb))
    (cond
      [(>= next (stream-send-limit s))
       (unless (eqv? (stream-blocked-at s) (stream-send-limit s))
         (set-stream-blocked-at! s (stream-send-limit s))
         (dirty! m (cons 'stream-data-blocked (stream-id s))))]
      [(>= (streams-data-sent m) (streams-send-max-data m))
       (unless (eqv? (streams-data-blocked-at m) (streams-send-max-data m))
         (set-streams-data-blocked-at! m (streams-send-max-data m))
         (dirty! m 'data-blocked))])))

;; ---- acknowledgments and losses of frames streams-next-frames! returned

(define (streams-on-frame-acked! m f)
  (cond
    [(stream-frame? f)
     (define s (hash-ref (streams-table m) (stream-frame-id f) #f))
     (when (and s (memq (stream-send-state s) '(send data-sent)))
       (define sb (stream-send s))
       (send-buffer-on-acked! sb (stream-frame-offset f) (bytes-length (stream-frame-data f)) (stream-frame-fin? f))
       (push-event! m (list 'writable (stream-id s)))
       (when (and (eq? (stream-send-state s) 'data-sent) (send-buffer-all-acked? sb))
         (set-stream-send-state! s 'data-recvd)
         (maybe-close! m s)))]
    [(reset-stream? f)
     (define s (hash-ref (streams-table m) (reset-stream-id f) #f))
     (when (and s (eq? (stream-send-state s) 'reset-sent))
       (set-stream-send-state! s 'reset-recvd)
       (maybe-close! m s))]
    [else (void)]))

;; RFC 9000 §13.3: what a lost frame carried is sent again if it still matters (control frames are
;; rebuilt with current values)
(define (streams-on-frame-lost! m f)
  (cond
    [(stream-frame? f)
     (define s (hash-ref (streams-table m) (stream-frame-id f) #f))
     (when (and s (memq (stream-send-state s) '(send data-sent)))
       (send-buffer-on-lost! (stream-send s) (stream-frame-offset f) (bytes-length (stream-frame-data f)) (stream-frame-fin? f))
       (enqueue! m (stream-id s)))]
    [(reset-stream? f) (dirty! m (cons 'reset (reset-stream-id f)))]
    [(stop-sending? f) (dirty! m (cons 'stop (stop-sending-id f)))]
    [(max-data? f) (when (= (max-data-n f) (streams-recv-max-data m)) (dirty! m 'max-data))]
    [(max-stream-data? f)
     (define s (hash-ref (streams-table m) (max-stream-data-id f) #f))
     (when (and s (= (max-stream-data-n f) (stream-recv-limit s))) (dirty! m (cons 'max-stream-data (stream-id s))))]
    [(max-streams? f)
     (define bidi? (max-streams-bidi? f))
     (when (= (max-streams-n f) (if bidi? (streams-peer-bidi-limit m) (streams-peer-uni-limit m)))
       (dirty! m (if bidi? 'max-streams-bidi 'max-streams-uni)))]
    [(data-blocked? f) (dirty! m 'data-blocked)]
    [(stream-data-blocked? f) (dirty! m (cons 'stream-data-blocked (stream-data-blocked-id f)))]
    [(streams-blocked? f) (dirty! m (if (streams-blocked-bidi? f) 'streams-blocked-bidi 'streams-blocked-uni))]
    [else (void)]))

;; ---- queries

(define (streams-send-buffered m id)
  (define s (stream-of 'streams-send-buffered m id))
  (if (and (stream-send s) (send-active? s)) (send-buffer-buffered (stream-send s)) 0))

(define (streams-readable m id)
  (define s (stream-of 'streams-readable m id))
  (if (stream-recv s) (recv-buffer-readable (stream-recv s)) 0))

;; (values send-state recv-state), #f for a direction the stream does not have; (values #f #f) for a
;; closed stream
(define (streams-stream-state m id)
  (define s (hash-ref (streams-table m) id #f))
  (if s (values (stream-send-state s) (stream-recv-state s)) (values #f #f)))

(define (streams-count m) (hash-count (streams-table m)))
