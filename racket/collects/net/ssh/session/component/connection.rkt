#lang racket/base
;; A running SSH connection of either side: one thread owns the engine (conn/util/conn.rkt) and the
;; network ports; everyone else sends it procedures to run. So a thread that is killed or gets a break
;; in one of the operations here leaves nothing locked or half done.
;;
;; A channel's data goes through pipes. Input: the peer's window is as large as what may lie in them,
;; so they need no limit of their own; the window opens again when the application has read. Output:
;; a pipe of limited size, from which the thread takes data when the peer's window allows. Whatever
;; may block (signing, checks of the application, handlers) runs in threads of its own.

(require ffi/unsafe/custodian
         (only-in racket/list take)
         (only-in racket/port peek-bytes-avail!-evt)
         "../util/config.rkt"
         "../util/details.rkt"
         "../util/error.rkt"
         "../../auth/util/event.rkt"
         "../../conn/util/conn.rkt"
         "../../conn/util/mux.rkt"
         "../../key/util/public.rkt"
         "../../sock/util/interface.rkt"
         "../../transport/util/transport.rkt"
         (only-in "../../wire/util/message.rkt" decode-msg:kexinit)
         "../../wire/util/error.rkt")

(provide start-connection
         connection?
         connection-ready
         connection-user
         connection-info
         connection-peer
         connection-algorithms
         connection-details
         connection-method
         connection-notes
         connection-peer-version
         connection-closed-evt
         connection-failure
         connection-close!
         connection-rekey!
         connection-request
         (struct-out accept-channel)
         (struct-out refuse-channel)
         connection-open
         channel?
         channel-connection
         channel-in
         channel-err
         channel-out
         channel-err-out
         channel-open-data
         channel-send-request
         channel-close!
         channel-closed-evt
         channel-failure
         channel->stream
         connection-forward-places
         make-connection-mux
         raised-text)

