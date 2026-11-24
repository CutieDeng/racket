#lang racket/base

;; A write blocked on a full transport reads the transport meanwhile (so
;; that two peers writing at each other with reader threads do not
;; deadlock, and control records are answered), and received application
;; data is queued for the application. That queue is bounded: once it
;; holds READ-QUEUE-MAX bytes the blocked write only waits for the
;; transport to take output, or for the application to read.
;;
;; 1. A peer that never reads and keeps sending while our write is blocked
;;    is stopped by the transport after a bounded amount; likewise while a
;;    client-authentication request waits for its answer (a larger bound;
;;    how that wait ends is in test-handshake-wait-bound.rkt).
;; 2. Two sides that each write a large payload and do not read both block
;;    (as with any stream transport); they complete as soon as the
;;    applications read, which also covers the wake-up of a blocked write
;;    when a reader makes room.
;; (A KeyUpdate that arrives while a write is blocked and the queue has
;; room is still processed: test-key-update-drain.rkt.)

(require rackunit
         racket/port
         openssl
         openssl/tls-machine)

(define pem (collection-file-path "test.pem" "openssl"))
(define (server-ctx)
  (define ctx (ssl-make-server-context 'auto))
  (ssl-load-certificate-chain! ctx pem)
  (ssl-load-private-key! ctx pem)
  ctx)

(define PIPE 65536)
(define MiB (* 1024 1024))

;; ---- 1. a flooding peer ----
;; The peer is a TLS client run by the sans-IO machine on the raw pipe
;; ends: after the handshake it never reads again and sends application
;; data until a transport write makes no progress for `stall` seconds.
(define (flood total stall [victim-action
                            (lambda (r w)
                              ;; a response nobody reads: the write blocks once the pipe is full
                              (write-bytes (make-bytes (* 4 MiB) 66) w)
                              (flush-output w))])
  (define-values (c->s-in c->s-out) (make-pipe PIPE))
  (define-values (s->c-in s->c-out) (make-pipe PIPE))
  (define victim-ports (make-channel))
  (define victim
    (thread (lambda ()
              (define-values (r w) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context (server-ctx)))
              (channel-put victim-ports (cons r w))
              (victim-action r w))))
  ;; the attacker's handshake
  (define m
    (let loop ([m (make-tls-client (make-tls-config #:server-name "localhost"))] [input (tls-input-bytes #"")])
      (define-values (m* out evs) (tls-step m input))
      (write-bytes out c->s-out)
      (cond
        [(eq? (machine-phase m*) 'open) m*]
        [(eq? (machine-phase m*) 'awaiting-decision) (loop m* (tls-input-decide (tls-accept #f)))]
        [else
         (define buf (make-bytes 16384))
         (define n (read-bytes-avail! buf s->c-in))
         (loop m* (tls-input-bytes (subbytes buf 0 n)))])))
  (channel-get victim-ports)
  (define chunk (make-bytes 16384 65))
  (define sent
    (let loop ([m m] [sent 0])
      (cond
        [(>= sent total) sent]
        [else
         (define-values (m* rec evs) (tls-step m (tls-input-send chunk)))
         (define ok?
           (let wloop ([off 0])
             (or (= off (bytes-length rec))
                 (let ([n (sync/timeout stall (write-bytes-avail-evt rec c->s-out off))])
                   (and n (wloop (+ off n)))))))
         (if ok? (loop m* (+ sent (bytes-length chunk))) sent)])))
  (kill-thread victim)
  sent)

;; ---- 2. both sides write, nobody reads; then both read ----
;; -> (values blocked-before-reading? results)
(define (both-write protocol total)
  (define-values (c->s-in c->s-out) (make-pipe PIPE))
  (define-values (s->c-in s->c-out) (make-pipe PIPE))
  (define payload (make-bytes total 67))
  (define done (make-channel))
  (define sides (make-channel))
  (define (writer name w)
    (thread (lambda () (write-bytes payload w) (flush-output w) (channel-put done (list name 'wrote)))))
  (define (reader name r)
    (thread (lambda ()
              (define got (read-bytes total r))
              (channel-put done (list name 'read (and (bytes? got) (bytes-length got)))))))
  (thread (lambda ()
            (define-values (r w) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context (server-ctx)))
            (channel-put sides (cons r w))))
  (define-values (cr cw) (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context (ssl-make-client-context protocol)))
  (define s (channel-get sides))
  (define writers (list (writer 'client cw) (writer 'server (cdr s))))
  ;; with no reader, neither write can finish: the payload is far larger
  ;; than the two pipes and the two bounded queues together
  (define early (sync/timeout 1.5 done))
  (reader 'client cr)
  (reader 'server (car s))
  (define results
    (for/list ([i (if early 3 4)]) (or (sync/timeout 30 done) 'timeout)))
  (for-each kill-thread writers)
  (values (not early)
          (sort (if early (cons early results) results) string<? #:key (lambda (r) (format "~s" r)))))

(module+ test
  ;; 1. the flood is stopped: what the victim's side can hold is the pipe,
  ;; the read queue and one transport read, far below 1 MiB
  (let ([sent (flood (* 16 MiB) 2)])
    (check-true (< sent MiB) (format "a peer that never reads sent ~a bytes while our write was blocked" sent)))

  ;; the same peer while the victim waits for its answer to a
  ;; client-authentication request (TLS 1.3 post-handshake authentication)
  ;; that never comes: such a wait takes more (the answer of an honest peer
  ;; is behind the data it had in flight), up to 16 MiB
  (let ([sent (flood (* 48 MiB) 2 (lambda (r w)
                                    ;; at the bound the wait ends with an exception;
                                    ;; what is checked is how much the peer sent
                                    (with-handlers ([exn:fail? void])
                                      (ssl-try-verify! r #t))))])
    (check-true (< (* 15 MiB) sent (* 18 MiB))
                (format "a peer that never answers sent ~a bytes while a client-authentication request waited" sent)))

  ;; 2. several rounds: the wake-up of a blocked write by a reader is a
  ;; matter of interleaving, and the sizes move the point where the
  ;; writes stop
  (for* ([protocol (in-list '(auto tls12))]
         [total (in-list (list (* 4 MiB) (+ MiB 17) (* 6 MiB) (* 2 MiB)))])
    (define-values (blocked? results) (both-write protocol total))
    (check-true blocked? (format "~a, ~a bytes: with nobody reading, both writes wait" protocol total))
    (check-equal? results
                  (sort (list '(client wrote) '(server wrote) (list 'client 'read total) (list 'server 'read total))
                        string<? #:key (lambda (r) (format "~s" r)))
                  (format "~a, ~a bytes: both complete once the applications read" protocol total))))
