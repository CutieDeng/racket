#lang racket/base
;; A set of plaintext TCP connections that one thread polls and reads (README, "H19"): an epoll
;; (Linux) or kqueue (macOS) descriptor of its own, asked without blocking through the FFI. The
;; Racket scheduler sees only that one descriptor, and only when nothing is ready.
;;
;; Reads go to read(2), not to the connection's input port: after a read that took all there was, a
;; TCP port skips its next system call until the scheduler's own poll reports input (README, "H15"),
;; and here that poll does not run. So a connection is added only when its port holds no input, and
;; its port is not read while it is in the set.

(require ffi/unsafe/custodian
         ffi/unsafe/port
         ffi/unsafe/schedule
         (except-in ffi/unsafe/static ->)
         racket/fixnum
         "../util/interface.rkt")

(provide make-tcp-http-poll-set)

(define max-events 256)

;; EINTR, and EAGAIN of Linux and of macOS: nothing was read, ask again when the set says so
(define retry-errnos '(4 11 35))

(define os (system-type 'os*))

;; -> http-poll-set, or #f where there is none. Its descriptor belongs to the current custodian.
(define (make-tcp-http-poll-set)
  (define read-fd (get-ffi-obj "read" #f (_fun #:save-errno 'posix _int _bytes _size -> _ssize)))
  (define close-fd (get-ffi-obj "close" #f (_fun _int -> _int)))
  (define-values (ps poll! fd-at change!)
    (case os
      [(linux) (open-epoll)]
      [(macosx) (open-kqueue)]
      [else (values #f #f #f #f)]))
  (cond
    [(and ps (fx>= ps 0))
     (define signal! (unsafe-make-signal-received))
     (register-custodian-shutdown (box ps) (lambda (b) (close-fd (unbox b))))
     (http-poll-set
      (lambda (in)
        (define fd (unsafe-port->socket in))
        (and fd
             (begin
               ;; the scheduler's registration of the port, if any, would report its input too
               (unsafe-socket->semaphore fd 'remove)
               (change! fd #t))
             fd))
      (lambda (fd) (change! fd #f) (void))
      poll!
      fd-at
      (lambda (fd buf)
        (define n (read-fd fd buf (bytes-length buf)))
        (cond
          [(fx> n 0) n]
          [(fx= n 0) eof]
          [(memv (saved-errno) retry-errnos) 0]
          [else 'error]))
      (lambda (wake?) (poll-set-evt ps poll! wake?))
      signal!)]
    [else #f]))

;; ready when a connection is, or when (wake?): the result is the number of ready connections
(struct poll-set-evt (ps poll! wake?)
  #:authentic #:sealed
  #:property prop:evt
  (unsafe-poller
   (lambda (self wakeups)
     (define n ((poll-set-evt-poll! self)))
     (cond
       [(or (fx> n 0) ((poll-set-evt-wake? self))) (values (list n) #f)]
       [else
        (when wakeups (unsafe-poll-ctx-fd-wakeup wakeups (poll-set-evt-ps self) 'read))
        (values #f self)]))))

;; ---- the two kinds: (values descriptor poll! fd-at change!)
;; poll!: -> the number of ready descriptors, 0 also on an error
;; fd-at: i -> the i-th of them; the same descriptor is in one answer of poll! at most once
;; change!: fd add? -> whether it worked

;; the low 32 bits of a descriptor stored little-endian at o; a descriptor is positive and small
(define (fd-ref bs o)
  (fxior (bytes-ref bs o) (fxlshift (bytes-ref bs (fx+ o 1)) 8)
         (fxlshift (bytes-ref bs (fx+ o 2)) 16) (fxlshift (bytes-ref bs (fx+ o 3)) 24)))

;; struct epoll_event: events (32 bits), then 64 bits that the kernel gives back as they are, which
;; are not aligned on x86
(define (open-epoll)
  (define create (get-ffi-obj "epoll_create1" #f (_fun _int -> _int)))
  (define ctl (get-ffi-obj "epoll_ctl" #f (_fun _int _int _int _bytes -> _int)))
  (define wait (get-ffi-obj "epoll_wait" #f (_fun _int _bytes _int _int -> _int)))
  (define EPOLL_CLOEXEC #o2000000)
  (define EPOLL_CTL_ADD 1)
  (define EPOLL_CTL_DEL 2)
  (define EPOLLIN 1)
  (define data-at (if (memq (system-type 'arch) '(x86_64 i386)) 4 8))
  (define size (fx+ data-at 8))
  (define events (make-bytes (* size max-events)))
  (define ps (create EPOLL_CLOEXEC))
  (values ps
          (lambda () (fxmax 0 (wait ps events max-events 0)))
          (lambda (i) (fd-ref events (fx+ (fx* size i) data-at)))
          (lambda (fd add?)
            (define ev (make-bytes size 0))
            (integer->integer-bytes EPOLLIN 4 #f (system-big-endian?) ev 0)
            (integer->integer-bytes fd 8 #f #f ev data-at)
            (eqv? 0 (ctl ps (if add? EPOLL_CTL_ADD EPOLL_CTL_DEL) fd ev)))))

;; struct kevent: ident (64 bits), filter (16, signed), flags (16), fflags (32), data (64), udata (64)
(define (open-kqueue)
  (define create (get-ffi-obj "kqueue" #f (_fun -> _int)))
  (define kevent (get-ffi-obj "kevent" #f (_fun _int _bytes _int _bytes _int _bytes -> _int)))
  (define EVFILT_READ -1)
  (define EV_ADD 1)
  (define EV_DELETE 2)
  (define size 32)
  (define no-time (make-bytes 16 0))
  (define events (make-bytes (* size max-events)))
  (define ps (create))
  (values ps
          (lambda () (fxmax 0 (kevent ps #"" 0 events max-events no-time)))
          (lambda (i) (fd-ref events (fx* size i)))
          (lambda (fd add?)
            (define ev (make-bytes size 0))
            (integer->integer-bytes fd 8 #f #f ev 0)
            (integer->integer-bytes EVFILT_READ 2 #t #f ev 8)
            (integer->integer-bytes (if add? EV_ADD EV_DELETE) 2 #f #f ev 10)
            (eqv? 0 (kevent ps ev 1 #"" 0 no-time)))))
