#lang racket/base
;; The client: connecting and logging in, running commands, forwarding.

(require ffi/unsafe/custodian
         "connection.rkt"
         "../util/config.rkt"
         "../util/error.rkt"
         "../../conn/util/conn.rkt"
         "../../conn/util/mux.rkt"
         "../../sock/util/interface.rkt"
         "../../term/util/modes.rkt"
         "../../wire/util/codec.rkt")

(provide ssh-client-start
         ssh-client?
         ssh-client-connection
         ssh-client-details
         ssh-client-rekey!
         ssh-client-close!
         ssh-client-set-handler!
         ;; commands
         ssh-client-run
         ssh-process?
         ssh-process-in ssh-process-out ssh-process-err ssh-process-channel
         ssh-process-wait
         ssh-process-done-evt
         ssh-process-signal!
         ssh-process-resize!
         (struct-out exit-signal)
         ;; forwarding
         ssh-client-connect-to
         ssh-client-listen)

;; handlers: box of an immutable hash from channel types to procedures data -> accept-channel or
;; refuse-channel; listeners: likewise from addresses to `listening`
(struct ssh-client (connection handlers listeners))
;; An address that is asked for, or listened at. take: ssh-stream -> void, or #f for (cons host 0) while the port is not known
;; yet; settled: event, ready once it is known whether somebody listens; ending: event, ready once nobody wants to any more;
;; over: event, ready when the address is free again
(struct listening (take settled ending over))

(define (box-update! b f) (let loop () (define old (unbox b)) (unless (box-cas! b old (f old)) (loop))))

