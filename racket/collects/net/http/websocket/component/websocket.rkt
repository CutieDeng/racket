#lang racket/base
;; A WebSocket connection over an http-transport: the ws engine (ws/util/conn.rkt) run by one pump
;; thread that owns the transport's I/O. Any thread may send, close or receive.
;;
;; Pump: one sync over input (while the receive queue has room), writing the engine's output, the
;; engine's next timer, new work from senders, and the stop event (Close 1001). Output queued by
;; several sends goes out in one write. Received messages go to a queue; while it holds `queue`
;; messages or more the pump does not read (one read can add the messages of a whole read buffer),
;; so a peer cannot make it grow, and an application that takes nothing for idle-timeout loses the
;; connection. The pump ends when the engine is closed and its output is written, when the output
;; makes no progress for write-timeout seconds (the connection is abandoned), or on an I/O error.
;;
;; Sending: websocket-send! queues the frames and returns; it first waits while more than
;; `send-buffer` bytes are queued, so a peer that does not read stops a sender instead of growing
;; memory. It returns #f when the connection is closing or closed (the message is not sent). A break
;; ends that first wait; after it the message is queued whole, with breaks disabled.
;;
;; Killed threads: the lock on the engine is a kill-safe lock (openssl/private/kill-safe-lock.rkt).
;; A thread killed while it changes the engine may leave a part of a frame in the output, so whoever
;; takes the lock next ends the connection: nothing more is sent, the pump abandons the transport,
;; and the ws-closed has the code 1006. The pump waits for the deaths of the threads that change the
;; engine, so it is the next one also when no other thread uses the connection. Other connections are
;; not concerned.
;;
;; websocket-upgrade turns a handshake request into the handler result for the server: an
;; http-upgrade whose procedure runs (proc ws) in the connection's thread, or the http-response for a
;; failed handshake. When proc returns the connection is closed with 1000 (1011 when it raises or escapes) and
;; the server closes TCP after the closing handshake (RFC 6455 §7.1.1). When the server stops, open
;; WebSockets are closed with 1001.

(require racket/random
         ffi/unsafe/atomic
         ffi/unsafe/schedule
         openssl/private/kill-safe-lock
         "../../ws/util/config.rkt"
         "../../ws/util/conn.rkt"
         "../../ws/util/handshake.rkt"
         "../../server/util/message.rkt"
         "../../wire/util/error.rkt"
         "../../transport/util/interface.rkt")

(provide websocket-upgrade
         start-websocket
         websocket?
         websocket-protocol
         websocket-send!
         websocket-ping!
         websocket-close!
         websocket-receive
         websocket-receive-evt
         websocket-closed
         websocket-closed-evt
         websocket-buffered-amount
         websocket-state
         (struct-out ws-message)
         (struct-out ws-closed))

