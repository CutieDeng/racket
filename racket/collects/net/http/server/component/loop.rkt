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
;; The router runs with the parameterization of the connection's thread (loop-conn), so the custodian of
;; the connection is current, as in its thread: what a router makes ends with the connection. A router
;; that shuts it down ends its connection; the loop, whose thread belongs to another custodian, goes on
;; when the router returns. A router that has not returned at two checks in a row after that (check!,
;; which the server calls every sweep-interval) is taken for one that does not return: check! kills
;; the thread.
;;
;; A loop's thread can end before the stop: code under the server's custodian kills it, or something other
;; than a router fails. (A router that kills the current thread gets an exn:fail:contract: the current
;; custodian does not manage the loop's thread.) Its keeper, an ordinary thread, then ends the connection
;; that was being served, hands the others to threads, and starts another loop after loop-restart seconds
;; (http-server-config).
;;
;; The bytes of a TLS connection (README, "H21") go through its http-records on their way in and out.
;; What it needs beyond that (its orderly end, an answer to the peer's TLS) is left to a thread.
;;
;; With #:loops there are several, each in a parallel thread with a poll set and connections of its
;; own (README, "H20"). Whatever the server does for them outside the fast lane (threads, locks, the
;; log) goes through an outbox to an ordinary thread, because each such step in a parallel thread
;; would make it wait for the Racket scheduler.

(require '#%paramz
         ffi/unsafe/atomic
         ffi/unsafe/schedule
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
                              (define s (open-set make-poll-set #f))
                              (and s (keep-loop host make-poll-set #f s))]))))

;; ---- several loops

(define (start-parallel host make-poll-set wanted)
  ;; every poll set before any thread: a set that cannot be made leaves nothing running
  (define sets
    (let open ([i 0] [made '()])
      (cond
        [(= i wanted) (reverse made)]
        [else
         (define s (with-handlers ([(lambda (x) #t)
                                    (lambda (x) (for ([s (in-list made)]) (custodian-shutdown-all (car s))) (raise x))])
                     (open-set make-poll-set #t)))
         (open (add1 i) (if s (cons s made) made))])))
  (define-values (send! sender) (if (null? sets) (values #f #f) (start-outbox (http-loop-host-log! host))))
  (define ((later f) . args) (send! (lambda () (apply f args))))
  (define far-host
    (http-loop-host (http-loop-host-config host) (http-loop-host-clock host) (http-loop-host-router host)
                    (http-loop-host-stopped? host) (http-loop-host-count-requests! host)
                    (later (http-loop-host-count-error! host)) (later (http-loop-host-log! host))
                    (later (http-loop-host-hand-off! host)) (later (http-loop-host-release! host))))
  (define loops
    (for/vector ([s (in-list sets)]) (keep-loop far-host make-poll-set #t s)))
  (define n (vector-length loops))
  (cond
    [(= n 0) #f]
    [else
     (define turn 0)
     (http-loop
      ;; the loops take turns; one that has ended takes nothing, so then the next. Two threads here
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
        (thread-dead-evt sender))
      (lambda () (for ([l (in-vector loops)]) ((http-loop-check! l)))))]))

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

;; ---- a loop and its keeper

;; A loop with its poll set, until its thread ends.
;; cust: has the thread and the poll set; enter!: as in http-loop; wake!: for the thread to look whether
;; it is to stop; check!: as in http-loop; ending: -> how the thread ended: 'stopped, with nothing left,
;; 'failed, or #f when it was killed; give-up!: -> void: after that, does what is left to do for its
;; connections
(struct running (cust thread enter! wake! check! ending give-up!)
  #:authentic #:sealed)

;; -> (cons custodian poll-set), the custodian having the set, or #f where there is no poll set. A
;; failure leaves nothing open
(define (open-set make-poll-set parallel?)
  (define cust (make-custodian))
  (define set
    (with-handlers ([(lambda (x) #t) (lambda (x) (custodian-shutdown-all cust) (raise x))])
      (parameterize ([current-custodian cust]) (make-poll-set #:parallel? parallel?))))
  (cond
    [set (cons cust set)]
    [else (custodian-shutdown-all cust) #f]))

;; first: from open-set, for the first loop. -> http-loop; the first loop is there on return
(define (keep-loop host make-poll-set parallel? first)
  (define stopped? (http-loop-host-stopped? host))
  (define log! (http-loop-host-log! host))
  (define pause (http-server-config-loop-restart (http-loop-host-config host)))
  ;; -> running, or #f where there is no poll set
  (define (begin-loop [cust+set (open-set make-poll-set parallel?)])
    (and cust+set
         (let ([cust (car cust+set)])
           (with-handlers ([(lambda (x) #t) (lambda (x) (custodian-shutdown-all cust) (raise x))])
             (parameterize ([current-custodian cust])
               (start host (cdr cust+set) parallel? cust))))))
  (define current (begin-loop first))
  (define stopping (make-semaphore 0))
  ;; until l has ended because of the stop, or a later one has
  (define (keep l)
    (thread-wait (running-thread l))
    (define ending ((running-ending l)))
    ((running-give-up! l))
    (custodian-shutdown-all (running-cust l))
    (unless ending (log! 'error "the thread of an event loop was killed; its connections go on in threads" #f))
    (unless (eq? ending 'stopped) (replace)))
  (define (replace)
    (sync/timeout pause stopping)
    (unless (stopped?)
      (define l
        (with-handlers ([exn:fail? (lambda (x) (log! 'error "an event loop could not be started" x) #f)])
          (begin-loop)))
      (cond
        [l (set! current l) (keep l)]
        [else (replace)])))
  (define keeper (thread (lambda () (keep current))))
  (http-loop (lambda (c) ((running-enter! current) c))
             (lambda ()
               (semaphore-post stopping)
               ;; a loop started from now on finds the stop by itself
               ((running-wake! current))
               (thread-dead-evt keeper))
             (lambda () ((running-check! current)))))

;; ---- one loop

;; parallel?: in a parallel thread; then nothing of host but its values, stopped? and count-requests!
;; may need the Racket scheduler. The current custodian is cust
(define (start host set parallel? cust)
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
  (define release! (http-loop-host-release! host))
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
  ;; Puts the mail into arrived, then into the table. arrived is set before the mail is taken, so that the
  ;; thread can end at any point and the keeper finds each connection in one of them (give-up!)
  (define (take-mail! next)
    (define l (unbox mail))
    (set! arrived l)
    (cond
      [(box-cas! mail l next)
       (memory-order-acquire)
       (let loop ()
         (unless (null? arrived)
           (add! (car arrived))
           (loop)))]
      [else (take-mail! next)]))

  ;; ---- the connections: key -> loop-conn or #f
  (define conns (make-vector 256 #f))

  ;; Whether c's socket was closed behind the loop's back: application code may shut down the custodian
  ;; of a connection at any time (it was current in its handlers). The descriptor may then be another
  ;; connection's, so this comes before every use of a key.
  (define (closed? c) (port-closed? (socket-in c)))

  ;; (use) unless c is closed, then otherwise. In an ordinary thread nothing closes c in between, because no
  ;; other thread runs; for a parallel loop a short time is left in which that can happen.
  (define-syntax-rule (if-open c use otherwise)
    (cond
      [parallel? (if (closed? c) otherwise use)]
      [else
       (start-atomic)
       (begin0 (if (closed? c) otherwise use)
               (end-atomic))]))

  ;; What the keeper needs to know when the thread ends anywhere: the key of the connection being served, or
  ;; #f; the one between the table and the server, or #f; and those of the mail not yet in the table, which
  ;; may still be the end of the mail too.
  (define key #f)
  (define moving #f)
  (define arrived '())
  (define-syntax-rule (move c (to arg ...))
    (begin
      (set! moving c)
      (to c arg ...)
      (set! moving #f)))

  (define log! (http-loop-host-log! host))

  ;; the first of arrived. The mail is newest first, and a connection in it may have been closed
  (define (add! key+c)
    (define key (car key+c))
    (define c (cdr key+c))
    ;; One in the table with c's key was closed, and its descriptor is c's now, when c is open. A closed c
    ;; tells nothing: its descriptor may be another connection's, there or still in arrived.
    (define old (and key (< key (vector-length conns)) (not (closed? c)) (vector-ref conns key)))
    (when old
      (set! moving old)
      (vector-set! conns key #f)
      (move old (release!)))
    (set! moving c)
    (set! arrived (cdr arrived))
    (define added (if-open c (and key ((http-poll-set-add! set) key)) 'closed))
    (cond
      [(eq? added 'closed) (move c (release!))]
      [added
       (when (>= key (vector-length conns))
         (define more (make-vector (* 2 (max key 256)) #f))
         (vector-copy! more 0 conns)
         (set! conns more))
       (vector-set! conns key c)
       (set! moving #f)]
      [else
       (log! 'error "a connection could not be added to the poll set" #f)
       (set-loop-conn-after! c +inf.0)
       (move c (hand-off! #"" #"" #f))]))

  ;; closing a socket has removed it from the poll set
  (define (forget! key)
    (define c (vector-ref conns key))
    (set! moving c)
    (vector-set! conns key #f)
    (if-open c ((http-poll-set-remove! set) key) (void)))

  ;; What the connection c has to read, as the poll set's read!, into input, which this sets. more?
  ;; becomes whether a thread must take the connection after that input.
  (define input buf)
  (define more? #f)
  (define (read-from! key c)
    (define r (http-transport-records (loop-conn-transport c)))
    (set! more? #f)
    (cond
      [(not r) (set! input buf) (if-open c (read! key buf) 'error)]
      [else
       (unless sealed-in (make-tls-buffers! r))
       (define n (if-open c (read! key sealed-in) 'error))
       (cond
         [(and (fixnum? n) (fx> n 0))
          (define-values (k thread?) ((http-records-open! r) sealed-in n opened))
          (set! input opened)
          (set! more? thread?)
          k]
         [else n])]))

  (define (drop! key c)
    (forget! key)
    (move c (release!)))

  ;; ---- one connection with input
  ;; what the one exception handler around the rounds needs besides key: what may raise for that
  ;; connection now ('route, 'write or #f), and how many requests the router has answered
  (define phase #f)
  (define answered 0)

  (define (serve! k)
    (define c (vector-ref conns k))
    (when c
      (set! key k)
      (define n (read-from! k c))
      (cond
        [(eq? n 0) (when more? (leave! k c #"" #"" #f))]
        [(fixnum? n) (answer! k c 0 n)]
        ;; its end, or it is broken
        [else (drop! k c)])
      (set! key #f)))

  ;; the requests in input from i to n
  ;; The router runs with the parameterization of the connection's thread, so with its custodian. (As
  ;; call-with-parameterization does, without its checks and a closure for each call.)
  (define (answer! k c i n)
    (set! answered 0)
    (set! phase 'route)
    (define used
      (with-continuation-mark parameterization-key (loop-conn-parameterization c)
        (let answer ([i i])
          (define next (and (fx< i n) (< (wbuf-n out) output-limit) (fast-answer! router view out input i n limits)))
          (cond
            [(fixnum? next) (set! answered (fx+ answered 1)) (answer next)]
            [else
             (when next (set-loop-conn-declined?! c #t))
             i]))))
    (set! phase #f)
    (respond! k c used n #f))

  (define (leave! key c input output end?)
    (forget! key)
    (move c (hand-off! input output end?)))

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
    (log! 'error (string-append "fast handler " (raised-text x)) (and (exn? x) x))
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
    (set! key k)
    (define n (read-from! k c))
    (cond
      [(or more? (and (fixnum? n) (fx> n 0)))
       (leave! k c (subbytes input 0 n) #"" #f)]
      [else
       (when (and error (eqv? n 0)) (count-error! error))
       (if (and (eqv? n 0) (http-transport-records (loop-conn-transport c)))
           (leave! k c #"" #"" #t)
           (drop! k c))])
    (set! key #f))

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
    (unless (null? (unbox mail)) (take-mail! '()))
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
    (take-mail! #f)
    (for ([c (in-vector conns)] [k (in-naturals)] #:when c) (expire! k c #f)))

  (define (run-until-stop)
    ;; one exception handler around all rounds, not one per request; after an exception for one
    ;; connection the round goes on with the others
    (let resume ([recover! void])
      (define failure (attempt box (recover!) (set! key #f) (run) #f))
      (define during phase)
      (set! phase #f)
      (case (and failure during)
        [(route) (resume (lambda () (router-failed! (unbox failure))))]
        [(write) (resume (lambda () (reset-output!) (drop! key (vector-ref conns key))))]
        [else
         (cond
           ;; the keeper does the rest
           [failure (set! ending 'failed)
                    (log! 'fatal (string-append "the event loop " (raised-text (unbox failure))
                                                "; its connections go on in threads")
                          (and (exn? (unbox failure)) (unbox failure)))]
           [else
            (stop-all!)
            (set! ending 'stopped)])])))
  (define ending #f)
  (define thd (thread run-until-stop #:pool (and parallel? 'own)))

  ;; Only the connection that was being served may be out of step with its peer: its input was read. For
  ;; the others a thread waits as the loop did.
  (define (give-up!)
    (define (try f . args)
      (with-handlers ([exn:fail? (lambda (x) ((http-loop-host-log! host) 'error "a step for an event loop failed" x))])
        (apply f args)))
    (define broken (or moving (and key (vector-ref conns key))))
    (when broken (try release! broken))
    (define (pass-on! c) (unless (eq? c broken) (try hand-off! c #"" #"" #f)))
    (for ([key+c (in-list arrived)]) (pass-on! (cdr key+c)))
    ;; the mail up to what is in arrived already
    (define rest (let take () (define l (unbox mail)) (if (box-cas! mail l #f) l (take))))
    (memory-order-acquire)
    (let pass ([l (or rest '())])
      (unless (or (null? l) (eq? l arrived))
        (pass-on! (cdar l))
        (pass (cdr l))))
    (for ([c (in-vector conns)] #:when c) (pass-on! c)))

  ;; A router whose connection is closed may still return: the thread is killed only when the same call
  ;; (connection, and requests it answered before) is found at two checks in a row. suspect: what the last
  ;; check found, or #f
  (define suspect #f)
  (define (check!)
    (define k key)
    (define a answered)
    (define c (and k (eq? phase 'route) (vector-ref conns k)))
    (cond
      [(and c (closed? c))
       (if (and suspect (eq? (car suspect) c) (eqv? (cdr suspect) a))
           (kill-thread thd)
           (set! suspect (cons c a)))]
      [else (set! suspect #f)]))

  (running cust thd enter! (http-poll-set-wake! set) check! (lambda () ending) give-up!))
