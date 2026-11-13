#lang racket/base
;; UDP datagram sockets as QUIC needs them (ECN marks both ways, don't-fragment), as an interface: a
;; struct of procedures that a component builds (udp/component/ffi.rkt) and the caller passes
;; explicitly. Addresses are udp-address values; ECN marks are #f (not ECT), 'ect0, 'ect1 or 'ce.

(provide (struct-out quic-udp)
         (struct-out udp-socket)
         (struct-out udp-address)
         udp-address-family
         udp-address->string)

;; ip: 4 bytes (IPv4) or 16 (IPv6)
(struct udp-address (ip port) #:transparent)

(define (udp-address-family a) (if (= 4 (bytes-length (udp-address-ip a))) 4 6))

(define (udp-address->string a)
  (define ip (udp-address-ip a))
  (if (= 4 (bytes-length ip))
      (format "~a.~a.~a.~a:~a" (bytes-ref ip 0) (bytes-ref ip 1) (bytes-ref ip 2) (bytes-ref ip 3) (udp-address-port a))
      (format "[~a]:~a"
              (apply string-append
                     (for/list ([i (in-range 0 16 2)])
                       (string-append (if (zero? i) "" ":")
                                      (number->string (+ (* 256 (bytes-ref ip i)) (bytes-ref ip (add1 i))) 16))))
              (udp-address-port a))))

;; open:    (#:family 4|6 #:ip bytes-or-#f #:port n) -> udp-socket, bound (ip #f: any address, port 0: any)
;; resolve: (host port #:family [#f|4|6]) -> udp-address; raises exn:fail:network. host may be a literal.
(struct quic-udp (open resolve))

;; send:          bytes udp-address ecn -> boolean (#f: not sent: the socket buffer is full or the
;;                datagram too big for the path; to QUIC that is a lost packet)
;; receive:       -> (values bytes udp-address ecn), or (values #f #f #f) when no datagram waits
;; ready-evt:     -> an evt that is ready when receive may have a datagram
;; local-address: -> udp-address
;; close:         -> void (idempotent)
(struct udp-socket (send receive ready-evt local-address close))
