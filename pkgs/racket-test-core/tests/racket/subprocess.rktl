
(load-relative "testing.rktl")

(require racket/system
         racket/file
         ffi/unsafe/port)

(Section 'subprocess)

(let ()
  (local-require ffi/unsafe/atomic)
  (when (in-atomic-mode?)
    (error "oops0\n")))

(define self
  (parameterize ([current-directory (find-system-path 'orig-dir)])
    (find-executable-path (find-system-path 'exec-file) #f)))
(define cat (or (find-executable-path
		 (if (eq? 'windows (system-type))
		     "cat.exe"
		     "cat")
		 #f)
		;; a likely place to find `cat.exe`:
		(let ([cat "c:/program files/git/usr/bin/cat.exe"])
		  (and (file-exists? cat)
		       (simple-form-path cat)))))

(define tmpfile (build-path (find-system-path 'temp-dir) "cattmp"))
(define tmpfile2 (build-path (find-system-path 'temp-dir) "cattmp2"))

(unless cat
  (error "\"cat\" executable not found"))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;; process* tests
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Simple `process' tests using "cat"

(let ([p (process* cat)])
  (fprintf (cadr p) "Hello\n")
  (close-output-port (cadr p))
  (test "Hello" read-line (car p))
  (test eof read-line (car p))
  (test eof read-line (cadddr p))

  ((list-ref p 4) 'wait)
  (test 'done-ok (list-ref p 4) 'status)

  (close-input-port (car p))
  (close-input-port (cadddr p)))

;; Generate output to stderr as well as stdout

(define (nosuchfile-test dash nosuchfile)
  (let ([p (process* cat dash nosuchfile)])
    (fprintf (cadr p) "Hello\n")
    (close-output-port (cadr p))
    (test "Hello" read-line (car p))
    (test eof read-line (car p))
    (test '("nosuchfile")
          regexp-match "nosuchfile" (read-line (cadddr p)))
    (test eof read-line (cadddr p))

    ((list-ref p 4) 'wait)
    (test 'done-error (list-ref p 4) 'status)

    (close-input-port (car p))
    (close-input-port (cadddr p))))
(nosuchfile-test "-" "nosuchfile")
(nosuchfile-test #"-" (string->path "nosuchfile"))
(nosuchfile-test (string->path "-") "nosuchfile")

;; Redirect stderr to stdout:

(let ([p (process*/ports #f #f 'stdout cat "-" "nosuchfile")])
  (test #t file-stream-port? (car p))
  (test #t file-stream-port? (cadr p))
  (test #f cadddr p)

  (fprintf (cadr p) "Hello\n")
  (close-output-port (cadr p))
  (test "Hello" read-line (car p))
  (test '("nosuchfile")
        regexp-match "nosuchfile" (read-line (car p)))
  (test eof read-line (car p))

  ((list-ref p 4) 'wait)
  (test 'done-error (list-ref p 4) 'status)
  
  (close-input-port (car p)))

;; Supply file for stdout

(let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
  (let ([p (process*/ports f #f #f cat)])
    (test #f car p)

    (fprintf (cadr p) "Hello\n")
    (close-output-port (cadr p))
    (test eof read-line (cadddr p))

    ((list-ref p 4) 'wait)
    (test 'done-ok (list-ref p 4) 'status)

    (close-output-port f)
    (test 6 file-size tmpfile)
    (test 'Hello with-input-from-file tmpfile read)

    (close-input-port (cadddr p))))

;; Supply file for stdout & stderr, only stdout writes

(define (stderr-to-stdout-test stderr-filter)
  (let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
    (let ([p (process*/ports f #f (stderr-filter f) cat)])
      (test #f car p)
      (test #f cadddr p)

      (fprintf (cadr p) "Hello\n")
      (close-output-port (cadr p))

      ((list-ref p 4) 'wait)
      (test 'done-ok (list-ref p 4) 'status)

      (close-output-port f)
      (test 6 file-size tmpfile)
      (test 'Hello with-input-from-file tmpfile read))))
(stderr-to-stdout-test values)
(stderr-to-stdout-test (lambda (x) 'stdout))

;; Supply file for stderr

(let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
  (let ([p (process*/ports #f #f f cat "nosuchfile")])
    (test #f cadddr p)

    (close-output-port (cadr p))

    (test eof read-line (car p))
    
    ((list-ref p 4) 'wait)
    (test 'done-error (list-ref p 4) 'status)

    (close-output-port f)
    (test '("nosuchfile")
	  regexp-match "nosuchfile" (with-input-from-file tmpfile
				      read-line))
    
    (close-input-port (car p))))

;; Supply file for stdout & stderr, only stderr writes

(let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
  (let ([p (process*/ports f #f f cat "nosuchfile")])
    (test #f car p)
    (test #f cadddr p)

    (close-output-port (cadr p))

    ((list-ref p 4) 'wait)
    (test 'done-error (list-ref p 4) 'status)
    
    (close-output-port f)
    (test '("nosuchfile")
	  regexp-match "nosuchfile" (with-input-from-file tmpfile
				      read-line))))

;; Supply file for stdout & stderr, both write

(let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
  (let ([p (process*/ports f #f f cat "-" "nosuchfile")])
    (test #f car p)
    (test #f cadddr p)

    (fprintf (cadr p) "First line\n")
    (close-output-port (cadr p))

    ((list-ref p 4) 'wait)
    (test 'done-error (list-ref p 4) 'status)
    
    (close-output-port f)
    (with-input-from-file tmpfile
      (lambda ()
	(test "First line" read-line)
	(test '("nosuchfile") regexp-match "nosuchfile" (read-line))
	(test eof read-line)))))

;; Supply separate files for stdout & stderr

(let ([f (open-output-file tmpfile #:exists 'truncate/replace)]
      [f2 (open-output-file tmpfile2 #:exists 'truncate/replace)])
  (let ([p (process*/ports f #f f2 cat "-" "nosuchfile")])
    (test #f car p)
    (test #f cadddr p)

    (fprintf (cadr p) "The line\n")
    (close-output-port (cadr p))

    ((list-ref p 4) 'wait)
    (test 'done-error (list-ref p 4) 'status)
    
    (close-output-port f)
    (close-output-port f2)

    (with-input-from-file tmpfile
      (lambda ()
	(test "The line" read-line)
	(test eof read-line)))
    
    (with-input-from-file tmpfile2
      (lambda ()
	(test '("nosuchfile") regexp-match "nosuchfile" (read-line))
	(test eof read-line)))))

;; Supply file for stdin

(let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
  (fprintf f "Howdy\n")
  (close-output-port f))
(let ([f (open-input-file tmpfile)])
  (let ([p (process*/ports #f f #f cat)])
    (test #f cadr p)

    (test "Howdy" read-line (car p))
    (test eof read-line (car p))
    (test eof read-line (cadddr p))

    (close-input-port f)

    (close-input-port (car p))
    (close-input-port (cadddr p))))

;; Files for everyone

(let ([f (open-input-file tmpfile)]
      [f2 (open-output-file tmpfile2 #:exists 'truncate/replace)])
  (let ([p (process*/ports f2 f f2 cat "-" "nosuchfile")])
    (test #f car p)
    (test #f cadr p)
    (test #f cadddr p)

    ((list-ref p 4) 'wait)
    (test 'done-error (list-ref p 4) 'status)
    
    (close-input-port f)
    (close-output-port f2)

    (with-input-from-file tmpfile2
      (lambda ()
	(test "Howdy" read-line)
	(test '("nosuchfile") regexp-match "nosuchfile" (read-line))))))

;; strings for everyone

(let ([all-strings
       (lambda (stderr-is-stdout?)
         (let ([f (open-input-string (string-append
                                      "1"
                                      (make-string 50000 #\0)
                                      "\n"))]
               [f2 (open-output-string)]
               [f3 (if stderr-is-stdout?
                       'stdout
                       (open-output-string))])
           (let ([p (process*/ports f2 f f3 cat "-" "nosuchfile")])
             (test #f car p)
             (test #f cadr p)
             (test #f cadddr p)

             ((list-ref p 4) 'wait)
             (test 'done-error (list-ref p 4) 'status)
             
             (let ([p (open-input-string (get-output-string f2))])
               (test #t '1e50001 (equal? (expt 10 50000) (read p)))
               (test "" read-line p)
               (let ([p (if (eq? f3 'stdout)
                            p
                            (open-input-string (get-output-string f3)))])
                 (test '("nosuchfile") regexp-match "nosuchfile" (read-line p)))))))])
  (all-strings #t)
  (all-strings #f))

;; Check error cases

(let ([f (open-input-file tmpfile)]
      [f2 (open-output-file tmpfile2 #:exists 'truncate/replace)])

  (let ([test
	 (lambda (o i e)
	   (err/rt-test (process*/ports o i e cat)))])
    (test f #f #f)
    (test #f f2 #f)
    (test #f #f f)

    (test f f f2)
    (test f2 f2 f2)
    (test f2 f f))

  (close-input-port f)
  (close-output-port f2))

;; system* ------------------------------------------------------

(let ([out (open-output-string)])
  (test #t 'system*
        (parameterize ([current-input-port (open-input-string "Hi\n")]
                       [current-output-port out])
          (system* cat "-")))
  (test "Hi\n" get-output-string out))

(let ([out (open-output-string)])
  (test 0 'system*/exit-code
        (parameterize ([current-input-port (open-input-string "Hi\n")]
                       [current-output-port out])
          (system*/exit-code cat "-")))
  (test "Hi\n" get-output-string out))

;; shells ------------------------------------------------------

(let ([go
       (lambda (path->string)
         (let ([p (process (path->string cat))])
           (fprintf (cadr p) "Hi\n")
           (close-output-port (cadr p))
           (test "Hi" read-line (car p) 'any)
           (close-input-port (car p))
           (close-input-port (cadddr p))
           ((list-ref p 4) 'wait)
           (test 'done-ok (list-ref p 4) 'status)))])
  (go path->string)
  (go path->bytes))

(let ([p (process/ports #f (open-input-string "Hi\n") 'stdout (path->string cat))])
  (test "Hi" read-line (car p) 'any)
  (close-input-port (car p))
  (test #f cadddr p)
  ((list-ref p 4) 'wait)
  (test 'done-ok (list-ref p 4) 'status))

(let ([out (open-output-string)])
  (test #t 'system
        (parameterize ([current-input-port (open-input-string "Hi\n")]
                       [current-output-port out])
          (system (path->string cat))))
  (test "Hi\n" get-output-string out))

(let ([out (open-output-string)])
  (test 0 'system
        (parameterize ([current-input-port (open-input-string "Hi\n")]
                       [current-output-port out])
          (system/exit-code (path->string cat))))
  (test "Hi\n" get-output-string out))

;; empty strings and nul checks ------------------------------------------------------

(err/rt-test (subprocess #f #f #f ""))
(err/rt-test (subprocess #f #f #f 42) exn:fail:contract? #rx"42")
(err/rt-test (process* ""))
(err/rt-test (system* ""))

(let ([no-nuls (lambda (thunk)
                 (err/rt-test (thunk) (lambda (exn)
                                        (regexp-match? #rx"bytes-no-nuls[?]" (exn-message exn)))))])
  (no-nuls (lambda () (subprocess #f #f #f cat "\0")))
  (no-nuls (lambda () (subprocess #f #f #f cat #"\0")))
  (no-nuls (lambda () (process "\0")))
  (no-nuls (lambda () (process* cat "\0")))
  (no-nuls (lambda () (process*/ports #f #f #f cat "\0")))
  (no-nuls (lambda () (system "\0")))
  (no-nuls (lambda () (system* cat "\0"))))

(let ([call-empty-arg
       (lambda (empty-arg)
         (let ([out (open-output-string)])
           (test #t 'system-empty-string
                 (parameterize ([current-input-port (open-input-string "Hi\n")]
                                [current-output-port out])
                   (system* self "-e" "(current-command-line-arguments)" empty-arg)))
           (test "'#(\"\")\n" get-output-string out)))])
  (call-empty-arg "")
  (call-empty-arg #""))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;; nested tests
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(define-values (r w id e f)
  (apply values (process* self
			  "-e" 
			  "(let loop () (unless (eof-object? (eval (read))) (loop)))")))

(define (test-line out in)
  (fprintf w "~a\n" in)
  (flush-output w)
  (when out
    (test out (lambda (ignored) (read-line r)) in)))

(test-line "17" "(display 17) (newline) (flush-output)")

(close-input-port r)
(close-input-port e)
(close-output-port w)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;; custodians
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ([try
       (lambda (post-shutdown wait?)
         (let ([c (make-custodian)])
           (let ([l (parameterize ([current-custodian c])
                      (process* self
                                "-e" "0"
                                "-e"
                                "(let loop () (loop))"))])
             (test 'running (list-ref l 4) 'status)
             (read-line (car l)) ; wait until running
             (custodian-shutdown-all c)
             (sleep 0.1)
             (when (and wait?
                        (eq? post-shutdown 'done-error))
               ((list-ref l 4) 'wait))
             (test post-shutdown (list-ref l 4) 'status)
             ((list-ref l 4) 'kill))))])
  (try 'running #f)
  (parameterize ([current-subprocess-custodian-mode 'kill])
    (try 'done-error #f))
  (parameterize ([current-subprocess-custodian-mode 'interrupt])
    (try (if (eq? 'windows (system-type)) 'running 'done-error) #t)))

;; check that #f is an allowed mode:
(parameterize ([current-subprocess-custodian-mode #f])
  (test #f current-subprocess-custodian-mode))

;; Check that a subprocess is removed from its custodian as
;; soon as it's known to be done:
(let* ([c (make-custodian)]
       [c2 (make-custodian c)])
  (define-values (sp i o e)
    (parameterize ([current-custodian c2]
                   [current-subprocess-custodian-mode 'kill])
      (subprocess #f #f #f self "-e" "(read-byte)")))
  (test #t pair? (member sp (custodian-managed-list c2 c)))
  (close-output-port o)
  (subprocess-wait sp)
  (test #f pair? (member sp (custodian-managed-list c2 c)))
  (custodian-shutdown-all c))

;; Check custodian-boxes are omitted by custodian-managed-list:
(let* ([c (make-custodian)]
       [c2 (make-custodian c)])
  (define cb (make-custodian-box c2 'value))
  (test '() custodian-managed-list c2 c)
  (test 'value custodian-box-value cb)
  (custodian-shutdown-all c2)
  (test #f custodian-box-value cb))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;; `subprocess-kill` and signal specifiers for `subprocess-signal`
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; `subprocess-kill` treats any true value as a request to kill, as in
;; Racket v9.3 and earlier
(unless (eq? 'windows (system-type))
  (for ([force (list #t 1 2 'yes "no")])
    (define-values (sp o i e) (subprocess #f #f #f cat))
    (subprocess-kill sp force)
    (test sp sync sp)
    (test (+ 128 9) subprocess-status sp)
    (close-output-port i)
    (close-input-port o)
    (close-input-port e))
  (let ()
    ;; reset, in case this process was started with SIGINT ignored
    (define-values (sp o i e)
      (parameterize ([current-subprocess-reset-signals '(interrupt)])
        (subprocess #f #f #f cat)))
    (subprocess-kill sp #f)
    (test sp sync sp)
    (test (+ 128 2) subprocess-status sp)
    (close-output-port i)
    (close-input-port o)
    (close-input-port e)))

;; Bad specifiers are rejected without signaling the process:
(let ()
  (define-values (sp o i e) (subprocess #f #f #f cat))
  (err/rt-test (subprocess-signal sp 'sigterm))
  (err/rt-test (subprocess-signal sp 0))
  (err/rt-test (subprocess-signal sp 256))
  (err/rt-test (subprocess-signal sp -15))
  (err/rt-test (subprocess-signal sp #t))
  (err/rt-test (subprocess-signal sp #f))
  (err/rt-test (subprocess-signal 10 'kill))
  ;; a number of the right form for a signal that the OS does not have
  (case (system-type 'os*)
    [(macosx)
     (err/rt-test (subprocess-signal sp 32) exn:fail:unsupported?)
     (err/rt-test (subprocess-signal sp 100) exn:fail:unsupported?)]
    [(linux)
     (err/rt-test (subprocess-signal sp 65) exn:fail:unsupported?)]
    [(windows)
     (err/rt-test (subprocess-signal sp 'quit) exn:fail:unsupported?)
     (err/rt-test (subprocess-signal sp 'hang-up) exn:fail:unsupported?)
     (err/rt-test (subprocess-signal sp 1) exn:fail:unsupported?)]
    [else (void)])
  (test 'running subprocess-status sp)
  (subprocess-signal sp 'kill)
  (test sp sync sp)
  (close-output-port i)
  (close-input-port o)
  (close-input-port e))

;; `current-subprocess-custodian-mode` accepts the same specifiers:
(parameterize ([current-subprocess-custodian-mode 'terminate])
  (test 'terminate current-subprocess-custodian-mode))
(parameterize ([current-subprocess-custodian-mode 15])
  (test 15 current-subprocess-custodian-mode))
(err/rt-test (current-subprocess-custodian-mode 'sigterm))
(err/rt-test (current-subprocess-custodian-mode 0))
;; ... and rejects a signal the platform does not have when the
;; parameter is set, since a custodian shutdown cannot report it:
(case (system-type 'os*)
  [(macosx)
   (parameterize ([current-subprocess-custodian-mode 31])
     (test 31 current-subprocess-custodian-mode))
   (err/rt-test (current-subprocess-custodian-mode 32) exn:fail:unsupported?)
   (err/rt-test (current-subprocess-custodian-mode 100) exn:fail:unsupported?)]
  [(linux)
   (parameterize ([current-subprocess-custodian-mode 64])
     (test 64 current-subprocess-custodian-mode))
   (err/rt-test (current-subprocess-custodian-mode 65) exn:fail:unsupported?)]
  [(windows)
   (err/rt-test (current-subprocess-custodian-mode 'quit) exn:fail:unsupported?)]
  [else (void)])

(unless (eq? 'windows (system-type))
  ;; A signal-terminated process reports 128 + signal number:
  (define (try-signal spec expect-status)
    (define-values (sp o i e) (subprocess #f #f #f cat))
    (subprocess-signal sp spec)
    (test sp sync sp)
    (test expect-status subprocess-status sp)
    (close-output-port i)
    (close-input-port o)
    (close-input-port e))
  (try-signal 'terminate (+ 128 15))
  (try-signal 'hang-up (+ 128 1))
  (try-signal 15 (+ 128 15))
  (try-signal 9 (+ 128 9))

  ;; `'terminate` stops a process that ignores an interrupt signal
  ;; (as happens for the whole tree under a shell background job):
  (let ()
    (define-values (sp o i e)
      (subprocess #f #f #f "/bin/sh" "-c" "trap '' INT; exec cat"))
    (sleep 0.1) ; let the shell install the trap and `exec`
    (subprocess-signal sp 'interrupt)
    (sleep 0.1)
    (test 'running subprocess-status sp)
    (subprocess-signal sp 'terminate)
    (test sp sync sp)
    (test (+ 128 15) subprocess-status sp)
    (close-output-port i)
    (close-input-port o)
    (close-input-port e))

  ;; A custodian in `'terminate` mode shuts subprocesses down gracefully:
  (let ()
    (define c (make-custodian))
    (define-values (sp o i e)
      (parameterize ([current-custodian c]
                     [current-subprocess-custodian-mode 'terminate])
        (subprocess #f #f #f cat)))
    (test 'running subprocess-status sp)
    (custodian-shutdown-all c)
    (test sp sync sp)
    (test (+ 128 15) subprocess-status sp)))

;; `subprocess-group?` reports whether signals go to a whole group:
(let ()
  (define-values (sp o i e) (subprocess #f #f #f cat))
  (test #f subprocess-group? sp)
  (subprocess-signal sp 'kill)
  (test sp sync sp)
  (close-output-port i)
  (close-input-port o)
  (close-input-port e))
(let ()
  (define-values (sp o i e)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f cat)))
  (test #t subprocess-group? sp)
  (subprocess-signal sp 'kill)
  (test sp sync sp)
  (close-output-port i)
  (close-input-port o)
  (close-input-port e))
(err/rt-test (subprocess-group? 10))

;; `current-subprocess-reset-signals` accepts only known signal lists:
(parameterize ([current-subprocess-reset-signals '(interrupt quit hang-up)])
  (test '(interrupt quit hang-up) current-subprocess-reset-signals))
(err/rt-test (current-subprocess-reset-signals '(int)))
(err/rt-test (current-subprocess-reset-signals 'interrupt))
;; a cyclic chain of pairs is not a list and must be rejected, not walked forever:
(err/rt-test (current-subprocess-reset-signals (read (open-input-string "#0=(interrupt . #0#)"))))

;; `current-subprocess-handshake-timeout` accepts #f or a nonnegative real:
(test 1.0 current-subprocess-handshake-timeout)
(for ([v (in-list (list #f 0 0.0 0.5 1/3 10 +inf.0))])
  (parameterize ([current-subprocess-handshake-timeout v])
    (test v current-subprocess-handshake-timeout)))
(err/rt-test (current-subprocess-handshake-timeout -1))
(err/rt-test (current-subprocess-handshake-timeout -0.5))
(err/rt-test (current-subprocess-handshake-timeout +nan.0))
(err/rt-test (current-subprocess-handshake-timeout 1+2i))
(err/rt-test (current-subprocess-handshake-timeout 'none))
(err/rt-test (current-subprocess-handshake-timeout #t))

(unless (eq? 'windows (system-type))
  ;; A subprocess that uses the handshake (a new group, a member of a
  ;; group, or reset signals) runs and reports its exit code with any
  ;; setting, including no wait at all and no limit
  (for ([timeout (in-list (list #f 0 0.5 +inf.0))])
    (parameterize ([current-subprocess-handshake-timeout timeout])
      (define (check-exit-code make)
        (define-values (sp o i e) (make))
        (close-output-port i)
        (define done? (and (sync/timeout 10 sp) #t))
        (test #t values done?)
        (unless done? (subprocess-kill sp #t))
        (test 7 subprocess-status sp)
        (close-input-port o)
        (close-input-port e))
      (check-exit-code (lambda () (subprocess #f #f #f 'new "/bin/sh" "-c" "exit 7")))
      (check-exit-code (lambda ()
                         (parameterize ([current-subprocess-reset-signals '(interrupt)])
                           (subprocess #f #f #f "/bin/sh" "-c" "exit 7"))))
      (let ()
        (define-values (g go gi ge) (subprocess #f #f #f 'new "/bin/cat"))
        (check-exit-code (lambda () (subprocess #f #f #f g "/bin/sh" "-c" "exit 7")))
        (close-output-port gi)
        (test g sync/timeout 10 g)
        (close-input-port go)
        (close-input-port ge)))))

(unless (eq? 'windows (system-type))
  ;; Resetting `'interrupt` makes a subprocess signalable again even
  ;; when the spawning process inherited SIGINT as ignored (as under a
  ;; shell background job); without the reset, the ignored disposition
  ;; propagates and `subprocess-signal` with `'interrupt` is a no-op:
  (let ()
    (define script
      (format "~s"
              '(let ()
                 (define (probe reset?)
                   (define-values (sp o i e)
                     (parameterize ([current-subprocess-reset-signals
                                     (if reset? '(interrupt) '())])
                       (subprocess #f #f #f "/bin/cat")))
                   (subprocess-signal sp 'interrupt)
                   (define r (if (sync/timeout 1 sp) 'dead 'alive))
                   (unless (eq? r 'dead)
                     (subprocess-signal sp 'kill)
                     (sync sp))
                   (close-output-port i)
                   (close-input-port o)
                   (close-input-port e)
                   r)
                 ;; the reset case ten times: the signal is sent as soon as
                 ;; `subprocess` returns, and on Linux it often reaches the
                 ;; child before the child has set its dispositions
                 (printf "~a ~a\n" (probe #f)
                         (if (for/and ([k (in-range 10)]) (eq? 'dead (probe #t)))
                             'dead
                             'alive)))))
    (define-values (sp o i e)
      (subprocess #f #f #f "/bin/sh" "-c" "trap '' INT; exec \"$0\" -e \"$1\"" self script))
    (test "alive dead" read-line o)
    (test sp sync sp)
    (test 0 subprocess-status sp)
    (close-output-port i)
    (close-input-port o)
    (close-input-port e)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;; signals around `fork`
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(unless (eq? 'windows (system-type))
  (define (run-script script #:group? [group? #f] #:ignore-int? [ignore-int? #f])
    (define-values (sp o i e)
      (parameterize ([subprocess-group-enabled group?])
        (if ignore-int?
            (subprocess #f #f #f "/bin/sh" "-c" "trap '' INT; exec \"$0\" -e \"$1\"" self script)
            (subprocess #f #f #f self "-e" script))))
    (close-output-port i)
    (define line (read-line o))
    (sync sp)
    (close-input-port o)
    (close-input-port e)
    (list (subprocess-status sp) line))

  ;; A child in a new process group does not get a signal sent to the
  ;; parent's group while the child is being created. The script runs
  ;; in its own group, with a helper that keeps sending SIGINT to that
  ;; group, and counts children killed by SIGINT. Mac OS still delivers
  ;; one now and then (2 of 5000, and also in a C program that does the
  ;; same steps), apparently a signal already on its way to the group's
  ;; members when the child left it; without the fix, all 50 die.
  (test #t
        (lambda (r) (and (eqv? (car r) 0) ((string->number (cadr r)) . <= . 2)))
        (run-script
        #:group? #t
        (format "~s"
                '(parameterize-break #f
                   (define-values (h ho hi he)
                     (subprocess #f #f #f "/bin/sh" "-c" "trap '' INT; while :; do kill -INT 0; done"))
                   (sleep 0.1)
                   (define killed
                     (for/sum ([k (in-range 50)])
                       (define-values (sp o i e)
                         (parameterize ([subprocess-group-enabled #t])
                           (subprocess #f #f #f "/bin/sleep" "0.05")))
                       (sync sp)
                       (close-output-port i)
                       (close-input-port o)
                       (close-input-port e)
                       (if (eqv? (subprocess-status sp) (+ 128 2)) 1 0)))
                   (subprocess-kill h #t)
                   (sync h)
                   (printf "~a\n" killed)
                   (flush-output)
                   (exit 0)))))

  ;; A signal sent to a group child as soon as `subprocess` returns
  ;; is not lost
  (test 50 'group-child-signal
        (for/sum ([k (in-range 50)])
          (define-values (sp o i e)
            (parameterize ([subprocess-group-enabled #t])
              (subprocess #f #f #f "/bin/sleep" "5")))
          (subprocess-signal sp 'terminate)
          (sync sp)
          (close-output-port i)
          (close-input-port o)
          (close-input-port e)
          (if (eqv? (subprocess-status sp) (+ 128 15)) 1 0)))

  ;; With SIGINT inherited as ignored, a child with `'interrupt` reset
  ;; gets a SIGINT sent as soon as `subprocess` returns
  (test '(0 "50")
        run-script
        #:ignore-int? #t
        (format "~s"
                '(let ()
                   (define n
                     (for/sum ([k (in-range 50)])
                       (define-values (sp o i e)
                         (parameterize ([current-subprocess-reset-signals '(interrupt)])
                           (subprocess #f #f #f "/bin/sleep" "5")))
                       (subprocess-signal sp 'interrupt)
                       (define r (sync/timeout 2 sp))
                       (unless r
                         (subprocess-signal sp 'kill)
                         (sync sp))
                       (close-output-port i)
                       (close-input-port o)
                       (close-input-port e)
                       (if (and r (eqv? (subprocess-status sp) (+ 128 2))) 1 0)))
                   (printf "~a\n" n)))))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;; process groups
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(unless (eq? 'windows (system-type))
  (let ([try
         (lambda (post-shutdown?)
           (let ([l (parameterize ([subprocess-group-enabled (not post-shutdown?)])
                      (process* self
                                "-e"
                                (format "(define l (process* \"~a\" \"-e\" \"(let loop () (loop))\"))" self)
                                "-e"
                                "(displayln (list-ref l 2))"
                                "-e"
                                "(flush-output)"
                                "-e"
                                "(let loop () (loop))"))]
                 [running? (lambda (sub-pid)
                             (regexp-match?
                              (format "(?m:^ *~a(?=[^0-9]))" sub-pid)
                              (let ([s (open-output-string)])
                                (parameterize ([current-output-port s]
                                               [current-input-port (open-input-string "")])
                                  (system (format "ps x")))
                                (get-output-string s))))])
             (let ([sub-pid (read (car l))])
               (test 'running (list-ref l 4) 'status)
               (test #t running? sub-pid)
               ((list-ref l 4) 'kill)
               ((list-ref l 4) 'wait)
               (test 'done-error (list-ref l 4) 'status)
               (unless post-shutdown?
                 ;; May need to wait for the init process to reap the
                 ;; sub-pid process (since that's a sub-sub-process to
                 ;; us)
                 (let loop ()
                   (when (running? sub-pid)
                     (sleep 0.05)
                     (loop))))
               (test post-shutdown? running? sub-pid)
               (when post-shutdown?
                 (parameterize ([current-input-port (open-input-string "")])
                   (system (format "kill ~a" sub-pid))))
               (close-input-port (car l))
               (close-output-port (cadr l))
               (close-input-port (cadddr l)))))])
    (try #t)
    (try #f))

  (define (try-add-to-group kill-second?)
    (define-values (p1 o1 i1 e1) (subprocess #f #f #f 'new "/bin/cat"))
    (define-values (p2 o2 i2 e2) (subprocess #f #f #f p1 "/bin/cat"))
    
    (test 'running subprocess-status p1)
    (test 'running subprocess-status p2)

    (when kill-second?
      (subprocess-kill p2 #t)
      (test p2 sync p2)
      (test 'running subprocess-status p1))

    (subprocess-kill p1 #t)
    (test p1 sync p1)
    (test p2 sync p2)
    
    (test (subprocess-status p1) subprocess-status p2)

    (close-input-port o1)
    (close-input-port o2)
    (close-input-port e1)
    (close-input-port e2)
    (close-output-port i1)
    (close-output-port i2))

  (try-add-to-group #f)
  (try-add-to-group #t))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check status result

(unless (eq? (system-type) 'windows)
  (parameterize ([current-input-port (open-input-string "")])
    (test 3 system/exit-code "exit 3")))


;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Environment variables:

(let ([out (open-output-bytes)])
  (parameterize ([current-input-port (open-input-string "Hi\n")]
                 [current-output-port out]
                 [current-environment-variables
                  (environment-variables-copy
                   (current-environment-variables))])
    (environment-variables-set! (current-environment-variables) #"Hola" #"hi, there")
    (system* self "-e" "(getenv \"Hola\")"))
  (test "\"hi, there\"\n" get-output-string out))

;; Check setting of PWD and initializing `current-directory' from
;; PWD, when it involves a soft link:
(when (member (system-type) '(unix macosx))
  (parameterize ([current-directory (current-directory)])
    (let ([dir (make-temporary-file "sub~a" 'directory)])
      (make-directory (build-path dir "a"))
      (make-file-or-directory-link "a" (build-path dir "b"))
      (current-directory (build-path dir "b"))
      
      (define o (open-output-bytes))
      (parameterize ([current-output-port o])
        (system* self "-e" "(current-directory)"))
      (test (format "~s\n" (path->directory-path (build-path dir "b"))) get-output-string o)

      (define o2 (open-output-bytes))
      (parameterize ([current-output-port o2])
        (system* self "-e" "(current-directory)" #:set-pwd? #f))
      (test (format "~s\n" (path->directory-path (normalize-path (build-path dir "a")))) get-output-string o2)
      
      (delete-directory/files dir))))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Make sure that the reading from a file descriptor from `subprocess`
;; doesn't fail to unregister it in the fd-semaphore table, which
;; could cause this test to block waiting on a semaphore that
;; won't get posted due to recycling a now-closed fd

(for ([i 25])
  (let ([p (process* cat)])
    (define t
      (thread (lambda ()
                (read-bytes 100 (car p)))))
    (sync (system-idle-evt))
    (when (even? i) (kill-thread t))
    (close-output-port (cadr p))
    (thread-wait t)
    ((list-ref p 4) 'wait)
    (test 'done-ok (list-ref p 4) 'status)
    (close-input-port (car p))
    (close-input-port (cadddr p))))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check the process state for subprocesses to ensure that, for example,
;; SIGCHLD is not blocked

(unless (eq? (system-type) 'windows)
  (let* ([dir (make-temporary-file "sub~a" 'directory)]
         [exe (build-path dir "check")]
         [cc-path (or (find-executable-path "cc")
                      (find-executable-path "gcc"))])
    (when (and cc-path
               (system* cc-path
                        "-o"
                        exe
                        (path->complete-path "unix_check.c" (or (current-load-relative-directory)
                                                                (current-directory)))))
      (test #t 'subprocess-state (let ([o (open-output-bytes)])
                                   (or (parameterize ([current-output-port o])
                                         (system* exe))
                                       (get-output-bytes o)))))
    (delete-directory/files dir)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Make sure that closing file descriptors in the parent process doesn't
;; cause problems

(let ()
  (define out (open-output-string))
  (define err (open-output-string))
  (test #t 'subprocess-closed-stdin
        (parameterize ([current-output-port out]
                       [current-error-port err])
          (system* self "-e"
                   (format "~s" '(let ()
                                   (define self (vector-ref (current-command-line-arguments) 0))
                                   (close-input-port (current-input-port))
                                   (define-values (subp out in err)
                                     (subprocess #f #f #f self "-e"
                                                 (format "~s" '(begin
                                                                 (display (read-line))
                                                                 (display (read-line)
                                                                          (current-error-port))))))
                                   (displayln "hello" in)
                                   (displayln "goodbye" in)
                                   (close-output-port in)
                                   (copy-port out (current-output-port))
                                   (copy-port err (current-error-port))
                                   (subprocess-wait subp)
                                   (exit (subprocess-status subp))))
                   "--" self)))
  (test "hello" get-output-string out)
  (test "goodbye" get-output-string err))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check Windows command-line parsing

(when (eq? 'windows (system-type))
  (define (try-arg cmdline-str result-str)
    (let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
      (define-values (sp i o no-e)
	(subprocess #f #f f self 'exact
		    (string-append (regexp-replace* #rx" " (path->string self) "\" \"")
                                   " -l racket/base"
                                   " -e \"(write (vector-ref (current-command-line-arguments) 0))\""
                                   " " cmdline-str)))
      (close-output-port o)
      (test result-str read i)
      (subprocess-wait sp) 
      (close-output-port f)
      (close-input-port i))
    ;; Check encoding by `subprocess`, too
    (let ([f (open-output-file tmpfile #:exists 'truncate/replace)])
      (define-values (sp i o no-e)
	(subprocess #f #f f self
		    "-l" "racket/base"
                    "-e" "(write (vector-ref (current-command-line-arguments) 0))"
		    result-str))
      (close-output-port o)
      (test result-str read i)
      (subprocess-wait sp) 
      (close-output-port f)
      (close-input-port i)))

  (try-arg "x" "x")
  (try-arg "\"x\"" "x")
  (try-arg "\"a \"\"b\"\" c\"" "a \"b\" c")
  (try-arg "\"a \"\"b\"\" c" "a \"b\" c")
  (try-arg "\"a\\\"" "a\"")
  (try-arg "a\\\"" "a\"")
  (try-arg "a\\\"b" "a\"b")
  (try-arg "a\\\\\"b" "a\\b")
  (try-arg "a\\\\\\\"b" "a\\\"b")
  (try-arg "a\\\\\\\\\"b" "a\\\\b")
  (try-arg "a\\\\\\\\\\\"b" "a\\\\\"b"))

(unless (eq? 'windows (system-type))
  (err/rt-test (subprocess #f #f #f "anything" 'exact "make sure this is disallowed")
               exn:fail:contract?
               #rx"exact command line not supported"))

(err/rt-test (subprocess #f #f #f "anything" 'exact) ;; missing argument after `'exact`
             exn:fail:contract?)
(err/rt-test (subprocess #f #f #f "anything" 'exact "a" "b") ;; multiple arguments after `'exact`
             exn:fail:contract?)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; check file-descriptor sharing

;; This test includes the questionable action of creating a bad file
;; descriptor and expecting the OS to tell us that it's bad (implicit
;; in `read-char`). As of Mac OS 13.2 Ventura, the select() system
;; call only complains about bad file descriptors up to number 24; if
;; a bad 25 or up is supplied, it select() seems to ignore bad
;; descriptors. So, take care that this test is not run with too many
;; unclosed ports.

(define (check-sharing keep-mode)
  (define fn (make-temporary-file))
  (call-with-output-file*
   fn
   #:exists 'update
   (lambda (o)
     (display "123" o)))

  (define f (open-input-file fn))
  (define fd (unsafe-port->file-descriptor f))

  (define o (open-output-bytes))
  (define e (open-output-bytes))

  (define ok?
    (parameterize ([current-output-port o]
                   [current-error-port e]
                   [current-subprocess-keep-file-descriptors keep-mode])
      (system* self
               "-l" "racket/base"
               "-e"
               "(displayln 'y)"
               "-l" "ffi/unsafe/port"
               "-e"
               (format "(define f (unsafe-file-descriptor->port ~a 'in '(read)))" fd)
               "-e"
               "(displayln (read-char f))")))

  (close-input-port f)
  (delete-directory/files fn)

  (list ok? (get-output-bytes o) (regexp-match? #rx"error reading" (get-output-bytes e))))

(unless 'closes-all-cloexec-and-uninherited ; we don't have a predicate for platforms without O_CLOEXEC
  (test '(#t #"y\n1\n" #f) check-sharing 'all))
(test '(#f #"y\n" #t) check-sharing 'inherited)
(test '(#f #"y\n" #t) check-sharing '())

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Check for cleaning up a subprocess without waiting for it to complete:
(for ([j 10])
  (for-each
   (lambda (f) (f))
   (for/list ([i 10])
     (define-values (sp o i e) (subprocess #f #f #f cat))
     (subprocess-signal sp 'kill)
     (lambda ()
       (close-output-port i)
       (close-input-port o)
       (close-input-port e))))
  (collect-garbage))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Check that a-exit custodians are run on exit, even if the

(for ([cust (list '(current-custodian)
                  '(make-custodian)
                  '(make-custodian (make-custodian)))])
  (define-values (sp o i e) (subprocess #f #f #f self
                                        "-l" "racket/base"
                                        "-l" "ffi/unsafe/custodian"
                                        "-W" "error"
                                        "-e" "(eval (read))"))
  (write `(register-custodian-shutdown 'hello
                                       (lambda (x)
                                         (log-error "bye"))
                                       ,cust
                                       #:at-exit? #t)
         i)
  (close-output-port i)
  (read-bytes 1024 o)
  (close-input-port o)
  (test #"bye\n" read-bytes 1024 e)
  (close-input-port e)
  (subprocess-wait sp))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check that `--eval` and similar can set the namespace

(let ()
    (define-values (sp o i e) (subprocess #f #f #f self
                                          "-e" (format "~s"
                                                       '(let ([ns (make-base-namespace)])
                                                          (eval '(define here "yes") ns)
                                                          (current-namespace ns)))
                                          "-e" "(displayln here)"))
    (close-output-port i)
    (test "yes" read-line o)
    (read-bytes 1024 o)
    (read-bytes 1024 e)
    (sync sp)
    (close-input-port e)
    (close-input-port o))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(for ([f (list tmpfile tmpfile2)] #:when (file-exists? f)) (delete-file f))

(let ()
  (local-require ffi/unsafe/atomic)
  (when (in-atomic-mode?)
    (error "oops1\n")))

;; ----------------------------------------
;; Threads that share the input port of a pipe

(let ([try (lambda (counts go)
             ;; each thread reads `count` bytes; `go` sends input
             (define-values (sp out in err) (subprocess #f #f #f cat))
             (define got (make-vector (length counts) '()))
             (define ts (for/list ([count (in-list counts)]
                                   [i (in-naturals)])
                          (thread (lambda ()
                                    (for ([j (in-range count)])
                                      (define b (read-byte out))
                                      (vector-set! got i (cons b (vector-ref got i))))))))
             (sync (system-idle-evt))
             (define more (go out (lambda (bstr) (write-bytes bstr in) (flush-output in))))
             (for ([t (in-list ts)]) (sync/timeout 20 t))
             (subprocess-kill sp #t)
             (close-output-port in)
             (close-input-port out)
             (close-input-port err)
             (sort (apply append more (vector->list got)) <))])
  ;; one of the waiting threads gets all input from the OS
  (test (bytes->list #"abcde") try '(1 1 1 1 1)
        (lambda (out send) (send #"abcde") '()))
  ;; a thread that doesn't wait gets all input from the OS
  (test (bytes->list #"abcde") try '(1 1 1 1)
        (lambda (out send)
          (send #"abcde")
          (let ([bstr (make-bytes 1)])
            (let loop ()
              (if (eqv? 1 (read-bytes-avail!* bstr out))
                  (bytes->list bstr)
                  (loop))))))
  ;; a thread that doesn't wait peeks all input
  (test (bytes->list #"abcd") try '(1 1 1 1)
        (lambda (out send)
          (send #"abcd")
          (define end (+ (current-inexact-milliseconds) 2000))
          (let loop ()
            (unless (or (positive? (peek-bytes-avail!* (make-bytes 4) 0 #f out))
                        ;; the waiting threads can be faster
                        ((current-inexact-milliseconds) . > . end))
              (loop)))
          '()))
  ;; more input arrives while the threads still take the previous input
  (test (sort (for*/list ([i 20] [b #"0123456789"]) b) <) try '(100 100)
        (lambda (out send)
          (for ([i 20])
            (send #"0123456789")
            (sleep 0.002))
          '())))

(report-errs)
