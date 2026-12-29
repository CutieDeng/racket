#lang racket/base

;; The ClientHello of the openssl/rkttls client, taken from its engine: it
;; names psk_dhe_ke in psk_key_exchange_modes also when it offers no ticket,
;; since a server sends no NewSessionTicket to a client that names no mode
;; (RFC 8446 section 4.2.9); with a ticket, the extension comes once and
;; before pre_shared_key. Skipped when librkttls is not available.

(module+ test
  (require rackunit
           racket/list
           racket/runtime-path
           openssl/rkttls
           openssl/private/tls/codec)

  (define-runtime-path cert "server_crt.pem")
  (define-runtime-path key "server_key.pem")

  (define buf (make-bytes 65536))
  (define (output e)
    (let loop ([acc #""])
      (define n (rkttls-engine-output! e buf))
      (if (zero? n) acc (loop (bytes-append acc (subbytes buf 0 n))))))
  (define (input! e bs)
    (let loop ([i 0])
      (when (< i (bytes-length bs))
        (loop (+ i (rkttls-engine-input! e bs i))))))

  ;; the extensions of the ClientHello in the first flight of client engine e
  (define (client-hello-exts e)
    (rkttls-engine-handshake! e)
    (define flight (output e))
    (check-equal? (bytes-ref flight 0) CT-HANDSHAKE)
    (define raw (subbytes flight 5 (+ 5 (* 256 (bytes-ref flight 3)) (bytes-ref flight 4))))
    (check-equal? (handshake-type raw) HS-CLIENT-HELLO)
    (values flight (client-hello-extensions (decode-client-hello (handshake-body raw)))))
  (define (types exts) (map ext-type exts))
  (define (count-of t exts) (length (filter (lambda (x) (= x t)) (types exts))))

  (when rkttls-available?
    (define cctx (rkttls-client-context #:trust '() #:verify? #f))
    (define sctx (rkttls-server-context (path->string cert) (path->string key)))

    ;; no ticket yet
    (define c (rkttls-engine-client cctx #:server-name "localhost"))
    (define-values (flight exts) (client-hello-exts c))
    (check-equal? (count-of EXT-PSK-KEY-EXCHANGE-MODES exts) 1)
    (check-equal? (parse-psk-key-exchange-modes (find-ext exts EXT-PSK-KEY-EXCHANGE-MODES)) (list PSK-DHE-KE))
    (check-equal? (count-of EXT-PRE-SHARED-KEY exts) 0)

    ;; a whole handshake in memory; the client reads the server's ticket
    (define s (rkttls-engine-server sctx))
    (let loop ([to-server flight] [rounds 0])
      (input! s to-server)
      (define s-state (rkttls-engine-handshake! s))
      (input! c (output s))
      (define c-state (rkttls-engine-handshake! c))
      (define c-out (output c))
      (unless (or (and (eq? s-state 'done) (eq? c-state 'done) (zero? (bytes-length c-out))) (> rounds 10))
        (loop c-out (add1 rounds))))
    (rkttls-engine-write! s #"x")
    (input! c (output s))
    (check-equal? (rkttls-engine-read! c buf) 1)
    (rkttls-engine-free! c)
    (rkttls-engine-free! s)

    ;; with the ticket: once, before pre_shared_key (the last extension)
    (define c2 (rkttls-engine-client cctx #:server-name "localhost"))
    (define-values (flight2 exts2) (client-hello-exts c2))
    (check-equal? (count-of EXT-PSK-KEY-EXCHANGE-MODES exts2) 1)
    (check-equal? (count-of EXT-PRE-SHARED-KEY exts2) 1 "the ticket is offered")
    (check-equal? (last (types exts2)) EXT-PRE-SHARED-KEY)
    (rkttls-engine-free! c2)))

