#lang racket/base
;; net/ssh against the OpenSSH programs of this machine, both ways: their ssh, scp and sftp with this server, and this
;; client with their sshd, run as this user with keys made for the test. Skipped where they are missing.
;;
;; PLT_SSH_TEST_OPENSSH: the directory where another OpenSSH is installed (its bin, sbin and libexec), such as one built
;; from source with --prefix, to test against that one instead:
;;   PLT_SSH_TEST_OPENSSH=$HOME/openssh-10.6p2 racket pkgs/net-test/tests/net/ssh/openssh-test.rkt

(require rackunit racket/file racket/list racket/port racket/string racket/system racket/tcp net/ssh (only-in net/ssh/key/util/public ssh-public-type)
         (only-in net/ssh/transport/util/config kex-names (make-transport-config make-transport-config*))
         (only-in net/ssh/crypto/util/packet mac-names)
         net/ssh/agent/component/agent net/ssh/sock/component/unix net/ssh/sock/util/interface net/ssh/program/component/pipes net/ssh/program/util/interface
         net/ssh/crypto/component/rktcrypto net/ssh/fido/component/authenticator net/ssh/key/component/file net/ssh/key/util/signer
         "private/fido-device.rkt")

(define crypto (make-rktcrypto-ssh-crypto))
(define prefix (let ([v (getenv "PLT_SSH_TEST_OPENSSH")]) (and v (not (equal? v "")) v)))
(define (program name dir) (if prefix (let ([p (build-path prefix dir name)]) (and (file-exists? p) p)) (find-executable-path name)))
(define ssh (program "ssh" "bin")) (define scp (program "scp" "bin")) (define sftp (program "sftp" "bin"))
(define keygen (program "ssh-keygen" "bin")) (define agent-exe (program "ssh-agent" "bin")) (define add-exe (program "ssh-add" "bin"))
(define sshd (if prefix (program "sshd" "sbin") (for/or ([p '("/usr/sbin/sshd" "/usr/bin/sshd")]) (and (file-exists? p) p))))
(define here? (and ssh scp sftp keygen agent-exe add-exe sshd (memq (system-type 'os*) '(macosx linux)) #t))
(unless here? (printf "OpenSSH's programs are not all here~a; skipped\n" (if prefix (format " in ~a" prefix) "")))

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
  (define version (let ([v (run ssh "-V")]) (car (regexp-match #rx"[^,\r\n]*" (cadr v)))))
  (printf "OpenSSH: ~a\n" version)
  (define me (car (regexp-match #rx"[^\n]+" (bytes->string/utf-8 (cadr (run (find-executable-path "id") "-un"))))))
  ;; an sshd run by root without PAM refuses, whatever the key, an account whose password in /etc/shadow starts with "!",
  ;; as root's does on Ubuntu; with PAM it does not look at that
  (define shadow "/etc/shadow")
  (define locked? (and (file-exists? shadow) (memq 'read (file-or-directory-permissions shadow))
                       (for/or ([l (file->lines shadow)]) (string-prefix? l (string-append me ":!")))))
  (define use-pam (if locked? "UsePAM yes" "UsePAM no"))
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
   ["ssh -Y" ;; a display that answers with the setup it got; over TCP, as only the ssh of macOS takes a socket's path for one
    (define l (tcp-listen 0 5 #t "127.0.0.1"))
    (define display (let-values ([(a p b c) (tcp-addresses l #t)]) (format "127.0.0.1:~a" (- p 6000))))
    (define t (thread (lambda () (define-values (i o) (tcp-accept l)) (write-bytes (read-bytes 12 i) o) (close-output-port o) (close-input-port i))))
    (define script "import os,socket,struct\nd=os.environ['DISPLAY'].split(':')[1].split('.')[0]\nc=open(os.environ['XAUTHORITY'],'rb').read()[-16:]\ns=socket.create_connection(('127.0.0.1',6000+int(d)))\ns.sendall(b'l\\0'+struct.pack('<HHHHH',11,0,18,16,0)+b'MIT-MAGIC-COOKIE-1\\0\\0'+c)\nprint(len(s.recv(100)))\n")
    (when (file-exists? "/usr/bin/python3")
      (define r (their-ssh #:input (string->bytes/utf-8 script) #:env (list (cons "DISPLAY" display)) "-Y" "127.0.0.1" "/usr/bin/python3 -I -"))
      (check-true (regexp-match? #rx#"12\n$" (cadr r)) (format "~a" r)))
    (kill-thread t) (tcp-close l)]
   ["sftp and scp"
    (check-equal? (car (apply run sftp #:input (string->bytes/utf-8 (format "put ~a one\nmkdir d\nrename one d/two\nls -l d\nget d/two ~a\n" (path "big") (path "back")))
                              (append options (list "-P" port "-b" "-" "me@127.0.0.1")))) 0)
    (check-true (equal? big (file->bytes (path "back")))) (check-true (equal? big (file->bytes (path "files/d/two"))))
    ;; -s: over SFTP, the default only from OpenSSH 9.0; the older protocol runs scp here, outside of the SFTP root
    (check-equal? (car (apply run scp (append options (list "-s" "-P" port "-p" (path "big") "me@127.0.0.1:/three")))) 0) (check-true (equal? big (file->bytes (path "files/three"))))
    (check-equal? (car (apply run scp (append options (list "-s" "-P" port "-r" "me@127.0.0.1:/d" (path "copied"))))) 0) (check-true (equal? big (file->bytes (path "copied/two"))))]
   ["ssh -W through ssh -J" (check-equal? (their-ssh "-o" (format "ProxyCommand=~a ~a -W %h:%p -l me -p ~a 127.0.0.1" ssh (string-join options " ") port) "127.0.0.1" "echo two hops") '(0 #"two hops\n"))])
  (ssh-server-stop! s)

  ;; ================ key exchanges, every name both sides know, both directions
  (define their-kex (string-split (bytes->string/utf-8 (cadr (run ssh "-Q" "kex"))) "\n"))
  (define shared-kex (filter (lambda (n) (member n their-kex)) kex-names))
  (test-case "key exchanges both sides know"
    (check-true (pair? shared-kex) "the two have no exchange in common")
    (for ([k shared-kex])
      (define s (ssh-serve #:port 0 #:host-keys (list (path "host")) #:authorized-keys (lambda (u) (path "ak")) #:shell "/bin/sh"
                           #:environment '(("PATH" . "/usr/bin:/bin")) #:transport-config (make-transport-config* #:kex (list k))))
      (define port (number->string (cdr (ssh-server-address s))))
      (put "kh-kex" (format "[127.0.0.1]:~a ~a" port (string-trim (file->string (path "host.pub")))))
      (check-equal? (run ssh "-F" "none" "-o" (string-append "KexAlgorithms=" k) "-o" "StrictHostKeyChecking=yes" "-o" (string-append "UserKnownHostsFile=" (path "kh-kex"))
                         "-o" "IdentitiesOnly=yes" "-i" (path "me") "-o" "LogLevel=ERROR" "-p" port "-l" "me" "127.0.0.1" "echo in")
                    '(0 #"in\n") k)
      (ssh-server-stop! s)))

  ;; ================ MACs, every name both sides know; the cipher is pinned to the one mode that uses one
  (define their-macs (string-split (bytes->string/utf-8 (cadr (run ssh "-Q" "mac"))) "\n"))
  (define shared-macs (filter (lambda (n) (member n their-macs)) mac-names))
  (test-case "MACs both sides know"
    (check-true (pair? shared-macs) "the two have no MAC in common")
    (for ([m shared-macs])
      (define s (ssh-serve #:port 0 #:host-keys (list (path "host")) #:authorized-keys (lambda (u) (path "ak")) #:shell "/bin/sh"
                           #:environment '(("PATH" . "/usr/bin:/bin"))
                           #:transport-config (make-transport-config* #:ciphers '("aes256-ctr") #:macs (list m))))
      (define port (number->string (cdr (ssh-server-address s))))
      (put "kh-mac" (format "[127.0.0.1]:~a ~a" port (string-trim (file->string (path "host.pub")))))
      ;; enough output for several packets, so the sequence number the MAC binds has to advance
      (check-equal? (run ssh "-F" "none" "-o" "Ciphers=aes256-ctr" "-o" (string-append "MACs=" m)
                         "-o" "StrictHostKeyChecking=yes" "-o" (string-append "UserKnownHostsFile=" (path "kh-mac"))
                         "-o" "IdentitiesOnly=yes" "-i" (path "me") "-o" "LogLevel=ERROR" "-p" port "-l" "me" "127.0.0.1"
                         "head -c 200000 /dev/zero | wc -c | tr -d ' '")
                    (list 0 #"200000\n") m)
      (ssh-server-stop! s)))

  ;; ================ hybrid keys, with OpenSSH 10.6 and later (ssh-mldsa87-p384: later than that), with OpenSSH's defaults
  (define known-types (string-split (bytes->string/utf-8 (cadr (run ssh "-Q" "key"))) "\n"))
  ;; 10.6p1 takes no certificates from a hybrid CA unless told to
  (define ca-option (if (regexp-match? #rx"_10[.]6p1" (bytes->string/utf-8 (cadr (run ssh "-V")))) '("-o" "CASignatureAlgorithms=+ssh-mldsa44-ed25519") '()))
  (define (free-port) (let* ([l (tcp-listen 0 5 #t "127.0.0.1")] [p (let-values ([(a b c d) (tcp-addresses l #t)]) b)]) (tcp-close l) p))
  (for ([type '(mldsa44-ed25519 mldsa87-p384)] [name '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384")])
    (cond
      [(not (member name known-types)) (printf "this OpenSSH has no ~a; skipped\n" name)]
      [else
       (define (file n) (path (format "~a-~a" n type)))
       (define (line n) (string-trim (file->string (string-append (file n) ".pub"))))
       (define (key-of l) (string-join (take (string-split l) 2) " "))
       (define tname (symbol->string type))
       (test-case (format "~a: key files both ways" name)
         (define ours (ssh-generate-key (file "ours") #:type type)) (ssh-generate-key (file "locked") #:type type #:passphrase "word")
         (ssh-generate-key (file "host") #:type type)
         (for ([k '("theirs" "ca" "their-host")]) (check-equal? (car (run keygen "-q" "-t" tname "-N" "" "-f" (file k))) 0 k))
         (check-equal? (car (run keygen "-q" "-t" tname "-N" "word" "-f" (file "theirs-locked"))) 0)
         (check-equal? (key-of (bytes->string/utf-8 (cadr (run keygen "-y" "-f" (file "ours"))))) (key-of (line "ours")))
         (check-equal? (key-of (bytes->string/utf-8 (cadr (run keygen "-y" "-P" "word" "-f" (file "locked"))))) (key-of (line "locked")))
         (check-equal? (cadr (regexp-match #rx"(SHA256:[^ ]*)" (bytes->string/utf-8 (cadr (run keygen "-l" "-f" (file "ours")))))) (ssh-fingerprint ours))
         (check-equal? (ssh-fingerprint (read-public-key-file (string-append (file "theirs") ".pub")))
                       (cadr (regexp-match #rx"(SHA256:[^ ]*)" (bytes->string/utf-8 (cadr (run keygen "-l" "-f" (file "theirs"))))))))
       (test-case (format "~a: their CA's certificates" name)
         (for ([n '("theirs" "host" "their-host")] [kind '(() ("-h") ("-h"))] [who (list (string-append "me," me) "127.0.0.1" "127.0.0.1")])
           (check-equal? (car (apply run keygen (append '("-q") kind (list "-s" (file "ca") "-I" "id" "-n" who (string-append (file n) ".pub"))))) 0 n)))
       (define ca (key-of (line "ca")))
       (put (format "kh-ca-~a" type) (string-append "@cert-authority * " ca))
       (test-case (format "~a: their ssh and ssh-agent, this server" name)
         (put (format "ak-~a" type) (line "ours") (string-append "cert-authority " ca))
         (define s (ssh-serve #:port 0 #:host-keys (list (path "host") (file "host")) #:authorized-keys (lambda (u) (path (format "ak-~a" type))) #:shell "/bin/sh"
                              #:environment '(("PATH" . "/usr/bin:/bin"))))
         (define port (number->string (cdr (ssh-server-address s))))
         (define (their-ssh . more)
           (apply run ssh "-F" "none" "-o" "BatchMode=yes" "-o" "StrictHostKeyChecking=yes" "-o" (string-append "UserKnownHostsFile=" (path (format "kh-ca-~a" type)))
                  "-o" "LogLevel=ERROR" "-p" port "-l" "me" (append ca-option more (list "127.0.0.1" "echo in"))))
         (check-equal? (their-ssh "-i" (file "ours") "-o" "IdentitiesOnly=yes") '(0 #"in\n") "our key")
         (check-equal? (their-ssh "-i" (file "theirs") "-o" "IdentitiesOnly=yes") '(0 #"in\n") "their certificate")
         (check-equal? (car (their-ssh "-i" (file "theirs-locked") "-o" "IdentitiesOnly=yes")) 255 "a key that is not listed")
         (define ag (path (format "agent-~a" type)))
         (define a (spawn-with-pipes agent-exe (list #"-D" #"-a" (string->bytes/utf-8 ag)) (list (cons #"PATH" #"/usr/bin:/bin"))))
         (let wait ([n 200]) (when (and (positive? n) (not (file-exists? ag))) (sleep 0.05) (wait (sub1 n))))
         (check-equal? (car (run add-exe (file "ours") #:env (list (cons "SSH_AUTH_SOCK" ag)))) 0)
         (check-equal? (their-ssh "-o" (string-append "IdentityAgent=" ag)) '(0 #"in\n") "their agent")
         ((program-signal! a) 15) ((program-wait a))
         (ssh-server-stop! s))
       (test-case (format "~a: this client, their sshd" name)
         (define port (free-port))
         (put (format "ak2-~a" type) (line "ours") (line "locked") (line "theirs-locked") (string-append "cert-authority " ca))
         (put (format "sshd-~a" type) (format "Port ~a" port) "ListenAddress 127.0.0.1" (format "HostKey ~a" (path "host")) (format "HostKey ~a" (file "their-host"))
              (format "HostCertificate ~a-cert.pub" (file "their-host")) (format "AuthorizedKeysFile ~a" (path (format "ak2-~a" type))) "StrictModes no" use-pam (format "PidFile ~a" (file "pid")))
         (define d (spawn-with-pipes sshd (map string->bytes/utf-8 (list "-D" "-e" "-f" (path (format "sshd-~a" type)))) (list (cons #"PATH" #"/usr/bin:/bin"))))
         (define log (open-output-bytes)) (define logger (thread (lambda () (copy-port (program-err d) log))))
         (put (format "kh-key-~a" type) (format "[127.0.0.1]:~a ~a" port (key-of (line "their-host"))))
         (define (login key kh #:pass [pass #f] #:new [new 'refuse])
           (let try ([n 100])
             (define r (with-handlers ([(lambda (e) (and (exn:fail:network? e) (positive? n))) (lambda (e) #f)] [exn:fail? exn-message])
                         (define c (ssh-connect "127.0.0.1" #:port port #:user me #:identities (list (file key)) #:passphrase pass #:agent #f #:known-hosts (list (path kh)) #:new-host new))
                         (define-values (st o e) (ssh-run c "echo in")) (ssh-client-close! c) (list st o)))
             (or r (begin (sleep 0.05) (try (sub1 n))))))
         (dynamic-wind
          void
          (lambda ()
            (check-equal? (login "ours" (format "kh-ca-~a" type)) '(0 #"in\n") "our key, their host certificate")
            (check-equal? (login "theirs" (format "kh-ca-~a" type)) '(0 #"in\n") "their key with its certificate")
            (check-equal? (login "theirs-locked" (format "kh-ca-~a" type) #:pass "word") '(0 #"in\n") "their encrypted key")
            (check-equal? (login "locked" (format "kh-key-~a" type) #:pass "word") '(0 #"in\n") "our encrypted key, their host key as listed")
            (define seen #f)
            (login "ours" (format "kh-none-~a" type) #:new (lambda (h p pub fp) (set! seen (ssh-public-type pub)) 'once))
            (check-equal? seen name "no host key known: the hybrid one is taken"))
          (lambda () ((program-signal! d) 15) ((program-wait d)) (kill-thread logger)
                  ;; only what may explain a failure
                  (for ([l (regexp-split #rx#"\n" (get-output-bytes log))] #:when (regexp-match? #rx#"(?i:error|fatal|refus|invalid|denied)" l)) (printf "~a sshd: ~a\n" name l)))))]))

  ;; ================ this client, their server
  (define their-port (let* ([l (tcp-listen 0 5 #t "127.0.0.1")] [p (let-values ([(a b c d) (tcp-addresses l #t)]) b)]) (tcp-close l) p))
  (define internal (if prefix (program "sftp-server" "libexec")
                       (for/or ([p '("/usr/libexec/sftp-server" "/usr/lib/openssh/sftp-server" "/usr/libexec/openssh/sftp-server")]) (and (file-exists? p) p))))
  (put "sshd_config" (format "Port ~a" their-port) "ListenAddress 127.0.0.1" (format "HostKey ~a" (path "host")) (format "AuthorizedKeysFile ~a" (path "ak")) "StrictModes no" use-pam
       ;; their sshd offers no finite-field exchange by default, so name the ones to test here
       (format "KexAlgorithms ~a" (string-join shared-kex ","))
       (format "PidFile ~a" (path "pid")) "AllowAgentForwarding yes" (format "Subsystem sftp ~a" (or internal "internal-sftp")))
  (define d (spawn-with-pipes sshd (map string->bytes/utf-8 (list "-D" "-e" "-f" (path "sshd_config"))) (list (cons #"PATH" #"/usr/bin:/bin"))))
  (define log (open-output-bytes)) (define logger (thread (lambda () (copy-port (program-err d) log))))
  ;; a login with a key that lives in a security key, which the software authenticator stands in for.
  ;; Their sshd verifies the signature, so a key type it does not know is left out.
  (define sk-types
    (let ([known (string-split (bytes->string/utf-8 (cadr (run ssh "-Q" "key"))))])
      (for/list ([t '(ed25519 p256 p384)]
                 #:when (member (case t
                                  [(ed25519) "sk-ssh-ed25519@openssh.com"]
                                  [(p256) "sk-ecdsa-sha2-nistp256@openssh.com"]
                                  [else "sk-ecdsa-sha2-nistp384@openssh.com"])
                                known))
        t)))
  (when (null? sk-types) (printf "this OpenSSH has no security key types; skipped\n"))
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
     (test-case "key exchanges both sides know, to their sshd"
       (for ([k shared-kex])
         (define c (ssh-connect "127.0.0.1" #:port their-port #:user me #:identities (list (path "me")) #:agent #f
                                #:known-hosts (list (path "kh2")) #:new-host 'add
                                #:transport-config (make-transport-config* #:kex (list k))))
         (check-equal? (algorithms-kex (ssh-details-algorithms (ssh-client-details c))) k)
         (define-values (st out err) (ssh-run c "echo in"))
         (check-equal? (list st out) '(0 #"in\n") k)
         (ssh-client-close! c)))

     (test-case "security keys, their sshd"
       (define device (software-device (make-device-state)))
       (for ([t sk-types])
         (define key (make-security-key crypto device #:type t #:comment (symbol->string t)))
         (write-key-files! crypto key (path (format "sk-~a" t)))
         (put "ak" (string-trim (file->string (path "me.pub"))) (string-trim (file->string (path (format "sk-~a.pub" t)))))
         (define signer (security-key-signer crypto key (lambda () (list device))))
         (define c (ssh-connect "127.0.0.1" #:port their-port #:user me #:identities '() #:agent #f
                                #:credentials (list (key-credential signer))
                                #:known-hosts (list (path "kh2")) #:new-host 'add))
         (define-values (st out err) (ssh-run c "echo in"))
         (check-equal? (list st out) '(0 #"in\n") (format "~a" t))
         (check-equal? (ssh-details-method (ssh-client-details c)) "publickey")
         (ssh-client-close! c))
       (put "ak" (string-trim (file->string (path "me.pub")))))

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
