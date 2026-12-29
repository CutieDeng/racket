#lang racket/base

;; Session tickets and the 2-byte length fields they travel in.
;;
;; A server's ticket holds the client's certificate list, so its size
;; follows what the client sent: a ticket that does not fit the
;; NewSessionTicket message is not issued, and the handshake completes
;; (TLS 1.3: no NewSessionTicket; TLS 1.2: an empty one, RFC 5077 §3.3).
;; A client neither keeps nor offers a ticket above SESSION-TICKET-MAX, so
;; a ticket is never the reason a ClientHello cannot be built. An encoding
;; that still overflows a length field is a TLS failure (internal_error),
;; not a plain exn:fail out of tls-step.

(require rackunit
         racket/file
         racket/runtime-path
         openssl/private/tls/machine
         (only-in openssl/private/tls/codec vec tls-failure? tls-failure-alert ALERT-INTERNAL-ERROR)
         openssl/private/rktcrypto-x509)

(define-runtime-path fixtures "..")
(define (fixture n) (file->bytes (build-path fixtures n)))
(define server-ders (pem->der-list (fixture "server_crt.pem")))
(define server-key (pem->private-key (fixture "server_key.pem")))
(define client-ders (pem->der-list (fixture "client_crt.pem")))
(define client-key (pem->private-key (fixture "client_key.pem")))
(define junk-der (car (pem->der-list (fixture "server_crt2.pem"))))
(define ticket-key (make-bytes 32 5))
;; the largest ticket a client keeps or offers (codec.rkt)
(define SESSION-TICKET-MAX (dynamic-require 'openssl/private/tls/codec 'SESSION-TICKET-MAX (lambda () 32768)))

;; a client identity whose certificate list is the leaf plus `n` unused certificates
(define (client-identity n) (cons (append client-ders (for/list ([i n]) junk-der)) client-key))
(define (chain-bytes n) (for/sum ([d (in-list (car (client-identity n)))]) (bytes-length d)))

