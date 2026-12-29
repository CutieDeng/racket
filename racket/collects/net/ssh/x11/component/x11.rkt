#lang racket/base
;; Connects X11 channels that a server opens to the local display.

(require "../util/x11.rkt"
         "../../crypto/util/interface.rkt"
         "../../sock/util/interface.rkt"
         "../../wire/util/codec.rkt")

(provide make-x11-forward)

;; display: x-display; cookie: the display's real cookie (bytes) or #f; dialer: for its address
;; relay: ssh-stream ssh-stream -> void
;; -> (values request-data serve): the data of the "x11-req" to send, and serve: ssh-stream -> void for each
;; channel of type "x11". A connection that does not show the made-up cookie is dropped.
(define (make-x11-forward crypto display cookie dialer relay #:single? [single? #f] #:setup-timeout [timeout 30])
  (define fake ((ssh-crypto-random-bytes crypto) 16))
  (define hex (apply string-append (for/list ([b fake]) (string-append (if (< b 16) "0" "") (number->string b 16)))))
  (define (serve channel)
    (define result
      (with-handlers ([exn:fail? (lambda (e) #f)])
        (sync/timeout timeout
                      (let ([ch (make-channel)])
                        (thread (lambda () (channel-put ch (with-handlers ([exn:fail? (lambda (e) #f)]) (read-setup (ssh-stream-in channel))))))
                        ch))))
    (define setup (and result (replace-cookie result fake cookie (ssh-crypto-equal? crypto))))
    (cond
      [setup
       (define local (with-handlers ([exn:fail? (lambda (e) ((ssh-stream-abandon channel)) (raise e))]) ((ssh-dialer-connect dialer) (display-address display))))
       (write-bytes setup (ssh-stream-out local))
       (flush-output (ssh-stream-out local))
       (relay channel local)]
      [else ((ssh-stream-abandon channel))]))
  (values (bytes-append (bool single?) (sstring COOKIE-PROTOCOL) (sstring hex) (u32 (x-display-screen display)))
          serve))

(define (read-setup in)
  (define head (read-bytes 12 in))
  (define n (and (bytes? head) (= 12 (bytes-length head)) (setup-length head)))
  (define rest (and n (if (= n 12) #"" (read-bytes (- n 12) in))))
  (and (bytes? rest) (= (bytes-length rest) (- n 12)) (bytes-append head rest)))
