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
;;
;; With #:loops there are several, each in a parallel thread with a poll set and connections of its
;; own (README, "H20"). Whatever the server does for them outside the fast lane (threads, locks, the
;; log) goes through an outbox to an ordinary thread, because each such step in a parallel thread
;; would make it wait for the Racket scheduler.

(require ffi/unsafe/schedule
         racket/fixnum
         (only-in racket/future futures-enabled?)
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

;; make-poll-set: #:parallel? boolean -> http-poll-set or #f; after: see loop-conn
;; loops: how many loops in parallel threads, or #f for one in an ordinary thread, which is also what
;; a Racket without parallel threads gets
(define (make-http-loop-maker make-poll-set #:after after #:loops [loops #f])
  (http-loop-maker after (lambda (host)
                           (cond
                             [(and loops (futures-enabled?)) (start-parallel host make-poll-set loops)]
                             [else
                              (define set (make-poll-set #:parallel? #f))
                              (and set (start host set #f))]))))

;; ---- several loops

(define (start-parallel host make-poll-set n)
  (define sets (for/list ([i n]) (make-poll-set #:parallel? #t)))
  (cond
    [(memq #f sets) #f]
    [else
     (define-values (send! sender) (start-outbox (http-loop-host-log! host)))
     (define ((later f) . args) (send! (lambda () (apply f args))))
     (define far-host
       (http-loop-host (http-loop-host-config host) (http-loop-host-clock host) (http-loop-host-router host)
                       (http-loop-host-stopped? host) (http-loop-host-count-requests! host)
                       (later (http-loop-host-count-error! host)) (later (http-loop-host-log! host))
                       (later (http-loop-host-hand-off! host)) (later (http-loop-host-release! host))))
     (define loops (for/vector ([set (in-list sets)]) (start far-host set #t)))
     (define turn 0)
     (http-loop
      ;; the loops take turns; one that has failed takes nothing, so then the next. Two threads here
      ;; at once may take the same turn, which does no harm
      (lambda (c)
        (define first (if (fx< turn (fx- n 1)) (fx+ turn 1) 0))
        (set! turn first)
        (for/or ([k (in-range n)])
          ((http-loop-enter! (vector-ref loops (modulo (+ first k) n))) c)))
      ;; what the loops sent before they ended is done before the outbox ends
      (lambda ()
        (define ends (for/list ([l (in-vector loops)]) ((http-loop-stop! l))))
        (thread (lambda () (for-each sync ends) (send! #f)))
        (thread-dead-evt sender)))]))

;; -> (values send! thread). send!: procedure -> void, from any thread and without waiting; an ordinary
;; thread calls the procedures in the order sent, and ends at a #f.
(define (start-outbox log!)
  (define waiting (box '())) ; newest first
  (define signal! (unsafe-make-signal-received))
  (define (send! f)
    (define l (unbox waiting))
    (define new (cons f l))
    (memory-order-release)
    (cond
      [(not (box-cas! waiting l new)) (send! f)]
      [(null? l) (signal!)]
      [else (void)]))
  (define (take!)
    (define l (unbox waiting))
    (cond
      [(box-cas! waiting l '()) (memory-order-acquire) (reverse l)]
      [else (take!)]))
  (define some (outbox-evt waiting))
  (define (deliver)
    (sync some)
    (let next ([l (take!)])
      (cond
        [(null? l) (deliver)]
        [(car l)
         (with-handlers ([exn:fail? (lambda (x) (log! 'error "a step for an event loop failed" x))]) ((car l)))
         (next (cdr l))]
        [else (void)])))
  (values send! (thread deliver)))

;; ready when the box holds a list that is not empty
(struct outbox-evt (b)
  #:authentic #:sealed
  #:property prop:evt
  (unsafe-poller
   (lambda (self wakeups)
     (if (null? (unbox (outbox-evt-b self))) (values #f self) (values (list #t) #f)))))

;; ---- one loop

;; parallel?: in a parallel thread; then nothing of host but its values, stopped? and count-requests!
;; may need the Racket scheduler
(define (start host set parallel?)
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

  ;; ---- connections coming in: a list of (key or #f . loop-conn), newest first, or #f when the loop
  ;; takes no more
  (define mail (box '()))
  (define (enter! c)
    (define new (cons (and (unbox mail) ((http-poll-set-key set) (http-transport-in (loop-conn-transport c)))) c))
    (memory-order-release)
    (let retry ()
      (define l (unbox mail))
      (cond
        [(not l) #f]
        [(box-cas! mail l (cons new l)) ((http-poll-set-wake! set)) #t]
        [else (retry)])))
  (define (take-mail! next)
    (define l (unbox mail))
    (cond
      [(box-cas! mail l next) (memory-order-acquire) l]
      [else (take-mail! next)]))

  ;; ---- the connections: key -> loop-conn or #f
  (define conns (make-vector 256 #f))

  ;; Whether c's socket was closed behind the loop's back: application code may shut down the custodian
  ;; of a connection at any time (it was current in its handlers). The descriptor may then be another
  ;; connection's, so this comes before every use of a key.
  (define (closed? c) (port-closed? (http-transport-in (loop-conn-transport c))))

  (define (add! key+c)
    (define key (car key+c))
    (define c (cdr key+c))
    ;; one that was closed, and whose descriptor c has now
    (define old (and key (< key (vector-length conns)) (vector-ref conns key)))
    (when old
      (vector-set! conns key #f)
      ((http-loop-host-release! host) old))
    (cond
      [(closed? c) ((http-loop-host-release! host) c)]
      [(and key ((http-poll-set-add! set) key))
       (when (>= key (vector-length conns))
         (define more (make-vector (* 2 (max key 256)) #f))
         (vector-copy! more 0 conns)
         (set! conns more))
       (vector-set! conns key c)]
      [else
       ((http-loop-host-log! host) 'error "a connection could not be added to the poll set" #f)
       (set-loop-conn-after! c +inf.0)
       (hand-off! c #"" #"" #f)]))

  ;; closing a socket has removed it from the poll set
  (define (forget! key)
    (define c (vector-ref conns key))
    (vector-set! conns key #f)
    (unless (closed? c) ((http-poll-set-remove! set) key)))

  ;; what the connection c has to read, as the poll set's read!
  (define (read-from! key c)
    (if (closed? c) 'error (read! key buf)))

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
      (define n (read-from! k c))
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
    (define n (read-from! k c))
    (cond
      [(and (fixnum? n) (fx> n 0))
       (forget! k)
       (hand-off! c (subbytes buf 0 n) #"" #f)]
      [else
       (when (and error (eqv? n 0)) (count-error! error))
       (drop! k c)]))

  ;; ---- the rounds

  (define wait! (http-poll-set-wait! set))
  (define (wake?) (or (pair? (unbox mail)) (stopped?)))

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
                     (define m (wait! (max 0 (- next-sweep time)) wake?))
                     (set-time! (now))
                     m]))
      (wbuf-set-date! out (date))
      (run)))

  (define (stop-all!)
    (for ([c (in-list (take-mail! #f))]) (add! c))
    (for ([c (in-vector conns)] [k (in-naturals)] #:when c) (expire! k c #f)))

  (define (run-until-stop)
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
    (stop-all!))
  (define thd (thread run-until-stop #:pool (and parallel? 'own)))

  (http-loop enter! (lambda () ((http-poll-set-wake! set)) (thread-dead-evt thd))))
