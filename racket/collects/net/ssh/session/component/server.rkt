#lang racket/base
;; The server: connections, sessions, forwarding for clients.
;;
;; Everything runs as the user of this process. There is no change of user and no separation of
;; privileges, so this is for applications that offer something over SSH, not for logging in to the
;; operating system as somebody.

(require "connection.rkt"
         "relay.rkt"
         "../util/config.rkt"
         "../../conn/util/conn.rkt"
         "../../conn/util/mux.rkt"
         "../../sock/util/interface.rkt"
         "../../term/util/modes.rkt"
         "../../wire/util/codec.rkt")

(provide (struct-out ssh-services)
         make-ssh-services
         ssh-serve-stream
         ssh-session?
         ssh-session-user ssh-session-info ssh-session-details ssh-session-rekey! ssh-session-command ssh-session-env ssh-session-pty
         ssh-session-in ssh-session-out ssh-session-err
         ssh-session-peer ssh-session-agent? ssh-session-x11 ssh-session-connection
         set-ssh-session-on-signal! set-ssh-session-on-resize!
         ssh-session-open-agent
         ssh-session-open-x11
         ssh-session-closed-evt
         (struct-out exit-status-signal)
         (struct-out x11-spec)
         ssh-server?
         ssh-server-start
         ssh-server-stop!
         ssh-server-address
         ssh-server-connections)

