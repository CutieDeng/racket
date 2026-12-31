#lang racket/base
;; TLS listener over the rkttls engine API (openssl/rkttls, contract C2): TCP accept, then the server
;; handshake in the connection's own thread; afterwards TLS records are made and taken by the thread
;; that uses the connection's ports, with no thread or pipe of its own. The port API of
;; openssl/rkttls moves every record through a reader, a writer and a sender thread; here the
;; connection's thread does the TLS work itself (README, "H7" section: TLS keep-alive with 50
;; connections went from 26k to 43k requests/s).
;;
;; The plaintext ports are for one thread at a time (the server's connection thread, or the
;; WebSocket pump). A read that finds neither plaintext nor ciphertext answers with an evt on the TCP
;; port. A write encrypts at most 16 KiB and sends its records before it returns, waiting up to
;; write-timeout seconds for the TCP send buffer; the output port's write evt is ready when TCP is.
;;
;; An event loop (README, "H21") and, between requests and for responses, the server's connection
;; thread ("H22") do not use the ports: they borrow the engine (http-records).

(require racket/tcp
         openssl/rkttls
         "../util/interface.rkt")

(provide make-rkttls-engine-http-listener
         rkttls-engine-ports)

(define chunk 16384)

;; After close_notify, read and drop what the peer still sends until it ends, for up to
;; linger-seconds or linger-bytes (as the tcp transport does, RFC 9112 §9.6)
(define (linger in linger-seconds linger-bytes)
  (define scratch (make-bytes 4096))
  (define deadline (+ (current-inexact-milliseconds) (* 1000 linger-seconds)))
  (let loop ([total 0])
    (define left (/ (- deadline (current-inexact-milliseconds)) 1000.0))
    (when (and (> left 0) (< total linger-bytes) (sync/timeout left in))
      (define n (with-handlers ([exn:fail? (lambda (e) eof)]) (read-bytes-avail!* scratch in)))
      (when (exact-integer? n) (loop (+ total n))))))

