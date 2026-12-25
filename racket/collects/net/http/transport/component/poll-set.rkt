#lang racket/base
;; A set of plaintext TCP connections that one thread polls and reads (README, "H19"): an epoll
;; (Linux) or kqueue (macOS) descriptor of its own, asked without blocking through the FFI. The
;; Racket scheduler sees only that one descriptor, and only when nothing is ready.
;;
;; Reads go to read(2), which costs less than the connection's input port. So a connection is added
;; only when its port holds no input, and its port is not read while it is in the set.
;;
;; A set for a parallel thread (README, "H20") waits in the kernel, in a second set that holds the
;; first one and something to wake it with: to wait in the Racket scheduler, a parallel thread has to
;; go over to the scheduler's OS thread and back. But a parallel thread in a foreign call cannot be
;; killed, and whoever kills it, or shuts its custodian down, waits for it with the whole place. So
;; such a wait is short, and every `check-in` milliseconds one goes to the scheduler, where the
;; thread can be killed. That is also where a set with nothing to do ends up.
;;
;; The custodian of the set may close its descriptors while another thread calls wake!. The number of a
;; closed descriptor may already name another file, so wake! looks at it and uses it under a lock that
;; the closing takes too: it then finds either its own descriptor, still open, or none.

(require ffi/unsafe/atomic
         ffi/unsafe/custodian
         ffi/unsafe/port
         ffi/unsafe/schedule
         (except-in ffi/unsafe/static ->)
         racket/fixnum
         "../util/interface.rkt")

(provide make-tcp-http-poll-set)

(define max-events 256)

;; how long a parallel thread may wait without the scheduler (ms)
(define check-in 100)

