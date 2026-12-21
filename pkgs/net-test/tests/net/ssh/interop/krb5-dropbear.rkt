#lang racket/base
;; net/ssh with Kerberos tickets from MIT's KDC, against OpenSSH in both directions, and against Dropbear. Needs Docker:
;;
;;   docker build -t racket-ssh-krb5-test pkgs/net-test/tests/net/ssh/interop
;;   racket pkgs/net-test/tests/net/ssh/interop/krb5-dropbear.rkt
;;
;; It is not run by the package's test suite.

(require racket/file racket/port racket/runtime-path racket/string racket/system racket/tcp rackunit net/ssh)
(module+ test)
(define image "racket-ssh-krb5-test")

(define-runtime-path here ".")
(define docker (or (find-executable-path "docker") (error "no docker")))
(define (run #:in [in #""] . args)     ; -> (cons ok? output)
  (define o (open-output-bytes))
  (define ok? (parameterize ([current-output-port o] [current-error-port o] [current-input-port (open-input-bytes in)]) (apply system* docker args)))
  (cons ok? (get-output-bytes o)))
(define (run! . args) (define r (apply run args)) (unless (car r) (error 'docker "~a: ~a" args (cdr r))) (cdr r))
(define dir (make-temporary-file "rktkrblive~a" 'directory)) (define (path n) (build-path dir n))
(define name (format "racket-ssh-krb5-test-~a" (current-milliseconds)))
(define types '("aes256-cts-hmac-sha384-192" "aes128-cts-hmac-sha256-128" "aes256-cts-hmac-sha1-96" "aes128-cts-hmac-sha1-96"))
(define-syntax-rule (with-env ([k v] ...) body ...)
  (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))]) (putenv k v) ... body ...))
(define (try n thunk) (or (with-handlers ([(lambda (e) (and (exn:fail:network? e) (positive? n))) (lambda (e) #f)]) (thunk)) (begin (sleep 0.1) (try (sub1 n) thunk))))

(dynamic-wind
 (lambda ()
   (apply run! "run" "-d" "--rm" "--init" "--name" name "-p" "127.0.0.1::22" "-p" "127.0.0.1::88" "-p" "127.0.0.1::2222"
          (append (for/list ([t types]) (format "--add-host=mac-~a.test:host-gateway" t)) (list image "sleep" "600"))))
 (lambda ()
   (ssh-generate-key (path "id"))
   (define (put from to) (run! "cp" (path->string from) (format "~a:~a" name to)))
   (put (path "id.pub") "/root/id.pub") (put (path "id") "/root/id") (put (build-path here "setup.sh") "/root/setup.sh")
   (run! "exec" name "sh" "-c" "chown root /root/id && chmod 600 /root/id")
   (check-regexp-match #rx#"ready" (run! "exec" name "bash" "/root/setup.sh"))
   (define (get from to) (call-with-output-file (path to) (lambda (o) (write-bytes (run! "exec" name "cat" from) o))))
   (get "/root/cc" "cc") (get "/root/cc-mallory" "cc-mallory") (get "/root/mac.keytab" "mac.keytab")
   (define (port n) (string->number (cadr (regexp-match #rx":([0-9]+)" (bytes->string/utf-8 (run! "port" name (number->string n)))))))
   (call-with-output-file (path "krb5.conf")
     (lambda (o) (fprintf o "[libdefaults]\n default_realm = TEST.REALM\n[realms]\n TEST.REALM = {\n  kdc = 127.0.0.1:~a\n }\n[domain_realm]\n .test = TEST.REALM\n" (port 88))))
   (define (connect port #:cc [cc "cc"] #:kerberos [k #f] #:identities [ids '()])
     (with-env (["KRB5CCNAME" (string-append "FILE:" (path->string (path cc)))] ["KRB5_CONFIG" (path->string (path "krb5.conf"))])
       (try 50 (lambda () (ssh-connect "127.0.0.1" #:port port #:user "alice" #:identities ids #:agent #f #:kerberos k #:known-hosts (list (path "kh")) #:new-host 'add)))))
   (for ([t types])
     (test-case (string-append "our client, MIT's KDC, OpenSSH's server: " t)
       (define c (connect (port 22) #:kerberos (string-append t ".test")))
       (define-values (st out err) (ssh-run c "id -un")) (check-equal? (list st out) '(0 #"alice\n"))
       (ssh-client-close! c)))
   (test-case "refusals"
     (define (refused-with cc host)
       (with-handlers ([exn:fail:ssh:auth? exn-message]) (connect (port 22) #:cc cc #:kerberos host) "none"))
     (check-regexp-match #rx"KDC refused: the service is not known" (refused-with "cc" "nowhere.test"))
     (check-regexp-match #rx"accepted no credential" (refused-with "cc-mallory" (string-append (car types) ".test"))))
   ;; the other way
   (define s
     (with-env (["KRB5_CONFIG" (path->string (path "krb5.conf"))])
       (ssh-generate-key (path "host"))
       (ssh-serve #:port 0 #:host-keys (list (path "host")) #:keytab (path "mac.keytab") #:authorized-keys (lambda (user) (and (equal? user "alice") (path "id.pub")))
                  #:session (lambda (s) (copy-port (ssh-session-in s) (ssh-session-out s)) (fprintf (ssh-session-out s) "~a ~a" (ssh-session-user s) (let ([i (ssh-session-info s)]) (if (string? i) i "key"))) 3))))
   (define p (number->string (cdr (ssh-server-address s))))
   (define (ssh host cc user) (run #:in #"in " "exec" "-i" "-e" (string-append "KRB5CCNAME=FILE:/root/" cc) name "timeout" "20" "ssh" "-o" "StrictHostKeyChecking=no" "-o" "UserKnownHostsFile=/dev/null" "-o" "LogLevel=ERROR"
                                   "-o" "GSSAPIAuthentication=yes" "-o" "PreferredAuthentications=gssapi-with-mic" "-p" p "-l" user host "x"))
   (for ([t types])
     (test-case (string-append "OpenSSH's client, our server: " t)
       (check-equal? (cdr (ssh (string-append "mac-" t ".test") "cc" "alice")) #"in alice alice@TEST.REALM")))
   (test-case "somebody else's ticket"
     (check-regexp-match #rx#"Permission denied" (cdr (ssh (string-append "mac-" (car types) ".test") "cc-mallory" "alice"))))
   (test-case "our client, Dropbear's server"
     (define c (connect (port 2222) #:identities (list (path "id"))))
     (define-values (st out err) (ssh-run c "cat; echo e >&2; exit 5" #:input (make-bytes 3000000 65)))
     (check-equal? (list st (bytes-length out) err) '(5 3000000 #"e\n"))
     (define l (ssh-forward-local c '("127.0.0.1" . 0) '("127.0.0.1" . 22)))
     (define-values (in o) (tcp-connect "127.0.0.1" (cdr (ssh-listener-address l)))) (check-regexp-match #rx"^SSH-2.0-OpenSSH" (read-line in)) (close-input-port in) (close-output-port o)
     ((ssh-listener-close l)) (ssh-client-close! c))
   (test-case "Dropbear's client, our server"
     (run! "exec" name "dropbearconvert" "openssh" "dropbear" "/root/id" "/root/id.db")
     (define r (run #:in (make-bytes 1000000 66) "exec" "-i" name "sh" "-c"
                    (format "timeout 20 dbclient -y -y -i /root/id.db -p ~a -l alice mac-~a.test x 2> /dev/null" p (car types))))
     (check-equal? (bytes-length (cdr r)) (+ 1000000 9) (format "~s" (let ([b (cdr r)]) (subbytes b 0 (min 200 (bytes-length b))))))
     (check-regexp-match #rx#"alice key" (cdr r)))
   (ssh-server-stop! s)
   (define log (run! "exec" name "cat" "/var/log/sshd.log"))
   (check-equal? (length (regexp-match* #rx#"Accepted gssapi-with-mic for alice" log)) 4)
   (printf "done\n"))
 (lambda ()
   (run "kill" name)                   ; started here; --rm removes it
   (delete-directory/files dir)))
