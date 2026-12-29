#lang racket/base

;; A handshake on the open connection -- a server's client-authentication
;; request (ssl-try-verify!: TLS 1.3 post-handshake authentication), or a
;; TLS 1.2 client's renegotiation after a HelloRequest -- waits for the
;; peer's next flight. The peer may send application data ahead of it, and
;; the waiting thread takes that in for the application, up to 16 MiB of
;; unread data. This file is about how such a wait ends when the flight
;; does not come:
;;
;; - with 16 MiB queued, the wait ends with an error and a fatal alert (it
;;   does not go on to wait for the application to read: behind the unread
;;   data it could see neither the flight nor the end of the transport);
;;   the queued data stays readable, and then readers get the error;
;; - below that, the end of the transport ends it with an error.
;;
;; Both for the blocking forms (ssl-try-verify!, a blocking write of the
;; renegotiating client) and for the client's non-blocking write, which
;; reports "not now" while the handshake runs and must raise in the same
;; two situations instead of reporting "not now" forever.
;;
;; The peer is the sans-IO machine on the raw pipe ends: it completes the
;; first handshake, then sends application data and never answers.

(require rackunit
         racket/file
         racket/port
         racket/runtime-path
         openssl
         openssl/tls-machine
         (only-in openssl/private/rktcrypto-x509 pem->der-list pem->private-key))

