#lang racket/base
;; net/quic udp: the FFI component (udp/component/ffi.rkt) over loopback, IPv4 and IPv6: datagrams
;; both ways, the ECN mark the receiver sees for each mark sent, readiness, the local address, name
;; resolution in an OS thread, closing (also by the custodian). Needs the racket built from this
;; tree (librkttls with src/rkttls_udp.c linked in); skipped elsewhere.

(require rackunit
         net/quic/udp/util/interface
         net/quic/udp/component/ffi)

(define (receive-within sock ms)
  (and (sync/timeout (/ ms 1000) ((udp-socket-ready-evt sock)))
       (let-values ([(bs from ecn) ((udp-socket-receive sock))]) (and bs (list bs from ecn)))))

(cond
  [(not ffi-udp-available?) (printf "udp-test: skipped (no UDP functions in this Racket)\n")]
  [else
   (define udp (make-ffi-quic-udp))

   (for ([family '(4 6)])
     (test-case (format "IPv~a: datagrams and ECN marks over loopback" family)
       (define lo (if (= family 4) (bytes 127 0 0 1) (bytes-append (make-bytes 15 0) (bytes 1))))
       (define a ((quic-udp-open udp) #:family family #:ip lo))
       (define b ((quic-udp-open udp) #:family family #:ip lo))
       (define b-addr ((udp-socket-local-address b)))
       (check-equal? (udp-address-ip b-addr) lo)
       (check-true (positive? (udp-address-port b-addr)))
       (let-values ([(bs from ecn) ((udp-socket-receive b))]) (check-false bs "nothing waiting"))
       (for ([mark '(#f ect0 ect1 ce ect0)] [i (in-naturals)])
         (define msg (make-bytes (+ 1000 i) (+ 65 i)))
         (check-true ((udp-socket-send a) msg b-addr mark))
         (define got (receive-within b 1000))
         (check-equal? (and got (car got)) msg)
         (check-equal? (and got (caddr got)) mark (format "mark ~a" mark))
         (check-equal? (and got (udp-address-port (cadr got))) (udp-address-port ((udp-socket-local-address a)))))
       ((udp-socket-close a))
       ((udp-socket-close a))   ; idempotent
       (check-exn exn:fail:contract? (lambda () ((udp-socket-send a) #"x" b-addr #f)))
       ((udp-socket-close b))))

   (test-case "a datagram larger than the path is not sent"
     (define a ((quic-udp-open udp) #:family 4 #:ip (bytes 127 0 0 1)))
     (define b ((quic-udp-open udp) #:family 4 #:ip (bytes 127 0 0 1)))
     ;; larger than the IPv4 maximum: refused, reported as not sent
     (check-false ((udp-socket-send a) (make-bytes 70000) ((udp-socket-local-address b)) #f))
     ((udp-socket-close a)) ((udp-socket-close b)))

   (test-case "a socket that cannot be opened: the error says why"
     (define a ((quic-udp-open udp) #:family 4 #:ip (bytes 127 0 0 1)))
     (define port (udp-address-port ((udp-socket-local-address a))))
     (check-exn (lambda (e) (and (exn:fail:network? e) (regexp-match? #rx"(?i:in use)" (exn-message e))))
                (lambda () ((quic-udp-open udp) #:family 4 #:ip (bytes 127 0 0 1) #:port port)))
     ((udp-socket-close a)))

   (test-case "name resolution"
     (define a ((quic-udp-resolve udp) "localhost" 443 #:family 4))
     (check-equal? a (udp-address (bytes 127 0 0 1) 443))
     (check-equal? ((quic-udp-resolve udp) "::1" 8443) (udp-address (bytes-append (make-bytes 15 0) (bytes 1)) 8443))
     (check-exn exn:fail:network? (lambda () ((quic-udp-resolve udp) "127.0.0.1" 443 #:family 6))))

   (test-case "the custodian closes the socket"
     (define cust (make-custodian))
     (define s (parameterize ([current-custodian cust]) ((quic-udp-open udp) #:family 4 #:ip (bytes 127 0 0 1))))
     (custodian-shutdown-all cust)
     (check-exn exn:fail:contract? (lambda () ((udp-socket-local-address s)))))

   (test-case "addresses as text"
     (check-equal? (udp-address->string (udp-address (bytes 10 0 0 1) 53)) "10.0.0.1:53")
     (check-equal? (udp-address->string (udp-address (bytes-append (make-bytes 15 0) (bytes 1)) 443)) "[0:0:0:0:0:0:0:1]:443"))])
