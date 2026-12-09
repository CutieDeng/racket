#lang racket/base
;; net/quic stream (stream/util): range sets, the receive and send buffers, and two `streams` (client
;; and server) passing frames to each other directly, as packets that the test loses, reorders and
;; duplicates with a fixed seed. Checks data integrity, flow control at both levels, stream limits,
;; resets, STOP_SENDING, closing, and the errors of RFC 9000 §4 and §19.

(require rackunit
         racket/list
         net/quic/wire/util/error
         net/quic/wire/util/frame
         net/quic/wire/util/transport-params
         net/quic/stream/util/ranges
         net/quic/stream/util/recv-buffer
         net/quic/stream/util/send-buffer
         net/quic/stream/util/streams)

(define-syntax-rule (check-member x xs) (check-not-false (member x xs) (format "~s in ~s" x xs)))

(define (quic-error? code) (lambda (e) (and (exn:fail:quic? e) (= (exn:fail:quic-code e) code))))

;; ---- ranges

(test-case "range sets"
  (define rs (ranges-add (ranges-add (ranges-add empty-ranges 10 20) 30 40) 20 25))
  (check-equal? rs '((10 . 25) (30 . 40)) "touching ranges merge")
  (check-equal? (ranges-add rs 0 100) '((0 . 100)))
  (check-equal? (ranges-add rs 25 30) '((10 . 40)))
  (check-equal? (ranges-add rs 5 5) rs "empty range")
  (check-equal? (ranges-remove rs 15 35) '((10 . 15) (35 . 40)))
  (check-equal? (ranges-remove rs 0 100) '())
  (check-true (ranges-contains? rs 10))
  (check-false (ranges-contains? rs 25))
  (check-equal? (ranges-covered-from rs 12) 25)
  (check-equal? (ranges-covered-from rs 26) 26)
  (check-equal? (ranges-gaps rs 0 50) '((0 . 10) (25 . 30) (40 . 50)))
  (check-equal? (ranges-gaps rs 12 22) '())
  (check-equal? (ranges-size rs) 25)
  (check-equal? (ranges-last rs) '(30 . 40))
  ;; against a set of integers
  (random-seed 42)
  (for ([round 200])
    (define-values (r model)
      (for/fold ([r empty-ranges] [model (hasheqv)]) ([i 20])
        (define s (random 100)) (define e (+ s (random 15)))
        (if (zero? (random 3))
            (values (ranges-remove r s e) (for/fold ([m model]) ([k (in-range s e)]) (hash-remove m k)))
            (values (ranges-add r s e) (for/fold ([m model]) ([k (in-range s e)]) (hash-set m k #t))))))
    (check-equal? (for/list ([k 120] #:when (ranges-contains? r k)) k) (sort (hash-keys model) <))
    (check-true (for/and ([a (in-list r)] [b (in-list (if (null? r) '() (cdr r)))]) (< (cdr a) (car b))) "sorted, disjoint, not touching")))

;; ---- receive buffer

(test-case "receive buffer: reassembly and final size"
  (define b (make-recv-buffer))
  (check-equal? (recv-buffer-insert! b 5 #"fghij" #f) 10)
  (check-equal? (recv-buffer-readable b) 0)
  (check-equal? (recv-buffer-insert! b 0 #"abc" #f) 0)
  (check-equal? (recv-buffer-readable b) 3)
  (check-equal? (recv-buffer-insert! b 2 #"cdeXY" #f) 0 "overlap: the first copy is kept")
  (check-equal? (recv-buffer-readable b) 10)
  (check-equal? (recv-buffer-read! b 4) #"abcd")
  (check-equal? (recv-buffer-insert! b 0 #"abcdefgh" #f) 0 "already read: dropped")
  (check-equal? (recv-buffer-insert! b 10 #"k" #t) 1)
  (check-true (recv-buffer-complete? b))
  (check-false (recv-buffer-finished? b))
  (check-equal? (recv-buffer-read! b 100) #"efghijk")
  (check-true (recv-buffer-finished? b))
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (recv-buffer-insert! b 11 #"x" #f)) "past the final size")
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (recv-buffer-insert! b 0 #"" #t)) "another final size")
  (define b2 (make-recv-buffer))
  (recv-buffer-insert! b2 0 #"0123456789" #f)
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (recv-buffer-insert! b2 0 #"01234" #t)) "final size below data")
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (recv-buffer-set-final-size! b2 9)))
  (check-equal? (recv-buffer-set-final-size! b2 20) 10)
  ;; random pieces, duplicated and out of order
  (random-seed 7)
  (for ([round 50])
    (define data (apply bytes (for/list ([i (+ 1 (random 3000))]) (random 256))))
    (define n (bytes-length data))
    (define pieces
      (shuffle (for*/list ([k 3] [i (in-range 0 n 97)])
                 (define s (max 0 (- i (random 50)))) (define e (min n (+ i 97 (random 50))))
                 (cons s e))))
    (define b (make-recv-buffer))
    (define out (open-output-bytes))
    (for ([p (in-list pieces)])
      (recv-buffer-insert! b (car p) (subbytes data (car p) (cdr p)) (= (cdr p) n))
      (write-bytes (recv-buffer-read! b (random 500)) out))
    (write-bytes (recv-buffer-read! b n) out)
    (check-equal? (get-output-bytes out) data)
    (check-true (recv-buffer-finished? b))
    (check-equal? (recv-buffer-buffered b) 0)))

;; ---- send buffer

(test-case "send buffer: new data, limits, loss, acknowledgment, FIN"
  (define b (make-send-buffer))
  (send-buffer-write! b #"0123456789")
  (check-false (send-buffer-pending? b 0) "flow control at 0")
  (define-values (o1 d1 f1) (send-buffer-next! b 4 100))
  (check-equal? (list o1 d1 f1) '(0 #"0123" #f))
  (define-values (o2 d2 f2) (send-buffer-next! b 100 8))
  (check-equal? (list o2 d2 f2) '(4 #"4567" #f) "up to the limit")
  (send-buffer-finish! b)
  (check-exn exn:fail:contract? (lambda () (send-buffer-write! b #"x")))
  (define-values (o3 d3 f3) (send-buffer-next! b 100 100))
  (check-equal? (list o3 d3 f3) '(8 #"89" #t))
  (check-true (send-buffer-all-sent? b))
  (define-values (o4 d4 f4) (send-buffer-next! b 100 100))
  (check-false o4 "nothing left")
  (send-buffer-on-lost! b 4 4 #f)
  (send-buffer-on-acked! b 8 2 #t)
  (send-buffer-on-lost! b 8 2 #t)
  (check-true (send-buffer-pending? b 0) "lost data goes again whatever the limit")
  (define-values (o5 d5 f5) (send-buffer-next! b 3 0))
  (check-equal? (list o5 d5 f5) '(4 #"456" #f))
  (define-values (o6 d6 f6) (send-buffer-next! b 3 0))
  (check-equal? (list o6 d6 f6) '(7 #"7" #f) "the acknowledged part of a lost frame is not sent again")
  (check-false (send-buffer-pending? b 100))
  (send-buffer-on-acked! b 0 4 #f)
  (check-equal? (send-buffer-buffered b) 6)
  (send-buffer-on-acked! b 4 3 #f)
  (send-buffer-on-acked! b 7 1 #f)
  (check-true (send-buffer-all-acked? b))
  (check-equal? (send-buffer-buffered b) 0)
  ;; a lost frame with the end of the data and the FIN: both go again in one frame
  (define e (make-send-buffer))
  (send-buffer-write! e #"xyz")
  (send-buffer-finish! e)
  (define-values (o9 d9 f9) (send-buffer-next! e 10 10))
  (check-equal? (list o9 d9 f9) '(0 #"xyz" #t))
  (send-buffer-on-lost! e 0 3 #t)
  (define-values (o10 d10 f10) (send-buffer-next! e 10 10))
  (check-equal? (list o10 d10 f10) '(0 #"xyz" #t))
  (define-values (o11 d11 f11) (send-buffer-next! e 10 10))
  (check-false o11 "the FIN is not sent a third time")
  ;; a lost FIN alone
  (define c (make-send-buffer))
  (send-buffer-write! c #"ab")
  (send-buffer-next! c 10 10)
  (send-buffer-finish! c)
  (define-values (o7 d7 f7) (send-buffer-next! c 10 10))
  (check-equal? (list o7 d7 f7) '(2 #"" #t))
  (send-buffer-on-lost! c 2 0 #t)
  (define-values (o8 d8 f8) (send-buffer-next! c 10 10))
  (check-equal? (list o8 d8 f8) '(2 #"" #t))
  ;; random losses: what arrives reassembles to what was written
  (random-seed 11)
  (for ([round 30])
    (define data (apply bytes (for/list ([i (+ 1 (random 5000))]) (random 256))))
    (define b (make-send-buffer))
    (define r (make-recv-buffer))
    (define written 0)
    (let loop ([steps 0])
      (when (< written (bytes-length data))
        (define k (min (bytes-length data) (+ written (random 700))))
        (send-buffer-write! b (subbytes data written k))
        (set! written k)
        (when (= written (bytes-length data)) (send-buffer-finish! b)))
      (define-values (o d f) (send-buffer-next! b (+ 1 (random 400)) (+ (send-buffer-next-offset b) (random 600))))
      (when o
        (cond
          [(zero? (random 4)) (send-buffer-on-lost! b o (bytes-length d) f)]
          [else (recv-buffer-insert! r o d f) (send-buffer-on-acked! b o (bytes-length d) f)]))
      (unless (or (send-buffer-all-acked? b) (> steps 5000)) (loop (add1 steps))))
    (check-true (send-buffer-all-acked? b))
    (check-equal? (recv-buffer-read! r (bytes-length data)) data)))

;; ---- two streams sets

(define (params #:max-data [md 100000] #:stream-data [sd 20000] #:bidi [sb 10] #:uni [su 10])
  (make-transport-params #:initial-max-data md
                         #:initial-max-stream-data-bidi-local sd
                         #:initial-max-stream-data-bidi-remote sd
                         #:initial-max-stream-data-uni sd
                         #:initial-max-streams-bidi sb
                         #:initial-max-streams-uni su))

(define (pair #:client [cp (params)] #:server [sp (params)])
  (define c (make-streams #:server? #f #:local-params cp))
  (define s (make-streams #:server? #t #:local-params sp))
  (streams-set-peer-params! c sp)
  (streams-set-peer-params! s cp)
  (values c s))

;; one round: each side sends packets of up to `budget` bytes of frames until it has nothing more
;; (or `max-packets`); each packet is lost with probability `loss`, else delivered (sometimes
;; twice), in shuffled order; the sender learns at once what was acknowledged or lost
(define (round! a b #:loss [loss 0] #:budget [budget 1200] #:max-packets [max-packets 50])
  (define packets
    (let loop ([acc '()] [n 0])
      (define fs (if (< n max-packets) (streams-next-frames! a budget) '()))
      (if (null? fs) (reverse acc) (loop (cons fs acc) (add1 n)))))
  (for ([fs (in-list (shuffle packets))])
    (check-true (<= (for/sum ([f fs]) (frame-size f)) budget) "packet within budget")
    (cond
      [(< (random) loss) (for ([f fs]) (streams-on-frame-lost! a f))]
      [else
       (for ([f fs]) (streams-handle-frame! b f))
       (when (< (random) 0.1) (for ([f fs]) (streams-handle-frame! b f)))
       (for ([f fs]) (streams-on-frame-acked! a f))]))
  (pair? packets))

(define (read-all! m id)
  (define out (open-output-bytes))
  (let loop ()
    (define-values (bs status) (streams-read! m id 100000))
    (write-bytes bs out)
    (if (eq? status 'open) (if (positive? (bytes-length bs)) (loop) (values (get-output-bytes out) 'open))
        (values (get-output-bytes out) status))))

(test-case "stream IDs and directions"
  (define-values (c s) (pair))
  (check-equal? (streams-open! c #:bidi? #t) 0)
  (check-equal? (streams-open! c #:bidi? #t) 4)
  (check-equal? (streams-open! c #:bidi? #f) 2)
  (check-equal? (streams-open! s #:bidi? #t) 1)
  (check-equal? (streams-open! s #:bidi? #f) 3)
  (check-true (stream-id-uni? 2))
  (check-true (stream-id-server? 3))
  (define-values (snd rcv) (streams-stream-state c 2))
  (check-equal? (list snd rcv) '(ready #f) "client unidirectional: send only")
  ;; the peer opening stream 8 opens 0 and 4 too (§3.2)
  (streams-take-events! s)
  (streams-handle-frame! s (stream-frame 8 0 #"x" #f))
  (check-equal? (streams-take-events! s) '((new-stream 0) (new-stream 4) (new-stream 8) (readable 8)))
  ;; frames that do not fit the stream's direction
  (check-exn (quic-error? STREAM_STATE_ERROR) (lambda () (streams-handle-frame! s (stream-frame 3 0 #"x" #f))) "data on our send-only stream")
  (check-exn (quic-error? STREAM_STATE_ERROR) (lambda () (streams-handle-frame! s (stop-sending 2 0))) "STOP_SENDING for a receive-only stream")
  (check-exn (quic-error? STREAM_STATE_ERROR) (lambda () (streams-handle-frame! s (max-stream-data 2 100))) "MAX_STREAM_DATA for a receive-only stream")
  (check-exn (quic-error? STREAM_STATE_ERROR) (lambda () (streams-handle-frame! s (reset-stream 3 0 0))) "RESET_STREAM for a send-only stream")
  (check-exn (quic-error? STREAM_STATE_ERROR) (lambda () (streams-handle-frame! s (stream-frame 5 0 #"x" #f))) "our stream, not opened yet")
  (check-exn (quic-error? STREAM_LIMIT_ERROR) (lambda () (streams-handle-frame! s (stream-frame (* 4 10) 0 #"x" #f))) "beyond MAX_STREAMS")
  (check-exn exn:fail:contract? (lambda () (streams-write! c 99 #"x")) "no such stream"))

(test-case "data both ways, with loss, reordering and duplicates"
  (random-seed 1234)
  (define-values (c s) (pair #:client (params #:max-data 30000 #:stream-data 8000 #:bidi 3)
                             #:server (params #:max-data 30000 #:stream-data 8000 #:bidi 3)))
  (define n-streams 12)
  (define sent (make-hasheqv))       ; id -> what the client wrote
  (define received (make-hasheqv))   ; id -> what the server read
  (define replies (make-hasheqv))    ; id -> what the client read back
  (define to-open n-streams)
  (define (open-more!)
    (let loop ()
      (when (> to-open 0)
        (define id (streams-open! c #:bidi? #t))
        (when id
          (set! to-open (sub1 to-open))
          (define data (apply bytes (for/list ([i (random 20000)]) (random 256))))
          (hash-set! sent id data)
          (streams-write! c id data)
          (streams-finish! c id)
          (loop)))))
  (open-more!)
  (for ([step 2000] #:break (= (hash-count replies) n-streams))
    (round! c s #:loss 0.15)
    (for ([ev (streams-take-events! s)])
      (when (memq (car ev) '(readable))
        (define id (cadr ev))
        (define-values (bs status) (read-all! s id))
        (hash-set! received id (bytes-append (hash-ref received id #"") bs))
        (when (eq? status 'fin)
          (streams-write! s id (subbytes (hash-ref received id) 0 (min 100 (bytes-length (hash-ref received id)))))
          (streams-finish! s id))))
    (round! s c #:loss 0.15)
    (for ([ev (streams-take-events! c)])
      (case (car ev)
        [(readable)
         (define id (cadr ev))
         (define-values (bs status) (read-all! c id))
         (when (eq? status 'fin) (hash-set! replies id bs))]
        [(streams-available) (open-more!)])))
  (check-equal? (hash-count replies) n-streams "all streams answered")
  (for ([(id data) (in-hash sent)])
    (check-equal? (hash-ref received id #f) data (format "stream ~a intact" id))
    (check-equal? (hash-ref replies id #f) (subbytes data 0 (min 100 (bytes-length data)))))
  ;; flow control kept: the receiver never raised FLOW_CONTROL_ERROR, and everything was consumed
  (check-equal? (streams-data-sent c) (for/sum ([d (in-hash-values sent)]) (bytes-length d)))
  ;; let the last acknowledgments through, then every stream is closed on both sides
  (for ([i 20]) (round! c s) (round! s c))
  (check-equal? (streams-count c) 0)
  (check-equal? (streams-count s) 0))

(test-case "flow control: limits held, BLOCKED frames, limits raised as data is read"
  (define-values (c s) (pair #:server (params #:max-data 5000 #:stream-data 3000)))
  (define a (streams-open! c #:bidi? #t))
  (define b (streams-open! c #:bidi? #t))
  (streams-write! c a (make-bytes 10000 1))
  (streams-write! c b (make-bytes 10000 2))
  (define fs (streams-next-frames! c 100000))
  (check-equal? (for/sum ([f fs] #:when (stream-frame? f)) (bytes-length (stream-frame-data f))) 5000 "connection limit")
  (check-equal? (for/sum ([f fs] #:when (and (stream-frame? f) (= (stream-frame-id f) a))) (bytes-length (stream-frame-data f))) 3000 "stream limit")
  (for ([f fs]) (streams-handle-frame! s f) (streams-on-frame-acked! c f))
  (define fs2 (streams-next-frames! c 100000))
  (check-equal? (map frame-type-of fs2) '(#x15 #x14) "STREAM_DATA_BLOCKED for a, DATA_BLOCKED")
  (check-equal? (list (stream-data-blocked-id (car fs2)) (stream-data-blocked-n (car fs2)) (data-blocked-n (cadr fs2))) (list a 3000 5000))
  (check-equal? (streams-next-frames! c 100000) '() "once per limit")
  ;; the server reads: limits move forward by the window once half of it is used
  (streams-take-events! s)
  (read-all! s a)
  (read-all! s b)
  (define updates (streams-next-frames! s 100000))
  (check-equal? (sort (map frame-type-of updates) <) '(#x10 #x11 #x11))
  ;; reading a's 3000 bytes used more than half the window: consumed 3000 + window 5000; reading b's
  ;; 2000 more did not use half of it again
  (for ([f updates] #:when (max-data? f)) (check-equal? (max-data-n f) 8000))
  (for ([f updates] #:when (max-stream-data? f))
    (check-equal? (max-stream-data-n f) (if (= (max-stream-data-id f) a) 6000 5000)))
  (for ([f updates]) (streams-handle-frame! c f))
  (check-true (streams-pending? c))
  ;; the peer going past the limits
  (define-values (c2 s2) (pair #:server (params #:max-data 5000 #:stream-data 3000)))
  (check-exn (quic-error? FLOW_CONTROL_ERROR) (lambda () (streams-handle-frame! s2 (stream-frame 0 2999 #"ab" #f))))
  (check-exn (quic-error? FLOW_CONTROL_ERROR)
             (lambda () (for ([id '(4 8)]) (streams-handle-frame! s2 (stream-frame id 0 (make-bytes 2600) #f)))))
  (define-values (c3 s3) (pair #:server (params #:max-data 5000 #:stream-data 3000)))
  (check-exn (quic-error? FLOW_CONTROL_ERROR) (lambda () (streams-handle-frame! s3 (reset-stream 0 0 3001))) "final size counts"))

(test-case "stream limits and MAX_STREAMS"
  (define-values (c s) (pair #:server (params #:bidi 2)))
  (define ids (for/list ([i 3]) (streams-open! c #:bidi? #t)))
  (check-equal? ids '(0 4 #f))
  (check-equal? (map frame-type-of (streams-next-frames! c 1000)) '(#x16) "STREAMS_BLOCKED")
  (for ([id '(0 4)]) (streams-write! c id #"hi") (streams-finish! c id))
  (for ([i 5]) (round! c s) (round! s c))
  (for ([ev (streams-take-events! s)] #:when (eq? (car ev) 'readable))
    (read-all! s (cadr ev))
    (streams-finish! s (cadr ev)))
  (for ([i 5]) (round! s c) (round! c s))
  (check-equal? (streams-count s) 0 "both closed")
  (check-not-false (member '(stream-closed 0) (streams-take-events! s)) "the server hears that stream 0 is gone")
  (check-member '(streams-available #t) (streams-take-events! c))
  (check-equal? (streams-open! c #:bidi? #t) 8 "MAX_STREAMS raised to closed + initial"))

(test-case "reset and STOP_SENDING"
  (define-values (c s) (pair))
  (define id (streams-open! c #:bidi? #t))
  (streams-write! c id (make-bytes 5000 7))
  (round! c s)
  (streams-reset! c id 77)
  (define fs (streams-next-frames! c 1000))
  (check-equal? (map frame-type-of fs) '(#x04))
  (check-equal? (list (reset-stream-code (car fs)) (reset-stream-final-size (car fs))) '(77 5000))
  (streams-handle-frame! s (car fs))
  (check-member (list 'reset id 77) (streams-take-events! s))
  (define-values (bs status) (streams-read! s id 100))
  (check-equal? status '(reset 77))
  (check-exn exn:fail:contract? (lambda () (streams-write! c id #"x")) "reset: no more writes")
  (streams-on-frame-lost! c (car fs))
  (check-equal? (map frame-type-of (streams-next-frames! c 1000)) '(#x04) "a lost RESET_STREAM goes again")
  (streams-on-frame-acked! c (car fs))
  (streams-finish! s id)
  (round! s c)
  (round! c s)
  ;; STOP_SENDING: the sender answers with RESET_STREAM carrying the code
  (define id2 (streams-open! c #:bidi? #t))
  (streams-write! c id2 #"abc")
  (round! c s)
  (streams-take-events! s)
  (streams-stop-sending! s id2 9)
  (define stop (streams-next-frames! s 1000))
  (check-equal? (map frame-type-of stop) '(#x05))
  (streams-handle-frame! c (car stop))
  (check-member (list 'stop-sending id2 9) (streams-take-events! c))
  (define rs (streams-next-frames! c 1000))
  (check-equal? (map (lambda (f) (list (frame-type-of f) (reset-stream-code f) (reset-stream-final-size f))) rs) '((#x04 9 3)))
  ;; data the application never read counts as consumed once the stream is reset (§4.5)
  (define-values (c3 s3) (pair #:server (params #:max-data 5000)))
  (streams-handle-frame! s3 (stream-frame 0 0 (make-bytes 1000) #f))
  (streams-handle-frame! s3 (reset-stream 0 5 4000))
  (check-equal? (map (lambda (f) (and (max-data? f) (max-data-n f))) (streams-next-frames! s3 1000)) '(9000))
  ;; final size conflicts
  (define-values (c2 s2) (pair))
  (streams-handle-frame! s2 (stream-frame 0 0 #"abcdef" #t))
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (streams-handle-frame! s2 (reset-stream 0 0 5))))
  (streams-handle-frame! s2 (stream-frame 4 0 #"abcdef" #f))
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (streams-handle-frame! s2 (reset-stream 4 0 3)))))

(test-case "lost control frames are rebuilt with current values"
  (define-values (c s) (pair #:server (params #:max-data 4000 #:stream-data 4000)))
  (define id (streams-open! c #:bidi? #t))
  (streams-write! c id (make-bytes 4000))
  (round! c s)
  (streams-take-events! s)
  (read-all! s id)
  (define u1 (streams-next-frames! s 1000))
  (check-equal? (sort (map frame-type-of u1) <) '(#x10 #x11))
  (for ([f u1]) (streams-on-frame-lost! s f))
  (define u2 (streams-next-frames! s 1000))
  (check-equal? (sort (map frame-type-of u2) <) '(#x10 #x11) "sent again")
  ;; a stale value is not sent again
  (for ([f u2]) (streams-handle-frame! c f) (streams-on-frame-acked! s f))
  (streams-write! c id (make-bytes 4000))
  (round! c s)
  (read-all! s id)
  (define u3 (streams-next-frames! s 1000))
  (for ([f u1]) (streams-on-frame-lost! s f))
  (check-equal? (streams-next-frames! s 1000) '() "older MAX_DATA / MAX_STREAM_DATA lost: superseded")
  (check-equal? (length u3) 2))

;; A reset stream holds no data: recv-buffer-read! reaches the data in order only, so the chunks
;; past a gap need recv-buffer-discard!, and so does data that arrives after the reset.
(test-case "a reset stream keeps no received data"
  (define b (make-recv-buffer))
  (recv-buffer-insert! b 0 #"abcd" #f)
  (recv-buffer-insert! b 100 (make-bytes 50 1) #f)
  (recv-buffer-insert! b 300 (make-bytes 50 2) #f)
  (check-equal? (recv-buffer-buffered b) 104)
  (check-equal? (recv-buffer-set-final-size! b 1000) 650)
  (recv-buffer-discard! b)
  (check-equal? (recv-buffer-buffered b) 0 "in order and past a gap")
  (check-equal? (recv-buffer-readable b) 0)
  (check-equal? (recv-buffer-max-offset b) 1000)
  ;; data after the reset: checked against the final size, not kept
  (check-equal? (recv-buffer-insert! b 500 (make-bytes 100 3) #f) 0)
  (check-equal? (recv-buffer-insert! b 4 (make-bytes 96 4) #f) 0 "the data that fills the first gap")
  (check-equal? (recv-buffer-buffered b) 0)
  (check-equal? (recv-buffer-readable b) 0)
  (check-equal? (recv-buffer-read! b 1000) #"")
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (recv-buffer-insert! b 990 (make-bytes 20) #f)))
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (recv-buffer-insert! b 900 (make-bytes 50) #t)))
  ;; through `streams`: data out of order, a reset, then data that fills the gap and more out of
  ;; order; the connection-level credit is that of the final size, once
  (define-values (c s) (pair #:server (params #:max-data 5000)))
  (streams-handle-frame! s (stream-frame 0 2000 (make-bytes 1000) #f))
  (streams-handle-frame! s (reset-stream 0 5 4000))
  (check-member (list 'reset 0 5) (streams-take-events! s))
  (check-equal? (map (lambda (f) (and (max-data? f) (max-data-n f))) (streams-next-frames! s 1000)) '(9000))
  (streams-handle-frame! s (stream-frame 0 0 (make-bytes 2000) #f))
  (streams-handle-frame! s (stream-frame 0 3500 (make-bytes 500) #f))
  (check-equal? (streams-take-events! s) '() "no readable event for a reset stream")
  (check-equal? (streams-next-frames! s 1000) '())
  (check-exn (quic-error? FINAL_SIZE_ERROR) (lambda () (streams-handle-frame! s (stream-frame 0 3900 (make-bytes 200) #f))))
  (define-values (data status) (streams-read! s 0 100))
  (check-equal? (list data status) '(#"" (reset 5))))
