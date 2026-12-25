#lang racket/base
;; net/ssh.rkt: its client with its server, on this machine. macOS and Linux for the parts with programs.

(require rackunit racket/file racket/list racket/port racket/string net/ssh
         net/ssh/crypto/component/rktcrypto net/ssh/key/util/authorize net/ssh/key/util/known-hosts net/ssh/key/util/public net/ssh/key/util/private
         net/ssh/key/util/signer net/ssh/key/component/file net/ssh/wire/util/codec (only-in net/ssh/crypto/util/packet cipher-names) (only-in net/ssh/transport/util/transport user-signature-names advertised-signature-names) (rename-in net/ssh/transport/util/config [make-transport-config make-transport-config*]) compiler/find-exe racket/system net/ssh/sock/component/unix net/ssh/sock/util/interface)

(define c (make-rktcrypto-ssh-crypto))
(define dir (make-temporary-file "/tmp/rktssh~a" 'directory))
(define (path n) (path->string (build-path dir n)))
(define (path-string p) (if (path? p) (path->string p) p))
(define unix? (and (memq (system-type 'os*) '(macosx linux)) #t))
(define-syntax-rule (raises? pred e) (with-handlers ([pred (lambda (x) #t)]) e #f))

(define host-public (ssh-generate-key (path "host")))
(define me (ssh-generate-key (path "me") #:comment "me"))
(define other (ssh-generate-key (path "other") #:type 'p256))
(define locked (ssh-generate-key (path "locked") #:type 'p384 #:passphrase "secret"))
(define (line pub) (format "~a ~a c" (ssh-public-type pub) (base64 (ssh-public-blob pub))))
(define (authorized! . lines) (call-with-output-file (path "ak") #:exists 'truncate (lambda (o) (for ([l lines]) (write-string l o) (newline o)))))
(define notes '())
(define (note t) (set! notes (cons t notes)))
(define env (list (cons "PATH" "/usr/bin:/bin:/usr/sbin:/sbin") (cons "HOME" (path->string dir))))
(define s
  (ssh-serve #:port 0 #:host-keys (list (path "host")) #:authorized-keys (lambda (user) (and (equal? user "me") (path "ak")))
             #:password (lambda (u p) (and (equal? u "pw") (equal? p "right"))) #:shell (and unix? "/bin/sh") #:environment env
             #:sftp (lambda (user info) (and unix? (make-local-fs #:root dir))) #:connect #t #:listen #t #:agent? #t #:x11? #t #:on-note note
             #:on-error (lambda (e) (note (exn-message e)))))
(define port (cdr (ssh-server-address s)))
(define kh (path "known/hosts"))
(define (connect #:user [user "me"] #:keys [keys '("me")] #:new [new 'add] #:kh [kh kh] #:pass [pass #f] #:password [password #f] #:through [through #f] #:port [port port])
  (ssh-connect "127.0.0.1" #:port port #:user user #:identities (map path keys) #:agent #f #:known-hosts (list kh) #:new-host new #:passphrase pass #:password password #:through through))

(test-case "RSA keys larger than the library takes"
  ;; the numbers need not fit together: such a key is refused before it is used
  (define (tlv tag b) (define n (bytes-length b)) (bytes-append (bytes tag) (if (< n 128) (bytes n) (bytes-append (bytes #x84) (u32 n))) b))
  (define modulus (make-bytes 4096 255)) (define key (path "large"))
  (define der (tlv 48 (apply bytes-append (for/list ([b (list #"\0" (bytes-append #"\0" modulus) #"\1\0\1" #"\3" #"\3" #"\5" #"\1" #"\1" #"\1")]) (tlv 2 b)))))
  (call-with-output-file key (lambda (o) (fprintf o "-----BEGIN RSA PRIVATE KEY-----\n~a\n-----END RSA PRIVATE KEY-----\n" (base64 der))))
  (define refused #rx"RSA keys of 32768 bits are not supported")
  (check-exn refused (lambda () (ssh-server-stop! (ssh-serve #:port 0 #:host-keys (list key) #:password (lambda (u p) #f) #:session void))))
  ;; a client goes on with its next key
  (authorized! (line me)) (define notes '())
  (define cl (ssh-connect "127.0.0.1" #:port port #:user "me" #:identities (list key (path "me")) #:agent #f #:known-hosts '() #:new-host 'once #:on-note (lambda (t) (set! notes (cons t notes)))))
  (check-equal? (length notes) 1) (check-true (ormap (lambda (n) (regexp-match? refused n)) notes)) (ssh-client-close! cl))

(test-case "keys that are written"
  (for ([type '(ed25519 p256 p384 p521 mldsa44-ed25519 mldsa87-p384)] #:when #t [pass '(#f #"word")])
    (define k (generate-private-key c type "a comment"))
    (define bs (encode-openssh-private-key c k pass #:rounds 2))
    (check-equal? (openssh-key-encrypted? bs) (and pass #t))
    (let ([k2 (parse-openssh-private-key c bs pass)]) (for ([field (list ssh-private-public ssh-private-key ssh-private-comment)]) (check-equal? (field k2) (field k))))
    (when pass (check-exn exn:fail:ssh:passphrase? (lambda () (parse-openssh-private-key c bs #"other")))))
  (define sk (ssh-private (parse-public-blob (ssh-public-blob me)) #f #f ""))
  (check-equal? (file-or-directory-permissions (path "me") 'bits) (if unix? #o600 (file-or-directory-permissions (path "me") 'bits)))
  (check-exn exn:fail? (lambda () (ssh-generate-key (path "me")))))

(test-case "authorized_keys: addresses"
  (for ([t '(("10.0.0.0/8" "10.1.2.3" #t) ("10.0.0.0/8" "11.1.2.3" #f) ("10.1.*" "10.1.9.9" #t) ("10.0.0.0/8,!10.1.2.3" "10.1.2.3" #f) ("*,!10.1.2.0/24" "10.2.2.3" #t)
             ("::1" "::1" #t) ("::1" "0:0:0:0:0:0:0:1" #t) ("fe80::/10" "fe80::1%en0" #t) ("2001:db8::/32" "2001:db9::1" #f) ("127.0.0.1" "::ffff:127.0.0.1" #t)
             ("host.example" "10.0.0.1" #f) ("*,!host.example" "10.0.0.1" #f) ("10.0.0.0/33" "10.0.0.0" #f) ("" "10.0.0.1" #f) ("0.0.0.0/0" "::1" #f) ("300.1.1.1" "44.1.1.1" #f))])
    (check-equal? (address-match? (car t) (cadr t)) (caddr t) (format "~a" t))))
(test-case "authorized_keys: options"
  (define (auth options #:address [a "10.0.0.1"])
    (authorize-key c (parse-authorized-keys (string->bytes/utf-8 (string-append options " " (line me)))) "me" me #:address a #:now 1700000000 #:local-time "20231114231320" #:utc-time "20231114221320"))
  (define (flags a) (and a (list (authorization-pty? a) (authorization-agent? a) (authorization-x11? a) (authorization-forward? a))))
  (check-equal? (flags (auth "restrict")) '(#f #f #f #f)) (check-equal? (flags (auth "restrict,pty,Port-Forwarding")) '(#t #f #f #t))
  (check-equal? (flags (auth "no-pty,no-X11-forwarding")) '(#f #t #f #t))
  (check-equal? (authorization-command (auth "command=\"echo \\\"hi\\\"\"")) #"echo \"hi\"")
  (check-false (auth "unknown-option")) (check-false (auth "command")) (check-false (auth "from=\"11.0.0.0/8\"")) (check-false (auth "from=\"10.0.0.0/8\"" #:address #f))
  (check-not-false (auth "from=\"10.0.0.0/8\""))
  (check-not-false (auth "expiry-time=\"20231114223000Z\"")) (check-false (auth "expiry-time=\"20231114220000Z\"")) (check-false (auth "expiry-time=\"20231114\"")) (check-not-false (auth "expiry-time=\"20231115\""))
  (check-equal? (authorization-permit-open (auth "permitopen=\"a:1\",permitopen=\"[::1]:*\"")) '(("::1" . "*") ("a" . 1)))
  (check-false (auth "cert-authority") "a CA's own key does not let anyone in"))

(authorized! (line me) (line locked))
(test-case "the host's key"
  (check-exn exn:fail:ssh:host-key? (lambda () (connect #:new 'refuse)))
  (define seen #f)
  (ssh-client-close! (connect #:new (lambda (h p pub fp) (set! seen fp) 'once)))
  (check-equal? seen (ssh-fingerprint host-public)) (check-false (file-exists? kh))
  (ssh-client-close! (connect)) (check-true (file-exists? kh))
  (ssh-client-close! (connect #:new 'refuse))
  (define wrong (path "wrong")) (call-with-output-file wrong (lambda (o) (fprintf o "[127.0.0.1]:~a ~a\n" port (line other))))
  (define e (with-handlers ([exn:fail:ssh:host-key? values]) (connect #:kh wrong)))
  (check-equal? (exn:fail:ssh:host-key-reason e) 'changed))
(test-case "ways to log in"
  (check-exn exn:fail:ssh:auth? (lambda () (connect #:keys '("other"))))
  (check-exn exn:fail:ssh:auth? (lambda () (connect #:user "nobody")))
  (define asked '())
  (define (ask p) (set! asked (cons p asked)) "secret")
  (ssh-client-close! (connect #:keys '("me" "locked") #:pass ask)) (check-equal? asked '() "no passphrase is asked for in vain")
  (ssh-client-close! (connect #:keys '("locked") #:pass ask)) (check-equal? (length asked) 1)
  (check-exn exn:fail:ssh:auth? (lambda () (connect #:keys '("locked") #:pass "wrong")))
  (ssh-client-close! (connect #:user "pw" #:keys '() #:password "right"))
  (check-exn exn:fail:ssh:auth? (lambda () (connect #:user "pw" #:keys '() #:password "wrong"))))

(test-case "what a connection says about itself"
  ;; every level of this connection, for an application that judges it: the agreed names, what each side
  ;; offered, the host key, the session id, the extensions, who logged in and how, and the traffic so far
  (define cl (connect))
  (void (call-with-values (lambda () (ssh-run cl "true")) list))
  (define d (ssh-client-details cl))
  (check-equal? (ssh-details-peer d) (cons "127.0.0.1" port))
  (check-equal? (ssh-details-own-version d) #"SSH-2.0-Racket_net_ssh")
  (check-equal? (ssh-details-peer-version d) #"SSH-2.0-Racket_net_ssh")
  (define a (ssh-details-algorithms d))
  (check-equal? (algorithms-kex a) (car kex-names))
  (check-equal? (algorithms-host-key a) "ssh-ed25519")
  (check-equal? (ssh-details-host-key-algorithm d) "ssh-ed25519")
  (for ([f (list algorithms-cipher-c2s algorithms-cipher-s2c)]) (check-equal? (f a) (car cipher-names)))
  (for ([f (list algorithms-compression-c2s algorithms-compression-s2c)]) (check-equal? (f a) "none"))
  (check-equal? (ssh-fingerprint (ssh-details-host-key d)) (ssh-fingerprint host-public))
  (check-equal? (bytes-length (ssh-details-session-id d)) 32)
  (check-true (ssh-details-strict? d))
  ;; the extension's value is the server's list of signature algorithms, as the protocol sends it:
  ;; every algorithm it accepts, each followed by its certificate form (RFC 8308 3.1)
  (check-equal? (string-split (bytes->string/utf-8 (hash-ref (ssh-details-extensions d) "server-sig-algs")) ",")
                advertised-signature-names)
  (check-equal? (ssh-details-user d) "me")
  (check-equal? (ssh-details-method d) "publickey")
  ;; what the peer offered, not only what was agreed
  (check-equal? (msg:kexinit-kex (ssh-details-peer-offer d)) (append kex-names '("kex-strict-s-v00@openssh.com")))
  (check-equal? (msg:kexinit-cipher-c2s (ssh-details-own-offer d)) cipher-names)
  (check-equal? (msg:kexinit-compression-c2s (ssh-details-own-offer d)) '("none"))
  (check-equal? (transport-config-rekey-bytes (ssh-details-config d)) (expt 2 30))
  (define t (ssh-details-traffic d))
  (for ([f (list ssh-traffic-sent-bytes ssh-traffic-sent-packets ssh-traffic-received-bytes ssh-traffic-received-packets)])
    (check-true (positive? (f t)) "something was sent and received under these keys"))
  (check-true (>= (ssh-traffic-at t) (ssh-traffic-received-keyed-at t)))
  (check-true (>= (ssh-traffic-at t) (ssh-traffic-sent-keyed-at t)))
  ;; the snapshot cannot be written back into the connection
  (check-true (immutable? (ssh-details-session-id d)))
  (check-true (immutable? (ssh-details-peer-version d)))
  (check-true (immutable? (ssh-public-blob (ssh-details-host-key d))))
  ;; the server sees the same connection from its side, with no host key of its own to check
  (define them (for/or ([conn (ssh-server-connections s)]) (and (equal? (ssh-details-user (ssh-connection-details conn)) "me") (ssh-connection-details conn))))
  (check-not-false them)
  (when them
    (check-equal? (ssh-details-method them) "publickey")
    (check-false (ssh-details-host-key them))
    (check-equal? (algorithms-kex (ssh-details-algorithms them)) (car kex-names))
    (check-equal? (ssh-details-session-id them) (ssh-details-session-id d)))
  (ssh-client-close! cl))

(test-case "a key exchange on demand"
  ;; the caller decides when, from the counters, rather than only the configured limits
  (define cl (connect))
  (void (call-with-values (lambda () (ssh-run cl "true")) list))
  (define before (ssh-details-traffic (ssh-client-details cl)))
  (check-true (positive? (ssh-traffic-sent-packets before)))
  (ssh-client-rekey! cl)
  (void (call-with-values (lambda () (ssh-run cl "true")) list))
  (define after (ssh-details-traffic (ssh-client-details cl)))
  (check-true (> (ssh-traffic-received-keyed-at after) (ssh-traffic-received-keyed-at before)) "new keys are in use")
  (check-true (> (ssh-traffic-sent-keyed-at after) (ssh-traffic-sent-keyed-at before)) "both directions")
  (check-true (< (ssh-traffic-sent-packets after) (ssh-traffic-sent-packets before)) "the count starts again")
  ;; and the connection still works, with the offers of the new exchange recorded
  (check-not-false (ssh-details-peer-offer (ssh-client-details cl)))
  (define-values (st out err) (ssh-run cl "echo again"))
  (check-equal? (list st out) '(0 #"again\n"))
  (ssh-client-close! cl))

(test-case "every key exchange, end to end"
  ;; each name on its own, so that a new one is exercised by this file too
  (for ([k kex-names])
    (define cl (ssh-connect "127.0.0.1" #:port port #:user "me" #:identities (list (path "me")) #:agent #f
                            #:known-hosts (list kh) #:new-host 'add
                            #:transport-config (make-transport-config* #:kex (list k))))
    (check-equal? (algorithms-kex (ssh-details-algorithms (ssh-client-details cl))) k)
    (ssh-client-close! cl)))

(test-case "hybrid keys for the host and the user"
  (define keys
    (for/list ([type '(mldsa44-ed25519 mldsa87-p384)] [name '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384")])
      (define file (format "~a" type)) (define pub (ssh-generate-key (path file) #:type type #:passphrase "secret"))
      (check-equal? (ssh-public-type pub) name)
      (list file pub (path (string-append file "-host")) (ssh-generate-key (path (string-append file "-host")) #:type type))))
  (define ak (path "ak-hybrid")) (call-with-output-file ak (lambda (o) (for ([k keys]) (write-string (line (cadr k)) o) (newline o))))
  (define (serve hosts) (ssh-serve #:port 0 #:host-keys hosts #:authorized-keys (lambda (user) ak) #:shell #f))
  (define (host-seen hosts key #:known [known #f])
    (define s (serve hosts)) (define port (cdr (ssh-server-address s))) (define file (path (format "kh-~a" port)))
    (when known (call-with-output-file file #:exists 'truncate (lambda (o) (fprintf o "[127.0.0.1]:~a ~a\n" port (line known)))))
    (define seen #f)
    (ssh-client-close! (connect #:port port #:user "u" #:keys (list key) #:pass "secret" #:kh file #:new (lambda (h p pub fp) (set! seen (ssh-public-type pub)) 'once)))
    (ssh-server-stop! s) seen)
  (for ([k keys]) (check-equal? (host-seen (list (caddr k)) (car k)) (ssh-public-type (cadr k))))
  ;; preferred over the older kinds, but not over a key that is known
  (define all (list* (path "host") (map caddr keys)))
  (check-equal? (host-seen all "mldsa44-ed25519") "ssh-mldsa44-ed25519")
  (check-false (host-seen all "mldsa87-p384" #:known host-public))
  (check-false (host-seen all "mldsa87-p384" #:known (cadddr (cadr keys))))
  (check-exn exn:fail:ssh:auth? (lambda () (host-seen all "me")))
  ;; certificates for both sides, by a CA of each type
  (define (certify! name ca kind principal)
    (define pub (read-public-key-file (path (string-append name ".pub")))) (define blob (ssh-public-blob pub)) (define type (ssh-public-type pub))
    (define body (bytes-append (sstring (string-append type "-cert")) (sstring (make-bytes 32 7)) (subbytes blob (bytes-length (sstring type))) (u64 1) (u32 kind) (sstring "id") (sstring (sstring principal))
                               (u64 0) (u64 4000000000) (sstring #"") (sstring #"") (sstring #"") (sstring (ssh-public-blob (ssh-private-public ca)))))
    (define cert (bytes-append body (sstring (make-signature c (ssh-private-key ca) (ssh-public-type (ssh-private-public ca)) body))))
    (call-with-output-file (path (string-append name "-cert.pub")) #:exists 'truncate (lambda (o) (fprintf o "~a-cert ~a\n" type (base64 cert)))))
  (for ([k keys] [ca-type '(mldsa87-p384 mldsa44-ed25519)])
    (define ca (generate-private-key c ca-type "ca")) (define ca-line (line (ssh-private-public ca)))
    (certify! (car k) ca 1 "u") (certify! (string-append (car k) "-host") ca 2 "127.0.0.1")
    (define ak (path "ak-ca")) (call-with-output-file ak #:exists 'truncate (lambda (o) (fprintf o "cert-authority ~a\n" ca-line)))
    (define known (path "kh-ca")) (call-with-output-file known #:exists 'truncate (lambda (o) (fprintf o "@cert-authority * ~a\n" ca-line)))
    (define s (ssh-serve #:port 0 #:host-keys (list (path "host") (caddr k)) #:authorized-keys (lambda (user) ak) #:shell #f)) (define port (cdr (ssh-server-address s)))
    (ssh-client-close! (connect #:port port #:user "u" #:keys (list (car k)) #:pass "secret" #:kh known #:new 'refuse))
    (check-exn exn:fail:ssh:auth? (lambda () (connect #:port port #:user "v" #:keys (list (car k)) #:pass "secret" #:kh known #:new 'refuse)))
    (ssh-server-stop! s)))
(test-case "the default order"
  (define names (transport-config-host-keys (make-transport-config*)))
  (check-equal? (take names 2) '("ssh-mldsa44-ed25519-cert" "ssh-mldsa87-p384-cert"))
  (check-equal? (filter (lambda (n) (not (regexp-match? #rx"-cert" n))) names) (append '("ssh-mldsa44-ed25519" "ssh-mldsa87-p384") (filter (lambda (n) (not (regexp-match? #rx"-cert|mldsa" n))) names)))
  (when unix?
    ;; a home directory with one key, under each default name for a hybrid key
    (define home (path "home")) (make-directory* (build-path home ".ssh"))
    (for ([type '(mldsa44-ed25519 mldsa87-p384)] [name '("id_mldsa44_ed25519" "id_mldsa87_p384")])
      (define file (path-string (build-path home ".ssh" name))) (define pub (ssh-generate-key file #:type type))
      (define ak (path "ak-home")) (call-with-output-file ak #:exists 'truncate (lambda (o) (write-string (line pub) o)))
      (define s (ssh-serve #:port 0 #:host-keys (list (path "host")) #:authorized-keys (lambda (user) ak) #:shell #f))
      (define code (format "(require net/ssh) (ssh-client-close! (ssh-connect \"127.0.0.1\" #:port ~a #:user \"u\" #:agent #f #:known-hosts (list ~s) #:new-host 'add))" (cdr (ssh-server-address s)) (path "kh-home")))
      (define e (environment-variables-copy (current-environment-variables))) (environment-variables-set! e #"HOME" (string->bytes/utf-8 home))
      (check-true (parameterize ([current-environment-variables e]) (system* (find-exe) "-I" "racket/base" "-e" code)) name)
      (ssh-server-stop! s))))

(when unix?
  (define cl (connect))
  (define (run cmd #:c [cl cl] . more) (define-values (status out err) (ssh-run cl cmd #:input (if (pair? more) (car more) #""))) (list status out err))
  (test-case "commands"
    (check-equal? (run "echo out; echo err >&2; cat; exit 3" #"in\n") '(3 #"out\nin\n" #"err\n"))
    (check-equal? (run "echo $HOME") (list 0 (string->bytes/utf-8 (format "~a\n" dir)) #""))
    (check-equal? (run "kill -TERM $$") (list 143 #"" #""))
    (check-equal? (call-with-values (lambda () (ssh-run cl "kill -TERM $$" #:pty (make-pty-spec))) list) (list (exit-signal "TERM" #f "") #"" #""))
    (define big (make-bytes 3000000 65)) (check-true (equal? (cadr (run "cat" big)) big))
    (define-values (st out err) (ssh-run cl "echo $LC_X $BAD" #:env '(("LC_X" . "yes") ("BAD" . "no")))) (check-equal? out #"yes\n")
    (define p (ssh-client-run cl '(exec "exec sleep 100"))) (ssh-process-signal! p "TERM") (check-equal? (ssh-process-wait p) 143))
  (test-case "a terminal"
    (define-values (st out err) (ssh-run cl "stty size; echo $TERM; tty >/dev/null && echo tty; exit 6" #:pty (make-pty-spec #:term "vt220" #:columns 101 #:rows 31)))
    (check-equal? (list st out) '(6 #"31 101\r\nvt220\r\ntty\r\n"))
    (define p (ssh-client-run cl 'shell #:pty (make-pty-spec #:modes (hasheq 'echo 0))))
    (define o (ssh-process-in p))
    (write-string "PS1=; echo a$((1+1))b\n" o) (flush-output o)
    (check-true (let loop () (define l (read-line (ssh-process-out p))) (and (string? l) (or (regexp-match? #rx"a2b" l) (loop)))))
    (ssh-process-resize! p (make-pty-spec #:columns 60 #:rows 20))
    (write-string "sleep 0.2; stty size\n" o) (flush-output o)
    (check-true (let loop () (define l (read-line (ssh-process-out p))) (and (string? l) (or (regexp-match? #rx"20 60" l) (loop)))))
    (write-bytes #"\4" o) (flush-output o)
    (check-equal? (ssh-process-wait p) 0)
    ;; a program in the background does not keep the session
    (define-values (st2 out2 err2) (ssh-run cl "sleep 3 & echo done" #:pty (make-pty-spec)))
    (check-equal? st2 0) (check-true (regexp-match? #rx#"done" out2)))
  (test-case "files"
    (define f (ssh-open-sftp cl))
    (sftp-put-bytes f #"content" "file") (check-equal? (file->string (path "file")) "content") (check-equal? (sftp-get-bytes f "/file") #"content")
    (sftp-close! f)
    (check-equal? (run "echo still") '(0 #"still\n" #"")))
  (test-case "forwarding"
    (define echo (make-unix-listener (path "echo")))
    (define t (thread (lambda () (let loop () (define s (sync (ssh-listener-accept-evt echo))) (thread (lambda () (copy-port (ssh-stream-in s) (ssh-stream-out s)) ((ssh-stream-close s)))) (loop)))))
    (define (through address) (define s ((ssh-dialer-connect (make-unix-dialer)) address)) (write-bytes #"ping" (ssh-stream-out s)) (close-output-port (ssh-stream-out s)) (begin0 (port->bytes (ssh-stream-in s)) ((ssh-stream-close s))))
    (define l (ssh-forward-local cl (path "local") (path "echo"))) (check-equal? (through (path "local")) #"ping") ((ssh-listener-close l))
    (define r (ssh-forward-remote cl (path "remote") (path "echo"))) (check-equal? (through (path "remote")) #"ping") ((ssh-listener-close r))
    (define hop (connect #:through cl)) (check-equal? (run "echo hop" #:c hop) '(0 #"hop\n" #"")) (ssh-client-close! hop)
    (kill-thread t) ((ssh-listener-close echo)))
  (test-case "the client's X server, for programs on the server"
    ;; a display that answers with the authorization it was given
    (define l (make-unix-listener (path "x:0")))
    (thread (lambda () (define s (sync (ssh-listener-accept-evt l))) (define b (read-bytes 48 (ssh-stream-in s))) (write-bytes (subbytes b 32) (ssh-stream-out s)) ((ssh-stream-close s))))
    (define q (ssh-forward-x11! cl #:display (path "x:0") #:xauthority (path "none")))
    ;; what an X client does, with the cookie from the server's file: python has sockets, sh does not
    (define script "import os,socket,struct\nd=os.environ['DISPLAY'].split(':')[1].split('.')[0]\nb=open(os.environ['XAUTHORITY'],'rb').read()\nc=b[-16:]\ns=socket.create_connection(('127.0.0.1',6000+int(d)))\ns.sendall(b'l\\0'+struct.pack('<HHHHH',11,0,18,16,0)+b'MIT-MAGIC-COOKIE-1\\0\\0'+c)\ns.sendall(b'x'*36)\nprint(len(c),s.recv(100))\n")
    (when (file-exists? "/usr/bin/python3")
      (define-values (st out err) (ssh-run cl "/usr/bin/python3 -I -" #:input script #:requests (list q)))
      ;; without a real cookie the display gets an empty one: 12 bytes, then what follows
      (check-equal? out #"16 b'xxxxxxxxxxxxxxxx'\n" (format "~a" err)))
    ((ssh-listener-close l)))
  (ssh-client-close! cl)
  (test-case "limits in authorized_keys"
    (authorized! (string-append "restrict,command=\"echo forced $SSH_ORIGINAL_COMMAND\",environment=\"E=v\" " (line me)))
    (define cl (connect))
    (check-equal? (run #:c cl "ls") '(0 #"forced ls\n" #""))
    (check-exn exn:fail:ssh:open? (lambda () (ssh-client-run cl 'shell #:pty (make-pty-spec))))
    (check-exn exn:fail:ssh:open? (lambda () (ssh-client-connect-to cl (cons "127.0.0.1" port))))
    (check-exn exn:fail? (lambda () (ssh-open-sftp cl)))
    (ssh-client-close! cl)
    (authorized! (string-append (format "permitopen=\"127.0.0.1:~a\" " port) (line me)))
    (define cl2 (connect))
    ((ssh-stream-close (ssh-client-connect-to cl2 (cons "127.0.0.1" port))))
    (check-exn exn:fail:ssh:open? (lambda () (ssh-client-connect-to cl2 (cons "127.0.0.1" (add1 port)))))
    (ssh-client-close! cl2)))
(when unix?
  (test-case "limits on files that SFTP sessions have open"
    (call-with-output-file (path "some file") void)
    (define s (ssh-serve #:port 0 #:host-keys (list (path "host")) #:password (lambda (u p) #t) #:sftp (lambda (user info) (make-local-fs #:root dir)) #:max-sftp-handles 3 #:max-connection-sftp-handles 5))
    (define (client) (connect #:port (cdr (ssh-server-address s)) #:keys '() #:password "x" #:kh (path "known/hosts2")))
    ;; -> how many it could open
    (define (fill sftp) (let loop ([n 0]) (if (and (< n 10) (with-handlers ([exn:fail:sftp? (lambda (e) #f)]) (sftp-open sftp "/some file" '(read)))) (loop (add1 n)) n)))
    (define c1 (client)) (define c2 (client))
    (define first-session (ssh-open-sftp c1))
    (check-equal? (list (fill first-session) (fill (ssh-open-sftp c1)) (fill (ssh-open-sftp c1))) '(3 2 0))
    (check-equal? (fill (ssh-open-sftp c2)) 3 "another connection has its own")
    (sftp-close! first-session)
    (check-true (let loop ([n 50]) (or (= 3 (fill (ssh-open-sftp c1))) (and (positive? n) (begin (sleep 0.05) (loop (sub1 n)))))))
    (ssh-client-close! c1) (ssh-client-close! c2) (ssh-server-stop! s)
    (check-exn exn:fail:contract? (lambda () (ssh-serve #:port 0 #:host-keys (list (path "host")) #:password (lambda (u p) #t) #:max-sftp-handles 0)))))
(ssh-server-stop! s)
(delete-directory/files dir)
