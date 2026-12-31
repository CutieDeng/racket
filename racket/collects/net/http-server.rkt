#lang racket/base
;; The convenience entry of net/http (net/http/README.md §1): one call starts an HTTP/1.1 server,
;; plaintext or TLS, with the default components (TCP or rkttls listener, system clock). It only
;; assembles what net/http exports; applications that need other components assemble them
;; themselves from the modules under net/http.
;;
;;   (define srv (http-serve #:port 8080
;;                           #:routes (list (route 'GET "/v1/rooms/:id" room)
;;                                          (route 'GET "/assets/*path" (make-static-handler "public")))
;;                           #:websocket (list (cons "/chat" (lambda (req ws) ...)))))
;;   (http-server-stop! srv #:grace 5)
;;
;; Requests whose path is a #:websocket key go to websocket-upgrade, whose procedure gets the request
;; and the websocket; a request there that is not a WebSocket handshake gets 426 or 400. Others go to
;; the #:routes (route/util: 405 for a path with no route for its method, 400 for a bad path), and
;; what no route matches to #:handler (404 by default). A handler that checks the request first
;; (authentication, Origin, subprotocol) calls websocket-upgrade itself.

(require racket/lazy-require
         "http/wire/util/error.rkt"
         "http/wire/util/limits.rkt"
         "http/conn/util/config.rkt"
         "http/message/util/headers.rkt"
         "http/server/util/config.rkt"
         "http/server/util/message.rkt"
         "http/server/util/stats.rkt"
         "http/server/component/clock.rkt"
         "http/server/component/server.rkt"
         "http/server/component/loop.rkt"
         "http/transport/component/tcp.rkt"
         "http/transport/component/poll-set.rkt"
         "http/ws/util/config.rkt"
         "http/route/util/route.rkt"
         "http/fast/util/fast.rkt"
         "http/static/component/static.rkt"
         "http/websocket/component/websocket.rkt")

;; openssl is loaded only for a TLS server
(lazy-require ["http/transport/component/rkttls-engine.rkt" (make-rkttls-engine-http-listener)])

(provide http-serve
         ;; server
         http-server?
         http-server-stop!
         http-server-stats
         http-server-port
         (struct-out http-stats)
         ;; configuration
         make-http-server-config
         default-http-server-config
         make-http-limits
         default-http-limits
         make-http-timeouts
         default-http-timeouts
         make-ws-config
         default-ws-config
         ;; handlers
         http-request
         http-request?
         http-request-id
         http-request-message-head
         http-request-peer-host
         http-request-peer-port
         http-request-tls
         http-request-body
         http-request-method
         http-request-target
         http-request-version
         http-request-headers
         http-request-header
         http-request-path
         http-request-query
         http-headers-ref
         http-headers-ref*
         http-response
         http-upgrade
         (struct-out exn:fail:http)
         ;; the fast lane (README "H13")
         fast-router
         define-response-head
         fast-respond!
         fast-request-bytes
         fast-request-method
         fast-request-path
         range=?
         ;; routing and files
         route
         make-router
         router->handler
         make-static-handler
         ;; WebSocket
         websocket-upgrade
         websocket?
         websocket-protocol
         websocket-send!
         websocket-ping!
         websocket-close!
         websocket-receive
         websocket-receive-evt
         websocket-closed
         websocket-closed-evt
         websocket-buffered-amount
         websocket-state
         (struct-out ws-message)
         (struct-out ws-closed))

;; Going to the loop ends a thread and coming back starts one, so not after every request.
(define default-loop-after 16)

(define (not-found req)
  (http-response 404 '((#"Content-Type" . #"text/plain; charset=utf-8")) "not found\n"))

;; port: 0 picks a free one (see http-server-port); tls: #f, or an rkttls server context.
;; skip-waiting-read?: whether the blocking read between two requests of a kept-alive connection may
;; report no input without a system call (README "H15"), which saves that call per wait and costs a
;; scheduler round where the next request had already arrived. On by default; #f gives the accepted
;; sockets what every other TCP port of the process has.
;; routes: a list of route. websocket: a list of (cons path (request websocket -> any)), path a
;; string or bytes.
;; config: a whole http-server-config (make-http-server-config), in place of limits, timeouts, body-limit, server-header, log.
;; fast: a fast-router, tried first for plain HTTP/1.1 keep-alive requests; what it declines goes to
;; the websocket paths, routes and handler (README "H13").
;; event-loop: #t to have one thread answer the requests of all connections that `fast` answers, also
;; with tls (README "H21"), which costs less than a thread per connection ("H19"); a natural number is the same
;; with the number of requests in a row that `fast` must have answered for a connection before it moves
;; to that thread, 16 for #t. Only for a fast-router whose handlers never block: one that waits (for
;; a semaphore, a port, a database) stops every connection in the loop, not only its own. Linux and
;; macOS; elsewhere every connection keeps its thread. As in a thread of its own, the custodian of the
;; connection is current, and shutting it down ends that connection alone.
;; loops: with event-loop, #f for that one ordinary thread, or how many such loops to run, each in a
;; parallel thread, at best on a processor of its own (README "H20"). Then the handlers of `fast` run
;; at the same time as each other and as the rest of the program. Besides never blocking, they must
;; not use what makes parallel threads wait for each other or for the scheduler: a mutable `equal?`-
;; based hash table that they share, call-with-semaphore, sync, thread. Data that changes is best an
;; immutable value in a box, replaced as a whole.
(define (http-serve #:handler [handler not-found]
                    #:fast [fast #f]
                    #:event-loop [event-loop #f]
                    #:loops [loops #f]
                    #:routes [routes '()]
                    #:websocket [websocket '()]
                    #:host [host #f]
                    #:port [port 0]
                    #:tls [tls #f]
                    #:backlog [backlog 511]
                    #:skip-waiting-read? [skip-waiting-read? #t]
                    #:limits [limits default-http-limits]
                    #:timeouts [timeouts default-http-timeouts]
                    #:body-limit [body-limit #f]
                    #:server-header [server-header #f]
                    #:log [log #f]
                    #:config [config (make-http-server-config #:limits limits #:timeouts timeouts
                                                              #:body-limit body-limit
                                                              #:server-header server-header #:log log)]
                    #:ws-config [ws-config default-ws-config])
  (define who 'http-serve)
  (unless (procedure-arity-includes? handler 1) (raise-argument-error who "(-> http-request? any)" handler))
  (unless (or (boolean? event-loop) (exact-nonnegative-integer? event-loop))
    (raise-argument-error who "(or/c boolean? exact-nonnegative-integer?)" event-loop))
  (when (and event-loop (not fast))
    (raise-arguments-error who "#:event-loop needs #:fast: the loop answers only what a fast-router answers"))
  (unless (or (not loops) (exact-positive-integer? loops))
    (raise-argument-error who "(or/c #f exact-positive-integer?)" loops))
  (when (and loops (not event-loop))
    (raise-arguments-error who "#:loops needs #:event-loop: it is the number of event loops"))
  (define ws-paths
    (for/hash ([r (in-list websocket)])
      (unless (and (pair? r) (or (string? (car r)) (bytes? (car r))) (procedure-arity-includes? (cdr r) 2))
        (raise-argument-error who "(listof (cons/c (or/c string? bytes?) (-> http-request? websocket? any)))" websocket))
      (values (if (string? (car r)) (string->bytes/utf-8 (car r)) (car r)) (cdr r))))
  (define http-handler (if (null? routes) handler (router->handler (make-router routes) #:not-found handler)))
  (define listener
    (if tls
        (make-rkttls-engine-http-listener tls #:host host #:port port #:backlog backlog
                                          #:skip-waiting-read? skip-waiting-read?
                                          #:linger (http-server-config-linger config)
                                          #:linger-bytes (http-server-config-linger-bytes config)
                                          #:write-timeout (http-timeouts-write
                                                            (http-conn-config-timeouts
                                                             (http-server-config-conn config))))
        (make-tcp-http-listener #:host host #:port port #:backlog backlog
                                #:skip-waiting-read? skip-waiting-read?
                                #:linger (http-server-config-linger config)
                                #:linger-bytes (http-server-config-linger-bytes config))))
  (define srv
    (make-http-server config
                      #:listener listener
                      #:clock (make-system-http-clock)
                      #:fast fast
                      #:loop (and event-loop
                                  (make-http-loop-maker make-tcp-http-poll-set
                                                        #:after (if (eq? event-loop #t) default-loop-after event-loop)
                                                        #:loops loops))
                      #:handler (if (zero? (hash-count ws-paths))
                                    http-handler
                                    (lambda (req)
                                      (define proc (hash-ref ws-paths (http-request-path/shared req) #f))
                                      (if proc
                                          (websocket-upgrade req (lambda (ws) (proc req ws)) #:config ws-config)
                                          (http-handler req))))))
  (http-server-start! srv)
  srv)
