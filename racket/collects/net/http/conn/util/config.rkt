#lang racket/base
;; Configuration of the HTTP/1.1 server connection engine: the limits of README §5, the timeouts,
;; and the per-request content bound.

(require "../../wire/util/limits.rkt")

(provide (struct-out http-timeouts)
         make-http-timeouts
         default-http-timeouts
         (struct-out http-conn-config)
         make-http-conn-config
         default-http-conn-config)

;; seconds (positive reals):
;; header: from the first byte of a request until its header section ends -> 408, close;
;;   also how long a new connection may stay silent before its first byte -> close
;; body-idle: longest pause inside request content while the engine reads it -> the request's
;;   content fails with 408, close after its response
;; keep-alive: idle time between requests -> close
;; write: how long a peer may leave output unread -> abandon (enforced by the connection driver,
;;   which is the one that sees writes block)
(struct http-timeouts (header body-idle keep-alive write) #:transparent
  #:sealed)

(define (make-http-timeouts #:header [header 10] #:body-idle [body-idle 30]
                            #:keep-alive [keep-alive 60] #:write [write 30])
  (for ([v (list header body-idle keep-alive write)] [n '(header body-idle keep-alive write)])
    (unless (and (real? v) (positive? v)) (raise-argument-error 'make-http-timeouts (format "~a: positive real" n) v)))
  (http-timeouts header body-idle keep-alive write))

(define default-http-timeouts (make-http-timeouts))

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
