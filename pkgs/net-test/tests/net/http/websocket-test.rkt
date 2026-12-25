#lang racket/base
;; The websocket component: over pipes (both ends, or a raw peer that writes and reads frames by
;; hand), and through net/http-server over TCP (handshake, leftover bytes, subprotocol, handler end,
;; server stop). Every blocking wait has a deadline, so a failure does not hang the run.
(require rackunit
         racket/port
         racket/tcp
         net/base64
         net/http-server
         net/http/transport/util/interface
         net/http/ws/util/frame
         net/http/ws/util/handshake
         net/http/websocket/component/websocket)

(define-syntax-rule (test-case* name body ...)
  (test-case name
    (when (getenv "PLT_HTTP_TEST_TRACE") (eprintf "~a\n" name))
    body ...))

;; ---- helpers

;; ended: a box set to 'close or 'abandon by the first of them called
(define (pipe-transport in out [ended (box #f)])
  (define ((end how)) (unless (unbox ended) (set-box! ended how)) (close-output-port out) (close-input-port in))
  (http-transport in out (end 'close) (end 'abandon) #f #f #f #f))

;; two transports joined by pipes; limit: bytes each pipe holds (#f: no limit); ended: for the first
(define (pipe-pair [limit #f] #:ended [ended (box #f)])
  (define-values (a-in b-out) (make-pipe limit))
  (define-values (b-in a-out) (make-pipe limit))
  (values (pipe-transport a-in a-out ended) (pipe-transport b-in b-out)))

(define (cfg #:ping [ping 30] #:idle [idle 90] #:close [close 5] #:fragment [fragment #f] #:max-message [mm (* 16 1024 1024)])
  (make-ws-config #:ping-interval ping #:idle-timeout idle #:close-timeout close #:fragment-size fragment #:max-message mm))

(define (recv ws [seconds 5])
  (or (sync/timeout seconds (websocket-receive-evt ws)) 'timeout))

(define (closed ws [seconds 5])
  (or (sync/timeout seconds (websocket-closed-evt ws)) 'timeout))

(define (mask-key) #"\1\2\3\4")

;; a frame as a client sends it
(define (client-frame opcode bs #:fin? [fin? #t]) (ws-frame->bytes fin? opcode bs #:mask #"\x11\x22\x33\x44"))

;; the next frame on in: (list opcode payload), or 'timeout / 'eof
(define (read-frame in [seconds 5])
  (define deadline (+ (current-inexact-milliseconds) (* 1000 seconds)))
  (let loop ([acc #""])
    (define-values (h size) (ws-parse-frame-header acc))
    (cond
      [(and h (>= (bytes-length acc) (+ size (ws-frame-header-length h))))
       (define payload (subbytes acc size (+ size (ws-frame-header-length h))))
       ;; give back what follows the frame (tests read one frame at a time, so there is none)
       (list (ws-frame-header-opcode h) payload)]
      [else
       (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
       (cond
         [(or (<= left 0) (not (sync/timeout left in))) 'timeout]
         [else
          (define b (read-bytes 1 in))
          (if (eof-object? b) 'eof (loop (bytes-append acc b)))])])))

(define (close-code payload) (and (>= (bytes-length payload) 2) (integer-bytes->integer payload #f #t 0 2)))

(define (echo-loop ws)
  (let loop ()
    (define m (recv ws 10))
    (when (ws-message? m)
      (websocket-send! ws (ws-message-data m) #:type (ws-message-type m))
      (loop))))

;; ---- over pipes

(test-case* "pipes: text, binary, a 300 KB message and a fragmented one are echoed"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st #:role 'server))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (thread (lambda () (echo-loop s)))
  (check-true (websocket-send! c "héllo"))
  (check-equal? (recv c) (ws-message 'text "héllo"))
  (check-true (websocket-send! c #"\0\1\2"))
  (check-equal? (recv c) (ws-message 'binary #"\0\1\2"))
  (define big (make-bytes 300000 7))
  (websocket-send! c big)
  (check-equal? (recv c) (ws-message 'binary big))
  (websocket-send! c "ab" #:fin? #f)
  (websocket-send! c "cd" #:fin? #f)
  (websocket-send! c "e")
  (check-equal? (recv c) (ws-message 'text "abcde"))
  (websocket-close! c)
  (check-equal? (closed c) (ws-closed 1000 "" #t))
  (check-equal? (closed s) (ws-closed 1000 "" #t)))

(test-case* "pipes: many small sends keep their order"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (for ([i 2000]) (websocket-send! c (number->string i)))
  (check-equal? (for/list ([i 2000]) (ws-message-data (recv s))) (for/list ([i 2000]) (number->string i)))
  (websocket-close! s #:code 4000 #:reason "done")
  (check-equal? (recv c) (ws-closed 4000 "done" #t))
  ;; the side that started the closing handshake reports the peer's answer, which has no reason
  (check-equal? (closed s) (ws-closed 4000 "" #t)))

(test-case* "pipes: the closing state; sends after a close return #f; ws-closed stays"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (websocket-send! c "before")
  (websocket-close! c #:code 1001)
  (check-equal? (websocket-send! c "after") #f)
  (check-equal? (recv s) (ws-message 'text "before"))
  (check-equal? (recv s) (ws-closed 1001 "" #t))
  (check-equal? (recv s) (ws-closed 1001 "" #t))
  (check-equal? (closed c) (ws-closed 1001 "" #t))
  (check-equal? (websocket-state c) 'closed)
  (check-equal? (websocket-send! s "late") #f)
  (check-equal? (websocket-ping! s) (void)))

;; (f) in a thread, or 'timeout after 5 s: a lock left taken makes it wait forever
(define (within f)
  (define ch (make-channel))
  (define t (thread (lambda () (channel-put ch (f)))))
  (or (sync/timeout 5 ch) (begin (kill-thread t) 'timeout)))

(define (kill-often n f)
  (for ([_ n])
    (define t (thread (lambda () (let loop () (f) (loop)))))
    (sync/timeout (/ (random 2000) 1e6) never-evt)
    (kill-thread t)))

(test-case* "pipes: threads killed while they read the state leave the connection as it was"
  (random-seed 7)
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st #:role 'server))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (kill-often 150 (lambda () (websocket-buffered-amount s)))
  (kill-often 150 (lambda () (websocket-state s)))
  (check-eq? (within (lambda () (websocket-state s))) 'open)
  (check-true (websocket-send! c "hi"))
  (define m (recv s))
  (check-equal? (and (ws-message? m) (ws-message-data m)) "hi")
  (check-eq? (within (lambda () (websocket-send! s "back"))) #t)
  (define m2 (recv c))
  (check-equal? (and (ws-message? m2) (ws-message-data m2)) "back")
  (websocket-close! c)
  (check-true (ws-closed? (closed s)))
  (check-true (ws-closed? (closed c))))

;; a sender killed inside the lock may leave the engine halfway: the connection then ends (1006); it
;; never stays open with its lock taken
(test-case* "pipes: threads killed while they send: the connection still ends"
  (random-seed 7)
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st #:role 'server))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (define drain (thread (lambda () (let loop () (when (ws-message? (recv c 10)) (loop))))))
  (kill-often 50 (lambda () (websocket-send! s "data")))
  (websocket-close! c)
  (define end (closed s))
  (check-true (ws-closed? end) (format "~s" end))
  (check-true (ws-closed? (closed c)))
  (check-not-false (sync/timeout 5 drain))
  (check-eq? (within (lambda () (websocket-state s))) 'closed))

(test-case* "pipes: leftover bytes are the first input"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st (bytes-append (client-frame ws-opcode-text #"left") (client-frame ws-opcode-text #"over"))))
  (check-equal? (recv s) (ws-message 'text "left"))
  (check-equal? (recv s) (ws-message 'text "over")))

(test-case* "raw peer: an unmasked frame fails the connection with 1002"
  (define-values (st pt) (pipe-pair))
  (define s (start-websocket st))
  (write-bytes (ws-frame->bytes #t ws-opcode-text #"x") (http-transport-out pt))
  (define f (read-frame (http-transport-in pt)))
  (check-equal? (car f) ws-opcode-close)
  (check-equal? (close-code (cadr f)) 1002)
  (check-equal? (ws-closed-code (recv s)) 1002)
  (check-false (ws-closed-clean? (closed s))))

(test-case* "raw peer: a peer that never answers pings is dropped after idle-timeout"
  (define-values (st pt) (pipe-pair))
  (define t0 (current-inexact-milliseconds))
  (define s (start-websocket st #:config (cfg #:ping 0.1 #:idle 0.45)))
  (define pings (for/list ([i 3]) (read-frame (http-transport-in pt) 2)))
  (check-equal? (map car pings) (list ws-opcode-ping ws-opcode-ping ws-opcode-ping))
  (define r (closed s 3))
  (check-equal? (ws-closed-code r) 1006)
  (check-false (ws-closed-clean? r))
  (check-true (>= (- (current-inexact-milliseconds) t0) 400)))

(test-case* "pipes: a peer that answers pings stays past idle-timeout"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st #:config (cfg #:ping 0.1 #:idle 0.3)))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (check-false (sync/timeout 0.8 (websocket-closed-evt s)))
  (check-equal? (websocket-state s) 'open))

(test-case* "raw peer: no Close in answer within close-timeout gives 1006"
  (define-values (st pt) (pipe-pair))
  (define s (start-websocket st #:config (cfg #:close 0.2)))
  (websocket-close! s #:code 1000)
  (check-equal? (car (read-frame (http-transport-in pt))) ws-opcode-close)
  (define r (closed s 3))
  (check-equal? (ws-closed-code r) 1006)
  (check-false (ws-closed-clean? r)))

(test-case* "raw peer: the input ending without a Close gives 1006"
  (define-values (st pt) (pipe-pair))
  (define s (start-websocket st))
  (close-output-port (http-transport-out pt))
  (check-equal? (recv s) (ws-closed 1006 "the connection ended without a Close" #f)))

(test-case* "limited pipes: send waits while more than send-buffer is queued"
  (define-values (st pt) (pipe-pair 4096))
  (define s (start-websocket st #:send-buffer 10000))
  (define sent 0)
  (define sender (thread (lambda () (for ([i 6]) (websocket-send! s (make-bytes 8000 65)) (set! sent (add1 sent))))))
  (check-false (sync/timeout 0.5 sender))
  (check-true (<= 1 sent 3))
  (check-true (> (websocket-buffered-amount s) 10000))
  ;; the peer reads; the sender finishes
  (define reader (thread (lambda () (for ([i 6]) (read-frame (http-transport-in pt))))))
  (check-not-false (sync/timeout 5 sender))
  (check-not-false (sync/timeout 5 reader))
  (check-equal? sent 6))

(test-case* "limited pipes: a peer that reads nothing is abandoned after write-timeout"
  (define ended (box #f))
  (define-values (st pt) (pipe-pair 4096 #:ended ended))
  (define s (start-websocket st #:write-timeout 0.3))
  (websocket-send! s (make-bytes 100000 66))
  (define r (closed s 3))
  (check-equal? (ws-closed-code r) 1006)
  (check-regexp-match #rx"read nothing" (ws-closed-reason r))
  (check-equal? (unbox ended) 'abandon))

(test-case* "raw peer: after a clean close the server closes the transport, not abandons it"
  (define ended (box #f))
  (define-values (st pt) (pipe-pair #:ended ended))
  (define s (start-websocket st))
  (write-bytes (client-frame ws-opcode-close (ws-close-payload 1000)) (http-transport-out pt))
  (check-equal? (closed s) (ws-closed 1000 "" #t))
  (check-equal? (unbox ended) 'close))

(test-case* "raw peer: a client keeps TCP open after the closing handshake until the server closes it"
  (define ended (box #f))
  (define-values (ct pt) (pipe-pair #:ended ended))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (websocket-close! c #:code 1000)
  (check-equal? (car (read-frame (http-transport-in pt))) ws-opcode-close)
  (write-bytes (ws-frame->bytes #t ws-opcode-close (ws-close-payload 1000)) (http-transport-out pt))
  (check-equal? (read-frame (http-transport-in pt) 0.3) 'timeout)
  (check-false (unbox ended))
  (close-output-port (http-transport-out pt))
  (check-equal? (read-frame (http-transport-in pt)) 'eof)
  (check-equal? (closed c) (ws-closed 1000 "" #t))
  (check-equal? (unbox ended) 'close))

(test-case* "limited pipes: a full receive queue stops reading; taking resumes it"
  (define-values (st ct) (pipe-pair 4096))
  (define s (start-websocket st #:queue 2))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (for ([i 50]) (websocket-send! c (make-bytes 1000 i)))
  (sync/timeout 0.3 never-evt)
  (check-true (> (websocket-buffered-amount c) 20000))
  (check-equal? (for/list ([i 50]) (ws-message-data (recv s))) (for/list ([i 50]) (make-bytes 1000 i)))
  (check-equal? (websocket-buffered-amount c) 0))

(test-case* "raw peer: many messages waiting, each at the same cost, in order"
  ;; memory allocated for n messages that are all in the queue
  (define (allocated n)
    (define-values (sin cout) (make-pipe))
    (define-values (cin sout) (make-pipe))
    (write-bytes (apply bytes-append (for/list ([i n]) (client-frame 2 (integer->integer-bytes i 2 #f)))) cout)
    (define before (current-memory-use 'cumulative))
    (define s (start-websocket (pipe-transport sin sout) #:queue n))
    (sync/timeout 0.2 never-evt)
    (check-equal? (for/list ([i n]) (integer-bytes->integer (ws-message-data (recv s)) #f)) (for/list ([i n]) i))
    (websocket-close! s)
    (close-output-port cout)
    (closed s)
    (- (current-memory-use 'cumulative) before))
  (allocated 100)
  (define small (allocated 1500))
  (define large (allocated 6000))
  (check-true (< large (* 8 small)) (format "~a and ~a bytes" small large)))

(test-case* "custodian: a pump shut down with its custodian ends receive and closed waits"
  (define-values (st ct) (pipe-pair))
  (define cust (make-custodian))
  (define s (parameterize ([current-custodian cust]) (start-websocket st)))
  (custodian-shutdown-all cust)
  (check-equal? (ws-closed-code (recv s)) 1006)
  (check-equal? (ws-closed-code (closed s)) 1006)
  (check-false (websocket-send! s "x")))

(test-case* "custodian: what a pump received before it was shut down is still taken, then the end"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st))
  (define cust (make-custodian))
  (define c (parameterize ([current-custodian cust]) (start-websocket ct #:role 'client #:mask-key mask-key)))
  (for ([i 20]) (websocket-send! s (number->string i)))
  (sleep 0.3)
  (custodian-shutdown-all cust)
  (for ([i 20]) (check-equal? (recv c) (ws-message 'text (number->string i))))
  (check-equal? (ws-closed-code (recv c)) 1006)
  (check-equal? (ws-closed-code (recv c)) 1006))

;; ---- threads killed and stopped by breaks
;; The masking key is asked for in the middle of a send, with the lock held and the frame begun: a
;; procedure that waits there stops a thread at that point.

;; (values key arm! entered go): the next call of key after (arm!) posts entered and waits for go
(define (stopping-mask-key)
  (define armed? #f)
  (define entered (make-semaphore 0))
  (define go (make-semaphore 0))
  (values (lambda ()
            (when armed?
              (set! armed? #f)
              (semaphore-post entered)
              (semaphore-wait go))
            #"\1\2\3\4")
          (lambda () (set! armed? #t))
          entered go))

(test-case* "a thread killed inside a send ends its connection, and nobody waits for the lock"
  (define ended (box #f))
  (define-values (ct st) (pipe-pair #:ended ended))
  (define-values (key arm! entered go) (stopping-mask-key))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key key))
  (websocket-send! c "first")
  (check-equal? (recv s) (ws-message 'text "first"))
  (arm!)
  (define t (thread (lambda () (websocket-send! c "never"))))
  (check-not-false (sync/timeout 5 entered))
  (define waiting (thread (lambda () (websocket-send! c "after"))))
  (sleep 0.1)
  (kill-thread t)
  (check-not-false (sync/timeout 5 waiting) "a thread that waits for the lock goes on")
  (define calls (thread (lambda ()
                          (check-equal? (websocket-send! c "x") #f)
                          (check-equal? (websocket-state c) 'closed)
                          (check-equal? (websocket-buffered-amount c) 0)
                          (websocket-ping! c)
                          (websocket-close! c))))
  (check-not-false (sync/timeout 5 calls) "the operations return")
  (check-equal? (recv c) (ws-closed 1006 "a thread was killed while it used the connection" #f))
  (check-equal? (closed c) (ws-closed 1006 "a thread was killed while it used the connection" #f))
  (check-equal? (unbox ended) 'abandon)
  ;; the peer gets no part of the message
  (check-equal? (recv s) (ws-closed 1006 "the connection ended without a Close" #f)))

(test-case* "a thread killed inside a send ends its connection also when nobody uses it and the peer is idle"
  ;; no pings and no idle timeout: only the death of the sender can end the connection
  (define ended (box #f))
  (define-values (ct st) (pipe-pair #:ended ended))
  (define-values (key arm! entered go) (stopping-mask-key))
  (define s (start-websocket st #:config (cfg #:ping #f #:idle #f)))
  (define c (start-websocket ct #:role 'client #:mask-key key #:config (cfg #:ping #f #:idle #f)))
  (websocket-send! c "first")
  (check-equal? (recv s) (ws-message 'text "first"))
  (arm!)
  (define t (thread (lambda () (websocket-send! c "never"))))
  (check-not-false (sync/timeout 5 entered))
  (kill-thread t)
  (check-equal? (recv c) (ws-closed 1006 "a thread was killed while it used the connection" #f))
  (check-not-false (sync/timeout 5 (websocket-closed-evt c)))
  (check-equal? (unbox ended) 'abandon))

(test-case* "threads killed before or after they hold the lock leave the connection working"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st #:config (cfg #:ping #f #:idle #f)))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key #:config (cfg #:ping #f #:idle #f)))
  (define reader (thread (lambda () (let loop ([n 0]) (if (ws-message? (websocket-receive s)) (loop (add1 n)) n)))))
  (for ([i 300])
    (define t (thread (lambda () (let loop () (websocket-send! c "y") (loop)))))
    (sleep (if (zero? (modulo i 10)) 0.001 0))
    (kill-thread t))
  ;; a kill that fell inside a send ended the connection; otherwise it still works
  (if (eq? (websocket-state c) 'open)
      (begin (check-true (websocket-send! c "x")) (websocket-close! c) (check-not-false (sync/timeout 5 reader)))
      (check-equal? (recv c) (ws-closed 1006 "a thread was killed while it used the connection" #f))))

(test-case* "a thread killed while it only reads the state leaves the connection working"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (for ([i 200])
    (define t (thread (lambda () (let loop () (websocket-state c) (websocket-buffered-amount c) (loop)))))
    (sleep (if (zero? (modulo i 10)) 0.001 0))
    (kill-thread t))
  (check-true (websocket-send! c "x"))
  (check-equal? (recv s) (ws-message 'text "x")))

(test-case* "a break inside a send: the message goes out whole"
  (define-values (st ct) (pipe-pair))
  (define-values (key arm! entered go) (stopping-mask-key))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key key))
  (arm!)
  (define r #f)
  (define t (thread (lambda () (set! r (with-handlers ([exn:break? (lambda (e) 'break)]) (websocket-send! c "one"))))))
  (check-not-false (sync/timeout 5 entered))
  (break-thread t)
  (sleep 0.1)
  (semaphore-post go)
  (check-not-false (sync/timeout 5 t))
  (check-not-false (memq r '(break #t)))      ; the break may come after the send returned
  (check-true (websocket-send! c "two"))
  (check-equal? (recv s) (ws-message 'text "one"))
  (check-equal? (recv s) (ws-message 'text "two")))

(test-case* "a thread that does nothing but send ends soon after a break"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (define reader (thread (lambda () (let loop () (unless (ws-closed? (websocket-receive c)) (loop))))))
  (define data (make-bytes 100 65))
  (for ([send! (list (lambda () (websocket-send! s data)) (lambda () (websocket-ping! s)))] #:when #t [i 5])
    (define t (thread (lambda () (with-handlers ([exn:break? void]) (let loop () (send!) (loop))))))
    (sleep 0.01)
    (break-thread t)
    (check-not-false (sync/timeout 2 t))
    (kill-thread t))
  (websocket-close! s)
  (check-not-false (sync/timeout 5 reader)))

(test-case* "a break in a receive loses neither a message nor the end"
  (define-values (st ct) (pipe-pair))
  (define-values (key arm! entered go) (stopping-mask-key))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key key))
  (websocket-send! s "one")
  (sleep 0.2)
  ;; while another thread holds the lock
  (arm!)
  (define sender (thread (lambda () (websocket-send! c "x"))))
  (check-not-false (sync/timeout 5 entered))
  (define r #f)
  (define t (thread (lambda () (set! r (with-handlers ([exn:break? (lambda (e) #f)]) (websocket-receive c))))))
  (sleep 0.1)
  (break-thread t)
  (check-not-false (sync/timeout 5 t))
  (semaphore-post go)
  (check-equal? (or r (recv c)) (ws-message 'text "one"))
  (websocket-close! s)
  (check-equal? (recv c) (ws-closed 1000 "" #t))
  (check-equal? (recv c) (ws-closed 1000 "" #t)))

(test-case* "breaks at any time in receives: every message is taken once, in order"
  (define-values (st ct) (pipe-pair))
  (define s (start-websocket st))
  (define c (start-websocket ct #:role 'client #:mask-key mask-key))
  (define n 3000)
  (define sender (thread (lambda () (for ([i n]) (websocket-send! s (number->string i))))))
  (define got '())
  (let loop ()
    (define t
      (thread (lambda ()
                (with-handlers ([exn:break? void])
                  (parameterize-break #f
                    (let receive ()
                      ;; either the break or the message
                      (define m (sync/enable-break (websocket-receive-evt c)))
                      (set! got (cons m got))
                      (unless (= (length got) n) (receive))))))))
    (sleep 0.002)
    (break-thread t)
    (check-not-false (sync/timeout 5 t))
    (when (< (length got) n) (loop)))
  (check-equal? (map ws-message-data (reverse got)) (for/list ([i n]) (number->string i))))

;; ---- through net/http-server over TCP

;; connect, send the handshake (and extra bytes in the same write); (values status-line headers in out)
(define (handshake port path #:protocols [protocols '()] #:extra [extra #""] #:headers [headers #f])
  (define-values (in out) (tcp-connect "127.0.0.1" port))
  (define hs (or headers (websocket-request-headers #"0123456789abcdef" #:protocols protocols)))
  (write-bytes (bytes-append (string->bytes/utf-8 (format "GET ~a HTTP/1.1\r\nHost: localhost\r\n" path))
                             (apply bytes-append (for/list ([h hs]) (bytes-append (car h) #": " (cdr h) #"\r\n")))
                             #"\r\n" extra)
               out)
  (flush-output out)
  (define head (let loop ([acc #""])
                 (if (regexp-match? #rx#"\r\n\r\n$" acc)
                     acc
                     (let ([b (and (sync/timeout 5 in) (read-bytes 1 in))])
                       (if (bytes? b) (loop (bytes-append acc b)) acc)))))
  (define lines (regexp-split #rx#"\r\n" head))
  (values (car lines)
          (for/list ([l (cdr lines)] #:when (regexp-match? #rx#":" l))
            (define m (regexp-match #rx#"^([^:]*): *(.*)$" l))
            (cons (string->symbol (string-downcase (bytes->string/utf-8 (cadr m)))) (caddr m)))
          in out))

(define (client-over in out)
  (start-websocket (http-transport in out
                                   (lambda () (close-output-port out) (close-input-port in))
                                   (lambda () (close-output-port out) (close-input-port in))
                                   #f #f #f #f)
                   #:role 'client #:mask-key mask-key))

;; (with-serve proc http-serve-keyword ...)
(define with-serve
  (make-keyword-procedure
   (lambda (kws vals proc)
     (define kvs (sort (cons (cons '#:host "127.0.0.1") (map cons kws vals)) keyword<? #:key car))
     (define srv (keyword-apply http-serve (map car kvs) (map cdr kvs) '()))
     (dynamic-wind void (lambda () (proc srv (http-server-port srv))) (lambda () (http-server-stop! srv #:grace 1))))))

(test-case* "http-serve: handshake, echo, Close from the client, the server closes TCP"
  (with-serve
   (lambda (srv port)
     (define-values (status headers in out) (handshake port "/echo"))
     (check-equal? status #"HTTP/1.1 101 Switching Protocols")
     (check-equal? (cdr (assq 'sec-websocket-accept headers)) (websocket-accept-value (base64-encode #"0123456789abcdef" #"")))
     (check-false (assq 'sec-websocket-protocol headers))
     (define c (client-over in out))
     (websocket-send! c "over tcp")
     (check-equal? (recv c) (ws-message 'text "over tcp"))
     (websocket-close! c #:code 1000 #:reason "bye")
     (check-equal? (closed c) (ws-closed 1000 "" #t)))
   #:websocket (list (cons "/echo" (lambda (req ws) (echo-loop ws))))))

(test-case* "http-serve: a frame in the same write as the handshake is the first message"
  (with-serve
   (lambda (srv port)
     (define-values (status headers in out) (handshake port "/echo" #:extra (client-frame ws-opcode-text #"early")))
     (check-equal? status #"HTTP/1.1 101 Switching Protocols")
     (define c (client-over in out))
     (check-equal? (recv c) (ws-message 'text "early")))
   #:websocket (list (cons "/echo" (lambda (req ws) (echo-loop ws))))))

(test-case* "http-serve: other paths go to the handler; a plain GET on a WebSocket path gets 426"
  (with-serve
   (lambda (srv port)
     (define-values (s1 h1 i1 o1) (handshake port "/elsewhere"))
     (check-equal? s1 #"HTTP/1.1 200 OK")
     (define-values (s2 h2 i2 o2) (handshake port "/echo" #:headers '()))
     (check-equal? s2 #"HTTP/1.1 426 Upgrade Required")
     (check-equal? (cdr (assq 'upgrade h2)) #"websocket")
     (define-values (s3 h3 i3 o3) (handshake port "/echo" #:headers '((#"Upgrade" . #"websocket") (#"Connection" . #"Upgrade")
                                                                       (#"Sec-WebSocket-Version" . #"8")
                                                                       (#"Sec-WebSocket-Key" . #"MDEyMzQ1Njc4OWFiY2RlZg=="))))
     (check-equal? s3 #"HTTP/1.1 426 Upgrade Required")
     (check-equal? (cdr (assq 'sec-websocket-version h3)) #"13"))
   #:handler (lambda (req) (http-response 200 '() "plain"))
   #:websocket (list (cons "/echo" (lambda (req ws) (echo-loop ws))))))

(test-case* "websocket-upgrade in a handler: subprotocol chosen from the offer, extra 101 fields"
  (with-serve
   (lambda (srv port)
     (define-values (status headers in out) (handshake port "/p" #:protocols '(#"v1.chat" #"v2.chat")))
     (check-equal? status #"HTTP/1.1 101 Switching Protocols")
     (check-equal? (cdr (assq 'sec-websocket-protocol headers)) #"v2.chat")
     (check-equal? (cdr (assq 'x-room headers)) #"7")
     (define c (client-over in out))
     (check-equal? (recv c) (ws-message 'text "v2.chat")))
   #:handler (lambda (req)
               (websocket-upgrade req
                                  (lambda (ws) (websocket-send! ws (bytes->string/utf-8 (websocket-protocol ws))) (recv ws))
                                  #:protocol (lambda (offered) (and (member #"v2.chat" offered) #"v2.chat"))
                                  #:headers '((#"X-Room" . #"7"))))))

(test-case* "http-serve: a procedure that returns closes with 1000, one that raises or escapes with 1011"
  (define logged '())
  (with-serve
   (lambda (srv port)
     (define-values (s1 h1 i1 o1) (handshake port "/return"))
     (check-equal? (recv (client-over i1 o1)) (ws-closed 1000 "" #t))
     (for ([path '("/raise" "/escape" "/raise-false")])
       (define-values (s2 h2 i2 o2) (handshake port path))
       (check-equal? (recv (client-over i2 o2)) (ws-closed 1011 "internal error" #t)))
     ;; what the connection's thread logs after the closing handshake
     (define end (+ (current-inexact-milliseconds) 5000))
     (let wait () (unless (or (= 3 (length logged)) (> (current-inexact-milliseconds) end)) (sync/timeout 0.01 never-evt) (wait)))
     (check-equal? (length (filter (lambda (m) (regexp-match? #rx"raised #f" m)) logged)) 1))
   #:log (lambda (level message e) (set! logged (cons message logged)))
   #:websocket (list (cons "/raise-false" (lambda (req ws) (raise #f)))
                     (cons "/return" (lambda (req ws) (void)))
                     (cons "/raise" (lambda (req ws) (error "handler failed")))
                     (cons "/escape" (lambda (req ws) ((error-escape-handler)))))))

(test-case* "http-serve: stopping the server closes open WebSockets with 1001"
  (define srv (http-serve #:host "127.0.0.1" #:websocket (list (cons "/echo" (lambda (req ws) (echo-loop ws))))))
  (define-values (status headers in out) (handshake (http-server-port srv) "/echo"))
  (define c (client-over in out))
  (websocket-send! c "x")
  (check-equal? (recv c) (ws-message 'text "x"))
  (define stopper (thread (lambda () (http-server-stop! srv #:grace 3))))
  (check-equal? (recv c) (ws-closed 1001 "going away" #t))
  (check-not-false (sync/timeout 5 stopper)))

(test-case* "net/http-server does not load openssl for a plaintext server"
  (define ns (make-base-namespace))
  (parameterize ([current-namespace ns])
    (dynamic-require 'net/http-server #f)
    (check-false (module-declared? 'openssl/rkttls #f))))
