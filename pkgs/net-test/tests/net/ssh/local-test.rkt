#lang racket/base
;; net/ssh and the local machine: Unix sockets, an ssh-agent (the system's, when there is one), X11 cookies
;; against a made-up display, pseudo-terminals. macOS and Linux.

(require rackunit racket/file racket/list racket/port racket/runtime-path racket/string racket/system ffi/unsafe
         net/ssh/agent/component/agent net/ssh/agent/util/message
         net/ssh/crypto/component/rktcrypto net/ssh/crypto/util/interface
         net/ssh/key/util/public net/ssh/key/util/signer net/ssh/key/component/file
         net/ssh/program/util/interface net/ssh/program/component/pipes
         net/ssh/session/component/relay
         net/ssh/sock/component/unix net/ssh/sock/util/interface
         net/ssh/term/component/tty net/ssh/term/util/modes net/ssh/term/util/termios
         net/ssh/wire/util/codec net/ssh/wire/util/error
         net/ssh/x11/component/x11 net/ssh/x11/util/x11)

(define-runtime-path keys "keys")
(define c (make-rktcrypto-ssh-crypto))

(test-case "terminal modes and sizes on the wire"
  (define p (make-pty-spec #:term "xterm" #:columns 81 #:rows 25 #:modes (hasheq 'echo 0 'vintr 3 'ospeed 38400)))
  (check-equal? (decode-pty-request (encode-pty-request p)) p)
  (check-equal? (decode-modes (bytes-append (bytes 53) (u32 1) (bytes 200) (u32 1))) (hasheq 'echo 1))
  (check-equal? (decode-modes (bytes 53 0 0)) (hasheq))
  (check-equal? (decode-modes (bytes-append (bytes 99) (u32 1) (bytes 1) (u32 9) #"\0rest")) (hasheq 'vintr 9)))

(test-case "struct termios"
  (for ([os '(macosx linux)])
    (define b (make-bytes 128 0))
    (define all (termios-modes os b))
    (define wanted (for/hasheq ([(k v) all]) (values k (if (regexp-match? #rx"^v" (symbol->string k)) (if (eq? k 'vintr) 255 5) 1))))
    (termios-apply-modes os b wanted)
    (check-equal? (termios-modes os b) wanted)
    (termios-apply-modes os b (hasheq 'echo 0 'unknown 7))
    (check-equal? (termios-modes os b) (hash-set wanted 'echo 0))))

(test-case "display names"
  (define (addr s) (let ([d (parse-display s)]) (and d (list (display-address d) (x-display-screen d)))))
  (check-equal? (addr ":0") '("/tmp/.X11-unix/X0" 0))
  (check-equal? (addr "unix:1.2") '("/tmp/.X11-unix/X1" 2))
  (check-equal? (addr "example.com:10.0") '(("example.com" . 6010) 0))
  (check-equal? (addr "[::1]:3") '(("::1" . 6003) 0))
  (check-equal? (addr "/private/tmp/launch/org.xquartz:0") '("/private/tmp/launch/org.xquartz:0" 0))
  (for ([bad '("" "0" ":x" "h:99999")]) (check-false (parse-display bad))))

(define (xauth . entries)
  (define (f b) (bytes-append (integer->integer-bytes (bytes-length b) 2 #f #t) b))
  (apply bytes-append (for/list ([e entries]) (bytes-append (integer->integer-bytes (car e) 2 #f #t) (apply bytes-append (map f (cdr e)))))))
(define MIT #"MIT-MAGIC-COOKIE-1")
(test-case ".Xauthority"
  (define bs (xauth (list 256 #"other" #"0" MIT #"cookie-other") (list 256 #"me" #"1" MIT #"cookie-1") (list 256 #"me" #"0" #"XDM" #"x") (list 256 #"me" #"0" MIT #"cookie-0")))
  (check-equal? (xauthority-cookie bs (parse-display ":0") "me") #"cookie-0")
  (check-equal? (xauthority-cookie bs (parse-display ":1") "me") #"cookie-1")
  (check-equal? (xauthority-cookie bs (parse-display ":0") "renamed") #"cookie-other")
  (check-false (xauthority-cookie bs (parse-display "host:0") "me"))
  (for ([n (bytes-length bs)]) (check-not-exn (lambda () (xauthority-cookie (subbytes bs 0 n) (parse-display ":0") "me")))))

(define (x-setup big? name data)
  (define (u16 v) (integer->integer-bytes v 2 #f big?))
  (define (pad b) (bytes-append b (make-bytes (modulo (- (bytes-length b)) 4) 0)))
  (bytes-append (if big? #"B" #"l") #"\0" (u16 11) (u16 0) (u16 (bytes-length name)) (u16 (bytes-length data)) #"\0\0" (pad name) (pad data)))
(test-case "X11 cookies"
  (define fake #"0123456789abcdef")
  (for ([big? '(#t #f)])
    (define s (x-setup big? MIT fake))
    (check-equal? (setup-length (subbytes s 0 12)) (bytes-length s))
    (check-equal? (replace-cookie s fake #"REAL" equal?) (x-setup big? MIT #"REAL"))
    (check-equal? (replace-cookie s fake #f equal?) (x-setup big? #"" #""))
    (check-false (replace-cookie (x-setup big? MIT #"0123456789abcdeF") fake #"REAL" equal?))
    (check-false (replace-cookie (x-setup big? #"" #"") fake #"REAL" equal?)))
  (check-false (setup-length #"GET / HTTP/1"))
  (check-false (setup-length (bytes-append #"B\0\0\13\0\0" #"\377\377\0\0\0\0"))))

(define dir (make-temporary-file "/tmp/rktssh~a" 'directory))
(define (path n) (path->string (build-path dir n)))
(define dialer (and unix-sockets? (make-unix-dialer)))
(define (connect p) ((ssh-dialer-connect dialer) p))

(when unix-sockets?
  (test-case "Unix sockets"
    (define l (make-unix-listener (path "s")))
    (check-equal? (bitwise-and #o777 (file-or-directory-permissions (path "s") 'bits)) #o600)
    (check-exn exn:fail:network? (lambda () (make-unix-listener (path "s"))))
    (for ([i 100])
      (define a (connect (path "s"))) (define b (sync (ssh-listener-accept-evt l)))
      (write-bytes #"to b" (ssh-stream-out a)) (close-output-port (ssh-stream-out a))
      (check-equal? (port->bytes (ssh-stream-in b)) #"to b" "one direction can end alone")
      (write-bytes #"to a" (ssh-stream-out b)) ((ssh-stream-close b))
      (check-equal? (port->bytes (ssh-stream-in a)) #"to a")
      ((ssh-stream-close a)))
    ;; many at once, and much data
    (define data (make-bytes 3000000 7))
    (define server (thread (lambda () (let loop () (define s (sync (ssh-listener-accept-evt l))) (thread (lambda () (copy-port (ssh-stream-in s) (ssh-stream-out s)) ((ssh-stream-close s)))) (loop)))))
    (define results (for/list ([i 60]) (define ch (make-channel))
                      (thread (lambda () (define s (connect (path "s")))
                                (define d (if (= i 0) data (bytes i)))
                                (thread (lambda () (write-bytes d (ssh-stream-out s)) (close-output-port (ssh-stream-out s))))
                                (channel-put ch (equal? (port->bytes (ssh-stream-in s)) d)))) ch))
    (check-true (for/and ([r results]) (sync/timeout 20 r)))
    (kill-thread server)
    ((ssh-listener-close l))
    (check-false (file-exists? (path "s")))
    (check-exn exn:fail:network? (lambda () (connect (path "s"))))
    ;; a socket left by a dead process
    (define old (make-unix-listener (path "t"))) (define l2 (make-unix-listener (path "t") #:remove-existing? #t))
    (define x (connect (path "t"))) (check-not-false (sync/timeout 5 (ssh-listener-accept-evt l2)))
    ((ssh-listener-close l2))
    (call-with-output-file (path "file") void)
    (check-exn exn:fail:network? (lambda () (make-unix-listener (path "file") #:remove-existing? #t)) "no other file is removed")
    (check-exn exn:fail:contract? (lambda () (connect (make-string 200 #\a))))
    ;; the custodian closes it
    (define cust (make-custodian))
    (parameterize ([current-custodian cust]) (make-unix-listener (path "u")))
    (custodian-shutdown-all cust)
    (check-exn exn:fail:network? (lambda () (connect (path "u")))))

  (define agent-exe (find-executable-path "ssh-agent")) (define add-exe (find-executable-path "ssh-add"))
  (when (and agent-exe add-exe)
    (test-case "the system's ssh-agent"
      (define sock (path "agent"))
      (define-values (sp out in err) (subprocess (open-output-file (path "agent.log")) #f 'stdout agent-exe "-D" "-a" sock))
      (dynamic-wind
       void
       (lambda ()
         (let wait ([n 100]) (unless (or (zero? n) (file-exists? sock) (link-exists? sock) (eqv? #o140000 (bitwise-and #o170000 (with-handlers ([exn:fail? (lambda (e) 0)]) (hash-ref (file-or-directory-stat sock) 'mode))))) (sleep 0.05) (wait (sub1 n))))
         (define (signers) (agent-signers (lambda () (connect sock))))
         (check-equal? (signers) '())
         (for ([k '("ed25519" "ecdsa384" "rsa")])
           (define f (path k)) (copy-file (build-path keys k) f) (file-or-directory-permissions f #o600)
           (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))] [current-error-port (open-output-nowhere)] [current-output-port (open-output-nowhere)])
             (putenv "SSH_AUTH_SOCK" sock) (check-true (system* add-exe f))))
         (define l (signers))
         (check-equal? (map ssh-signer-comment l) '("ed25519 test key" "ecdsa384 test key" "rsa test key"))
         (for* ([s l] [alg (algorithms-for-key (ssh-signer-public s))])
           (check-pred signature-info? (verify-signature c (ssh-signer-public s) alg #"data" ((ssh-signer-sign s) alg #"data")) alg)))
       (lambda () (subprocess-kill sp #t) (subprocess-wait sp) (when out (close-input-port out)) (when in (close-output-port in))))))

  (test-case "agents that misbehave"
    (define l (make-unix-listener (path "bad")))
    (define (with-answer bs) (thread (lambda () (define s (sync (ssh-listener-accept-evt l))) (read-bytes 5 (ssh-stream-in s)) (write-bytes bs (ssh-stream-out s)) ((ssh-stream-close s))))
      (with-handlers ([exn:fail:ssh? (lambda (e) 'error)]) (agent-signers (lambda () (connect (path "bad"))))))
    (for ([bs (list #"" #"\0\0\0\1" #"\0\0\0\1\5" #"\377\377\377\377" #"\0\0\0\5\f\377\377\377\377" #"\0\0\0\0")]) (check-equal? (with-answer bs) 'error (format "~s" bs)))
    (check-equal? (with-answer (sstring (bytes-append #"\f" (u32 1) (sstring (sstring "ssh-unknown")) (sstring "c")))) '())
    ((ssh-listener-close l)))

  (test-case "X11 connections to a display"
    (define display (x-display #f (path "x:0") 0 0))
    (define l (make-unix-listener (path "x:0")))
    (define-values (request serve) (make-x11-forward c display #"REAL COOKIE 1234" dialer relay-streams #:setup-timeout 0.5))
    (define r (make-reader request))
    (check-false (rd-bool r)) (check-equal? (rd-text r) COOKIE-PROTOCOL)
    (define hex (rd-text r)) (check-equal? (rd-u32 r) 0)
    (define fake (apply bytes (for/list ([i (in-range 0 32 2)]) (string->number (substring hex i (+ i 2)) 16))))
    (define (channel) (define-values (a-in b-out) (make-pipe)) (define-values (b-in a-out) (make-pipe))
      (define (s i o) (define (fin) (close-input-port i) (close-output-port o)) (ssh-stream i o fin fin #f)) (values (s a-in a-out) (s b-in b-out)))
    (define-values (mine theirs) (channel))
    (thread (lambda () (serve theirs)))
    (write-bytes (x-setup #f MIT fake) (ssh-stream-out mine)) (write-bytes #"more" (ssh-stream-out mine))
    (define s (sync (ssh-listener-accept-evt l)))
    (define expected (bytes-append (x-setup #f MIT #"REAL COOKIE 1234") #"more"))
    (check-equal? (read-bytes (bytes-length expected) (ssh-stream-in s)) expected)
    (write-bytes #"reply" (ssh-stream-out s)) (check-equal? (read-bytes 5 (ssh-stream-in mine)) #"reply")
    ((ssh-stream-close s))
    ;; a wrong cookie, or none in time: the display never sees the connection
    (for ([bs (list (x-setup #f MIT (make-bytes 16 1)) #"" #"junk junk junk")])
      (define-values (m t) (channel))
      (define th (thread (lambda () (serve t))))
      (write-bytes bs (ssh-stream-out m))
      (check-not-false (sync/timeout 3 th))
      (check-false (sync/timeout 0 (ssh-listener-accept-evt l))))
    ((ssh-listener-close l))))

(define (find-exe*) (let ([p (find-system-path 'exec-file)]) (path->string (if (absolute-path? p) p (or (find-executable-path p) (path->complete-path p (find-system-path 'orig-dir)))))))

(when terminals?
  (define env (list (cons #"PATH" #"/usr/bin:/bin") (cons #"TERM" #"vt100")))
  (define (sh cmd #:spec [spec (make-pty-spec #:columns 99 #:rows 22 #:modes (hasheq 'onlcr 0 'echo 0))] #:dir [d #f]) (spawn-in-pty spec "/bin/sh" (list #"sh" #"-c" cmd) env #:directory d))
  (define (all p) (list (port->bytes (program-out p)) ((program-wait p))))
  (test-case "programs in pseudo-terminals"
    (check-equal? (all (sh #"stty size; echo there >/dev/tty; pwd; exit 3" #:dir "/usr")) '(#"22 99\nthere\n/usr\n" 3))
    (define p (sh #"echo go; read x; echo got $x; trap 'echo int; exit 9' INT; echo ready; while :; do sleep 0.02; done"))
    (check-equal? (read-line (program-out p)) "go")
    (write-bytes #"line\n" (program-in p))
    (check-equal? (read-line (program-out p)) "got line") (check-equal? (read-line (program-out p)) "ready")
    (write-bytes #"\3" (program-in p))                      ; the terminal turns it into SIGINT
    (define r (all p))
    (check-true (regexp-match? #rx#"int\n$" (first r)) (format "~s" r)) (check-equal? (second r) 9)
    (define q (sh #"trap 'stty size; exit' WINCH; echo ready; while :; do sleep 0.02; done"))
    (read-line (program-out q)) ((program-resize! q) (make-pty-spec #:columns 50 #:rows 40))
    (check-equal? (all q) '(#"40 50\n" 0))
    (define k (sh #"sleep 100")) ((program-signal! k) 15) (check-equal? ((program-wait k)) '(signal . 15))
    (check-exn #rx"cannot start" (lambda () (spawn-in-pty (make-pty-spec) "/no/such" (list #"x") env)))
    (define big (sh #"head -c 1000000 /dev/zero")) (check-equal? (bytes-length (first (all big))) 1000000))

  (define (descriptors) (length (directory-list "/dev/fd")))
  (define (collected? p) (and (sync/timeout 5 (thread (lambda () ((program-wait p))))) #t))
  (test-case "a terminal that closes hangs up on its program, however early"
    (for* ([delay '(0 0.005 0.1)] [arguments (list '("/bin/sleep" #"sleep" #"60") '("/bin/sh" #"sh" #"-c" #"exec sleep 60"))] [i 3])
      (define cust (make-custodian))
      (define p (parameterize ([current-custodian cust]) (spawn-in-pty (make-pty-spec) (car arguments) (cdr arguments) env)))
      (sleep delay) (custodian-shutdown-all cust)
      (check-true (collected? p) (format "~a after ~a s" (car arguments) delay))
      ((program-signal! p) 9))
    ;; and once only
    (define log (build-path dir "hup"))
    (define p (sh (string->bytes/utf-8 (format "trap 'echo hup >>~a' HUP; echo ready; while :; do sleep 0.02; done" log))))
    (check-equal? (read-line (program-out p)) "ready")
    (close-input-port (program-out p)) (close-output-port (program-in p)) (sleep 1)
    (check-equal? (file->string log) "hup\n") ((program-signal! p) 9) (check-true (collected? p)))

  (test-case "a thread that is killed while it starts a program"
    (define before (descriptors))
    (for ([i 400])
      (define cust (make-custodian)) (define started #f)
      (parameterize ([current-custodian cust])
        (void (thread (lambda () (define end (+ (current-inexact-milliseconds) (* 3 (random)))) (let loop () (when (< (current-inexact-milliseconds) end) (loop)))
                        (set! started #t) (spawn-in-pty (make-pty-spec) "/usr/bin/true" (list #"true") env)))))
      (let loop () (sleep 0) (unless started (loop)))
      (custodian-shutdown-all cust))
    (check-true (let loop ([n 40]) (or (<= (descriptors) before) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))) (format "~a descriptors before, ~a after" before (descriptors))))

  (test-case "a thread that is killed while it dials"
    (define path (build-path dir "dial")) (define l (make-unix-listener path #:backlog 500))
    (define taker (thread (lambda () (let loop () ((ssh-stream-abandon (sync (ssh-listener-accept-evt l)))) (loop)))))
    (define before (descriptors))
    (for ([i 500])
      (define cust (make-custodian))
      (parameterize ([current-custodian cust])
        (void (thread (lambda () (let loop () (with-handlers ([exn:fail? void]) ((ssh-dialer-connect (make-unix-dialer)) path)) (loop))))))
      (sleep (* 0.002 (random))) (custodian-shutdown-all cust))
    (check-true (let loop ([n 40]) (or (<= (descriptors) before) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))) (format "~a descriptors before, ~a after" before (descriptors)))
    (kill-thread taker) ((ssh-listener-close l)))

  (test-case "a thread that is killed while it makes a listener"
    (define before (descriptors)) (define sub (build-path dir "listeners")) (make-directory sub)
    (for ([i 500])
      (define cust (make-custodian)) (define started #f)
      (parameterize ([current-custodian cust])
        (void (thread (lambda () (define end (+ (current-inexact-milliseconds) (* 1.5 (random)))) (let loop () (when (< (current-inexact-milliseconds) end) (loop)))
                        (set! started #t) (for ([k 20]) (make-unix-listener (build-path sub (format "~a-~a" i k))))))))
      (let loop () (sleep 0) (unless started (loop)))
      (custodian-shutdown-all cust))
    (check-true (let loop ([n 40]) (or (<= (descriptors) before) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))) (format "~a descriptors before, ~a after" before (descriptors)))
    (check-equal? (directory-list sub) '()))

  ;; what: number of a round -> evaluated again and again with breaks on, until the break comes, which only that sees
  (define (broken rounds what)
    (for ([i rounds])
      (define started (make-semaphore 0))
      (define t (thread (lambda () (parameterize-break #f
                                     (semaphore-post started)
                                     (with-handlers ([exn:break? void]) (let loop ([k 0]) (what i k (lambda (proc) (parameterize-break #t (proc)))) (loop (add1 k))))))))
      (semaphore-wait started) (sleep (* 0.004 (random))) (break-thread t) (check-not-false (sync/timeout 10 t))))
  (define (as-before? before) (let loop ([n 40]) (or (<= (descriptors) before) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))))

  (test-case "a break while a listener is made"
    (define before (descriptors)) (define sub (build-path dir "broken")) (make-directory sub)
    (broken 200 (lambda (i k go) ((ssh-listener-close (go (lambda () (make-unix-listener (build-path sub (format "~a-~a" i k)))))))))
    (check-true (as-before? before) (format "~a descriptors before, ~a after" before (descriptors)))
    (check-equal? (directory-list sub) '()))

  (test-case "a break while a connection is made"
    (define path (build-path dir "dial2")) (define l (make-unix-listener path #:backlog 500))
    (define taker (thread (lambda () (let loop () ((ssh-stream-abandon (sync (ssh-listener-accept-evt l)))) (loop)))))
    (define before (descriptors))
    (broken 200 (lambda (i k go) (with-handlers ([exn:fail:network? void]) ((ssh-stream-abandon (go (lambda () (connect path))))))))
    (check-true (as-before? before) (format "~a descriptors before, ~a after" before (descriptors)))
    (kill-thread taker) ((ssh-listener-close l)))

  (test-case "a security guard and the listener's file"
    (define path (build-path dir "guarded"))
    (define asked '())
    ;; what the guard does may switch threads, so it may not run in atomic mode
    (define (guarded refused) (make-security-guard (current-security-guard) (lambda (who p modes) (when p (sleep 0) (set! asked (append modes asked)) (when (memq refused modes) (error who "refused")))) void))
    (for ([mode '(exists write delete)])
      (check-exn #rx"refused" (lambda () (parameterize ([current-security-guard (guarded mode)]) (make-unix-listener path))))
      (check-false (link-exists? path)) (check-false (member path (directory-list dir #:build? #t))))
    (set! asked '())
    (define l (parameterize ([current-security-guard (guarded #f)]) (begin0 (make-unix-listener path) (check-not-false (memq 'exists asked)))))
    ;; the end asks nobody
    (parameterize ([current-security-guard (guarded 'delete)]) ((ssh-listener-close l)))
    (check-false (member path (directory-list dir #:build? #t))))

  ;; elsewhere, a full listener refuses at once
  (when (eq? 'linux (system-type 'os*))
    (test-case "a dial that waits when its custodian is shut down"
      (define socket (get-ffi-obj 'socket #f (_fun _int _int _int -> _int))) (define close (get-ffi-obj 'close #f (_fun _int -> _int)))
      (define getpeername (get-ffi-obj 'getpeername #f (_fun _int _bytes (n : (_ptr io _uint32) = 110) -> _int)))
      (define path (build-path dir "full")) (define l (make-unix-listener path #:backlog 0))
      (define dial (ssh-dialer-connect (make-unix-dialer))) (define owner (make-custodian))
      (define fillers (parameterize ([current-custodian owner]) (for/list ([i 6]) (thread (lambda () (dial path) (sync never-evt))))))
      (sleep 0.3)
      ;; this thread goes on, and the descriptor's number is taken by a socket of somebody else
      (define cust (make-custodian)) (define result #f)
      (define t (thread (lambda () (set! result (with-handlers ([exn:fail? values]) (parameterize ([current-custodian cust]) (dial path)))))))
      (sleep 0.2) (custodian-shutdown-all cust)
      (define mine (socket 1 1 0))
      (for ([i 8]) (sync/timeout 0.2 (ssh-listener-accept-evt l)))
      (check-not-false (sync/timeout 5 t)) (check-pred exn:fail? result)
      (check-not-equal? (getpeername mine (make-bytes 110)) 0 "the other socket is connected")
      (close mine) (custodian-shutdown-all owner) ((ssh-listener-close l))))

  (test-case "programs with pipes"
    (define p (spawn-with-pipes "/bin/sh" (list #"-c" #"cat; echo err >&2; pwd; echo $PATH; exit 4") env #:directory "/usr"))
    (write-bytes #"in " (program-in p)) (close-output-port (program-in p))
    (check-equal? (list (port->bytes (program-out p)) (port->bytes (program-err p)) ((program-wait p))) (list #"in /usr\n/usr/bin:/bin\n" #"err\n" 4))
    (define q (spawn-with-pipes "/bin/sh" (list #"-c" #"sleep 100") env)) ((program-signal! q) 15) (check-not-equal? ((program-wait q)) 0))

  (test-case "raw mode and its end, in a terminal of its own"
    ;; a Racket process whose terminal is a pseudo-terminal
    (define racket (find-exe*))
    (define code "(begin (define s (terminal-spec (current-input-port) \"t\")) (define (show) (define m (pty-spec-modes (terminal-spec (current-input-port) \"t\"))) (printf \"~a ~a;\" (hash-ref m 'echo) (hash-ref m 'icanon)) (flush-output)) (show) (call-with-raw-terminal (current-input-port) (lambda () (show) (define b (read-byte)) (printf \"~a;\" b))) (show) (let ([t (thread (lambda () (call-with-raw-terminal (current-input-port) (lambda () (show) (sync never-evt)))))]) (sleep 0.2) (kill-thread t) (sleep 0.2) (show)) (terminal-size-changes (current-input-port) s (lambda (n) (printf \"~a ~a;\" (pty-spec-columns n) (pty-spec-rows n)) (exit 0)) #:interval 0.05) (sleep 10))")
    (define p (spawn-in-pty (make-pty-spec #:columns 80 #:rows 24 #:modes (hasheq 'onlcr 0)) racket
                            (map string->bytes/utf-8 (list racket "-I" "" "-l" "racket/base" "-l" "net/ssh/term/component/tty" "-l" "net/ssh/term/util/modes" "-e" code))
                            (for/list ([n (environment-variables-names (current-environment-variables))]) (cons n (environment-variables-ref (current-environment-variables) n)))))
    (define in (program-out p))
    (define (upto) (let loop ([l '()]) (define ch (read-char in)) (if (or (eof-object? ch) (eqv? ch #\;)) (list->string (reverse l)) (loop (cons ch l)))))
    (check-equal? (upto) "1 1") (check-equal? (upto) "0 0")
    (write-bytes #"\3" (program-in p))
    (check-equal? (upto) "3" "control-C is a byte") (check-equal? (upto) "1 1")
    (check-equal? (upto) "0 0") (check-equal? (upto) "1 1" "also when the thread is killed")
    ((program-resize! p) (make-pty-spec #:columns 100 #:rows 30))
    (check-equal? (upto) "100 30")
    (check-equal? ((program-wait p)) 0)))
(delete-directory/files dir)