;; run two machines against each other, accepting every identity, until
;; nothing moves; -> (values client server client-events server-events).
;; Nothing here catches exceptions: a step that raises fails the test.
(define (complete c s)
  (let loop ([c c] [s s] [c-in #""] [s-in #""] [c-evs '()] [s-evs '()] [first? #t])
    (define (decide m)
      (if (eq? (machine-phase m) 'awaiting-decision)
          (tls-step m (tls-input-decide (tls-accept #t)))
          (values m #"" '())))
    (cond
      [(and (not first?) (zero? (bytes-length c-in)) (zero? (bytes-length s-in))
            (not (eq? (machine-phase c) 'awaiting-decision)) (not (eq? (machine-phase s) 'awaiting-decision)))
       (values c s c-evs s-evs)]
      [else
       (define-values (c1 c-out1 c-ev1) (tls-step c (tls-input-bytes c-in)))
       (define-values (c2 c-out2 c-ev2) (decide c1))
       (define-values (s1 s-out1 s-ev1) (tls-step s (tls-input-bytes (bytes-append s-in c-out1 c-out2))))
       (define-values (s2 s-out2 s-ev2) (decide s1))
       (loop c2 s2 (bytes-append s-out1 s-out2) #"" (append c-evs c-ev1 c-ev2) (append s-evs s-ev1 s-ev2) #f)])))
(define (find-event pred evs) (for/first ([e (in-list evs)] #:when (pred e)) e))
(define (fatal-alerts evs) (map tls-fatal-alert (filter tls-fatal? evs)))

(define (client-cfg version n #:session [session #f])
  (make-tls-config #:versions (list version) #:server-name "localhost" #:identity (client-identity n) #:session session))
(define (server-cfg version)
  (make-tls-config #:versions (list version) #:identity (cons server-ders server-key)
                   #:client-cert 'request #:ticket-key ticket-key))

;; -> (values client-events server-events) of a full handshake with an n-certificate tail
(define (handshake version n)
  (define-values (c s c-evs s-evs) (complete (make-tls-client (client-cfg version n)) (make-tls-server (server-cfg version))))
  (check-equal? (machine-phase c) 'open (format "~a, ~a extra certificates: client" version n))
  (check-equal? (machine-phase s) 'open (format "~a, ~a extra certificates: server" version n))
  (check-equal? (fatal-alerts (append c-evs s-evs)) '())
  (check-equal? (length (tls-established-peer-certs (find-event tls-established? s-evs))) (+ 1 n))
  (values c-evs s-evs))

(for ([version (in-list '(tls13 tls12))])
  ;; a small list: a ticket is issued, kept, and resumes
  (let-values ([(c-evs s-evs) (handshake version 2)])
    (define nst (find-event tls-session-ticket? c-evs))
    (check-true (tls-session-ticket? nst) (format "~a: ticket for a small certificate list" version))
    (define-values (c s c-evs2 s-evs2)
      (complete (make-tls-client (client-cfg version 2 #:session (tls-session-ticket-session nst)))
                (make-tls-server (server-cfg version))))
    (check-true (tls-established-resumed? (find-event tls-established? s-evs2)) (format "~a: resumed" version)))

  ;; (A) a list past 64 KiB: the server's ticket would not fit its length
  ;; field. The handshake completes and the client gets no session.
  (check-true (> (chain-bytes 80) 65535))
  (let-values ([(c-evs s-evs) (handshake version 80)])
    (check-false (find-event tls-session-ticket? c-evs) (format "~a: no session from an oversized ticket" version)))

  ;; a list that makes a ticket between SESSION-TICKET-MAX and 64 KiB: the
  ;; server issues it (it fits), the client does not keep it
  (check-true (< SESSION-TICKET-MAX (chain-bytes 40) 60000))
  (let-values ([(c-evs s-evs) (handshake version 40)])
    (check-false (find-event tls-session-ticket? c-evs) (format "~a: a ticket above SESSION-TICKET-MAX is not kept" version))))

;; (B) a session handed to a client with a ticket that cannot be offered:
;; the ClientHello is built without it, and the handshake is a full one
(define (start-with session)
  (define-values (m out evs) (tls-start (make-tls-client (make-tls-config #:server-name "h" #:session session))))
  (check-equal? (fatal-alerts evs) '())
  (check-equal? (machine-phase m) 'handshake)
  out)
(define plain-hello-length (bytes-length (start-with #f)))
(for ([size (in-list (list 65535 65000 (add1 SESSION-TICKET-MAX)))])
  (define big (make-bytes size 2))
  (check-true (< (bytes-length (start-with (tls-session13 #x1301 (make-bytes 32 1) big (current-inexact-milliseconds) 0 7200 #f "h" '())))
                 (+ plain-hello-length 100))
              (format "TLS 1.3 session, ~a-byte ticket" size))
  (check-true (< (bytes-length (start-with (tls-session12 big (make-bytes 48 1) #xC02F #t #f "h" '())))
                 (+ plain-hello-length 100))
              (format "TLS 1.2 session, ~a-byte ticket" size)))
;; a ticket at the bound is offered
(let ([ok (make-bytes SESSION-TICKET-MAX 2)])
  (check-true (> (bytes-length (start-with (tls-session13 #x1301 (make-bytes 32 1) ok (current-inexact-milliseconds) 0 7200 #f "h" '())))
                 SESSION-TICKET-MAX))
  (check-true (> (bytes-length (start-with (tls-session12 ok (make-bytes 48 1) #xC02F #t #f "h" '())))
                 SESSION-TICKET-MAX)))
;; an oversized TLS 1.3 session does not leave its suite reordered or a PSK
;; expected: the server's full handshake is accepted
(let ()
  (define big (tls-session13 #x1303 (make-bytes 32 1) (make-bytes 65535 2) (current-inexact-milliseconds) 0 7200 #f "localhost" '()))
  (define-values (c s c-evs s-evs)
    (complete (make-tls-client (make-tls-config #:server-name "localhost" #:session big))
              (make-tls-server (make-tls-config #:identity (cons server-ders server-key)))))
  (check-equal? (machine-phase c) 'open)
  (check-false (tls-established-resumed? (find-event tls-established? c-evs))))

;; (C) a length field that overflows while a message is encoded is a TLS
;; failure: `vec` raises tls-failure (internal_error), and tls-step reports
;; a tls-fatal event instead of raising
(check-exn (lambda (e) (and (tls-failure? e) (= (tls-failure-alert e) ALERT-INTERNAL-ERROR)))
           (lambda () (vec 2 (make-bytes 65536 0))))
(let ()
  ;; 300 ALPN names of 255 bytes do not fit the extension's 2-byte list length
  (define-values (m out evs)
    (tls-start (make-tls-client (make-tls-config #:server-name "h" #:alpn (for/list ([i 300]) (make-bytes 255 97))))))
  (check-equal? (fatal-alerts evs) (list ALERT-INTERNAL-ERROR))
  (check-equal? (machine-phase m) 'closed))