;; Runs the protocol on the stream until the user is logged in -> ssh-client, or an exception; then the
;; stream is closed.
;; check-host-key: ssh-public algorithm -> #t, or anything else to refuse (an exception says why). There is
;; no default: whoever connects must decide whom to trust.
;; make-engine-options: crypto, transport-config, credentials as in conn/util/conn.rkt
(define (ssh-client-start stream #:crypto crypto #:transport-config transport-config #:user user #:credentials credentials
                          #:check-host-key check-host-key #:config [config (make-session-config)]
                          #:on-banner [on-banner void] #:on-note [on-note void])
  (define handlers (box (hash)))
  (define listeners (box (hash)))
  (define (on-channel type data)
    (define h (hash-ref (unbox handlers) type #f))
    (cond [h (h data)]
          [(equal? type "forwarded-tcpip")
           (define r (make-reader data))
           (define host (rd-text r)) (define port (rd-u32 r)) (define from (rd-text r)) (define from-port (rd-u32 r)) (rd-end r)
           (forwarded (cons host port) (cons from from-port))]
          [(equal? type "forwarded-streamlocal@openssh.com")
           (define r (make-reader data))
           (define path (rd-text r)) (rd-string r) (rd-end r)
           (forwarded path #f)]
          [else (refuse-channel OPEN-UNKNOWN-TYPE "unknown channel type")]))
  ;; only what this client asked for
  (define (forwarded address peer)
    ;; for a listener at any free port the server may be faster than its answer to us
    (define pending (and (pair? address) (hash-ref (unbox listeners) (cons (car address) 0) #f)))
    (when (and pending (not (hash-ref (unbox listeners) address #f))) (sync (listening-settled pending)))
    (define l (hash-ref (unbox listeners) address #f))
    (if l
        (accept-channel (lambda (ch name data) #f) (lambda (ch) ((listening-take l) (channel->stream ch peer))) #"" #f)
        (refuse-channel OPEN-PROHIBITED "not requested")))
  (define c (start-connection stream
                              (lambda (now) (make-client-conn transport-config crypto now user credentials
                                                              (lambda (out) (make-connection-mux out config))))
                              config
                              #:verify-key check-host-key #:on-channel on-channel #:on-banner on-banner #:on-note on-note))
  (with-handlers ([exn:break? (lambda (e) (connection-close! c #:wait? #f) (raise e))])
    (connection-ready c))
  (ssh-client c handlers listeners))

;; what this connection agreed and learned, as session/util/details.rkt describes it
(define (ssh-client-details cl) (connection-details (ssh-client-connection cl)))
;; asks for a key exchange now, whatever the limits in the configuration say; it returns before it is done
(define (ssh-client-rekey! cl) (connection-rekey! (ssh-client-connection cl)))
(define (ssh-client-close! cl) (connection-close! (ssh-client-connection cl)))
;; for channels that the server opens, such as "x11"; proc: data -> accept-channel or refuse-channel, or #f to
;; refuse the type again
(define (ssh-client-set-handler! cl type proc)
  (box-update! (ssh-client-handlers cl) (lambda (h) (if proc (hash-set h type proc) (hash-remove h type)))))

;; ================================ commands

;; in: its standard input, an output port; out, err: input ports with its output. Both share one window: a
;; process that writes to one stops when the other is not read, so read both or close one.
;; status: box of an integer, an exit-signal or #f
(struct ssh-process (channel status))
(define (ssh-process-in p) (channel-out (ssh-process-channel p)))
(define (ssh-process-out p) (channel-in (ssh-process-channel p)))
(define (ssh-process-err p) (channel-err (ssh-process-channel p)))
;; name: without "SIG"
(struct exit-signal (name core? message) #:transparent)

;; what: 'shell, (list 'exec command) with a string or bytes, or (list 'subsystem name)
;; env: list of (cons name value); servers accept few names, and a refusal is not an error
;; pty: pty-spec or #f; requests: list of (cons name data) sent before, each of which must be accepted
(define (ssh-client-run cl what #:env [env '()] #:pty [pty #f] #:requests [requests '()])
  (define status (box #f))
  (define (on-request ch name data)
    (cond
      [(equal? name "exit-status")
       (define r (make-reader data)) (define v (rd-u32 r)) (rd-end r)
       (set-box! status v) #t]
      [(equal? name "exit-signal")
       (define r (make-reader data)) (define n (rd-text r)) (define core? (rd-bool r)) (define m (rd-string r)) (rd-string r) (rd-end r)
       (set-box! status (exit-signal n core? (bytes->string/utf-8 m #\uFFFD))) #t]
      [else #f]))
  (define ch (connection-open (ssh-client-connection cl) "session" #"" #:on-request on-request))
  (define (must name data what)
    (unless (channel-send-request ch name data)
      (raise (exn:fail:ssh:open (string-append "ssh: the server refused " what) (current-continuation-marks) #f))))
  (with-handlers ([(lambda (e) #t) (lambda (e) (channel-close! ch #:now? #t) (raise e))])
    (for ([e env]) (channel-send-request ch "env" (bytes-append (sstring (car e)) (sstring (cdr e))) #:reply? #f))
    (when pty (must "pty-req" (encode-pty-request pty) "a terminal"))
    (for ([q requests]) (must (car q) (cdr q) (car q)))
    (cond
      [(eq? what 'shell) (must "shell" #"" "a shell")]
      [(eq? 'exec (car what)) (must "exec" (sstring (cadr what)) "to run the command")]
      [(eq? 'subsystem (car what)) (must "subsystem" (sstring (cadr what)) (format "the subsystem ~a" (cadr what)))]
      [else (raise-argument-error 'ssh-client-run "'shell, (list 'exec command) or (list 'subsystem name)" what)]))
  (ssh-process ch status))

(define (ssh-process-done-evt p) (channel-closed-evt (ssh-process-channel p)))
;; -> exit status (integer) or exit-signal, or #f when the server closed the channel without one; an exception
;; when the connection ended first. Does not read the output: a process with much of it waits for a reader.
(define (ssh-process-wait p)
  (sync (ssh-process-done-evt p))
  (define s (unbox (ssh-process-status p)))
  (define f (channel-failure (ssh-process-channel p)))
  (if (and f (not s)) (raise-closed f) s))
;; name: such as "TERM", without "SIG". The protocol gives no answer.
(define (ssh-process-signal! p name) (channel-send-request (ssh-process-channel p) "signal" (sstring name) #:reply? #f) (void))
(define (ssh-process-resize! p pty) (channel-send-request (ssh-process-channel p) "window-change" (encode-window-change pty) #:reply? #f) (void))

;; ================================ forwarding

;; connects from the server's side -> ssh-stream. address: (cons host port) or the path of a Unix socket
;; origin: (cons host port) told to the server
(define (ssh-client-connect-to cl address #:origin [origin '("127.0.0.1" . 0)])
  (define ch
    (if (pair? address)
        (connection-open (ssh-client-connection cl) "direct-tcpip"
                         (bytes-append (sstring (car address)) (u32 (cdr address)) (sstring (car origin)) (u32 (cdr origin))))
        (connection-open (ssh-client-connection cl) "direct-streamlocal@openssh.com" (bytes-append (sstring address) (sstring "") (u32 0)))))
  (channel->stream ch address))

;; the server listens; address: (cons host port), port 0 for any free one, or a path -> ssh-listener
;; Connections wait until they are accepted, also when the client's connection has ended meanwhile. host "" means all
;; interfaces, "localhost" the loopback ones.
;;
;; The listener belongs to the current custodian, also while the server's answer is on its way. A thread outside of it asks
;; the server to begin and to end, so that the server listens for nobody when this thread is killed or gets a break.
;; An address has one listener at a time; a request for one that is just ending waits for the end.
(define (ssh-client-listen cl address)
  (define c (ssh-client-connection cl))
  (define listeners (ssh-client-listeners cl))
  (define cust (current-custodian))
  (define me (current-thread))
  (define tcp? (pair? address))
  (define queue (make-channel))
  (define closed (make-semaphore 0))    ; posted to end it, by whoever wants to
  (define closed-evt (semaphore-peek-evt closed))
  (define left (make-semaphore 0))      ; posted when this thread stops waiting for the answer
  (define left-evt (semaphore-peek-evt left))
  (define settled (make-semaphore 0))
  (define over (make-semaphore 0))      ; posted when the server has been told, too
  (define waiting (box '()))            ; threads that have a stream in take-stream
  (define (take-stream s)
    (cond
      [(sync/timeout 0 closed-evt) ((ssh-stream-abandon s))]
      [else
       (define t (current-thread))
       (box-update! waiting (lambda (l) (cons t l)))
       (sync (channel-put-evt queue s) (handle-evt closed-evt (lambda (_) ((ssh-stream-abandon s)))))
       (box-update! waiting (lambda (l) (remq t l)))]))
  (define entry (listening take-stream (semaphore-peek-evt settled) (choice-evt closed-evt left-evt) (semaphore-peek-evt over)))
  (define (refused fmt) (raise (exn:fail:ssh:open (format fmt address) (current-continuation-marks) #f)))
  ;; registers e at the address, once that is free
  (define (claim! e)
    (define given-up (wrap-evt (choice-evt closed-evt left-evt me (connection-closed-evt c)) (lambda (_) #f)))
    (define (wait evt)
      (unless (sync (wrap-evt evt (lambda (_) #t)) given-up)
        (when (connection-failure c) (raise (connection-failure c)))
        (error "ssh: the listener's custodian was shut down, or nobody waits for it")))
    (let loop ()
      (define h (unbox listeners))
      (define old (hash-ref h address #f))
      (cond
        [old
         (wait (listening-settled old))
         (unless (sync/timeout 0 (listening-ending old)) (refused "ssh: this client listens at ~a already"))
         (wait (listening-over old))
         (loop)]
        [(not (box-cas! listeners h (hash-set h address e))) (loop)])))
  ;; what is there may belong to a later listener
  (define (unregister! a e) (box-update! listeners (lambda (h) (if (eq? e (hash-ref h a #f)) (hash-remove h a) h))))
  (define (request verb a)
    (if tcp?
        (connection-request c (string-append verb "tcpip-forward") (bytes-append (sstring (car a)) (u32 (cdr a))))
        (connection-request c (string-append verb "streamlocal-forward@openssh.com") (sstring a))))
  ;; -> the actual address
  (define (begin!)
    ;; a connection may come before the answer does, so register first when the address is known
    (define fixed? (or (not tcp?) (positive? (cdr address))))
    (define known (make-semaphore 0))
    (define e (if fixed? entry (let ([k (semaphore-peek-evt known)]) (listening #f k always-evt k))))
    (claim! e)
    ;; an answer that cannot be read is a failure, too: e must not stay
    (define actual
      (with-handlers ([(lambda (x) #t) (lambda (x) (unregister! address e) (semaphore-post known) (raise x))])
        (define answer (or (request "" address) (refused "ssh: the server refused to listen at ~a")))
        (if fixed? address (cons (car address) (rd-u32 (make-reader answer))))))
    (unless fixed?
      (box-update! listeners (lambda (h) (hash-set h actual entry)))
      (unregister! address e))
    (semaphore-post known)
    actual)
  (define answer (make-channel))        ; for the address, or an exception
  (parameterize ([current-custodian outside])
    (thread (lambda ()
              (define registration (register-custodian-shutdown closed semaphore-post cust))
              (define v (with-handlers ([exn:fail? values])
                          (unless registration (error 'ssh-client-listen "the custodian has been shut down"))
                          (begin!)))
              (define taken? (sync (wrap-evt (channel-put-evt answer v) (lambda (_) #t)) (wrap-evt (choice-evt left-evt me) (lambda (_) #f))))
              (when (or (exn? v) (not taken?)) (semaphore-post closed))
              (semaphore-post settled)
              (unless (exn? v)
                ;; When the connection ends, what has come before can still be accepted: that does not post `closed`
                (sync (listening-ending entry) (connection-closed-evt c))
                (with-handlers ([exn:fail? void]) (request "cancel-" v))
                (unregister! v entry))
              (unregister-custodian-shutdown closed registration)
              (semaphore-post over))))
  (define actual #f)
  (dynamic-wind void (lambda () (set! actual (channel-get answer))) (lambda () (unless actual (semaphore-post left))))
  (when (exn? actual) (raise-closed actual))
  (define (close!) (semaphore-post closed) (sync (semaphore-peek-evt over)) (void))
  ;; after the connection's end: the streams that are left, and then its failure
  (define (rest)
    (define t (for/first ([t (in-list (unbox waiting))] #:unless (thread-dead? t)) t))
    (if t
        (choice-evt queue (replace-evt t (lambda (_) (rest))))
        (handle-evt always-evt (lambda (_) (raise-closed (connection-failure c))))))
  (ssh-listener (choice-evt queue (replace-evt (connection-closed-evt c) (lambda (_) (rest))))
                close! actual (choice-evt closed-evt (connection-closed-evt c))))
(define outside (make-custodian-at-root))
