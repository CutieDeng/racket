#lang racket/base
;; Configuration of the HTTP/1.1 server connection engine: the limits of README §5, the timeouts,
;; and the per-request content bound.

(require "../../wire/util/define-config.rkt"
         "../../wire/util/limits.rkt")

(provide (struct-out http-timeouts)
         make-http-timeouts
         default-http-timeouts
         (struct-out http-conn-config)
         make-http-conn-config
         default-http-conn-config)

;; seconds (positive reals):
;; header: from the first byte of a request until its header section ends -> 408, close;
;;   also how long a new connection may stay silent before its first byte -> close
;; body-idle: longest pause inside request content while it is waited for -> the request's content
;;   fails with 408, close after its response. A driver whose handler asks for the content counts only
;;   the time in which the handler waits for it (http1-conn-content-wanted!)
;; keep-alive: idle time between requests -> close
;; write: how long a peer may leave output unread -> abandon (enforced by the connection driver,
;;   which is the one that sees writes block). It bounds a pause, not a response: any byte the peer
;;   takes starts it again
;; write-rate: bytes per second, or #f: the least rate at which a peer must take output that it keeps
;;   waiting -> abandon. Judged each time the waits add up to `write` seconds; #f sets no such bound,
;;   and a peer that takes a little in every `write` seconds then keeps its connection
(define-config http-timeouts make-http-timeouts default-http-timeouts
  [header 10 positive-real]
  [body-idle 30 positive-real]
  [keep-alive 60 positive-real]
  [write 30 positive-real]
  [write-rate #f positive-real/false])

;; limits: http-limits; timeouts: http-timeouts;
;; body-limit: #f, or a procedure from an http-request-head to the content bound of that request in
;;   bytes (it must be pure: the engine calls it once per request, at the head)
(struct http-conn-config (limits timeouts body-limit) #:transparent
  #:sealed)

(define (make-http-conn-config #:limits [limits default-http-limits]
                               #:timeouts [timeouts default-http-timeouts]
                               #:body-limit [body-limit #f])
  (unless (http-limits? limits) (raise-argument-error 'make-http-conn-config "http-limits?" limits))
  (unless (http-timeouts? timeouts) (raise-argument-error 'make-http-conn-config "http-timeouts?" timeouts))
  (unless (or (not body-limit) (and (procedure? body-limit) (procedure-arity-includes? body-limit 1)))
    (raise-argument-error 'make-http-conn-config "(or/c #f (-> http-request-head? exact-nonnegative-integer?))" body-limit))
  (http-conn-config limits timeouts body-limit))

(define default-http-conn-config (make-http-conn-config))
