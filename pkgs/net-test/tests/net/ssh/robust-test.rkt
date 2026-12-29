#lang racket/base
;; net/ssh when peers and threads end at the wrong moment: connections that are reset, channels that are closed while
;; something runs behind them, threads and custodians that are killed. What is shared must go on, and nothing may stay.

(require rackunit racket/file racket/list racket/port racket/string racket/system racket/tcp ffi/unsafe ffi/unsafe/atomic ffi/unsafe/port
         net/ssh/program/util/interface net/ssh/session/component/program
         net/ssh net/ssh/session/component/client net/ssh/session/component/connection net/ssh/session/component/relay net/ssh/session/component/server net/ssh/session/util/error
         net/ssh/sock/component/tcp net/ssh/sock/component/unix net/ssh/sock/util/interface net/ssh/sftp/util/interface
         net/ssh/fido/component/authenticator net/ssh/fido/util/interface net/ssh/key/util/public net/ssh/key/util/signer)

(define dir (make-temporary-file "/tmp/rktrobust~a" 'directory))
(define (path n) (path->string (build-path dir n)))
(void (ssh-generate-key (path "host")))
(define env (list (cons "PATH" "/usr/bin:/bin:/usr/sbin:/sbin") (cons "HOME" (path->string dir))))
(define sessions '())                     ; those of #:session servers, newest first
(define (start #:listener [listener #f] #:sftp [sftp #f] #:session [session #f] #:config [config (make-session-config)])
  (ssh-serve #:port 0 #:listener listener #:host-keys (list (path "host")) #:password (lambda (u p) (equal? p "right")) #:session session #:shell (and (not session) "/bin/sh") #:environment env
             #:sftp sftp #:connect #t #:listen #t #:agent? #t #:x11? #t #:config config))
(define (port-of s) (cdr (ssh-server-address s)))
(define (connect s #:config [config (make-session-config)]) (ssh-connect "127.0.0.1" #:port (port-of s) #:user "u" #:identities '() #:agent #f #:known-hosts '() #:new-host 'once #:password "right" #:config config))
(define (descriptors) (length (directory-list "/dev/fd")))
;; waits until ok? holds -> whether it did
(define (soon ok? [seconds 10]) (let loop ([n (* 20 seconds)]) (or (and (ok?) #t) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))))
(define-syntax-rule (within seconds e ...) (let* ([r #f] [t (thread (lambda () (set! r (with-handlers ([(lambda (x) #t) values]) e ...))))]) (if (sync/timeout seconds t) r (begin (kill-thread t) 'stuck))))
;; a program that has ended stays in the table until Racket starts another one; that does not count
(define (alive? pid)
  (define o (open-output-string))
  (parameterize ([current-output-port o] [current-input-port (open-input-bytes #"")]) (system* "/bin/ps" "-o" "stat=" "-p" (number->string pid)))
  (regexp-match? #rx"^ *[^Z \n]" (get-output-string o)))

;; a connection that the other side finds reset
(define mac? (eq? 'macosx (system-type 'os*)))
(define setsockopt (get-ffi-obj 'setsockopt #f (_fun _int _int _int _bytes _uint32 -> _int)))
(define (reset! port)
  (define-values (in out) (tcp-connect "127.0.0.1" port))
  (check-equal? 0 (setsockopt (unsafe-port->socket in) (if mac? #xFFFF 1) (if mac? #x80 13) (bytes-append (integer->integer-bytes 1 4 #t) (integer->integer-bytes 0 4 #t)) 8))
  (tcp-abandon-port out) (tcp-abandon-port in))
(define (echo-listener)
  (define l (make-tcp-listener 0 #:host "127.0.0.1"))
  (void (thread (lambda () (let loop () (define s (with-handlers ([exn:fail? (lambda (e) (kill-thread (current-thread)))]) (sync (ssh-listener-accept-evt l)))) (thread (lambda () (with-handlers ([void void]) (copy-port (ssh-stream-in s) (ssh-stream-out s))) ((ssh-stream-close s)))) (loop)))))
  l)
(define (through port) (define-values (in out) (tcp-connect "127.0.0.1" port)) (write-bytes #"ping" out) (close-output-port out) (begin0 (port->bytes in) (close-input-port in)))

(test-case "connections that are reset before they are accepted"
  (define s (start)) (define c (connect s)) (define echo (echo-listener)) (define target (cons "127.0.0.1" (cdr (ssh-listener-address echo))))
  (define local (ssh-forward-local c '("127.0.0.1" . 0) target)) (define remote (ssh-forward-remote c '("127.0.0.1" . 0) target))
  (define (go-on?) (for/and ([l (list local remote)]) (equal? #"ping" (within 10 (through (cdr (ssh-listener-address l)))))))
  (check-true (go-on?))
  (define before (descriptors))
  (for ([p (list (port-of s) (cdr (ssh-listener-address local)) (cdr (ssh-listener-address remote)))]) (for ([i 20]) (reset! p)))
  (check-true (go-on?))
  (check-pred ssh-client? (within 10 (let ([c (connect s)]) (ssh-client-close! c) c)))
  (check-true (soon (lambda () (<= (descriptors) (+ before 3)))) "nothing is left of them")
  (define done (thread (lambda () (sync (ssh-listener-closed-evt local))))) ((ssh-listener-close local)) (check-not-false (sync/timeout 5 done))
  (ssh-client-close! c) (check-true (exn:fail:ssh:closed? (within 5 (sync (ssh-listener-accept-evt remote)))))
  ((ssh-listener-close echo)) (ssh-server-stop! s))

(test-case "listeners are closed by whoever closes them"
  ;; the server's thread is in a custodian below that of the listener
  (define u (make-unix-listener (path "stop"))) (ssh-server-stop! (start #:listener u))
  (check-not-false (sync/timeout 5 (ssh-listener-closed-evt u))) (check-false (file-exists? (path "stop")))
  (check-exn exn:fail? (lambda () ((ssh-dialer-connect (make-unix-dialer)) (path "stop"))))
  (define t (make-tcp-listener 0 #:host "127.0.0.1")) (define s (start #:listener t)) (define c (connect s))
  ((ssh-listener-close t)) ((ssh-listener-close t)) (ssh-server-stop! s) (check-not-false (sync/timeout 5 (connection-closed-evt (ssh-client-connection c))))
  ;; its custodian is shut down
  (for ([make (list (lambda () (make-tcp-listener 0 #:host "127.0.0.1")) (lambda () (make-unix-listener (path "shut"))))])
    (define cust (make-custodian)) (define l (parameterize ([current-custodian cust]) (make))) (define logs 0)
    (define r (thread (lambda () (relay-listener l void (lambda (m) (set! logs (add1 logs))))))) (sleep 0.1)
    (custodian-shutdown-all cust) (check-not-false (sync/timeout 5 r)) (check-true (<= logs 1))))

(test-case "a relay whose reader is slow"
  (define (stream in out) (ssh-stream in out (lambda () (close-output-port out) (close-input-port in)) (lambda () (close-output-port out) (close-input-port in)) #f))
  ;; -> bytes that arrive when the reader takes 100000 every `pause` seconds, and what is logged
  (define (run pause)
    (define-values (from-peer peer) (make-pipe)) (define-values (never keep) (make-pipe)) (define-values (from-relay to-local) (make-pipe 1000)) (define-values (nothing to-peer) (make-pipe))
    (write-bytes (make-bytes 600000 1) peer) (close-output-port peer)
    (define got 0) (define log '())
    (define reader (thread (lambda () (let loop () (define b (read-bytes 100000 from-relay)) (unless (eof-object? b) (set! got (+ got (bytes-length b))) (sleep pause) (loop))))))
    ;; the peer has closed both directions
    (define a (stream from-peer to-peer)) (close-output-port to-peer)
    (relay-streams a (stream never to-local) (lambda (m) (set! log (cons m log))) #:linger 0.5)
    (sync/timeout 5 reader) (list got (length log)))
  (check-equal? (run 0.2) '(600000 0) "longer than the limit, but it goes on")
  (define stuck (run 1.5)) (check-true (< (car stuck) 600000)) (check-equal? (cadr stuck) 1))

(test-case "what the application raises, and its ports that fail"
  (define notes '())
  (define s (start #:session (lambda (s) (if (equal? '(exec #"boom") (ssh-session-command s)) (raise 'boom) (if (break-enabled) 0 1))) #:config (make-session-config #:max-channels 1)))
  (define c (connect s))
  (define (status command) (within 5 (call-with-values (lambda () (ssh-run c command)) (lambda l (car l)))))
  (for ([i 3]) (check-equal? (status "boom") 255)) (check-equal? (status "x") 0 "breaks are enabled")
  (ssh-client-close! c) (ssh-server-stop! s)
  (define s2 (start)) (define c2 (connect s2)) (define sent #f)
  (define bad (make-input-port 'bad (lambda (bs) (if sent (error "read failed") (begin (set! sent #t) (bytes-set! bs 0 65) 1))) #f void))
  (check-regexp-match #rx"read failed" (exn-message (within 10 (ssh-run c2 "cat" #:input bad))))
  (define-values (pi po) (make-pipe)) (close-output-port po)
  (check-pred exn:fail? (within 10 (ssh-shell c2 "yes" #:in (open-input-bytes #"") #:out po #:err (open-output-nowhere))))
  (ssh-client-close! c2) (ssh-server-stop! s2))

(test-case "many channels with much output"
  ;; What the applications have ready is far more than what may wait for the network, in a transport that exchanges its keys
  ;; again and again; none of the channels is left out
  (define block (make-bytes 65536 7)) (define n 40)
  (define s (start #:session (lambda (s) (define out (ssh-session-out s)) (read-byte (ssh-session-in s)) (for ([i 32]) (write-bytes block out)) 0) #:config (make-session-config #:output-limit 65536)))
  (define c (connect s))
  (define l (for/list ([i n]) (ssh-client-run c '(exec "x"))))
  (define seen (make-vector n 0))
  (define readers (for/list ([p l] [i (in-naturals)])
                    (thread (lambda () (define b (make-bytes 65536)) (with-handlers ([exn:fail? void]) (let loop () (define k (read-bytes-avail! b (ssh-process-out p))) (unless (eof-object? k) (vector-set! seen i (+ k (vector-ref seen i))) (loop))))))))
  (for ([p l]) (write-bytes #"x" (ssh-process-in p)) (flush-output (ssh-process-in p)))
  (define exchanges (thread (lambda () (let loop () (ssh-client-rekey! c) (sleep 0.02) (loop)))))
  ;; when the first is done, the others have come far, too
  (void (apply sync readers))
  (define least (apply min (vector->list seen)))
  (define end (alarm-evt (+ (current-inexact-milliseconds) 30000)))
  (check-true (for/and ([r readers]) (and (sync r (wrap-evt end (lambda (_) #f))) #t)))
  (check-equal? (vector->list seen) (for/list ([i n]) (* 32 65536)))
  (check-true (> least (* 8 65536)) (format "the least that a channel had got: ~a" least))
  (check-equal? (for/list ([p l]) (within 5 (ssh-process-wait p))) (for/list ([i n]) 0))
  (kill-thread exchanges)
  (ssh-client-close! c) (ssh-server-stop! s))

(test-case "a channel that ends when a round of output is cut short"
  ;; its window is used up, so nothing but its turn shows that it has ended; the others' output fills what may wait
  (define s (start #:session (lambda (s) (sync (ssh-session-closed-evt s)) 0) #:config (make-session-config #:window 32768)))
  (define c (connect s #:config (make-session-config #:output-limit 65536)))
  (define block (make-bytes 32768 7))
  (for* ([i 5] [position 3])
    (define l (for/list ([j 3]) (ssh-client-run c '(exec "x"))))
    (define x (list-ref l position))
    (write-bytes block (ssh-process-in x)) (sleep 0.05)
    (for ([p l] #:unless (eq? p x)) (write-bytes block (ssh-process-in p)))
    (channel-close! (ssh-process-channel x))
    (check-not-false (sync/timeout 3 (channel-closed-evt (ssh-process-channel x))) (format "channel ~a" position))
    (for ([p l] #:unless (eq? p x)) (channel-close! (ssh-process-channel p) #:now? #t)))
  (ssh-client-close! c) (ssh-server-stop! s))

(test-case "a forwarding whose custodian is shut down"
  ;; it gives back its places and channels, and the client goes on
  (define echo (echo-listener)) (define target (cons "127.0.0.1" (cdr (ssh-listener-address echo))))
  (define s (start #:config (make-session-config #:max-channels 3 #:max-forwarded 3))) (define c (connect s #:config (make-session-config #:max-forwarded 3)))
  (define (port l) (cdr (ssh-listener-address l)))
  (define (refused? l) (soon (lambda () (with-handlers ([exn:fail:network? (lambda (e) #t)]) (define-values (i o) (tcp-connect "127.0.0.1" (port l))) (close-input-port i) (close-output-port o) #f)) 5))
  ;; at once
  (for ([forward (list ssh-forward-local ssh-forward-remote)])
    (define cust (make-custodian)) (define l (parameterize ([current-custodian cust]) (forward c '("127.0.0.1" . 0) target)))
    (custodian-shutdown-all cust) (check-true (refused? l) (format "~a" (object-name forward))))
  (for* ([forward (list ssh-forward-local ssh-forward-remote)] [i 8])
    (define cust (make-custodian))
    (define l (parameterize ([current-custodian cust]) (forward c '("127.0.0.1" . 0) target)))
    ;; a relay that runs, and connections that are being made
    (define-values (in out) (tcp-connect "127.0.0.1" (port l))) (write-bytes #"x" out) (flush-output out)
    (check-equal? (within 5 (read-byte in)) 120 (format "~a ~a" (object-name forward) i))
    (define more (for/list ([j (modulo i 4)]) (define-values (i o) (tcp-connect "127.0.0.1" (port l))) (cons i o)))
    (custodian-shutdown-all cust)
    (check-pred (lambda (r) (or (eof-object? r) (exn:fail? r))) (within 5 (read-byte in)))
    (check-true (refused? l) "nobody listens any more")
    (for ([p (cons (cons in out) more)]) (close-input-port (car p)) (close-output-port (cdr p))))
  (define l (ssh-forward-local c '("127.0.0.1" . 0) target)) (check-equal? (within 10 (through (port l))) #"ping")
  (define r (ssh-forward-remote c '("127.0.0.1" . 0) target)) (check-equal? (within 10 (through (port r))) #"ping")
  ;; the same address in the server again, right after the shutdown
  (define again (cons "127.0.0.1" (port r))) ((ssh-listener-close r))
  (for ([i 12])
    (define cust (make-custodian))
    (parameterize ([current-custodian cust]) (ssh-forward-remote c again target))
    (check-equal? (within 10 (through (cdr again))) #"ping")
    (custodian-shutdown-all cust))
  (ssh-client-close! c) (ssh-server-stop! s) ((ssh-listener-close echo)))

(test-case "connections to a forwarding's listener"
  (define l (tcp-listen 0 100 #t "127.0.0.1")) (define-values (a target b d) (tcp-addresses l #t)) (define reached '())
  (define taker (thread (lambda () (let loop () (define-values (i o) (tcp-accept l)) (set! reached (cons (cons i o) reached)) (loop)))))
  (define (dial listener) (define-values (i o) (tcp-connect "127.0.0.1" (cdr (ssh-listener-address listener)))) (cons i o))
  (define (hang-up p) (close-input-port (car p)) (close-output-port (cdr p)))
  (define (reached? n) (and (soon (lambda () (= n (length reached))) 5) (begin (sleep 0.3) (= n (length reached)))))
  (define (output c) (within 5 (let-values ([(st o e) (ssh-run c "echo in")]) o)))
  ;; they take none of the client's channels
  (define s1 (start #:config (make-session-config #:max-channels 2))) (define c1 (connect s1))
  (define r1 (ssh-forward-remote c1 '("127.0.0.1" . 0) (cons "127.0.0.1" target)))
  (define five (for/list ([i 5]) (dial r1))) (check-true (reached? 5)) (check-equal? (output c1) #"in\n")
  (for-each hang-up (append five reached)) (set! reached '()) (ssh-client-close! c1) (ssh-server-stop! s1)
  ;; and have a limit of their own
  (define s (start #:config (make-session-config #:max-channels 2 #:max-forwarded 4))) (define c (connect s))
  (define remote (ssh-forward-remote c '("127.0.0.1" . 0) (cons "127.0.0.1" target)))
  (define remote2 (ssh-forward-remote c '("127.0.0.1" . 0) (cons "127.0.0.1" target)))
  (define outside (append (for/list ([i 5]) (dial remote)) (for/list ([i 2]) (dial remote2))))
  (check-true (reached? 4) (format "~a connections" (length reached)))
  (check-equal? (output c) #"in\n")
  ;; one that ends makes place for the next
  (for-each hang-up outside) (check-true (soon (lambda () (for-each hang-up reached) (= 7 (length reached)))) "all have come through")
  (set! reached '())
  (define again (dial remote)) (check-true (reached? 1)) (hang-up again) (for-each hang-up reached) (set! reached '())
  (ssh-client-close! c)
  ;; at the client
  (define c2 (connect s #:config (make-session-config #:max-forwarded 1)))
  (define local (ssh-forward-local c2 '("127.0.0.1" . 0) (cons "127.0.0.1" target)))
  (define two (list (dial local) (dial local))) (check-true (reached? 1)) (hang-up (car two)) (for-each hang-up reached) (check-true (reached? 2))
  ;; a connection that still waits is given up with its listener
  (define waiting (dial local)) (sleep 0.2) ((ssh-listener-close local)) (check-pred (lambda (r) (or (eof-object? r) (exn:fail? r))) (within 5 (read-byte (car waiting))))
  (hang-up waiting) (hang-up (cadr two)) (for-each hang-up reached) (kill-thread taker) (tcp-close l)
  (ssh-client-close! c2) (ssh-server-stop! s))

(test-case "requests while the application's procedure for them blocks"
  (define go (make-semaphore 0)) (define handled '())
  (define (handle name) (sync (semaphore-peek-evt go)) (set! handled (cons name handled)))
  (define (session s) (set-ssh-session-on-signal! s handle) (write-bytes #"." (ssh-session-out s)) (sync (ssh-session-closed-evt s)) 0)
  (define names (for/list ([i 60]) (format "~a~a" (make-string 1000 #\a) i)))
  ;; -> requests that the server has looked at while the first one was being handled
  (define (run config)
    (set! go (make-semaphore 0)) (set! handled '())
    (define s (start #:session session #:config config)) (define c (connect s)) (define p (ssh-client-run c 'shell)) (read-byte (ssh-process-out p))
    (define (packets) (ssh-traffic-received-packets (ssh-details-traffic (connection-details (car (ssh-server-connections s))))))
    (define before (packets))
    (for ([n names]) (ssh-process-signal! p n))
    (sleep 0.5) (define after (packets)) (check-equal? handled '())
    (semaphore-post go)
    (check-true (soon (lambda () (= 60 (length handled))))) (check-equal? (reverse handled) names "all of them, in order")
    (ssh-client-close! c) (ssh-server-stop! s)
    (- after before))
  (check-equal? (run (make-session-config)) 60)
  (check-true (<= 5 (run (make-session-config #:max-requests 5)) 6))
  (check-true (<= 5 (run (make-session-config #:max-request-bytes 5000)) 6))
  ;; a peer that goes away meanwhile is noticed
  (define s (start #:session session #:config (make-session-config #:max-requests 1))) (set! go (make-semaphore 0))
  (define c (connect s)) (define p (ssh-client-run c 'shell)) (read-byte (ssh-process-out p)) (for ([n names]) (ssh-process-signal! p n)) (sleep 0.2)
  (ssh-client-close! c) (check-true (soon (lambda () (null? (ssh-server-connections s))) 5)) (ssh-server-stop! s)
  ;; also when more of its input waits than the server reads
  (define (send p n) (void (thread (lambda () (with-handlers ([void void]) (write-bytes (make-bytes n 1) (ssh-process-in p)))))))
  (define s2 (start #:session session #:config (make-session-config #:max-requests 1 #:request-timeout 1)))
  (define c2 (connect s2)) (define p2 (ssh-client-run c2 'shell)) (read-byte (ssh-process-out p2))
  (ssh-process-signal! p2 "HUP") (send p2 1500000) (sleep 0.5) (check-equal? (length (ssh-server-connections s2)) 1)
  (ssh-client-close! c2) (check-true (soon (lambda () (null? (ssh-server-connections s2))) 10)) (ssh-server-stop! s2)
  ;; while requests are being done, the connection stays; that nothing is read does not count for keepalive
  (define (slow s) (set-ssh-session-on-signal! s (lambda (n) (sleep 1.2) (set! handled (cons n handled)))) (write-bytes #"." (ssh-session-out s)) (sync (ssh-session-closed-evt s)) 0)
  (define s3 (start #:session slow #:config (make-session-config #:max-requests 1 #:request-timeout 2 #:keepalive 0.3 #:keepalive-count 2)))
  (set! handled '())
  (define c3 (connect s3)) (define p3 (ssh-client-run c3 'shell)) (read-byte (ssh-process-out p3))
  (for ([i 3]) (ssh-process-signal! p3 (number->string i))) (send p3 100000)
  (check-true (soon (lambda () (= 3 (length handled))) 20) (format "~a done" (length handled))) (sleep 1.5) (check-equal? (length (ssh-server-connections s3)) 1)
  (ssh-client-close! c3) (ssh-server-stop! s3))

(test-case "the end of a channel is told when its custodian is gone"
  (set! sessions '())
  (define s (start #:session (lambda (s) (set! sessions (cons s sessions)) (sync never-evt))))
  (for ([i 10])
    (define c (connect s)) (define old sessions) (ssh-client-run c '(exec "x")) (check-true (soon (lambda () (not (eq? old sessions)))))
    (define e (ssh-session-closed-evt (car sessions))) (ssh-client-close! c) (check-not-false (sync/timeout 5 e)))
  (ssh-server-stop! s)
  (define s2 (start)) (define cust (make-custodian)) (define c (parameterize ([current-custodian cust]) (connect s2)))
  (define p (ssh-client-run c '(exec "head -c 100000 /dev/zero; exit 3"))) (sleep 0.5) (custodian-shutdown-all cust)
  (check-not-equal? (within 5 (ssh-process-wait p)) 'stuck) (ssh-server-stop! s2))

(test-case "a terminal is hung up while its program does not read"
  (define s (start)) (define c (connect s)) (define p (ssh-client-run c '(exec "echo $$; exec sleep 1000") #:pty (make-pty-spec)))
  (define pid (string->number (string-trim (read-line (ssh-process-out p)))))
  (void (thread (lambda () (with-handlers ([void void]) (for ([i 200]) (write-bytes (bytes-append (make-bytes 78 97) #"\n") (ssh-process-in p))) (flush-output (ssh-process-in p))))))
  (void (thread (lambda () (with-handlers ([void void]) (copy-port (ssh-process-out p) (open-output-nowhere))))))
  (sleep 0.5) (channel-close! (ssh-process-channel p) #:now? #t) (check-true (soon (lambda () (not (alive? pid)))))
  ;; a program in the background that holds the terminal keeps none of our descriptors open
  (define before (descriptors))
  (for ([i 5]) (within 10 (ssh-run c "trap '' HUP; (trap '' HUP; sleep 15 &) ; echo x" #:pty (make-pty-spec))))
  (check-true (soon (lambda () (<= (descriptors) (+ before 1)))))
  (ssh-client-close! c) (ssh-server-stop! s))

(test-case "a listener that fails once"
  (define n 0) (define given '()) (define closed (make-semaphore 0)) (define messages '())
  (define-values (in out) (make-pipe))
  (define l (ssh-listener (guard-evt (lambda () (set! n (add1 n)) (case n [(1) (error "no descriptors")] [(2) (wrap-evt always-evt (lambda (_) (ssh-stream in out void void #f)))] [else never-evt])))
                          (lambda () (semaphore-post closed)) #f (semaphore-peek-evt closed)))
  (define t (thread (lambda () (relay-listener l (lambda (s) (set! given (cons s given)) #f) (lambda (m) (set! messages (cons m messages)))))))
  (check-true (soon (lambda () (= 1 (length given))) 3)) (check-equal? messages '("no descriptors"))
  ((ssh-listener-close l)) (check-not-false (sync/timeout 3 t)))

(test-case "a stream that is accepted as the custodian is shut down"
  (define queue (make-channel)) (define closed (make-semaphore 0)) (define abandoned (make-semaphore 0))
  (define-values (in out) (make-pipe))
  (define l (ssh-listener queue (lambda () (semaphore-post closed)) #f (semaphore-peek-evt closed)))
  (define places (make-semaphore 1)) (define cust (make-custodian))
  (define end (parameterize ([current-custodian cust]) (start-relay-listener l (lambda (s) (error "no")) #:places places)))
  (sleep 0.1)
  ;; the listener's side has taken it, but not run since
  (channel-put queue (ssh-stream in out void (lambda () (semaphore-post abandoned)) #f)) (custodian-shutdown-all cust)
  (check-not-false (sync/timeout 5 abandoned)) (check-not-false (sync/timeout 5 places)) (check-not-false (sync/timeout 5 closed)) (check-not-false (sync/timeout 5 end)))

(test-case "the last output of a terminal whose program has ended"
  ;; a program whose output is a pipe here; it ends when `end` is posted
  (define end #f) (define to #f)
  (define (spawn pty path arguments env)
    (define-values (in out) (make-pipe)) (set! to out) (set! end (make-semaphore 0))
    (program (open-output-nowhere) in #f (lambda () (semaphore-wait end) 6) void void))
  (define (server #:linger [linger 0.2]) (start #:session (make-program-session #:spawn spawn #:shell "x" #:environment (lambda (s) '()) #:os 'linux #:terminal-linger linger) #:config (make-session-config #:output-buffer 1000)))
  (define s (server)) (define c (connect s #:config (make-session-config #:window 32768)))
  (define (begin! c) (set! to #f) (begin0 (ssh-client-run c 'shell #:pty (make-pty-spec)) (check-true (soon (lambda () to)))))
  ;; the process does not run for longer than the time that the session waits
  (for ([i 10])
    (define p (begin! c)) (semaphore-post end) (sleep 0.1)
    (start-atomic) (write-bytes #"last" to) (let ([t (+ 300 (current-inexact-milliseconds))]) (let loop () (when (< (current-inexact-milliseconds) t) (loop)))) (end-atomic)
    (check-equal? (within 10 (port->bytes (ssh-process-out p) #:close? #f)) #"last") (check-equal? (within 10 (ssh-process-wait p)) 6))
  ;; the client does not read for longer than that
  (define p (begin! c)) (write-bytes (make-bytes 33800 97) to) (sleep 0.3) (write-bytes (make-bytes 1000 98) to) (semaphore-post end) (sleep 0.7)
  (check-equal? (bytes-length (within 10 (port->bytes (ssh-process-out p) #:close? #f))) 34800) (check-equal? (within 10 (ssh-process-wait p)) 6)
  (ssh-client-close! c) (ssh-server-stop! s)
  ;; the time is the caller's
  (define s2 (server #:linger 1)) (define c2 (connect s2))
  (define p2 (begin! c2)) (define from (current-inexact-milliseconds)) (semaphore-post end) (sleep 0.6) (write-bytes #"late" to)
  (check-equal? (within 10 (port->bytes (ssh-process-out p2) #:close? #f)) #"late") (check-true (>= (- (current-inexact-milliseconds) from) 1500))
  (ssh-client-close! c2) (ssh-server-stop! s2))

(test-case "what runs behind a closed channel"
  (define s (start #:config (make-session-config #:max-channels 3))) (define c (connect s))
  (define (pid-of p) (string->number (read-line (ssh-process-out p))))
  ;; a terminal is hung up
  (define t (ssh-client-run c '(exec "echo $$; exec sleep 1000") #:pty (make-pty-spec)))
  (define tp (string->number (string-trim (read-line (ssh-process-out t))))) (check-true (alive? tp))
  (channel-close! (ssh-process-channel t) #:now? #t) (check-true (soon (lambda () (not (alive? tp)))))
  ;; a command goes on, as with sshd, and counts
  (define pids (for/list ([i 3]) (define p (ssh-client-run c '(exec "echo $$; exec sleep 1000"))) (begin0 (pid-of p) (channel-close! (ssh-process-channel p) #:now? #t) (sync (ssh-process-done-evt p)))))
  (check-true (andmap alive? pids))
  (check-exn exn:fail:ssh:open? (lambda () (ssh-client-run c '(exec "true"))))
  ((get-ffi-obj 'kill #f (_fun _int _int -> _int)) (car pids) 15)
  (check-true (soon (lambda () (with-handlers ([exn:fail:ssh:open? (lambda (e) #f)]) (define-values (st o e) (ssh-run c "true")) (eqv? st 0)))) "one place is free")
  (ssh-client-close! c) (check-true (soon (lambda () (not (ormap alive? (cdr pids))))))
  ;; a target that never closes
  (define hold (tcp-listen 0 100 #t "127.0.0.1")) (define-values (a port b d) (tcp-addresses hold #t)) (define held '())
  (define keeper (thread (lambda () (let loop () (define-values (i o) (tcp-accept hold)) (set! held (list* i o held)) (loop)))))
  (define c2 (connect s)) (define before (descriptors))
  (for ([i 12]) (check-true (soon (lambda () (with-handlers ([exn:fail:ssh:open? (lambda (e) #f)]) (define st (ssh-client-connect-to c2 (cons "127.0.0.1" port))) (write-bytes #"x" (ssh-stream-out st)) ((ssh-stream-close st)) #t)))))
  (check-true (soon (lambda () (= 24 (length held))))) (check-true (soon (lambda () (<= (descriptors) (+ before 12)))) "only the target's own")
  (check-equal? (for/list ([p held] #:when (input-port? p)) (within 5 (port->bytes p #:close? #f))) (for/list ([i 12]) #"x") "what was sent before still arrives")
  (kill-thread keeper) (for ([p held]) (if (input-port? p) (close-input-port p) (close-output-port p))) (tcp-close hold)
  (ssh-client-close! c2) (ssh-server-stop! s))

(test-case "a break in ssh-run closes the channel"
  (set! sessions '())
  (define s (start #:session (lambda (s) (set! sessions (cons s sessions)) (sync (ssh-session-closed-evt s)) 0))) (define c (connect s))
  (define t (thread (lambda () (with-handlers ([exn:break? void]) (ssh-run c "wait")))))
  (check-true (soon (lambda () (pair? sessions)))) (break-thread t) (check-not-false (sync/timeout 5 t))
  (check-not-false (sync/timeout 5 (ssh-session-closed-evt (car sessions))))
  (ssh-client-close! c) (ssh-server-stop! s))

(test-case "a custodian is shut down under a connection"
  (define cs (make-custodian)) (define s (parameterize ([current-custodian cs]) (start)))
  (define cc (make-custodian)) (define c (parameterize ([current-custodian cc]) (connect s)))
  (define p (ssh-client-run c '(exec "sleep 1000")))
  (define waiting (for/list ([proc (list (lambda () (ssh-process-wait p)) (lambda () (read-byte (ssh-process-out p))))]) (thread (lambda () (with-handlers ([exn:fail:ssh:closed? void]) (proc))))))
  (sleep 0.1) (custodian-shutdown-all cc)
  (for ([t waiting]) (check-not-false (sync/timeout 5 t)))
  (check-pred exn:fail:ssh:closed? (within 5 (ssh-client-run c 'shell))) (check-pred void? (within 5 (ssh-client-close! c)))
  (custodian-shutdown-all cs) (check-pred void? (within 5 (ssh-server-stop! s))))

(test-case "a forwarded agent that is not there; temporary directories"
  (define tmp (path "tmp")) (make-directory tmp) (define old (getenv "TMPDIR")) (void (putenv "TMPDIR" tmp))
  (define s (start)) (define c (connect s))
  (define request (ssh-forward-agent! c (path "nosuch")))
  (define p (ssh-client-run c '(exec "echo $SSH_AUTH_SOCK; sleep 1000") #:requests (list request (cons "x11-req" (bytes-append #"\0" #"\0\0\0\022MIT-MAGIC-COOKIE-1" #"\0\0\0\004aabb" #"\0\0\0\0")))))
  (define socket (read-line (ssh-process-out p)))
  (define a ((ssh-dialer-connect (make-unix-dialer)) socket))
  (write-bytes #"\0\0\0\1\v" (ssh-stream-out a)) (check-true (let ([r (within 5 (read-byte (ssh-stream-in a)))]) (or (eof-object? r) (exn? r)))) ((ssh-stream-abandon a))
  (check-equal? (length (directory-list tmp)) 1)
  (ssh-client-close! c) (check-true (soon (lambda () (null? (directory-list tmp)))))
  (ssh-server-stop! s) (void (if old (putenv "TMPDIR" old) (environment-variables-set! (current-environment-variables) #"TMPDIR" #f))))

(test-case "a file system that sessions share"
  (define root (path "root")) (make-directory* (build-path root "a")) (make-directory* (build-path root "real")) (call-with-output-file (build-path root "real" "secret") void)
  (call-with-output-file (path "secret") (lambda (o) (write-string "outside" o))) (make-file-or-directory-link ".." (build-path root "link"))
  ;; threads that are killed while they use it
  (define fs (make-local-fs #:root root))
  (for ([i 300]) (define t (thread (lambda () (let loop () ((sftp-fs-stat fs) #"/a" #t) (loop))))) (sleep (* 0.0005 (random))) (kill-thread t))
  (check-false (eq? 'stuck (within 5 ((sftp-fs-stat fs) #"/a" #t))))
  ;; one session exchanges a directory for a link while another, with a file system of its own, goes through it
  (define end (+ (current-inexact-milliseconds) 1000)) (define (time-left?) (< (current-inexact-milliseconds) end))
  (define (swap a b) ((sftp-fs-rename fs) a b #f))
  (define swapping (thread (lambda () (let loop () (when (time-left?) (swap #"/real" #"/d") (swap #"/d" #"/real") (swap #"/link" #"/d") (swap #"/d" #"/link") (loop))))))
  (define fs2 (make-local-fs #:root root))
  (define seen (let loop ([seen '()]) (if (time-left?) (loop (let ([size (with-handlers ([exn:fail? (lambda (e) 0)]) (attrs-size ((sftp-fs-stat fs2) #"/d/secret" #t)))]) (if (zero? size) seen (cons size seen)))) seen)))
  (sync swapping) (check-equal? seen '()))

(test-case "Unix sockets: whose file it is"
  (define sub (path "sub")) (make-directory sub)
  (parameterize ([current-directory sub])
    (define l (make-unix-listener "r")) (check-equal? (map path->string (directory-list sub)) '("r"))
    (define a ((ssh-dialer-connect (make-unix-dialer)) "r")) (check-pred ssh-stream? (within 5 (sync (ssh-listener-accept-evt l)))) ((ssh-stream-abandon a))
    ((ssh-listener-close l)) (check-equal? (directory-list sub) '()))
  (define l1 (make-unix-listener (path "x"))) (define l2 (make-unix-listener (path "x") #:remove-existing? #t))
  ((ssh-listener-close l1)) (check-equal? (map path->string (filter (lambda (p) (equal? "x" (path->string p))) (directory-list dir))) '("x") "the second listener's")
  (define a ((ssh-dialer-connect (make-unix-dialer)) (path "x"))) ((ssh-stream-abandon a)) ((ssh-listener-close l2)))

(test-case "a break of ssh-connect ends the wait for a touch"
  (ssh-generate-key (path "id")) (define public (read-public-key-file (path "id.pub")))
  (define s (ssh-serve #:port 0 #:host-keys (list (path "host")) #:authorized-keys (lambda (u) (path "id.pub")) #:session (lambda (s) 0)))
  (define waiting (make-semaphore 0)) (define ended (make-semaphore 0))
  (define signer (ssh-signer public (lambda (algorithm data) (dynamic-wind void (lambda () (semaphore-post waiting) (sync never-evt)) (lambda () (semaphore-post ended)))) "slow"))
  (define t (thread (lambda () (with-handlers ([exn:break? void])
                                 (ssh-connect "127.0.0.1" #:port (port-of s) #:user "u" #:identities '() #:agent #f #:known-hosts '() #:new-host 'once #:credentials (list (key-credential signer)))))))
  (semaphore-wait waiting) (break-thread t) (check-not-false (sync/timeout 5 t)) (check-not-false (sync/timeout 5 ended))
  (ssh-server-stop! s))

(delete-directory/files dir)
