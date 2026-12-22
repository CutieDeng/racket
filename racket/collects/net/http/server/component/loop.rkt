#lang racket/base
;; The event loop (README, "H19"): one thread that answers, for every connection in it, the requests
;; that the fast lane can answer whole, without a thread switch between requests.
;;
;; Only the loop's thread touches the poll set and the table of connections. Connections come in
;; through `mail` and are added between two rounds, so a descriptor that is closed and used again
;; cannot be taken for the connection it had earlier in a round.
;;
;; A connection leaves the loop with the bytes read and the output not written when its input is
;; anything but whole plain requests that the router answers, or its output does not go out at once.
;; A router that raises: the responses before that request go out, then a 500 with Connection: close,
;; and the connection ends; the others go on. A router that blocks stops every connection here.

(require racket/fixnum
         "../../wire/util/limits.rkt"
         "../../wire/util/scan.rkt"
         "../../conn/util/config.rkt"
         "../../fast/util/fast.rkt"
         "../../transport/util/interface.rkt"
         "../util/config.rkt"
         "../util/loop.rkt")

(provide make-http-loop-maker)

;; how late after a deadline a connection may be closed, so that deadlines close to each other are
;; handled in one pass over the connections (ms)
(define sweep-slack 100)

;; how long a round may take for the deadlines it sets to count from its start (ms)
(define slow-round 5)

