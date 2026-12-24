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
;; So the loop keeps no output; at pending-output bytes (http-limits) it sends what it has before it
;; answers more of the requests that it read.
;; A router that raises, or escapes: the responses before that request go out, then a 500 with
;; Connection: close, and the connection ends; the others go on. A router that blocks stops every
;; connection here.
;;
;; The bytes of a TLS connection (README, "H21") go through its http-records on their way in and out.
;; What it needs beyond that (its orderly end, an answer to the peer's TLS) is left to a thread.
;;
;; With #:loops there are several, each in a parallel thread with a poll set and connections of its
;; own (README, "H20"). Whatever the server does for them outside the fast lane (threads, locks, the
;; log) goes through an outbox to an ordinary thread, because each such step in a parallel thread
;; would make it wait for the Racket scheduler.

(require ffi/unsafe/schedule
         racket/fixnum
         (only-in racket/future futures-enabled?)
         "../../wire/util/error.rkt"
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
  ;; compared with > and <: it may be more than a fixnum
  (define output-limit (http-limits-pending-output limits))
  ;; an output buffer larger than this is kept only as long as the output is larger too (wbuf-reset!)
  (define largest-kept (* 2 output-limit))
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
  (define read-size (http-server-config-read-buffer cfg))
  (define buf (make-bytes read-size))
  (define view (make-rview))
  (define out (make-wbuf))
  (let ([server (http-server-config-server-header cfg)])
    (when server (set-wbuf-extra! out (bytes-append #"Server: " server #"\r\n"))))

  ;; the ciphertext read and to be written, and the plaintext of what was read: made for the first TLS
  ;; connection
  (define sealed-in #f)
  (define opened #f)
  (define sealed-out (box #""))
  (define (make-tls-buffers! r)
    (set! sealed-in (make-bytes (min read-size (http-records-input-limit r))))
    (set! opened (make-bytes (http-records-open-room r))))

  ;; the ports of c's socket
  (define (socket-in c)
    (define t (loop-conn-transport c))
    (define r (http-transport-records t))
    (if r (http-records-socket-in r) (http-transport-in t)))
  (define (socket-out c)
    (define t (loop-conn-transport c))
    (define r (http-transport-records t))
    (if r (http-records-socket-out r) (http-transport-out t)))

  ;; ---- connections coming in: a list of (key or #f . loop-conn), newest first, or #f when the loop
  ;; takes no more
  (define mail (box '()))
  (define (enter! c)
    (define new (cons (and (unbox mail) ((http-poll-set-key set) (socket-in c))) c))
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
  (define (closed? c) (port-closed? (socket-in c)))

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

  ;; What the connection c has to read, as the poll set's read!, into input, which this sets. more?
  ;; becomes whether a thread must take the connection after that input.
  (define input buf)
  (define more? #f)
  (define (read-from! key c)
    (define r (http-transport-records (loop-conn-transport c)))
    (set! more? #f)
    (cond
      [(closed? c) 'error]
      [(not r) (set! input buf) (read! key buf)]
      [else
       (unless sealed-in (make-tls-buffers! r))
       (define n (read! key sealed-in))
       (cond
         [(and (fixnum? n) (fx> n 0))
          (define-values (k thread?) ((http-records-open! r) sealed-in n opened))
          (set! input opened)
          (set! more? thread?)
          k]
         [else n])]))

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
        [(eq? n 0) (when more? (leave! k c #"" #"" #f))]
        [(fixnum? n)
         (set! key k)
         (answer! k c 0 n)]
        ;; its end, or it is broken
        [else (drop! k c)])))

  ;; the requests in input from i to n
  (define (answer! k c i n)
    (set! answered 0)
    (set! phase 'route)
    (define used
      (let answer ([i i])
        (define next (and (fx< i n) (< (wbuf-n out) output-limit) (fast-answer! router view out input i n limits)))
        (cond
          [next (set! answered (fx+ answered 1)) (answer next)]
          [else i])))
    (set! phase #f)
    (respond! k c used n #f))

  (define (leave! key c input output end?)
    (forget! key)
    (hand-off! c input output end?))

  ;; Sends what is in out; the connection stays when that and its input are done. When the output went
  ;; out and had come to the limit, the rest of the input is answered.
  (define (respond! k c used n end?)
    (when (fx> answered 0)
      ((http-loop-host-count-requests! host) answered)
      (set-loop-conn-served?! c #t)
      (set-loop-conn-deadline! c round-deadline))
    (define r (http-transport-records (loop-conn-transport c)))
    (set! phase 'write)
    (define len
      (cond
        [(or (not r) (fx= (wbuf-n out) 0)) (wbuf-n out)]
        [else (or ((http-records-seal! r) (wbuf-bs out) 0 (wbuf-n out) sealed-out 0)
                  (error "TLS: the response could not be encrypted"))]))
    (define bs (if r (unbox sealed-out) (wbuf-bs out)))
    (define sent
      (if (fx= len 0)
          0
          (or (write-bytes-avail* bs (socket-out c) 0 len) 0)))
    (set! phase #f)
    (define full? (>= (wbuf-n out) output-limit))
    (cond
      [(and full? (fx= sent len) (fx< used n) (not end?))
       (reset-output!)
       (answer! k c used n)]
      [else
       (unless (and (fx= sent len) (fx= used n) (not end?) (not more?))
         (leave! k c (if end? #"" (subbytes input used n)) (subbytes bs sent len) end?))
       (reset-output!)]))

  (define (reset-output!)
    (when (and (> (bytes-length (unbox sealed-out)) largest-kept) (<= (wbuf-n out) largest-kept))
      (set-box! sealed-out #""))
    (wbuf-reset! out largest-kept))

  (define (router-failed! x)
    (count-error! 'handler)
    ((http-loop-host-log! host) 'error (string-append "fast handler " (raised-text x)) (and (exn? x) x))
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

  ;; a request that raced with the timeout or the stop is still answered, by a thread; which also ends
  ;; a TLS connection, because the peer is to get a close_notify
  (define (expire! k c error)
    (define n (read-from! k c))
    (cond
      [(or more? (and (fixnum? n) (fx> n 0)))
       (leave! k c (subbytes input 0 n) #"" #f)]
      [else
       (when (and error (eqv? n 0)) (count-error! error))
       (if (and (eqv? n 0) (http-transport-records (loop-conn-transport c)))
           (leave! k c #"" #"" #t)
           (drop! k c))]))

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
      (define failure (attempt box (recover!) (run) #f))
      (define during phase)
      (set! phase #f)
      (case (and failure during)
        [(route) (resume (lambda () (router-failed! (unbox failure))))]
        [(write) (resume (lambda () (reset-output!) (drop! key (vector-ref conns key))))]
        [else
         (when failure
           ((http-loop-host-log! host) 'fatal "the event loop failed; its connections are closed"
                                       (and (exn? (unbox failure)) (unbox failure))))]))
    (stop-all!))
  (define thd (thread run-until-stop #:pool (and parallel? 'own)))

  (http-loop enter! (lambda () ((http-poll-set-wake! set)) (thread-dead-evt thd))))