;; engine: the conn; only `loop` touches it, and the fields marked L. logged-in: semaphore posted when the
;; user is authenticated or the connection has failed; done: likewise when it has ended; user, info: from
;; auth-success; failure: the exception for those who still use it, once ended
;; on-channel: type data -> accept-channel or refuse-channel; on-global: name data -> bytes or #f
(struct connection (engine stream config custodian verify-key on-channel on-global on-banner on-note
                    [loop #:mutable] logged-in done [user #:mutable] [info #:mutable] [method #:mutable]
                    [signature #:mutable]        ; what the signature that logged the user in said, or #f
                    [failure #:mutable]
                    channels                     ; L: id -> channel
                    calls                        ; L: serial runner for on-global
                    forward-places               ; semaphore: channels that listeners of forwardings may still open
                    [turns #:mutable]            ; L: channels whose output has not had its turn in this round
                    [queued #:mutable] [queued-bytes #:mutable]        ; L: requests that are not handled yet, and their bytes
                    [handled #:mutable]          ; L: when one of them was done last
                    [pending #:mutable] [pending-start #:mutable]      ; L: output being written
                    [asked #:mutable]            ; L: questions for a sign of life without answer
                    [heard #:mutable]            ; L: when the last input came
                    [waiting #:mutable]          ; L: cells whose answer a dead connection will not give
                    [notes #:mutable]            ; L: auth-notes, newest first
                    [asides #:mutable]           ; L: threads whose result the loop waits for
                    [running #:mutable]))        ; L: channels of the peer whose accept-channel-run has not returned

;; What on-channel returns. A channel counts against max-channels until `run` has returned, also when the peer has
;; closed it: what it started here may still be there.
;; on-request: channel name data -> boolean, for the peer's requests; run: called
;; with the channel in a thread of its own. on-request may also return a procedure: that accepts the request, and
;; the procedure is called once the answer is on its way, before anything the application writes afterwards.
;; data: for the confirmation; err-out?: whether the channel can
;; send extended data
(struct accept-channel (on-request run data err-out?))
(struct refuse-channel (code description))

;; in, err: input ports for the application; in-to, err-to: the pipes' ends the loop writes. out, err-out: what
;; the application writes; outs: L: list of (cons pipe-end code) not yet at EOF. received, told: bytes that
;; came, and bytes reported to the engine as read. failure: raised by in and err after their last byte
;; on-open: L: called with the channel or an exception, while the peer has not answered; over: semaphore, posted at
;; the end; calls: serial runner or #f; replies: L: cells of our requests
(struct channel (connection [id #:mutable] in err in-pipe err-pipe in-to err-to out err-out [outs #:mutable]
                 [received #:mutable] [told #:mutable] [failure #:mutable] [in-closed? #:mutable] [err-closed? #:mutable]
                 on-request [on-open #:mutable] [calls #:mutable] [closing? #:mutable] [gone? #:mutable] over [replies #:mutable] [open-data #:mutable]))

(define (now) (/ (current-inexact-monotonic-milliseconds) 1000.0))

;; ---- cells: a value that comes once. Waiting for one is kill-safe, and so is filling it
(struct cell ([value #:mutable] sema))
(define (make-cell) (cell #f (make-semaphore 0)))
(define (cell-set! c v) (unless (cell-value c) (set-cell-value! c (box v)) (semaphore-post (cell-sema c))))
(define (cell-evt c) (wrap-evt (semaphore-peek-evt (cell-sema c)) (lambda (_) (unbox (cell-value c)))))
;; -> the value; raises it when it is an exception
(define (cell-wait c)
  (define v (sync (cell-evt c)))
  (if (exn? v) (raise-closed v) v))

;; ---- serial runners: a thread that calls procedures one after another
(define (make-runner)
  (thread (lambda () (let loop () (define proc (thread-receive)) (when proc (proc) (loop))))))
;; proc: or #f to end the thread -> whether the thread is still there
(define (run-in! runner proc) (and (thread-send runner proc (lambda () #f)) #t))
;; The same for something that the peer caused, with `size` bytes of it: it counts until it has run. in-loop?: whether
;; this is the connection's loop
(define (queue! c runner size proc #:in-loop? [in-loop? #t])
  (define (count! n) (set-connection-queued! c (+ n (connection-queued c))) (set-connection-queued-bytes! c (+ (* n size) (connection-queued-bytes c))))
  (when (run-in! runner (lambda () (proc) (tell! c (lambda () (count! -1) (set-connection-handled! c (now))))))
    (if in-loop? (count! 1) (tell! c (lambda () (count! 1))))))
;; So much waits that nothing more of the peer may be looked at
(define (crowded? c)
  (define config (connection-config c))
  (or (>= (connection-queued c) (session-config-max-requests config)) (>= (connection-queued-bytes c) (session-config-max-request-bytes config))))

(define (make-connection-mux out config)
  (make-mux out #:window (session-config-window config) #:max-channels (session-config-max-channels config) #:max-owed (session-config-max-requests config)))

;; ================================ start and end

;; stream: ssh-stream; make-engine: now -> conn
;; verify-key: ssh-public algorithm -> #t, #f or an exception (client); called in its own thread, as are the
;; on-... procedures. The connection's threads live in a custodian below the current one.
(define (start-connection stream make-engine config
                          #:verify-key [verify-key (lambda (pub algorithm) #f)]
                          #:on-channel [on-channel (lambda (type data) (refuse-channel OPEN-UNKNOWN-TYPE "unknown channel type"))]
                          #:on-global [on-global (lambda (name data) #f)]
                          #:on-banner [on-banner void]
                          #:on-note [on-note void])
  (define cust (make-custodian))
  (parameterize ([current-custodian cust])
   (parameterize-break #f
    (define c (connection (make-engine (now)) stream config cust verify-key on-channel on-global on-banner on-note
                          #f (make-semaphore 0) (make-semaphore 0) #f #f #f #f #f (make-hasheqv) (make-runner)
                          (make-semaphore (session-config-max-forwarded config)) '() 0 0 0
                          #f 0 0 (now) '() '() '() 0))
    (define started (make-semaphore 0))
    (set-connection-loop! c (thread (lambda () (semaphore-wait started) (run c))))
    (semaphore-post started)
    ;; When the custodian is shut down, or the loop is killed, somebody has to tell those who wait
    (parameterize ([current-custodian watchers])
      (thread (lambda ()
                (sync (connection-loop c))
                (unless (sync/timeout 0 (connection-closed-evt c))
                  (finish! c (stop #f "" (closed-exn "the connection's custodian was shut down")))))))
    c)))
(define watchers (make-custodian-at-root))

;; waits until the user is authenticated; raises what prevented it
(define (connection-ready c)
  (sync (semaphore-peek-evt (connection-logged-in c)))
  (when (connection-failure c) (raise-closed (connection-failure c)))
  (void))
(define (connection-closed-evt c) (wrap-evt (semaphore-peek-evt (connection-done c)) void))
(define (connection-peer c) (ssh-stream-peer (connection-stream c)))
(define (connection-algorithms c) (transport-algorithms (conn-transport (connection-engine c))))
(define (connection-peer-version c) (transport-peer-version (conn-transport (connection-engine c))))
;; A snapshot of everything this connection has agreed and learned; see session/util/details.rkt. Reading it
;; does not disturb the connection, and the values in it do not change afterwards. The transport goes on reading
;; the contents of the session id, the version strings and the host key blob at every later exchange, so the
;; snapshot holds copies that cannot be written to; what it says about the two directions is not one instant,
;; as transport-counters explains.
(define (frozen bs) (and bs (bytes->immutable-bytes bs)))
(define (frozen-key p)
  (and p (struct-copy ssh-public p [blob (frozen (ssh-public-blob p))])))
(define (connection-details c)
  (define t (conn-transport (connection-engine c)))
  (define-values (sent-bytes sent-packets sent-keyed-at received-bytes received-packets received-keyed-at)
    (transport-counters t))
  (define a (transport-algorithms t))
  (define (offer payload) (and payload (decode-msg:kexinit payload)))
  (ssh-details (ssh-stream-peer (connection-stream c))
               (frozen (transport-own-version t)) (frozen (transport-peer-version t))
               (offer (transport-own-offer t)) (offer (transport-peer-offer t))
               a
               (frozen-key (transport-accepted-key t)) (and a (algorithms-host-key a))
               (frozen (transport-session-id t))
               (for/hash ([(k v) (in-hash (transport-peer-extensions t))]) (values k (if (bytes? v) (frozen v) v)))
               (transport-strict? t)
               (transport-configuration t)
               (connection-user c) (connection-method c) (connection-info c) (connection-signature c) (connection-notes c)
               (ssh-traffic sent-bytes sent-packets sent-keyed-at
                            received-bytes received-packets received-keyed-at (now))))

;; runs proc in the loop; when the connection has ended, nothing happens
(define (tell! c proc) (thread-send (connection-loop c) proc void) (void))

(define (closed-exn fmt #:code [code #f] #:by-peer? [by-peer? #f] . args)
  (exn:fail:ssh:closed (string-append "ssh: " (apply format fmt args)) (current-continuation-marks) code by-peer?))

;; Closes the connection at once. What applications have written to channels but is not yet on its way is
;; lost: to be sure, close the channel first and wait for channel-closed-evt.
(define (connection-close! c #:wait? [wait? #t])
  (tell! c (lambda () (raise (stop DISCONNECT-BY-APPLICATION "closed" #f))))
  (when wait? (sync (connection-closed-evt c)))
  (void))
(define (connection-rekey! c) (tell! c (lambda () (when (conn-authenticated? (connection-engine c)) (transport-rekey! (conn-transport (connection-engine c)))))))

(define ASIDE-GRACE 5)                   ; seconds

;; raised inside the loop to end it. code: for SSH_MSG_DISCONNECT, or #f to send none; failure: an exception, or #f
(struct stop (code text failure))

(define (run c)
  (define reason
    (with-handlers ([stop? values]
                    [exn:fail:ssh? (lambda (e) (stop (exn:fail:ssh-code e) (exn-message e)
                                                     (exn:fail:ssh:closed (exn-message e) (current-continuation-marks) (exn:fail:ssh-code e) #f)))]
                    [exn:fail:network? (lambda (e) (stop #f "" (closed-exn "the network connection failed: ~a" (exn-message e))))]
                    [exn:fail? (lambda (e) (stop DISCONNECT-BY-APPLICATION "internal error" e))])
      (serve c)))
  (finish! c reason))
;; Everything here may be done twice: by the loop, if it is stopped in between, and then by the thread that watches it
(define (finish! c reason)
  (define engine (connection-engine c))
  (define failure (or (stop-failure reason) (closed-exn "the connection was closed" #:code DISCONNECT-BY-APPLICATION)))
  (set-connection-failure! c failure)
  (when (stop-code reason)
    (with-handlers ([exn:fail? void])
      (conn-disconnect! engine (stop-code reason) (stop-text reason))
      (define end (+ (now) (session-config-linger (connection-config c))))
      (let loop ()
        (when (write-some! c)
          (define left (- end (now)))
          (when (and (positive? left) (sync/timeout left (ssh-stream-out (connection-stream c)))) (loop))))))
  ;; readers of channels get what came and then the failure: data may be missing
  (for ([ch (in-list (hash-values (connection-channels c)))]) (channel-gone! c ch failure))
  (for ([w (in-list (connection-waiting c))]) (cell-set! w failure))
  (with-handlers ([exn:fail? void]) ((ssh-stream-abandon (connection-stream c))))
  (semaphore-post (connection-logged-in c))
  (semaphore-post (connection-done c))
  (run-in! (connection-calls c) #f)
  ;; Nobody waits any more for what these threads do: asking the user, waiting for a touch of a security key, a
  ;; KDC. The break lets them clean up.
  (define asides (connection-asides c))
  (when (pair? asides)
    (for ([t (in-list asides)]) (break-thread t))
    (thread (lambda ()
              (sync/timeout ASIDE-GRACE (thread (lambda () (for ([t (in-list asides)]) (sync t)))))
              (for ([t (in-list asides)]) (kill-thread t)))))
  ;; requests that came too late
  (let loop () (define p (thread-try-receive)) (when p (with-handlers ([(lambda (e) #t) void]) (p)) (loop))))

;; ================================ the loop

(define (serve c)
  (define engine (connection-engine c))
  (define config (connection-config c))
  (define stream (connection-stream c))
  (define in (ssh-stream-in stream))
  (define out (ssh-stream-out stream))
  (define buf (make-bytes 262144))
  (define login-deadline (and (session-config-login-timeout config) (+ (now) (session-config-login-timeout config))))
  (define limit (session-config-output-limit config))
  (define receive-evt (wrap-evt (thread-receive-evt) (lambda (_) 'told)))
  (define in-evt (wrap-evt in (lambda (_) 'in)))
  (define out-evt (wrap-evt out (lambda (_) 'out)))
  (define held-since #f)                ; when input was last left unread because too many requests wait, or #f
  (define (backlog) (+ (conn-queued engine) (if (connection-pending c) (- (bytes-length (connection-pending c)) (connection-pending-start c)) 0)))
  (let loop ()
    (let told () (define p (thread-try-receive)) (when p (p) (told)))
    (events! c)
    ;; Data of the applications, a piece of each channel in turn, until enough is ready or a whole round found nothing.
    ;; A round that is cut short goes on where it was, so that no channel is left out.
    (define more?                       ; is there perhaps more?
      (let pump ([turns (connection-turns c)] [any? #t])
        (cond [(>= (backlog) limit) (set-connection-turns! c turns) #t]
              [(pair? turns) (pump (cdr turns) (or (pump! c (car turns) buf) any?))]
              [any? (pump (hash-values (connection-channels c)) #f)]
              [else (set-connection-turns! c '()) #f])))
    (conn-timeout! engine (now))
    (define blocked? (write-some! c))
    (define t (now))
    (when (and login-deadline (not (conn-authenticated? engine)) (>= t login-deadline))
      (raise (stop DISCONNECT-BY-APPLICATION "login timeout" (closed-exn "no login within ~a s" (session-config-login-timeout config)))))
    ;; As long as this side does not read, it cannot see that the peer is gone, nor that it is alive; so this has an end of
    ;; its own, unless requests are being done
    (define held? (and (crowded? c) (conn-full? engine #:held? #t)))
    (when (or held? held-since) (set-connection-heard! c t) (set-connection-asked! c 0))
    (set! held-since (and held? (or held-since t)))
    (define request-timeout (session-config-request-timeout config))
    (define request-deadline (and held? request-timeout (+ request-timeout (max held-since (connection-handled c)))))
    (when (and request-deadline (>= t request-deadline))
      (raise (stop DISCONNECT-BY-APPLICATION "requests wait too long" (closed-exn "~a requests of the peer wait, and none was done within ~a s" (connection-queued c) request-timeout))))
    (define alive-deadline (keepalive! c t))
    (define sending? (< (backlog) limit))
    ;; a peer that asks without end and does not read the answers must wait
    ;; (the applications' data alone stays below the limit and one piece)
    (when (> (conn-queued engine) (max (* 8 limit) (+ limit 262144))) (raise (stop DISCONNECT-BY-APPLICATION "too much output waits" (closed-exn "the peer does not read"))))
    (define reading? (and (or (not blocked?) (< (backlog) (* 4 limit))) (not held?) (not (conn-full? engine))))
    (define deadline
      (for/fold ([d #f]) ([x (list (and (not (conn-authenticated? engine)) login-deadline) request-deadline alive-deadline (conn-deadline engine))])
        (cond [(not x) d] [(not d) x] [else (min d x)])))
    ;; A channel whose window is used up is in no event, but it may have ended. So as long as not everything was looked at
    ;; and there is room, this does not wait.
    (define wait-until (if (and more? sending?) t deadline))
    (define sources
      (if sending?
          (for*/list ([ch (in-list (hash-values (connection-channels c)))] #:when (positive? (mux-sendable (conn-mux engine) (channel-id ch))) [s (in-list (channel-outs ch))]) (car s))
          '()))
    (define what
      (apply sync/timeout (and wait-until (max 0 (- wait-until t)))
             receive-evt (if reading? in-evt never-evt) (if blocked? out-evt never-evt) sources))
    (when (eq? what 'in)
      (define n (read-bytes-avail!* buf in))
      (cond
        [(eof-object? n)
         (raise (stop #f "" (closed-exn "the peer ended the network connection")))]
        [(and (exact-integer? n) (positive? n))
         (set-connection-heard! c (now))
         (set-connection-asked! c 0)
         (conn-receive! engine buf 0 n)]
        [else (void)]))
    (loop)))

;; writes without blocking what is ready -> whether something is left
(define (write-some! c)
  (define engine (connection-engine c))
  (define out (ssh-stream-out (connection-stream c)))
  (let loop ()
    (unless (connection-pending c)
      (set-connection-pending! c (conn-take-output! engine))
      (set-connection-pending-start! c 0))
    (define bs (connection-pending c))
    (cond
      [(not bs) #f]
      [else
       (define start (connection-pending-start c))
       (define n (write-bytes-avail* bs out start))
       (cond
         [(or (not n) (eqv? n 0)) #t]
         [else
          (set-connection-pending-start! c (+ start n))
          (when (= (+ start n) (bytes-length bs)) (set-connection-pending! c #f))
          (loop)])])))

;; -> when to look again, or #f
(define (keepalive! c t)
  (define every (session-config-keepalive (connection-config c)))
  (cond
    [(not (and every (conn-authenticated? (connection-engine c)))) #f]
    [else
     (define asked (connection-asked c))
     (define due (+ (connection-heard c) (* every (add1 asked))))
     (cond
       [(< t due) due]
       [(>= asked (session-config-keepalive-count (connection-config c)))
        (raise (stop #f "" (closed-exn "the peer has not answered for ~a s" (exact->inexact (/ (round (* 10 (- t (connection-heard c)))) 10)))))]
       [else
        (set-connection-asked! c (add1 asked))
        ;; a refusal is as good an answer as any
        (mux-global-request! (conn-mux (connection-engine c)) "keepalive@openssh.com" #"" void)
        (write-some! c)
        (+ (connection-heard c) (* every (+ 2 asked)))])]))

;; moves output of the application into the channel -> whether there was any
(define (pump! c ch buf)
  (define mux (conn-mux (connection-engine c)))
  (for/fold ([any? #f]) ([s (in-list (channel-outs ch))])
    (define room (min 32768 (mux-sendable mux (channel-id ch))))
    ;; EOF needs no window
    (define n (if (positive? room)
                  (read-bytes-avail!* buf (car s) 0 room)
                  (if (eof-object? (peek-bytes-avail!* buf 0 #f (car s) 0 1)) eof 0)))
    (cond
      [(eof-object? n)
       (set-channel-outs! ch (remq s (channel-outs ch)))
       (when (null? (channel-outs ch))
         (mux-eof! mux (channel-id ch))
         (when (channel-closing? ch) (mux-close! mux (channel-id ch))))
       #t]
      [(eqv? n 0) any?]
      [else (mux-send! mux (channel-id ch) buf 0 n (cdr s)) #t])))

(define (events! c)
  (let loop ()
    (define e (and (not (crowded? c)) (conn-next! (connection-engine c) (now))))
    (when e (event! c e) (loop))))

;; runs proc in a thread and hands its result, or its exception, to `then` in the loop, unless the connection has ended
(define (aside c proc then)
  (define t
    (parameterize-break #f              ; a break is for proc only
      (thread (lambda ()
                (define v (with-handlers ([(lambda (e) #t) (lambda (e) (if (exn? e) e (exn:fail (raised-text e) (current-continuation-marks))))])
                            (parameterize-break #t (proc))))
                (tell! c (lambda ()
                           (set-connection-asides! c (remq t (connection-asides c)))
                           (unless (connection-failure c) (then v))))))))
  (set-connection-asides! c (cons t (connection-asides c))))

(define (event! c e)
  (define engine (connection-engine c))
  (define mux (conn-mux engine))
  (define (channel-of id) (hash-ref (connection-channels c) id #f))
  (cond
    [(channel-data? e)
     (define ch (channel-of (channel-data-id e)))
     (define bs (channel-data-bytes e))
     (define code (channel-data-code e))
     (set-channel-received! ch (+ (channel-received ch) (bytes-length bs)))
     (cond [(not code) (unless (channel-in-closed? ch) (write-bytes bs (channel-in-to ch)))]
           ;; other kinds of extended data are not defined; they are dropped
           [(eqv? code 1) (unless (channel-err-closed? ch) (write-bytes bs (channel-err-to ch)))])
     (count-read! c ch)]
    [(channel-requested? e)
     (define ch (channel-of (channel-requested-id e)))
     (define id (channel-requested-id e))
     (unless (channel-calls ch) (set-channel-calls! ch (make-runner)))
     (queue! c (channel-calls ch) (bytes-length (channel-requested-data e))
              (lambda ()
                (define ok? (with-handlers ([(lambda (e) #t) (lambda (e) (note! c (raised-text e)) #f)])
                              ((channel-on-request ch) ch (channel-requested-name e) (channel-requested-data e))))
                (when (channel-requested-reply? e) (tell! c (lambda () (mux-reply! mux id (and ok? #t)))))
                (when (procedure? ok?) (ok?))))]
    [(channel-replied? e)
     (define ch (channel-of (channel-replied-id e)))
     (set-channel-replies! ch (remq (channel-replied-tag e) (channel-replies ch)))
     (answer! c (channel-replied-tag e) (channel-replied-ok? e))]
    [(channel-ended? e) (channel-eof! (channel-of (channel-ended-id e)))]
    [(channel-closed? e)
     (define ch (channel-of (channel-closed-id e)))
     (hash-remove! (connection-channels c) (channel-closed-id e))
     (channel-gone! c ch #f)]
    [(channel-writable? e) (void)]
    [(channel-opened? e)
     (define ch (channel-of (channel-opened-id e)))
     (set-channel-open-data! ch (channel-opened-data e))
     (opened! ch ch)]
    [(channel-open-failed? e)
     (define ch (channel-of (channel-open-failed-id e)))
     (hash-remove! (connection-channels c) (channel-open-failed-id e))
     (define text (channel-open-failed-description e))
     (opened! ch
              (exn:fail:ssh:open (format "ssh: the peer refused the channel: ~a" (if (equal? text "") (format "code ~a" (channel-open-failed-code e)) text))
                                 (current-continuation-marks) (channel-open-failed-code e)))]
    [(channel-asked? e)
     (define id (channel-asked-id e))
     (define (over!) (set-connection-running! c (sub1 (connection-running c))))
     (define (full?) (>= (connection-running c) (session-config-max-channels (connection-config c))))
     (define (admit!)
       (set-connection-running! c (add1 (connection-running c)))
       (aside c (lambda () ((connection-on-channel c) (channel-asked-type e) (channel-asked-data e)))
              (lambda (r)
                (cond
                  [(accept-channel? r)
                   (define ch (new-channel c id (accept-channel-on-request r) (accept-channel-err-out? r)))
                   (hash-set! (connection-channels c) id ch)
                   (mux-accept! mux id (accept-channel-data r))
                   (thread (lambda ()
                             ;; nobody serves the channel after an exception
                             (with-handlers ([(lambda (e) #t) (lambda (e) (note! c (raised-text e)) (channel-close! ch #:now? #t))])
                               (parameterize-break #t ((accept-channel-run r) ch)))
                             (tell! c over!)))]
                  [(refuse-channel? r) (over!) (mux-reject! mux id (refuse-channel-code r) (refuse-channel-description r))]
                  [else (over!) (mux-reject! mux id OPEN-CONNECT-FAILED (if (exn? r) (exn-message r) "refused"))]))))
     ;; The peer may open a channel as soon as it sees another one closed, when that one's `run` is just about to
     ;; return. So a full connection refuses only what still finds no place after a moment.
     (if (full?)
         (aside c (lambda () (let loop ([n 20]) (when (and (positive? n) (full?)) (sleep 0.05) (loop (sub1 n)))))
                (lambda (r) (if (full?) (mux-reject! mux id OPEN-RESOURCE-SHORTAGE "too much is still running") (admit!))))
         (admit!))]
    [(global-requested? e)
     (define reply? (global-requested-reply? e))
     (queue! c (connection-calls c) (bytes-length (global-requested-data e))
              (lambda ()
                (define r (with-handlers ([(lambda (e) #t) (lambda (e) (note! c (raised-text e)) #f)])
                            ((connection-on-global c) (global-requested-name e) (global-requested-data e))))
                (when reply? (tell! c (lambda () (mux-global-reply! mux (if (eq? r #t) #"" r)))))))]
    [(global-replied? e) (define tag (global-replied-tag e)) (if (cell? tag) (answer! c tag (global-replied-data e)) (void))]
    [(transport-host-key? e)
     (aside c (lambda () ((connection-verify-key c) (transport-host-key-public e) (transport-host-key-algorithm e)))
            (lambda (r)
              (cond [(eq? r #t) (conn-accept-host-key! engine (now))]
                    [else (define text (if (exn? r) (exn-message r) "the server's host key was not accepted"))
                          (raise (stop DISCONNECT-HOST-KEY-NOT-VERIFIABLE "host key not accepted" (if (exn? r) r (closed-exn text #:code DISCONNECT-HOST-KEY-NOT-VERIFIABLE))))])))]
    [(auth-ask? e) (aside c (auth-ask-run e) (lambda (r) (conn-auth-answer! engine r)))]
    [(auth-banner? e) (queue! c (connection-calls c) (string-length (auth-banner-text e)) (lambda () (guarded c (connection-on-banner c) (auth-banner-text e))))]
    [(auth-note? e)
     (set-connection-notes! c (cons (auth-note-text e) (take-up-to 20 (connection-notes c))))
     (note! c (auth-note-text e) #:in-loop? #t)]
    [(auth-success? e)
     (set-connection-user! c (auth-success-user e))
     (set-connection-info! c (auth-success-info e))
     (set-connection-method! c (auth-success-method e))
     (set-connection-signature! c (auth-success-signature e))
     (semaphore-post (connection-logged-in c))]
    [(auth-failure? e)
     (raise (stop DISCONNECT-NO-MORE-AUTH-METHODS "no credential was accepted"
                  (exn:fail:ssh:auth (format "ssh: the server accepted no credential; tried: ~a; it would take: ~a~a" (auth-failure-tried e) (auth-failure-methods e)
                                             (apply string-append (for/list ([n (reverse (connection-notes c))]) (string-append "\n  " n))))
                                     (current-continuation-marks) (auth-failure-methods e) (reverse (connection-notes c)))))]
    [(transport-disconnected? e)
     (raise (stop #f "" (closed-exn "the peer closed the connection: ~a (code ~a)" #:code (transport-disconnected-code e) #:by-peer? #t
                                    (transport-disconnected-description e) (transport-disconnected-code e))))]
    [else (error 'ssh-connection "unknown event ~e" e)]))

(define (opened! ch v) (define k (channel-on-open ch)) (set-channel-on-open! ch #f) (k v))

(define (take-up-to n l) (if (> (length l) n) (take l n) l))
;; what the application's procedures raise, which may be anything
(define (raised-text e) (if (exn? e) (exn-message e) (format "raised ~e" e)))
(define (guarded c proc . args) (with-handlers ([(lambda (e) #t) void]) (apply proc args)))
(define (note! c text #:in-loop? [in-loop? #f]) (queue! c (connection-calls c) (string-length text) (lambda () (guarded c (connection-on-note c) text)) #:in-loop? in-loop?))

;; questions to the peer: the cell gets the answer, or the failure of the connection
(define (await! c cl) (set-connection-waiting! c (cons cl (connection-waiting c))))
(define (answer! c cl v) (set-connection-waiting! c (remq cl (connection-waiting c))) (cell-set! cl v))

;; Asks the loop for something that ends with an answer: start: cell -> void, run in the loop
(define (ask c start)
  (define cl (make-cell))
  (tell! c (lambda () (cond [(connection-failure c) => (lambda (e) (cell-set! cl e))] [else (await! c cl) (start cl)])))
  ;; a message to a thread that has just ended is lost
  (define v (sync (cell-evt cl) (wrap-evt (connection-closed-evt c) (lambda (_) (if (cell-value cl) (unbox (cell-value cl)) (connection-failure c))))))
  (if (exn? v) (raise-closed v) v))

;; ================================ operations

;; a global request -> the answer's data (bytes), or #f when refused; without reply? at once #t
(define (connection-request c name data #:reply? [reply? #t])
  (connection-ready c)
  (cond [reply? (ask c (lambda (cl) (mux-global-request! (conn-mux (connection-engine c)) name data cl)))]
        [else (tell! c (lambda () (unless (connection-failure c) (mux-global-request! (conn-mux (connection-engine c)) name data)))) #t]))

;; -> channel, once the peer has confirmed; exn:fail:ssh:open when it refuses
;; on-request: channel name data -> boolean, for the peer's requests on this channel
(define (connection-open c type data #:on-request [on-request (lambda (ch name data) #f)] #:err-out? [err-out? #f])
  (connection-ready c)
  (define me (current-thread))
  (define abandoned? #f)
  (define opened #f)
  (with-handlers ([exn:break? (lambda (e)
                                (tell! c (lambda () (set! abandoned? #t) (when opened (close-now! c opened))))
                                (raise e))])
    (ask c (lambda (cl)
             (define ch (new-channel c #f on-request err-out?))
             (set-channel-on-open! ch (lambda (v)
                                        (when (channel? v)
                                          (set! opened v)
                                          ;; whoever asked may be gone by now
                                          (when (or abandoned? (thread-dead? me)) (close-now! c v)))
                                        (answer! c cl v)))
             (set-channel-id! ch (mux-open! (conn-mux (connection-engine c)) type data))
             (hash-set! (connection-channels c) (channel-id ch) ch)))))

;; -> whether the peer accepted; without reply? at once #t
(define (channel-send-request ch name data #:reply? [reply? #t])
  (define c (channel-connection ch))
  (define mux (conn-mux (connection-engine c)))
  (cond
    [reply?
     (ask c (lambda (cl)
              (cond [(mux-request! mux (channel-id ch) name data cl) (set-channel-replies! ch (cons cl (channel-replies ch)))]
                    [else (answer! c cl (closed-exn "the channel is closed"))])))]
    [else (tell! c (lambda () (unless (connection-failure c) (mux-request! mux (channel-id ch) name data)))) #t]))

;; Ends the channel for both directions. The output written so far still goes out first, unless now?.
(define (channel-close! ch #:now? [now? #f])
  (define c (channel-connection ch))
  (close-output-port (channel-out ch))
  (when (channel-err-out ch) (close-output-port (channel-err-out ch)))
  (tell! c (lambda ()
             (cond [(channel-gone? ch) (void)]
                   [(or now? (null? (channel-outs ch))) (close-now! c ch)]
                   [else (set-channel-closing?! ch #t)]))))
(define (close-now! c ch) (mux-close! (conn-mux (connection-engine c)) (channel-id ch)))
;; ready when the channel is closed in both directions, or the connection has ended
(define (channel-closed-evt ch) (wrap-evt (semaphore-peek-evt (channel-over ch)) void))

(define (channel->stream ch [peer #f])
  (ssh-stream (channel-in ch) (channel-out ch) (lambda () (channel-close! ch)) (lambda () (channel-close! ch #:now? #t)) peer))

;; ================================ channels

(define (new-channel c id on-request err-out?)
  (define limit (session-config-output-buffer (connection-config c)))
  (define-values (in-pipe in-to) (make-pipe))
  (define-values (err-pipe err-to) (make-pipe))
  (define-values (out-from out) (make-pipe limit))
  (define-values (err-from err-out) (if err-out? (make-pipe limit) (values #f #f)))
  (define ch
    (channel c id
             (reader 'ssh-channel in-pipe (lambda () ch) set-channel-in-closed?!)
             (reader 'ssh-channel-stderr err-pipe (lambda () ch) set-channel-err-closed?!)
             in-pipe err-pipe in-to err-to out err-out
             (cons (cons out-from #f) (if err-out? (list (cons err-from 1)) '()))
             0 0 #f #f #f on-request #f #f #f #f (make-semaphore 0) '() #f))
  ch)

(define (unread ch)
  (+ (if (channel-in-closed? ch) 0 (pipe-content-length (channel-in-pipe ch)))
     (if (channel-err-closed? ch) 0 (pipe-content-length (channel-err-pipe ch)))))
;; Is so much read that the window should open? Both the loop and readers ask this; a reader may see
;; `received` too small, but then the loop asks again itself, after it has updated it.
(define (due? ch)
  (define half (quotient (session-config-window (connection-config (channel-connection ch))) 2))
  (>= (- (channel-received ch) (unread ch) (channel-told ch)) half))
(define (count-read! c ch)
  (when (and (not (channel-gone? ch)) (due? ch))
    (define total (- (channel-received ch) (unread ch)))
    (mux-consumed! (conn-mux (connection-engine c)) (channel-id ch) (- total (channel-told ch)))
    (set-channel-told! ch total)))

;; the pipe as the application sees it: reading tells the loop, and after a failure the end is an exception
(define (reader name pipe get-channel set-closed!)
  (define (read-tells!)
    (define ch (get-channel))
    (when (due? ch) (define c (channel-connection ch)) (tell! c (lambda () (count-read! c ch)))))
  (define (check-eof n) (if (and (eof-object? n) (channel-failure (get-channel))) (raise-closed (channel-failure (get-channel))) n))
  (define again (wrap-evt pipe (lambda (_) 0)))
  (make-input-port name
                   (lambda (bs)
                     (define n (check-eof (read-bytes-avail!* bs pipe)))
                     (cond [(eqv? n 0) again]
                           [else (unless (eof-object? n) (read-tells!)) n]))
                   (lambda (bs skip progress)
                     (define n (check-eof (peek-bytes-avail!* bs skip progress pipe)))
                     (cond [(not (eqv? n 0)) n]
                           [(and progress (sync/timeout 0 progress)) #f]
                           [else (wrap-evt (peek-bytes-avail!-evt (make-bytes 1) skip progress pipe) (lambda (_) 0))]))
                   (lambda ()
                     (define ch (get-channel))
                     (set-closed! ch #t)
                     (close-input-port pipe)
                     ;; what lies there counts as read
                     (define c (channel-connection ch))
                     (tell! c (lambda () (count-read! c ch))))
                   (lambda () (port-progress-evt pipe))
                   (lambda (k progress done)
                     (define ok? (port-commit-peeked k progress done pipe))
                     (when ok? (read-tells!))
                     ok?)))

(define (channel-eof! ch)
  (close-output-port (channel-in-to ch))
  (close-output-port (channel-err-to ch)))

;; the channel does not exist any more; failure: an exception when it did not end in order, else #f
(define (channel-gone! c ch failure)
  (set-channel-gone?! ch #t)
  (set-channel-failure! ch failure)
  (channel-eof! ch)
  (set-channel-outs! ch '())
  ;; a writer gets an exception
  (close-output-port (channel-out ch))
  (when (channel-err-out ch) (close-output-port (channel-err-out ch)))
  (when (channel-on-open ch) (opened! ch failure))
  (for ([r (in-list (channel-replies ch))]) (answer! c r (or failure (closed-exn "the channel is closed"))))
  (set-channel-replies! ch '())
  ;; after the handlers of all its requests
  (define (finish) (semaphore-post (channel-over ch)))
  (define calls (channel-calls ch))
  (cond
    [calls
     (run-in! calls finish) (run-in! calls #f)
     ;; the runner may be ended by its custodian before it gets there
     (parameterize ([current-custodian watchers]) (void (thread (lambda () (sync calls) (finish)))))]
    [else (finish)]))
