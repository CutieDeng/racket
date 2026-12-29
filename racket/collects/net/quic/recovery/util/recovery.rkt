#lang racket/base
;; QUIC loss detection and congestion control (RFC 9002): RTT estimation, loss detection by packet
;; and time threshold, the probe timeout, NewReno with persistent congestion, pacing (§7.7), and ECN
;; (the reaction to CE, RFC 9002 §7.1, and validation of the path, RFC 9000 §13.4.2). Follows the
;; pseudocode of RFC 9002 appendices A and B.
;;
;; One recovery per connection, made by make-recovery and changed by the functions here (state of
;; the caller's connection, passed explicitly). Time comes in as `now`: milliseconds, any real.
;; Packet number spaces: 'initial, 'handshake, 'app (0-RTT and 1-RTT packets share 'app). What a
;; packet carried is the caller's (`info`): acknowledged and lost packets are handed back as
;; sent-packet values, and the caller decides what to send again.

(require racket/list
         "../../wire/util/error.rkt")

(provide (struct-out sent-packet)
         make-recovery
         recovery?
         on-packet-sent!
         on-ack-received!
         loss-detection-timer
         on-loss-detection-timeout!
         discard-space!
         discard-0rtt!
         handshake-keys-available!
         handshake-confirmed!
         set-amplification-limited!
         set-crypto-waiting!
         set-peer-max-ack-delay!
         set-app-limited!
         set-max-datagram-size!
         reset-path!
         can-send?
         pacing-delay
         ecn-mark
         recovery-ecn-state
         recovery-ecn-failure
         recovery-congestion-window
         recovery-ssthresh
         recovery-bytes-in-flight
         recovery-smoothed-rtt
         recovery-rttvar
         recovery-min-rtt
         recovery-latest-rtt
         recovery-pto-count
         recovery-max-datagram-size
         pto-duration
         initial-window
         PACKET-THRESHOLD
         TIME-THRESHOLD
         GRANULARITY
         INITIAL-RTT
         PERSISTENT-CONGESTION-THRESHOLD
         ECN-TESTING-PACKETS)

(define PACKET-THRESHOLD 3)
(define TIME-THRESHOLD 9/8)
(define GRANULARITY 1)              ; ms
(define INITIAL-RTT 333)            ; ms
(define PERSISTENT-CONGESTION-THRESHOLD 3)
(define LOSS-REDUCTION-FACTOR 1/2)
(define PACING-GAIN 5/4)            ; N in RFC 9002 §7.7
(define ECN-TESTING-PACKETS 10)     ; RFC 9000 §13.4.2: the testing period

