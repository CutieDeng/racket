#lang racket/base
;; Server configuration and the clock interface.

(require "../../message/util/syntax.rkt"
         "../../wire/util/limits.rkt"
         "../../conn/util/config.rkt")

(provide (struct-out http-server-config)
         make-http-server-config
         default-http-server-config
         (struct-out http-clock))

;; conn: http-conn-config (limits, timeouts, per-request content bound)
;; read-buffer: bytes read from a connection at a time
;; server-header: bytes for a Server field added to responses that have none, or #f
;; log: #f (the server's own logger, topic 'http-server), or (level message exn-or-#f) -> void
;; sweep-interval: seconds between the server's checks for connections whose thread was killed; about
;;   the longest such a connection keeps its socket and its place in the limits
;; content-chunk: bytes read at a time from an input port that is a response's content
;; accept-retry: seconds to wait after a failed accept (no descriptor left, for one) before the next
;; loop-restart: seconds until an event loop that failed, or whose thread was killed, is replaced; its
;;   connections have threads meanwhile
;; hold-responses?: whether a finished response waits in the output buffer when the next pipelined request
;;   is there already, and goes out with the next response, in fewer writes. It then waits for the next
;;   handler too, except when that request's content is not all there. With #f it is sent before the next
;;   handler runs
;; linger, linger-bytes: after the last response of a connection that the server closes, how long, in
;;   seconds, and up to how many bytes it reads and drops what the peer still sends, so that the peer
;;   gets the response and not a reset (RFC 9112 §9.6). For the listeners that http-serve makes; the
;;   server itself does not use them
(struct http-server-config (conn read-buffer server-header log sweep-interval content-chunk accept-retry
                                 linger linger-bytes loop-restart hold-responses?)
  #:transparent
  #:sealed)

(define (make-http-server-config #:limits [limits default-http-limits]
                                 #:timeouts [timeouts default-http-timeouts]
                                 #:body-limit [body-limit #f]
                                 #:read-buffer [read-buffer 16384]
                                 #:server-header [server-header #f]
                                 #:log [log #f]
                                 #:sweep-interval [sweep-interval 1]
                                 #:content-chunk [content-chunk 16384]
                                 #:accept-retry [accept-retry 0.05]
                                 #:linger [linger 1]
                                 #:linger-bytes [linger-bytes 262144]
                                 #:loop-restart [loop-restart 1]
                                 #:hold-responses? [hold-responses? #t])
  (unless (and (exact-integer? read-buffer) (>= read-buffer 1024))
    (raise-argument-error 'make-http-server-config "exact integer >= 1024" read-buffer))
  (unless (or (not server-header) (and (bytes? server-header) (field-value? server-header)))
    (raise-argument-error 'make-http-server-config "(or/c #f bytes?), a field value without control characters"
                          server-header))
  (unless (or (not log) (procedure-arity-includes? log 3))
    (raise-argument-error 'make-http-server-config "(or/c #f (-> symbol? string? (or/c exn? #f) any))" log))
  (unless (and (real? sweep-interval) (< 0 sweep-interval +inf.0))
    (raise-argument-error 'make-http-server-config "positive finite real" sweep-interval))
  (unless (exact-positive-integer? content-chunk)
    (raise-argument-error 'make-http-server-config "content-chunk: exact-positive-integer?" content-chunk))
  (for ([v (list accept-retry linger loop-restart)] [n '(accept-retry linger loop-restart)])
    (unless (and (real? v) (<= 0 v) (< v +inf.0))
      (raise-argument-error 'make-http-server-config (format "~a: nonnegative finite real" n) v)))
  (unless (exact-nonnegative-integer? linger-bytes)
    (raise-argument-error 'make-http-server-config "linger-bytes: exact-nonnegative-integer?" linger-bytes))
  (http-server-config (make-http-conn-config #:limits limits #:timeouts timeouts #:body-limit body-limit)
                      read-buffer server-header log sweep-interval content-chunk accept-retry
                      linger linger-bytes loop-restart (and hold-responses? #t)))

(define default-http-server-config (make-http-server-config))

;; now: () -> real, milliseconds from a monotonic origin; it must not raise
;; date: () -> bytes, the current time as an IMF-fixdate for the Date field, or #f for no Date. When it
;;   raises or gives anything else, responses go out without Date and the server logs an error
;; safe-date?: not a constructor argument. Whether date is known to do neither, so that the server need
;;   not guard its calls, which costs 1250 instructions each
(struct http-clock (now date [safe-date? #:auto #:mutable])
  #:auto-value #f
  #:sealed)