(define-runtime-path server-crt "server_crt.pem")
(define-runtime-path server-key "server_key.pem")
(define pem (collection-file-path "test.pem" "openssl"))
(define (server-ctx)
  (define ctx (ssl-make-server-context 'auto))
  (ssl-load-certificate-chain! ctx pem)
  (ssl-load-private-key! ctx pem)
  ctx)

(define PIPE 65536)
(define MiB (* 1024 1024))

;; the transport: the peer's ends and the victim's ends
(struct link (to-victim from-victim victim-in victim-out))
(define (make-link)
  (define-values (victim-in to-victim) (make-pipe PIPE))
  (define-values (from-victim victim-out) (make-pipe PIPE))
  (link to-victim from-victim victim-in victim-out))

;; the peer's side of the first handshake -> the open machine
(define (peer-handshake m L)
  (let loop ([m m] [input (tls-input-bytes #"")])
    (define-values (m* out evs) (tls-step m input))
    (write-bytes out (link-to-victim L))
    (cond
      [(eq? (machine-phase m*) 'open) m*]
      [(eq? (machine-phase m*) 'awaiting-decision) (loop m* (tls-input-decide (tls-accept #f)))]
      [else
       (define buf (make-bytes 16384))
       (define n (read-bytes-avail! buf (link-from-victim L)))
       (loop m* (tls-input-bytes (subbytes buf 0 n)))])))

;; send application data until `total` bytes went out or a transport write
;; makes no progress for `stall` seconds -> (values machine sent)
(define (flood m L total stall)
  (define chunk (make-bytes 16384 65))
  (let loop ([m m] [sent 0])
    (cond
      [(>= sent total) (values m sent)]
      [else
       (define-values (m* rec evs) (tls-step m (tls-input-send chunk)))
       (define ok?
         (let wloop ([off 0])
           (or (= off (bytes-length rec))
               (let ([n (sync/timeout stall (write-bytes-avail-evt rec (link-to-victim L) off))])
                 (and n (wloop (+ off n)))))))
       (if ok? (loop m* (+ sent (bytes-length chunk))) (values m sent))])))

;; what the victim has sent meanwhile, as the peer's machine sees it -> events
(define (peer-events m L)
  (let loop ([m m] [acc '()])
    (define buf (make-bytes 65536))
    (define n (sync/timeout 1 (read-bytes-avail!-evt buf (link-from-victim L))))
    (cond
      [(and (exact-integer? n) (> n 0))
       (define-values (m* out evs) (tls-step m (tls-input-bytes (subbytes buf 0 n))))
       (if (eq? (machine-phase m*) 'awaiting-decision)
           acc
           (loop m* (append acc evs)))]
      [else acc])))
(define (fatal-alert evs)
  (for/first ([e (in-list evs)] #:when (tls-fatal? e)) (list (tls-fatal-alert e) (tls-fatal-sent? e))))

;; run the victim's part in a thread -> (values thread outcome-channel);
;; the outcome is the thunk's result or the exception it raised
(define (run-victim thunk)
  (define ch (make-channel))
  (values (thread (lambda ()
                    (channel-put ch (with-handlers ([(lambda (e) #t) (lambda (e) (if (exn? e) e (list 'raised e)))])
                                      (thunk)))))
          ch))
(define (outcome->string o)
  (cond [(exn? o) (exn-message o)] [(not o) "no outcome (still waiting)"] [else (format "~s" o)]))

;; read the victim's port to its end -> (list count 'eof) or (list count 'raised message)
(define (read-to-end r)
  (define buf (make-bytes 65536))
  (define ch (make-channel))
  (define th
    (thread (lambda ()
              (channel-put ch
                           (let loop ([count 0])
                             (define n (with-handlers ([exn:fail? (lambda (e) e)]) (read-bytes-avail! buf r)))
                             (cond
                               [(exn? n) (list count 'raised (exn-message n))]
                               [(eof-object? n) (list count 'eof)]
                               [else (loop (+ count n))]))))))
  (begin0 (or (sync/timeout 30 ch) '(#f timeout))
    (kill-thread th)))

;; ---- a server waiting in ssl-try-verify! (TLS 1.3) ----
;; -> (values sent outcome peer-events victim-input-port)
(define (server-victim total close?)
  (define L (make-link))
  (define ports (make-channel))
  (define-values (th outcome)
    (run-victim (lambda ()
                  (define-values (r w) (ports->ssl-ports (link-victim-in L) (link-victim-out L)
                                                         #:mode 'accept #:context (server-ctx)))
                  (channel-put ports r)
                  (ssl-try-verify! r #t)
                  'returned)))
  (define m (peer-handshake (make-tls-client (make-tls-config #:server-name "localhost")) L))
  (define r (channel-get ports))
  (define-values (m* sent) (flood m L total 2))
  (when close? (close-output-port (link-to-victim L)))
  (define o (sync/timeout 15 outcome))
  (define evs (peer-events m* L))
  (kill-thread th)
  (values sent o evs r))

;; ---- a TLS 1.2 client that answered a HelloRequest and then writes ----
;; mode: 'blocking (write-bytes) or 'nonblocking (write-bytes-avail*, again
;; and again while it reports that nothing was written)
;; -> (values sent outcome peer-events)
(define (client-victim mode total close?)
  (define L (make-link))
  (define ready (make-channel))
  (define-values (th outcome)
    (run-victim (lambda ()
                  (define-values (r w) (ports->ssl-ports (link-victim-in L) (link-victim-out L)
                                                         #:mode 'connect #:context (ssl-make-client-context 'tls12)))
                  (channel-put ready 'connected)
                  ;; the byte comes with the HelloRequest: the client is renegotiating afterwards
                  (read-bytes 1 r)
                  (channel-put ready 'go)
                  (case mode
                    [(blocking) (write-bytes #"data" w) (flush-output w) 'wrote]
                    [else
                     (let loop ()
                       (define n (write-bytes-avail* #"data" w))
                       (cond
                         [(and n (positive? n)) (list 'wrote n)]
                         [else (sleep 0) (loop)]))]))))
  (define m
    (peer-handshake (make-tls-server (make-tls-config #:versions '(tls12)
                                                      #:identity (cons (pem->der-list (file->bytes server-crt))
                                                                       (pem->private-key (file->bytes server-key)))))
                    L))
  ;; the HelloRequest goes out when the client's first handshake is over on
  ;; its side too
  (channel-get ready)
  (define-values (m1 hello-request evs1) (tls-step m (tls-input-request-client-auth #f)))
  (define-values (m2 one-byte evs2) (tls-step m1 (tls-input-send #"x")))
  (write-bytes (bytes-append hello-request one-byte) (link-to-victim L))
  (channel-get ready)
  (define-values (m* sent) (flood m2 L total 2))
  (when close? (close-output-port (link-to-victim L)))
  (define o (sync/timeout 15 outcome))
  (define evs (peer-events m* L))
  (kill-thread th)
  (values sent o evs))

(define overflow-rx #rx"too much unread application data")

(module+ test
  ;; ---- ssl-try-verify!, the peer sends past the bound and stays connected ----
  (let-values ([(sent o evs r) (server-victim (* 48 MiB) #f)])
    (check-true (< (* 15 MiB) sent (* 18 MiB)) (format "sent ~a bytes" sent))
    (check-pred exn:fail? o (outcome->string o))
    (check-regexp-match overflow-rx (outcome->string o))
    (check-equal? (fatal-alert evs) '(80 #f) "the peer received a fatal internal_error alert")
    ;; the data taken in is still there for a reader; after it, the error
    (define end (read-to-end r))
    (check-true (and (car end) (<= (* 16 MiB) (car end) sent)) (format "read ~s" end))
    (check-equal? (cadr end) 'raised)
    (check-regexp-match overflow-rx (caddr end)))

  ;; ---- ssl-try-verify!, the peer closes the transport below the bound ----
  (let-values ([(sent o evs r) (server-victim (* 2 MiB) #t)])
    (check-equal? sent (* 2 MiB))
    (check-pred exn:fail? o (outcome->string o))
    (check-regexp-match #rx"closed the connection before authenticating" (outcome->string o)))

  ;; ---- the renegotiating TLS 1.2 client's write ----
  (for ([mode (in-list '(blocking nonblocking))])
    ;; past the bound, the peer stays connected
    (let-values ([(sent o evs) (client-victim mode (* 48 MiB) #f)])
      (check-true (< (* 15 MiB) sent (* 18 MiB)) (format "~a: sent ~a bytes" mode sent))
      (check-pred exn:fail:network? o (format "~a: ~a" mode (outcome->string o)))
      (check-regexp-match overflow-rx (outcome->string o))
      (check-equal? (fatal-alert evs) '(80 #f) (format "~a: the peer received a fatal internal_error alert" mode)))
    ;; below the bound, the peer closes the transport: with some data
    ;; ahead of the end, and with none
    (for ([total (in-list (list MiB 0))])
      (let-values ([(sent o evs) (client-victim mode total #t)])
        (check-equal? sent total)
        (check-pred exn:fail:network? o (format "~a, ~a bytes then EOF: ~a" mode total (outcome->string o)))
        (check-regexp-match #rx"unexpected EOF from peer during the handshake" (outcome->string o))))))
