#lang racket/base
;; The net/http server under benchmark: /b/N answers N bytes, /ws echoes WebSocket messages.
;;   racket racket-server.rkt port [cert key]
(module test racket/base)   ; raco test: not a test

(module main racket/base
  (require racket/lazy-require net/http-server)
  (lazy-require [openssl/rkttls (rkttls-server-context)])
  (define args (current-command-line-arguments))
  (define port (string->number (vector-ref args 0)))
  (define tls (and (> (vector-length args) 2)
                   (rkttls-server-context (vector-ref args 1) (vector-ref args 2) #:alpn '("http/1.1"))))
  (define bodies (for/hash ([n '(0 1024 65536)]) (values (number->string n) (make-bytes n 120))))
  (define headers '((#"Content-Type" . #"text/plain")))
  (define (echo req ws)
    (let loop ()
      (define m (websocket-receive ws))
      (when (ws-message? m)
        (websocket-send! ws (ws-message-data m) #:type (ws-message-type m))
        (loop))))
  (define srv
    (http-serve #:host "127.0.0.1" #:port port #:tls tls
                #:limits (make-http-limits #:connections 20000 #:connections-per-address 20000)
                #:routes (list (route 'GET "/b/:n"
                                      (lambda (req params)
                                        (define b (hash-ref bodies (hash-ref params 'n) #f))
                                        (if b (http-response 200 headers b) (http-response 404 '() #"")))))
                #:websocket (list (cons "/ws" echo))))
  (printf "listening on ~a\n" (http-server-port srv))
  (flush-output)
  (sync never-evt))
