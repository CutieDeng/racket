#lang racket/base
;; The echo server for Autobahn|Testsuite's fuzzingclient (see run.sh): every message comes back
;; unchanged, on any path. Limits are raised past the largest cases (section 9 sends 16 MiB messages,
;; some in frames of 64 bytes), so those cases measure the engine instead of hitting the limits.
;;   racket echo-server.rkt port
(module test racket/base)   ; raco test: not a test

(module main racket/base
  (require net/http-server)
  (define port (string->number (vector-ref (current-command-line-arguments) 0)))
  (define cfg (make-ws-config #:max-frame (* 64 1024 1024) #:max-message (* 64 1024 1024) #:max-fragments 10000000))
  (define (echo ws)
    (let loop ()
      (define m (websocket-receive ws))
      (when (ws-message? m)
        (websocket-send! ws (ws-message-data m) #:type (ws-message-type m))
        (loop))))
  (define srv (http-serve #:host "127.0.0.1" #:port port
                          #:handler (lambda (req) (websocket-upgrade req echo #:config cfg))))
  (printf "listening on ~a\n" (http-server-port srv))
  (flush-output)
  (sync never-evt))
