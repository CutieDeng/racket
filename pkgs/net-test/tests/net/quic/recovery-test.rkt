#lang racket/base
;; net/quic recovery (recovery/util/recovery.rkt): RFC 9002 scenarios with exact times, so each
;; expected value is the RFC formula worked by hand; then a random sequence of sends, ACKs and
;; timeouts against a model of what is in flight.

(require rackunit
         racket/list
         net/quic/wire/util/error
         net/quic/recovery/util/recovery)

(define (send! r space pn t #:size [size 1200] #:ae? [ae? #t] #:ecn [ecn #f] #:0rtt? [z #f])
  (on-packet-sent! r space pn t size #:ack-eliciting? ae? #:in-flight? #t #:ecn ecn #:0rtt? z #:info pn))

;; ranges given smallest-first for readability; the ACK frame has them largest first
(define (ack! r space ranges t #:delay [delay 0] #:ecn [ecn #f])
  (define-values (acked lost) (on-ack-received! r space (reverse ranges) delay ecn t))
  (values (map sent-packet-pn acked) (map sent-packet-pn lost)))

(define (confirmed-client)
  (define r (make-recovery #:server? #f))
  (handshake-keys-available! r 0)
  (handshake-confirmed! r 0)
  r)

(test-case "RTT estimation (RFC 9002 5)"
  (define r (confirmed-client))
  (check-equal? (recovery-smoothed-rtt r) 333)
  (check-equal? (recovery-rttvar r) 333/2)
  (send! r 'app 0 0)
  (ack! r 'app '((0 . 0)) 100 #:delay 7)
  ;; first sample: ack delay not used
  (check-equal? (list (recovery-latest-rtt r) (recovery-smoothed-rtt r) (recovery-rttvar r) (recovery-min-rtt r)) '(100 100 50 100))
  (send! r 'app 1 200)
  (ack! r 'app '((0 . 1)) 330 #:delay 20)
  ;; latest 130 >= min 100 + 20: adjusted 110; rttvar 3/4*50 + 1/4*10; smoothed 7/8*100 + 1/8*110
  (check-equal? (recovery-latest-rtt r) 130)
  (check-equal? (recovery-rttvar r) 40)
  (check-equal? (recovery-smoothed-rtt r) 405/4)
  ;; ack delay above max_ack_delay is capped once the handshake is confirmed
  (set-peer-max-ack-delay! r 25)
  (send! r 'app 2 400)
  (ack! r 'app '((0 . 2)) 600 #:delay 50)
  (define adj 175) ; 200 - min(50, 25)
  (check-equal? (recovery-rttvar r) (+ (* 3/4 40) (* 1/4 (abs (- 405/4 adj)))))
  (check-equal? (recovery-smoothed-rtt r) (+ (* 7/8 405/4) (* 1/8 adj)))
  ;; ack delay that would take the sample below min_rtt is not subtracted
  (define r2 (confirmed-client))
  (send! r2 'app 0 0) (ack! r2 'app '((0 . 0)) 100)
  (send! r2 'app 1 100) (ack! r2 'app '((0 . 1)) 210 #:delay 20)   ; 110 < 100 + 20
  (check-equal? (recovery-smoothed-rtt r2) (+ (* 7/8 100) (* 1/8 110)))
  ;; Initial: ack delay ignored
  (define r3 (make-recovery #:server? #f))
  (send! r3 'initial 0 0) (ack! r3 'initial '((0 . 0)) 100)
  (send! r3 'initial 1 100) (ack! r3 'initial '((0 . 1)) 230 #:delay 20)
  (check-equal? (recovery-smoothed-rtt r3) (+ (* 7/8 100) (* 1/8 130))))

(test-case "an RTT sample only from a newly acknowledged ack-eliciting largest"
  (define r (confirmed-client))
  (send! r 'app 0 0 #:ae? #f)
  (ack! r 'app '((0 . 0)) 50)
  (check-equal? (recovery-latest-rtt r) 0 "largest not ack-eliciting")
  (send! r 'app 1 60)
  (send! r 'app 2 70)
  (ack! r 'app '((2 . 2)) 100)
  (check-equal? (recovery-latest-rtt r) 30)
  (ack! r 'app '((1 . 2)) 300)
  (check-equal? (recovery-latest-rtt r) 30 "largest acknowledged before"))

(test-case "loss by packet threshold, then by time threshold (RFC 9002 6.1)"
  (define r (confirmed-client))
  (for ([pn 5]) (send! r 'app pn pn))
  (define-values (acked lost) (ack! r 'app '((4 . 4)) 100))
  (check-equal? acked '(4))
  (check-equal? lost '(0 1) "4 >= pn + 3; none older than the loss delay")
  ;; latest 96, smoothed 96: loss delay 9/8 * 96 = 108; packet 2 (sent at 2) is lost at 110
  (check-equal? (loss-detection-timer r) 110)
  (define-values (lost2 probe) (on-loss-detection-timeout! r 110))
  (check-equal? (map sent-packet-pn lost2) '(2))
  (check-false probe)
  (check-equal? (loss-detection-timer r) 111)
  (define-values (lost3 probe3) (on-loss-detection-timeout! r 111))
  (check-equal? (map sent-packet-pn lost3) '(3))
  (check-equal? (recovery-bytes-in-flight r) 0))

(test-case "ACK ranges: several ranges, duplicates, an ACK of a packet never sent"
  (define r (confirmed-client))
  (for ([pn 10]) (send! r 'app pn 0))   ; all at 0: none older than the loss delay (9/8 * 20)
  (define-values (acked lost) (ack! r 'app '((1 . 2) (5 . 6) (9 . 9)) 20))
  (check-equal? acked '(1 2 5 6 9))
  (check-equal? lost '(0 3 4))   ; 9 >= pn + 3 for 0, 3, 4, 5, 6 (5, 6 acknowledged)
  (define-values (acked2 lost2) (ack! r 'app '((0 . 9)) 25))
  (check-equal? acked2 '(7 8) "each packet is reported once")
  (check-equal? lost2 '())
  (check-exn (lambda (e) (and (exn:fail:quic? e) (= (exn:fail:quic-code e) PROTOCOL_VIOLATION)))
             (lambda () (ack! r 'app '((0 . 10)) 30)))
  (check-exn exn:fail:quic? (lambda () (ack! r 'handshake '((0 . 0)) 30)) "nothing sent in that space")
  (check-exn exn:fail:contract? (lambda () (send! r 'app 9 40)) "packet numbers increase"))

(test-case "probe timeout (RFC 9002 6.2)"
  (define r (confirmed-client))
  (send! r 'app 0 0)
  ;; smoothed 333 + max(4 * 333/2, 1) + max_ack_delay 25
  (check-equal? (loss-detection-timer r) (+ 333 666 25))
  (define-values (lost probe) (on-loss-detection-timeout! r 1024))
  (check-equal? lost '())
  (check-equal? probe '(app . 2))
  (check-equal? (recovery-pto-count r) 1)
  (check-equal? (loss-detection-timer r) (* 2 (+ 999 25)) "backoff doubles")
  (send! r 'app 1 1024)
  (check-equal? (loss-detection-timer r) (+ 1024 (* 2 (+ 999 25))) "from the last ack-eliciting packet")
  (ack! r 'app '((1 . 1)) 1124)
  (check-equal? (recovery-pto-count r) 0 "reset by an ACK")
  ;; application data is not probed before the handshake is confirmed
  (define r2 (make-recovery #:server? #t))
  (send! r2 'app 0 0)
  (check-false (loss-detection-timer r2))
  (send! r2 'handshake 0 10)
  (check-equal? (loss-detection-timer r2) (+ 10 999))
  (define-values (l p) (on-loss-detection-timeout! r2 1009))
  (check-equal? p '(handshake . 2))
  ;; the earliest space wins
  (define r3 (make-recovery #:server? #t))
  (send! r3 'handshake 0 10)
  (send! r3 'initial 0 20)
  (check-equal? (loss-detection-timer r3) (+ 10 999)))

(test-case "client anti-deadlock timer, server without a timer (RFC 9002 6.2.2.1)"
  (define c (make-recovery #:server? #f))
  (send! c 'initial 0 0)
  (ack! c 'initial '((0 . 0)) 100)
  ;; nothing in flight, address not yet validated by the server: timer from now
  (check-equal? (loss-detection-timer c) (+ 100 (+ 100 (* 4 50))))
  (define-values (l p) (on-loss-detection-timeout! c 400))
  (check-equal? p '(initial . 1))
  (handshake-keys-available! c 400)
  (define-values (l2 p2) (on-loss-detection-timeout! c 1000))
  (check-equal? p2 '(handshake . 1))
  (send! c 'handshake 0 1000)
  (ack! c 'handshake '((0 . 0)) 1100)
  (check-false (loss-detection-timer c) "a Handshake ACK: the server validated the address")
  (define s (make-recovery #:server? #t))
  (send! s 'initial 0 0)
  (ack! s 'initial '((0 . 0)) 100)
  (check-false (loss-detection-timer s)))

(test-case "no timer while the server is blocked by the anti-amplification limit"
  (define s (make-recovery #:server? #t))
  (send! s 'initial 0 0)
  (check-equal? (loss-detection-timer s) 999)
  (set-amplification-limited! s #t 5)
  (check-false (loss-detection-timer s))
  (set-amplification-limited! s #f 6)
  (check-equal? (loss-detection-timer s) 999))

(test-case "NewReno: slow start, recovery, congestion avoidance (RFC 9002 7.3)"
  (define r (confirmed-client))
  (check-equal? (recovery-congestion-window r) 12000)
  (check-equal? (initial-window 1200) 12000)
  (check-equal? (initial-window 1500) 14720)
  (for ([pn 4]) (send! r 'app pn pn))
  (ack! r 'app '((0 . 1)) 100)
  (check-equal? (recovery-congestion-window r) 14400 "slow start: + acknowledged bytes")
  (check-true (can-send? r 12000))
  (check-false (can-send? r 12001))
  (for ([pn (in-range 4 8)]) (send! r 'app pn (+ 100 pn)))
  (define-values (a l) (ack! r 'app '((7 . 7)) 200))
  (check-equal? l '(2 3 4) "7 >= pn + 3")
  (check-equal? (recovery-ssthresh r) 7200 "halved")
  (check-equal? (recovery-congestion-window r) 7200)
  (ack! r 'app '((5 . 7)) 210)
  (check-equal? (recovery-congestion-window r) 7200 "sent before the recovery period started: no growth")
  (send! r 'app 8 220)
  (ack! r 'app '((5 . 8)) 300)
  (check-equal? (recovery-congestion-window r) (+ 7200 (quotient (* 1200 1200) 7200)) "congestion avoidance")
  (set-app-limited! r #t)
  (send! r 'app 9 310)
  (ack! r 'app '((9 . 9)) 400)
  (check-equal? (recovery-congestion-window r) 7400 "application limited: no growth")
  ;; a second loss of packets sent before the recovery period started: one reduction only (B.6)
  (define r1 (confirmed-client))
  (for ([pn 10]) (send! r1 'app pn 0))
  (define-values (a1 l1) (ack! r1 'app '((5 . 5)) 100))
  (check-equal? l1 '(0 1 2))
  (check-equal? (recovery-congestion-window r1) 6000 "halved; packet 5 was sent before the period: no growth")
  (define-values (a1b l1b) (ack! r1 'app '((5 . 7)) 101))
  (check-equal? l1b '(3 4))
  (check-equal? (recovery-congestion-window r1) 6000 "still in the recovery period")
  (send! r1 'app 10 102)
  (send! r1 'app 11 103) (send! r1 'app 12 104) (send! r1 'app 13 105)
  (define-values (a1c l1c) (ack! r1 'app '((5 . 7) (13 . 13)) 200))
  (check-equal? l1c '(8 9 10))
  (check-equal? (recovery-congestion-window r1) 3000 "packet 10 was sent after the period started")
  ;; never below the minimum window
  (define r2 (confirmed-client))
  (for ([i 8])
    (define base (* i 10))
    (for ([k 4]) (send! r2 'app (+ base k) (* 1000 (add1 i))))
    (ack! r2 'app (list (cons (+ base 3) (+ base 3))) (+ 1 (* 1000 (add1 i)))))
  (check-equal? (recovery-congestion-window r2) 2400))

(test-case "persistent congestion (RFC 9002 7.6)"
  (define (setup)
    (define r (confirmed-client))
    (send! r 'app 0 0)
    (ack! r 'app '((0 . 0)) 10)    ; smoothed 10, rttvar 5; cwnd 13200
    r)
  (define r (setup))
  (send! r 'app 1 100) (send! r 'app 2 200) (send! r 'app 3 300) (send! r 'app 4 400)
  (define-values (a l) (ack! r 'app '((4 . 4)) 410))
  ;; second sample 10: rttvar 15/4, duration (10 + 15 + 25) * 3 = 150 <= 300 - 100
  (check-equal? l '(1 2 3))
  ;; minimum window 2400, then packet 4, acknowledged by the same ACK and sent after the recovery
  ;; period was reset, grows it by slow start (A.7: OnPacketsLost before OnPacketsAcked)
  (check-equal? (recovery-congestion-window r) 3600)
  (check-equal? (recovery-ssthresh r) 6600)
  ;; a packet between them acknowledged: no persistent congestion
  (define r2 (setup))
  (send! r2 'app 1 100) (send! r2 'app 2 200) (send! r2 'app 3 300) (send! r2 'app 4 400)
  (define-values (a2 l2) (ack! r2 'app '((2 . 2) (4 . 4)) 410))
  (check-equal? l2 '(1 3))
  (check-equal? (recovery-congestion-window r2) 6600)
  ;; spread shorter than the duration
  (define r3 (setup))
  (send! r3 'app 1 300) (send! r3 'app 2 350) (send! r3 'app 3 400) (send! r3 'app 4 500)
  (define-values (a3 l3) (ack! r3 'app '((4 . 4)) 510))
  (check-equal? l3 '(1 2 3))
  (check-equal? (recovery-congestion-window r3) 6600)
  ;; packets sent before the first RTT sample do not count
  (define r4 (confirmed-client))
  (send! r4 'app 0 0) (send! r4 'app 1 100) (send! r4 'app 2 200) (send! r4 'app 3 300)
  (define-values (a4 l4) (ack! r4 'app '((3 . 3)) 310))
  (check-equal? l4 '(0 1 2))
  (check-equal? (recovery-congestion-window r4) 6000))

(test-case "ECN: testing, validation, CE (RFC 9000 13.4.2, RFC 9002 7.1)"
  (define r (confirmed-client))
  (check-equal? (ecn-mark r) 'ect0)
  (for ([pn ECN-TESTING-PACKETS]) (send! r 'app pn pn #:ecn (ecn-mark r)))
  (check-equal? (recovery-ecn-state r) 'unknown)
  (check-false (ecn-mark r) "testing over, not yet validated")
  (ack! r 'app '((0 . 4)) 100 #:ecn (vector 5 0 0))
  (check-equal? (recovery-ecn-state r) 'capable)
  (check-equal? (ecn-mark r) 'ect0)
  (ack! r 'app '((0 . 4) (6 . 6)) 101 #:ecn (vector 6 0 0))
  (check-equal? (recovery-ecn-state r) 'capable)
  ;; newly acknowledges 5 without raising the largest: its counts are not checked (they would fail)
  (ack! r 'app '((0 . 6)) 102 #:ecn (vector 6 0 0))
  (check-equal? (recovery-ecn-state r) 'capable)
  (define cwnd (recovery-congestion-window r))
  (ack! r 'app '((0 . 7)) 110 #:ecn (vector 6 0 1))
  (check-equal? (recovery-congestion-window r) (quotient cwnd 2) "CE: congestion event")
  (check-equal? (recovery-ecn-state r) 'capable)
  ;; the reason recorded, or #f when validation did not fail
  (define (fails? counts [ranges '((0 . 0))])
    (define r (confirmed-client))
    (send! r 'app 0 0 #:ecn 'ect0)
    (ack! r 'app ranges 10 #:ecn counts)
    (and (eq? 'failed (recovery-ecn-state r)) (recovery-ecn-failure r)))
  (check-equal? (fails? #f) '(no-counts app 1) "marked packet acknowledged without counts")
  (check-equal? (fails? (vector 0 0 0)) '(too-few app 1 0 0 #(0 0 0)) "marks removed on the path")
  (check-equal? (fails? (vector 0 1 0)) '(too-few app 1 0 0 #(0 1 0)) "ECT(1) reported instead of ECT(0)")
  (check-equal? (fails? (vector 1 1 0)) '(ect1 app #(1 1 0)) "ECT(1) reported, never sent")
  (check-equal? (fails? (vector 2 0 0)) '(too-many app #(2 0 0) 1) "more ECT(0) than sent")
  (check-false (fails? (vector 1 0 0)))
  (check-false (fails? (vector 0 0 1)) "CE counts for the packet")
  ;; every testing packet lost
  (define r2 (confirmed-client))
  (for ([pn ECN-TESTING-PACKETS]) (send! r2 'app pn pn #:ecn 'ect0))
  (for ([pn (in-range 10 14)]) (send! r2 'app pn pn))
  (ack! r2 'app '((13 . 13)) 100 #:ecn (vector 0 0 0))
  (check-equal? (recovery-ecn-state r2) 'failed)
  (check-equal? (recovery-ecn-failure r2) '(testing-packets-lost 10))
  (check-false (ecn-mark r2))
  (check-false (ecn-mark (make-recovery #:server? #f #:ecn? #f)))
  (check-equal? (recovery-ecn-failure (make-recovery #:server? #f #:ecn? #f)) '(disabled)))

(test-case "pacing (RFC 9002 7.7)"
  (define r (confirmed-client))
  (check-equal? (pacing-delay r 0 1200) 0 "a burst of one initial window")
  (for ([pn 10]) (send! r 'app pn 0))
  ;; rate 5/4 * 12000 / 333 bytes per ms
  (define rate (/ (* 5/4 12000) 333))
  (check-equal? (pacing-delay r 0 1200) (/ 1200 rate))
  (check-equal? (pacing-delay r (/ 600 rate) 1200) (/ 600 rate))
  (check-equal? (pacing-delay r (/ 1200 rate) 1200) 0))

(test-case "discarding a space or 0-RTT"
  (define c (make-recovery #:server? #f))
  (send! c 'initial 0 0)
  (send! c 'initial 1 1 #:ae? #f)
  (send! c 'app 0 2 #:0rtt? #t)
  (send! c 'app 1 3 #:0rtt? #t)
  (handshake-keys-available! c 4)
  (send! c 'handshake 0 5)
  (check-equal? (recovery-bytes-in-flight c) 6000)
  (check-equal? (map sent-packet-pn (discard-space! c 'initial 6)) '(0 1))
  (check-equal? (recovery-bytes-in-flight c) 3600)
  (check-equal? (loss-detection-timer c) (+ 5 999))
  (check-equal? (map sent-packet-pn (discard-0rtt! c 7)) '(0 1))
  (check-equal? (recovery-bytes-in-flight c) 1200)
  (check-exn exn:fail:contract? (lambda () (discard-space! c 'app 8))))

(test-case "a new path starts from initial values (RFC 9000 9.4)"
  (define r (confirmed-client))
  (send! r 'app 0 0 #:ecn 'ect0)
  (ack! r 'app '((0 . 0)) 40 #:ecn (vector 0 0 0))
  (check-equal? (recovery-ecn-state r) 'failed)
  (reset-path! r)
  (check-equal? (list (recovery-smoothed-rtt r) (recovery-rttvar r) (recovery-congestion-window r) (recovery-ecn-state r))
                (list 333 333/2 12000 'testing)))

;; with flonum times a timeout at the loss detection timer always makes progress: the RFC's
;; "time_sent <= now - loss_delay" against "loss_time = time_sent + loss_delay" can disagree by one
;; rounding, and the timer then stays at `now` for ever
(test-case "flonum times: a timeout at the timer always makes progress"
  (random-seed 77)
  (for ([round 500])
    (define r (confirmed-client))
    (define t0 (* 1000 (random)))
    (send! r 'app 0 t0)
    (define t1 (+ t0 (* 50 (random))))
    (send! r 'app 1 t1)
    (ack! r 'app '((1 . 1)) (+ t1 (* 100 (random))))
    (define t (loss-detection-timer r))
    (when t
      (define-values (lost probe) (on-loss-detection-timeout! r t))
      (check-true (or (pair? lost) (and probe #t)) (format "no progress at ~a" t))
      (check-not-equal? (loss-detection-timer r) t))))

;; random sends, ACKs and timeouts in all three spaces; checked against a model: every packet is
;; acknowledged, lost or discarded at most once, bytes in flight is the sum of what is left, and the
;; timer is set whenever ack-eliciting packets are in flight
(test-case "random sequences against a model"
  (random-seed 9002)
  (for ([round 30])
    (define r (make-recovery #:server? (zero? (random 2))))
    (define next-pn (make-hasheq '((initial . 0) (handshake . 0) (app . 0))))
    (define outstanding (make-hash))   ; (space . pn) -> size
    (define ack-eliciting (make-hash)) ; (space . pn) -> boolean
    (define now 0)
    (define (gone! ps what)
      (for ([p (in-list ps)])
        (define k (sent-packet-info p))
        (check-true (hash-has-key? outstanding k) (format "~a twice: ~a" what k))
        (hash-remove! outstanding k)))
    (handshake-keys-available! r 0)
    (handshake-confirmed! r 0)
    (for ([step 300])
      (set! now (+ now (random 50)))
      (define space (list-ref '(initial handshake app) (random 3)))
      (case (random 4)
        [(0 1)
         (define pn (hash-ref next-pn space))
         (hash-set! next-pn space (add1 pn))
         (define size (+ 50 (random 1150)))
         (define ae? (positive? (random 4)))
         (hash-set! ack-eliciting (cons space pn) ae?)
         (on-packet-sent! r space pn now size #:ack-eliciting? ae? #:in-flight? #t #:info (cons space pn))
         (hash-set! outstanding (cons space pn) size)]
        [(2)
         (define n (hash-ref next-pn space))
         (when (> n 0)
           (define hi (random n))
           (define lo (random (add1 hi)))
           (define-values (acked lost) (on-ack-received! r space (list (cons lo hi)) (random 10) #f now))
           (for ([p (in-list acked)]) (check-true (<= lo (sent-packet-pn p) hi)))
           (gone! acked "acknowledged")
           (gone! lost "lost"))]
        [(3)
         (define t (loss-detection-timer r))
         (when t
           (set! now (max now t))
           (define-values (lost probe) (on-loss-detection-timeout! r now))
           (gone! lost "lost"))])
      (check-equal? (recovery-bytes-in-flight r) (for/sum ([v (in-hash-values outstanding)]) v))
      (when (for/or ([p (in-hash-keys outstanding)]) (hash-ref ack-eliciting p))
        (check-not-false (loss-detection-timer r) "ack-eliciting packets in flight: timer set")))))
