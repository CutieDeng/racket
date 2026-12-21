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
         "http/transport/component/tcp.rkt"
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

(define (not-found req)
  (http-response 404 '((#"Content-Type" . #"text/plain; charset=utf-8")) "not found\n"))

;; port: 0 picks a free one (see http-server-port); tls: #f, or an rkttls server context.
;; routes: a list of route. websocket: a list of (cons path (request websocket -> any)), path a
;; string or bytes.
;; config: a whole http-server-config, in place of limits, timeouts, body-limit, server-header, log.
;; fast: a fast-router, tried first for plain HTTP/1.1 keep-alive requests; what it declines goes to
;; the websocket paths, routes and handler (README "H13").
(define (http-serve #:handler [handler not-found]
                    #:fast [fast #f]
                    #:routes [routes '()]
                    #:websocket [websocket '()]
                    #:host [host #f]
                    #:port [port 0]
                    #:tls [tls #f]
                    #:backlog [backlog 511]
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
  (define ws-paths
    (for/hash ([r (in-list websocket)])
      (unless (and (pair? r) (or (string? (car r)) (bytes? (car r))) (procedure-arity-includes? (cdr r) 2))
        (raise-argument-error who "(listof (cons/c (or/c string? bytes?) (-> http-request? websocket? any)))" websocket))
      (values (if (string? (car r)) (string->bytes/utf-8 (car r)) (car r)) (cdr r))))
  (define http-handler (if (null? routes) handler (router->handler (make-router routes) #:not-found handler)))
  (define listener
    (if tls
        (make-rkttls-engine-http-listener tls #:host host #:port port #:backlog backlog
                                          #:write-timeout (http-timeouts-write timeouts))
        (make-tcp-http-listener #:host host #:port port #:backlog backlog)))
  (define srv
    (make-http-server config
                      #:listener listener
                      #:clock (make-system-http-clock)
                      #:fast fast
                      #:handler (if (zero? (hash-count ws-paths))
                                    http-handler
                                    (lambda (req)
                                      (define proc (hash-ref ws-paths (http-request-path/shared req) #f))
                                      (if proc
                                          (websocket-upgrade req (lambda (ws) (proc req ws)) #:config ws-config)
                                          (http-handler req))))))
  (http-server-start! srv)
  srv)
