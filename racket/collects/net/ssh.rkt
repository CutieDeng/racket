#lang racket/base
;; The convenience entry of net/ssh (net/ssh/README.md §1): SSH clients and servers with the default components.
;; It assembles what net/ssh exports and reads the environment variables (HOME, USER, SSH_AUTH_SOCK, DISPLAY,
;; XAUTHORITY, KRB5CCNAME, KRB5_CONFIG); applications that need other components assemble them from the modules under net/ssh.
;;
;;   (define c (ssh-connect "example.com" #:user "me"))
;;   (define-values (status out err) (ssh-run c "uname -a"))
;;   (define s (ssh-open-sftp c))
;;   (sftp-put-bytes s #"hello" "greeting.txt")
;;   (ssh-client-close! c)
;;
;;   (ssh-serve #:port 2222 #:host-keys '("host_ed25519") #:authorized-keys (lambda (user) "authorized_keys")
;;              #:shell "/bin/sh" #:sftp (let ([fs (make-local-fs #:root "/srv/files")]) (lambda (user info) fs)))

(require ffi/unsafe/custodian
         racket/file
         racket/list
         racket/os
         racket/port
         racket/string
         "ssh/agent/component/agent.rkt"
         "ssh/auth/util/client.rkt"
         "ssh/auth/util/server.rkt"
         "ssh/crypto/component/rktcrypto.rkt"
         "ssh/crypto/util/interface.rkt"
         "ssh/fido/component/authenticator.rkt"
         "ssh/fido/component/hid.rkt"
         "ssh/fido/util/interface.rkt"
         "ssh/gss/component/krb5.rkt"
         "ssh/gss/util/store.rkt"
         "ssh/key/component/file.rkt"
         "ssh/key/util/authorize.rkt"
         "ssh/key/util/known-hosts.rkt"
         "ssh/key/util/private.rkt"
         "ssh/key/util/public.rkt"
         "ssh/key/util/signer.rkt"
         "ssh/program/component/pipes.rkt"
         "ssh/program/util/interface.rkt"
         "ssh/session/component/client.rkt"
         "ssh/session/component/connection.rkt"
         "ssh/session/component/program.rkt"
         "ssh/session/component/relay.rkt"
         "ssh/session/component/server.rkt"
         "ssh/session/util/config.rkt"
         "ssh/session/util/details.rkt"
         "ssh/session/util/error.rkt"
         "ssh/sftp/component/client.rkt"
         "ssh/sftp/component/local.rkt"
         "ssh/sftp/component/server.rkt"
         "ssh/sftp/util/codec.rkt"
         "ssh/sftp/util/interface.rkt"
         "ssh/sock/component/tcp.rkt"
         "ssh/sock/component/unix.rkt"
         "ssh/sock/util/interface.rkt"
         "ssh/term/component/tty.rkt"
         "ssh/term/util/modes.rkt"
         (only-in "ssh/wire/util/message.rkt" msg:kexinit msg:kexinit? msg:kexinit-cookie msg:kexinit-kex msg:kexinit-host-key msg:kexinit-cipher-c2s msg:kexinit-cipher-s2c msg:kexinit-mac-c2s msg:kexinit-mac-s2c msg:kexinit-compression-c2s msg:kexinit-compression-s2c msg:kexinit-language-c2s msg:kexinit-language-s2c msg:kexinit-guess-follows? msg:kexinit-reserved)
         "ssh/transport/util/config.rkt"
         "ssh/transport/util/transport.rkt"
         "ssh/wire/util/error.rkt"
         "ssh/x11/component/x11.rkt"
         "ssh/x11/util/x11.rkt")

(provide ;; client
         ssh-connect
         ssh-client? ssh-client-close!
         ssh-client-details ssh-client-rekey!
         ssh-run ssh-shell
         ssh-client-run
         ssh-process? ssh-process-in ssh-process-out ssh-process-err ssh-process-wait ssh-process-done-evt ssh-process-signal! ssh-process-resize!
         (struct-out exit-signal)
         ;; forwarding
         ssh-forward-local ssh-forward-remote
         ssh-client-connect-to ssh-client-listen
         ssh-forward-agent! ssh-forward-x11!
         (struct-out ssh-listener) (struct-out ssh-stream)
         ;; files
         ssh-open-sftp
         sftp? sftp-close! sftp-extensions
         sftp-open sftp-file? sftp-file-close! sftp-read sftp-write sftp-file-stat sftp-file-sync!
         sftp-stat sftp-lstat sftp-set-stat! sftp-realpath sftp-list sftp-readlink sftp-statvfs
         sftp-make-directory sftp-remove-directory sftp-delete sftp-rename sftp-make-link
         sftp-download sftp-upload sftp-get-bytes sftp-put-bytes
         (struct-out attrs) no-attrs attrs-type
         (struct-out exn:fail:sftp)
         ;; server
         ssh-serve
         ssh-server? ssh-server-stop! ssh-server-address ssh-server-connections
         (rename-out [connection? ssh-connection?] [connection-details ssh-connection-details]
                     [connection-rekey! ssh-connection-rekey!] [connection-close! ssh-connection-close!])
         ssh-session? ssh-session-user ssh-session-info ssh-session-details ssh-session-rekey! ssh-session-command ssh-session-env ssh-session-pty
         ssh-session-in ssh-session-out ssh-session-err ssh-session-peer ssh-session-closed-evt
         set-ssh-session-on-signal! set-ssh-session-on-resize!
         (struct-out exit-status-signal)
         make-local-fs (struct-out sftp-fs) (struct-out sftp-fs-file)
         (struct-out authorization)
         ;; keys
         ssh-generate-key
         ssh-generate-security-key ssh-resident-keys security-key-devices fido-device-name
         ssh-fingerprint
         read-public-key-file
         (struct-out key-credential) (struct-out password-credential) (struct-out interactive-credential) (struct-out gss-credential)
         ;; what a connection is made of, for an application that judges it itself
         (struct-out ssh-details) (struct-out ssh-traffic)
         ;; read-only: a configuration is built by make-transport-config, which checks the names
         (except-out (struct-out algorithms) algorithms struct:algorithms)
         (except-out (struct-out transport-config) transport-config struct:transport-config)
         ;; the KEXINIT both sides sent, as net/ssh/wire/util/message defines it
         msg:kexinit? msg:kexinit-cookie msg:kexinit-kex msg:kexinit-host-key msg:kexinit-cipher-c2s msg:kexinit-cipher-s2c msg:kexinit-mac-c2s msg:kexinit-mac-s2c msg:kexinit-compression-c2s msg:kexinit-compression-s2c msg:kexinit-language-c2s msg:kexinit-language-s2c msg:kexinit-guess-follows? msg:kexinit-reserved
         ssh-public? ssh-public-type ssh-public-blob ssh-public-key ssh-public-application ssh-public-cert
         ssh-cert? ssh-cert-serial ssh-cert-kind ssh-cert-id ssh-cert-principals ssh-cert-after ssh-cert-before
         ssh-cert-critical ssh-cert-extensions ssh-cert-ca ssh-cert-signed ssh-cert-signature
         ;; terminals, configuration
         (struct-out pty-spec) make-pty-spec
         make-transport-config make-session-config
         ;; errors
         (struct-out exn:fail:ssh)
         (struct-out exn:fail:ssh:closed) (struct-out exn:fail:ssh:auth) (struct-out exn:fail:ssh:open)
         (struct-out exn:fail:ssh:passphrase)
         (struct-out exn:fail:ssh:host-key)
         (struct-out exn:fail:fido))

;; the server's key is not to be trusted. reason: 'unknown, 'changed, 'revoked or 'bad-certificate;
;; public: ssh-public; fingerprint: string
(struct exn:fail:ssh:host-key exn:fail (reason public fingerprint))

(define crypto-cell #f)
(define (crypto) (or crypto-cell (let ([c (make-rktcrypto-ssh-crypto)]) (set! crypto-cell c) c)))
(define (var name) (let ([v (getenv name)]) (and v (not (equal? v "")) v)))
(define (ssh-directory) (build-path (find-system-path 'home-dir) ".ssh"))
(define (->bytes v) (if (string? v) (string->bytes/utf-8 v) v))
(define (call-or-value v . args) (if (procedure? v) (apply v args) v))

;; ================================ client

;; tried in this order
(define default-key-names '("id_mldsa44_ed25519" "id_mldsa87_p384" "id_ed25519" "id_ecdsa" "id_rsa" "id_ed25519_sk" "id_ecdsa_sk"))
(define (default-identities) (filter file-exists? (for/list ([n default-key-names]) (build-path (ssh-directory) n))))
(define (default-known-hosts) (list (build-path (ssh-directory) "known_hosts") (string->path "/etc/ssh/ssh_known_hosts")))

;; Connects and logs in -> ssh-client.
;; identities: private key files. A certificate next to one (<file>-cert.pub) is used with it
;; passphrase: string, or path -> string or #f, for encrypted key files
;; pin, on-touch: for keys in security keys: device-name -> string or #f; -> void, called when the user is to touch one
;; agent: #t for the agent at SSH_AUTH_SOCK if there is one, a socket's path, or #f
;; kerberos: #t to log in with the ticket cache of kinit (a file; KRB5CCNAME), a string to ask for a ticket for that
;;   host name instead of host, or #f. The KDCs are those in krb5.conf (KRB5_CONFIG); DNS is not asked for them, and
;;   host must be the full name that the server's keytab has
;; password: string, or attempt-number -> string or #f; interactive: as in interactive-credential, or #f
;; credentials: more, tried first
;; known-hosts: files; new hosts are added to the first when new-host says so
;; new-host: what to do about a host that is not in them: 'refuse, 'add, or a procedure
;;   host port public fingerprint -> 'refuse, 'add or 'once. A host with another key than known is always refused
;; through: an ssh-client to connect from (a jump host), or #f
;; timeout: seconds for the TCP connection
(define (ssh-connect host #:port [port 22] #:user [user (or (var "USER") (var "LOGNAME") (raise-arguments-error 'ssh-connect "no user name given, and USER is not set"))]
                     #:identities [identities (default-identities)] #:passphrase [passphrase #f] #:agent [agent #t]
                     #:pin [pin (lambda (device) #f)] #:on-touch [on-touch void]
                     #:kerberos [kerberos #f] #:password [password #f] #:interactive [interactive #f] #:credentials [credentials '()]
                     #:known-hosts [known-hosts (default-known-hosts)] #:new-host [new-host 'refuse]
                     #:through [through #f] #:timeout [timeout 30]
                     #:transport-config [transport-config #f] #:config [config (make-session-config)]
                     #:on-banner [on-banner void] #:on-note [on-note void])
  (define c (crypto))
  (define entries (read-known-hosts-files known-hosts))
  (define base (or transport-config (make-transport-config)))
  ;; ask for a key that is known already, unless the caller chose
  (define tc (if transport-config base (make-transport-config #:host-keys (known-host-algorithms c entries host port (transport-config-host-keys base)))))
  (define agent-path (cond [(eq? agent #t) (and unix-sockets? (var "SSH_AUTH_SOCK"))] [else agent]))
  (define refused-pins (make-hash))
  (define all-credentials
    (append credentials
            (if kerberos (kerberos-credentials c (if (string? kerberos) kerberos host) on-note) '())
            (if agent-path
                (map key-credential
                     (with-handlers ([exn:fail? (lambda (e) (on-note (exn-message e)) '())]) (agent-signers (lambda () ((ssh-dialer-connect (make-unix-dialer)) agent-path)))))
                '())
            (for*/list ([f identities]
                        [s (in-value (with-handlers ([exn:fail? (lambda (e) (on-note (exn-message e)) #f)])
                                       (key-file-signer c f (lambda () (let ([p (call-or-value passphrase f)]) (and p (->bytes p))))
                                                        #:device (lambda (key cert) (security-key-signer c key security-key-devices #:pin pin #:on-touch on-touch #:certificate cert #:refused-pins refused-pins)))))]
                        #:when s)
              (key-credential s))
            (if interactive (list (if (interactive-credential? interactive) interactive (interactive-credential interactive 3))) '())
            (cond [(not password) '()]
                  [(procedure? password) (list (password-credential password #f 3))]
                  [else (list (password-credential (lambda (n) password) #f 1))])))
  (define stream
    (if through (ssh-client-connect-to through (cons host port)) ((ssh-dialer-connect (make-tcp-dialer #:timeout timeout)) (cons host port))))
  (ssh-client-start stream #:crypto c #:transport-config tc #:user user #:credentials all-credentials #:config config
                    #:on-banner on-banner #:on-note on-note
                    #:check-host-key (lambda (public algorithm) (judge-host c entries (and (pair? known-hosts) (car known-hosts)) host port public new-host))))

(define (kerberos-config)
  (read-krb5-config (let ([v (var "KRB5_CONFIG")]) (if v (string-split v ":") '("/etc/krb5.conf")))))
(define (kerberos-credentials c host on-note)
  (define cache (ccache-path (var "KRB5CCNAME")))
  (cond [cache (list (gss-credential (make-krb5-mech c #:ccache cache #:config (kerberos-config) #:dialer (make-tcp-dialer #:timeout 10)) host))]
        [else (on-note "Kerberos: only credential caches in files are supported") '()]))

(define (judge-host c entries file host port public new-host)
  (define v (check-host-key c entries host port public (current-seconds)))
  (define status (host-verdict-status v))
  (define fingerprint (public-fingerprint c public))
  (define (refuse)
    (raise (exn:fail:ssh:host-key (format "ssh-connect: ~a\n  host: ~a\n  port: ~a\n  key: ~a ~a" (host-verdict-reason v) host port (ssh-public-type public) fingerprint)
                                  (current-continuation-marks) status public fingerprint)))
  (cond
    [(eq? status 'trusted) #t]
    [(not (eq? status 'unknown)) (refuse)]
    [else
     (define plain (if (ssh-public-cert public) (crypto-key->public (ssh-public-key public)) public))
     (case (if (procedure? new-host) (new-host host port plain fingerprint) new-host)
       [(add) (unless file (raise-arguments-error 'ssh-connect "no known-hosts file to add the host to" "host" host)) (add-known-host! c file host port plain) #t]
       [(once) #t]
       [else (refuse)])]))

;; Runs a command to its end -> (values status output error-output), both bytes; status as from ssh-process-wait
;; input: bytes, a string or an input port; requests: for forwarding, what ssh-forward-agent! and ssh-forward-x11! return
(define (ssh-run client command #:input [input #""] #:env [env '()] #:pty [pty #f] #:requests [requests '()])
  (define p (ssh-client-run client (list 'exec command) #:env env #:pty pty #:requests requests))
  (define in (cond [(input-port? input) input] [else (open-input-bytes (->bytes input))]))
  (define broken #f)                    ; what reading the input raised
  (define feeder
    (thread (lambda ()
              (with-handlers ([exn:fail? void])
                (copy-to (ssh-process-in p) in (lambda (e) (set! broken e) (channel-close! (ssh-process-channel p) #:now? #t))))
              (close-output-port (ssh-process-in p)))))
  (define err (open-output-bytes))
  (define reader (thread (lambda () (with-handlers ([exn:fail? void]) (copy-port (ssh-process-err p) err)))))
  (define done? #f)
  (dynamic-wind
   void
   (lambda ()
     (define out (port->bytes (ssh-process-out p)))
     (sync reader)
     (define status (ssh-process-wait p))
     (when broken (raise broken))
     (set! done? #t)
     (values status out (get-output-bytes err)))
   (lambda () (kill-thread feeder) (kill-thread reader) (unless done? (channel-close! (ssh-process-channel p) #:now? #t)))))

;; copies what comes to its end, each part at once. on-read-error: exn -> any, instead of raising what reading raises
(define (copy-to out in [on-read-error raise])
  (define buf (make-bytes 65536))
  (let loop ()
    (define n (with-handlers ([exn:fail? (lambda (e) (on-read-error e) eof)]) (read-bytes-avail! buf in)))
    (unless (eof-object? n) (write-bytes buf out 0 n) (flush-output out) (loop))))

;; An interactive session on this program's terminal (or, without one, with its standard ports) -> status.
;; command: string, or #f for the login shell
(define (ssh-shell client [command #f] #:in [in (current-input-port)] #:out [out (current-output-port)] #:err [err (current-error-port)] #:env [env '()]
                   #:requests [requests '()])
  (define spec (and terminals? (terminal-port? in) (terminal-spec in (or (var "TERM") "dumb"))))
  (define p (ssh-client-run client (if command (list 'exec command) 'shell) #:pty spec #:env env #:requests requests))
  (define done? #f)
  (define broken #f)                    ; what writing the output raised
  (define (session)
    (define cust (make-custodian))
    (dynamic-wind
     void
     (lambda ()
       (define-values (o e)
         (parameterize ([current-custodian cust])
           (define (copy from to)
             (thread (lambda ()
                       (with-handlers ([exn:fail? (lambda (e) (set! broken e) (channel-close! (ssh-process-channel p) #:now? #t))])
                         (copy-to to from)))))
           (when spec (terminal-size-changes in spec (lambda (s) (ssh-process-resize! p s))))
           (thread (lambda ()
                     (with-handlers ([exn:fail? void]) (copy-to (ssh-process-in p) in))
                     (close-output-port (ssh-process-in p))))
           (values (copy (ssh-process-out p) out) (copy (ssh-process-err p) err))))
       (sync o) (sync e)
       (when broken (raise broken))
       (begin0 (ssh-process-wait p) (set! done? #t)))
     (lambda () (custodian-shutdown-all cust) (unless done? (channel-close! (ssh-process-channel p) #:now? #t)))))
  (if spec (call-with-raw-terminal in session) (session)))

;; Both of the following answer channels that the server opens from then on, and return a request to give to the
;; #:requests of a session, which makes the server offer the forwarding there.
;;
;; The agent at the socket. The server's administrator can use the keys in it as long as the connection lasts.
(define (ssh-forward-agent! client [path (var "SSH_AUTH_SOCK")])
  (unless path (raise-arguments-error 'ssh-forward-agent! "no agent: SSH_AUTH_SOCK is not set"))
  (forward-channels! client "auth-agent@openssh.com" (lambda (s) (relay-streams s ((ssh-dialer-connect (make-unix-dialer)) path))))
  (cons "auth-agent-req@openssh.com" #""))
;; The X display. The server's administrator can then do on it what any X client can, such as reading the keyboard.
(define (ssh-forward-x11! client #:display [display (var "DISPLAY")]
                          #:xauthority [xauthority (or (var "XAUTHORITY") (build-path (find-system-path 'home-dir) ".Xauthority"))])
  (define d (or (and display (parse-display display)) (raise-arguments-error 'ssh-forward-x11! "no usable display" "display" display)))
  (define cookie (and (file-exists? xauthority) (xauthority-cookie (file->bytes xauthority) d (gethostname))))
  (define dialer (ssh-dialer connect-to))
  (define-values (request serve) (make-x11-forward (crypto) d cookie dialer relay-streams))
  (forward-channels! client "x11" serve)
  (cons "x11-req" request))
(define (forward-channels! client type serve)
  (ssh-client-set-handler! client type (lambda (data) (accept-channel (lambda (ch name data) #f) (lambda (ch) (serve (channel->stream ch))) #"" #f))))

;; address: (cons host port), port 0 for any free one, or the path of a Unix socket
(define (listen-at address) (if (pair? address) (make-tcp-listener (cdr address) #:host (car address)) (make-unix-listener address)))
(define (connect-to address) ((ssh-dialer-connect (if (pair? address) (make-tcp-dialer #:timeout 30) (make-unix-dialer))) address))
;; linger: seconds without progress after which data for a slow reader is given up when the other side is closed altogether
;; connections to `local` here go to `remote` as seen from the server -> ssh-listener; its close ends it
(define (ssh-forward-local client local remote #:log [log void] #:linger [linger 10])
  (define l (listen-at local))
  (start-relay-listener l (lambda (s) (ssh-client-connect-to client remote)) log #:linger linger #:places (connection-forward-places (ssh-client-connection client)))
  l)
;; connections to `remote` on the server go to `local` as seen from here -> ssh-listener
(define (ssh-forward-remote client remote local #:log [log void] #:linger [linger 10])
  (define l (ssh-client-listen client remote))
  (start-relay-listener l (lambda (s) (connect-to local)) log #:linger linger)
  l)

(define (ssh-open-sftp client)
  (define p (ssh-client-run client '(subsystem "sftp")))
  ;; what the server says there would block it
  (thread (lambda () (with-handlers ([exn:fail? void]) (copy-port (ssh-process-err p) (open-output-nowhere)))))
  (define s (channel->stream (ssh-process-channel p)))
  (with-handlers ([(lambda (e) #t) (lambda (e) ((ssh-stream-abandon s)) (raise e))]) (sftp-start s)))

;; ================================ keys

;; type: 'ed25519, 'p256, 'p384, 'p521, 'mldsa44-ed25519 or 'mldsa87-p384. Writes path (encrypted if there is a passphrase) and path.pub -> ssh-public
(define (ssh-generate-key path #:type [type 'ed25519] #:passphrase [passphrase #f] #:comment [comment ""])
  (define k (generate-private-key (crypto) type comment))
  (write-key-files! (crypto) k path (and passphrase (->bytes passphrase)))
  (ssh-private-public k))
;; The same with the private half in a security key: the file is useless without the device.
;; device: from security-key-devices; type: 'ed25519, 'p256 or 'p384; the rest as for make-security-key -> ssh-public
(define (ssh-generate-security-key path device #:type [type 'ed25519] #:passphrase [passphrase #f] #:comment [comment ""] #:application [application "ssh:"]
                                   #:user [user "ssh"] #:resident? [resident? #f] #:touch? [touch? #t] #:verify? [verify? #f]
                                   #:pin [pin (lambda (device) #f)] #:on-touch [on-touch void])
  ;; before the device keeps something that no file is made for
  (check-key-files path)
  (define k (make-security-key (crypto) device #:type type #:application application #:user user #:resident? resident? #:touch? touch? #:verify? verify?
                               #:pin pin #:on-touch on-touch #:comment comment))
  (write-key-files! (crypto) k path (and passphrase (->bytes passphrase)))
  (ssh-private-public k))
;; writes the keys that the device keeps to files made by path-for: ssh-public application -> path or #f -> list of ssh-public
(define (ssh-resident-keys device path-for #:pin pin #:passphrase [passphrase #f])
  (for*/list ([k (resident-keys (crypto) device #:pin pin)]
              [path (in-value (path-for (ssh-private-public k) (ssh-public-application (ssh-private-public k))))]
              #:when path)
    (write-key-files! (crypto) k path (and passphrase (->bytes passphrase)))
    (ssh-private-public k)))
(define (ssh-fingerprint public) (public-fingerprint (crypto) public))

;; ================================ server

(define (peer-address stream) (and (pair? (ssh-stream-peer stream)) (car (ssh-stream-peer stream))))
(define (stamp seconds local?)
  (define d (seconds->date seconds local?))
  (define (two n) (~r2 n 2))
  (string-append (~r2 (date-year d) 4) (two (date-month d)) (two (date-day d)) (two (date-hour d)) (two (date-minute d)) (two (date-second d))))
(define (~r2 n width) (let ([s (number->string n)]) (string-append (make-string (max 0 (- width (string-length s))) #\0) s)))

;; Starts a server -> ssh-server. Everything runs as the user of this process; `user` is only the name that the
;; client gave.
;; host: address to listen at, #f for all
;; host-keys: private key files, not encrypted
;; authorized-keys: user -> path, list of authorized-key, or #f. Limits in the file (command=, restrict, from=, …) are
;;   honored. The session's info is then an authorization
;; keytab: path, to let clients in with Kerberos tickets for one of its "host" principals. principal-allowed: user
;;   principal (a string; names that are not UTF-8 are refused) -> #f, or a value that becomes the info. Without it, user@REALM may log in as user, for the default realm
;;   in krb5.conf
;; password: user password -> #f, or a value that becomes the info; interactive: as in make-auth-policy
;; policy: an auth-policy instead of these four
;; session: ssh-session -> exit status, for everything but the "sftp" subsystem when sftp is given
;; shell: instead of session: path of a shell to run commands and interactive sessions with
;; environment: for the shell: list of (cons name value), or ssh-session -> that
;; sftp: user info -> sftp-fs or #f
;; connect: user info address -> ssh-stream or #f; listen: … -> ssh-listener or #f; #t for any address
;; agent?, x11?: whether clients may forward these to programs under `shell`
;; max-sftp-handles: files and directories that one SFTP session may have open; max-connection-sftp-handles: all those of
;;   one connection together
;; terminal-linger: seconds without output after which a session with a terminal ends when its program has ended, but others
;;   in the background keep the terminal
(define (ssh-serve #:port [port 22] #:host [host "127.0.0.1"] #:listener [listener #f] #:host-keys host-keys
                   #:authorized-keys [authorized-keys #f] #:keytab [keytab #f] #:principal-allowed [principal-allowed #f]
                   #:password [password #f] #:interactive [interactive #f] #:policy [policy #f]
                   #:session [session #f] #:shell [shell #f] #:environment [environment (default-environment)] #:sftp [sftp #f]
                   #:accept-env [accept-env (lambda (name) (or (equal? name "LANG") (string-prefix? name "LC_")))]
                   #:connect [connect #f] #:listen [listen #f] #:agent? [agent? #f] #:x11? [x11? #f]
                   #:transport-config [transport-config (make-transport-config)] #:config [config (make-session-config)]
                   #:max-connections [max-connections 1000] #:max-unauthenticated [max-unauthenticated 50]
                   #:max-sftp-handles [max-sftp-handles 256] #:max-connection-sftp-handles [max-connection-sftp-handles 512]
                   #:terminal-linger [terminal-linger 0.2]
                   #:on-note [on-note void] #:on-error [on-error void])
  (define who 'ssh-serve)
  (when (and session shell) (raise-arguments-error who "give #:session or #:shell, not both"))
  (for ([v (list max-sftp-handles max-connection-sftp-handles)])
    (unless (exact-positive-integer? v) (raise-argument-error who "exact-positive-integer?" v)))
  (unless (and (real? terminal-linger) (>= terminal-linger 0)) (raise-argument-error who "nonnegative real" terminal-linger))
  (define c (crypto))
  (define identities
    (append* (for/list ([f host-keys])
               (for/list ([s (let ([plain (read-key-signer c f)] [cert (read-key-signer c f #:certificate? #t)])
                               (if (ssh-public-cert (ssh-signer-public cert)) (list plain cert) (list plain)))])
                 (host-identity (ssh-signer-public s) (ssh-signer-sign s))))))
  (when (null? identities) (raise-arguments-error who "no host keys"))
  ;; one for all connections: it remembers the requests that it has seen
  (define mech (and keytab (make-krb5-mech c #:keytab keytab)))
  (define gss-allow (and keytab (or principal-allowed (let ([realm (krb5-config-default-realm (kerberos-config))])
                                                        (unless realm (raise-arguments-error who "krb5.conf has no default realm; give #:principal-allowed"))
                                                        (own-principal realm)))))
  (define (policy-for stream)
    (or policy
        (make-auth-policy
         #:password password #:interactive interactive #:gss mech #:gss-allow gss-allow
         #:key (and authorized-keys
                    (lambda (user public)
                      (define l (authorized-keys user))
                      (define entries (cond [(not l) '()] [(list? l) l] [(file-exists? l) (parse-authorized-keys (file->bytes l))] [else '()]))
                      (define now (current-seconds))
                      (define a (authorize-key c entries user public #:address (peer-address stream) #:now now #:local-time (stamp now #t) #:utc-time (stamp now #f)))
                      (and a (key-permission a (authorization-touch? a) (authorization-verified? a) #f)))))))
  (unless (or policy authorized-keys keytab password interactive) (raise-arguments-error who "no way to log in: give #:authorized-keys, #:keytab, #:password, #:interactive or #:policy"))
  (define (allows? field) (lambda (user info) (andmap field (authorizations info))))
  (define (target-allowed? info permits address)
    (for/and ([a (authorizations info)])
      (and (authorization-forward? a)
           (let ([l (permits a)])
             (or (not l) (and (pair? address)
                              (for/or ([t l]) (and (or (equal? "*" (car t)) (string-ci=? (car t) (car address))) (or (equal? "*" (cdr t)) (eqv? (cdr t) (cdr address)))))))))))
  (define (run-program s extra-env)
    ((make-program-session #:spawn (lambda (pty path arguments env)
                                     (if pty
                                         (spawn-in-pty pty path (cons (path->bytes (let-values ([(b n d) (split-path path)]) n)) arguments) env)
                                         (spawn-with-pipes path arguments env)))
                           #:shell shell #:os (system-type 'os*) #:terminal-linger terminal-linger
                           #:environment (lambda (s) (append (for/list ([e (call-or-value environment s)]) (cons (->bytes (car e)) (->bytes (cdr e)))) (authorized-environment s) extra-env))
                           #:command (lambda (s) (forced-command (ssh-session-info s))))
     s))
  (define ((serve-session sftp-places) s)
    (define info (ssh-session-info s))
    ;; a forced command also takes the place of sftp
    (define fs (and sftp (equal? (ssh-session-command s) '(subsystem "sftp")) (not (forced-command info))
                    (sftp (ssh-session-user s) info)))
    (cond [fs (sftp-serve (ssh-session-in s) (ssh-session-out s) fs #:max-handles (min max-sftp-handles max-connection-sftp-handles) #:places sftp-places #:on-error on-error) 0]
          [session (session s)]
          [shell (with-session-listeners s run-program on-note)]
          [else (write-string "only sftp here\n" (ssh-session-err s)) 1]))
  ;; for one connection
  (define (make-services)
    (make-ssh-services
     #:session (and (or session shell sftp) (serve-session (make-semaphore max-connection-sftp-handles)))
     #:accept-env accept-env
     #:pty? (and (or session (and shell terminals?)) (allows? authorization-pty?))
     #:agent? (and agent? (allows? authorization-agent?)) #:x11? (and x11? (allows? authorization-x11?))
     #:connect (and connect (lambda (user info address)
                              (and (target-allowed? info authorization-permit-open address) (if (eq? connect #t) (connect-to address) (connect user info address)))))
     #:listen (and listen (lambda (user info address)
                            (and (target-allowed? info authorization-permit-listen address) (if (eq? listen #t) (listen-at address) (listen user info address)))))))
  (ssh-server-start (or listener (make-tcp-listener port #:host host))
                    (lambda (stream)
                      (ssh-serve-stream stream #:crypto c #:transport-config transport-config #:identities identities #:policy (policy-for stream)
                                        #:services (make-services) #:config config #:on-note on-note))
                    #:max-connections max-connections #:max-unauthenticated max-unauthenticated #:on-error on-error))

;; names with the separators of principals would match those of other principals
(define ((own-principal realm) user principal)
  (and (not (regexp-match? #rx"[/@\\]" user)) (string=? principal (string-append user "@" realm)) principal))

(define (default-environment)
  (for*/list ([n '("HOME" "USER" "LOGNAME" "PATH" "SHELL" "TMPDIR" "LANG")] [v (in-value (var n))] #:when v) (cons n v)))
;; the limits in a session's info: one, or after several steps of login those of each
(define (authorizations info)
  (cond [(authorization? info) (list info)]
        [(list? info) (for/list ([x info] #:when (and (pair? x) (authorization? (cdr x)))) (cdr x))]
        [else '()]))
;; -> bytes or #f
(define (forced-command info)
  (define l (remove-duplicates (filter values (map authorization-command (authorizations info)))))
  (when (and (pair? l) (pair? (cdr l))) (error 'ssh-serve "the keys of this login force different commands"))
  (and (pair? l) (car l)))
(define (authorized-environment s)
  (for*/list ([a (authorizations (ssh-session-info s))] [e (authorization-environment a)]) (cons (->bytes (car e)) (->bytes (cdr e)))))

;; sockets for programs that use the client's agent or X server, in a directory that only this user can enter
;; run: ssh-session extra-environment -> exit status
(define FIRST-DISPLAY 10) (define LAST-DISPLAY 999)
(define (with-session-listeners s run on-note)
  (define x11 (ssh-session-x11 s))
  (cond
    [(not (or (ssh-session-agent? s) x11)) (run s '())]
    [else
     (define dir (make-temporary-directory "ssh-~a"))
     ;; the session is killed when the client is gone, so somebody else tidies up
     (define over (make-semaphore 0))
     (define me (current-thread))
     (parameterize ([current-custodian (make-custodian-at-root)])
       (thread (lambda ()
                 (sync over me)
                 (with-handlers ([exn:fail:filesystem? void])
                   (for ([f (directory-list dir #:build? #t)]) (with-handlers ([exn:fail:filesystem? void]) (delete-file f)))
                   (delete-directory dir)))))
     ;; At the end only the listeners are closed. Connections through them end by themselves, or with the client's:
     ;; stopping their threads would leave the channels open, and the client waiting for them.
     (define listeners '())
     (define (relay! l open) (set! listeners (cons l listeners)) (start-relay-listener l open on-note #:places (connection-forward-places (ssh-session-connection s))))
     (dynamic-wind
      void
      (lambda ()
        (file-or-directory-permissions dir #o700)
        (define env
            (append
             (if (ssh-session-agent? s)
                 (let* ([path (path->string (build-path dir "agent"))] [l (make-unix-listener path)])
                   (relay! l (lambda (stream) (ssh-session-open-agent s)))
                   (list (cons #"SSH_AUTH_SOCK" (->bytes path))))
                 '())
             (if x11
                 (let-values ([(l n) (let loop ([n FIRST-DISPLAY])
                                       (when (> n LAST-DISPLAY) (error "no free X11 display"))
                                       (define l (with-handlers ([exn:fail:network? (lambda (e) #f)]) (make-tcp-listener (+ 6000 n) #:host "127.0.0.1" #:reuse? #f)))
                                       (if l (values l n) (loop (add1 n))))])
                   (define auth (path->string (build-path dir "xauthority")))
                   (call-with-output-file auth #:permissions #o600
                     (lambda (o) (write-bytes (xauthority-entry (gethostname) n (hex->bytes (x11-spec-cookie x11))) o)))
                   (relay! l (lambda (stream) (ssh-session-open-x11 s (if (pair? (ssh-stream-peer stream)) (ssh-stream-peer stream) '("127.0.0.1" . 0)))))
                   (list (cons #"DISPLAY" (->bytes (format "localhost:~a.~a" n (x11-spec-screen x11)))) (cons #"XAUTHORITY" (->bytes auth))))
                 '())))
        (run s env))
      (lambda ()
        (for ([l listeners]) ((ssh-listener-close l)))
        (semaphore-post over)))]))
(define (hex->bytes s)
  (if (regexp-match? #px"^([0-9a-fA-F]{2})*$" s) (apply bytes (for/list ([i (in-range 0 (string-length s) 2)]) (string->number (substring s i (+ i 2)) 16))) #""))
