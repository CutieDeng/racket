#lang racket/base

;; Regression tests for TLS port-driver (`rktcrypto-driver.rkt` and
;; `rktcrypto-mzssl.rkt`) concurrency and breakable-write invariants:
;;
;; - H1: Breakable multi-chunk `write-bytes` never duplicates a 64 KiB chunk
;;       when interrupted on chunk k >= 2 (nor accepts bytes before raising
;;       `exn:break` on `write-bytes-avail/enable-break` when blocked), and
;;       `file-position` matches the exact plaintext prefix sent.
;; - H2a: `write-all!` encountering transport EOF notifies concurrent readers
;;       (`dconn-read-closed?` + `wake` + `stepped`) immediately without
;;       dropping already-queued `rq` bytes.
;; - H2b: `write-all!` draining peer handshake records settles in-connection
;;       decisions (`decide/unlocked!`) and wakes `wait-until!` /
;;       `dconn-request-client-auth!` (`ssl-try-verify!` / `ssl-set-verify!`)
;;       without deadlocking on `step-lock` (both TLS 1.3 post-handshake auth
;;       and TLS 1.2 RFC 5746 renegotiation, accept and reject).
;; - M1: Parallel OS threads (`make-parallel-thread-pool` when supported)
;;       sharing a connection across `READ-QUEUE-MAX` `room` and `stepped`
;;       wakeups observe consistent `(rq-bytes, rq-room)` and
;;       `(machine, stepped)` snapshots without lost wakeups.
;; - M2: Concurrent handshakes sharing an `ssl-context` update `'verify-cache`
;;       atomically via `box-cas!` without mutable-hash races or iteration
;;       failures across >64 distinct certificate chains and >8 anchor reloads.
;; - L1: Concurrent `close-output-port` (`#:shutdown-on-close? #t`),
;;       `ssl-abandon-port`, `write-bytes`, and `ssl-key-update!` serialize
;;       cleanly on `wlock` and raise `exn:fail:network` rather than internal
;;       machine state errors.
;; - K1: Killing a writer blocked on the transport (holding `wlock` and
;;       `step-lock`) leaves no lock taken: a later read and write raise
;;       (the connection is broken) and `close-output-port` returns.
;; - K2: When another thread breaks the connection (taking over the read
;;       lock from a killed reader), a live writer blocked on the transport
;;       is woken and raises, and flush and close return.
;; - K3: The same when the connection is broken between the writer's
;;       broken check and its wait for the transport.
;; - K4: A thread that writes without pause does not keep another thread's
;;       writes on the same connection waiting: each waits for about a
;;       millisecond of its writes (the lock's hand-over time).

(module config info
  (define timeout 300))

(require rackunit
         racket/file
         racket/port
         racket/runtime-path
         openssl
         (only-in openssl/private/rktcrypto-x509 pem->der-list)
         (only-in openssl/private/rktcrypto-driver dconn-lock)
         (only-in openssl/private/kill-safe-lock call-with-kill-safe-lock))

(define-runtime-path srv-key-path "server_key.pem")
(define-runtime-path srv-crt-path "server_crt.pem")
(define-runtime-path cli-key-path "client_key.pem")
(define-runtime-path cli-crt-path "client_crt.pem")
(define-runtime-path ca-crt-path "cacert.pem")

(define (make-server-ctx [protocol 'auto] #:verify-roots? [roots? #t])
  (define ctx (ssl-make-server-context protocol))
  (ssl-load-private-key! ctx srv-key-path)
  (ssl-load-certificate-chain! ctx srv-crt-path)
  (when roots? (ssl-load-verify-root-certificates! ctx ca-crt-path))
  ctx)

(define (make-client-ctx [protocol 'auto] #:key [key #f] #:cert [cert #f] #:verify? [verify? #f])
  (define ctx (ssl-make-client-context protocol))
  (when verify?
    (ssl-load-verify-root-certificates! ctx ca-crt-path)
    (ssl-set-verify! ctx #t)
    (ssl-set-verify-hostname! ctx #t))
  (when key (ssl-load-private-key! ctx key))
  (when cert (ssl-load-certificate-chain! ctx cert))
  ctx)

(define (pipe-connect [protocol 'tls13]
                      #:pipe-limit [limit 65536]
                      #:sctx [sctx (make-server-ctx protocol)]
                      #:cctx [cctx (make-client-ctx protocol)]
                      #:shutdown-on-close? [shutdown? #f]
                      #:close-original? [close? #f])
  (define-values (c->s-in c->s-out) (make-pipe limit))
  (define-values (s->c-in s->c-out) (make-pipe limit))
  (define sp-ch (make-channel))
  (thread
   (lambda ()
     (with-handlers ([(lambda (_) #t) (lambda (e) (channel-put sp-ch e))])
       (define-values (sr sw)
         (ports->ssl-ports c->s-in s->c-out
                           #:mode 'accept
                           #:context sctx
                           #:shutdown-on-close? shutdown?
                           #:close-original? close?))
       (channel-put sp-ch (cons sr sw)))))
  (define-values (cr cw)
    (ports->ssl-ports s->c-in c->s-out
                      #:mode 'connect
                      #:context cctx
                      #:hostname "server.example.com"
                      #:shutdown-on-close? shutdown?
                      #:close-original? close?))
  (define sp (channel-get sp-ch))
  (when (exn? sp) (raise sp))
  (values cr cw (car sp) (cdr sp) c->s-in c->s-out s->c-in s->c-out))

(define (make-indexed-payload len)
  (define bs (make-bytes len))
  (for ([off (in-range 0 len 8)])
    (define tag (integer->integer-bytes off 8 #f #t))
    (define n (min 8 (- len off)))
    (bytes-copy! bs off tag 0 n))
  bs)

(define make-pool
  (dynamic-require 'racket/base 'make-parallel-thread-pool (lambda () #f)))
(define close-pool!
  (dynamic-require 'racket/base 'parallel-thread-pool-close (lambda () void)))
(define worker-pool
  (and (eq? 'chez-scheme (system-type 'vm))
       make-pool
       (make-pool 4)))

;; (thunk): (list 'value v) or (list 'raised message)
(define (outcome* thunk)
  (with-handlers ([exn:fail? (lambda (e) (list 'raised (exn-message e)))])
    (list 'value (thunk))))
;; (thunk) in a thread: (list 'value v), (list 'raised message), or
;; (list 'timeout "") after 5 s
(define (outcome thunk)
  (define ch (make-channel))
  (define t (thread (lambda ()
                      (channel-put ch (with-handlers ([exn:fail? (lambda (e) (list 'raised (exn-message e)))])
                                        (list 'value (thunk)))))))
  (begin0 (or (sync/timeout 5 ch) (list 'timeout "")) (kill-thread t)))

(define (spawn-worker thunk)
  (if worker-pool
      (thread #:pool worker-pool thunk)
      (thread thunk)))

(module+ test
  ;; 1. H1a: Multi-chunk breakable write-bytes never duplicates chunks
  (for* ([protocol (in-list '(tls13 tls12))]
         [pre-drain (in-list '(0 32768 98304))])
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect protocol #:pipe-limit 65536))
    (define total (* 6 65536))
    (define payload (make-indexed-payload total))
    (define pos-before (file-position cw))
    (define outcome (box #f))
    (define writer
      (thread
       (lambda ()
         (with-handlers ([exn:break? (lambda (_) (set-box! outcome 'break))]
                         [(lambda (_) #t) (lambda (e) (set-box! outcome e))])
           (write-bytes payload cw)
           (set-box! outcome 'completed)))))
    (define first-chunk
      (if (positive? pre-drain)
          (read-bytes pre-drain sr)
          #""))
    (sleep 0.05)
    (break-thread writer)
    (check-not-false (sync/timeout 5 writer) (format "H1a ~a drain=~a writer exited" protocol pre-drain))
    (check-equal? (unbox outcome) 'break (format "H1a ~a drain=~a raised exn:break" protocol pre-drain))
    (define accepted-by-port (- (file-position cw) pos-before))
    (define tail #"END-OF-H1A-TAIL")
    (define tail-writer (thread (lambda () (write-bytes tail cw) (flush-output cw))))
    (define received
      (let loop ([acc first-chunk])
        (cond
          [(and (>= (bytes-length acc) (bytes-length tail))
                (equal? (subbytes acc (- (bytes-length acc) (bytes-length tail))) tail))
           acc]
          [else
           (define buf (make-bytes 65536))
           (define n (sync/timeout 5 (read-bytes-avail!-evt buf sr)))
           (unless (exact-positive-integer? n)
             (fail (format "H1a ~a drain=~a unexpected read result ~s after ~a bytes"
                           protocol pre-drain n (bytes-length acc))))
           (loop (bytes-append acc (subbytes buf 0 n)))])))
    (check-not-false (sync/timeout 5 tail-writer))
    (define body-len (- (bytes-length received) (bytes-length tail)))
    (check-true (< 0 body-len total)
                (format "H1a ~a drain=~a partial prefix len=~a" protocol pre-drain body-len))
    (check-equal? accepted-by-port body-len
                  (format "H1a ~a drain=~a port position matches wire prefix" protocol pre-drain))
    (check-equal? (subbytes received 0 body-len)
                  (subbytes payload 0 body-len)
                  (format "H1a ~a drain=~a exact non-duplicated prefix" protocol pre-drain))
    (close-output-port cw) (close-input-port cr)
    (close-output-port sw) (close-input-port sr))

  ;; 2. H1b: Break before chunk seal (pre-filled pipe) accepts 0 bytes
  ;;    for both `write-bytes` and `write-bytes-avail/enable-break`
  (for* ([protocol (in-list '(tls13 tls12))]
         [mode (in-list '(write-bytes write-bytes-avail/enable-break))])
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect protocol #:pipe-limit 16384))
    (define filler (make-bytes 4096 65))
    (define pre-written
      (let loop ([acc 0])
        (define n (write-bytes-avail* filler cw))
        (if (zero? n) acc (loop (+ acc n)))))
    (check-true (positive? pre-written))
    (define unsent-chunk #"UNSENT-ON-BREAK-CHUNK")
    (define saw (box #f))
    (define wth
      (thread
       (lambda ()
         (with-handlers ([exn:break? (lambda (_) (set-box! saw 'break))]
                         [(lambda (_) #t) (lambda (e) (set-box! saw e))])
           (case mode
             [(write-bytes) (write-bytes unsent-chunk cw)]
             [(write-bytes-avail/enable-break)
              (parameterize-break #f
                (write-bytes-avail/enable-break unsent-chunk cw))])))))
    (sleep 0.04)
    (break-thread wth)
    (check-not-false (sync/timeout 5 wth))
    (check-equal? (unbox saw) 'break (format "H1b ~a ~a raised exn:break" protocol mode))
    (define marker #"AFTER-ZERO-BREAK-OK")
    (define drain-ch (make-channel))
    (define drain-th
      (thread
       (lambda ()
         (read-bytes pre-written sr)
         (channel-put drain-ch (read-bytes (bytes-length marker) sr)))))
    (flush-output cw)
    (write-bytes marker cw)
    (flush-output cw)
    (check-equal? (sync/timeout 5 drain-ch) marker
                  (format "H1b ~a ~a accepted zero bytes of broken write" protocol mode))
    (thread-wait drain-th)
    (close-output-port cw) (close-input-port cr)
    (close-output-port sw) (close-input-port sr))

  ;; 3. H2a: `write-all!` transport EOF wakes concurrent reader immediately
  (for* ([protocol (in-list '(tls13 tls12))]
         [pre-data (in-list '(#"" #"queued-before-abrupt-eof"))])
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect protocol #:pipe-limit 4096))
    (when (positive? (bytes-length pre-data))
      (write-bytes pre-data sw)
      (flush-output sw))
    (define wth
      (thread
       (lambda ()
         (with-handlers ([exn:fail? void])
           (write-bytes (make-bytes 65536 88) cw)
           (flush-output cw)))))
    (sleep 0.04)
    (define rch (make-channel))
    (define rth
      (thread
       (lambda ()
         (define got
           (if (positive? (bytes-length pre-data))
               (let ([bs (read-bytes (bytes-length pre-data) cr)])
                 (list bs (read-byte cr)))
               (list #"" (read-byte cr))))
         (channel-put rch got))))
    (sleep 0.04)
    (close-output-port s->c-out)
    (check-equal? (sync/timeout 3 rch)
                  (list pre-data eof)
                  (format "H2a ~a pre=~s reader woke with queued bytes then eof" protocol pre-data))
    (kill-thread wth)
    (kill-thread rth))

  ;; 4. H2b: `write-all!` settles post-handshake auth & renegotiation
  ;;    without starving or deadlocking `ssl-try-verify!` / `ssl-set-verify!`
  (for* ([protocol (in-list '(tls13 tls12))]
         [with-cert? (in-list '(#f #t))])
    (define cctx
      (if with-cert?
          (make-client-ctx protocol #:key cli-key-path #:cert cli-crt-path)
          (make-client-ctx protocol)))
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect protocol #:pipe-limit 4096 #:cctx cctx))
    (define auth-ch (make-channel))
    (define auth-th
      (thread
       (lambda ()
         (with-handlers ([(lambda (_) #t) (lambda (e) (channel-put auth-ch e))])
           (if with-cert?
               (ssl-set-verify! sr #t)
               (ssl-try-verify! sr #t))
           (define subj (ssl-peer-subject-name sr))
           (channel-put auth-ch
                        (list 'ok
                              (ssl-peer-verified? sr)
                              (and subj (regexp-match? #rx#"CN=client[.]example[.]com" subj) #t)))))))
    (sleep 0.04)
    (define total-write (* 4 65536))
    (define first-read 98304)
    (define wth
      (thread
       (lambda ()
         (with-handlers ([exn:fail? void])
           (write-bytes (make-bytes total-write 90) sw)
           (flush-output sw)))))
    (sleep 0.04)
    (define client-read-th
      (thread (lambda () (read-bytes first-read cr))))
    (check-not-false (sync/timeout 5 client-read-th)
                     (format "H2b ~a cert=~a client read first segment" protocol with-cert?))
    (define auth-res (sync/timeout 5 auth-ch))
    (check-equal? auth-res
                  (list 'ok with-cert? with-cert?)
                  (format "H2b ~a cert=~a auth settled while writer still blocked" protocol with-cert?))
    (check-false (thread-dead? wth) (format "H2b ~a cert=~a writer was still blocked" protocol with-cert?))
    (check-equal? (bytes-length (read-bytes (- total-write first-read) cr))
                  (- total-write first-read))
    (check-not-false (sync/timeout 5 wth))
    (thread-wait auth-th)
    (close-output-port cw) (close-input-port cr)
    (close-output-port sw) (close-input-port sr))

  ;; Reject case under concurrent blocked writer
  (let ()
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect 'tls13 #:pipe-limit 4096 #:cctx (make-client-ctx 'tls13)))
    (define auth-ch (make-channel))
    (thread
     (lambda ()
       (channel-put
        auth-ch
        (with-handlers ([exn:fail? exn-message])
          (ssl-set-verify! sr #t)
          "unexpected-success"))))
    (sleep 0.04)
    (define wth
      (thread
       (lambda ()
         (with-handlers ([exn:fail? void])
           (write-bytes (make-bytes (* 4 65536) 91) sw)))))
    (sleep 0.04)
    (define cr-th
      (thread
       (lambda ()
         (with-handlers ([exn:fail? void])
           (let loop ()
             (unless (eof-object? (read-bytes-avail! (make-bytes 16384) cr))
               (loop)))))))
    (define msg (sync/timeout 5 auth-ch))
    (check-true (string? msg))
    (check-regexp-match #rx"certificate required" msg)
    (kill-thread wth)
    (kill-thread cr-th))

  ;; 5. M1: Parallel OS threads (`make-parallel-thread-pool`) full-duplex &
  ;;    `READ-QUEUE-MAX` `room` wakeup stress
  (for ([protocol (in-list '(tls13 tls12))])
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect protocol #:pipe-limit 16384 #:shutdown-on-close? #t))
    (define total (* 8 65536))
    (define c-payload (make-indexed-payload total))
    (define s-payload (make-indexed-payload total))
    (define done (make-channel))
    (define (start-writer tag w bs)
      (spawn-worker
       (lambda ()
         (channel-put
          done
          (with-handlers ([(lambda (_) #t) (lambda (e) (list tag 'err e))])
            (write-bytes bs w)
            (flush-output w)
            (list tag 'wrote))))))
    (define (start-reader tag r expected)
      (spawn-worker
       (lambda ()
         (channel-put
          done
          (with-handlers ([(lambda (_) #t) (lambda (e) (list tag 'err e))])
            (define out (open-output-bytes))
            (let loop ([rem (bytes-length expected)] [step 0])
              (cond
                [(zero? rem)
                 (list tag (equal? (get-output-bytes out) expected))]
                [else
                 (define ask (min rem (case (modulo step 3) [(0) 513] [(1) 4099] [else 17000])))
                 (define sub (make-bytes ask))
                 (define n (read-bytes-avail! sub r))
                 (when (eof-object? n) (error tag "premature EOF with ~a bytes left" rem))
                 (write-bytes sub out 0 n)
                 (loop (- rem n) (add1 step))])))))))
    (define w1 (start-writer 'cw cw c-payload))
    (define w2 (start-writer 'sw sw s-payload))
    (sleep 0.05)
    (define r1 (start-reader 'cr cr s-payload))
    (define r2 (start-reader 'sr sr c-payload))
    (define results
      (sort (for/list ([_ (in-range 4)]) (or (sync/timeout 30 done) '(timeout)))
            string<? #:key (lambda (v) (format "~s" v))))
    (for-each thread-wait (list w1 w2 r1 r2))
    (check-equal? results
                  (sort '((cr #t) (cw wrote) (sr #t) (sw wrote))
                        string<? #:key (lambda (v) (format "~s" v)))
                  (format "M1 ~a parallel full-duplex room wakeup" protocol))
    (close-output-port cw) (close-input-port cr)
    (close-output-port sw) (close-input-port sr))

  ;; 6. M2: Concurrent `'verify-cache` access & eviction on shared context
  (let ()
    (define shared-cctx (make-client-ctx 'tls13 #:verify? #t))
    (define sctx (make-server-ctx 'tls13))
    (define res-ch (make-channel))
    (define workers
      (for/list ([w (in-range 4)])
        (spawn-worker
         (lambda ()
           (channel-put
            res-ch
            (with-handlers ([(lambda (_) #t) (lambda (e) (exn-message e))])
              (for ([i (in-range 4)])
                (define-values (cr cw sr sw _a _b _c _d)
                  (pipe-connect 'tls13 #:sctx sctx #:cctx shared-cctx))
                (unless (ssl-peer-verified? cr) (error "peer not verified"))
                (close-output-port cw) (close-input-port cr)
                (close-output-port sw) (close-input-port sr))
              'ok))))))
    (check-equal? (for/list ([_ (in-range 4)]) (channel-get res-ch))
                  '(ok ok ok ok)
                  "M2 shared ssl-context concurrent handshakes")
    (for-each thread-wait workers))

  (let ()
    (define make-pol (dynamic-require 'openssl/private/rktcrypto-driver 'make-policy))
    (define tls-peer-identity (dynamic-require 'openssl/private/tls/core 'tls-peer-identity))
    (define leaf-ders (pem->der-list (file->bytes srv-crt-path)))
    (define root-entries
      ((dynamic-require 'openssl/private/rktcrypto-x509 'pem->trust-entries)
       (file->bytes ca-crt-path)))
    (define anchor-variants
      (for/vector ([k (in-range 12)])
        (cons (car root-entries) (cdr root-entries))))
    (define vcache (box (hasheq)))
    (define err-ch (make-channel))
    (define workers
      (for/list ([t (in-range 4)])
        (spawn-worker
         (lambda ()
           (channel-put
            err-ch
            (with-handlers ([(lambda (_) #t) (lambda (e) (exn-message e))])
              (for ([i (in-range 24)])
                (define anchors (vector-ref anchor-variants (modulo (+ t i) 12)))
                (define pol
                  (make-pol 'client
                            (hash 'verify? #f
                                  'trust-anchors anchors
                                  'verify-cache vcache)))
                (define certs
                  (if (zero? (modulo i 4))
                      leaf-ders
                      (list (bytes-append (car leaf-ders) (bytes (modulo (+ (* t 31) i) 256))))))
                (pol (tls-peer-identity 'client 'tls13 certs #f "server.example.com" #f 'handshake)))
              'ok))))))
    (check-equal? (for/list ([_ (in-range 4)]) (channel-get err-ch))
                  '(ok ok ok ok)
                  "M2 validate-chain concurrent box-cas! eviction and rotation")
    (for-each thread-wait workers))

  ;; 7. L1: Concurrent close-notify / abandon / write / key-update under wlock
  (for ([iter (in-range 6)])
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect 'tls13 #:shutdown-on-close? #t))
    (define server-drain
      (thread
       (lambda ()
         (with-handlers ([exn:fail? void])
           (let loop ()
             (unless (eof-object? (read-bytes-avail! (make-bytes 4096) sr))
               (loop)))))))
    (define outcomes (make-channel))
    (define t-write
      (spawn-worker
       (lambda ()
         (channel-put
          outcomes
          (with-handlers ([exn:fail:contract? (lambda (e) (list 'contract-bug (exn-message e)))]
                          [exn:fail? (lambda (_) 'clean-write-err)])
            (for ([_ (in-range 10)])
              (write-bytes #"ping" cw)
              (flush-output cw))
            'wrote)))))
    (define t-ku
      (spawn-worker
       (lambda ()
         (channel-put
          outcomes
          (with-handlers ([exn:fail:contract? (lambda (e) (list 'contract-bug (exn-message e)))]
                          [exn:fail:network? (lambda (_) 'clean-ku-err)]
                          [exn:fail? (lambda (e) (list 'unexpected-ku-err (exn-message e)))])
            (ssl-key-update! cw)
            'ku-ok)))))
    (define t-close
      (spawn-worker
       (lambda ()
         (channel-put
          outcomes
          (with-handlers ([exn:fail:contract? (lambda (e) (list 'contract-bug (exn-message e)))]
                          [exn:fail? (lambda (_) 'clean-close-err)])
            (if (even? iter)
                (close-output-port cw)
                (ssl-abandon-port cw))
            'closed)))))
    (for ([_ (in-range 3)])
      (define r (channel-get outcomes))
      (check-false (and (pair? r) (memq (car r) '(contract-bug unexpected-ku-err)))
                   (format "L1 iter=~a clean outcome: ~s" iter r)))
    (for-each thread-wait (list t-write t-ku t-close))
    (close-output-port cw)
    (close-output-port c->s-out)
    (check-not-false (sync/timeout 5 server-drain))
    (close-input-port cr) (close-output-port sw) (close-input-port sr))

;; 7. K1: a writer blocked on a full transport holds wlock and step-lock;
  ;; killing it must not leave them taken. The next reader, writer or
  ;; close takes the locks over and finds the connection broken: the read
  ;; and the write raise, the close returns.
  (for ([protocol (in-list '(tls13 tls12))])
    (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
      (pipe-connect protocol #:pipe-limit 16384))
    (define chunk (make-bytes 65536 65))
    (define writer (thread (lambda () (let loop () (write-bytes chunk cw) (loop)))))
    (sleep 0.5)
    (check-true (thread-running? writer) (format "K1 ~a: writer blocked" protocol))
    (kill-thread writer)
    (write-bytes #"hello" sw) (flush-output sw)
    (define read-r (outcome (lambda () (read-bytes-avail! (make-bytes 5) cr))))
    (check-equal? (car read-r) 'raised (format "K1 ~a: read after the kill: ~s" protocol read-r))
    (check-regexp-match #rx"killed" (cadr read-r))
    (define write-r (outcome (lambda () (write-bytes #"x" cw))))
    (check-equal? (car write-r) 'raised (format "K1 ~a: write after the kill: ~s" protocol write-r))
    (check-equal? (outcome (lambda () (close-output-port cw))) (list 'value (void))
                  (format "K1 ~a: close-output-port returns" protocol))
    (close-input-port cr) (close-output-port sw) (close-input-port sr))

;; 8. K2: the connection is broken by another thread (a reader killed
  ;; holding the read lock; the next reader takes it over) while a live
  ;; writer is blocked on the transport holding wlock and step-lock. The
  ;; writer is woken and raises; flush and close return.
  (let ([port-obj (eval 'port-obj (module->namespace 'openssl/private/rktcrypto-mzssl))]
        [obj-conn (eval 'ssl-port-obj-conn (module->namespace 'openssl/private/rktcrypto-mzssl))])
    (for ([protocol (in-list '(tls13 tls12))])
      (define-values (cr cw sr sw c->s-in c->s-out s->c-in s->c-out)
        (pipe-connect protocol #:pipe-limit 16384))
      (define d (obj-conn (port-obj cw)))
      (define chunk (make-bytes 65536 65))
      (define w-result (box 'running))
      (define writer (thread (lambda ()
                               (set-box! w-result (with-handlers ([exn:fail? exn-message])
                                                    (let loop () (write-bytes chunk cw) (loop)))))))
      (sleep 0.5)
      (check-true (thread-running? writer) (format "K2 ~a: writer blocked" protocol))
      (define held (make-semaphore 0))
      (define reader (thread (lambda ()
                               (call-with-kill-safe-lock (dconn-lock d) #f void
                                                         (lambda () (semaphore-post held) (sync never-evt))))))
      (semaphore-wait held)
      (kill-thread reader)
      (define read-r (outcome (lambda () (read-bytes-avail!* (make-bytes 5) cr))))
      (check-equal? (car read-r) 'raised (format "K2 ~a: read after the kill: ~s" protocol read-r))
      (check-not-false (sync/timeout 5 writer) (format "K2 ~a: the blocked writer ends" protocol))
      (check-regexp-match #rx"killed" (format "~a" (unbox w-result)))
      (check-equal? (outcome (lambda () (flush-output cw))) (list 'value (void)) (format "K2 ~a: flush returns" protocol))
      (check-equal? (outcome (lambda () (close-output-port cw))) (list 'value (void)) (format "K2 ~a: close returns" protocol))
      (close-input-port cr) (close-output-port sw) (close-input-port sr)))

;; 9. K3: the connection is broken in the window between a live writer's
  ;; broken check and its wait. The server's transport output is a custom
  ;; port whose readiness guard, evaluated by the writer, pauses once: the
  ;; writer has done its check and has not started waiting. Meanwhile a
  ;; thread waiting for step-lock (inside ssl-set-verify!, holding auth-lock)
  ;; is killed, and a second ssl-set-verify! takes auth-lock over and breaks
  ;; the connection. The writer must still be woken.
  (for ([protocol (in-list '(tls13 tls12))])
    (define-values (c->s-in c->s-out) (make-pipe))
    (define-values (s->c-in s->c-out) (make-pipe))
    (define out-mode 'normal)
    (define hooked (make-semaphore 0))
    (define go-on (make-semaphore 0))
    (define srv-out
      (make-output-port 'srv-out
                        (guard-evt (lambda ()
                                     (case out-mode
                                       [(normal) always-evt]
                                       [(hook) (set! out-mode 'stall) (semaphore-post hooked) (semaphore-wait go-on) never-evt]
                                       [else never-evt])))
                        (lambda (bs s e nb? br?)
                          (cond
                            [(= s e) 0]
                            [(eq? out-mode 'normal) (write-bytes-avail* bs s->c-out s e)]
                            [nb? #f]
                            [else never-evt]))
                        void))
    (define sp-ch (make-channel))
    (thread (lambda ()
              (define-values (sr sw) (ports->ssl-ports c->s-in srv-out #:mode 'accept #:context (make-server-ctx protocol)))
              (channel-put sp-ch (cons sr sw))))
    (define-values (cr cw) (ports->ssl-ports s->c-in c->s-out #:mode 'connect #:context (make-client-ctx protocol)))
    (define sp (channel-get sp-ch))
    (define sr (car sp))
    (define sw (cdr sp))
    (set! out-mode 'hook)
    (define writer (thread (lambda () (outcome* (lambda () (write-bytes (make-bytes 100000 65) sw))))))
    (check-not-false (sync/timeout 5 hooked) (format "K3 ~a: writer reached the transport wait" protocol))
    (define a (thread (lambda () (with-handlers ([(lambda (e) #t) void]) (ssl-set-verify! sr #t)))))
    (sleep 0.3)
    (kill-thread a)
    (define b-ch (make-channel))
    (define b (thread (lambda () (channel-put b-ch (outcome* (lambda () (ssl-set-verify! sr #t)))))))
    (sleep 0.3)
    (semaphore-post go-on)
    (check-not-false (sync/timeout 5 writer) (format "K3 ~a: the writer ends" protocol))
    (define b-r (sync/timeout 5 b-ch))
    (check-equal? (and b-r (car b-r)) 'raised (format "K3 ~a: the taker raises: ~s" protocol b-r))
    (check-equal? (outcome (lambda () (close-output-port sw))) (list 'value (void)) (format "K3 ~a: close returns" protocol))
    (close-input-port cr) (close-output-port cw) (close-input-port sr))

  ;; 10. K4: counted in the bulk writer's writes, not in time. The transport
  ;; takes everything at once (sink), or is a pipe of 65536 bytes that the
  ;; server reads (pipe), where the bulk writer waits for room with the lock
  ;; held. A write of 16384 bytes takes some 10 to 50 microseconds, so the
  ;; bound of 1000 on average is loose; without the hand-over the small
  ;; writer does not end over the pipe.
  (for* ([protocol (in-list '(tls13 tls12))]
         [size (in-list '(16384 100000))]
         [transport (in-list '(sink pipe))])
    (define-values (c->s-in c->s-out) (make-pipe (and (eq? transport 'pipe) 65536)))
    (define-values (s->c-in s->c-out) (make-pipe))
    (define sink? #f)
    (define cli-out
      (if (eq? transport 'pipe)
          c->s-out
          (make-output-port 'cli-out always-evt
                            (lambda (bs s e nb? br?) (if sink? (- e s) (write-bytes bs c->s-out s e)))
                            void)))
    (define sp-ch (make-channel))
    (define server
      (thread (lambda ()
                (define-values (sr sw) (ports->ssl-ports c->s-in s->c-out #:mode 'accept #:context (make-server-ctx protocol)))
                (channel-put sp-ch (cons sr sw))
                (when (eq? transport 'pipe)
                  (let loop () (unless (eof-object? (read-bytes 65536 sr)) (loop)))))))
    (define-values (cr cw) (ports->ssl-ports s->c-in cli-out #:mode 'connect #:context (make-client-ctx protocol)))
    (define sp (channel-get sp-ch))
    (set! sink? #t)
    (define bulk-writes 0)
    (define bulk (thread (lambda ()
                           (define data (make-bytes size 65))
                           (let loop () (write-bytes data cw) (set! bulk-writes (add1 bulk-writes)) (loop)))))
    (define waits '())
    (define small (thread (lambda ()
                            (for ([i 200])
                              (define before bulk-writes)
                              (write-bytes #"small" cw)
                              (set! waits (cons (- bulk-writes before) waits))
                              (sleep 0)))))
    (check-not-false (sync/timeout 20 small) (format "K4 ~a ~a ~a: the other writer ends" protocol size transport))
    (kill-thread bulk)
    (kill-thread small)
    (kill-thread server)
    (define total (apply + waits))
    (check-true (<= total (* 1000 (length waits)))
                (format "K4 ~a ~a ~a: ~a bulk writes went before ~a small ones" protocol size transport total (length waits))))

  (when worker-pool
    (close-pool! worker-pool)))
