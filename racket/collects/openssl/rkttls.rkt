#lang racket/base

;; Racket ports over rkttls (racket/src/rkttls), TLS 1.3 in C.
;;
;; `rkttls-connect` / `rkttls-wrap-client` run the handshake in the calling
;; thread and raise `exn:fail:rkttls` when it fails; no application data has
;; been sent then (rkttls contract C1). Afterwards the connection is a pair of
;; plain pipe ports moved by three threads:
;;
;;   reader:  TCP in -> rkttls_input / rkttls_read -> plaintext pipe -> app input port
;;   writer:  app output port -> plaintext pipe -> rkttls_write -> wire pipe
;;   sender:  wire pipe -> TCP out
;;
;; Every sequence of rkttls calls plus the copy of its output into the wire
;; pipe holds the connection's lock, so ciphertext produced by the reader
;; (KeyUpdate replies, alerts) and by the writer cannot be reordered. The wire
;; pipe is unbounded so that holding the lock never waits on the network; the
;; writer stops taking plaintext while more than `wire-limit` bytes are
;; queued there.
;;
;; End of the input port: the peer sent close_notify, or the transport ended
;; without it, or the connection failed. `rkttls-port-status` tells them apart
;; ('close-notify, 'eof, 'error); a protocol without its own length framing
;; must treat 'eof as a possible truncation (RFC 8446 section 6.1).
;; Closing the output port sends close_notify and then closes the TCP write
;; side; `rkttls-abandon-port` closes it without either (the TCP connection is
;; then closed once the input side has ended).
;;
;; The C connection is freed when the connection ends, when the custodian that
;; was current at connect time shuts down (its threads and TCP ports go with
;; it), or by a finalizer. A custodian shutdown also ends the application's
;; ports, which belong to no custodian: reading the input port gives EOF, writes
;; to the output port are dropped, and the status becomes 'error with code
;; 'shutdown.

(require racket/tcp
         ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         (only-in '#%flfxnum fx+ fx- fx* fx= fx< fx> fx<= fx>= fxmin fxmax fxquotient)
         "private/rkttls-ffi.rkt")

(provide rkttls-available?
         rkttls-client-context
         rkttls-server-context
         rkttls-context?
         rkttls-context-trust-count
         rkttls-context-trust-skipped
         rkttls-default-client-context
         rkttls-connect
         rkttls-wrap-client
         rkttls-wrap-server
         rkttls-abandon-port
         rkttls-port?
         rkttls-port-status
         rkttls-port-info
         rkttls-system-trust-pem
         rkttls-live-connection-count
         (struct-out exn:fail:rkttls)
         ;; engine API (contract C2): no threads, no ports
         rkttls-engine?
         rkttls-engine-client
         rkttls-engine-server
         rkttls-engine-handshake!
         rkttls-engine-input!
         rkttls-engine-input-eof!
         rkttls-engine-output!
         rkttls-engine-output-pending
         rkttls-engine-read!
         rkttls-engine-write!
         rkttls-engine-shutdown!
         rkttls-engine-free!
         rkttls-engine-info
         rkttls-engine-lend!
         rkttls-engine-return!
         rkttls-records-open!
         rkttls-records-seal!
         rkttls-records-input-limit
         rkttls-records-open-room)

;; code: an RKTTLS_E_* name ('cert-untrusted, 'peer-alert, 'io, ...) or 'timeout
;; (in rkttls-port-info also 'shutdown: the connection's custodian was shut down);
;; alert-sent / alert-received: TLS alert descriptions, #f when none
(struct exn:fail:rkttls exn:fail:network (code alert-sent alert-received))

(define (raise-tls who code fmt . args)
  (raise (exn:fail:rkttls (string-append (symbol->string who) ": " (apply format fmt args))
                          (current-continuation-marks)
                          code #f #f)))

;; ---- contexts

;; The C context is freed by a finalizer. A connection keeps its context record
;; in a field (conn-ctx), so the context lives as long as the connection is
;; reachable; when both become unreachable together their finalizers may run in
;; either order, which is safe because rkttls_free does not touch the context.
(struct rkttls-context (ptr role))

(define (context-ptr who ctx)
  (unless (rkttls-context? ctx) (raise-argument-error who "rkttls-context?" ctx))
  (rkttls-context-ptr ctx))

;; C strings arrive as byte strings (rkttls-ffi.rkt); bytes that are not UTF-8,
;; e.g. from the peer's certificate in an error message, become U+FFFD
(define (c-string b) (and b (bytes->string/utf-8 b #\uFFFD)))

(define (make-context who ptr role)
  (unless ptr (raise-tls who 'nomem "cannot create a context"))
  (define err (c-string (rkttls_ctx_error ptr)))
  (when err
    (rkttls_ctx_free ptr)
    (raise-tls who 'internal "~a" err))
  (define ctx (rkttls-context ptr role))
  (register-finalizer ctx (lambda (c) (rkttls_ctx_free (rkttls-context-ptr c))))
  ctx)

(define (check-available who)
  (unless rkttls-available?
    (raise (exn:fail:unsupported (format "~a: librkttls is not available in this Racket" who)
                                 (current-continuation-marks)))))

(define (alpn->string who alpn)
  (unless (and (list? alpn) (andmap string? alpn))
    (raise-argument-error who "(listof string?)" alpn))
  (if (null? alpn)
      #f
      (apply string-append (car alpn) (map (lambda (p) (string-append "," p)) (cdr alpn)))))

;; System trust anchors as PEM bytes, from the same places as the `openssl`
;; library's default verify sources: the macOS system roots keychain, or the
;; first CA bundle file that exists. Cached for ten minutes.
(define system-trust-cache #f)    ; (cons loaded-at-ms pem) or #f
(define (rkttls-system-trust-pem)
  (define now (current-inexact-milliseconds))
  (cond
    [(and system-trust-cache (< (- now (car system-trust-cache)) 600000))
     (cdr system-trust-cache)]
    [else
     (define pem
       (case (system-type 'os*)
         [(macosx)
          (define-values (sp out in err)
            (subprocess #f #f #f "/usr/bin/security" "find-certificate" "-a" "-p"
                        "/System/Library/Keychains/SystemRootCertificates.keychain"))
          (close-output-port in)
          (define drain-err (thread (lambda () (let loop () (unless (eof-object? (read-bytes 4096 err)) (loop))))))
          (define bs (let ([o (open-output-bytes)])
                       (let loop ()
                         (define b (read-bytes 65536 out))
                         (unless (eof-object? b) (write-bytes b o) (loop)))
                       (get-output-bytes o)))
          (thread-wait drain-err)
          (close-input-port out) (close-input-port err)
          (subprocess-wait sp)
          bs]
         [else
          (define f (for/first ([p (in-list '("/etc/ssl/certs/ca-certificates.crt"
                                              "/etc/pki/tls/certs/ca-bundle.crt"
                                              "/etc/ssl/cert.pem"))]
                                #:when (file-exists? p))
                      p))
          (if f (call-with-input-file f (lambda (i) (read-bytes (file-size f) i))) #"")]))
     (set! system-trust-cache (cons now pem))
     pem]))

;; Limits a context is created with (rkttls_ctx_set_handshake_limit,
;; rkttls_ctx_set_early_data_replay in rkttls.h); #f leaves the library default.
;;   handshake-limit: the longest handshake message accepted, in bytes; default
;;     65536 for a server, 131072 for a client. A longer one fails the handshake
;;     as soon as its header arrives.
;;   early-data-entries: server, QUIC 0-RTT: how many accepted tickets are
;;     remembered at a time against replay; default 65536, 0 turns 0-RTT off.
;;     While they are all in use 0-RTT is rejected, the handshake goes on.
;;   early-data-window-ms: how far the ticket age the client reports may be from
;;     the server's; default 10000. An entry is kept for twice the window.
(define (check-limit who v lo hi)
  (unless (or (not v) (and (exact-integer? v) (<= lo v hi)))
    (raise-argument-error who (format "(or/c #f (integer-in ~a ~a))" lo hi) v)))
(define max-handshake-limit 1048576)
(define max-early-data-entries 16777216)
(define max-early-data-window-ms 7200000)    ; the lifetime of a ticket
(define default-early-data-entries 65536)    ; as in rkttls.c, for when only one of the two is given
(define default-early-data-window-ms 10000)
(define (set-handshake-limit! who ptr limit)
  (when (and limit (< (rkttls_ctx_set_handshake_limit ptr limit) 0))
    (raise-tls who 'internal "cannot set the handshake limit")))

;; trust: a list of sources, each 'system, a path of a PEM file, (list 'pem bytes)
;; or (list 'der bytes). Racket reads the files; rkttls is handed bytes.
(define (rkttls-client-context #:trust [trust '(system)]
                               #:verify? [verify? #t]
                               #:alpn [alpn '()]
                               #:tickets? [tickets? #t]
                               #:handshake-limit [handshake-limit #f])
  (define who 'rkttls-client-context)
  (check-limit who handshake-limit 1 max-handshake-limit)
  (check-available who)
  (define ctx (make-context who (rkttls_ctx_new_client #f (if verify? 1 0) (alpn->string who alpn)) 'client))
  (define ptr (rkttls-context-ptr ctx))
  (define (add-pem! bs)
    (when (< (rkttls_ctx_add_trust_pem ptr bs (bytes-length bs)) 0)
      (raise-tls who 'internal "cannot add trust anchors: ~a" (or (c-string (rkttls_ctx_error ptr)) "refused"))))
  (when verify?
    (for ([src (in-list trust)])
      (cond
        [(eq? src 'system) (add-pem! (rkttls-system-trust-pem))]
        [(path-string? src) (add-pem! (read-pem-file who src))]
        [(and (list? src) (= 2 (length src)) (eq? 'pem (car src)) (bytes? (cadr src))) (add-pem! (cadr src))]
        [(and (list? src) (= 2 (length src)) (eq? 'der (car src)) (bytes? (cadr src)))
         (define bs (cadr src))
         (when (< (rkttls_ctx_add_trust_der ptr bs (bytes-length bs)) 0)
           (raise-tls who 'internal "cannot add a trust anchor: ~a" (or (c-string (rkttls_ctx_error ptr)) "refused")))]
        [else (raise-argument-error who "(listof (or/c 'system path-string? (list/c 'pem bytes?) (list/c 'der bytes?)))" trust)])))
  (unless tickets? (rkttls_ctx_set_tickets ptr 0))
  (set-handshake-limit! who ptr handshake-limit)
  ctx)

;; Racket reads every file, so a path is resolved against `current-directory`
;; and checked by the current security guard; rkttls only gets bytes.
(define (read-pem-file who path)
  (unless (path-string? path) (raise-argument-error who "path-string?" path))
  (call-with-input-file* path
    (lambda (i)
      (define o (open-output-bytes))
      (let loop ()
        (define b (read-bytes 65536 i))
        (unless (eof-object? b) (write-bytes b o) (loop)))
      (get-output-bytes o))))

(define (rkttls-server-context cert-chain-pem-path key-pem-path
                               #:alpn [alpn '()]
                               #:handshake-limit [handshake-limit #f]
                               #:early-data-entries [early-data-entries #f]
                               #:early-data-window-ms [early-data-window-ms #f])
  (define who 'rkttls-server-context)
  (check-limit who handshake-limit 1 max-handshake-limit)
  (check-limit who early-data-entries 0 max-early-data-entries)
  (check-limit who early-data-window-ms 0 max-early-data-window-ms)
  (check-available who)
  (define alpn-str (alpn->string who alpn))
  (define chain (read-pem-file who cert-chain-pem-path))
  (define key (read-pem-file who key-pem-path))
  (define ptr (rkttls_ctx_new_server_pem chain (bytes-length chain) key (bytes-length key) alpn-str))
  (bytes-fill! key 0)   ; rkttls parsed its own copy of the private key and cleared it
  (define ctx (make-context who ptr 'server))
  (set-handshake-limit! who ptr handshake-limit)
  (when (or early-data-entries early-data-window-ms)
    (when (< (rkttls_ctx_set_early_data_replay ptr
                                               (or early-data-entries default-early-data-entries)
                                               (or early-data-window-ms default-early-data-window-ms))
             0)
      (raise-tls who 'internal "cannot set the 0-RTT limits")))
  ctx)

(define (rkttls-context-trust-count ctx) (rkttls_ctx_trust_count (context-ptr 'rkttls-context-trust-count ctx)))
(define (rkttls-context-trust-skipped ctx) (rkttls_ctx_trust_skipped (context-ptr 'rkttls-context-trust-skipped ctx)))

;; One shared client context with the system roots and ALPN http/1.1; sharing it
;; lets connections resume sessions with tickets from earlier ones. Set once by
;; compare-and-swap, not under a lock: a caller killed while loading the roots
;; must not leave a lock taken. Callers that race the first time may each load
;; the roots; one context is kept and the others are freed by their finalizers.
;; box-cas! can fail spuriously, so it is retried until the box holds a
;; context; the fences publish the context's initialization to callers in
;; other parallel threads.
(define default-client-context (box #f))
(define (rkttls-default-client-context)
  (define (current) (let ([c (unbox default-client-context)]) (when c (memory-order-acquire)) c))
  (or (current)
      (let ([ctx (rkttls-client-context #:alpn '("http/1.1"))])
        (memory-order-release)
        (let loop ()
          (or (current)
              (if (box-cas! default-client-context #f ctx) ctx (loop)))))))

;; ---- connections

(define read-limit 65536)     ; plaintext buffered for the application's input port
(define write-limit 65536)    ; plaintext the application may write ahead of encryption
(define wire-limit 262144)    ; ciphertext queued for the sender before the writer pauses
(define chunk 16384)

(struct conn (ctx
              [engine #:mutable]          ; cpointer, #f once freed
              lock
              [status #:mutable]          ; 'open 'close-notify 'eof 'error 'closed-by-application
              [error #:mutable]           ; message string or #f
              [code #:mutable]            ; error-code symbol or #f
              [alert-sent #:mutable]
              [alert-received #:mutable]
              [abandoned? #:mutable]
              [unregister #:mutable]      ; drops the custodian registration, or #f
              [app-ends #:mutable]        ; (cons plain-out plain-in): the far ends of the application's ports, or #f
              [lent #:mutable]            ; the rkttls-records that has the engine now, or #f
              info))                      ; hash from the handshake

(define port->conn (make-weak-hasheq))

;; connections whose engine has not been freed yet (for tests)
(define live-connections 0)
(define (rkttls-live-connection-count) live-connections)

(define (locked c thunk) (call-with-semaphore (conn-lock c) thunk))

;; Every rkttls call on a connection runs inside `with-engine`, in atomic mode:
;; a custodian shutdown frees the engine (also in atomic mode), so it cannot
;; happen between the check and the call. The body makes FFI calls only, no
;; port operations; it yields `default` once the engine is gone. Should the
;; body raise anyway, atomic mode ends before the exception goes on.
(define-syntax-rule (with-engine c t default body ...)
  (begin
    (start-atomic)
    (let ([r (with-handlers ([(lambda (e) #t) (lambda (e) (end-atomic) (raise e))])
               (let ([t (conn-engine c)])
                 (if t (let () body ...) default)))])
      (end-atomic)
      r)))

(define (free-engine!/atomic c)
  (define t (conn-engine c))
  (when t
    (set-conn-engine! c #f)
    (set! live-connections (sub1 live-connections))
    (rkttls_free t)))

;; custodian shutdown (or finalization) of a running connection: the pipe ports the
;; application holds belong to no custodian, so close their far ends: reading the
;; input port gives EOF, writes to the output port are dropped. An engine (app-ends
;; 'engine) only records the reason. In atomic mode.
(define (close-app-ends!/atomic c)
  (define ends (conn-app-ends c))
  (when ends
    (set-conn-app-ends! c #f)
    (when (eq? (conn-status c) 'open) (set-conn-status! c 'error))
    (unless (conn-error c)
      (set-conn-error! c "the connection's custodian was shut down")
      (set-conn-code! c 'shutdown))
    (when (pair? ends)
      (close-output-port (car ends))
      (close-input-port (cdr ends)))))

(define (free-engine! c)
  (call-as-atomic (lambda () (free-engine!/atomic c)))
  (define unregister (conn-unregister c))
  (when unregister
    (set-conn-unregister! c #f)
    (unregister c)))

;; move all queued ciphertext out of the engine; `put` receives (bytes start end)
(define (drain! c buf put)
  (let loop ()
    (define k (with-engine c t 0 (rkttls_output t buf (bytes-length buf))))
    (when (> k 0)
      (put buf 0 k)
      (loop))))

(define (record-error! c)
  (when (eq? (conn-status c) 'open)
    (set-conn-status! c 'error))
  (unless (conn-error c)
    (define v (with-engine c t #f
                (vector (rkttls_error_string t) (rkttls_error_code t)
                        (rkttls_alert_sent t) (rkttls_alert_received t))))
    (cond
      [v
       (set-conn-error! c (c-string (vector-ref v 0)))
       (set-conn-code! c (error-code->symbol (vector-ref v 1)))
       (set-conn-alert-sent! c (and (>= (vector-ref v 2) 0) (vector-ref v 2)))
       (set-conn-alert-received! c (and (>= (vector-ref v 3) 0) (vector-ref v 3)))]
      [else
       (set-conn-error! c "the connection was shut down")
       (set-conn-code! c 'internal)])))

(define (handshake-exn who c host)
  (exn:fail:rkttls (format "~a: TLS handshake~a failed: ~a" who
                           (if host (format " with ~a" host) "")
                           (conn-error c))
                   (current-continuation-marks)
                   (conn-code c) (conn-alert-sent c) (conn-alert-received c)))

;; Client side over existing ports. server-name: SNI, certificate name check and
;; ticket cache key; required when the context verifies certificates (without it
;; the handshake fails with code 'cert-hostname before anything is sent).
;; timeout: seconds for the handshake, or #f.
(define (rkttls-wrap-client tcp-in tcp-out
                            #:context [ctx (rkttls-default-client-context)]
                            #:server-name [server-name #f]
                            #:timeout [timeout #f]
                            #:close-on-fail? [close-on-fail? #t])
  (define who 'rkttls-wrap-client)
  (check-available who)
  (define ptr (context-ptr who ctx))
  (unless (eq? 'client (rkttls-context-role ctx)) (raise-argument-error who "a client context" ctx))
  (start who ctx (lambda () (rkttls_new_engine ptr server-name)) tcp-in tcp-out server-name timeout close-on-fail?))

(define (rkttls-wrap-server tcp-in tcp-out
                            #:context ctx
                            #:timeout [timeout #f]
                            #:close-on-fail? [close-on-fail? #t])
  (define who 'rkttls-wrap-server)
  (check-available who)
  (define ptr (context-ptr who ctx))
  (unless (eq? 'server (rkttls-context-role ctx)) (raise-argument-error who "a server context" ctx))
  (start who ctx (lambda () (rkttls_new_engine ptr #f)) tcp-in tcp-out #f timeout close-on-fail?))

(define (rkttls-connect host port
                        #:context [ctx (rkttls-default-client-context)]
                        #:server-name [server-name host]
                        #:timeout [timeout #f])
  (check-available 'rkttls-connect)
  ;; the caller never sees the TCP ports when this escapes, by an error or a break, so they are closed
  ;; then. Breaks are disabled where one could fall between the opening of the ports and the handler.
  (define breaks? (break-enabled))
  (parameterize-break #f
    (define-values (in out) (if breaks? (tcp-connect/enable-break host port) (tcp-connect host port)))
    (with-handlers ([(lambda (e) #t) (lambda (e) (close-tcp in out) (raise e))])
      (parameterize-break breaks?
        (rkttls-wrap-client in out #:context ctx #:server-name server-name #:timeout timeout)))))

(define (close-tcp in out)
  (close-input-port in)
  (with-handlers ([exn:fail? void]) (close-output-port out)))

(define (new-conn who ctx new-engine)
  (define c (conn ctx #f (make-semaphore 1) 'open #f #f #f #f #f #f #f #f (make-hasheq)))
  ;; the engine is freed when the current custodian shuts down, or when `c` becomes
  ;; unreachable, or when the connection ends; `c` holds `ctx` (see "contexts" above)
  (call-as-atomic
   (lambda ()
     (define t (new-engine))
     (when t
       (set-conn-engine! c t)
       (set! live-connections (add1 live-connections))
       (register-finalizer-and-custodian-shutdown
        c (lambda (c) (free-engine!/atomic c) (close-app-ends!/atomic c))
        #:custodian-available (lambda (unregister) (set-conn-unregister! c unregister))))))
  (unless (conn-engine c) (raise-tls who 'nomem "cannot create a connection"))
  c)

;; handshake results into (conn-info c)
(define (record-info! c)
  (define info
    (with-engine c t #f
      (list (rkttls_alpn_selected t) (rkttls_cipher_name t) (rkttls_group_name t)
            (= 1 (rkttls_resumed t)) (= 1 (rkttls_hrr t)))))
  (when info
    (for ([k (in-list '(alpn cipher group resumed? hello-retry?))]
          [v (in-list info)])
      (define d (if (bytes? v) (c-string v) v))
      (hash-set! (conn-info c) k (if (equal? d "") #f d)))))

;; Write all of bs[s,e), leaving nothing in out's own buffer: closing out then never waits to write
;; what a buffer holds, and a TCP port can keep its default buffer mode, with which Racket sets
;; TCP_NODELAY (mode 'none clears it, and small records then wait for the peer's delayed ACK)
(define (write-through bs out s e)
  (let loop ([s s])
    (when (< s e) (loop (+ s (write-bytes-avail bs out s e))))))

(define (start who ctx new-engine tcp-in tcp-out host timeout close-on-fail?)
  (define c (new-conn who ctx new-engine))
  (define obuf (make-bytes chunk))
  (define ibuf (make-bytes chunk))
  (define deadline (and timeout (+ (current-inexact-milliseconds) (* 1000 timeout))))
  (define (where) (if host (format " with ~a" host) ""))
  (define (fail! e)
    (parameterize-break #f
      (when close-on-fail? (close-tcp tcp-in tcp-out))
      (free-engine! c))
    (raise e))
  (define (put-tcp bs s e) (write-through bs tcp-out s e))
  ;; handshake in this thread; pending = bytes read from TCP that the engine has not taken
  (define pending
    (with-handlers ([exn:fail:rkttls? fail!]
                    [exn:fail:network? (lambda (e)
                                         (set-conn-status! c 'error)
                                         (fail! (exn:fail:rkttls (format "~a: TLS handshake~a failed: ~a" who (where) (exn-message e))
                                                                 (current-continuation-marks) 'io #f #f)))]
                    ;; a break, too, leaves a handshake that cannot be finished
                    [(lambda (e) #t) fail!])
      (let loop ([pending #""])
        (define r (with-engine c t RKTTLS_ERROR (rkttls_handshake t)))
        (drain! c obuf put-tcp)
        (flush-output tcp-out)
        (cond
          [(= r RKTTLS_OK) pending]
          [(= r RKTTLS_WANT_WRITE) (loop pending)]
          [(= r RKTTLS_WANT_READ)
           (define more
             (cond
               [(positive? (bytes-length pending)) pending]
               [else
                (define left (and deadline (/ (max 0 (- deadline (current-inexact-milliseconds))) 1000.0)))
                (unless (sync/timeout left tcp-in)
                  (raise (exn:fail:rkttls (format "~a: TLS handshake~a timed out after ~a s" who (where) timeout)
                                          (current-continuation-marks) 'timeout #f #f)))
                (define k (read-bytes-avail!* ibuf tcp-in))
                (cond
                  [(eof-object? k) (with-engine c t (void) (rkttls_input_eof t)) #""]
                  [else (subbytes ibuf 0 k)])]))
           (cond
             [(zero? (bytes-length more)) (loop more)]
             [else
              (define taken (with-engine c t -1 (rkttls_input t more (bytes-length more))))
              (loop (if (< taken 0) #"" (subbytes more taken)))])]   ; after -1, the next call reports the error
          [else
           (record-error! c)
           (raise (handshake-exn who c host))]))))
  (record-info! c)
  (run c tcp-in tcp-out pending))

(define (run c tcp-in tcp-out pending0)
  (define-values (app-in plain-out) (make-pipe read-limit))
  (define-values (plain-in app-out) (make-pipe write-limit))
  (define-values (wire-in wire-out) (make-pipe))
  (set-conn-app-ends! c (cons plain-out plain-in))
  (define app-in-closed (port-closed-evt app-in))
  (define drained (make-semaphore 0))     ; sender -> writer: the wire pipe dropped below wire-limit
  (define drain-wanted? #f)
  (define wire-closed? #f)
  (define abandon-wire? #f)
  ;; called with the lock held; once the wire is closed (the application closed or abandoned its
  ;; output port, or the connection failed) the engine's output is dropped: the reader can still
  ;; produce some, such as the alert for a bad record or the answer to a KeyUpdate
  (define (put-wire bs s e)
    (unless wire-closed?
      (write-bytes bs wire-out s e)))
  (define (close-wire! abandon?)          ; called with the lock held
    (unless wire-closed?
      (set! wire-closed? #t)
      (set! abandon-wire? abandon?)
      (close-output-port wire-out)))

  ;; reader: TCP -> engine -> app input port
  (define reader
    (thread
     (lambda ()
       (define rbuf (make-bytes chunk))
       (define ibuf (make-bytes chunk))
       (define obuf (make-bytes chunk))
       (define (deliver! k)                ; #f when the application closed its input port
         ;; waits on the port itself, not on `write-bytes-avail-evt`: in Racket CS releases
         ;; through at least 9.3 a write evt on a full pipe raises a contract error in
         ;; `replace-evt` (fixed in this tree by 87c265d720; kept for unfixed releases)
         (let loop ([s 0])
           (cond
             [(= s k) #t]
             [(eq? (sync plain-out app-in-closed) app-in-closed) #f]
             [else (loop (+ s (or (write-bytes-avail* rbuf plain-out s k) 0)))])))
       (define (finish! status)
         (locked c (lambda ()
                     (when (eq? (conn-status c) 'open) (set-conn-status! c status))
                     (when (eq? status 'error)
                       (close-wire! #f))))
         (close-output-port plain-out)
         (close-input-port tcp-in))
       (let loop ([pending pending0])
         (define r
           (locked c (lambda ()
                       (define r (with-engine c t RKTTLS_ERROR (rkttls_read t rbuf chunk)))
                       (drain! c obuf put-wire)
                       (when (= r RKTTLS_ERROR) (record-error! c))
                       r)))
         (cond
           [(> r 0) (if (deliver! r) (loop pending) (finish! 'closed-by-application))]
           [(= r RKTTLS_WANT_WRITE) (loop pending)]
           [(= r RKTTLS_WANT_READ)
            (define more
              (cond
                [(positive? (bytes-length pending)) pending]
                [(eq? (sync tcp-in app-in-closed) app-in-closed) #f]
                [else
                 (define k (with-handlers ([exn:fail:network? (lambda (e) eof)])
                             (read-bytes-avail!* ibuf tcp-in)))
                 (cond
                   [(eof-object? k) (with-engine c t (void) (rkttls_input_eof t)) #""]
                   [else (subbytes ibuf 0 k)])]))
            (cond
              [(not more) (finish! 'closed-by-application)]
              [(zero? (bytes-length more)) (loop more)]
              [else
               (define taken (locked c (lambda () (with-engine c t -1 (rkttls_input t more (bytes-length more))))))
               (cond
                 [(and (= taken 0) (eq? more pending))
                  ;; the engine wanted input but took none of what is waiting: should not happen
                  (locked c (lambda ()
                              (unless (conn-error c)
                                (set-conn-error! c "rkttls took no input while waiting for input")
                                (set-conn-code! c 'internal))))
                  (finish! 'error)]
                 [else (loop (if (< taken 0) #"" (subbytes more taken)))])])]
           [(= r RKTTLS_CLOSED) (finish! 'close-notify)]
           [(= r RKTTLS_EOF) (finish! 'eof)]
           [else (finish! 'error)])))))

  ;; writer: app output port -> engine -> wire pipe; after a failure it keeps reading
  ;; and drops the data, so the application's writes do not block
  (define writer
    (thread
     (lambda ()
       (define wbuf (make-bytes chunk))
       (define obuf (make-bytes chunk))
       (let loop ()
         (let wait ()   ; nobody drains a closed wire: then the writer drops data without waiting
           (when (and (not wire-closed?) (> (pipe-content-length wire-in) wire-limit))
             (set! drain-wanted? #t)
             (when (and (not wire-closed?) (> (pipe-content-length wire-in) wire-limit))
               (semaphore-wait drained))
             (wait)))
         (define n (read-bytes-avail! wbuf plain-in))
         (cond
           [(eof-object? n)
            (locked c (lambda ()
                        (cond
                          [(conn-abandoned? c) (close-wire! #t)]
                          [else
                           (unless (or wire-closed? (eq? (conn-status c) 'error))
                             (with-engine c t (void) (rkttls_shutdown t))
                             (drain! c obuf put-wire))
                           (close-wire! #f)])))]
           [else
            (locked c (lambda ()
                        (let write-loop ([s 0])
                          (unless (or (= s n) wire-closed? (eq? (conn-status c) 'error))
                            (define w (with-engine c t RKTTLS_ERROR (rkttls_write t (ptr-add wbuf s) (- n s))))
                            (drain! c obuf put-wire)
                            (cond
                              [(> w 0) (write-loop (+ s w))]
                              [(= w RKTTLS_WANT_WRITE) (write-loop s)]
                              [else (record-error! c) (close-wire! #f)])))))
            (loop)])))))

  ;; sender: wire pipe -> TCP
  (define sender
    (thread
     (lambda ()
       (define sbuf (make-bytes chunk))
       (define (wake-writer!)
         (when (and drain-wanted? (<= (pipe-content-length wire-in) wire-limit))
           (set! drain-wanted? #f)
           (semaphore-post drained)))
       (with-handlers ([exn:fail? (lambda (e)
                                    (locked c (lambda ()
                                                (when (eq? (conn-status c) 'open) (set-conn-status! c 'error))
                                                (unless (conn-error c)
                                                  (set-conn-error! c (exn-message e))
                                                  (set-conn-code! c 'io))
                                                (close-wire! #t)))
                                    (semaphore-post drained)
                                    (with-handlers ([exn:fail? void]) (tcp-abandon-port tcp-out)))])
         (let loop ()
           (define n (read-bytes-avail! sbuf wire-in))
           (cond
             [(eof-object? n)
              (semaphore-post drained)
              (cond
                [abandon-wire?
                 (thread-wait reader)
                 (tcp-abandon-port tcp-out)]
                [else (close-output-port tcp-out)])]
             [else
              (write-through sbuf tcp-out 0 n)
              (flush-output tcp-out)
              (wake-writer!)
              (loop)]))))))

  ;; free the engine once nothing can call into it
  (thread (lambda ()
            (thread-wait reader) (thread-wait writer) (thread-wait sender)
            (free-engine! c)))
  (hash-set! port->conn app-in c)
  (hash-set! port->conn app-out c)
  (values app-in app-out))

;; ---- engine API (contract C2)
;;
;; One connection's TLS state without threads or ports: the caller moves ciphertext between the
;; engine and its transport. Feed what arrives with `rkttls-engine-input!` (and the end of the
;; transport with `rkttls-engine-input-eof!`), and after every call send what
;; `rkttls-engine-output!` gives: reads can produce output too (alerts, KeyUpdate replies). Call an
;; engine from one thread at a time. It is freed by `rkttls-engine-free!` (calls then raise with
;; code 'freed), when the custodian that was current at creation shuts down (code 'shutdown), or by
;; a finalizer.
;; Errors raise exn:fail:rkttls with the codes of the port API.

(struct rkttls-engine (conn host))

(define (rkttls-engine-client ctx #:server-name [server-name #f])
  (define who 'rkttls-engine-client)
  (check-available who)
  (define ptr (context-ptr who ctx))
  (unless (eq? 'client (rkttls-context-role ctx)) (raise-argument-error who "a client context" ctx))
  (rkttls-engine (engine-conn/new who ctx (lambda () (rkttls_new_engine ptr server-name))) server-name))

(define (rkttls-engine-server ctx)
  (define who 'rkttls-engine-server)
  (check-available who)
  (define ptr (context-ptr who ctx))
  (unless (eq? 'server (rkttls-context-role ctx)) (raise-argument-error who "a server context" ctx))
  (rkttls-engine (engine-conn/new who ctx (lambda () (rkttls_new_engine ptr #f))) #f))

;; app-ends 'engine: a custodian shutdown records code 'shutdown (see close-app-ends!/atomic)
(define (engine-conn/new who ctx new-engine)
  (define c (new-conn who ctx new-engine))
  (set-conn-app-ends! c 'engine)
  c)

(define (engine-conn who e)
  (unless (rkttls-engine? e) (raise-argument-error who "rkttls-engine?" e))
  (define c (rkttls-engine-conn e))
  (when (conn-lent c) (raise-arguments-error who "the engine is lent (rkttls-engine-lend!)" "engine" e))
  c)

(define (check-range who bs start end)
  (unless (bytes? bs) (raise-argument-error who "bytes?" bs))
  (unless (and (exact-nonnegative-integer? start) (exact-nonnegative-integer? end)
               (<= start end (bytes-length bs)))
    (raise-range-error who "bytes" "" start bs 0 (bytes-length bs) end)))

;; the error the engine recorded, as an exception; who: the caller's name
(define (engine-exn who c)
  (record-error! c)
  (exn:fail:rkttls (format "~a: ~a" who (conn-error c)) (current-continuation-marks)
                   (conn-code c) (conn-alert-sent c) (conn-alert-received c)))

;; 'done, 'want-input (feed more, then call again) or 'want-output (send the output, then call
;; again); raises when the handshake fails
(define (rkttls-engine-handshake! e)
  (define who 'rkttls-engine-handshake!)
  (define c (engine-conn who e))
  (define r (with-engine c t RKTTLS_ERROR (rkttls_handshake t)))
  (cond
    [(= r RKTTLS_OK) (when (zero? (hash-count (conn-info c))) (record-info! c)) 'done]
    [(= r RKTTLS_WANT_READ) 'want-input]
    [(= r RKTTLS_WANT_WRITE) 'want-output]
    [else (record-error! c) (raise (handshake-exn who c (rkttls-engine-host e)))]))

;; how many bytes of [start, end) the engine took (it may take fewer than offered: call again
;; with the rest after reading); a record that does not verify is reported by the next call
(define (rkttls-engine-input! e bs [start 0] [end (and (bytes? bs) (bytes-length bs))])
  (define who 'rkttls-engine-input!)
  (define c (engine-conn who e))
  (check-range who bs start end)
  (define k (with-engine c t -1 (rkttls_input t (ptr-add bs start) (- end start))))
  (max k 0))

(define (rkttls-engine-input-eof! e)
  (define c (engine-conn 'rkttls-engine-input-eof! e))
  (with-engine c t (void) (rkttls_input_eof t))
  (void))

;; ciphertext to send, copied into [start, end) of buf: the number of bytes, 0 when there is none
(define (rkttls-engine-output! e buf [start 0] [end (and (bytes? buf) (bytes-length buf))])
  (define who 'rkttls-engine-output!)
  (define c (engine-conn who e))
  (check-range who buf start end)
  (max 0 (with-engine c t 0 (rkttls_output t (ptr-add buf start) (- end start)))))

(define (rkttls-engine-output-pending e)
  (define c (engine-conn 'rkttls-engine-output-pending e))
  (with-engine c t 0 (rkttls_output_pending t)))

;; plaintext into [start, end) of buf: the number of bytes (positive), 'want-input,
;; 'want-output, 'close-notify (the peer closed properly) or 'eof (the transport ended without
;; close_notify: a possible truncation, RFC 8446 section 6.1); raises when the connection fails
(define (rkttls-engine-read! e buf [start 0] [end (and (bytes? buf) (bytes-length buf))])
  (define who 'rkttls-engine-read!)
  (define c (engine-conn who e))
  (check-range who buf start end)
  (define r (if (= start end)
                #f
                (with-engine c t RKTTLS_ERROR (rkttls_read t (ptr-add buf start) (- end start)))))
  (cond
    [(not r) 0]
    [(> r 0) r]
    [(= r RKTTLS_WANT_READ) 'want-input]
    [(= r RKTTLS_WANT_WRITE) 'want-output]
    [(= r RKTTLS_CLOSED) (set-conn-status! c 'close-notify) 'close-notify]
    [(= r RKTTLS_EOF) (set-conn-status! c 'eof) 'eof]
    [else (raise (engine-exn who c))]))

;; how many plaintext bytes of [start, end) the engine took (their ciphertext is output now), or
;; 'want-output when it has no room until the output is sent; raises when the connection fails
(define (rkttls-engine-write! e bs [start 0] [end (and (bytes? bs) (bytes-length bs))])
  (define who 'rkttls-engine-write!)
  (define c (engine-conn who e))
  (check-range who bs start end)
  (cond
    [(= start end) 0]
    [else
     (define r (with-engine c t RKTTLS_ERROR (rkttls_write t (ptr-add bs start) (- end start))))
     (cond
       [(> r 0) r]
       [(= r RKTTLS_WANT_WRITE) 'want-output]
       [else (raise (engine-exn who c))])]))

;; queue close_notify (send the output afterwards)
(define (rkttls-engine-shutdown! e)
  (define c (engine-conn 'rkttls-engine-shutdown! e))
  (with-engine c t (void) (rkttls_shutdown t))
  (void))

;; of a lent engine: it is freed when it is returned
(define (rkttls-engine-free! e)
  (unless (rkttls-engine? e) (raise-argument-error 'rkttls-engine-free! "rkttls-engine?" e))
  (define c (rkttls-engine-conn e))
  (unless (conn-error c)
    (set-conn-error! c "the engine was freed")
    (set-conn-code! c 'freed))
  (free-engine! c))

;; the handshake results (alpn cipher group resumed? hello-retry?) and the status and error details,
;; as for rkttls-port-info
(define (rkttls-engine-info e)
  (conn->info (engine-conn 'rkttls-engine-info e)))

;; ---- lending an engine
;;
;; For a thread that moves the records of many connections, also a parallel thread. The calls above
;; run in atomic mode, because a custodian shutdown may free the engine at any time, and a parallel
;; thread enters atomic mode only by waiting for the Racket scheduler. A lent engine is freed by
;; nobody but its borrower's side: `rkttls-engine-lend!` moves it into an rkttls-records, whose
;; procedures use no atomic mode, no locks and no exceptions, and `rkttls-engine-return!` moves it
;; back. When the custodian shuts down meanwhile, or `rkttls-engine-free!` is called, the return
;; frees it; when the rkttls-records becomes unreachable, a finalizer does.
;; One thread at a time may use an rkttls-records. Lending and returning are for ordinary threads,
;; and the return comes after the borrower's last use.

(struct rkttls-records ([ptr #:mutable]) #:authentic)   ; cpointer, #f once returned

;; an engine whose handshake is done, and whose output has all been taken
(define (rkttls-engine-lend! e)
  (define who 'rkttls-engine-lend!)
  (define c (engine-conn who e))
  (define r
    (call-as-atomic
     (lambda ()
       (define t (conn-engine c))
       (and t
            (let ([r (rkttls-records t)])
              (set-conn-engine! c #f)
              (set-conn-lent! c r)
              r)))))
  (unless r (raise (engine-exn who c)))
  (register-finalizer r free-records!)
  r)

(define (free-records! r)
  (call-as-atomic
   (lambda ()
     (define t (rkttls-records-ptr r))
     (when t
       (set-rkttls-records-ptr! r #f)
       (set! live-connections (sub1 live-connections))
       (rkttls_free t)))))

(define (rkttls-engine-return! e r)
  (define who 'rkttls-engine-return!)
  (unless (rkttls-engine? e) (raise-argument-error who "rkttls-engine?" e))
  (define c (rkttls-engine-conn e))
  (unless (and r (eq? r (conn-lent c))) (raise-arguments-error who "not what the engine was lent to" "engine" e "records" r))
  (call-as-atomic
   (lambda ()
     (set-conn-lent! c #f)
     (cond
       ;; freed, or its custodian was shut down
       [(conn-error c) (free-records! r)]
       [else
        (set-conn-engine! c (rkttls-records-ptr r))
        (set-rkttls-records-ptr! r #f)]))))

;; Ciphertext given to rkttls-records-open! at a time; and the room that the plaintext then needs at
;; most: that of a record held back until its end came, and of this input.
(define rkttls-records-input-limit 16384)
(define rkttls-records-open-room 33290)

;; Gives [0, n) of in to the engine and puts all the plaintext there is now at the start of dest.
;; -> (values k more?): k bytes of plaintext. more? when the connection needs something other than
;; more input: it ended, it failed, or the engine has output (an alert, a KeyUpdate reply).
;; rkttls-engine-read! tells which after the return.
(define (rkttls-records-open! r in n dest)
  (define t (rkttls-records-ptr r))
  (unless (and t (bytes? in) (fixnum? n) (fx<= 0 n (fxmin (bytes-length in) rkttls-records-input-limit))
               (bytes? dest) (fx>= (bytes-length dest) rkttls-records-open-room))
    (raise-arguments-error 'rkttls-records-open! "returned records, or input or room out of range" "records" r "n" n))
  (define room (bytes-length dest))
  (cond
    ;; it failed before, or does not have the room that a caller within the limits leaves
    [(not (eqv? n (rkttls_input t in n))) (values 0 #t)]
    [else
     (let loop ([at 0])
       (define k (rkttls_read t (if (eqv? at 0) dest (ptr-add dest at)) (fx- room at)))
       (cond
         [(fx> k 0) (loop (fx+ at k))]
         [else (values at (not (eqv? k RKTTLS_WANT_READ)))]))]))

;; Encrypts [start, end) of bs and puts the records at `at` in the bytes in the box out, which it replaces
;; by longer ones, with the same first `at` bytes, when they do not fit. -> where they end, or #f when the
;; connection failed
(define (rkttls-records-seal! r bs start end out at)
  (define t (rkttls-records-ptr r))
  (unless (and t (bytes? bs) (fixnum? start) (fixnum? end) (fx<= 0 start end (bytes-length bs)) (box? out) (bytes? (unbox out))
               (fixnum? at) (fx<= 0 at (bytes-length (unbox out))))
    (raise-arguments-error 'rkttls-records-seal! "returned records, or input out of range"
                           "records" r "start" start "end" end "at" at))
  (define n (fx- end start))
  ;; 22 bytes for each record of 16 KiB; a peer may ask for smaller ones, then take! makes room
  (define need (fx+ at (fx+ n (fx* 32 (fx+ 2 (fxquotient n chunk))))))
  (when (fx< (bytes-length (unbox out)) need)
    (define longer (make-bytes need))
    (bytes-copy! longer 0 (unbox out) 0 at)
    (set-box! out longer))
  ;; the engine's output into out from at on -> the end of it
  (define (take! at)
    (define bs (unbox out))
    (define room (fx- (bytes-length bs) at))
    (define k (rkttls_output t (if (eqv? at 0) bs (ptr-add bs at)) room))
    (cond
      [(fx< k room) (fx+ at (fxmax k 0))]
      [else
       (define more (make-bytes (fx* 2 (bytes-length bs))))
       (bytes-copy! more 0 bs)
       (set-box! out more)
       (take! (fx+ at k))]))
  (let loop ([s start] [at at])
    (cond
      [(fx= s end) (take! at)]
      [else
       (define k (rkttls_write t (if (eqv? s 0) bs (ptr-add bs s)) (fxmin chunk (fx- end s))))
       (cond
         [(fx> k 0) (loop (fx+ s k) at)]
         [(eqv? k RKTTLS_WANT_WRITE) (loop s (take! at))]
         [else #f])])))

(define (port-conn who p)
  (or (hash-ref port->conn p #f)
      (raise-argument-error who "rkttls-port?" p)))

(define (rkttls-port? p) (and (hash-ref port->conn p #f) #t))

;; Close the output port without close_notify and without closing the TCP
;; write side; the connection closes once the input side has ended.
(define (rkttls-abandon-port p)
  (define c (port-conn 'rkttls-abandon-port p))
  (unless (output-port? p) (raise-argument-error 'rkttls-abandon-port "(and/c rkttls-port? output-port?)" p))
  (set-conn-abandoned?! c #t)
  (close-output-port p))

;; 'open, 'close-notify (the peer closed properly), 'eof (the transport ended
;; without close_notify), 'error, or 'closed-by-application (the input port
;; was closed before the end of the stream)
(define (rkttls-port-status p)
  (conn-status (port-conn 'rkttls-port-status p)))

;; handshake results plus the current status and error details
(define (rkttls-port-info p)
  (conn->info (port-conn 'rkttls-port-info p)))

(define (conn->info c)
  (for/fold ([h (for/hasheq ([(k v) (in-hash (conn-info c))]) (values k v))])
            ([k (in-list '(status error code alert-sent alert-received))]
             [v (in-list (list (conn-status c) (conn-error c) (conn-code c)
                               (conn-alert-sent c) (conn-alert-received c)))])
    (hash-set h k v)))

;; For net/quic's rkttls component, which makes QUIC-mode connections from an rkttls-context: the C
;; context behind it. A connection must keep the rkttls-context reachable while it lives.
(module+ quic
  (provide rkttls-context-ptr rkttls-context-role))
