#lang racket/base
;; quic-udp (udp/util/interface.rkt) on the UDP functions of librkttls (racket/src/rkttls/src/
;; rkttls_udp.c, declared in its include/rkttls.h): POSIX datagram sockets that carry ECN marks and
;; set don't-fragment, which racket/udp cannot. Waiting is unsafe-fd->evt; name resolution
;; (getaddrinfo blocks) runs in an OS thread when the runtime has them.

(require ffi/unsafe
         ffi/unsafe/define
         ffi/unsafe/port
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         ffi/unsafe/os-thread
         ffi/unsafe/os-async-channel
         "../util/interface.rkt")

(provide make-ffi-quic-udp
         ffi-udp-available?)

(define lib (ffi-lib #f))
(define-ffi-definer define-udp lib #:default-make-fail make-not-available)

(define ffi-udp-available? (and (get-ffi-obj 'rkttls_udp_open lib _fpointer (lambda () #f)) #t))

(define RKTTLS_UDP_AGAIN -100000)
(define-udp rkttls_udp_open (_fun _int _bytes _int -> _int))
(define-udp rkttls_udp_local (_fun _int _bytes (port : (_ptr o _int)) -> (r : _int) -> (values r port)))
(define-udp rkttls_udp_set_ecn (_fun _int _int _int -> _int))
(define-udp rkttls_udp_send (_fun _int _int _bytes _int _bytes _size -> _long))
(define-udp rkttls_udp_recv (_fun _int _bytes _size _bytes (family : (_ptr o _int)) (port : (_ptr o _int)) (ecn : (_ptr o _int))
                                  -> (r : _long) -> (values r family port ecn)))
(define-udp rkttls_udp_close (_fun _int -> _int))
(define-udp rkttls_udp_resolve (_fun _bytes/nul-terminated _int _int _bytes (family : (_ptr o _int))
                                     -> (r : _int) -> (values r family)))
(define-udp rkttls_udp_strerror (_fun _long -> _bytes/nul-terminated))
(define-udp rkttls_udp_resolve_strerror (_fun _int -> _bytes/nul-terminated))

(define (c-string b) (bytes->string/utf-8 b #\uFFFD))

(define (net-error who fmt . args)
  (raise (exn:fail:network (format "~a: ~a" who (apply format fmt args)) (current-continuation-marks))))

(define (ecn->int e) (case e [(ect0) 2] [(ect1) 1] [(ce) 3] [else 0]))
(define int->ecn (vector #f 'ect1 'ect0 'ce))

(define (make-ffi-quic-udp)
  (unless ffi-udp-available?
    (raise (exn:fail:unsupported "make-ffi-quic-udp: the UDP functions of librkttls are not in this Racket"
                                 (current-continuation-marks))))
  (quic-udp open-socket resolve))

;; fd: #f once closed. buffer: one datagram. ecn: the mark set on the socket.
(struct state ([fd #:mutable] family buffer [ecn #:mutable] [unregister #:mutable]))

(define (open-socket #:family [family 4] #:ip [ip #f] #:port [port 0])
  (unless (memv family '(4 6)) (raise-argument-error 'open "(or/c 4 6)" family))
  (define addr (or ip (make-bytes (if (= family 4) 4 16) 0)))
  (unless (= (bytes-length addr) (if (= family 4) 4 16)) (raise-argument-error 'open "an address of the family" ip))
  (define st (state #f family (make-bytes 65536) 0 #f))
  (define result   ; the descriptor, or the error
    (call-as-atomic
     (lambda ()
       (define fd (rkttls_udp_open family addr port))
       (when (>= fd 0)
         (set-state-fd! st fd)
         (register-finalizer-and-custodian-shutdown
          st (lambda (st) (close!/atomic st))
          #:custodian-available (lambda (unregister) (set-state-unregister! st unregister))))
       fd)))
  (unless (>= result 0)
    (net-error 'udp-open "cannot open a socket on ~a: ~a" (udp-address->string (udp-address addr port))
               (c-string (rkttls_udp_strerror result))))
  (udp-socket (lambda (bs to ecn) (send st bs to ecn))
              (lambda () (receive st))
              (lambda () (ready-evt st))
              (lambda () (local-address st))
              (lambda () (close! st))))

(define (live-fd who st)
  (or (state-fd st) (raise-arguments-error who "socket closed")))

(define (send st bs to ecn)
  (call-as-atomic
   (lambda ()
     (define fd (live-fd 'send st))
     (define e (ecn->int ecn))
     (unless (= e (state-ecn st))
       (rkttls_udp_set_ecn fd (state-family st) e)
       (set-state-ecn! st e))
     (define r (rkttls_udp_send fd (udp-address-family to) (udp-address-ip to) (udp-address-port to)
                                bs (bytes-length bs)))
     (= r (bytes-length bs)))))

(define (receive st)
  (call-as-atomic
   (lambda ()
     (define fd (live-fd 'receive st))
     (define ip (make-bytes 16))
     (let loop ([tries 0])
       (define-values (n family port ecn) (rkttls_udp_recv fd (state-buffer st) (bytes-length (state-buffer st)) ip))
       (cond
         [(>= n 0)
          (values (subbytes (state-buffer st) 0 n)
                  (udp-address (if (= family 4) (subbytes ip 0 4) ip) port)
                  (vector-ref int->ecn (bitwise-and ecn 3)))]
         [(or (= n RKTTLS_UDP_AGAIN) (>= tries 16)) (values #f #f #f)]
         ;; an ICMP error reported on the socket, or a datagram too long: skip it
         [else (loop (add1 tries))])))))

(define (ready-evt st)
  (define fd (live-fd 'ready-evt st))
  (or (unsafe-fd->evt fd 'read) never-evt))

(define (local-address st)
  (define ip (make-bytes 16))
  (define-values (family port) (rkttls_udp_local (live-fd 'local-address st) ip))
  (udp-address (if (= family 4) (subbytes ip 0 4) ip) port))

(define (close!/atomic st)
  (define fd (state-fd st))
  (when fd
    (set-state-fd! st #f)
    (unsafe-fd->evt fd 'remove)   ; the evt for this fd number is dropped before the number is reused
    (rkttls_udp_close fd)))

(define (close! st)
  (call-as-atomic (lambda () (close!/atomic st)))
  (define unregister (state-unregister st))
  (when unregister
    (set-state-unregister! st #f)
    (unregister st)))

;; getaddrinfo, in an OS thread when there are OS threads, so other Racket threads keep running
(define (resolve host port #:family [family #f])
  (define fam (case family [(4) 4] [(6) 6] [else 0]))
  (define host-bytes (string->bytes/utf-8 host))
  (define (lookup)
    (define ip (make-bytes 16))
    (define-values (r f) (rkttls_udp_resolve host-bytes port fam ip))
    (list r f ip))
  (define result
    (cond
      [(os-thread-enabled?)
       (define ch (make-os-async-channel))
       (call-in-os-thread (lambda () (os-async-channel-put ch (lookup))))
       (sync ch)]
      [else (lookup)]))
  (define-values (r f ip) (apply values result))
  (unless (zero? r)
    (net-error 'resolve "~a: ~a" host (c-string (rkttls_udp_resolve_strerror r))))
  (udp-address (if (= f 4) (subbytes ip 0 4) ip) port))