;; ecn: the mark the packet was sent with, 'ect0 or #f; 0rtt?: a 0-RTT packet (in 'app)
(struct sent-packet (pn time size ack-eliciting? in-flight? ecn 0rtt? info) #:transparent)

;; ---- the packets of one space that are neither acknowledged nor lost, in packet number order:
;; a vector with holes (#f) where packets left, and the packet numbers alongside for binary search
(struct sent-log ([packets #:mutable] [pns #:mutable] [start #:mutable] [end #:mutable]))

(define (make-sent-log) (sent-log (make-vector 64 #f) (make-vector 64 0) 0 0))

(define (sent-log-add! log p)
  (define end (sent-log-end log))
  (when (= end (vector-length (sent-log-packets log)))
    (define start (sent-log-start log))
    (define n (- end start))
    (define size (if (< (* 2 n) (vector-length (sent-log-packets log))) (vector-length (sent-log-packets log)) (* 2 (max n 32))))
    (define ps (make-vector size #f))
    (define ns (make-vector size 0))
    (vector-copy! ps 0 (sent-log-packets log) start end)
    (vector-copy! ns 0 (sent-log-pns log) start end)
    (set-sent-log-packets! log ps) (set-sent-log-pns! log ns)
    (set-sent-log-start! log 0) (set-sent-log-end! log n))
  (define i (sent-log-end log))
  (vector-set! (sent-log-packets log) i p)
  (vector-set! (sent-log-pns log) i (sent-packet-pn p))
  (set-sent-log-end! log (add1 i)))

;; index of the first entry with packet number >= pn
(define (sent-log-lower-bound log pn)
  (define pns (sent-log-pns log))
  (let loop ([lo (sent-log-start log)] [hi (sent-log-end log)])
    (if (< lo hi)
        (let ([mid (quotient (+ lo hi) 2)])
          (if (< (vector-ref pns mid) pn) (loop (add1 mid) hi) (loop lo mid)))
        lo)))

(define (sent-log-remove-at! log i)
  (define ps (sent-log-packets log))
  (define p (vector-ref ps i))
  (vector-set! ps i #f)
  (let loop ()   ; drop the leading holes
    (define s (sent-log-start log))
    (when (and (< s (sent-log-end log)) (not (vector-ref ps s)))
      (set-sent-log-start! log (add1 s))
      (loop)))
  p)

(define (sent-log-for-each log f)
  (define ps (sent-log-packets log))
  (for ([i (in-range (sent-log-start log) (sent-log-end log))])
    (define p (vector-ref ps i))
    (when p (f i p))))

;; ---- per packet number space
(struct space (log
               [largest-acked #:mutable]                 ; #f until an ACK
               [largest-sent #:mutable]                  ; #f until a packet is sent
               [time-of-last-ack-eliciting #:mutable]    ; #f: none in flight since the last discard
               [loss-time #:mutable]                     ; #f or when the earliest unacknowledged packet is lost by time
               [ack-eliciting-in-flight #:mutable]       ; count
               [ecn-counts #:mutable]                    ; the peer's last (vector ect0 ect1 ce)
               [ect0-sent #:mutable]))                   ; packets sent with ECT(0)

(define (make-space) (space (make-sent-log) #f #f #f #f 0 (vector 0 0 0) 0))

(define space-names '(initial handshake app))

(struct recovery (server?
                  initial handshake app
                  [latest-rtt #:mutable] [smoothed-rtt #:mutable] [rttvar #:mutable] [min-rtt #:mutable]
                  [first-rtt-sample #:mutable]          ; #f or the time of the first RTT sample
                  [max-ack-delay #:mutable]             ; the peer's, ms
                  [pto-count #:mutable]
                  [handshake-keys? #:mutable] [handshake-confirmed? #:mutable] [handshake-acked? #:mutable]
                  [amplification-limited? #:mutable]
                  [crypto-waiting #:mutable]            ; see set-crypto-waiting!
                  [timer #:mutable]                     ; the loss detection timer: #f or a time
                  [max-datagram-size #:mutable]
                  [bytes-in-flight #:mutable]
                  [congestion-window #:mutable] [ssthresh #:mutable]
                  [recovery-start #:mutable]            ; #f or the start of the congestion recovery period
                  [app-limited? #:mutable]
                  [pacer-tokens #:mutable] [pacer-time #:mutable]
                  [ecn-state #:mutable]                 ; 'testing 'unknown 'capable 'failed
                  [ecn-testing-sent #:mutable] [ecn-testing-lost #:mutable]
                  [ecn-failure #:mutable]))             ; why validation failed, for diagnosis: #f or a list

(define (initial-window mds) (min (* 10 mds) (max 14720 (* 2 mds))))
(define (minimum-window r) (* 2 (recovery-max-datagram-size r)))

;; #:ecn? #f: never mark (a path or socket without ECN)
(define (make-recovery #:server? server? #:max-datagram-size [mds 1200] #:ecn? [ecn? #t])
  (recovery server? (make-space) (make-space) (make-space)
            0 INITIAL-RTT (/ INITIAL-RTT 2) 0 #f
            25 0 #f #f #f #f #f #f
            mds 0 (initial-window mds) +inf.0 #f #f
            (initial-window mds) #f
            (if ecn? 'testing 'failed) 0 0 (if ecn? #f '(disabled))))

(define (space-of r name)
  (case name
    [(initial) (recovery-initial r)]
    [(handshake) (recovery-handshake r)]
    [(app) (recovery-app r)]
    [else (raise-argument-error 'recovery "(or/c 'initial 'handshake 'app)" name)]))

(define (peer-completed-address-validation? r)
  (or (recovery-server? r) (recovery-handshake-acked? r) (recovery-handshake-confirmed? r)))

;; Until the handshake is confirmed, packets of application data (0-RTT, 1-RTT) have no PTO (RFC 9002
;; §6.2.1). When they are lost and fill the congestion window, CRYPTO data cannot be sent and nothing
;; would ever change that. So with no ack-eliciting Initial or Handshake packet in flight, whatever is
;; in flight in the application space, there is still a PTO, and its probe, which the window does not
;; hold back (§7.5), carries the CRYPTO data:
;;  - while CRYPTO data waits to be sent (either side; see set-crypto-waiting!);
;;  - for a client, until the server is known to have validated its address, also with nothing to send
;;    (§6.2.2.1: the server may be waiting for bytes that raise its anti-amplification limit).
;; The space to probe, or #f. (The pseudocode in A.8 asks for nothing in flight in any space.)
(define (idle-handshake-probe r)
  (and (zero? (space-ack-eliciting-in-flight (recovery-initial r)))
       (zero? (space-ack-eliciting-in-flight (recovery-handshake r)))
       (or (recovery-crypto-waiting r)
           (and (not (peer-completed-address-validation? r))
                (if (recovery-handshake-keys? r) 'handshake 'initial)))))

;; ---- sending (A.5)

(define (on-packet-sent! r name pn now size
                         #:ack-eliciting? ack-eliciting? #:in-flight? in-flight?
                         #:ecn [ecn #f] #:0rtt? [zero-rtt? #f] #:info [info #f])
  (define s (space-of r name))
  (when (and (space-largest-sent s) (<= pn (space-largest-sent s)))
    (raise-arguments-error 'on-packet-sent! "packet numbers must increase" "pn" pn "largest sent" (space-largest-sent s)))
  (set-space-largest-sent! s pn)
  (sent-log-add! (space-log s) (sent-packet pn now size ack-eliciting? in-flight? ecn zero-rtt? info))
  (when (eq? ecn 'ect0)
    (set-space-ect0-sent! s (add1 (space-ect0-sent s)))
    (when (eq? (recovery-ecn-state r) 'testing)
      (set-recovery-ecn-testing-sent! r (add1 (recovery-ecn-testing-sent r)))
      (when (>= (recovery-ecn-testing-sent r) ECN-TESTING-PACKETS) (set-recovery-ecn-state! r 'unknown))))
  (when in-flight?
    (when ack-eliciting?
      (set-space-time-of-last-ack-eliciting! s now)
      (set-space-ack-eliciting-in-flight! s (add1 (space-ack-eliciting-in-flight s))))
    (set-recovery-bytes-in-flight! r (+ (recovery-bytes-in-flight r) size))
    (pacer-refill! r now)
    (set-recovery-pacer-tokens! r (max 0 (- (recovery-pacer-tokens r) size)))
    (set-loss-detection-timer! r now)))

;; a packet leaves the in-flight accounting (acknowledged, lost or discarded)
(define (forget! r s p)
  (when (sent-packet-in-flight? p)
    (set-recovery-bytes-in-flight! r (- (recovery-bytes-in-flight r) (sent-packet-size p)))
    (when (sent-packet-ack-eliciting? p)
      (set-space-ack-eliciting-in-flight! s (sub1 (space-ack-eliciting-in-flight s))))))

;; ---- acknowledgments (A.7)

;; ranges: the ACK frame's (smallest . largest) pairs, largest first (wire/util/frame.rkt);
;; ack-delay: the frame's ACK Delay in ms (decoded with the peer's ack_delay_exponent);
;; ecn-counts: #f or (vector ect0 ect1 ce).
;; Returns (values acknowledged lost), lists of sent-packet in packet number order.
;; Raises exn:fail:quic PROTOCOL_VIOLATION for an acknowledgment of a packet never sent (RFC 9000 §13.1).
(define (on-ack-received! r name ranges ack-delay ecn-counts now)
  (define s (space-of r name))
  (define largest (cdr (car ranges)))
  (unless (and (space-largest-sent s) (<= largest (space-largest-sent s)))
    (raise-quic-error PROTOCOL_VIOLATION #x02 "ACK of packet ~a, never sent in the ~a space" largest name))
  (define increased? (or (not (space-largest-acked s)) (> largest (space-largest-acked s))))
  (when increased? (set-space-largest-acked! s largest))
  (define acked (remove-acked! r s ranges))
  (cond
    [(null? acked) (values '() '())]
    [else
     (define newest (last acked))
     (when (and (= (sent-packet-pn newest) largest) (ormap sent-packet-ack-eliciting? acked))
       (set-recovery-latest-rtt! r (- now (sent-packet-time newest)))
       (update-rtt! r (if (eq? name 'initial) 0 ack-delay) now))
     (when (eq? name 'handshake) (set-recovery-handshake-acked?! r #t))
     (process-ecn! r name s acked ecn-counts increased? now)
     (define lost (detect-and-remove-lost! r s now))
     (unless (null? lost) (on-packets-lost! r lost now))
     (on-packets-acked! r acked)
     (when (peer-completed-address-validation? r) (set-recovery-pto-count! r 0))
     (set-loss-detection-timer! r now)
     (values acked lost)]))

(define (remove-acked! r s ranges)
  (define log (space-log s))
  (define end (sent-log-end log))
  (define acked
    (apply append
           (for/list ([rg (in-list (reverse ranges))])   ; smallest range first
             (let loop ([i (sent-log-lower-bound log (car rg))] [acc '()])
               (cond
                 [(or (= i end) (> (vector-ref (sent-log-pns log) i) (cdr rg))) (reverse acc)]
                 [(vector-ref (sent-log-packets log) i) (loop (add1 i) (cons (sent-log-remove-at! log i) acc))]
                 [else (loop (add1 i) acc)])))))
  (for ([p (in-list acked)]) (forget! r s p))
  acked)

;; A.7 UpdateRtt
(define (update-rtt! r ack-delay now)
  (define latest (recovery-latest-rtt r))
  (cond
    [(not (recovery-first-rtt-sample r))
     (set-recovery-min-rtt! r latest)
     (set-recovery-smoothed-rtt! r latest)
     (set-recovery-rttvar! r (/ latest 2))
     (set-recovery-first-rtt-sample! r now)]
    [else
     (set-recovery-min-rtt! r (min (recovery-min-rtt r) latest))
     (define delay (if (recovery-handshake-confirmed? r) (min ack-delay (recovery-max-ack-delay r)) ack-delay))
     (define adjusted (if (>= latest (+ (recovery-min-rtt r) delay)) (- latest delay) latest))
     (set-recovery-rttvar! r (+ (* 3/4 (recovery-rttvar r)) (* 1/4 (abs (- (recovery-smoothed-rtt r) adjusted)))))
     (set-recovery-smoothed-rtt! r (+ (* 7/8 (recovery-smoothed-rtt r)) (* 1/8 adjusted)))]))

;; ---- ECN: validation (RFC 9000 §13.4.2.1) and the reaction to CE (RFC 9002 B.7)
;; Validation failures are recorded (recovery-ecn-failure) as
;;   (no-counts space newly-acked-ect0)                     marked packets acknowledged, no counts
;;   (counts-decreased space previous counts)
;;   (too-few space newly-acked-ect0 ect0-increase ce-increase counts)   marks lost on the way
;;   (ect1 space counts)                                    ECT(1) reported, never sent
;;   (too-many space counts ect0-sent)
;;   (testing-packets-lost n)                               every packet marked in testing lost
(define (process-ecn! r name s acked counts increased? now)
  (define newly-ect0 (for/sum ([p (in-list acked)]) (if (eq? 'ect0 (sent-packet-ecn p)) 1 0)))
  (define prev (space-ecn-counts s))
  ;; only an ACK that raises the largest acknowledged counts for validation: an older ACK may carry
  ;; older counts
  (when (and increased? (memq (recovery-ecn-state r) '(testing unknown capable)))
    (define failure
      (cond
        [(not counts) (and (positive? newly-ect0) (list 'no-counts name newly-ect0))]
        [else
         (define d-ect0 (- (vector-ref counts 0) (vector-ref prev 0)))
         (define d-ect1 (- (vector-ref counts 1) (vector-ref prev 1)))
         (define d-ce (- (vector-ref counts 2) (vector-ref prev 2)))
         (cond
           [(or (< d-ect0 0) (< d-ect1 0) (< d-ce 0)) (list 'counts-decreased name prev counts)]
           [(< (+ d-ect0 d-ce) newly-ect0) (list 'too-few name newly-ect0 d-ect0 d-ce counts)]
           [(positive? (vector-ref counts 1)) (list 'ect1 name counts)]          ; ECT(1) is never sent
           [(> (vector-ref counts 0) (space-ect0-sent s)) (list 'too-many name counts (space-ect0-sent s))]
           [else #f])]))
    (cond
      [failure
       (set-recovery-ecn-state! r 'failed)
       (set-recovery-ecn-failure! r failure)]
      [(and counts (positive? newly-ect0) (memq (recovery-ecn-state r) '(testing unknown)))
       (set-recovery-ecn-state! r 'capable)]))
  (when counts
    (define ce (vector-ref counts 2))
    (when (> ce (vector-ref prev 2))
      (on-congestion-event! r (sent-packet-time (last acked)) now))
    (set-space-ecn-counts! s (for/vector ([a (in-vector counts)] [b (in-vector prev)]) (max a b)))))

;; ---- loss detection (A.10)
(define (loss-delay r)
  (max (* TIME-THRESHOLD (max (recovery-latest-rtt r) (recovery-smoothed-rtt r))) GRANULARITY))

(define (detect-and-remove-lost! r s now)
  (set-space-loss-time! s #f)
  (define largest (space-largest-acked s))
  (define delay (loss-delay r))
  (define log (space-log s))
  (define end (sent-log-end log))
  (define lost
    (let loop ([i (sent-log-start log)] [acc '()])
      (cond
        [(or (= i end) (> (vector-ref (sent-log-pns log) i) largest)) (reverse acc)]
        [(vector-ref (sent-log-packets log) i)
         => (lambda (p)
              (cond
                ;; time_sent <= now - loss_delay, written as the loss time itself is computed: with
                ;; flonums, (t + d) - d can come out below t, and a packet whose loss time is `now`
                ;; would never be declared lost
                [(or (<= (+ (sent-packet-time p) delay) now)
                     (>= largest (+ (sent-packet-pn p) PACKET-THRESHOLD)))
                 (loop (add1 i) (cons (sent-log-remove-at! log i) acc))]
                [else
                 (define t (+ (sent-packet-time p) delay))
                 (unless (and (space-loss-time s) (<= (space-loss-time s) t)) (set-space-loss-time! s t))
                 (loop (add1 i) acc)]))]
        [else (loop (add1 i) acc)])))
  (for ([p (in-list lost)]) (forget! r s p))
  lost)

;; ---- timers (A.8, A.9)
(define (pto-duration r)
  (+ (recovery-smoothed-rtt r) (max (* 4 (recovery-rttvar r)) GRANULARITY)))

;; (values time space) of the earliest loss time, or (values #f #f)
(define (earliest-loss-time r)
  (for/fold ([t #f] [name #f]) ([n (in-list space-names)])
    (define lt (space-loss-time (space-of r n)))
    (if (and lt (or (not t) (< lt t))) (values lt n) (values t name))))

;; (values time space), time #f when no space has a PTO
(define (pto-time-and-space r now)
  (define duration (* (pto-duration r) (expt 2 (recovery-pto-count r))))
  (cond
    [(idle-handshake-probe r) => (lambda (n) (values (+ now duration) n))]
    [else
     (let loop ([names space-names] [t #f] [best 'initial])
       (cond
         [(null? names) (values t best)]
         [else
          (define n (car names))
          (define s (space-of r n))
          (cond
            [(zero? (space-ack-eliciting-in-flight s)) (loop (cdr names) t best)]
            [(and (eq? n 'app) (not (recovery-handshake-confirmed? r))) (values t best)]
            [else
             (define d (if (eq? n 'app) (+ duration (* (recovery-max-ack-delay r) (expt 2 (recovery-pto-count r)))) duration))
             (define st (+ (space-time-of-last-ack-eliciting s) d))
             (if (or (not t) (< st t)) (loop (cdr names) st n) (loop (cdr names) t best))])]))]))

(define (set-loss-detection-timer! r now)
  (define-values (lt lt-space) (earliest-loss-time r))
  (set-recovery-timer!
   r
   (cond
     [lt lt]
     [(recovery-amplification-limited? r) #f]   ; the server cannot send: no timer (§6.2.2.1)
     [else (let-values ([(t n) (pto-time-and-space r now)]) t)])))

(define (loss-detection-timer r) (recovery-timer r))

;; A.9 OnLossDetectionTimeout. Returns (values lost probe): lost packets (sent-packet list), and #f or
;; (cons space count): send that many ack-eliciting packets in that space now (new data, else data
;; sent before, else PING), outside the congestion window; an Initial probe is padded (anti-deadlock).
(define (on-loss-detection-timeout! r now)
  (define-values (lt name) (earliest-loss-time r))
  (cond
    [lt
     (define lost (detect-and-remove-lost! r (space-of r name) now))
     (unless (null? lost) (on-packets-lost! r lost now))
     (set-loss-detection-timer! r now)
     (values lost #f)]
    [else
     (define probe
       (cond
         [(idle-handshake-probe r) => (lambda (n) (cons n 1))]
         [else (let-values ([(t n) (pto-time-and-space r now)]) (cons n 2))]))
     (set-recovery-pto-count! r (add1 (recovery-pto-count r)))
     (set-loss-detection-timer! r now)
     (values '() probe)]))

;; ---- congestion control (B.5 - B.8)
(define (in-congestion-recovery? r sent-time)
  (and (recovery-recovery-start r) (<= sent-time (recovery-recovery-start r))))

(define (on-packets-acked! r acked)
  (for ([p (in-list acked)] #:when (sent-packet-in-flight? p))
    (unless (or (recovery-app-limited? r) (in-congestion-recovery? r (sent-packet-time p)))
      (define cwnd (recovery-congestion-window r))
      (set-recovery-congestion-window!
       r (if (< cwnd (recovery-ssthresh r))
             (+ cwnd (sent-packet-size p))
             (+ cwnd (quotient (* (recovery-max-datagram-size r) (sent-packet-size p)) cwnd)))))))

(define (on-congestion-event! r sent-time now)
  (unless (in-congestion-recovery? r sent-time)
    (set-recovery-recovery-start! r now)
    (define ss (floor (* (recovery-congestion-window r) LOSS-REDUCTION-FACTOR)))
    (set-recovery-ssthresh! r ss)
    (set-recovery-congestion-window! r (max ss (minimum-window r)))))

(define (on-packets-lost! r lost now)
  (define last-loss
    (for/fold ([t #f]) ([p (in-list lost)] #:when (sent-packet-in-flight? p))
      (if (or (not t) (> (sent-packet-time p) t)) (sent-packet-time p) t)))
  (when last-loss (on-congestion-event! r last-loss now))
  (ecn-on-lost! r lost)
  (define first-sample (recovery-first-rtt-sample r))
  (when (and first-sample
             (persistent-congestion? r (filter (lambda (p) (> (sent-packet-time p) first-sample)) lost)))
    (set-recovery-congestion-window! r (minimum-window r))
    (set-recovery-recovery-start! r #f)))

;; RFC 9002 §7.6.2: two ack-eliciting packets lost, sent further apart than the persistent congestion
;; duration, with nothing sent between them acknowledged. Checked within one call's losses (one
;; space): a run of consecutive packet numbers has nothing acknowledged in between. Packets declared
;; lost by an earlier call break a run here, so this can miss persistent congestion, never invent it.
(define (persistent-congestion? r lost)
  (define duration (* (+ (pto-duration r) (recovery-max-ack-delay r)) PERSISTENT-CONGESTION-THRESHOLD))
  (let loop ([ps lost] [prev-pn #f] [first-ae #f])
    (cond
      [(null? ps) #f]
      [else
       (define p (car ps))
       (define run-start? (or (not prev-pn) (not (= (sent-packet-pn p) (add1 prev-pn)))))
       (define fa (if run-start? #f first-ae))
       (cond
         [(not (sent-packet-ack-eliciting? p)) (loop (cdr ps) (sent-packet-pn p) fa)]
         [(and fa (>= (- (sent-packet-time p) (sent-packet-time fa)) duration)) #t]
         [else (loop (cdr ps) (sent-packet-pn p) (or fa p))])])))

;; ECN validation fails when every packet marked during testing is lost (RFC 9000 §13.4.2)
(define (ecn-on-lost! r lost)
  (when (memq (recovery-ecn-state r) '(testing unknown))
    (define n (for/sum ([p (in-list lost)]) (if (eq? 'ect0 (sent-packet-ecn p)) 1 0)))
    (set-recovery-ecn-testing-lost! r (+ (recovery-ecn-testing-lost r) n))
    (when (and (eq? (recovery-ecn-state r) 'unknown)
               (>= (recovery-ecn-testing-lost r) (recovery-ecn-testing-sent r)))
      (set-recovery-ecn-state! r 'failed)
      (set-recovery-ecn-failure! r (list 'testing-packets-lost (recovery-ecn-testing-lost r))))))

(define (can-send? r size)
  (<= (+ (recovery-bytes-in-flight r) size) (recovery-congestion-window r)))

;; ---- pacing (§7.7): a token bucket of one initial window, filled at 5/4 cwnd per smoothed RTT
(define (pacing-rate r) ; bytes per ms
  (/ (* PACING-GAIN (recovery-congestion-window r)) (max (recovery-smoothed-rtt r) GRANULARITY)))

(define (pacer-refill! r now)
  (define last (recovery-pacer-time r))
  (when (and last (> now last))
    (set-recovery-pacer-tokens! r (min (initial-window (recovery-max-datagram-size r))
                                       (+ (recovery-pacer-tokens r) (* (pacing-rate r) (- now last))))))
  (when (or (not last) (> now last)) (set-recovery-pacer-time! r now)))

;; 0 when a packet of `size` may go now, else the ms to wait
(define (pacing-delay r now size)
  (pacer-refill! r now)
  (define tokens (recovery-pacer-tokens r))
  (if (>= tokens size) 0 (/ (- size tokens) (pacing-rate r))))

;; ---- ECN marking
;; the mark for the next packet: 'ect0 or #f
(define (ecn-mark r)
  (case (recovery-ecn-state r)
    [(testing capable) 'ect0]
    [else #f]))

;; ---- state changes from the connection

;; RFC 9002 §6.4, A.11: Initial or Handshake keys discarded. Returns the packets dropped.
(define (discard-space! r name now)
  (when (eq? name 'app) (raise-argument-error 'discard-space! "(or/c 'initial 'handshake)" name))
  (define s (space-of r name))
  (define dropped (remove-all! r s (lambda (p) #t)))
  (set-space-time-of-last-ack-eliciting! s #f)
  (set-space-loss-time! s #f)
  (set-recovery-pto-count! r 0)
  (set-loss-detection-timer! r now)
  dropped)

;; 0-RTT rejected: its packets leave bytes in flight (RFC 9002 §6.4); returns them, to send again in 1-RTT
(define (discard-0rtt! r now)
  (define dropped (remove-all! r (recovery-app r) sent-packet-0rtt?))
  (set-loss-detection-timer! r now)
  dropped)

(define (remove-all! r s keep?)
  (define log (space-log s))
  (define removed '())
  (sent-log-for-each log (lambda (i p) (when (keep? p) (sent-log-remove-at! log i) (set! removed (cons p removed)))))
  (for ([p (in-list removed)]) (forget! r s p))
  (reverse removed))

(define (handshake-keys-available! r now)
  (set-recovery-handshake-keys?! r #t)
  (set-loss-detection-timer! r now))

(define (handshake-confirmed! r now)
  (set-recovery-handshake-confirmed?! r #t)
  (set-loss-detection-timer! r now))

;; The next two are called whenever the connection looks for something to send. Only a change sets the
;; timer: the PTO of idle-handshake-probe counts from the time it is set, and would never come if
;; each call set it again.

;; server: blocked by the anti-amplification limit (RFC 9000 §8.1)
(define (set-amplification-limited! r limited? now)
  (unless (eq? limited? (recovery-amplification-limited? r))
    (set-recovery-amplification-limited?! r limited?)
    (set-loss-detection-timer! r now)))

;; the space ('initial or 'handshake) with CRYPTO data that the congestion window or pacing holds back, or #f
(define (set-crypto-waiting! r name now)
  (unless (eq? name (recovery-crypto-waiting r))
    (set-recovery-crypto-waiting! r name)
    (set-loss-detection-timer! r now)))

;; the peer's max_ack_delay transport parameter, ms
(define (set-peer-max-ack-delay! r ms) (set-recovery-max-ack-delay! r ms))

;; the sender had less to send than the congestion window allowed: no window growth (B.5)
(define (set-app-limited! r limited?) (set-recovery-app-limited?! r limited?))

;; after path MTU discovery: the window keeps its size in bytes, the minimum follows
(define (set-max-datagram-size! r n) (set-recovery-max-datagram-size! r n))

;; RFC 9000 §9.4: a new path: congestion controller and RTT estimator back to initial values, ECN
;; validated again
(define (reset-path! r now #:ecn? [ecn? #t])
  (define mds (recovery-max-datagram-size r))
  (set-recovery-congestion-window! r (initial-window mds))
  (set-recovery-ssthresh! r +inf.0)
  (set-recovery-recovery-start! r #f)
  (set-recovery-latest-rtt! r 0)
  (set-recovery-smoothed-rtt! r INITIAL-RTT)
  (set-recovery-rttvar! r (/ INITIAL-RTT 2))
  (set-recovery-min-rtt! r 0)
  (set-recovery-first-rtt-sample! r #f)
  (set-recovery-pacer-tokens! r (initial-window mds))
  (set-recovery-pacer-time! r #f)
  (set-recovery-ecn-state! r (if ecn? 'testing 'failed))
  (set-recovery-ecn-failure! r (if ecn? #f '(disabled)))
  (set-recovery-ecn-testing-sent! r 0)
  (set-recovery-ecn-testing-lost! r 0)
  (set-loss-detection-timer! r now))
