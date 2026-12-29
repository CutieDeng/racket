#lang racket/base
;; The sending part of a stream or of a CRYPTO stream: the bytes written and not yet acknowledged,
;; what was sent, what was lost and must go again, and the FIN (RFC 9000 §2.2, §13.3). One buffer
;; per stream, created by make-send-buffer and changed in place by the caller that owns it.
;;
;; Offsets are stream offsets. Lost data goes again before new data; only new data counts against
;; flow control (the caller passes the limit).

(require "ranges.rkt")

(provide make-send-buffer
         send-buffer?
         send-buffer-write!
         send-buffer-finish!
         send-buffer-pending?
         send-buffer-next!
         send-buffer-on-acked!
         send-buffer-on-lost!
         send-buffer-requeue-unacked!
         send-buffer-rewind!
         send-buffer-written
         send-buffer-next-offset
         send-buffer-buffered
         send-buffer-finished?
         send-buffer-all-sent?
         send-buffer-all-acked?)

;; data: bytes from offset `base` (everything below is acknowledged) at index data-start;
;; written: the offset after the last byte written; next: the first offset never sent;
;; retransmit: ranges lost and not acknowledged since; acked: acknowledged ranges above base;
;; fin: #f (not finished), 'unsent, 'sent, 'lost or 'acked
(struct send-buffer ([data #:mutable] [data-start #:mutable] [base #:mutable] [written #:mutable]
                     [next #:mutable] [retransmit #:mutable] [acked #:mutable] [fin #:mutable]))

(define (make-send-buffer) (send-buffer (make-bytes 0) 0 0 0 0 empty-ranges empty-ranges #f))

(define (send-buffer-write! b bs)
  (when (send-buffer-fin b) (raise-arguments-error 'send-buffer-write! "stream already finished"))
  (define len (bytes-length bs))
  (define used (- (send-buffer-written b) (send-buffer-base b)))
  (define start (send-buffer-data-start b))
  (define data (send-buffer-data b))
  (cond
    [(<= (+ start used len) (bytes-length data))
     (bytes-copy! data (+ start used) bs)]
    [else   ; move to the front of a buffer big enough
     (define new (make-bytes (max 1024 (* 2 (+ used len)))))
     (bytes-copy! new 0 data start (+ start used))
     (bytes-copy! new used bs)
     (set-send-buffer-data! b new)
     (set-send-buffer-data-start! b 0)])
  (set-send-buffer-written! b (+ (send-buffer-written b) len)))

(define (send-buffer-finish! b)
  (unless (send-buffer-fin b) (set-send-buffer-fin! b 'unsent)))

(define (fin-to-send? b)
  (and (memq (send-buffer-fin b) '(unsent lost)) (= (send-buffer-next b) (send-buffer-written b))))

;; something to send with new data allowed up to offset `limit`
(define (send-buffer-pending? b limit)
  (or (not (ranges-empty? (send-buffer-retransmit b)))
      (< (send-buffer-next b) (min limit (send-buffer-written b)))
      (fin-to-send? b)))

(define (bytes-at b offset len)
  (define i (+ (send-buffer-data-start b) (- offset (send-buffer-base b))))
  (subbytes (send-buffer-data b) i (+ i len)))

;; The next frame's content: at most max-len bytes, new data only below `limit`.
;; Returns (values offset data fin?), or (values #f #f #f) when there is nothing to send.
(define (send-buffer-next! b max-len limit)
  (define rt (ranges-first (send-buffer-retransmit b)))
  (define written (send-buffer-written b))
  (cond
    [rt
     (define offset (car rt))
     (define len (min max-len (- (cdr rt) offset)))
     (set-send-buffer-retransmit! b (ranges-remove (send-buffer-retransmit b) offset (+ offset len)))
     ;; a lost FIN goes with the end of the data
     (define fin? (and (eq? (send-buffer-fin b) 'lost) (= (+ offset len) written) (= (send-buffer-next b) written)))
     (when fin? (set-send-buffer-fin! b 'sent))
     (values offset (bytes-at b offset len) fin?)]
    [else
     (define next (send-buffer-next b))
     (define len (max 0 (min max-len (- limit next) (- written next))))
     (define fin? (and (memq (send-buffer-fin b) '(unsent lost)) (= (+ next len) written)))
     (cond
       [(or (> len 0) fin?)
        (set-send-buffer-next! b (+ next len))
        (when fin? (set-send-buffer-fin! b 'sent))
        (values next (bytes-at b next len) fin?)]
       [else (values #f #f #f)])]))

;; the frame (offset, len, fin?) was acknowledged
(define (send-buffer-on-acked! b offset len fin?)
  (when fin? (set-send-buffer-fin! b 'acked))
  (define acked (ranges-add (send-buffer-acked b) (max offset (send-buffer-base b)) (+ offset len)))
  (set-send-buffer-retransmit! b (ranges-remove (send-buffer-retransmit b) offset (+ offset len)))
  (define base (send-buffer-base b))
  (define new-base (ranges-covered-from acked base))
  (cond
    [(> new-base base)
     (set-send-buffer-acked! b (ranges-remove acked base new-base))
     (set-send-buffer-data-start! b (+ (send-buffer-data-start b) (- new-base base)))
     (set-send-buffer-base! b new-base)
     ;; drop the acknowledged front once it is most of the buffer
     (when (> (send-buffer-data-start b) (quotient (bytes-length (send-buffer-data b)) 2))
       (define used (- (send-buffer-written b) new-base))
       (define new (make-bytes (max 1024 (* 2 used))))
       (bytes-copy! new 0 (send-buffer-data b) (send-buffer-data-start b) (+ (send-buffer-data-start b) used))
       (set-send-buffer-data! b new)
       (set-send-buffer-data-start! b 0))]
    [else (set-send-buffer-acked! b acked)]))

;; the frame (offset, len, fin?) was lost: what of it is not acknowledged goes again
(define (send-buffer-on-lost! b offset len fin?)
  (when (and fin? (eq? (send-buffer-fin b) 'sent)) (set-send-buffer-fin! b 'lost))
  (define lo (max offset (send-buffer-base b)))
  (for ([g (in-list (ranges-gaps (send-buffer-acked b) lo (+ offset len)))])
    (set-send-buffer-retransmit! b (ranges-add (send-buffer-retransmit b) (car g) (cdr g)))))

;; everything sent and not acknowledged goes again (a probe timeout of a CRYPTO stream, RFC 9002 6.2.4)
(define (send-buffer-requeue-unacked! b)
  (send-buffer-on-lost! b (send-buffer-base b) (- (send-buffer-next b) (send-buffer-base b))
                        (memq (send-buffer-fin b) '(sent))))

;; Nothing sent so far counts as sent (0-RTT data the server rejected): it goes again as new data,
;; under the flow-control limits that hold then.
(define (send-buffer-rewind! b)
  (set-send-buffer-next! b (send-buffer-base b))
  (set-send-buffer-retransmit! b empty-ranges)
  (set-send-buffer-acked! b empty-ranges)
  (when (send-buffer-fin b) (set-send-buffer-fin! b 'unsent)))

(define (send-buffer-next-offset b) (send-buffer-next b))
;; bytes held: written and not acknowledged
(define (send-buffer-buffered b) (- (send-buffer-written b) (send-buffer-base b)))
(define (send-buffer-finished? b) (and (send-buffer-fin b) #t))
;; everything written and the FIN sent at least once ("Data Sent")
(define (send-buffer-all-sent? b)
  (and (memq (send-buffer-fin b) '(sent lost acked)) (= (send-buffer-next b) (send-buffer-written b))))
;; everything and the FIN acknowledged ("Data Recvd")
(define (send-buffer-all-acked? b)
  (and (eq? (send-buffer-fin b) 'acked) (= (send-buffer-base b) (send-buffer-written b))))
