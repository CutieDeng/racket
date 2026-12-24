#lang racket/base
;; Terminals through the C library: the local one in raw mode, and pseudo-terminals with a program in them.
;; macOS and Linux.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         ffi/unsafe/port
         "../../program/util/interface.rkt"
         "../util/modes.rkt"
         "../util/termios.rkt")

(provide terminals?
         terminal-spec
         terminal-size-changes
         call-with-raw-terminal
         spawn-in-pty)

(define os (system-type 'os*))
(define mac? (eq? os 'macosx))
(define terminals? (and (memq os '(macosx linux)) #t))
(define libutil (and terminals? (if mac? (ffi-lib #f) (ffi-lib "libutil" '("1" #f) #:fail (lambda () (ffi-lib #f))))))
(define-syntax-rule (define-c name type) (define name (and terminals? (get-ffi-obj 'name #f type))))
(define-syntax-rule (define-c? name type) (define name (and terminals? (get-ffi-obj 'name #f type (lambda () #f)))))
(define-c isatty (_fun _int -> _bool))
(define-c tcgetattr (_fun #:save-errno 'posix _int _bytes -> _int))
(define-c tcsetattr (_fun #:save-errno 'posix _int _int _bytes -> _int))
(define-c cfmakeraw (_fun _bytes -> _void))
(define-c ioctl (_fun #:save-errno 'posix #:varargs-after 2 _int _ulong _bytes -> _int))
(define-c close (_fun _int -> _int))
(define-c fcntl (_fun #:varargs-after 2 _int _int _long -> _int))
(define-c waitpid (_fun #:save-errno 'posix _int (s : (_ptr o _int)) _int -> (r : _int) -> (cons r s)))
(define-c kill (_fun _int _int -> _int))
(define-c tcgetpgrp (_fun _int -> _int))
(define-c ptsname_r (_fun _int _bytes _size -> _int))
(define openpty (and terminals? (get-ffi-obj 'openpty libutil (_fun #:save-errno 'posix (m : (_ptr o _int)) (s : (_ptr o _int)) _bytes _pointer _bytes -> (r : _int) -> (values r m s)))))

(define TIOCGWINSZ (if mac? #x40087468 #x5413))
(define TIOCSWINSZ (if mac? #x80087467 #x5414))
(define (need who) (unless terminals? (raise (exn:fail:unsupported (format "~a: not supported on this platform" who) (current-continuation-marks)))))

(define (get-size fd)   ; -> list of rows columns width height, or #f
  (define b (make-bytes 8 0))
  (and (zero? (ioctl fd TIOCGWINSZ b))
       (for/list ([i '(0 2 4 6)]) (integer-bytes->integer b #f (system-big-endian?) i (+ i 2)))))
(define (size-bytes p) (apply bytes-append (for/list ([v (list (pty-spec-rows p) (pty-spec-columns p) (pty-spec-width p) (pty-spec-height p))]) (integer->integer-bytes (min v 65535) 2 #f (system-big-endian?)))))

;; ================================ the local terminal

(define TERMIOS 256)      ; more than any struct termios
(define (attributes fd)
  (define b (make-bytes TERMIOS 0))
  (and (zero? (tcgetattr fd b)) b))
(define (port-fd port) (unsafe-port->file-descriptor port))

;; port: a terminal's port -> pty-spec with its size and modes, or #f when it is not a terminal
(define (terminal-spec port term)
  (need 'terminal-spec)
  (define fd (port-fd port))
  (define a (and fd (isatty fd) (attributes fd)))
  (define s (and a (get-size fd)))
  (and s (pty-spec term (cadr s) (car s) (caddr s) (cadddr s) (termios-modes os a))))

;; calls proc with a new pty-spec each time the size changes, until the thread that this returns is killed.
;; There is no notice of a change (SIGWINCH is not available), so it looks every `interval` seconds.
(define (terminal-size-changes port spec proc #:interval [interval 0.25])
  (need 'terminal-size-changes)
  (define fd (port-fd port))
  (thread (lambda ()
            (let loop ([spec spec])
              (sleep interval)
              (define s (get-size fd))
              (define new (if s (struct-copy pty-spec spec [rows (car s)] [columns (cadr s)] [width (caddr s)] [height (cadddr s)]) spec))
              (unless (equal? new spec) (proc new))
              (loop new)))))

;; Runs proc with the terminal passing every byte through: no echo, no line editing, no signals from keys. The old
;; state comes back however proc ends, also when this thread is killed or the process exits by `exit`.
(define (call-with-raw-terminal port proc)
  (need 'call-with-raw-terminal)
  (define fd (port-fd port))
  (define old (and fd (attributes fd)))
  (unless old (raise-arguments-error 'call-with-raw-terminal "not a terminal" "port" port))
  (define raw (bytes-copy old))
  (cfmakeraw raw)
  (define TCSADRAIN 1)
  (define (restore) (tcsetattr fd TCSADRAIN old))
  (define flush (plumber-add-flush! (current-plumber) (lambda (h) (restore))))
  (define over (make-semaphore 0))
  (define me (current-thread))
  (parameterize ([current-custodian (make-custodian-at-root)])
    (thread (lambda () (unless (eq? over (sync over me)) (restore) (plumber-flush-handle-remove! flush)))))
  (dynamic-wind
   (lambda () (tcsetattr fd TCSADRAIN raw))
   proc
   (lambda () (restore) (plumber-flush-handle-remove! flush) (semaphore-post over))))

;; ================================ programs in pseudo-terminals

(define-c posix_spawn_file_actions_init (_fun _pointer -> _int))
(define-c posix_spawn_file_actions_destroy (_fun _pointer -> _int))
(define-c posix_spawn_file_actions_addopen (_fun _pointer _int _bytes _int _uint32 -> _int))
(define-c posix_spawn_file_actions_adddup2 (_fun _pointer _int _int -> _int))
(define-c? posix_spawn_file_actions_addchdir_np (_fun _pointer _path -> _int))
(define-c? posix_spawn_file_actions_addclosefrom_np (_fun _pointer _int -> _int))
(define-c posix_spawnattr_init (_fun _pointer -> _int))
(define-c posix_spawnattr_destroy (_fun _pointer -> _int))
(define-c posix_spawnattr_setflags (_fun _pointer _short -> _int))
(define-c posix_spawnattr_setsigmask (_fun _pointer _bytes -> _int))
(define-c posix_spawnattr_setsigdefault (_fun _pointer _bytes -> _int))
(define-c sigemptyset (_fun _bytes -> _int))
(define-c sigfillset (_fun _bytes -> _int))
(define-c posix_spawn (_fun (pid : (_ptr o _int)) _path _pointer _pointer _pointer _pointer -> (r : _int) -> (values r pid)))
(define SETSIGDEF 4) (define SETSIGMASK 8)
(define SETSID (if mac? #x400 #x80))
(define CLOEXEC-DEFAULT (if mac? #x4000 0))      ; the child gets only what the file actions open

(define (c-strings l)
  (define p (malloc 'raw (* (ctype-sizeof _pointer) (add1 (length l)))))
  (define strings (for/list ([s l]) (define n (bytes-length s)) (define q (malloc 'raw (add1 n))) (memcpy q s n) (ptr-set! q _byte n 0) q))
  (for ([q strings] [i (in-naturals)]) (ptr-set! p _pointer i q))
  (ptr-set! p _pointer (length l) #f)
  (values p (lambda () (for-each free strings) (free p))))

;; Starts a program with a new pseudo-terminal as its controlling terminal and as standard input, output and error.
;; path: full path of the program; arguments: byte strings, including the zeroth; env: list of (cons name value) byte strings
;; -> program. When the current custodian ends, the terminal closes, which hangs up on the programs in it.
(define (spawn-in-pty spec path arguments env #:directory [directory #f])
  (need 'spawn-in-pty)
  (define owner (current-custodian))
  (define result #f)                    ; procedure that returns or raises
  ;; In a thread that nobody else ends: killing this one in between would leave descriptors open, and a process that
  ;; nobody hangs up on or collects. Only the ports belong to the caller's custodian.
  (parameterize-break #f
    (sync (parameterize ([current-custodian (make-custodian-at-root)])
            (thread (lambda ()
                      (set! result
                            (with-handlers ([(lambda (e) #t) (lambda (e) (lambda () (raise e)))])
                              (define p (start-in-pty owner spec path arguments env directory))
                              (lambda () p))))))))
  (result))

(define SIGHUP 1)
(define (start-in-pty owner spec path arguments env directory)
  (define who 'spawn-in-pty)
  (define-values (r master slave) (openpty #f #f (size-bytes spec)))
  (unless (zero? r) (error who "no pseudo-terminal\n  system error: errno=~a" (saved-errno)))
  (define owner? #t)
  (define actions (malloc 'raw 1024)) (define attr (malloc 'raw 1024))
  (define-values (argv free-argv) (c-strings arguments))
  (define-values (envp free-envp) (c-strings (for/list ([e env]) (bytes-append (car e) #"=" (cdr e)))))
  (dynamic-wind
   void
   (lambda ()
     (fcntl master 2 1) (fcntl slave 2 1)           ; close on exec
     (fcntl master 4 (if mac? 4 #o4000))            ; nonblocking, as ports need it
     (define a (attributes slave))
     (termios-apply-modes os a (pty-spec-modes spec))
     (tcsetattr slave 0 a)
     (define name (make-bytes 256 0))
     (unless (zero? (ptsname_r master name 256)) (error who "no name for the pseudo-terminal"))
     (posix_spawn_file_actions_init actions) (posix_spawnattr_init attr)
     (when directory
       (unless posix_spawn_file_actions_addchdir_np (error who "a directory is not supported by this C library"))
       (posix_spawn_file_actions_addchdir_np actions directory))
     ;; opened by the leader of a new session, it becomes the controlling terminal
     (posix_spawn_file_actions_addopen actions 0 name 2 0)
     (posix_spawn_file_actions_adddup2 actions 0 1)
     (posix_spawn_file_actions_adddup2 actions 0 2)
     (when posix_spawn_file_actions_addclosefrom_np (posix_spawn_file_actions_addclosefrom_np actions 3))
     (define all (make-bytes 128 0)) (define none (make-bytes 128 0)) (sigfillset all) (sigemptyset none)
     (posix_spawnattr_setsigdefault attr all) (posix_spawnattr_setsigmask attr none)
     (posix_spawnattr_setflags attr (bitwise-ior SETSID SETSIGDEF SETSIGMASK CLOEXEC-DEFAULT))
     (define-values (e pid) (posix_spawn path actions attr argv envp))
     (posix_spawn_file_actions_destroy actions) (posix_spawnattr_destroy attr)
     (unless (zero? e) (error who "cannot start the program\n  program: ~a\n  system error: errno=~a" path e))
     (define in #f) (define out #f)
     (define (closed?) (not (and in (not (and (port-closed? in) (port-closed? out))))))
     (define status #f)
     (define done (make-semaphore 0))
     ;; whether the terminal has become the controlling terminal of the program's session, as far as is known
     (define controlling? #f)
     (define (look!) (start-atomic) (unless (closed?) (set! controlling? (positive? (tcgetpgrp master)))) (end-atomic))
     ;; somebody has to collect the process, also when the caller's custodian ends; there is no notice of its end
     (define (collect)
       (let loop ([pause 0.005] [open? #t])
         (define r (waitpid pid 1))
         (cond [(not (zero? (car r))) (set! status (if (= (car r) pid) (cdr r) 0)) (semaphore-post done)]
               [(and open? (closed?))
                ;; The system hangs up on the programs of a controlling terminal only. On macOS it is none until a program
                ;; opens it by its own name, which shells do as they start and others never do.
                (unless controlling? (kill (- pid) SIGHUP))
                (loop 0.005 #f)]
               [else
                (when (and open? (not controlling?)) (look!))
                (sleep pause)
                (loop (min 0.1 (* pause 1.5)) open?)])))
     (dynamic-wind
      void
      (lambda ()
        (define-values (i o) (parameterize ([current-custodian owner]) (unsafe-file-descriptor->port master 'pty '(read write))))
        (set! owner? #f)
        (set! in i) (set! out o)
        ;; a custodian that has ended closes nothing any more
        (when (custodian-shut-down? owner)
          (close-input-port in) (close-output-port out)
          (error who "the custodian has been shut down")))
      (lambda () (thread collect)))
     (file-stream-buffer-mode out 'none)
     (program out (until-hangup in) #f
              (lambda ()
                (sync (semaphore-peek-evt done))
                (define sig (bitwise-and status 127))
                (if (zero? sig) (bitwise-and 255 (arithmetic-shift status -8)) (cons 'signal sig)))
              (lambda (spec) (unless (port-closed? out) (ioctl master TIOCSWINSZ (size-bytes spec))) (void))
              ;; the leader of a session leads its process group, too; the number is not reused before the wait above
              (lambda (n) (unless status (kill (- pid) n)) (void))))
   (lambda ()
     (close slave)
     (when owner? (close master))
     (free-argv) (free-envp) (free actions) (free attr))))

;; Linux reports an input/output error where the last process has left the terminal; that is its end
(define (until-hangup in)
  (define (ended e) eof)
  (make-input-port 'pty
                   (lambda (bs) (define n (with-handlers ([exn:fail? ended]) (read-bytes-avail!* bs in))) (if (eqv? n 0) (wrap-evt in (lambda (_) 0)) n))
                   #f
                   (lambda () (close-input-port in))))
