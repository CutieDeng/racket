#lang racket/base
;; Streams over Unix-domain sockets, through the C library. Not on Windows.

(require (only-in ffi/file security-guard-check-file)
         ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         ffi/unsafe/port
         (only-in '#%unsafe unsafe-make-security-guard-at-root)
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

(define (gone who) (error who "the custodian has been shut down"))

(define (address bs)
  (define a (make-bytes (+ 2 PATH-SIZE) 0))
  (cond [mac? (bytes-set! a 0 (bytes-length a)) (bytes-set! a 1 AF-UNIX)]
        [else (integer->integer-bytes AF-UNIX 2 #f (system-big-endian?) a 0)])
  (bytes-copy! a 2 bs)
  a)

(define (prepare! fd) (fcntl fd F-SETFD FD-CLOEXEC) (fcntl fd F-SETFL O-NONBLOCK))
(define (new-socket)                    ; -> descriptor, negative after an error
  (define fd (socket AF-UNIX SOCK-STREAM 0))
  (when (>= fd 0) (prepare! fd))
  fd)
;; for short work that raises nothing
(define-syntax-rule (atomically e ...) (begin (start-atomic) (begin0 (let () e ...) (end-atomic))))

;; Files are looked at and deleted in atomic mode, where a security guard, which is the application's, may not run. It is
;; asked before, for everything at once
(define no-guard (unsafe-make-security-guard-at-root))
(define-syntax-rule (unguarded e ...) (parameterize ([current-security-guard no-guard]) e ...))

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
     ;; This thread may be killed at any time, so the descriptor always has an owner: at first the custodian by itself, then
     ;; the ports. Once it is closed, its number can be something else's, so only `step` uses it
     (define ours? #f)                   ; only touched in atomic mode, as is the descriptor's owner
     (define fd #f)
     (define over (make-semaphore 0))
     (define (give-up _) (when ours? (set! ours? #f) (unsafe-fd->evt fd 'remove) (close fd) (semaphore-post over)))
     ;; e ... in atomic mode, while the descriptor is ours -> their value, which is not #f
     (define-syntax-rule (step e ...) (or (atomically (and ours? (let () e ...))) (gone who)))
     (define registration #f)
     (define stream #f)
     (define returned? #f)
     (define where (address bs))
     ;; a break or an error leaves nothing open
     (dynamic-wind
      void
      (lambda ()
        (atomically
         (set! fd (new-socket))
         (when (>= fd 0)
           (set! ours? #t)
           (set! registration (register-custodian-shutdown give-up give-up))
           (unless registration (give-up #f))))
        (when (< fd 0) (fail who "cannot create a socket" path (saved-errno)))
        (let try ()
          (define errno (step (if (zero? (connect fd where (+ 2 PATH-SIZE))) 0 (saved-errno))))
          (cond
            [(zero? errno) (void)]
            [(= errno EINTR) (try)]
            ;; Linux: the listener's queue is full; it says nothing about when to try again
            [(= errno EAGAIN) (sleep 0.02) (try)]
            [(= errno EINPROGRESS)
             (sync (step (unsafe-fd->evt fd 'write)) (semaphore-peek-evt over))
             (define e (step (unsafe-fd->evt fd 'remove) (getsockopt fd SOL-SOCKET SO-ERROR)))
             (unless (zero? e) (fail who "cannot connect" path e))]
            [else (fail who "cannot connect" path errno)]))
        (step (set! stream (fd->stream fd (if (path? path) (path->string path) path))) (set! ours? #f) #t)
        (set! returned? #t)
        stream)
      (lambda ()
        (atomically (give-up #f))
        (unregister-custodian-shutdown give-up registration)
        (when (and stream (not returned?)) ((ssh-stream-abandon stream))))))))

;; backlog: connections that wait for an accept. Beyond it, macOS refuses them, and on Linux they wait.
;; mode: permissions of the socket's file; remove-existing?: whether to delete a socket that is there already
;; Streams belong to the custodian that was current here.
(define (make-unix-listener path #:mode [mode #o600] #:remove-existing? [remove-existing? #f] #:backlog [backlog 128])
  (define who 'unix-listener)
  (define bs (check who path))
  (define file (bytes->path bs))
  (security-guard-check-file who file '(exists write delete))
  (when (and remove-existing? (eqv? #o140000 (bitwise-and #o170000 (hash-ref (with-handlers ([exn:fail:filesystem? (lambda (e) (hasheq))]) (file-or-directory-stat file #t)) 'mode 0))))
    (delete-file file))
  ;; to tell later whether the file is still this listener's: another may have replaced it
  (define (identity)
    (with-handlers ([exn:fail:filesystem? (lambda (e) #f)])
      (define h (unguarded (file-or-directory-stat file #t)))
      (cons (hash-ref h 'device-id) (hash-ref h 'inode))))
  (define own #f)
  (define queue (make-channel))
  (define closed (make-semaphore 0))
  (define closed-evt (semaphore-peek-evt closed))
  ;; This thread may be killed at any time, so the custodian owns the descriptor and the file from the start. The descriptor
  ;; is used and closed in atomic mode: afterwards, its number can be something else's
  (define fd #f)
  (define open? #f)
  (define registration #f)
  (define (shutdown)
    (atomically
     (when open?
       (set! open? #f)
       (unsafe-fd->evt fd 'remove)
       (close fd)
       (when (and own (equal? own (identity))) (with-handlers ([exn:fail:filesystem? void]) (unguarded (delete-file file))))
       (semaphore-post closed))))
  ;; by any thread, also one that may not end the thread below
  (define (close!) (unregister-custodian-shutdown queue registration) (shutdown))
  ;; e ... in atomic mode, while the descriptor is ours -> their value, which is not #f
  (define-syntax-rule (step e ...) (or (atomically (and open? (let () e ...))) (gone who)))
  ;; gives to whoever accepts, unless the listener is closed first -> whether it goes on
  (define (give v) (and (eq? queue (sync (wrap-evt (channel-put-evt queue v) (lambda (_) queue)) closed-evt)) #t))
  (define (start!)
    (atomically
     (set! fd (new-socket))
     (when (>= fd 0)
       (set! open? #t)
       (set! registration (register-custodian-shutdown queue (lambda (_) (shutdown)) #:at-exit? #t))
       (unless registration (shutdown))))
    (when (< fd 0) (fail who "cannot create a socket" path (saved-errno)))
    ;; bind creates the file with these permissions; setting them afterwards would leave a moment without
    ;; the mask is the whole process's, so nothing else may run, or end this thread, in between
    (define where (address bs))
    (define mask (bitwise-and #o777 (bitwise-not mode)))
    (define bound
      (step
       (define old (umask mask))
       (define e (if (zero? (bind fd where (+ 2 PATH-SIZE))) 0 (saved-errno)))
       (umask old)
       (when (zero? e) (set! own (identity)))
       e))
    (unless (zero? bound) (fail who "cannot bind" path bound))
    (define listening (step (if (zero? (listen fd backlog)) 0 (saved-errno))))
    (unless (zero? listening) (fail who "cannot listen" path listening))
    (define ready (step (unsafe-fd->evt fd 'read)))
    (void
     (thread
      (lambda ()
        (let loop ()
          (unless (eq? closed-evt (sync ready closed-evt))
            ;; -> #f when the listener is closed, a stream or an error's number
            (define c
              (atomically (and open? (let ([c (accept fd #f #f)]) (cond [(< c 0) (saved-errno)] [else (prepare! c) (fd->stream c #f)])))))
            (cond
              [(not c) (void)]
              [(ssh-stream? c)
               ;; a connection that was taken and is not served
               (if (give c) (loop) ((ssh-stream-abandon c)))]
              [(memv c (list EAGAIN EINTR ECONNABORTED)) (loop)]
              ;; out of descriptors, for one: tell whoever accepts, and go on
              [(give (exn:fail:network:errno (format "unix-listener: accept failed\n  system error: errno=~a" c) (current-continuation-marks) (cons c 'posix)))
               (loop)])))))))
  ;; A break or an error leaves neither the descriptor nor the file. A break that came meanwhile may show only at the next
  ;; change of threads; so there is one while the end still closes everything
  (define started? #f)
  (dynamic-wind void (lambda () (start!) (sleep 0) (set! started? #t)) (lambda () (unless started? (close!))))
  (ssh-listener (wrap-evt queue (lambda (s) (if (exn? s) (raise s) s)))
                close!
                (if (path? path) (path->string path) path)
                closed-evt))