(struct websocket (engine lock protocol now send-buffer
                          kick                        ; posted when there is new output or room in the queue
                          inbox                       ; received messages, and the ws-closed at the end
                          [writing #:mutable]         ; bytes being written, or #f
                          [writing-pos #:mutable]
                          drained                     ; posted while the queued output is at most send-buffer
                          [broken? #:mutable]         ; a thread was killed while it changed the engine
                          users                       ; the threads other than the pump that change the engine
                          [done #:mutable])          ; an event ready when the pump has ended
  #:sealed)

;; Runs body with the lock held and breaks disabled. What it changes in the engine stays whole when a
;; break arrives; when the thread is killed the connection is broken, and from then on the body is not
;; run and the result is `broken-result`. what: 'read-only when the body changes nothing, 'pump in the
;; pump.
(define-syntax-rule (with-engine (ws what broken-result) body ...)
  (call-with-engine ws what (lambda () (if (websocket-broken? ws) broken-result (let () body ...)))))

(define (call-with-engine ws what thunk)
  (parameterize-break #f
    (define (locked)
      (call-with-kill-safe-lock (websocket-lock ws) what
                                (lambda (dead) (unless (eq? dead 'read-only) (break-connection! ws)))
                                thunk))
    (case what
      [(pump read-only) (locked)]
      [else
       ;; from before the lock is taken until after it is released, so that the pump sees a death
       ;; with the lock held
       (define u (websocket-users ws))
       (define me (current-thread))
       (users-add! u me)
       (dynamic-wind void locked (lambda () (users-remove! u me)))])))

;; under the lock, taken over from a thread killed in it
(define (break-connection! ws)
  (set-websocket-broken?! ws #t)
  (end-inbox! ws "a thread was killed while it used the connection")
  (semaphore-post (websocket-drained ws))
  (semaphore-post (websocket-kick ws)))

;; ---- the threads that change the engine

;; The pump waits for their deaths (users-evt); after one it takes the lock, and so takes it over from a
;; thread killed with it. A thread killed before it took the lock or after it released it is only
;; taken out (users-prune!).
(struct users ([threads #:mutable]        ; newest first
               [arrival #:mutable]        ; posted (and replaced) when a thread is added while watched
               [arrival-evt #:mutable]    ; (semaphore-peek-evt arrival)
               [watched? #:mutable])      ; the pump read `threads` for its sync, and nobody was added since
  #:authentic)

(define (make-users)
  (define u (users '() #f #f #f))
  (new-arrival! u)
  u)

;; in atomic mode
(define (new-arrival! u)
  (define s (make-semaphore 0))
  (set-users-arrival! u s)
  (set-users-arrival-evt! u (semaphore-peek-evt s)))

;; for one sync of the pump: ready when one of the threads dies or another one is added
(define (users-evt u)
  (start-atomic)
  (set-users-watched?! u #t)
  (define ts (users-threads u))
  (define arrival-evt (users-arrival-evt u))
  (end-atomic)
  (if (null? ts)
      arrival-evt
      (apply choice-evt arrival-evt
             (for/list ([t (in-list ts)]) (wrap-evt (thread-dead-evt t) (lambda (_) (users-prune! u)))))))

;; The pump's next users-evt sees t, so the pump is woken only when it waits on what it read before.
(define (users-add! u t)
  (start-atomic)
  (set-users-threads! u (cons t (users-threads u)))
  (when (users-watched? u)
    (set-users-watched?! u #f)
    (define arrival (users-arrival u))
    (new-arrival! u)
    (semaphore-post arrival))
  (end-atomic))

(define (users-remove! u t)
  (start-atomic)
  (set-users-threads! u (remq t (users-threads u)))
  (end-atomic))

(define (users-prune! u)
  (start-atomic)
  (set-users-threads! u (for/list ([t (in-list (users-threads u))] #:unless (thread-dead? t)) t))
  (end-atomic))

;; ---- the receive queue

;; The queue is itself the event that takes the next item. Every change is made in atomic mode, and
;; taking a message is part of selecting the event, so a thread that is killed, stopped by a break, or
;; selects another event leaves the queue whole. The ws-closed comes last and stays: the event is
;; ready from then on.
;; front: oldest first; back: newest first; closed: #f, or the ws-closed, once it is in the queue;
;; arrival: posted (and replaced) when an item is added; kick: posted when there is room again
(struct inbox ([front #:mutable] [back #:mutable] [count #:mutable] [closed #:mutable]
               [arrival #:mutable] limit kick)
  #:authentic
  #:property prop:evt
  (unsafe-poller
   (lambda (q wakeups)
     (when (null? (inbox-front q))
       (set-inbox-front! q (reverse (inbox-back q)))
       (set-inbox-back! q '()))
     (define l (inbox-front q))
     (cond
       [(null? l)
        (if (inbox-closed q)
            (values (list (inbox-closed q)) #f)
            (values #f (replace-evt (semaphore-peek-evt (inbox-arrival q)) (lambda (_) q))))]
       ;; with wakeups, only whether it is ready is asked
       [wakeups (values (list (car l)) #f)]
       [else
        (set-inbox-front! q (cdr l))
        (when (= (inbox-count q) (inbox-limit q)) (semaphore-post (inbox-kick q)))
        (set-inbox-count! q (sub1 (inbox-count q)))
        (values (list (car l)) #f)]))))

(define (make-inbox limit kick) (inbox '() '() 0 #f (make-semaphore 0) limit kick))

(define (inbox-room? q) (< (inbox-count q) (inbox-limit q)))

;; item: a ws-message or a ws-closed; nothing is added after a ws-closed
(define (inbox-add! q item)
  (call-as-atomic
   (lambda ()
     (unless (inbox-closed q)
       (cond
         [(ws-closed? item) (set-inbox-closed! q item)]
         [else
          (set-inbox-back! q (cons item (inbox-back q)))
          (set-inbox-count! q (add1 (inbox-count q)))])
       (define arrival (inbox-arrival q))
       (set-inbox-arrival! q (make-semaphore 0))
       (semaphore-post arrival)))))

(define (websocket-closed ws) (inbox-closed (websocket-inbox ws)))

;; the connection ends without a Close, unless its end is in the queue already
(define (end-inbox! ws message) (inbox-add! (websocket-inbox ws) (ws-closed 1006 message #f)))

;; ---- starting

;; Run a WebSocket over t, whose handshake is done. leftover: bytes already read that belong to the
;; WebSocket. role 'client masks its frames with keys from mask-key. close?: close the transport
;; when the pump ends (#f when the caller closes it, as the server does after an upgrade).
(define (start-websocket t [leftover #""]
                         #:role [role 'server]
                         #:config [config default-ws-config]
                         #:protocol [protocol #f]
                         #:stop-evt [stop-evt never-evt]
                         #:now [now current-inexact-monotonic-milliseconds]
                         #:mask-key [mask-key (lambda () (crypto-random-bytes 4))]
                         #:read-buffer [read-buffer 16384]
                         #:send-buffer [send-buffer (* 1024 1024)]
                         #:queue [queue-limit 64]
                         #:write-timeout [write-timeout 30]
                         #:close? [close? #t])
  (define who 'start-websocket)
  (unless (http-transport? t) (raise-argument-error who "http-transport?" t))
  (unless (bytes? leftover) (raise-argument-error who "bytes?" leftover))
  (unless (memq role '(server client)) (raise-argument-error who "(or/c 'server 'client)" role))
  (unless (ws-config? config) (raise-argument-error who "ws-config?" config))
  (for ([v (list read-buffer send-buffer queue-limit)] [n '(read-buffer send-buffer queue)])
    (unless (exact-positive-integer? v) (raise-argument-error who (format "~a: exact-positive-integer?" n) v)))
  (unless (and (real? write-timeout) (positive? write-timeout)) (raise-argument-error who "write-timeout: positive real" write-timeout))
  (define e (make-ws-conn role config (now) #:mask-key (and (eq? role 'client) mask-key)))
  (define kick (make-semaphore 0))
  (define ws (websocket e (make-kill-safe-lock) protocol now send-buffer
                        kick (make-inbox queue-limit kick) #f 0 (make-semaphore 1) #f (make-users) #f))
  (define done (make-semaphore 0))
  (define th (thread (lambda () (pump ws t leftover role config stop-evt read-buffer write-timeout close? done))))
  ;; the pump's end, also when its custodian is shut down
  (set-websocket-done! ws (choice-evt (semaphore-peek-evt done) (thread-dead-evt th)))
  ws)

;; A handler result for a WebSocket handshake request (see the file header). protocol: #f, the
;; subprotocol to answer with (bytes or string; one the client offered), or a procedure from the
;; offered list (bytes) to one of them or #f. headers: more fields for the 101. The other keywords
;; are those of start-websocket.
(define (websocket-upgrade req proc
                           #:protocol [protocol #f]
                           #:headers [headers '()]
                           #:config [config default-ws-config]
                           #:now [now current-inexact-monotonic-milliseconds]
                           #:read-buffer [read-buffer 16384]
                           #:send-buffer [send-buffer (* 1024 1024)]
                           #:queue [queue-limit 64]
                           #:write-timeout [write-timeout 30])
  (unless (http-request? req) (raise-argument-error 'websocket-upgrade "http-request?" req))
  (unless (procedure-arity-includes? proc 1) (raise-argument-error 'websocket-upgrade "(-> websocket? any)" proc))
  (define hs (websocket-handshake-check (http-request-message-head req)))
  (cond
    [(ws-handshake-failure? hs)
     (http-response (ws-handshake-failure-status hs) (ws-handshake-failure-headers hs)
                    (string-append (ws-handshake-failure-message hs) "\n"))]
    [else
     (define chosen (let ([p (if (procedure? protocol) (protocol (ws-handshake-protocols hs)) protocol)])
                      (if (string? p) (string->bytes/utf-8 p) p)))
     (http-upgrade
      (lambda (t leftover [stop-evt never-evt])
        (define ws (start-websocket t leftover #:role 'server #:config config #:protocol chosen
                                    #:stop-evt stop-evt #:now now #:read-buffer read-buffer
                                    #:send-buffer send-buffer #:queue queue-limit
                                    #:write-timeout write-timeout #:close? #f))
        (define failure (attempt box (proc ws) #f)) ; in a box: any value may be raised, also #f
        (websocket-close! ws #:code (if failure 1011 1000) #:reason (if failure "internal error" ""))
        (sync (websocket-closed-evt ws))
        (when failure (raise (unbox failure))))
      #:headers (websocket-response-headers hs #:protocol chosen #:headers headers))]))

;; ---- the pump

(define (pump ws t leftover role config stop-evt read-buffer write-timeout close? done)
  (define e (websocket-engine ws))
  (define now (websocket-now ws))
  (define in (http-transport-in t))
  (define out (http-transport-out t))
  (define buf (make-bytes (max read-buffer (bytes-length leftover))))
  (bytes-copy! buf 0 leftover)
  (define bstart 0)
  (define bend (bytes-length leftover))
  (define eof? #f)
  (define stopped? #f)
  (define write-since #f)   ; when the output last made progress, while there is output

  (define (deliver! evs)
    (for ([ev (in-list evs)])
      (when (or (ws-message? ev) (ws-closed? ev))
        (inbox-add! (websocket-inbox ws) ev))))

  (define (feed!)
    (with-engine (ws 'pump (void))
      (define-values (evs next) (ws-conn-receive! e buf bstart bend (now)))
      (set! bstart next)
      (when (= bstart bend) (set! bstart 0) (set! bend 0))
      (deliver! evs)
      (queued! ws)))

  ;; the engine keeps at most an incomplete frame header (under 14 bytes), so buf never fills
  (define (read-input!)
    (when (> bstart 0)
      (bytes-copy! buf 0 buf bstart bend)
      (set! bend (- bend bstart))
      (set! bstart 0))
    (define n (with-handlers ([exn:fail? (lambda (x) eof)]) (read-bytes-avail!* buf in bend)))
    (cond
      [(eof-object? n)
       (set! eof? #t)
       (with-engine (ws 'pump (void)) (deliver! (ws-conn-eof! e (now))))]
      [(and (exact-integer? n) (> n 0))
       (set! bend (+ bend n))
       (feed!)]
      [else (void)]))

  (define (timeout!)
    (with-engine (ws 'pump (void))
      (deliver! (ws-conn-timeout! e (now)))
      (queued! ws)))

  (define (wrote! k)
    (with-engine (ws 'pump (void))
      (define pos (+ (websocket-writing-pos ws) k))
      (cond
        [(= pos (bytes-length (websocket-writing ws)))
         (set-websocket-writing! ws #f)
         (set-websocket-writing-pos! ws 0)]
        [else (set-websocket-writing-pos! ws pos)])
      (when (<= (buffered ws) (websocket-send-buffer ws))
        (semaphore-post (websocket-drained ws))))
    (set! write-since (now)))

  (define (run)
    (when (< bstart bend) (feed!))
    (let loop ()
      (define-values (state output deadline room?)
        (with-engine (ws 'pump (values 'broken #f #f #f))
          (unless (or (websocket-writing ws) (zero? (ws-conn-output-length e)))
            (set-websocket-writing! ws (ws-conn-take-output! e))
            (set-websocket-writing-pos! ws 0))
          (values (ws-conn-state e) (websocket-writing ws) (ws-conn-next-deadline e (now))
                  (inbox-room? (websocket-inbox ws)))))
      (if output
          (unless write-since (set! write-since (now)))
          (set! write-since #f))
      (cond
        [(eq? state 'broken) 'abandon]
        [(and (eq? state 'closed) (not output)) (if (ws-closed-clean? (websocket-closed ws)) 'clean 'unclean)]
        [(and output (>= (- (now) write-since) (* 1000 write-timeout)))
         (end-inbox! ws (format "the peer read nothing for ~a s" write-timeout))
         'abandon]
        [else
         (define r
           (with-handlers ([exn:fail? (lambda (x) 'io-error)])
             (sync
              (if (and room? (not eof?) (not (eq? state 'closed))) (wrap-evt in (lambda (_) (read-input!))) never-evt)
              (if output
                  (choice-evt
                   (wrap-evt (write-bytes-avail-evt output out (websocket-writing-pos ws) (bytes-length output))
                             (lambda (k) (when (exact-positive-integer? k) (wrote! k))))
                   (alarm-evt (+ (current-inexact-milliseconds) (max 0 (- (+ write-since (* 1000 write-timeout)) (now))))))
                  never-evt)
              (if deadline
                  (wrap-evt (alarm-evt (+ (current-inexact-milliseconds) (max 0 (- deadline (now))))) (lambda (_) (timeout!)))
                  never-evt)
              (websocket-kick ws)
              (users-evt (websocket-users ws))
              (if stopped?
                  never-evt
                  (wrap-evt stop-evt (lambda (_)
                                       (set! stopped? #t)
                                       (websocket-close! ws #:code 1001 #:reason "going away")))))))
         (cond
           [(eq? r 'io-error) (end-inbox! ws "the connection failed") 'abandon]
           [else (loop)])])))

  (dynamic-wind
   void
   (lambda ()
     (case (run)
       [(clean unclean)
        (when close?
          ;; a client waits for the server to close TCP first (§7.1.1)
          (when (and (eq? role 'client) (not eof?))
            (wait-eof in (ws-config-close-timeout config)))
          ((http-transport-close t)))]
       ;; also when the transport is not the pump's to close: the peer takes nothing more, and the
       ;; owner's close would wait for it again
       [else ((http-transport-abandon t))]))
   (lambda ()
     (end-inbox! ws "the connection ended")
     (semaphore-post (websocket-drained ws))
     (semaphore-post done))))

;; read and drop input until its end, for at most seconds
(define (wait-eof in seconds)
  (define scratch (make-bytes 4096))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 seconds)))
  (let loop ()
    (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
    (when (and (> left 0) (sync/timeout left in))
      (define n (with-handlers ([exn:fail? (lambda (x) eof)]) (read-bytes-avail!* scratch in)))
      (unless (eof-object? n) (loop)))))

;; ---- sending

;; under the lock: bytes queued and not written
(define (buffered ws)
  (+ (if (websocket-writing ws) (- (bytes-length (websocket-writing ws)) (websocket-writing-pos ws)) 0)
     (ws-conn-output-length (websocket-engine ws))))

;; under the lock, after the engine queued output
(define (queued! ws)
  (when (> (buffered ws) (websocket-send-buffer ws))
    (let loop () (when (semaphore-try-wait? (websocket-drained ws)) (loop))))
  (semaphore-post (websocket-kick ws)))

(define (open? ws)
  (and (not (websocket-closed ws))
       (eq? (ws-conn-state (websocket-engine ws)) 'open)
       (not (sync/timeout 0 (websocket-done ws)))))

;; A break that is pending is raised here, when breaks are enabled. A thread that does nothing but send
;; has them disabled most of the time, and would otherwise go on for long after a break.
(define (take-break) (when (break-enabled) (parameterize-break #t (void))))

;; data: a string (text) or bytes (binary, or text with #:type 'text). #f when not open.
(define (websocket-send! ws data #:type [type (if (string? data) 'text 'binary)] #:fin? [fin? #t])
  (unless (websocket? ws) (raise-argument-error 'websocket-send! "websocket?" ws))
  (take-break)
  (sync (semaphore-peek-evt (websocket-drained ws)) (websocket-done ws))
  (with-engine (ws 'send #f)
    (cond
      [(open? ws)
       (ws-conn-send! (websocket-engine ws) type data #:fin? fin?)
       (queued! ws)
       #t]
      [else #f])))

(define (websocket-ping! ws [data #""])
  (take-break)
  (with-engine (ws 'ping (void))
    (when (open? ws)
      (ws-conn-ping! (websocket-engine ws) data)
      (queued! ws))))

;; Start the closing handshake; websocket-closed-evt is ready when it is over.
(define (websocket-close! ws #:code [code 1000] #:reason [reason ""])
  (with-engine (ws 'close (void))
    (ws-conn-close! (websocket-engine ws) ((websocket-now ws)) #:code code #:reason reason)
    (queued! ws)))

;; ---- receiving

;; ready with the next ws-message, or with the ws-closed once the messages before it are taken (it
;; stays ready)
(define (websocket-receive-evt ws)
  (choice-evt
   (websocket-inbox ws)
   ;; a pump killed by its custodian delivers nothing more, not even the end
   (replace-evt (websocket-done ws) (lambda (_) (shut-down! ws) never-evt))))

(define (shut-down! ws) (end-inbox! ws "the connection was shut down"))

(define (websocket-receive ws) (sync (websocket-receive-evt ws)))

;; ready with the ws-closed when the pump has ended
(define (websocket-closed-evt ws)
  (wrap-evt (websocket-done ws) (lambda (_) (shut-down! ws) (websocket-closed ws))))

(define (websocket-buffered-amount ws) (with-engine (ws 'read-only 0) (buffered ws)))
(define (websocket-state ws)
  (with-engine (ws 'read-only 'closed)
    (if (websocket-closed ws) 'closed (ws-conn-state (websocket-engine ws)))))
