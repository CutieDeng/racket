#lang racket/base
;; net/ssh client and server components against each other over TCP on the loopback interface.

(require rackunit racket/list racket/port racket/runtime-path racket/string
         net/ssh/auth/util/client net/ssh/auth/util/server
         net/ssh/crypto/component/rktcrypto
         net/ssh/key/util/public net/ssh/key/util/signer net/ssh/key/component/file
         net/ssh/session/component/client net/ssh/session/component/connection net/ssh/session/component/relay net/ssh/session/component/server
         net/ssh/session/util/config net/ssh/session/util/error
         net/ssh/sock/component/tcp net/ssh/sock/util/interface
         net/ssh/term/util/modes
         net/ssh/transport/util/config net/ssh/transport/util/transport)

(define-runtime-path keys "keys")
(define crypto (make-rktcrypto-ssh-crypto))
(define host-signer (read-key-signer crypto (build-path keys "ecdsa256")))
(define user-signer (read-key-signer crypto (build-path keys "ed25519")))
(define identities (list (host-identity (ssh-signer-public host-signer) (ssh-signer-sign host-signer))))
(define policy (make-auth-policy #:key (lambda (u pub) (equal? (ssh-public-blob pub) (ssh-public-blob (ssh-signer-public user-signer))))
                                 #:password (lambda (u p) (equal? p "pw"))))
(define dialer (make-tcp-dialer))

(define session-log '())
(define (session s)
  (define cmd (ssh-session-command s))
  (define in (ssh-session-in s)) (define out (ssh-session-out s)) (define err (ssh-session-err s))
  (define c (if (pair? cmd) (if (bytes? (cadr cmd)) (bytes->string/utf-8 (cadr cmd)) (cadr cmd)) "shell"))
  (define words (string-split c))
  (case (car words)
    [("echo") (write-string (string-join (cdr words)) out) 0]
    [("cat") (copy-port in out) 0]
    [("count") (define n (for/fold ([n 0]) ([b (in-input-port-bytes* in)]) (+ n b))) (write n out) 0]
    [("zeros") (define buf (make-bytes 65536)) (for ([i (quotient (string->number (cadr words)) 65536)]) (write-bytes buf out)) 0]
    [("both") (write-string "to out" out) (write-string "to err" err) 7]
    [("signal") (exit-status-signal "KILL" #f "killed")]
    [("fail") (error "session failed")]
    [("env") (write (ssh-session-env s) out)]
    [("pty") (write (ssh-session-pty s) out) (newline out)
             (define got (make-channel))
             (set-ssh-session-on-resize! s (lambda (p) (thread (lambda () (channel-put got p)))))
             (set-ssh-session-on-signal! s (lambda (n) (thread (lambda () (channel-put got n)))))
             (write-string "ready\n" out)
             (write (list (sync got) (sync got)) out) 0]
    [("wait") (write-string "waiting\n" out) (sync never-evt)]
    [("shell") (write-string "a shell" out) 0]
    [else 127]))
(define (in-input-port-bytes* in) (in-producer (let ([b (make-bytes 65536)]) (lambda () (read-bytes-avail! b in))) eof-object?))

(define (start-server #:services [services (make-ssh-services #:session session #:accept-env (lambda (n) (string-prefix? n "LC_")) #:pty? #t
                                                             #:connect (lambda (u i a) (and (pair? a) (not (= (cdr a) 22)) ((ssh-dialer-connect dialer) a)))
                                                             #:listen (lambda (u i a) (and (pair? a) (make-tcp-listener (cdr a) #:host "127.0.0.1"))))]
                      #:policy [policy policy] #:config [config (make-session-config)] #:transport [tc (make-transport-config)] . more)
  (define l (make-tcp-listener 0 #:host "127.0.0.1"))
  (ssh-server-start l (lambda (stream) (ssh-serve-stream stream #:crypto crypto #:transport-config tc #:identities identities #:policy policy #:services services #:config config))))
(define (address s) (cons "127.0.0.1" (cdr (ssh-server-address s))))
(define (login s #:credentials [cr (list (key-credential user-signer))] #:check [check (lambda (pub alg) (equal? (ssh-public-blob pub) (ssh-public-blob (ssh-signer-public host-signer))))]
               #:config [config (make-session-config)] #:transport [tc (make-transport-config)] #:stream [stream #f])
  (ssh-client-start (or stream ((ssh-dialer-connect dialer) (address s))) #:crypto crypto #:transport-config tc #:user "alice" #:credentials cr #:check-host-key check #:config config))
(define (exec cl cmd #:input [input #""] #:env [env '()] #:pty [pty #f])
  (define p (ssh-client-run cl (if (eq? cmd 'shell) cmd (list 'exec cmd)) #:env env #:pty pty))
  (thread (lambda () (with-handlers ([exn:fail? void]) (write-bytes input (ssh-process-in p)) (close-output-port (ssh-process-in p)))))
  (define err (make-channel))
  (thread (lambda () (channel-put err (port->string (ssh-process-err p)))))
  (define out (port->string (ssh-process-out p)))
  (list out (channel-get err) (ssh-process-wait p)))

(define srv (start-server))
(define cl (login srv))

(test-case "commands"
  (check-equal? (exec cl "echo hello world") '("hello world" "" 0))
  (check-equal? (exec cl "both") '("to out" "to err" 7))
  (check-equal? (exec cl 'shell) '("a shell" "" 0))
  (check-equal? (exec cl "nothing") '("" "" 127))
  (check-equal? (exec cl "signal") (list "" "" (exit-signal "KILL" #f "killed")))
  (check-equal? (exec cl "fail") '("" "" 255))
  (check-equal? (car (exec cl "env" #:env '(("LC_ALL" . "C") ("PATH" . "/bin") ("LC_X" . "é")))) (format "~s" '(("LC_ALL" . #"C") ("LC_X" . #"\303\251"))))
  (check-equal? (exec cl "cat" #:input #"some text") '("some text" "" 0)))

(test-case "a terminal, its size, a signal"
  (define p (ssh-client-run cl '(exec "pty") #:pty (make-pty-spec #:term "vt100" #:columns 100 #:rows 30 #:modes (hasheq 'echo 0 'vintr 3))))
  (define (rd) (read-line (ssh-process-out p)))
  (check-equal? (rd) (format "~s" (pty-spec "vt100" 100 30 0 0 (hasheq 'echo 0 'vintr 3))))
  (check-equal? (rd) "ready")
  (ssh-process-resize! p (make-pty-spec #:columns 10 #:rows 5))
  (ssh-process-signal! p "TERM")
  (define s (rd))
  (check-true (and (string-contains? s "10 5") (string-contains? s "TERM")) s)
  (check-equal? (ssh-process-wait p) 0))

(test-case "much data in both directions, through many windows, with re-exchanges"
  (define data (apply bytes-append (for/list ([i 1000]) (make-bytes 9000 (modulo i 256)))))
  (define small (login srv #:config (make-session-config #:window 40000) #:transport (make-transport-config #:rekey-bytes 1000000)))
  (define r (for/list ([c (list cl small)])
              (define p (ssh-client-run c '(exec "cat")))
              (thread (lambda () (write-bytes data (ssh-process-in p)) (close-output-port (ssh-process-in p))))
              (define got (port->bytes (ssh-process-out p)))
              (list (equal? got data) (ssh-process-wait p))))
  (check-equal? r '((#t 0) (#t 0)))
  (ssh-client-close! small))

(test-case "a channel that nobody reads holds up no other, and memory stays bounded"
  (define idle (ssh-client-run cl '(exec "zeros 100000000")))
  (sleep 0.3)
  (check-equal? (exec cl "echo still works") '("still works" "" 0))
  (collect-garbage)
  (check-true (< (current-memory-use) 400000000))
  (channel-close! (ssh-process-channel idle) #:now? #t)
  (sync/timeout 5 (ssh-process-done-evt idle))
  (check-equal? (exec cl "echo after") '("after" "" 0)))

(test-case "closing the reading end discards what comes"
  (define p (ssh-client-run cl '(exec "zeros 20000000")))
  (close-input-port (ssh-process-out p))
  (check-equal? (ssh-process-wait p) 0))

(test-case "peeking and line reading on channels"
  (define p (ssh-client-run cl '(exec "cat")))
  (define in (ssh-process-in p)) (define out (ssh-process-out p))
  (write-bytes #"abc" in)
  (check-equal? (peek-bytes 3 0 out) #"abc")
  (define peeked (thread (lambda () (peek-bytes 6 0 out))))
  (check-false (sync/timeout 0.05 peeked))
  (write-bytes #"def\nx" in)
  (check-not-false (sync/timeout 5 peeked))
  (check-equal? (read-line out) "abcdef")
  (close-output-port in)
  (check-equal? (read-char out) #\x) (check-equal? (peek-char out) eof) (check-equal? (read-char out) eof))

(test-case "threads killed or broken in every operation leave the connection usable"
  (for ([i 60])
    (define t (thread (lambda () (with-handlers ([exn:break? void] [exn:fail? void])
                                   (define p (ssh-client-run cl '(exec "cat")))
                                   (let loop () (write-bytes (make-bytes 5000) (ssh-process-in p)) (read-bytes 5000 (ssh-process-out p)) (loop))))))
    (sleep (* i 0.0003))
    (if (even? i) (kill-thread t) (break-thread t))
    (sync t))
  (check-equal? (exec cl "echo fine") '("fine" "" 0)))

(test-case "forwarding to a target of the server's side"
  (define l (make-tcp-listener 0 #:host "127.0.0.1"))
  (define echo (thread (lambda () (let loop () (define s (sync (ssh-listener-accept-evt l))) (thread (lambda () (copy-port (ssh-stream-in s) (ssh-stream-out s)) (close-output-port (ssh-stream-out s)))) (loop)))))
  (define s (ssh-client-connect-to cl (cons "127.0.0.1" (cdr (ssh-listener-address l)))))
  (write-bytes #"ping" (ssh-stream-out s)) (close-output-port (ssh-stream-out s))
  (check-equal? (port->bytes (ssh-stream-in s)) #"ping")
  (check-exn (lambda (e) (and (exn:fail:ssh:open? e) (= 1 (exn:fail:ssh:open-code e)))) (lambda () (ssh-client-connect-to cl '("127.0.0.1" . 22))))
  (check-exn (lambda (e) (and (exn:fail:ssh:open? e) (= 2 (exn:fail:ssh:open-code e)))) (lambda () (ssh-client-connect-to cl '("127.0.0.1" . 1))))
  ;; as "ssh -L" does
  (define local (make-tcp-listener 0 #:host "127.0.0.1"))
  (define relay (thread (lambda () (relay-listener local (lambda (s) (ssh-client-connect-to cl (cons "127.0.0.1" (cdr (ssh-listener-address l)))))))))
  (define rs (for/list ([i 20]) (define a ((ssh-dialer-connect dialer) (cons "127.0.0.1" (cdr (ssh-listener-address local)))))
               (define c (make-channel))
               (thread (lambda () (write-bytes (make-bytes 100000 i) (ssh-stream-out a)) (close-output-port (ssh-stream-out a))))
               (thread (lambda () (channel-put c (equal? (port->bytes (ssh-stream-in a)) (make-bytes 100000 i))))) c))
  (check-true (for/and ([c rs]) (channel-get c)))
  (kill-thread relay) (kill-thread echo) ((ssh-listener-close l)) ((ssh-listener-close local)))

(test-case "the server listens for the client"
  (define l (ssh-client-listen cl '("127.0.0.1" . 0)))
  (define port (cdr (ssh-listener-address l)))
  (check-true (positive? port))
  (for ([i 10])
    (define a ((ssh-dialer-connect dialer) (cons "127.0.0.1" port)))
    (define b (sync (ssh-listener-accept-evt l)))
    (write-bytes #"question" (ssh-stream-out a)) (close-output-port (ssh-stream-out a))
    (check-equal? (port->bytes (ssh-stream-in b)) #"question")
    (write-bytes #"answer" (ssh-stream-out b)) (close-output-port (ssh-stream-out b))
    (check-equal? (port->bytes (ssh-stream-in a)) #"answer"))
  ((ssh-listener-close l))
  (check-exn exn:fail:network? (lambda () ((ssh-dialer-connect dialer) (cons "127.0.0.1" port)))))

(test-case "login: what fails and how"
  (check-exn #rx"host key was not accepted" (lambda () (login srv #:check (lambda (p a) #f))))
  (check-exn #rx"my reason" (lambda () (login srv #:check (lambda (p a) (error "my reason")))))
  (check-exn exn:fail:ssh:auth? (lambda () (login srv #:credentials '())))
  (check-exn exn:fail:ssh:auth? (lambda () (login srv #:credentials (list (password-credential (lambda (n) "no") #f 1)))))
  (check-exn #rx"too many authentication failures" (lambda () (login srv #:credentials (list (password-credential (lambda (n) "no") #f 10)))))
  (define c (login srv #:credentials (list (password-credential (lambda (n) "pw") #f 1))))
  (check-equal? (exec c "echo x") '("x" "" 0))
  (ssh-client-close! c)
  (check-exn exn:fail:ssh:closed? (lambda () (exec c "echo x"))))

(test-case "login timeouts on both sides"
  (define slow (start-server #:config (make-session-config #:login-timeout 0.3)))
  (define s ((ssh-dialer-connect dialer) (address slow)))
  (check-true (string-prefix? (read-line (ssh-stream-in s)) "SSH-2.0-"))
  (define t0 (current-inexact-milliseconds))
  (check-not-false (sync/timeout 5 (thread (lambda () (port->bytes (ssh-stream-in s))))))
  (check-true (< 200 (- (current-inexact-milliseconds) t0) 3000))
  (ssh-server-stop! slow)
  (define l (make-tcp-listener 0 #:host "127.0.0.1"))
  (check-exn #rx"no login within" (lambda () (login #f #:stream ((ssh-dialer-connect dialer) (cons "127.0.0.1" (cdr (ssh-listener-address l)))) #:config (make-session-config #:login-timeout 0.3))))
  ((ssh-listener-close l)))

(test-case "a lost connection: readers get an exception after the data, not a plain end"
  (define c-in-out (make-channel))
  (define c (login srv))
  (define p (ssh-client-run c '(exec "wait")))
  (check-equal? (read-line (ssh-process-out p)) "waiting")
  (define reader (thread (lambda () (channel-put c-in-out (with-handlers ([exn:fail? values]) (read-byte (ssh-process-out p)))))))
  (define writer (thread (lambda () (with-handlers ([exn:fail? (lambda (e) (channel-put c-in-out 'write-failed))]) (let loop () (write-bytes (make-bytes 10000) (ssh-process-in p)) (loop))))))
  (sleep 0.05)
  (define mine (first (ssh-server-connections srv)))      ; the newest
  (connection-close! mine)
  (define got (list (channel-get c-in-out) (channel-get c-in-out)))
  (check-true (and (memq 'write-failed got) (ormap exn:fail:ssh:closed? got) #t))
  (check-exn exn:fail:ssh:closed? (lambda () (ssh-process-wait p)))
  (check-exn #rx"closed" (lambda () (ssh-client-run c '(exec "echo")))))

(test-case "keepalive finds a peer that is gone"
  ;; a relay that stops passing anything on
  (define l (make-tcp-listener 0 #:host "127.0.0.1"))
  (define dead? #f)
  (define relay
    (thread (lambda ()
              (define a (sync (ssh-listener-accept-evt l))) (define b ((ssh-dialer-connect dialer) (address srv)))
              (define (copy i o) (thread (lambda () (define buf (make-bytes 4096)) (let loop () (define n (read-bytes-avail! buf i)) (unless (eof-object? n) (unless dead? (write-bytes buf o 0 n) (flush-output o)) (loop))))))
              (copy (ssh-stream-in a) (ssh-stream-out b)) (copy (ssh-stream-in b) (ssh-stream-out a)))))
  (define c (login #f #:stream ((ssh-dialer-connect dialer) (cons "127.0.0.1" (cdr (ssh-listener-address l)))) #:config (make-session-config #:keepalive 0.1 #:keepalive-count 2)))
  (sleep 0.5)
  (check-equal? (exec c "echo alive") '("alive" "" 0) "answers keep it open")
  (define p (ssh-client-run c '(exec "wait"))) (check-equal? (read-line (ssh-process-out p)) "waiting")
  (define t0 (current-inexact-milliseconds))
  (set! dead? #t)
  (check-exn #rx"not answered" (lambda () (read-byte (ssh-process-out p))))
  (check-true (< 150 (- (current-inexact-milliseconds) t0) 3000))
  ((ssh-listener-close l)))

(test-case "limits on connections"
  (define l (make-tcp-listener 0 #:host "127.0.0.1"))
  (define s (ssh-server-start l #:max-unauthenticated 2 (lambda (stream) (ssh-serve-stream stream #:crypto crypto #:transport-config (make-transport-config) #:identities identities #:policy policy #:services (make-ssh-services #:session session)))))
  (define conns (for/list ([i 4]) (define x ((ssh-dialer-connect dialer) (address s))) (sleep 0.05) x))
  (check-equal? (for/list ([c conns]) (string? (with-handlers ([exn:fail:network? (lambda (e) #f)]) (read-line (ssh-stream-in c))))) '(#t #t #f #f))
  (ssh-server-stop! s))

(ssh-client-close! cl)
(ssh-server-stop! srv)
