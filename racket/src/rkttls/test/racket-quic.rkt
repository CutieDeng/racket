#lang racket/base
;; QUIC mode (INTERFACE-REQUIREMENTS R10) driven from Racket through the FFI bindings in
;; collects/openssl/private/rkttls-ffi.rkt, run by the racket built from this tree (librkttls linked in):
;; a client and a server connection in this process, handshake bytes moved per encryption level by
;; Racket, the level-2 and level-3 secrets and the transport parameters compared; then a second
;; connection resuming with 0-RTT (level-1 secrets compared, the session data handed back).
;; usage: racket racket-quic.rkt CERTS-DIR
(require ffi/unsafe
         openssl/private/rkttls-ffi)

(define certs (vector-ref (current-command-line-arguments) 0))
(define (cert f) (path->string (build-path certs f)))

(define passed 0)
(define failed 0)
(define (check what ok? [detail ""])
  (cond [ok? (set! passed (add1 passed)) (printf "  ok   ~a\n" what)]
        [else (set! failed (add1 failed)) (printf "  FAIL ~a ~a\n" what detail)]))

(define ctp #"\x01\x04\x80\x00\x75\x30")
(define stp #"\x01\x04\x80\x00\xea\x60\x03\x02\x45\xc0")

;; what one connection handed out
(struct side (t reads writes [ptp #:mutable] [done? #:mutable] [early #:mutable] [outcome #:mutable] [keep? #:mutable]))
(define (make-side t) (side t (make-hasheqv) (make-hasheqv) #f #f #f #f #f))

;; take every queued event; WRITE_DATA goes to `to` at its level right away (the data is valid only
;; until the next rkttls_quic_next_event)
(define the-event (make-rkttls_quic_event 0 0 0 #f 0))
(define (drain! from to)
  (let loop ([moved? #f])
    (cond
      [(= 1 (rkttls_quic_next_event (side-t from) the-event))
       (define len (rkttls_quic_event-len the-event))
       (define data (make-bytes len))
       (when (> len 0) (memcpy data (rkttls_quic_event-data the-event) len))
       (define level (rkttls_quic_event-level the-event))
       (define kind (rkttls_quic_event-kind the-event))
       (cond
         [(= kind RKTTLS_QEV_SET_READ_SECRET) (hash-set! (side-reads from) level data)]
         [(= kind RKTTLS_QEV_SET_WRITE_SECRET) (hash-set! (side-writes from) level data)]
         [(= kind RKTTLS_QEV_PEER_TRANSPORT_PARAMS)
          (set-side-ptp! from data)
          (when (side-keep? from) (rkttls_quic_set_session_data (side-t from) data (bytes-length data)))]
         [(= kind RKTTLS_QEV_HANDSHAKE_DONE) (set-side-done?! from #t)]
         [(= kind RKTTLS_QEV_EARLY_DATA) (set-side-early! from data)]
         [(= kind RKTTLS_QEV_EARLY_DATA_ACCEPTED) (set-side-outcome! from 'accepted)]
         [(= kind RKTTLS_QEV_EARLY_DATA_REJECTED) (set-side-outcome! from 'rejected)]
         [(= kind RKTTLS_QEV_WRITE_DATA)
          (unless (= RKTTLS_OK (rkttls_quic_input (side-t to) level data len))
            (error 'racket-quic "input at level ~a: ~a" level (rkttls_error_string (side-t to))))])
       (loop #t)]
      [else moved?])))

(define (pump! c s)
  (let loop ([n 0])
    (define a (drain! c s))
    (define b (drain! s c))
    (when (and (or a b) (< n 64)) (loop (add1 n)))))

(define (connection cctx sctx #:early? [early? #f])
  (define c (make-side (rkttls_new_quic cctx "localhost")))
  (define s (make-side (rkttls_new_quic sctx #f)))
  (set-side-keep?! c early?)
  (rkttls_quic_set_transport_params (side-t c) ctp (bytes-length ctp))
  (rkttls_quic_set_transport_params (side-t s) stp (bytes-length stp))
  (when early?
    (rkttls_quic_set_early_data (side-t c) 1)
    (rkttls_quic_set_early_data (side-t s) 1))
  (unless (= RKTTLS_OK (rkttls_quic_start (side-t c))) (error 'racket-quic "start: ~a" (rkttls_error_string (side-t c))))
  (pump! c s)
  (values c s))

(define (same-secrets? c s level)
  (and (hash-ref (side-writes c) level #f)
       (equal? (hash-ref (side-writes c) level) (hash-ref (side-reads s) level #f))
       (equal? (hash-ref (side-writes s) level #f) (hash-ref (side-reads c) level #f))))

(printf "rkttls-available?: ~a\n" rkttls-available?)
(define sctx (rkttls_ctx_new_server (cert "server.crt") (cert "server.key") "h3"))
(define cctx (rkttls_ctx_new_client (cert "ca.crt") 1 "h3"))

(printf "QUIC handshake between two connections, bytes moved by Racket\n")
(let-values ([(c s) (connection cctx sctx)])
  (check "both sides finished" (and (side-done? c) (side-done? s)))
  (check "level 2: each side reads what the other writes" (same-secrets? c s RKTTLS_LEVEL_HANDSHAKE))
  (check "level 3: each side reads what the other writes" (same-secrets? c s RKTTLS_LEVEL_APPLICATION))
  (check "transport parameters both ways" (and (equal? (side-ptp c) stp) (equal? (side-ptp s) ctp)))
  (check "ALPN h3" (equal? (rkttls_alpn_selected (side-t c)) #"h3"))
  (printf "       ~a, ~a\n" (rkttls_cipher_name (side-t c)) (rkttls_group_name (side-t c)))
  (rkttls_free (side-t c)) (rkttls_free (side-t s)))

(printf "0-RTT: a ticket from a first connection, then 0-RTT on a second\n")
(define cctx2 (rkttls_ctx_new_client (cert "ca.crt") 1 "h3"))
(let-values ([(c s) (connection cctx2 sctx #:early? #t)])
  (check "first connection finished, no 0-RTT offered" (and (side-done? c) (not (side-early c))))
  (rkttls_free (side-t c)) (rkttls_free (side-t s)))
(let-values ([(c s) (connection cctx2 sctx #:early? #t)])
  (check "second connection resumed" (= 1 (rkttls_resumed (side-t c))))
  (check "EARLY_DATA hands back the server's transport parameters" (equal? (side-early c) stp))
  (check "0-RTT accepted on both sides" (and (eq? 'accepted (side-outcome c)) (eq? 'accepted (side-outcome s))))
  (check "level 1: the server reads what the client writes"
         (let ([w (hash-ref (side-writes c) RKTTLS_LEVEL_EARLY #f)])
           (and w (equal? w (hash-ref (side-reads s) RKTTLS_LEVEL_EARLY #f)))))
  (rkttls_free (side-t c)) (rkttls_free (side-t s)))

(rkttls_ctx_free sctx) (rkttls_ctx_free cctx) (rkttls_ctx_free cctx2)
(printf "racket-quic: ~a passed, ~a failed\n" passed failed)
(exit (if (zero? failed) 0 1))