;; context: from rkttls-server-context (give it #:alpn '("http/1.1") to answer ALPN);
;; handshake-timeout: seconds for the TLS handshake; write-timeout: seconds a write may wait for TCP
;; (the server's own write timeout is in its config: whoever makes both passes the same value);
;; linger, linger-bytes: see `linger`; 0 for either closes at once
(define (make-rkttls-engine-http-listener context #:host [host #f] #:port [port 0] #:backlog [backlog 511]
                                          #:reuse? [reuse? #t] #:handshake-timeout [handshake-timeout 10]
                                          #:write-timeout [write-timeout 30]
                                          #:linger [linger-seconds 1] #:linger-bytes [linger-bytes 262144]
                                          #:skip-waiting-read? [skip-waiting-read? #t])
  (unless (rkttls-context? context)
    (raise-argument-error 'make-rkttls-engine-http-listener "rkttls-context?" context))
  (define l (tcp-listen port backlog reuse? host))
  (define-values (local-host local-port remote-host remote-port) (tcp-addresses l #t))
  (http-listener
   ;; the ports of tcp-accept-evt belong to the custodian current when the evt is made: make it at
   ;; each sync, so that they belong to the connection's custodian (see http-listener)
   (guard-evt
    (lambda ()
      (wrap-evt (tcp-accept-evt l)
                (lambda (ports)
                  (define in (car ports))
                  (define out (cadr ports))
                  ;; the blocking read between two requests of a kept-alive connection reads the
                  ;; socket, not the TLS port, so the setting belongs on the socket (README, "H15")
                  (when skip-waiting-read? (tcp-port-skip-waiting-read! in #t))
                  ;; out keeps its buffer mode, with which Racket sets TCP_NODELAY (mode 'none clears
                  ;; it, and small records then wait for the peer's delayed ACK). send-output! writes
                  ;; past the buffer, so closing out never waits.
                  (define-values (peer-host peer-port)
                    (with-handlers ([exn:fail:network? (lambda (e) (values #f #f))])
                      (define-values (lh lp ph pp) (tcp-addresses in #t))
                      (values ph pp)))
                  (define (drop)
                    (close-input-port in)
                    (with-handlers ([exn:fail:network? void]) (close-output-port out)))
                  (http-pending-connection
                   peer-host peer-port
                   (lambda () (start context in out peer-host peer-port handshake-timeout write-timeout
                                     linger-seconds linger-bytes))
                   drop)))))
   (lambda () (tcp-close l))
   local-port))

(define (start context tcp-in tcp-out peer-host peer-port handshake-timeout write-timeout linger-seconds linger-bytes)
  (define e (rkttls-engine-server context))
  (define leftover
    (with-handlers ([(lambda (x) #t)
                     (lambda (x)
                       (rkttls-engine-free! e)
                       (close-input-port tcp-in)
                       (with-handlers ([exn:fail:network? void]) (close-output-port tcp-out))
                       (raise x))])
      (handshake! e tcp-in tcp-out handshake-timeout)))
  (define-values (in out finish abandon records)
    (rkttls-engine-ports e tcp-in tcp-out leftover #:write-timeout write-timeout
                        #:linger linger-seconds #:linger-bytes linger-bytes))
  (define info (rkttls-engine-info e))
  (http-transport in out finish abandon peer-host peer-port
                  (for/hasheq ([k (in-list '(alpn cipher group resumed?))]) (values k (hash-ref info k #f)))
                  records))

;; the handshake within timeout seconds; the ciphertext read from TCP that the engine has not
;; taken yet (records after the client's Finished)
(define (handshake! e tcp-in tcp-out timeout)
  (define deadline (+ (current-inexact-milliseconds) (* 1000 timeout)))
  (define (left) (max 0 (/ (- deadline (current-inexact-milliseconds)) 1000.0)))
  (define (timed-out)
    (raise (exn:fail:rkttls (format "TLS handshake timed out after ~a s" timeout)
                            (current-continuation-marks) 'timeout #f #f)))
  (define ibuf (make-bytes chunk))
  (define obuf (make-bytes (+ chunk 1024)))
  (let loop ([pend #""] [ps 0])
    (define r (rkttls-engine-handshake! e))
    (send-output! e obuf tcp-out left timed-out)
    (case r
      [(done) (subbytes pend ps)]
      [(want-output) (loop pend ps)]
      [else
       (cond
         [(< ps (bytes-length pend))
          (define k (rkttls-engine-input! e pend ps))
          (when (zero? k)
            (raise (exn:fail:rkttls "TLS handshake: the engine took no input while waiting for input"
                                    (current-continuation-marks) 'internal #f #f)))
          (loop pend (+ ps k))]
         [else
          (unless (sync/timeout (left) tcp-in) (timed-out))
          (define k (read-bytes-avail!* ibuf tcp-in))
          (cond
            [(eof-object? k) (rkttls-engine-input-eof! e) (loop #"" 0)]
            [else (loop (subbytes ibuf 0 k) 0)])])])))

;; all of the engine's output to TCP; left: seconds still allowed; on-timeout: called when they
;; run out
(define (send-output! e obuf tcp-out left on-timeout)
  (let loop ()
    (define k (rkttls-engine-output! e obuf))
    (when (> k 0)
      (let push ([s 0])
        (when (< s k)
          (define n (write-bytes-avail* obuf tcp-out s k))
          (cond
            [(and n (> n 0)) (push (+ s n))]
            [(sync/timeout (left) tcp-out) (push s)]
            [else (on-timeout)])))
      (loop))))

;; (values in out finish abandon records) over an engine whose handshake is done. pending: ciphertext
;; already read from TCP. finish sends close_notify, closes TCP (after reading what the peer still
;; sends, see linger) and frees the engine; abandon closes TCP and frees the engine. records: an
;; http-records, with which its borrower uses the engine without the ports (README, "H21", "H22").
(define (rkttls-engine-ports e tcp-in tcp-out [pending #""] #:write-timeout [write-timeout 30]
                            #:linger [linger-seconds 1] #:linger-bytes [linger-bytes 262144])
  (define ibuf (make-bytes chunk))
  (define obuf (make-bytes (+ chunk 1024)))
  ;; ciphertext the engine has not taken: [pin-s, pin-e) of pin
  (define pin pending)
  (define pin-s 0)
  (define pin-e (bytes-length pending))
  (define tcp-ended? #f)
  (define (write-left) write-timeout)
  (define (write-timed-out)
    (raise (exn:fail:network (format "TLS write: TCP took nothing for ~a s" write-timeout)
                             (current-continuation-marks))))
  ;; ciphertext that a borrower took from the engine and could not send
  (define unsent #"")
  (define (send!)
    (unless (eqv? 0 (bytes-length unsent)) (send-unsent!))
    (send-output! e obuf tcp-out write-left write-timed-out))
  ;; keeps count, because a write may raise, or be broken, and another one follow
  (define (send-unsent!)
    (define n (or (write-bytes-avail* unsent tcp-out) 0))
    (cond
      [(> n 0) (set! unsent (subbytes unsent n))]
      [(sync/timeout write-timeout tcp-out) (void)]
      [else (write-timed-out)])
    (unless (eqv? 0 (bytes-length unsent)) (send-unsent!)))

  ;; rkttls-engine-read!, and when it fails, first the alert that says so: no later write sends it
  (define (engine-read! dest)
    (with-handlers ([exn:fail:rkttls? (lambda (x)
                                        (with-handlers ([exn:fail? void]) (send!))
                                        (raise x))])
      (rkttls-engine-read! e dest)))

  (define (read-in dest)
    (let loop ()
      (define r (engine-read! dest))
      (cond
        [(exact-positive-integer? r) r]
        [(eq? r 'want-output) (send!) (loop)]
        [(memq r '(close-notify eof)) eof]
        [(< pin-s pin-e)
         ;; output first: an alert or a KeyUpdate reply made by the read
         (send!)
         (define k (rkttls-engine-input! e pin pin-s pin-e))
         (when (zero? k)
           (raise (exn:fail:rkttls "TLS read: the engine took no input while waiting for input"
                                   (current-continuation-marks) 'internal #f #f)))
         (set! pin-s (+ pin-s k))
         (loop)]
        [tcp-ended?
         ;; after the end of the transport the engine answers 'eof or 'close-notify
         (raise (exn:fail:rkttls "TLS read: the engine wants input after the transport ended"
                                 (current-continuation-marks) 'internal #f #f))]
        [else
         (send!)
         (define k (read-bytes-avail!* ibuf tcp-in))
         (cond
           [(eof-object? k) (set! tcp-ended? #t) (rkttls-engine-input-eof! e) (loop)]
           [(zero? k) (wrap-evt tcp-in (lambda (_) 0))]
           [else
            (set! pin ibuf)
            (set! pin-s 0)
            (set! pin-e k)
            (loop)])])))

  (define (write-out bs s end non-block? breakable?)
    (cond
      ;; a flush
      [(= s end) (send!) 0]
      [else
       (let loop ()
         (define r (rkttls-engine-write! e bs s (min end (+ s chunk))))
         (send!)
         (if (eq? r 'want-output) (loop) r))]))

  (define in (make-input-port 'rkttls-engine read-in #f void))
  (define out (make-output-port 'rkttls-engine tcp-out write-out void
                                #f
                                (lambda (bs s end) (wrap-evt tcp-out (lambda (_) (write-out bs s end #f #f))))))
  ;; ---- for a borrower
  (define lent #f)  ; the rkttls-records while it has the engine
  (define (enter!)
    (cond
      [(or lent (< pin-s pin-e) tcp-ended?) #f]
      [else
       ;; not when the engine is gone: then the ports say why
       (set! lent (with-handlers ([exn:fail:rkttls? (lambda (x) #f)]) (rkttls-engine-lend! e)))
       (and lent #t)]))
  (define (leave! ciphertext)
    (when lent
      (define r lent)
      (set! unsent ciphertext)
      (set! lent #f)
      (rkttls-engine-return! e r)))
  (define records
    (http-records tcp-in tcp-out enter!
                  (lambda (bs n dest) (rkttls-records-open! lent bs n dest))
                  (lambda (bs start end out at) (rkttls-records-seal! lent bs start end out at))
                  leave!
                  rkttls-records-input-limit rkttls-records-open-room
                  ;; what the ports read into: they hold nothing while the engine is lent
                  ibuf))
  (define (finish)
    (with-handlers ([exn:fail? void])
      (rkttls-engine-shutdown! e)
      (send!))
    (with-handlers ([exn:fail:network? void]) (close-output-port tcp-out))
    (linger tcp-in linger-seconds linger-bytes)
    (close-input-port tcp-in)
    (rkttls-engine-free! e))
  (define (abandon)
    (close-input-port tcp-in)
    (with-handlers ([exn:fail:network? void]) (close-output-port tcp-out))
    (rkttls-engine-free! e))
  (values in out finish abandon records))