;; EINTR, and EAGAIN of Linux and of macOS: nothing was read, ask again when the set says so
(define retry-errnos '(4 11 35))

(define os (system-type 'os*))

;; -> http-poll-set, or #f where there is none. Its descriptors belong to the current custodian.
;; parallel?: for a parallel thread
(define (make-tcp-http-poll-set #:parallel? [parallel? #f])
  (define read-fd (get-ffi-obj "read" #f (_fun #:save-errno 'posix _int _bytes _size -> _ssize)))
  (define close-fd (get-ffi-obj "close" #f (_fun _int -> _int)))
  (define lock (make-uninterruptible-lock))
  ;; -> a box with fd, #f once it is closed
  (define (own! fd)
    (define b (box fd))
    (register-custodian-shutdown b (lambda (b)
                                     (uninterruptible-lock-acquire lock)
                                     (define fd (unbox b))
                                     (set-box! b #f)
                                     (uninterruptible-lock-release lock)
                                     (close-fd fd)))
    b)
  ;; (use fd) with the descriptor in b, unless it is closed
  (define (while-open b use)
    (uninterruptible-lock-acquire lock)
    (define fd (unbox b))
    (when fd (use fd))
    (uninterruptible-lock-release lock))
  (define-values (ps poll! fd-at change! make-block)
    (case os
      [(linux) (open-epoll)]
      [(macosx) (open-kqueue)]
      [else (values #f #f #f #f #f)]))
  (cond
    [(and ps (fx>= ps 0))
     (define signal! (unsafe-make-signal-received))
     (own! ps)
     (define (wait/scheduler ms wake?)
       (or (sync/timeout (/ ms 1000.0) (poll-set-evt ps poll! wake?)) 0))
     (define-values (wait! wake!)
       (cond
         [parallel?
          (define-values (block! unblock!) (make-block own! while-open))
          (define checked-in (current-inexact-monotonic-milliseconds))
          (values (lambda (ms wake?)
                    (cond
                      [(>= (- (current-inexact-monotonic-milliseconds) checked-in) check-in)
                       (begin0 (wait/scheduler ms wake?)
                               (set! checked-in (current-inexact-monotonic-milliseconds)))]
                      [(wake?) 0]
                      ;; a wake! from here on ends the wait, also when it comes before block!
                      [else (block! (inexact->exact (ceiling (min ms check-in)))) (poll!)]))
                  (lambda () (unblock!) (signal!)))]
         [else (values wait/scheduler signal!)]))
     (http-poll-set
      (lambda (in)
        (define fd (unsafe-port->socket in))
        ;; the scheduler's registration of the port, if any, would report its input too
        (when fd (unsafe-socket->semaphore fd 'remove))
        fd)
      (lambda (fd) (change! fd #t))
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
      wait!
      wake!)]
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

;; ---- the two kinds: (values descriptor poll! fd-at change! make-block)
;; poll!: -> the number of ready descriptors, 0 also on an error
;; fd-at: i -> the i-th of them; the same descriptor is in one answer of poll! at most once
;; change!: fd add? -> whether it worked
;; make-block: own! while-open -> (values block! unblock!), own! being called with each new descriptor;
;;   unblock!, which any thread may call at any time, uses one only through while-open
;;   block!: ms -> void: in the kernel, until a connection is ready, an unblock! not yet seen by a
;;   block!, or ms milliseconds; may end early. Garbage collection goes on meanwhile, so what the
;;   kernel writes to does not move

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
  (define EPOLLET #x80000000)
  (define EFD_NONBLOCK+CLOEXEC #o2004000)
  (define data-at (if (memq (system-type 'arch) '(x86_64 i386)) 4 8))
  (define size (fx+ data-at 8))
  (define events (make-bytes (* size max-events)))
  (define ps (create EPOLL_CLOEXEC))
  (define (add-to set fd events)
    (define ev (make-bytes size 0))
    (integer->integer-bytes events 4 #f (system-big-endian?) ev 0)
    (integer->integer-bytes fd 8 #f #f ev data-at)
    (eqv? 0 (ctl set EPOLL_CTL_ADD fd ev)))
  (values ps
          (lambda () (fxmax 0 (wait ps events max-events 0)))
          (lambda (i) (fd-ref events (fx+ (fx* size i) data-at)))
          (lambda (fd add?)
            (if add? (add-to ps fd EPOLLIN) (eqv? 0 (ctl ps EPOLL_CTL_DEL fd (make-bytes size)))))
          (lambda (own! while-open)
            (define eventfd (get-ffi-obj "eventfd" #f (_fun _int _int -> _int)))
            (define write-fd (get-ffi-obj "write" #f (_fun _int _bytes _size -> _ssize)))
            (define wait/block (get-ffi-obj "epoll_wait" #f (_fun #:blocking? #t _int _pointer _int _int -> _int)))
            (define one (integer->integer-bytes 1 8 #f))
            (define result (malloc 'atomic-interior size))
            (define outer (create EPOLL_CLOEXEC))
            (define waker (eventfd 0 EFD_NONBLOCK+CLOEXEC))
            (own! outer)
            (define waker-box (own! waker))
            ;; edge-triggered: a write is reported once, and the count is never read
            (unless (and (add-to outer ps EPOLLIN) (add-to outer waker (bitwise-ior EPOLLIN EPOLLET)))
              (error 'make-tcp-http-poll-set "cannot make the set to wait in"))
            (values (lambda (ms) (wait/block outer result 1 ms) (void))
                    (lambda () (while-open waker-box (lambda (fd) (write-fd fd one 8))))))))

;; struct kevent: ident (64 bits), filter (16, signed), flags (16), fflags (32), data (64), udata (64)
(define (open-kqueue)
  (define create (get-ffi-obj "kqueue" #f (_fun -> _int)))
  (define kevent (get-ffi-obj "kevent" #f (_fun _int _bytes _int _bytes _int _bytes -> _int)))
  (define EVFILT_READ -1)
  (define EV_ADD 1)
  (define EV_DELETE 2)
  (define EVFILT_USER -10)
  (define EV_CLEAR #x20)
  (define NOTE_TRIGGER #x01000000)
  (define size 32)
  (define no-time (make-bytes 16 0))
  (define events (make-bytes (* size max-events)))
  (define ps (create))
  (define (change set ident filter flags [fflags 0])
    (define ev (make-bytes size 0))
    (integer->integer-bytes ident 8 #f #f ev 0)
    (integer->integer-bytes filter 2 #t #f ev 8)
    (integer->integer-bytes flags 2 #f #f ev 10)
    (integer->integer-bytes fflags 4 #f #f ev 12)
    (eqv? 0 (kevent set ev 1 #"" 0 no-time)))
  (values ps
          (lambda () (fxmax 0 (kevent ps #"" 0 events max-events no-time)))
          (lambda (i) (fd-ref events (fx* size i)))
          (lambda (fd add?) (change ps fd EVFILT_READ (if add? EV_ADD EV_DELETE)))
          (lambda (own! while-open)
            (define kevent/block (get-ffi-obj "kevent" #f (_fun #:blocking? #t _int _pointer _int _pointer _int _pointer -> _int)))
            (define result (malloc 'atomic-interior size))
            (define timeout (malloc 'atomic-interior 16))
            (define outer (create))
            (define outer-box (own! outer))
            ;; EV_CLEAR: a trigger is reported once
            (unless (and (change outer ps EVFILT_READ EV_ADD) (change outer 0 EVFILT_USER (bitwise-ior EV_ADD EV_CLEAR)))
              (error 'make-tcp-http-poll-set "cannot make the set to wait in"))
            (values (lambda (ms)
                      (ptr-set! timeout _int64 0 (quotient ms 1000))
                      (ptr-set! timeout _int64 1 (* 1000000 (remainder ms 1000)))
                      (kevent/block outer #f 0 result 1 timeout)
                      (void))
                    (lambda ()
                      (while-open outer-box (lambda (fd) (change fd 0 EVFILT_USER 0 NOTE_TRIGGER))))))))