;; What a server offers. Everything is off unless given.
;; session: ssh-session -> exit status; called in a thread of its own for a shell, a command or a
;;   subsystem. Result: an integer, an exit-status-signal, or void for 0; after an exception 255. It should return
;;   when ssh-session-closed-evt is ready, which means that the client has closed the session: until then, it counts
;;   as one of the client's channels
;; accept-env: name -> boolean; pty?, agent?, x11?: whether clients may ask for them
;; pty?, agent?, x11? may also be procedures: user info -> boolean, info being what the login policy gave
;; connect: user info address -> ssh-stream or #f (not allowed), for direct-tcpip and direct-streamlocal
;; listen: user info address -> ssh-listener or #f, for tcpip-forward and streamlocal-forward
;; address: (cons host port) or a path. The host is what the client sent: a check of allowed targets must
;;   resolve and check it itself.
(struct ssh-services (session accept-env pty? agent? x11? connect listen))
(define (make-ssh-services #:session [session #f] #:accept-env [accept-env (lambda (name) #f)] #:pty? [pty? #f]
                           #:agent? [agent? #f] #:x11? [x11? #f] #:connect [connect #f] #:listen [listen #f])
  (ssh-services session accept-env pty? agent? x11? connect listen))

;; command: 'shell, (list 'exec bytes) or (list 'subsystem name); env: list of (cons name value), as they came;
;; pty: pty-spec or #f, with the current size; in: input port; out, err: output ports
;; x11: x11-spec or #f; on-signal: name (without SIG) -> void; on-resize: pty-spec -> void
(struct ssh-session (connection channel command env [pty #:mutable] agent? x11 [on-signal #:mutable] [on-resize #:mutable]))
(define (ssh-session-user s) (connection-user (ssh-session-connection s)))
(define (ssh-session-info s) (connection-info (ssh-session-connection s)))
(define (ssh-session-details s) (connection-details (ssh-session-connection s)))
(define (ssh-session-rekey! s) (connection-rekey! (ssh-session-connection s)))
(define (ssh-session-peer s) (connection-peer (ssh-session-connection s)))
(define (ssh-session-in s) (channel-in (ssh-session-channel s)))
(define (ssh-session-out s) (channel-out (ssh-session-channel s)))
(define (ssh-session-err s) (channel-err-out (ssh-session-channel s)))
(define (ssh-session-closed-evt s) (channel-closed-evt (ssh-session-channel s)))
(struct exit-status-signal (name core? message) #:transparent)
(struct x11-spec (single? protocol cookie screen) #:transparent)

;; streams to the client's agent and X server; only when the client asked for the forwarding
(define (ssh-session-open-agent s)
  (unless (ssh-session-agent? s) (raise-arguments-error 'ssh-session-open-agent "the client did not ask for agent forwarding"))
  (channel->stream (connection-open (ssh-session-connection s) "auth-agent@openssh.com" #"")))
(define (ssh-session-open-x11 s [origin '("127.0.0.1" . 0)])
  (unless (ssh-session-x11 s) (raise-arguments-error 'ssh-session-open-x11 "the client did not ask for X11 forwarding"))
  (channel->stream (connection-open (ssh-session-connection s) "x11" (bytes-append (sstring (car origin)) (u32 (cdr origin))))))

;; how many environment variables and how many bytes of them a session may set
(define MAX-ENV 200)
(define MAX-ENV-BYTES 65536)

(define (session-channel services get-connection on-note)
  (define env '()) (define env-bytes 0)
  (define pty #f) (define agent? #f) (define x11 #f)
  (define session #f)
  (define worker #f)                    ; thread
  (define (allowed? v) (if (procedure? v) (v (connection-user (get-connection)) (connection-info (get-connection))) v))
  (define (start! ch command)
    (cond
      [(or session (not (ssh-services-session services))) #f]
      [else
       (set! session (ssh-session (get-connection) ch command (reverse env) pty agent? x11 void void))
       ;; after the answer is out
       (lambda () (set! worker (thread (lambda () (run ch)))))]))
  (define (run ch)
    (define result (with-handlers ([(lambda (e) #t) (lambda (e) (on-note (string-append "session: " (raised-text e))) 255)])
                     (parameterize-break #t ((ssh-services-session services) session))))
    (define-values (name data)
      (if (exit-status-signal? result)
          (values "exit-signal" (bytes-append (sstring (exit-status-signal-name result)) (bool (exit-status-signal-core? result)) (sstring (exit-status-signal-message result)) (sstring "")))
          (values "exit-status" (u32 (if (exact-integer? result) (bitwise-and result #xFFFFFFFF) 0)))))
    (channel-send-request ch name data #:reply? #f)
    (channel-close! ch))
  (define (on-request ch name data)
    (define r (make-reader data))
    (define (before-start proc) (and (not session) (proc)))
    (case name
      [("env")
       (define n (rd-text r)) (define v (rd-string r)) (rd-end r)
       (before-start (lambda ()
                       (set! env-bytes (+ env-bytes (string-length n) (bytes-length v)))
                       (and (< (length env) MAX-ENV) (<= env-bytes MAX-ENV-BYTES)
                            (regexp-match? #px"^[A-Za-z_][A-Za-z0-9_]*$" n) (not (regexp-match? #rx#"\0" v))
                            ((ssh-services-accept-env services) n)
                            (begin (set! env (cons (cons n v) env)) #t))))]
      [("pty-req") (before-start (lambda () (and (allowed? (ssh-services-pty? services)) (not pty) (begin (set! pty (decode-pty-request data)) #t))))]
      [("auth-agent-req@openssh.com") (before-start (lambda () (and (allowed? (ssh-services-agent? services)) (begin (set! agent? #t) #t))))]
      [("x11-req")
       (define single? (rd-bool r)) (define protocol (rd-text r)) (define cookie (rd-text r)) (define screen (rd-u32 r)) (rd-end r)
       (before-start (lambda () (and (allowed? (ssh-services-x11? services)) (begin (set! x11 (x11-spec single? protocol cookie screen)) #t))))]
      [("shell") (rd-end r) (start! ch 'shell)]
      [("exec") (define c (rd-string r)) (rd-end r) (start! ch (list 'exec c))]
      [("subsystem") (define n (rd-text r)) (rd-end r) (start! ch (list 'subsystem n))]
      [("window-change")
       (cond
         [(and session (ssh-session-pty session))
          (set-ssh-session-pty! session (decode-window-change data (ssh-session-pty session)))
          ((ssh-session-on-resize session) (ssh-session-pty session)) #t]
         [pty (set! pty (decode-window-change data pty)) #t]
         [else #f])]
      [("signal")
       (define n (rd-text r)) (rd-end r)
       (and session (begin ((ssh-session-on-signal session) n) #t))]
      [else #f]))
  (accept-channel on-request
                  ;; ready after all requests are answered, so there is no worker or it is known
                  (lambda (ch) (sync (channel-closed-evt ch)) (when worker (sync worker)))
                  #"" #t))

;; Serves one client. -> connection, at once: the login is still to come. The policy is an auth-policy,
;; identities a list of host-identity (transport/util/transport.rkt).
(define (ssh-serve-stream stream #:crypto crypto #:transport-config transport-config #:identities identities #:policy policy
                          #:services services #:config [config (make-session-config)] #:on-note [on-note void])
  (define conn-box (box #f))
  (define (connection) (unbox conn-box))
  ;; address as the client named it -> listener; touched only by the thread that serves global requests
  (define listening (make-hash))
  (define (on-channel type data)
    (define r (make-reader data))
    (define (direct address)
      (define connect (ssh-services-connect services))
      (define s (and connect (connect (connection-user (connection)) (connection-info (connection)) address)))
      (if s
          (accept-channel (lambda (ch name data) #f) (lambda (ch) (relay-streams (channel->stream ch) s #:linger (session-config-linger config))) #"" #f)
          (refuse-channel OPEN-PROHIBITED "not allowed")))
    (case type
      [("session") (if (ssh-services-session services) (session-channel services connection on-note) (refuse-channel OPEN-PROHIBITED "no sessions here"))]
      [("direct-tcpip")
       (define host (rd-text r)) (define port (rd-u32 r)) (rd-text r) (rd-u32 r) (rd-end r)
       (if (<= 1 port 65535) (direct (cons host port)) (refuse-channel OPEN-CONNECT-FAILED "bad port"))]
      [("direct-streamlocal@openssh.com") (define path (rd-text r)) (rd-string r) (rd-u32 r) (rd-end r) (direct path)]
      [else (refuse-channel OPEN-UNKNOWN-TYPE "unknown channel type")]))
  (define MAX-LISTENERS 100)
  (define (listen! address)
    (define listen (ssh-services-listen services))
    (define l (and listen (< (hash-count listening) MAX-LISTENERS) (not (hash-ref listening address #f))
                   (listen (connection-user (connection)) (connection-info (connection)) address)))
    (cond
      [(not l) #f]
      [else
       ;; the client knows the listener by the port it got, whatever it asked for
       (define key (if (pair? address) (cons (car address) (cdr (ssh-listener-address l))) address))
       (hash-set! listening key l)
       (define (open s)
         (define peer (if (pair? (ssh-stream-peer s)) (ssh-stream-peer s) '("127.0.0.1" . 0)))
         (channel->stream
          (if (pair? key)
              (connection-open (connection) "forwarded-tcpip" (bytes-append (sstring (car key)) (u32 (cdr key)) (sstring (car peer)) (u32 (cdr peer))))
              (connection-open (connection) "forwarded-streamlocal@openssh.com" (bytes-append (sstring key) (sstring ""))))))
       (thread (lambda () (relay-listener l open #:linger (session-config-linger config))))
       (if (and (pair? address) (eqv? 0 (cdr address))) (u32 (cdr key)) #"")]))
  (define (cancel! address)
    (define l (hash-ref listening address #f))
    (and l (begin (hash-remove! listening address) ((ssh-listener-close l)) #"")))
  (define (on-global name data)
    (define r (make-reader data))
    (define (tcp) (let* ([h (rd-text r)] [p (rd-u32 r)]) (rd-end r) (cons h p)))
    (define (unix) (let ([p (rd-text r)]) (rd-end r) p))
    (case name
      [("tcpip-forward") (let ([a (tcp)]) (and (<= (cdr a) 65535) (listen! a)))]
      [("cancel-tcpip-forward") (cancel! (tcp))]
      [("streamlocal-forward@openssh.com") (listen! (unix))]
      [("cancel-streamlocal-forward@openssh.com") (cancel! (unix))]
      [else #f]))
  ;; what the connection starts (listeners, streams to targets, sessions) ends with it
  (define cust (make-custodian))
  (define c
    (parameterize ([current-custodian cust])
      (start-connection stream
                        (lambda (now) (make-server-conn transport-config crypto now identities policy
                                                        (lambda (out) (make-mux out #:window (session-config-window config) #:max-channels (session-config-max-channels config)))))
                        config
                        #:on-channel on-channel #:on-global on-global #:on-note on-note)))
  (set-box! conn-box c)
  (thread (lambda () (sync (connection-closed-evt c)) (custodian-shutdown-all cust)))
  c)

;; ================================ many connections

;; connections: those not known to have ended, as of the last change; stopper: channel for a semaphore that is
;; posted once the listener is closed
(struct ssh-server (listener custodian stopper [thread #:mutable] [connections #:mutable]))
(define (ssh-server-address s) (ssh-listener-address (ssh-server-listener s)))

;; Accepts streams and calls serve: ssh-stream -> connection for each. Beyond max-connections in all, or
;; max-unauthenticated not logged in yet, new ones are closed at once.
(define (ssh-server-start listener serve #:max-connections [max-connections 1000] #:max-unauthenticated [max-unauthenticated 50]
                          #:on-error [on-error void])
  (define cust (make-custodian))
  (define stop (make-channel))
  (define s (ssh-server listener cust stop #f '()))
  (define (serve-or-close stream)
    (with-handlers ([exn:fail? (lambda (e) (on-error e) ((ssh-stream-abandon stream)) #f)]) (serve stream)))
  ;; accepting?: #f once the listener is closed; then only the connections are waited for
  (define (run conns accepting?)
    (define live (for/list ([c conns] #:unless (sync/timeout 0 (connection-closed-evt c))) c))
    (set-ssh-server-connections! s live)
    (define what
      (with-handlers ([exn:fail? (lambda (e) e)])
        (apply sync (if accepting? (ssh-listener-accept-evt listener) never-evt) stop
               (if accepting? (handle-evt (ssh-listener-closed-evt listener) (lambda (_) 'closed)) never-evt)
               (for/list ([c live]) (handle-evt (connection-closed-evt c) (lambda (_) #f))))))
    (define (waiting) (for/sum ([c live]) (if (connection-user c) 0 1)))
    (cond
      [(semaphore? what) ((ssh-listener-close listener)) (semaphore-post what) (run live #f)]
      ;; somebody else has closed it
      [(or (eq? what 'closed) (and (exn? what) (sync/timeout 0 (ssh-listener-closed-evt listener)))) (run live #f)]
      ;; out of file descriptors, for one; it passes
      [(exn? what) (on-error what) (sleep 0.1) (run live accepting?)]
      [(not what) (when (or accepting? (pair? live)) (run live accepting?))]
      [(or (>= (length live) max-connections) (>= (waiting) max-unauthenticated)) ((ssh-stream-abandon what)) (run live accepting?)]
      [else (define c (serve-or-close what)) (run (if c (cons c live) live) accepting?)]))
  (set-ssh-server-thread! s (parameterize ([current-custodian cust]) (thread (lambda () (run '() #t)))))
  s)

;; stops listening; closes the connections, or leaves them to end by themselves
(define (ssh-server-stop! s #:close-connections? [close? #t])
  (define done (make-semaphore 0))
  (sync (channel-put-evt (ssh-server-stopper s) done) (ssh-server-thread s))
  (sync done (ssh-server-thread s))
  (when close?
    (define l (ssh-server-connections s))
    (for ([c l]) (connection-close! c #:wait? #f))
    (for ([c l]) (sync (connection-closed-evt c)))
    (custodian-shutdown-all (ssh-server-custodian s))))
