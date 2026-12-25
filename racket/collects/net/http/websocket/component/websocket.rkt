#lang racket/base
;; A WebSocket connection over an http-transport: the ws engine (ws/util/conn.rkt) run by one pump
;; thread that owns the transport's I/O. Any thread may send, close or receive.
;;
;; A thread killed while it holds the lock of the connection (see with-lock) does not leave it taken.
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
;; memory. It returns #f when the connection is closing or closed (the message is not sent).
;;
;; websocket-upgrade turns a handshake request into the handler result for the server: an
;; http-upgrade whose procedure runs (proc ws) in the connection's thread, or the http-response for a
;; failed handshake. When proc returns the connection is closed with 1000 (1011 when it raises or escapes) and
;; the server closes TCP after the closing handshake (RFC 6455 §7.1.1). When the server stops, open
;; WebSockets are closed with 1001.

(require racket/random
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

(struct websocket (engine lock protocol now send-buffer queue-limit
                          kick                        ; posted when there is new output or room in the queue
                          inbox                       ; counting semaphore: one per item in items
                          ;; ws-message ..., then the ws-closed last: items, then added, newest first
                          [items #:mutable]
                          [added #:mutable]
                          [item-count #:mutable]
                          [writing #:mutable]         ; bytes being written, or #f
                          [writing-pos #:mutable]
                          drained                     ; posted while the queued output is at most send-buffer
                          [closed #:mutable]          ; #f, or the ws-closed
                          [done #:mutable]            ; an event ready when the pump has ended
                          [broken? #:mutable])        ; a thread was killed while it changed the state
  #:sealed)

;; The lock survives the death of its holder (a thread that the application kills, or whose custodian
;; it shuts down, while it sends or receives). One that may have changed the state halfway breaks the
;; connection: it ends as one whose I/O failed (1006). with-lock/read is for those that change nothing.
(define-syntax-rule (with-lock ws body ...)
  (call-with-kill-safe-lock (websocket-lock ws) #t (lambda (changing?) (taken-over! ws changing?))
                            (lambda () body ...)))
(define-syntax-rule (with-lock/read ws body ...)
  (call-with-kill-safe-lock (websocket-lock ws) #f (lambda (changing?) (taken-over! ws changing?))
                            (lambda () body ...)))

;; under the lock
(define (taken-over! ws changing?)
  (when (and changing? (not (websocket-broken? ws)))
    (set-websocket-broken?! ws #t)
    (unless (websocket-closed ws)
      (deliver! ws (list (ws-closed 1006 "a thread was killed while it used the connection" #f))))
    (semaphore-post (websocket-kick ws))))

;; under the lock: messages and the ws-closed for the receive queue
(define (deliver! ws evs)
  (for ([ev (in-list evs)])
    (when (or (ws-message? ev) (ws-closed? ev))
      (when (ws-closed? ev) (set-websocket-closed! ws ev))
      (set-websocket-added! ws (cons ev (websocket-added ws)))
      (set-websocket-item-count! ws (add1 (websocket-item-count ws)))
      (semaphore-post (websocket-inbox ws)))))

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
  (define ws (websocket e (make-kill-safe-lock) protocol now send-buffer queue-limit
                        (make-semaphore 0) (make-semaphore 0) '() '() 0 #f 0 (make-semaphore 1) #f #f #f))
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

  (define (feed!)
    (with-lock ws
      (define-values (evs next) (ws-conn-receive! e buf bstart bend (now)))
      (set! bstart next)
      (when (= bstart bend) (set! bstart 0) (set! bend 0))
      (deliver! ws evs)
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
       (with-lock ws (deliver! ws (ws-conn-eof! e (now))))]
      [(and (exact-integer? n) (> n 0))
       (set! bend (+ bend n))
       (feed!)]
      [else (void)]))

  (define (timeout!)
    (with-lock ws
      (deliver! ws (ws-conn-timeout! e (now)))
      (queued! ws)))

  (define (wrote! k)
    (with-lock ws
      (define pos (+ (websocket-writing-pos ws) k))
      (cond
        [(= pos (bytes-length (websocket-writing ws)))
         (set-websocket-writing! ws #f)
         (set-websocket-writing-pos! ws 0)]
        [else (set-websocket-writing-pos! ws pos)])
      (when (<= (buffered ws) (websocket-send-buffer ws))
        (semaphore-post (websocket-drained ws))))
    (set! write-since (now)))

  (define (fail-io! message)
    (with-lock ws
      (unless (websocket-closed ws)
        (deliver! ws (list (ws-closed 1006 message #f))))))

  (define (run)
    (when (< bstart bend) (feed!))
    (let loop ()
      (define-values (state output deadline room?)
        (with-lock ws
          (unless (or (websocket-writing ws) (zero? (ws-conn-output-length e)))
            (set-websocket-writing! ws (ws-conn-take-output! e))
            (set-websocket-writing-pos! ws 0))
          (values (ws-conn-state e) (websocket-writing ws) (ws-conn-next-deadline e (now))
                  (< (websocket-item-count ws) (websocket-queue-limit ws)))))
      (if output
          (unless write-since (set! write-since (now)))
          (set! write-since #f))
      (cond
        ;; the engine may be halfway through a change
        [(websocket-broken? ws) 'abandon]
        [(and (eq? state 'closed) (not output)) (if (ws-closed-clean? (websocket-closed ws)) 'clean 'unclean)]
        [(and output (>= (- (now) write-since) (* 1000 write-timeout)))
         (fail-io! (format "the peer read nothing for ~a s" write-timeout))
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
              (if stopped?
                  never-evt
                  (wrap-evt stop-evt (lambda (_)
                                       (set! stopped? #t)
                                       (websocket-close! ws #:code 1001 #:reason "going away")))))))
         (cond
           [(eq? r 'io-error) (fail-io! "the connection failed") 'abandon]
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
     (fail-io! "the connection ended")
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

;; data: a string (text) or bytes (binary, or text with #:type 'text). #f when not open.
(define (websocket-send! ws data #:type [type (if (string? data) 'text 'binary)] #:fin? [fin? #t])
  (unless (websocket? ws) (raise-argument-error 'websocket-send! "websocket?" ws))
  (sync (semaphore-peek-evt (websocket-drained ws)) (websocket-done ws))
  (with-lock ws
    (cond
      [(open? ws)
       (ws-conn-send! (websocket-engine ws) type data #:fin? fin?)
       (queued! ws)
       #t]
      [else #f])))

(define (websocket-ping! ws [data #""])
  (with-lock ws
    (when (open? ws)
      (ws-conn-ping! (websocket-engine ws) data)
      (queued! ws))))

;; Start the closing handshake; websocket-closed-evt is ready when it is over.
(define (websocket-close! ws #:code [code 1000] #:reason [reason ""])
  (with-lock ws
    (ws-conn-close! (websocket-engine ws) ((websocket-now ws)) #:code code #:reason reason)
    (queued! ws)))

;; ---- receiving

;; ready with the next ws-message, or with the ws-closed once the messages before it are taken (it
;; stays ready)
(define (websocket-receive-evt ws)
  (choice-evt
   (handle-evt (websocket-inbox ws)
               (lambda (_)
                 (with-lock ws
                   (when (null? (websocket-items ws))
                     (set-websocket-items! ws (reverse (websocket-added ws)))
                     (set-websocket-added! ws '()))
                   (define item (car (websocket-items ws)))
                   (cond
                     [(ws-closed? item) (semaphore-post (websocket-inbox ws))]
                     [else
                      (when (= (websocket-item-count ws) (websocket-queue-limit ws))
                        (semaphore-post (websocket-kick ws)))
                      (set-websocket-items! ws (cdr (websocket-items ws)))
                      (set-websocket-item-count! ws (sub1 (websocket-item-count ws)))])
                   item)))
   ;; a pump killed by its custodian delivers nothing more; a pump that ended put the ws-closed in
   ;; the queue, after the messages
   (replace-evt (websocket-done ws)
                (lambda (_)
                  (if (websocket-closed ws)
                      never-evt
                      (wrap-evt always-evt (lambda (_) (ws-closed 1006 "the connection was shut down" #f))))))))

(define (websocket-receive ws) (sync (websocket-receive-evt ws)))

;; ready with the ws-closed when the pump has ended
(define (websocket-closed-evt ws)
  (wrap-evt (websocket-done ws)
            (lambda (_) (or (websocket-closed ws) (ws-closed 1006 "the connection was shut down" #f)))))

(define (websocket-buffered-amount ws) (with-lock/read ws (buffered ws)))
(define (websocket-state ws) (with-lock/read ws (if (websocket-closed ws) 'closed (ws-conn-state (websocket-engine ws)))))
