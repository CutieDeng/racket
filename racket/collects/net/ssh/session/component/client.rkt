#lang racket/base
;; The client: connecting and logging in, running commands, forwarding.

(require "connection.rkt"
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
;; refuse-channel; listeners: likewise from addresses to procedures ssh-stream -> void, and from (cons host 0)
;; to a semaphore while the port is not known yet
(struct ssh-client (connection handlers listeners))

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
    (when (and pending (not (hash-ref (unbox listeners) address #f))) (sync (semaphore-peek-evt pending)))
    (define l (hash-ref (unbox listeners) address #f))
    (if l
        (accept-channel (lambda (ch name data) #f) (lambda (ch) (l (channel->stream ch peer))) #"" #f)
        (refuse-channel OPEN-PROHIBITED "not requested")))
  (define c (start-connection stream
                              (lambda (now) (make-client-conn transport-config crypto now user credentials
                                                              (lambda (out) (make-mux out #:window (session-config-window config) #:max-channels (session-config-max-channels config)))))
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
;; Connections wait until they are accepted. host "" means all interfaces, "localhost" the loopback ones.
(define (ssh-client-listen cl address)
  (define c (ssh-client-connection cl))
  (define tcp? (pair? address))
  (define queue (make-channel))
  (define closed (make-semaphore 0))
  (define (take-stream s)
    (sync (channel-put-evt queue s) (handle-evt (semaphore-peek-evt closed) (lambda (_) ((ssh-stream-abandon s))))))
  (define (register! a) (box-update! (ssh-client-listeners cl) (lambda (h) (hash-set h a take-stream))))
  (define (unregister! a) (box-update! (ssh-client-listeners cl) (lambda (h) (hash-remove h a))))
  (define (request verb a)
    (if tcp?
        (connection-request c (string-append verb "tcpip-forward") (bytes-append (sstring (car a)) (u32 (cdr a))))
        (connection-request c (string-append verb "streamlocal-forward@openssh.com") (sstring a))))
  ;; a connection may come before the answer does, so register first when the address is known
  (define fixed? (or (not tcp?) (positive? (cdr address))))
  (define known (make-semaphore 0))
  (define (settled!) (unless fixed? (unregister! address)) (semaphore-post known))
  (if fixed? (register! address) (box-update! (ssh-client-listeners cl) (lambda (h) (hash-set h address known))))
  (define answer
    (with-handlers ([(lambda (e) #t) (lambda (e) (unregister! address) (semaphore-post known) (raise e))])
      (or (request "" address)
          (raise (exn:fail:ssh:open (format "ssh: the server refused to listen at ~a" address) (current-continuation-marks) #f)))))
  (define actual (if fixed? address (let* ([r (make-reader answer)] [p (rd-u32 r)]) (cons (car address) p))))
  (unless fixed? (register! actual))
  (settled!)
  ;; streams that come before the connection ends are given first
  (define ended (handle-evt (connection-closed-evt c) (lambda (_) (raise-closed (connection-failure c)))))
  (ssh-listener (choice-evt queue ended)
                (lambda ()
                  (unregister! actual)
                  (semaphore-post closed)
                  (with-handlers ([exn:fail:ssh:closed? void]) (request "cancel-" actual))
                  (void))
                actual
                (choice-evt (semaphore-peek-evt closed) (connection-closed-evt c))))
