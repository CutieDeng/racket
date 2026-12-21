#lang racket/base
;; net/ssh against the OpenSSH programs of this machine, both ways: their ssh, scp and sftp with this server, and this
;; client with their sshd, run as this user with keys made for the test. Skipped where they are missing.

(require rackunit racket/file racket/list racket/port racket/string racket/system racket/tcp net/ssh
         net/ssh/agent/component/agent net/ssh/sock/component/unix net/ssh/sock/util/interface net/ssh/program/component/pipes net/ssh/program/util/interface)

(define ssh (find-executable-path "ssh")) (define scp (find-executable-path "scp")) (define sftp (find-executable-path "sftp"))
(define keygen (find-executable-path "ssh-keygen")) (define agent-exe (find-executable-path "ssh-agent")) (define add-exe (find-executable-path "ssh-add"))
(define sshd (for/or ([p '("/usr/sbin/sshd" "/usr/bin/sshd")]) (and (file-exists? p) p)))
(define here? (and ssh scp sftp keygen agent-exe add-exe sshd (memq (system-type 'os*) '(macosx linux)) #t))
(unless here? (printf "OpenSSH's programs are not all here; skipped\n"))

;; -> (list status output), standard error included
(define (run exe #:input [in #""] #:env [env '()] . args)
  (define o (open-output-bytes))
  (define status
    (parameterize ([current-output-port o] [current-error-port o] [current-input-port (open-input-bytes in)]
                   [current-environment-variables (environment-variables-copy (current-environment-variables))])
      (for ([e env]) (putenv (car e) (cdr e)))
      (apply system*/exit-code exe args)))
  (list status (get-output-bytes o)))

(define dir (make-temporary-file "/tmp/rktossh~a" 'directory))
(define (path n) (path->string (build-path dir n)))
(define (put name . lines) (call-with-output-file (path name) #:exists 'truncate #:permissions #o600 (lambda (o) (for ([l lines]) (write-string l o) (newline o)))))
(define-syntax-rule (run-at-once [name e ...] ...)
  ;; no test may keep the others from being seen
  (for ([t (list (thread (lambda () (test-case name e ...))) ...)] [n (list name ...)])
    (unless (sync/timeout/enable-break 30 t) (test-case n (fail "it did not end")) (kill-thread t))))

(when here?
  (for ([k '("host" "me")]) (ssh-generate-key (path k)))
  (put "ak" (string-trim (file->string (path "me.pub"))))
  ;; an agent with the key; what is started here is stopped at the end
  (define agent (spawn-with-pipes agent-exe (list #"-D" #"-a" (string->bytes/utf-8 (path "agent"))) (list (cons #"PATH" #"/usr/bin:/bin"))))
  (let wait ([n 200]) (when (and (positive? n) (not (with-handlers ([exn:fail? (lambda (e) #f)]) ((ssh-stream-abandon ((ssh-dialer-connect (make-unix-dialer)) (path "agent")))) #t))) (sleep 0.05) (wait (sub1 n))))
  (check-equal? (car (run add-exe (path "me") #:env (list (cons "SSH_AUTH_SOCK" (path "agent"))))) 0)

  (define big (let ([b (make-bytes 4000000)]) (for ([i (in-range 0 4000000 31)]) (bytes-set! b i (bitwise-and i 255))) b))
  (call-with-output-file (path "big") (lambda (o) (write-bytes big o)))
  (make-directory (path "files"))

  ;; ================ their client, this server
  (define notes '())
  (define s (ssh-serve #:port 0 #:host-keys (list (path "host")) #:authorized-keys (lambda (u) (path "ak")) #:shell "/bin/sh" #:environment '(("PATH" . "/usr/bin:/bin:/usr/sbin:/sbin"))
                       #:sftp (lambda (u i) (make-local-fs #:root (path "files"))) #:connect #t #:listen #t #:agent? #t #:x11? #t #:on-note (lambda (n) (set! notes (cons n notes)))))
  (define port (number->string (cdr (ssh-server-address s))))
  (define options (list "-F" "none" "-i" (path "me") "-o" "IdentitiesOnly=yes" "-o" "StrictHostKeyChecking=accept-new" "-o" (string-append "UserKnownHostsFile=" (path "kh")) "-o" "LogLevel=ERROR"))
  (define (their-ssh #:input [in #""] #:env [env '()] . args) (apply run ssh #:input in #:env env (append options (list "-p" port "-l" "me") args)))
  (check-not-false (member (their-ssh "127.0.0.1" "echo out; echo err >&2; exit 5") '((5 #"out\nerr\n") (5 #"err\nout\n"))))
  (run-at-once
   ["ssh: data both ways" (check-true (equal? (their-ssh #:input big "-C" "-o" "RekeyLimit=1M" "127.0.0.1" "cat") (list 0 big)))]
   ["ssh -tt" (define r (their-ssh #:input #"echo $((40+2)); test -t 0 && exit 7\n" "-tt" "127.0.0.1" "PS1= exec /bin/sh"))
              (check-equal? (car r) 7) (check-true (regexp-match? #rx#"42\r\n" (cadr r)) (format "~a" r))]
   ["ssh -A" (define r (their-ssh #:env (list (cons "SSH_AUTH_SOCK" (path "agent"))) "-A" "127.0.0.1" "ssh-add -l"))
             (check-equal? (car r) 0) (check-true (regexp-match? #rx#"ED25519" (cadr r)) (format "~a" r))]
   ["ssh -Y" ;; a display that answers with the setup it got
    (define l (make-unix-listener (path "x:0")))
    (define t (thread (lambda () (define s (sync (ssh-listener-accept-evt l))) (define b (read-bytes 12 (ssh-stream-in s))) (write-bytes b (ssh-stream-out s)) ((ssh-stream-close s)))))
    (define script "import os,socket,struct\nd=os.environ['DISPLAY'].split(':')[1].split('.')[0]\nc=open(os.environ['XAUTHORITY'],'rb').read()[-16:]\ns=socket.create_connection(('127.0.0.1',6000+int(d)))\ns.sendall(b'l\\0'+struct.pack('<HHHHH',11,0,18,16,0)+b'MIT-MAGIC-COOKIE-1\\0\\0'+c)\nprint(len(s.recv(100)))\n")
    (when (file-exists? "/usr/bin/python3")
      (define r (their-ssh #:input (string->bytes/utf-8 script) #:env (list (cons "DISPLAY" (path "x:0"))) "-Y" "127.0.0.1" "/usr/bin/python3 -I -"))
      (check-true (regexp-match? #rx#"12\n$" (cadr r)) (format "~a" r)))
    (kill-thread t) ((ssh-listener-close l))]
   ["sftp and scp"
    (check-equal? (car (apply run sftp #:input (string->bytes/utf-8 (format "put ~a one\nmkdir d\nrename one d/two\nls -l d\nget d/two ~a\n" (path "big") (path "back")))
                              (append options (list "-P" port "-b" "-" "me@127.0.0.1")))) 0)
    (check-true (equal? big (file->bytes (path "back")))) (check-true (equal? big (file->bytes (path "files/d/two"))))
    (check-equal? (car (apply run scp (append options (list "-P" port "-p" (path "big") "me@127.0.0.1:/three")))) 0) (check-true (equal? big (file->bytes (path "files/three"))))
    (check-equal? (car (apply run scp (append options (list "-P" port "-r" "me@127.0.0.1:/d" (path "copied"))))) 0) (check-true (equal? big (file->bytes (path "copied/two"))))]
   ["ssh -W through ssh -J" (check-equal? (their-ssh "-o" (format "ProxyCommand=~a ~a -W %h:%p -l me -p ~a 127.0.0.1" ssh (string-join options " ") port) "127.0.0.1" "echo two hops") '(0 #"two hops\n"))])
  (ssh-server-stop! s)

  ;; ================ hybrid keys, with OpenSSH 10.6 and later (ssh-mldsa87-p384: later than that)
  (define known-types (string-split (bytes->string/utf-8 (cadr (run ssh "-Q" "key"))) "\n"))
  (for ([type '(mldsa44-ed25519 mldsa87-p384)] [name '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384")])
    (cond
      [(not (member name known-types)) (printf "this OpenSSH has no ~a; skipped\n" name)]
      [else
       (define (file n) (path (format "~a-~a" n type)))
       (test-case (format "~a: keys, certificates, logins" name)
         (define ours (ssh-generate-key (file "ours") #:type type)) (define locked (ssh-generate-key (file "locked") #:type type #:passphrase "word"))
         (check-equal? (car (run keygen "-q" "-t" (symbol->string type) "-N" "" "-f" (file "theirs"))) 0)
         (check-equal? (cadr (string-split (bytes->string/utf-8 (cadr (run keygen "-y" "-P" "word" "-f" (file "locked")))))) (cadr (string-split (file->string (file "locked.pub")))))
         (define (their-line n) (string-trim (file->string (string-append n ".pub"))))
         (for ([kind '(() ("-h"))] [n '("theirs" "ours")] [who '("me" "127.0.0.1")])
           (check-equal? (car (apply run keygen (append '("-q") kind (list "-s" (file "theirs") "-I" "id" "-n" who (string-append (file n) ".pub"))))) 0))
         (put "ak-hybrid" (string-append "cert-authority " (their-line (file "theirs"))) (their-line (file "locked")))
         (put "kh-hybrid" (string-append "@cert-authority * " (their-line (file "theirs"))))
         (define s (ssh-serve #:port 0 #:host-keys (list (file "ours")) #:authorized-keys (lambda (u) (path "ak-hybrid")) #:shell "/bin/sh" #:environment '(("PATH" . "/usr/bin:/bin"))))
         (define port (cdr (ssh-server-address s)))
         (check-equal? (run ssh "-F" "none" "-i" (file "theirs") "-o" "IdentitiesOnly=yes" "-o" "StrictHostKeyChecking=yes" "-o" (string-append "UserKnownHostsFile=" (path "kh-hybrid"))
                            "-o" "LogLevel=ERROR" "-p" (number->string port) "-l" "me"
                            ;; 10.6p1 takes no certificates from such a CA by default
                            "-o" (string-append "CASignatureAlgorithms=+" name) "127.0.0.1" "echo in")
                       '(0 #"in\n"))
         (define c (ssh-connect "127.0.0.1" #:port port #:user "me" #:identities (list (file "locked")) #:passphrase "word" #:agent #f #:known-hosts (list (path "kh-hybrid"))))
         (ssh-client-close! c) (ssh-server-stop! s))]))

  ;; ================ this client, their server
  (define their-port (let* ([l (tcp-listen 0 5 #t "127.0.0.1")] [p (let-values ([(a b c d) (tcp-addresses l #t)]) b)]) (tcp-close l) p))
  (define internal (for/or ([p '("/usr/libexec/sftp-server" "/usr/lib/openssh/sftp-server" "/usr/libexec/openssh/sftp-server")]) (and (file-exists? p) p)))
  (put "sshd_config" (format "Port ~a" their-port) "ListenAddress 127.0.0.1" (format "HostKey ~a" (path "host")) (format "AuthorizedKeysFile ~a" (path "ak")) "StrictModes no" "UsePAM no"
       (format "PidFile ~a" (path "pid")) "AllowAgentForwarding yes" (format "Subsystem sftp ~a" (or internal "internal-sftp")))
  (define d (spawn-with-pipes sshd (map string->bytes/utf-8 (list "-D" "-e" "-f" (path "sshd_config"))) (list (cons #"PATH" #"/usr/bin:/bin"))))
  (define log (open-output-bytes)) (define logger (thread (lambda () (copy-port (program-err d) log))))
  (define me (car (regexp-match #rx"[^\n]+" (bytes->string/utf-8 (cadr (run (find-executable-path "id") "-un"))))))
  (define (connect #:agent [a #f])
    (let try ([n 100])
      (define c (with-handlers ([(lambda (e) (and (exn:fail:network? e) (positive? n))) (lambda (e) #f)])
                  (ssh-connect "127.0.0.1" #:port their-port #:user me #:identities (if a '() (list (path "me"))) #:agent a #:known-hosts (list (path "kh2")) #:new-host 'add)))
      (or c (begin (sleep 0.05) (try (sub1 n))))))
  (dynamic-wind
   void
   (lambda ()
     (test-case "login with an agent, and passing it on"
       (define c (connect #:agent (path "agent")))
       (define-values (st out err) (ssh-run c "ssh-add -l" #:requests (list (ssh-forward-agent! c (path "agent")))))
       (check-equal? st 0) (check-true (regexp-match? #rx#"ED25519" out) (format "~a ~a" out err))
       (ssh-client-close! c))
     (test-case "a terminal, files"
       (define c (connect))
       (define-values (st out err) (ssh-run c "stty size; exit 4" #:pty (make-pty-spec #:columns 90 #:rows 20)))
       (check-equal? (list st out) '(4 #"20 90\r\n"))
       (define f (ssh-open-sftp c))
       (sftp-put-bytes f big (path "up")) (check-true (equal? big (sftp-get-bytes f (path "up")))) (check-true (equal? big (file->bytes (path "up"))))
       (check-not-false (assoc #"up" (sftp-list f (string->path (path ".")))))
       (sftp-close! f) (ssh-client-close! c)))
   (lambda ()
     (for ([p (list d agent)]) ((program-signal! p) 15) ((program-wait p)))
     (kill-thread logger))))
(delete-directory/files dir)
