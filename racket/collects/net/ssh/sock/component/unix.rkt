#lang racket/base
;; Streams over Unix-domain sockets, through the C library. Not on Windows.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         ffi/unsafe/port
         "../util/interface.rkt")

(provide unix-sockets?
         make-unix-dialer
         make-unix-listener)

(define os (system-type 'os*))
(define mac? (eq? os 'macosx))
;; the constants and layouts below are those of macOS and Linux
(define unix-sockets? (and (memq os '(macosx linux)) #t))

(define-syntax-rule (define-c name type) (define name (and unix-sockets? (get-ffi-obj 'name #f type))))
(define-c socket (_fun #:save-errno 'posix _int _int _int -> _int))
(define-c connect (_fun #:save-errno 'posix _int _bytes _uint32 -> _int))
(define-c bind (_fun #:save-errno 'posix _int _bytes _uint32 -> _int))
(define-c listen (_fun #:save-errno 'posix _int _int -> _int))
(define-c accept (_fun #:save-errno 'posix _int _pointer _pointer -> _int))
(define-c close (_fun _int -> _int))
(define-c fcntl (_fun #:save-errno 'posix #:varargs-after 2 _int _int _long -> _int))
(define-c umask (_fun _uint32 -> _uint32))
(define-c getsockopt (_fun _int _int _int (v : (_ptr o _int)) (n : (_ptr io _uint32) = 4) -> (r : _int) -> (if (zero? r) v -1)))

(define-c strerror (_fun _int -> _string/locale))

(define AF-UNIX 1)
(define SOCK-STREAM 1)
(define F-SETFD 2) (define FD-CLOEXEC 1) (define F-SETFL 4)
(define O-NONBLOCK (if mac? 4 #o4000))
(define EAGAIN (if mac? 35 11)) (define EINPROGRESS (if mac? 36 115)) (define EINTR 4) (define ECONNABORTED (if mac? 53 103))
(define SOL-SOCKET (if mac? #xFFFF 1)) (define SO-ERROR (if mac? #x1007 4))
(define PATH-SIZE (if mac? 104 108))

(define (fail who what path errno)
  (raise (exn:fail:network:errno (format "~a: ~a\n  path: ~a\n  system error: ~a; errno=~a" who what path (strerror errno) errno) (current-continuation-marks) (cons errno 'posix))))

(define (check who path)
  (unless unix-sockets? (raise (exn:fail:unsupported (format "~a: Unix sockets are not supported on this platform" who) (current-continuation-marks))))
  ;; the system would take a relative path from the directory of the process, not from current-directory
  (define bs (path->bytes (path->complete-path path)))
  (when (or (zero? (bytes-length bs)) (>= (bytes-length bs) PATH-SIZE) (for/or ([b bs]) (eqv? b 0)))
    (raise-arguments-error who (format "a complete socket path must have 1 to ~a bytes without NUL" (sub1 PATH-SIZE)) "path" path))
  bs)

(define (address bs)
  (define a (make-bytes (+ 2 PATH-SIZE) 0))
  (cond [mac? (bytes-set! a 0 (bytes-length a)) (bytes-set! a 1 AF-UNIX)]
        [else (integer->integer-bytes AF-UNIX 2 #f (system-big-endian?) a 0)])
  (bytes-copy! a 2 bs)
  a)

(define (prepare! fd) (fcntl fd F-SETFD FD-CLOEXEC) (fcntl fd F-SETFL O-NONBLOCK))
(define (new-socket who path)
  (define fd (socket AF-UNIX SOCK-STREAM 0))
  (when (< fd 0) (fail who "cannot create a socket" path (saved-errno)))
  (prepare! fd)
  fd)

;; the socket is closed when both ports are; either may be closed alone
(define (fd->stream fd path)
  (define-values (in out) (unsafe-socket->port fd #"unix-socket" '()))
  (file-stream-buffer-mode out 'none)
  (define (finish) (close-output-port out) (close-input-port in))
  (ssh-stream in out finish finish path))

(define (make-unix-dialer)
  (ssh-dialer
   (lambda (path)
     (define who 'unix-dialer)
     (unless (path-string? path) (raise-argument-error who "path-string?" path))
     (define bs (check who path))
     ;; no thread switch between getting the descriptor and giving it to an owner, unless it must wait
     (define fd (new-socket who path))
     (define done? #f)
     (dynamic-wind
      void
      (lambda ()
        (let try ()
          (define r (connect fd (address bs) (+ 2 PATH-SIZE)))
          (define errno (if (zero? r) 0 (saved-errno)))
          (cond
            [(zero? r) (void)]
            [(= errno EINTR) (try)]
            ;; Linux: the listener's queue is full; it says nothing about when to try again
            [(= errno EAGAIN) (sleep 0.02) (try)]
            [(= errno EINPROGRESS)
             (sync (unsafe-fd->evt fd 'write)) (unsafe-fd->evt fd 'remove)
             (define e (getsockopt fd SOL-SOCKET SO-ERROR))
             (unless (zero? e) (fail who "cannot connect" path e))]
            [else (fail who "cannot connect" path errno)]))
        (begin0 (fd->stream fd (if (path? path) (path->string path) path)) (set! done? #t)))
      (lambda () (unless done? (close fd) (set! done? #t)))))))

;; backlog: connections that wait for an accept. Beyond it, macOS refuses them, and on Linux they wait.
;; mode: permissions of the socket's file; remove-existing?: whether to delete a socket that is there already
;; Streams belong to the custodian that was current here.
(define (make-unix-listener path #:mode [mode #o600] #:remove-existing? [remove-existing? #f] #:backlog [backlog 128])
  (define who 'unix-listener)
  (define bs (check who path))
  (define file (bytes->path bs))
  (when (and remove-existing? (eqv? #o140000 (bitwise-and #o170000 (hash-ref (with-handlers ([exn:fail:filesystem? (lambda (e) (hasheq))]) (file-or-directory-stat file #t)) 'mode 0))))
    (delete-file file))
  (define fd (new-socket who path))
  ;; bind creates the file with these permissions; setting them afterwards would leave a moment without
  ;; the mask is the whole process's, so nothing else may run, or end this thread, in between
  (define where (address bs))
  (define mask (bitwise-and #o777 (bitwise-not mode)))
  (start-atomic)
  (define old (umask mask))
  (define bound (bind fd where (+ 2 PATH-SIZE)))
  (define errno (if (zero? bound) 0 (saved-errno)))
  (umask old)
  (end-atomic)
  (unless (zero? bound) (close fd) (fail who "cannot bind" path errno))
  (unless (zero? (listen fd backlog)) (let ([e (saved-errno)]) (close fd) (delete-file file) (fail who "cannot listen" path e)))
  ;; to tell later whether the file is still this listener's: another may have replaced it
  (define (identity)
    (with-handlers ([exn:fail:filesystem? (lambda (e) #f)])
      (define h (file-or-directory-stat file #t))
      (cons (hash-ref h 'device-id) (hash-ref h 'inode))))
  (define own (identity))
  (define ready (unsafe-fd->evt fd 'read))
  (define queue (make-channel))
  (define closed (make-semaphore 0))
  (define closed-evt (semaphore-peek-evt closed))
  (define open? #t)
  ;; the descriptor is used and closed in atomic mode: afterwards, its number can be something else's
  (define-syntax-rule (atomically e ...) (begin (start-atomic) (begin0 (let () e ...) (end-atomic))))
  (define (shutdown)
    (atomically
     (when open?
       (set! open? #f)
       (unsafe-fd->evt fd 'remove)
       (close fd)
       (when (and own (equal? own (identity))) (with-handlers ([exn:fail:filesystem? void]) (delete-file file)))
       (semaphore-post closed))))
  ;; gives to whoever accepts, unless the listener is closed first -> whether it goes on
  (define (give v) (and (eq? queue (sync (wrap-evt (channel-put-evt queue v) (lambda (_) queue)) closed-evt)) #t))
  (void
   (thread
    (lambda ()
      (let loop ()
        (unless (eq? closed-evt (sync ready closed-evt))
          (define-values (c errno) (atomically (if open? (let ([c (accept fd #f #f)]) (values c (if (< c 0) (saved-errno) 0))) (values #f 0))))
          (cond
            [(not c) (void)]
            [(>= c 0)
             (prepare! c)
             (define s (fd->stream c #f))
             ;; a connection that was taken and is not served
             (if (give s) (loop) ((ssh-stream-abandon s)))]
            [(memv errno (list EAGAIN EINTR ECONNABORTED)) (loop)]
            ;; out of descriptors, for one: tell whoever accepts, and go on
            [(give (exn:fail:network:errno (format "unix-listener: accept failed\n  system error: errno=~a" errno) (current-continuation-marks) (cons errno 'posix)))
             (loop)]))))))
  (define registration (register-custodian-shutdown queue (lambda (_) (shutdown)) #:at-exit? #t))
  (ssh-listener (wrap-evt queue (lambda (s) (if (exn? s) (raise s) s)))
                ;; by any thread, also one that may not end the thread above
                (lambda () (unregister-custodian-shutdown queue registration) (shutdown))
                (if (path? path) (path->string path) path)
                closed-evt))
