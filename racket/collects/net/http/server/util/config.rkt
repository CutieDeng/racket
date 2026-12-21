#lang racket/base
;; Server configuration and the clock interface.

(require "../../wire/util/limits.rkt"
         "../../conn/util/config.rkt")

(provide (struct-out http-server-config)
         make-http-server-config
         default-http-server-config
         (struct-out http-clock))

;; conn: http-conn-config (limits, timeouts, per-request content bound)
;; read-buffer: bytes read from a connection at a time
;; server-header: bytes for a Server field added to responses that have none, or #f
;; log: #f (the server's own logger, topic 'http-server), or (level message exn-or-#f) -> void
(struct http-server-config (conn read-buffer server-header log) #:transparent
  #:sealed)

(define (make-http-server-config #:limits [limits default-http-limits]
                                 #:timeouts [timeouts default-http-timeouts]
                                 #:body-limit [body-limit #f]
                                 #:read-buffer [read-buffer 16384]
                                 #:server-header [server-header #f]
                                 #:log [log #f])
  (unless (and (exact-integer? read-buffer) (>= read-buffer 1024))
    (raise-argument-error 'make-http-server-config "exact integer >= 1024" read-buffer))
  (unless (or (not server-header) (bytes? server-header))
    (raise-argument-error 'make-http-server-config "(or/c #f bytes?)" server-header))
  (unless (or (not log) (procedure-arity-includes? log 3))
    (raise-argument-error 'make-http-server-config "(or/c #f (-> symbol? string? (or/c exn? #f) any))" log))
  (http-server-config (make-http-conn-config #:limits limits #:timeouts timeouts #:body-limit body-limit)
                      read-buffer server-header log))

(define default-http-server-config (make-http-server-config))

;; now: () -> real, milliseconds from a monotonic origin
;; date: () -> bytes, the current time as an IMF-fixdate for the Date field
(struct http-clock (now date)
  #:sealed)
