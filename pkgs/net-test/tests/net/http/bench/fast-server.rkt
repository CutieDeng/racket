#lang racket/base
;; The net/http server under benchmark with the fast lane (README, "H13"): /b/N answered by a
;; fast-router, the same bytes racket-server.rkt answers; everything else by the same routes.
;;   racket fast-server.rkt port [loop|N|-] [noskip]
;; loop: with #:event-loop (README, "H19"); N: with N loops in parallel threads (#:loops, "H20")
;; noskip: with #:skip-waiting-read? #f, which is the other side of the A/B of "H15"
(module test racket/base)   ; raco test: not a test

(module main racket/base
  (require net/http-server)
  (define port (string->number (vector-ref (current-command-line-arguments) 0)))
  (define mode (let ([a (and (> (vector-length (current-command-line-arguments)) 1)
                             (vector-ref (current-command-line-arguments) 1))])
                 (and a (not (equal? a "-")) a)))
  (define skip? (not (and (> (vector-length (current-command-line-arguments)) 2)
                          (equal? (vector-ref (current-command-line-arguments) 2) "noskip"))))
  (define b0 #"")
  (define b1k (make-bytes 1024 120))
  (define b64k (make-bytes 65536 120))
  (define bodies (hash "0" b0 "1024" b1k "65536" b64k))
  (define headers '((#"Content-Type" . #"text/plain")))
  (define-response-head ok 200 ([#"Content-Type" #"text/plain"]))
  (define (body bs s e)
    (cond
      [(range=? bs s e #"1024") b1k]
      [(range=? bs s e #"0") b0]
      [(range=? bs s e #"65536") b64k]
      [else #f]))
  (define srv
    (http-serve #:host "127.0.0.1" #:port port
                #:skip-waiting-read? skip?
                #:limits (make-http-limits #:connections 20000 #:connections-per-address 20000)
                #:event-loop (and mode #t)
                #:loops (and mode (string->number mode))
                #:fast (fast-router
                        [GET "/b/:n" (lambda (v out s e)
                                       (define b (body (fast-request-bytes v) s e))
                                       (and b (fast-respond! out v ok b)))])
                #:routes (list (route 'GET "/b/:n"
                                      (lambda (req params)
                                        (define b (hash-ref bodies (hash-ref params 'n) #f))
                                        (if b (http-response 200 headers b) (http-response 404 '() #"")))))))
  (printf "listening on ~a skip-waiting-read?=~a\n" (http-server-port srv) skip?)
  (flush-output)
  (sync never-evt))
