#lang racket/base

;; Limits of openssl/rkttls contexts, through the QUIC interface of librkttls:
;;  - #:handshake-limit: a handshake message over the limit fails the
;;    connection when its header arrives, before any of its body is held;
;;  - #:early-data-entries, #:early-data-window-ms: more tickets than a small
;;    fixed table are accepted for 0-RTT, a replayed ClientHello never is.

(require rackunit
         racket/runtime-path
         ffi/unsafe
         openssl/rkttls
         (only-in (submod openssl/rkttls quic) rkttls-context-ptr)
         openssl/private/rkttls-ffi)

(define-runtime-path cert "server_crt.pem")
(define-runtime-path key "server_key.pem")

(define tp #"\x01\x04\x80\x00\x75\x30")
(define event (and rkttls-available? (make-rkttls_quic_event 0 0 0 #f 0)))

(define (quic ctx [name #f])
  (define t (rkttls_new_quic (rkttls-context-ptr ctx) name))
  (rkttls_quic_set_transport_params t tp (bytes-length tp))
  t)

;; the alert a connection ends with when a message of `len` bytes is announced, or #f
(define (header-alert ctx role len)
  (define t (quic ctx (and (eq? role 'client) "localhost")))
  (when (eq? role 'client) (rkttls_quic_start t))
  (define r (rkttls_quic_input t RKTTLS_LEVEL_INITIAL
                               (bytes 1 (arithmetic-shift len -16) (bitwise-and 255 (arithmetic-shift len -8)) (bitwise-and 255 len))
                               4))
  (define a (and (= r RKTTLS_ERROR) (rkttls_alert_sent t)))
  (rkttls_free t)
  a)

;; the events queued in `t`, in order: (list kind level data)
(define (events t)
  (if (= 1 (rkttls_quic_next_event t event))
      (let ([data (make-bytes (rkttls_quic_event-len event))])
        (when (positive? (bytes-length data)) (memcpy data (rkttls_quic_event-data event) (bytes-length data)))
        (cons (list (rkttls_quic_event-kind event) (rkttls_quic_event-level event) data) (events t)))
      '()))
(define (kinds evs) (map car evs))
(define (outcome evs)
  (cond [(memv RKTTLS_QEV_EARLY_DATA_ACCEPTED (kinds evs)) 'accepted]
        [(memv RKTTLS_QEV_EARLY_DATA_REJECTED (kinds evs)) 'rejected]
        [else #f]))
(define (feed! to evs)
  (for ([e (in-list evs)] #:when (= (car e) RKTTLS_QEV_WRITE_DATA))
    (check-equal? (rkttls_quic_input to (cadr e) (caddr e) (bytes-length (caddr e))) RKTTLS_OK)))

;; one connection with 0-RTT on: the server's verdict and the ClientHello
(define (connect cctx sctx)
  (define c (quic cctx "localhost"))
  (define s (quic sctx))
  (rkttls_quic_set_early_data c 1)
  (rkttls_quic_set_early_data s 1)
  (rkttls_quic_start c)
  (define hello (events c))
  (feed! s hello)
  (define reply (events s))
  (feed! c reply)
  (feed! s (events c))
  (feed! c (events s))       ; the ticket
  (rkttls_free c)
  (rkttls_free s)
  (values (outcome reply)
          (for/first ([e (in-list hello)] #:when (= (car e) RKTTLS_QEV_WRITE_DATA)) (caddr e))))

(define (replay sctx hello)
  (define s (quic sctx))
  (rkttls_quic_set_early_data s 1)
  (rkttls_quic_input s RKTTLS_LEVEL_INITIAL hello (bytes-length hello))
  (begin0 (outcome (events s))
          (rkttls_free s)))

(define (server #:limit [limit #f] #:entries [entries #f] #:window [window #f])
  (rkttls-server-context cert key #:alpn '("h3")
                         #:handshake-limit limit
                         #:early-data-entries entries
                         #:early-data-window-ms window))
(define (client [limit #f])
  (rkttls-client-context #:verify? #f #:alpn '("h3") #:handshake-limit limit))

(cond
  [(not rkttls-available?) (printf "skipped: librkttls is not in this Racket\n")]
  [else
   (test-case "handshake limit, defaults"
     (define s (server))
     (check-equal? (header-alert s 'server 65537) 50)
     (check-false (header-alert s 'server 65536))
     (define c (client))
     (check-equal? (header-alert c 'client 131073) 50)
     (check-false (header-alert c 'client 131072)))

   (test-case "handshake limit, set by the caller"
     (check-equal? (header-alert (server #:limit 5000) 'server 5001) 50)
     (check-false (header-alert (server #:limit 5000) 'server 5000))
     (check-false (header-alert (server #:limit 1048576) 'server 1048576))
     (check-equal? (header-alert (client 20000) 'client 20001) 50)
     (check-false (header-alert (client 20000) 'client 20000)))

   (test-case "0-RTT of 300 tickets in a row"
     (define sctx (server))
     (define cctx (client))
     (connect cctx sctx)
     (define results
       (for/list ([_ (in-range 300)])
         (define-values (r hello) (connect cctx sctx))
         (cons r hello)))
     (check-equal? (for/sum ([r (in-list results)]) (if (eq? 'accepted (car r)) 1 0)) 300)
     (check-equal? (for/sum ([r (in-list results)]) (if (eq? 'rejected (replay sctx (cdr r))) 1 0)) 300))

   (test-case "a full table rejects 0-RTT and recovers after twice the window"
     (define sctx (server #:entries 2 #:window 500))
     (define cctx (client))
     (connect cctx sctx)
     ;; three connections within one second, unless the machine stalls: then try again
     (let loop ([tries 5])
       (define start (current-inexact-monotonic-milliseconds))
       (define verdicts (for/list ([_ (in-range 3)]) (let-values ([(r h) (connect cctx sctx)]) (list r h))))
       (cond
         [(and (> (- (current-inexact-monotonic-milliseconds) start) 400) (positive? tries))
          (sleep 1.1)
          (loop (sub1 tries))]
         [else
          (check-equal? (map car verdicts) '(accepted accepted rejected))
          (for ([v (in-list verdicts)]) (check-equal? (replay sctx (cadr v)) 'rejected))
          (sleep 1.1)
          (for ([v (in-list verdicts)]) (check-equal? (replay sctx (cadr v)) 'rejected))
          (define-values (r h) (connect cctx sctx))
          (check-equal? r 'accepted)])))

   (test-case "0 entries: no 0-RTT"
     (define sctx (server #:entries 0))
     (define cctx (client))
     (connect cctx sctx)
     (define-values (r h) (connect cctx sctx))
     (check-equal? r 'rejected))])

(test-case "arguments"
  (check-exn exn:fail:contract? (lambda () (rkttls-server-context cert key #:handshake-limit 0)))
  (check-exn exn:fail:contract? (lambda () (rkttls-server-context cert key #:handshake-limit 1048577)))
  (check-exn exn:fail:contract? (lambda () (rkttls-server-context cert key #:early-data-entries -1)))
  (check-exn exn:fail:contract? (lambda () (rkttls-server-context cert key #:early-data-window-ms 7200001)))
  (check-exn exn:fail:contract? (lambda () (rkttls-client-context #:handshake-limit 'none))))