;; make-poll-set: -> http-poll-set or #f; after: see loop-conn
(define (make-http-loop-maker make-poll-set #:after after)
  (http-loop-maker after (lambda (host)
                           (define set (make-poll-set))
                           (and set (start host set)))))

(define (start host set)
  (define cfg (http-loop-host-config host))
  (define conn-cfg (http-server-config-conn cfg))
  (define limits (http-conn-config-limits conn-cfg))
  (define timeouts (http-conn-config-timeouts conn-cfg))
  (define keep-alive (* 1000 (http-timeouts-keep-alive timeouts)))
  (define longest-sleep (min keep-alive (* 1000 (http-timeouts-header timeouts))))
  (define now (http-clock-now (http-loop-host-clock host)))
  (define date (http-clock-date (http-loop-host-clock host)))
  (define router (http-loop-host-router host))
  (define stopped? (http-loop-host-stopped? host))
  (define count-error! (http-loop-host-count-error! host))
  (define hand-off! (http-loop-host-hand-off! host))
  (define poll! (http-poll-set-poll! set))
  (define ready (http-poll-set-ready set))
  (define read! (http-poll-set-read! set))

  ;; shared by the connections, whose requests are answered one read at a time
  (define buf (make-bytes (http-server-config-read-buffer cfg)))
  (define view (make-rview))
  (define out (make-wbuf))
  (let ([server (http-server-config-server-header cfg)])
    (when server (set-wbuf-extra! out (bytes-append #"Server: " server #"\r\n"))))

  ;; ---- connections coming in: a list, newest first, or #f when the loop takes no more
  (define mail (box '()))
  (define (enter! c)
    (let retry ()
      (define l (unbox mail))
      (cond
        [(not l) #f]
        [(box-cas! mail l (cons c l)) ((http-poll-set-wake! set)) #t]
        [else (retry)])))
  (define (take-mail! next)
    (define l (unbox mail))
    (if (box-cas! mail l next) l (take-mail! next)))

  ;; ---- the connections: key -> loop-conn or #f
  (define conns (make-vector 256 #f))

  (define (add! c)
    (define key ((http-poll-set-add! set) (http-transport-in (loop-conn-transport c))))
    (cond
      [key
       (when (>= key (vector-length conns))
         (define more (make-vector (* 2 (max key 256)) #f))
         (vector-copy! more 0 conns)
         (set! conns more))
       (vector-set! conns key c)]
      [else
       ((http-loop-host-log! host) 'error "a connection could not be added to the poll set" #f)
       (set-loop-conn-after! c +inf.0)
       (hand-off! c #"" #"" #f)]))

  (define (forget! key)
    (vector-set! conns key #f)
    ((http-poll-set-remove! set) key))

  (define (drop! key c)
    (forget! key)
    ((http-loop-host-release! host) c))

  ;; ---- one connection with input
  ;; what the one exception handler around the rounds needs: the connection being served, what may
  ;; raise for it now ('route, 'write or #f), and how many requests the router has answered
  (define key 0)
  (define phase #f)
  (define answered 0)

  (define (serve! k)
    (define c (vector-ref conns k))
    (when c
      (define n (read! k buf))
      (cond
        [(eq? n 0) (void)]
        [(fixnum? n)
         (set! key k)
         (set! answered 0)
         (set! phase 'route)
         (define used
           (let answer ([i 0])
             (define next (and (fx< i n) (fast-answer! router view out buf i n limits)))
             (cond
               [next (set! answered (fx+ answered 1)) (answer next)]
               [else i])))
         (set! phase #f)
         (respond! k c used n #f)]
        ;; its end, or it is broken
        [else (drop! k c)])))

  ;; sends what is in out; the connection stays when that and its input are done
  (define (respond! k c used n end?)
    (when (fx> answered 0)
      ((http-loop-host-count-requests! host) answered)
      (set-loop-conn-served?! c #t)
      (set-loop-conn-deadline! c round-deadline))
    (define len (wbuf-n out))
    (set! phase 'write)
    (define sent
      (if (fx= len 0)
          0
          (or (write-bytes-avail* (wbuf-bs out) (http-transport-out (loop-conn-transport c)) 0 len) 0)))
    (set! phase #f)
    (unless (and (fx= sent len) (fx= used n) (not end?))
      (define output (subbytes (wbuf-bs out) sent len))
      (forget! k)
      (hand-off! c (if end? #"" (subbytes buf used n)) output end?))
    (wbuf-reset! out))

  (define (router-failed! x)
    (count-error! 'handler)
    ((http-loop-host-log! host) 'error (format "fast handler failed: ~a" (if (exn? x) (exn-message x) x)) (and (exn? x) x))
    (fast-respond-failure! out)
    (set! answered (fx+ answered 1))
    (respond! key (vector-ref conns key) 0 0 #t))

  ;; ---- timeouts and the stop

  (define next-sweep (+ (now) longest-sleep sweep-slack))

  ;; Closes the connections idle for too long. Sets the time of the next pass: the earliest deadline
  ;; plus the slack, and no later than the shortest idle timeout from now, so that the deadline of a
  ;; connection that comes in later is not passed by more than the slack.
  (define (sweep! at)
    (define next
      (for/fold ([next (+ at longest-sleep)]) ([c (in-vector conns)] [k (in-naturals)] #:when c)
        (cond
          [(< at (loop-conn-deadline c)) (min next (loop-conn-deadline c))]
          [else (expire! k c 'idle-timeout) next])))
    (set! next-sweep (+ next sweep-slack)))

  ;; a request that raced with the timeout or the stop is still answered, by a thread
  (define (expire! k c error)
    (define n (read! k buf))
    (cond
      [(and (fixnum? n) (fx> n 0))
       (forget! k)
       (hand-off! c (subbytes buf 0 n) #"" #f)]
      [else
       (when (and error (eqv? n 0)) (count-error! error))
       (drop! k c)]))

  ;; ---- the rounds

  (define wait-evt ((http-poll-set-wait-evt set) (lambda () (or (pair? (unbox mail)) (stopped?)))))

  ;; the ready connections of this round: those from `at` to `count` are still to be served
  (define at 0)
  (define count 0)
  ;; the clock is read once in a round, at its end, and after a wait: a request that this round
  ;; answers sets the deadline that counts from the time read last
  (define time (now))
  (define round-deadline (+ time keep-alive))
  (define (set-time! t)
    (set! time t)
    (set! round-deadline (+ t keep-alive)))

  ;; After a round that took long (a router that computes or blocks) the deadlines it set are early:
  ;; sets them again.
  (define (end-round!)
    (define before round-deadline)
    (set-time! (now))
    (when (> (- round-deadline before) slow-round)
      (for ([i (in-range count)])
        (define c (vector-ref conns (ready i)))
        (when (and c (eqv? (loop-conn-deadline c) before))
          (set-loop-conn-deadline! c round-deadline)))))

  (define (round!)
    (when (fx< at count)
      (define i at)
      (set! at (fx+ i 1))
      (serve! (ready i))
      (round!)))

  (define (run)
    (round!)
    (end-round!)
    (when (>= time next-sweep) (sweep! time))
    (unless (null? (unbox mail)) (for-each add! (take-mail! '())))
    (unless (stopped?)
      (define n (poll!))
      (set! at 0)
      (set! count (cond
                    [(fx> n 0) n]
                    [else
                     (define m (sync/timeout (/ (max 0 (- next-sweep time)) 1000.0) wait-evt))
                     (set-time! (now))
                     (or m 0)]))
      (wbuf-set-date! out (date))
      (run)))

  (define (stop-all!)
    (for ([c (in-list (take-mail! #f))]) (add! c))
    (for ([c (in-vector conns)] [k (in-naturals)] #:when c) (expire! k c #f)))

  (define thd
    (thread
     (lambda ()
       ;; one exception handler around all rounds, not one per request; after an exception for one
       ;; connection the round goes on with the others
       (let resume ([recover! void])
         (define failure (with-handlers* ([(lambda (x) (not (exn:break? x))) box]) (recover!) (run) #f))
         (define during phase)
         (set! phase #f)
         (case (and failure during)
           [(route) (resume (lambda () (router-failed! (unbox failure))))]
           [(write) (resume (lambda () (wbuf-reset! out) (drop! key (vector-ref conns key))))]
           [else
            (when failure
              ((http-loop-host-log! host) 'fatal "the event loop failed; its connections are closed"
                                          (and (exn? (unbox failure)) (unbox failure))))]))
       (stop-all!))))

  (http-loop enter! (lambda () ((http-poll-set-wake! set)) (thread-dead-evt thd))))
