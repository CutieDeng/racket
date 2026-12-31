
(load-relative "loadtest.rktl")

(Section 'tcp-wait)

;; Waiting for TCP input, where the OS-level registration of a socket
;; can outlive a single wait. Every wait is limited, so that a lost
;; wakeup is a test failure instead of a hang.

(require racket/tcp
         racket/port
         (only-in racket/file make-temporary-file)
         (only-in ffi/unsafe
                  ffi-lib get-ffi-obj _fun _ptr _int _pointer ->)
         ffi/unsafe/atomic
         ffi/unsafe/port)

(define wait-limit 20)

(define (tcp-pair)
  (define l (tcp-listen 0 5 #t "127.0.0.1"))
  (define-values (la lp ra rp) (tcp-addresses l #t))
  (define-values (ci co) (tcp-connect "127.0.0.1" lp))
  (define-values (si so) (tcp-accept l))
  (tcp-close l)
  (values ci co si so))

(define (send o bstr)
  (write-bytes bstr o)
  (flush-output o))

;; runs `thunk` in a thread; the result is a thunk for its result,
;; or 'timeout
(define (in-thread thunk)
  (define result (box 'timeout))
  (define t (thread (lambda () (set-box! result (thunk)))))
  (lambda ()
    (sync/timeout wait-limit t)
    (unbox result)))

(define (let-block)
  (sync (system-idle-evt)))

;; returns the descriptors of a master and a slave, or two #fs; `openpty`
;; is #f if there are no pseudo-terminals
(define openpty
  (for/or ([lib (in-list (if (eq? 'windows (system-type))
                             '()
                             '(#f "libutil")))])
    (define l (ffi-lib lib '("1" #f) #:fail (lambda () #f)))
    (and l
         (get-ffi-obj "openpty" l
                      (_fun (m : (_ptr o _int)) (s : (_ptr o _int))
                            (_pointer = #f) (_pointer = #f) (_pointer = #f)
                            -> (r : _int)
                            -> (if (zero? r) (values m s) (values #f #f)))
                      (lambda () #f)))))

;; writes until the OS doesn't take more
(define (fill o)
  (define big (make-bytes 65536 1))
  ;; the buffers of the OS can still grow a little after they are full
  (let loop ([full 0])
    (when (full . < . 20)
      (if (eqv? 0 (write-bytes-avail* big o))
          (begin (sleep 0.005) (loop (add1 full)))
          (loop 0)))))

;; ----------------------------------------
;; Alternating waits on both ends, each of which blocks

(let-values ([(ci co si so) (tcp-pair)])
  (define echo
    (thread (lambda ()
              (define buf (make-bytes 100))
              (let loop ()
                (define n (read-bytes-avail! buf si))
                (unless (eof-object? n)
                  (write-bytes buf so 0 n)
                  (flush-output so)
                  (loop))))))
  (define start-msecs (current-process-milliseconds))
  (test 2000 (in-thread
              (lambda ()
                (for/sum ([i (in-range 2000)])
                  (send co #"x")
                  (if (equal? #"x" (read-bytes 1 ci)) 1 0)))))
  ;; A wait must not be a busy loop until the next check for events. On
  ;; Mac OS, BC used to spin for 1 msec per wait, which is 4000 msecs of
  ;; CPU time here instead of less than 100.
  (when (eq? 'macosx (system-type))
    (test #t < (- (current-process-milliseconds) start-msecs) 2000))
  (close-output-port co)
  (test #t thread? (sync/timeout wait-limit echo))
  (for-each close-input-port (list ci si))
  (close-output-port so))

;; ----------------------------------------
;; Input is visible without going through the scheduler, and a wait
;; that is given up doesn't affect a later one

(let-values ([(ci co si so) (tcp-pair)])
  (define buf (make-bytes 10))
  (test 0 read-bytes-avail!* buf si)
  (test #f sync/timeout 0.01 si)
  (send co #"abc")
  (test si sync/timeout wait-limit si)
  (test si sync/timeout 0 si)
  (test #t char-ready? si)
  (test 1 read-bytes-avail!* buf si 0 1)
  (test si sync/timeout wait-limit si)
  (test 2 read-bytes-avail!* buf si)
  (test 0 read-bytes-avail!* buf si)
  (test #f sync/timeout 0.01 si)
  (test #f char-ready? si)

  ;; more than the port buffers, so that some input remains with the OS
  ;; after a wakeup
  (define big (make-bytes 100000 7))
  (define get (in-thread (lambda () (read-bytes (bytes-length big) si))))
  (let-block)
  (send co big)
  (test #t (lambda () (equal? big (get))))

  ;; input that arrives while no thread waits, and time passes in sleep
  (send co #"later")
  (sleep 0.05)
  (test #"later" (in-thread (lambda () (read-bytes 5 si))))

  ;; many waiters on the same port
  (define gets (for/list ([i 10]) (in-thread (lambda () (read-byte si)))))
  (let-block)
  (send co #"0123456789")
  (test (bytes->list #"0123456789")
        (lambda () (sort (map (lambda (g) (let ([v (g)]) (if (byte? v) v -1))) gets) <)))

  ;; end of input while waiting
  (define get-eof (in-thread (lambda () (read-byte si))))
  (let-block)
  (close-output-port co)
  (test eof get-eof)
  (test eof (in-thread (lambda () (read-byte si))))
  (for-each close-input-port (list ci si))
  (close-output-port so))

;; ----------------------------------------
;; An operation that doesn't wait finds input or an EOF that arrived
;; after a wait whose read took everything, even though no thread has
;; waited since then

(let ()
  (define buf (make-bytes 10))
  ;; a port that reads the socket's port without waiting; it has no
  ;; peeking procedure, so in BC it doesn't provide progress events
  (define (wrap-without-peek in)
    (define (get bstr)
      (define n (read-bytes-avail!* bstr in))
      (if (eqv? n 0) (wrap-evt in (lambda (v) 0)) n))
    (make-input-port 'wrap get #f void))
  ;; the port to use, given the socket's port
  (define wraps
    (list values
          wrap-without-peek
          (lambda (in)
            (make-input-port 'redirect in in void
                             (lambda () (port-progress-evt in))
                             (lambda (k progress done) (port-commit-peeked k progress done in))))))
  ;; each returns 'data, eof, or something else
  (define (n->result n) (if (eqv? n 3) 'data n))
  (define (bytes->result v) (if (equal? v #"xyz") 'data v))
  (define ops
    (list (lambda (in) (n->result (read-bytes-avail!* buf in)))
          (lambda (in) (n->result (peek-bytes-avail!* buf 0 #f in)))
          (lambda (in)
            (and (char-ready? in)
                 (n->result (read-bytes-avail! buf in))))
          ;; in BC, a sync on a port without a peeking procedure takes one
          ;; byte, and the next read returns only that byte
          (lambda (in)
            (and (sync/timeout 0 in)
                 (bytes->result (read-bytes 3 in))))))
  ;; these need a port that provides progress events
  (define progress-ops
    (list (lambda (in) (n->result (peek-bytes-avail!* buf 0 (port-progress-evt in) in)))
          (lambda (in) (n->result (sync/timeout 0 (read-bytes-avail!-evt buf in))))
          (lambda (in) (n->result (sync/timeout 0 (peek-bytes-avail!-evt buf 0 #f in))))
          (lambda (in) (bytes->result (sync/timeout 0 (read-bytes-evt 3 in))))))
  (define (ops-for wrap)
    (if (and (eq? wrap wrap-without-peek)
             (eq? 'racket (system-type 'vm)))
        ops
        (append ops progress-ops)))
  (define (check how-first op wrap end?)
    (define-values (ci co si so) (tcp-pair))
    (define in (wrap si))
    (define first (in-thread (lambda () (how-first in))))
    (let-block)
    (send co #"abc")
    (test 3 first)
    (if end? (close-output-port co) (send co #"xyz"))
    ;; no thread waits for the socket meanwhile
    (sleep 0.05)
    (test (if end? eof 'data) op in)
    (for-each close-input-port (list ci si))
    (for-each close-output-port (list co so)))
  (for* ([how-first (in-list (list (lambda (in) (read-bytes-avail! buf in))
                                   (lambda (in) (read-bytes-avail! (make-bytes 8192) in))))]
         [wrap (in-list wraps)]
         [op (in-list (ops-for wrap))]
         [end? (in-list '(#f #t))])
    (check how-first op wrap end?))

  ;; a wait after such an operation still sees later input
  (let-values ([(ci co si so) (tcp-pair)])
    (for ([i 20])
      (define get (in-thread (lambda () (read-bytes-avail! buf si))))
      (let-block)
      (send co #"abc")
      (test 3 get)
      (send co #"xy")
      (sleep 0.02)
      (test 2 read-bytes-avail!* buf si)
      (test 0 read-bytes-avail!* buf si))
    ;; input that is already there when the wait starts
    (for ([i 20])
      (send co #"abc")
      (sleep 0.02)
      (test 3 (in-thread (lambda () (read-bytes-avail! buf si)))))
    (close-output-port co)
    (sleep 0.05)
    (test eof (in-thread (lambda () (read-bytes-avail! buf si))))
    (for-each close-input-port (list ci si))
    (close-output-port so)))

;; ----------------------------------------
;; Closing a port wakes up a thread that waits for its input

(let-values ([(ci co si so) (tcp-pair)])
  (define get (in-thread (lambda ()
                           (with-handlers ([exn:fail? (lambda (exn) 'closed)])
                             (read-byte si)))))
  (let-block)
  (close-input-port si)
  (test #t (lambda () (and (memq (get) (list 'closed eof)) #t)))
  (close-output-port so)
  (close-input-port ci)
  (close-output-port co))

;; the same, when the OS is not told that the port is closed
(let-values ([(ci co si so) (tcp-pair)])
  (define get (in-thread (lambda ()
                           (with-handlers ([exn:fail? (lambda (exn) 'closed)])
                             (read-byte si)))))
  (let-block)
  (tcp-abandon-port si)
  (test 'closed get)
  (close-output-port so)
  (close-input-port ci)
  (close-output-port co))

;; the same, when several threads wait, and in different ways; not with
;; `read-bytes-evt`, because in BC that wait doesn't end when the port is
;; closed, and it keeps the process busy, so `let-block` never returns
(let-values ([(ci co si so) (tcp-pair)])
  (define gets
    (for/list ([wait (list (lambda () (read-byte si))
                           (lambda () (peek-byte si))
                           (lambda () (peek-bytes 1 10 si))
                           (lambda () (sync si) 'closed)
                           (lambda () (sync/timeout wait-limit (port-closed-evt si)) 'closed))])
      (in-thread (lambda ()
                   (with-handlers ([exn:fail? (lambda (exn) 'closed)])
                     (wait))))))
  (let-block)
  (close-input-port si)
  (test #t (lambda () (for/and ([get (in-list gets)])
                        (and (memq (get) (list 'closed eof)) #t))))
  (close-output-port so)
  (close-input-port ci)
  (close-output-port co))

;; the same, when no other port keeps the socket open; closing it right
;; after the output port must not go unnoticed until some later event
(for ([close (in-list (list (lambda (si so c) (close-output-port so) (close-input-port si))
                            (lambda (si so c) (tcp-abandon-port so) (close-input-port si))
                            (lambda (si so c) (custodian-shutdown-all c))))]
      #:when #t
      [i (in-range 5)])
  (define c (make-custodian))
  (define-values (ci co si so) (parameterize ([current-custodian c]) (tcp-pair)))
  (define get (in-thread
               (lambda ()
                 (with-handlers ([exn:fail? (lambda (x) 'closed)])
                   (read-byte si)))))
  (let-block)
  (close si so c)
  (test 'closed get)
  (custodian-shutdown-all c))

;; an output port that can't be written, when the OS is not told that
;; the port is closed
(let-values ([(ci co si so) (tcp-pair)])
  (fill so)
  (define get (in-thread (lambda () (sync so) 'ready)))
  (let-block)
  (tcp-abandon-port so)
  (test 'ready get)
  (for-each close-input-port (list ci si))
  (close-output-port co))

;; the same for a descriptor that an input port keeps open, and also for
;; a thread that is in the middle of a write; CS doesn't wake up the
;; threads
(when (and openpty (eq? 'racket (system-type 'vm)))
  (for ([wait (in-list (list (lambda (o) (write-bytes-avail #"more" o))
                             (lambda (o) (sync (write-bytes-avail-evt #"more" o)))
                             sync))])
    (define-values (m s) (openpty))
    (when m
      (define-values (in out) (unsafe-file-descriptor->port s 'tty '(read write)))
      (define min (unsafe-file-descriptor->port m 'tty-master '(read)))
      (fill out)
      (define get (in-thread (lambda ()
                               (with-handlers ([exn:fail? void])
                                 (wait out))
                               'done)))
      (let-block)
      (define close (in-thread (lambda () (close-output-port out) 'closed)))
      (test 'closed close)
      (test 'done get)
      (close-input-port min)
      (close-input-port in))))

;; ----------------------------------------
;; A thread that waits for a filesystem change, which can use the same
;; OS-level queue, doesn't take events away from threads that wait for
;; input

(let ([dir (make-temporary-file "tcp-wait~a" 'directory)])
  (define e (with-handlers ([exn:fail:unsupported? (lambda (x) #f)])
              (filesystem-change-evt dir)))
  (when e
    (define-values (ci co si so) (tcp-pair))
    (define waiter (thread (lambda () (sync e))))
    (test 'done (in-thread
                 (lambda ()
                   (for ([i (in-range 300)])
                     (define t (thread (lambda () (send so (bytes (read-byte si))))))
                     (when (even? i) (let-block))
                     (send co #"x")
                     (read-byte ci))
                   'done)))
    (kill-thread waiter)
    (filesystem-change-evt-cancel e)
    (for-each close-input-port (list ci si))
    (for-each close-output-port (list co so)))
  (delete-directory dir))

;; ----------------------------------------
;; Input that is in the port's buffer, but that is not enough for a
;; waiting peek, doesn't keep the process busy

(let-values ([(ci co si so) (tcp-pair)])
  (define get (in-thread (lambda () (peek-bytes 2 8 si))))
  (let-block)
  (send co #"01234")
  (test #"0" (in-thread (lambda () (peek-bytes 1 0 si))))
  (let-block)
  (define start (current-process-milliseconds))
  (sleep 0.5)
  (test #t < (- (current-process-milliseconds) start) 250)
  (send co #"56789")
  (test #"89" get)
  (test #"0123456789" (in-thread (lambda () (read-bytes 10 si))))
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so)))

;; ----------------------------------------
;; A thread that doesn't go through the scheduler moves all input to the
;; port's buffer, while other threads wait for input

(for ([thread-to-read (list (lambda (thunk) (thunk) (thread void))
                            (lambda (thunk) (thread #:pool 'own thunk)))]
      [rounds (in-list '(1 100))])
  (for ([i (in-range rounds)])
    (define-values (ci co si so) (tcp-pair))
    (define gets (for/list ([i (in-range 4)])
                   (in-thread (lambda () (read-byte si)))))
    (let-block)
    (define t (thread-to-read (lambda ()
                                (send co #"abcde")
                                (read-byte si))))
    (test #t thread? (sync/timeout wait-limit t))
    (test #t (lambda () (for/and ([get (in-list gets)]) (byte? (get)))))
    (for-each close-input-port (list ci si))
    (for-each close-output-port (list co so))))

;; ----------------------------------------
;; A thread that doesn't go through the scheduler peeks some or all
;; input, while other threads wait to read or peek

(for* ([peek-amt (in-list '(1 2 5))]
       [i (in-range 20)])
  (define-values (ci co si so) (tcp-pair))
  (define peeks (for/list ([wait (list (lambda () (peek-byte si))
                                       (lambda () (peek-bytes 5 0 si))
                                       (lambda () (peek-bytes 2 3 si))
                                       (lambda () (sync si) (peek-byte si)))])
                  (in-thread wait)))
  (let-block)
  (send co #"abcde")
  (test (subbytes #"abcde" 0 peek-amt) peek-bytes peek-amt 0 si)
  (test (list 97 #"abcde" #"de" 97) (lambda () (for/list ([get (in-list peeks)]) (get))))
  ;; the same with threads that read
  (test #"abcde" read-bytes 5 si)
  (define gets (for/list ([wait (list (lambda () (read-byte si))
                                      (lambda () (bytes-ref (read-bytes 1 si) 0))
                                      (lambda () (read-byte si))
                                      (lambda () (char->integer (read-char si))))])
                 (in-thread wait)))
  (let-block)
  (send co #"12345")
  (peek-bytes-avail!* (make-bytes peek-amt) 0 #f si) ; doesn't block, since the others can be faster
  (test (bytes->list #"1234")
        (lambda () (sort (for/list ([get (in-list gets)]) (get)) <)))
  (test #"5" read-bytes 1 si)
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so)))

;; a wait to peek that has some bytes already, while another thread
;; peeks more
(let-values ([(ci co si so) (tcp-pair)])
  (send co #"ab")
  (test #"ab" peek-bytes 2 0 si)
  (define gets (for/list ([wait (list (lambda () (peek-bytes 6 0 si))
                                      (lambda () (peek-bytes 2 4 si)))])
                 (in-thread wait)))
  (let-block)
  (send co #"cd")
  (test #"abcd" peek-bytes 4 0 si)
  (let-block)
  (send co #"ef")
  (test #"abcdef" peek-bytes 6 0 si)
  (test (list #"abcdef" #"ef") (lambda () (for/list ([get (in-list gets)]) (get))))
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so)))

;; the same, while a thread peeks and also reads, so that the number of
;; peeked bytes is the same as before: the waiting peek must not skip
;; a byte; CS doesn't start a peek again, so it isn't tested
(when (eq? 'racket (system-type 'vm))
  (let-values ([(ci co si so) (tcp-pair)])
    (define buf (make-bytes 1))
    (send co #"ab")
    (define get (in-thread (lambda () (peek-bytes 6 0 si))))
    (sync si)
    (let-block)
    (start-atomic)
    (send co #"c")
    (define n (let loop ([tries 0])
                (define n (peek-bytes-avail!* buf 2 #f si))
                (if (and (eqv? n 0) (tries . < . 1000000))
                    (loop (add1 tries))
                    n)))
    (define r (and (eqv? n 1) (read-bytes 1 si)))
    (end-atomic)
    (test #"a" values r)
    (let-block)
    (send co #"defghijk")
    (test #"bcdefg" get)
    (test #"bcdefghijk" read-bytes 10 si)
    (for-each close-input-port (list ci si))
    (for-each close-output-port (list co so))))

;; ----------------------------------------
;; A progress event ends a peek that waits for more input, even though no
;; input arrives

(let ()
  ;; CS checks the event only before it waits for more input than was
  ;; peeked already
  (define event-ends-wait? (eq? 'racket (system-type 'vm)))
  (define (tcp-in)
    (define-values (ci co si so) (tcp-pair))
    (values si co (lambda () (close-input-port ci) (close-output-port so))))
  (define (pipe-in)
    (define-values (i o) (make-pipe))
    (values i o void))
  (define (commit-one in)
    (port-commit-peeked 1 (port-progress-evt in) always-evt in))
  (define buf (make-bytes 4))

  (for* ([make-in (in-list (list tcp-in pipe-in))]
         [peek (in-list (list (lambda (skip pe in) (peek-bytes-avail! buf skip pe in))
                              (lambda (skip pe in) (peek-bytes-avail!/enable-break buf skip pe in))
                              (lambda (skip pe in) (peek-byte-or-special in skip pe))))]
         [skip (in-list '(2 5))]
         [progress (in-list (list read-byte
                                  (lambda (in) (read-bytes 1 in))
                                  commit-one
                                  close-input-port))]
         #:when event-ends-wait?)
    (define-values (in out done) (make-in))
    (send out #"ab")
    (test #"ab" peek-bytes 2 0 in)
    (define pe (port-progress-evt in))
    (define get (in-thread (lambda () (peek skip pe in))))
    (let-block)
    ;; a peek that doesn't wait must not make the waiting one forget the event
    (test 0 peek-bytes-avail!* buf 2 #f in)
    (progress in)
    (test 0 get)
    (unless (eq? progress close-input-port)
      (send out #"cd")
      (test #"bcd" read-bytes 3 in)
      (close-input-port in))
    (close-output-port out)
    (done))

  ;; the same, when the port had no input, and some arrives and is read
  ;; before the waiting thread can run; `left` is what remains
  (for* ([make-in (in-list (list tcp-in pipe-in))]
         [left (in-list '(#"" #"y"))])
    (define-values (in out done) (make-in))
    (define pe (port-progress-evt in))
    (define get (in-thread (lambda () (peek-bytes-avail! buf 0 pe in))))
    (let-block)
    (start-atomic)
    (send out (bytes-append #"x" left))
    (define one (make-bytes 1))
    (define n (let loop ([tries 0])
                (define n (read-bytes-avail!* one in))
                (if (and (eqv? n 0) (tries . < . 1000000))
                    (loop (add1 tries))
                    n)))
    (peek-bytes-avail!* buf 0 #f in)
    (end-atomic)
    (test '(1 #"x") list n one)
    (test 0 get)
    (send out #"z")
    (test (bytes-append left #"z") read-bytes (add1 (bytes-length left)) in)
    (close-input-port in)
    (close-output-port out)
    (done))

  ;; a wait doesn't take the processor, also when breaks are enabled
  (let-values ([(in out) (make-pipe)])
    (send out #"ab")
    (define get (in-thread (lambda () (peek-bytes-avail!/enable-break buf 2 #f in))))
    (define start-msecs (current-process-milliseconds))
    (sleep 0.5)
    (test #t < (- (current-process-milliseconds) start-msecs) 250)
    (send out #"c")
    (test 1 get)
    (test 99 bytes-ref buf 0))

  ;; the event of one thread doesn't end the peek of another thread, no
  ;; matter which one waits first
  (for* ([make-in (in-list (list tcp-in pipe-in))]
         [with-event-first? (in-list '(#f #t))]
         #:when event-ends-wait?)
    (define-values (in out done) (make-in))
    (send out #"ab")
    (test #"ab" peek-bytes 2 0 in)
    (define pe (port-progress-evt in))
    (define (start-with-event)
      (begin0 (in-thread (lambda () (peek-bytes-avail! (make-bytes 1) 2 pe in)))
              (let-block)))
    (define get1 (and with-event-first? (start-with-event)))
    (define result #f)
    (define waiter (thread (lambda () (set! result (peek-bytes 1 2 in)))))
    (let-block)
    (define get2 (or get1 (start-with-event)))
    (test 97 read-byte in)
    (test 0 get2)
    (test #f sync/timeout 0.02 waiter)
    (send out #"cd")
    (test waiter sync/timeout wait-limit waiter)
    (test 1 bytes-length result)
    (close-input-port in)
    (close-output-port out)
    (done)))

;; ----------------------------------------
;; A progress event of a port that forwards to another port

(let ()
  (define event-ends-wait? (eq? 'racket (system-type 'vm)))
  (define (commit-to in)
    (lambda (n pe target) (port-commit-peeked n (port-progress-evt in) target in)))
  (define (redirect in)
    (make-input-port 'redirect in in void
                     (lambda () (port-progress-evt in))
                     (commit-to in)))
  ;; `in` can only be a port that is not a custom port, because CS gives
  ;; a custom port that a peek is forwarded to the wrong evt
  (define (redirect-with-evt in)
    (make-input-port 'redirect in in void
                     (lambda () (wrap-evt (port-progress-evt in) void))
                     (commit-to in)))
  (define (call in)
    (make-input-port 'call
                     (lambda (b)
                       (define n (read-bytes-avail!* b in))
                       (if (eqv? n 0) (wrap-evt in (lambda (x) 0)) n))
                     (lambda (b skip pe)
                       (define n (peek-bytes-avail!* b skip pe in))
                       (cond
                         [(not (eqv? n 0)) n]
                         [(and pe (sync/timeout 0 pe)) #f]
                         [else
                          (define e (wrap-evt (peek-bytes-evt 1 skip #f in) (lambda (x) 0)))
                          (if pe
                              (choice-evt e (wrap-evt pe (lambda (x) #f)))
                              e)]))
                     void
                     (lambda () (port-progress-evt in))
                     (commit-to in)))
  (define (via-pipe in)
    (make-input-port 'via-pipe
                     (lambda (b) in)
                     (lambda (b skip pe) in)
                     void
                     (lambda () (wrap-evt (port-progress-evt in) void))
                     (commit-to in)))
  (define (relocate in) (relocate-input-port in 1 0 1))
  (define (transplant in) (transplant-input-port in #f 1))
  (define peeks
    (list (lambda (skip pe in) (peek-bytes-avail! (make-bytes 1) skip pe in))
          (lambda (skip pe in) (peek-bytes-avail!/enable-break (make-bytes 1) skip pe in))
          (lambda (skip pe in) (peek-byte-or-special in skip pe))))
  (define (peek* skip pe in) (peek-bytes-avail!* (make-bytes 1) skip pe in))

  (for ([forward (in-list (list redirect
                                (lambda (in) (redirect (redirect (redirect in))))
                                (lambda (in) (call (relocate (transplant in))))
                                relocate transplant call
                                redirect-with-evt
                                (lambda (in) (redirect (redirect-with-evt in)))
                                via-pipe
                                (lambda (in) (redirect (via-pipe in)))))]
        ;; whether an evt from the other port is used where the thread waits
        [ends-wait? (in-list '(#t #t #t #t #t #t #f #f #f #f))])
    (define-values (in out) (make-pipe))
    (define c (forward in))
    (send out #"abc")
    (define pe (port-progress-evt c))
    (for ([peek (in-list peeks)])
      (test #t exact-positive-integer? ((in-thread (lambda () (peek 1 pe c))))))
    (test 1 peek* 1 pe c)
    (test 97 (in-thread (lambda () (read-byte c))))
    (test pe sync/timeout 0 (wrap-evt pe (lambda (v) pe)))
    (for ([peek (in-list peeks)])
      (test 0 (in-thread (lambda () (peek 0 pe c))))
      (test 0 (in-thread (lambda () (peek 5 pe c)))))
    (test 0 peek* 0 pe c)
    ;; the event becomes ready while a thread waits
    (when (and event-ends-wait? ends-wait?)
      (for ([peek (in-list peeks)])
        (define pe (port-progress-evt c))
        (define get (in-thread (lambda () (peek 5 pe c))))
        (let-block)
        (send out #"d")
        (read-byte c)
        (test 0 get)))
    (close-output-port out))

  ;; several threads that each use an event to take a byte
  (for ([forward (in-list (list redirect relocate transplant call
                                (lambda (in) (relocate (redirect in)))))])
    (define-values (in out) (make-pipe))
    (define c (forward in))
    (define gets
      (for/list ([i (in-range 3)])
        (in-thread (lambda ()
                     (let loop ([n 0])
                       (if (eof-object? (sync (read-bytes-evt 1 c)))
                           n
                           (loop (add1 n))))))))
    (for ([i (in-range 300)])
      (write-byte (modulo i 256) out)
      (when (zero? (modulo i 5)) (sleep 0)))
    (close-output-port out)
    (test 300 (lambda (ns) (and (andmap number? ns) (apply + ns)))
          (for/list ([get (in-list gets)]) (get))))

  ;; so many ports that the C stack overflows in BC
  (let-values ([(in out) (make-pipe)])
    (define c (for/fold ([in in]) ([i (in-range 20000)])
                (make-input-port 'redirect in in void)))
    (send out #"abcd")
    (define buf (make-bytes 4 0))
    (test 3 (in-thread (lambda () (peek-bytes-avail! buf 1 #f c))))
    (test #"bcd\0" values buf)
    (test #"abcd" (in-thread (lambda () (read-bytes 4 c))))))

;; ----------------------------------------
;; Two threads wait for the same terminal, and one of them peeks the EOF
;; of a control-D, which the OS reports only once

(let ()
  (define (check block-first block-second)
    (define-values (m s) (openpty))
    (when m
      (define in (unsafe-file-descriptor->port s 'tty '(read)))
      (define-values (min mout) (unsafe-file-descriptor->port m 'tty-master '(read write)))
      (define gets
        (for/list ([f (in-list (list block-first block-second))])
          (begin0
            (in-thread (lambda () (f in)))
            (let-block))))
      (send mout (bytes 4))
      (sleep 0.2)
      (send mout #"z\n")
      (define results (for/list ([get (in-list gets)]) (get)))
      (define-values (read-result peek-result)
        (apply values (if (eq? block-first read-byte) results (reverse results))))
      ;; the read gets the EOF; the peek gets it, too, or what follows
      ;; if the read was first
      (test eof values read-result)
      (test #t (lambda (v) (or (eof-object? v) (eqv? v 122))) peek-result)
      (close-input-port in)
      (close-input-port min)
      (close-output-port mout)))
  (when openpty
    (check read-byte peek-byte)
    (check peek-byte read-byte)

    ;; a peek that doesn't wait finds the EOF
    (let-values ([(m s) (openpty)])
      (when m
        (define in (unsafe-file-descriptor->port s 'tty '(read)))
        (define-values (min mout) (unsafe-file-descriptor->port m 'tty-master '(read write)))
        (define get (in-thread (lambda () (read-byte in))))
        (define buf (make-bytes 1))
        (let-block)
        (start-atomic)
        (send mout (bytes 4))
        (define p (let loop ([tries 0])
                    (define v (peek-bytes-avail!* buf 0 #f in))
                    (if (and (eqv? v 0) (tries . < . 1000000))
                        (loop (add1 tries))
                        v)))
        (end-atomic)
        (test eof values p)
        (test eof get)
        (send mout #"z\n")
        (test 122 (in-thread (lambda () (read-byte in))))
        (close-input-port in)
        (close-input-port min)
        (close-output-port mout)))))

;; ----------------------------------------
;; A parallel thread closes the port, while the scheduler may be sleeping
;; on behalf of a thread that waits

(for ([i (in-range 20)])
  (define-values (ci co si so) (tcp-pair))
  (define get (in-thread (lambda ()
                           (with-handlers ([exn:fail? (lambda (exn) 'closed)])
                             (read-byte si)))))
  (let-block)
  (define t (thread #:pool 'own
                    (lambda ()
                      (for ([j (in-range (* i 2000))]) (random))
                      (close-input-port si))))
  (test #t (lambda () (and (memq (get) (list 'closed eof)) #t)))
  (test #t thread? (sync/timeout wait-limit t))
  (close-output-port so)
  (close-input-port ci)
  (close-output-port co))

;; ----------------------------------------
;; An output port of the same socket that has to wait, while its input
;; port also waits

(let-values ([(ci co si so) (tcp-pair)])
  (define big (make-bytes 8000000 9))
  (define get (in-thread (lambda () (read-byte si))))
  (define put (in-thread (lambda () (write-bytes big so) (close-output-port so) 'done)))
  (let-block)
  (send co #"!")
  (test 33 get)
  (define got (in-thread (lambda ()
                           (define buf (make-bytes 65536))
                           (let loop ([n 0])
                             (define k (read-bytes-avail! buf ci))
                             (if (eof-object? k) n (loop (+ n k)))))))
  (test 'done put)
  (test (bytes-length big) got)
  (for-each close-input-port (list ci si))
  (close-output-port co))

;; ----------------------------------------
;; The same thread waits to read, then to write, then to read again,
;; so that only one of the two waits at a time

(let-values ([(ci co si so) (tcp-pair)])
  (define big (make-bytes 4000000 9))
  (define serve (in-thread (lambda ()
                             (for ([i (in-range 3)])
                               (read-byte si)
                               (write-bytes big so)
                               (flush-output so))
                             'done)))
  (define got (in-thread (lambda ()
                           (for/list ([i (in-range 3)])
                             (let-block)
                             (send co #"?")
                             (let-block)
                             (equal? big (read-bytes (bytes-length big) ci))))))
  (test '(#t #t #t) got)
  (test 'done serve)
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so)))

;; ----------------------------------------
;; File-descriptor numbers are reused by later connections, and more
;; connections are ready at once than the number of events that are
;; taken from the OS at once

(for ([round (in-range 3)])
  (define cust (make-custodian))
  (parameterize ([current-custodian cust])
    (define l (tcp-listen 0 200 #t "127.0.0.1"))
    (define-values (la lp ra rp) (tcp-addresses l #t))
    (define conns (for/list ([i (in-range 150)])
                    (define-values (ci co) (tcp-connect "127.0.0.1" lp))
                    (define-values (si so) (tcp-accept l))
                    (vector ci co si so)))
    (for ([turn (in-range 3)])
      (define gets (for/list ([c (in-list conns)])
                     (in-thread (lambda () (read-byte (vector-ref c 2))))))
      (let-block)
      (for ([c (in-list conns)] [i (in-naturals)])
        (send (vector-ref c 1) (bytes i)))
      (test (for/list ([i (in-range 150)]) i)
            (lambda () (for/list ([g (in-list gets)]) (g)))))
    (if (odd? round)
        (custodian-shutdown-all cust)
        (for ([c (in-list conns)])
          (close-output-port (vector-ref c 1))
          (close-output-port (vector-ref c 3))
          (close-input-port (vector-ref c 0))
          (close-input-port (vector-ref c 2)))))
  (custodian-shutdown-all cust))

;; ----------------------------------------
;; Input that no thread reads doesn't keep the process busy, whether or
;; not another connection waits

(let-values ([(ci co si so) (tcp-pair)]
             [(ci2 co2 si2 so2) (tcp-pair)])
  (define (idle-milliseconds)
    (define start (current-process-milliseconds))
    (sleep 0.5)
    (- (current-process-milliseconds) start))
  (test #f sync/timeout 0.01 si)
  (send co (make-bytes 100000 1))
  (test 1 (in-thread (lambda () (read-byte si))))
  (test #t < (idle-milliseconds) 250)
  (define get (in-thread (lambda () (read-byte si2))))
  (let-block)
  (test #t < (idle-milliseconds) 250)
  (send co2 #"2")
  (test 50 get)
  (test (make-bytes 99999 1) (in-thread (lambda () (read-bytes 99999 si))))
  (for-each close-input-port (list ci si ci2 si2))
  (for-each close-output-port (list co so co2 so2)))

;; ----------------------------------------
;; A semaphore for the same socket, for waits that are not through the port

(let-values ([(ci co si so) (tcp-pair)])
  (define sock (unsafe-port->socket si))
  (when sock
    (test #f sync/timeout 0.01 si)
    (define s (unsafe-socket->semaphore sock 'read))
    (when s
      (test #f sync/timeout 0.01 s)
      (send co #"ab")
      (test s sync/timeout wait-limit s)
      ;; still ready, so a new semaphore is ready, too
      (define s2 (unsafe-socket->semaphore sock 'read))
      (test s2 sync/timeout wait-limit s2)
      (test #"ab" (in-thread (lambda () (read-bytes 2 si))))
      (define get (in-thread (lambda () (read-byte si))))
      (let-block)
      (send co #"c")
      (test 99 get)))
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so)))

;; ----------------------------------------
;; Parallel threads that wait on their own connections

(let ()
  (define n 4)
  (define rounds 500)
  (define ends (for/list ([i (in-range n)])
                 (define-values (ci co si so) (tcp-pair))
                 (vector ci co si so)))
  (define results (make-vector (* 2 n) 'timeout))
  (define threads
    (for*/list ([(e i) (in-indexed ends)]
                [server? (in-list '(#t #f))])
      (define in (vector-ref e (if server? 2 0)))
      (define out (vector-ref e (if server? 3 1)))
      (thread #:pool 'own
              (lambda ()
                (unless server? (send out #"p"))
                (for ([k (in-range rounds)])
                  (read-byte in)
                  (send out #"p"))
                (vector-set! results (+ (* 2 i) (if server? 1 0)) 'done)))))
  (for ([t (in-list threads)])
    (sync/timeout wait-limit t))
  (test (for/list ([i (in-range (* 2 n))]) 'done) vector->list results)
  (for ([e (in-list ends)])
    (close-input-port (vector-ref e 0))
    (close-input-port (vector-ref e 2))
    (close-output-port (vector-ref e 1))
    (close-output-port (vector-ref e 3))))

;; ----------------------------------------
;; A thread that waits until it can write to a socket isn't woken by what
;; happens to the input side, and it's woken when the output port is
;; closed while the input port keeps the socket open

;; writes until the OS accepts nothing for a while
(define (fill o)
  (define bstr (make-bytes 65536 65))
  (let loop ([zeros 0])
    (when (zeros . < . 10)
      (cond
        [(eqv? 0 (write-bytes-avail* bstr o))
         (sleep 0.02)
         (loop (add1 zeros))]
        [else (loop 0)]))))

(for ([act (in-list
            (list (lambda (ci co so) (close-input-port ci))
                  (lambda (ci co so) (tcp-abandon-port ci))
                  ;; moves input to the port's buffer
                  (lambda (ci co so)
                    (send so #"abcde")
                    (let loop ()
                      (when (eqv? 0 (read-bytes-avail!* (make-bytes 1) ci))
                        (loop))))
                  ;; ends a wait for input
                  (lambda (ci co so) (send so #"a"))))])
  (define-values (ci co si so) (tcp-pair))
  (fill co)
  ;; the OS may accept more after a while, so count only the cases where
  ;; the port isn't ready after all
  (define spurious 0)
  (define t (thread (lambda ()
                      (let loop ()
                        (sync co)
                        (unless (sync/timeout 0 co)
                          (set! spurious (add1 spurious))
                          (loop))))))
  (define get (in-thread (lambda ()
                           (with-handlers ([exn:fail? void])
                             (read-byte ci)))))
  (let-block)
  (act ci co so)
  (sync/timeout 0.1 t)
  (test 0 values spurious)
  (define drain (thread (lambda ()
                          (define buf (make-bytes 65536))
                          (let loop ()
                            (unless (eof-object? (read-bytes-avail! buf si))
                              (loop))))))
  (test t sync/timeout wait-limit t)
  (close-output-port co)
  (test drain sync/timeout wait-limit drain)
  (close-output-port so)
  (test #f eq? 'timeout (get))
  (close-input-port ci)
  (close-input-port si))

(when (eq? 'chez-scheme (system-type 'vm))
  (for* ([end (in-list (list tcp-abandon-port
                             close-output-port))]
         [start (in-list (list (lambda (thunk) (thread thunk))
                               (lambda (thunk) (thread #:pool 'own thunk))))]
         [wait (in-list (list (lambda (o) (sync o) 'ready)
                              (lambda (o) (write-bytes-avail #"abc" o))
                              (lambda (o) (sync (write-bytes-avail-evt #"abc" o)))))])
    (define-values (ci co si so) (tcp-pair))
    (fill co)
    (define result 'none)
    (define t (start (lambda ()
                       (set! result (with-handlers ([exn:fail? exn-message])
                                      (wait co))))))
    (define get (in-thread (lambda () (read-byte ci))))
    (sync/timeout 0.02 t)
    (when (eq? result 'none) ; the OS may have accepted more
      (end co)
      ;; the OS can report the socket as writable after a few seconds
      (test t sync/timeout 2 t)
      (test #t values (or (eq? result 'ready)
                          (and (string? result)
                               (regexp-match? #rx"output port is closed" result)))))
    ;; the input side still works
    (send so #"!")
    (test 33 get)
    (close-output-port co)
    (close-output-port so)
    (close-input-port ci)
    (close-input-port si)))

;; ----------------------------------------
;; Filesystem-change events can use the same OS-level table as sockets,
;; while parallel threads wait for input

(when (and (eq? 'chez-scheme (system-type 'vm))
           (vector-ref (system-type 'fs-change) 0)
           ((processor-count) . > . 1))
  (define dir (make-temporary-directory))
  (define evt (filesystem-change-evt dir))
  (define end-msecs (+ (current-inexact-milliseconds) 2000))
  (define (done?) ((current-inexact-milliseconds) . > . end-msecs))
  (define threads
    (for/list ([i (in-range 4)])
      (define-values (ci co si so) (tcp-pair))
      (thread #:pool 'own
              (lambda ()
                (define buf (make-bytes 1))
                (let loop ()
                  (peek-bytes-avail!* buf 0 #f si)
                  (send co #"x")
                  (let wait ()
                    (when (eqv? 0 (peek-bytes-avail!* buf 0 #f si))
                      (wait)))
                  (read-bytes-avail!* buf si)
                  (unless (done?) (loop)))
                (close-input-port ci)
                (close-input-port si)
                (close-output-port co)
                (close-output-port so)))))
  (let loop ()
    (for ([i (in-range 50)])
      (define e (filesystem-change-evt dir))
      (sync/timeout 0 e)
      (filesystem-change-evt-cancel e))
    (filesystem-change-evt-ready? evt)
    (sync/timeout 0.0005 evt)
    (unless (done?) (loop)))
  (for ([t (in-list threads)])
    (test t sync/timeout wait-limit t))

  ;; checking an event in a parallel thread doesn't hide input for
  ;; another thread from the scheduler
  (define stop? #f)
  (define checker (thread #:pool 'own
                          (lambda ()
                            (let loop ()
                              (filesystem-change-evt-ready? evt)
                              (unless stop? (loop))))))
  (define-values (ci co si so) (tcp-pair))
  (define round 0)
  (define sent-msecs #f)
  (define sender (thread #:pool 'own
                         (lambda ()
                           (let loop ([seen 0])
                             (cond
                               [stop? (void)]
                               [(= round seen) (loop seen)]
                               [else
                                (for ([i (in-range (random 200000))]) (void))
                                (send co #"x")
                                (set! sent-msecs (current-inexact-milliseconds))
                                (loop (add1 seen))])))))
  (define late
    (for/sum ([i (in-range 100)])
      (define get (thread (lambda () (read-byte si))))
      (set! sent-msecs #f)
      (set! round (add1 round))
      (define on-time? (sync/timeout 1 get))
      (define msecs sent-msecs)
      (define late? (and (not on-time?)
                         msecs
                         ((- (current-inexact-milliseconds) msecs) . > . 500)))
      (test get sync/timeout wait-limit get)
      (if late? 1 0)))
  (test 0 values late)
  (set! stop? #t)
  (test checker sync/timeout wait-limit checker)
  (test sender sync/timeout wait-limit sender)
  (filesystem-change-evt-cancel evt)
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so))
  (delete-directory dir))
;; ----------------------------------------
;; Whether a read that will wait looks for input that is already in the
;; socket, or leaves it to the scheduler's next check of the OS, is the
;; port's own setting: `tcp-port-skip-waiting-read!`. Both halves of a
;; connection share one socket, so either half sets it and either half
;; reads it back, and what reads back is what was asked for.

(let-values ([(ci co si so) (tcp-pair)])
  (test #f tcp-port-skips-waiting-read? si)
  (test #f tcp-port-skips-waiting-read? so)
  (test (void) tcp-port-skip-waiting-read! si #t)
  (test #t tcp-port-skips-waiting-read? si)
  (test #t tcp-port-skips-waiting-read? so)
  ;; the other end of the connection is a socket of its own
  (test #f tcp-port-skips-waiting-read? ci)
  (test #f tcp-port-skips-waiting-read? co)
  ;; any true value asks for it, and either half sets it
  (test (void) tcp-port-skip-waiting-read! so 'yes)
  (test #t tcp-port-skips-waiting-read? si)
  (test (void) tcp-port-skip-waiting-read! so #f)
  (test #f tcp-port-skips-waiting-read? si)
  (err/rt-test (tcp-port-skips-waiting-read? (open-input-bytes #"")) exn:fail:contract?)
  (err/rt-test (tcp-port-skip-waiting-read! (open-output-nowhere) #t) exn:fail:contract?)
  (err/rt-test (tcp-port-skip-waiting-read! si) exn:fail:contract:arity?)
  (for-each close-input-port (list ci si))
  (for-each close-output-port (list co so))
  ;; a closed port has no socket
  (err/rt-test (tcp-port-skips-waiting-read? si) exn:fail?)
  (err/rt-test (tcp-port-skip-waiting-read! so #t) exn:fail?))

;; What the setting costs and saves. The cost of leaving the input to the
;; scheduler is one scheduler round, which is the quantum of every other
;; runnable thread, so the test compares the read against a plain
;; `(sleep 0)` with the same threads running, which is exactly one
;; scheduler round. Since the comparison is against that measurement and
;; not against a time, the machine's load cancels out. Both polarities are
;; measured on one port of one process: without the setting the read must
;; cost much less than a round, and with it the read must cost a round ---
;; except on BC, which never tells rktio that a read will wait and never
;; keeps a read registration, so the setting does nothing there.

(when (memq (system-type) '(unix macosx))
  (let ()
    (define busy-count 4)
    (define sample-count 51)
    (define stop? #f)
    (define busy
      (for/list ([i (in-range busy-count)])
        (thread (lambda ()
                  (let loop ([x 0.0])
                    (unless stop? (loop (+ x (sqrt (+ 1.0 x))))))))))
    (define-values (ci co si so) (tcp-pair))
    (define (median l)
      (list-ref (sort l <) (quotient (length l) 2)))
    ;; median of `sample-count` runs of `thunk`, after `before` each time
    (define (timed before thunk)
      (median (for/list ([i (in-range sample-count)])
                (before)
                (define t0 (current-inexact-monotonic-milliseconds))
                (thunk)
                (- (current-inexact-monotonic-milliseconds) t0))))
    ;; lets the byte reach the socket without asking the port anything,
    ;; since `byte-ready?` and the like would make the next read look, and
    ;; without sleeping, which would let the scheduler check the OS
    (define (spin-briefly)
      (define t0 (current-inexact-monotonic-milliseconds))
      (let loop ()
        (when ((- (current-inexact-monotonic-milliseconds) t0) . < . 0.5)
          (loop))))
    (define (arm-and-send)
      (send co #"b")
      (spin-briefly))
    ;; the port's own state: a wait registers the socket, and the read that
    ;; ends the wait is short, which is what lets a next read skip
    (define arming (in-thread (lambda () (read-byte si))))
    (sleep 0.05)
    (send co #"a")
    (define armed (arming))
    (test 97 'armed armed)
    ;; only then are the measurements about the skip: with the arming gone
    ;; wrong, the byte that `timed` sends is not the one the read below takes,
    ;; and `read-byte` has no timeout, so measuring would hang the file until
    ;; its outer alarm instead of reporting this failure
    (when (eqv? 97 armed)
      (define round-cost (timed void (lambda () (sleep 0))))
      (define read-cost (timed arm-and-send (lambda () (read-byte si))))
      (test #t
            (lambda (read-cost round-cost)
              (or (read-cost . < . (/ round-cost 4))
                  (list 'read read-cost 'round round-cost)))
            read-cost round-cost)
      ;; the same port, now asked for the skip: the same read waits for the
      ;; scheduler's next check of the OS, which is a round
      (tcp-port-skip-waiting-read! si #t)
      (define skip-cost (timed arm-and-send (lambda () (read-byte si))))
      (test #t
            (lambda (skip-cost round-cost)
              (or (skip-cost . > . (/ round-cost 2))
                  (and (eq? 'racket (system-type 'vm))
                       (skip-cost . < . (/ round-cost 4)))
                  (list 'skip skip-cost 'round round-cost 'vm (system-type 'vm))))
            skip-cost round-cost)
      ;; and asked no more, it looks again
      (tcp-port-skip-waiting-read! si #f)
      (define back-cost (timed arm-and-send (lambda () (read-byte si))))
      (test #t
            (lambda (back-cost round-cost)
              (or (back-cost . < . (/ round-cost 4))
                  (list 'back back-cost 'round round-cost)))
            back-cost round-cost)
      ;; in the log, so a run that passes still says how far apart the two
      ;; polarities were on that machine
      (printf "tcp-port-skip-waiting-read!: round ~a read ~a skip ~a back ~a (ms, p50, ~a busy)\n"
              round-cost read-cost skip-cost back-cost busy-count))
    (set! stop? #t)
    (for ([t (in-list busy)])
      (test t sync/timeout wait-limit t))
    (close-input-port ci)
    (close-input-port si)
    (close-output-port co)
    (close-output-port so)))

(report-errs)
