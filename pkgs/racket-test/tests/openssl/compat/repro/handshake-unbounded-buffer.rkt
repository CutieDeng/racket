#lang racket/base
;; S2 (tls-proto P4): data arriving before the handshake is complete must not
;; be buffered without bound. A peer that streams plaintext application_data
;; records at a client waiting for its ServerHello could make it buffer them
;; all (memory growth, or a hang with an endless stream).
;;
;; Demonstration on the public sans-IO machine: a client that has sent its
;; ClientHello is fed N plaintext application_data records. Expected output:
;; "REJECTED at the first record" (unexpected_message), with no growth.
(require openssl/tls-machine)

(define N 2000)
(define payload (make-bytes 16000 65))
(define record (bytes-append (bytes 23 3 3 (arithmetic-shift (bytes-length payload) -8) (bitwise-and (bytes-length payload) 255)) payload))

(define-values (m0 ch _) (tls-start (make-tls-client (make-tls-config #:server-name "localhost"))))
(define before (current-memory-use))
(let loop ([m m0] [i 0])
  (define-values (m* out evs) (tls-step m (tls-input-bytes record)))
  (define fatal (for/first ([e evs] #:when (tls-fatal? e)) e))
  (cond
    [fatal (printf "REJECTED at record ~a: alert ~a, ~a\n" (add1 i) (tls-fatal-alert fatal) (tls-fatal-message fatal))
           (printf "memory growth: ~a MB\n" (quotient (- (current-memory-use) before) (* 1024 1024)))]
    [(= (add1 i) N) (printf "all ~a records buffered without rejection; memory growth ~a MB (no cap enforced)\n"
                            N (quotient (- (current-memory-use) before) (* 1024 1024)))]
    [else (loop m* (add1 i))]))
