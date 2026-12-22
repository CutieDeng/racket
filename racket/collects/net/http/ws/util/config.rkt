#lang racket/base
;; Configuration of the WebSocket connection engine: the limits and timers of README §5.

(provide (struct-out ws-config)
         make-ws-config
         default-ws-config)

;; max-frame, max-message: bytes of payload in one data frame and in one message -> close 1009;
;; max-fragments: frames in one message -> close 1009;
;; ping-interval: seconds without receiving anything before the engine sends a ping (#f: never);
;; idle-timeout: seconds without receiving anything before the connection is given up (#f: never);
;; close-timeout: seconds to wait for the peer's Close after sending one;
;; fragment-size: #f, or the payload size at which outgoing messages are split into frames;
;; text: 'string or 'bytes, how received text messages are delivered
(struct ws-config (max-frame max-message max-fragments ping-interval idle-timeout close-timeout fragment-size text)
  #:transparent
  #:sealed)

(define (make-ws-config #:max-frame [max-frame (* 1024 1024)]
                        #:max-message [max-message (* 16 1024 1024)]
                        #:max-fragments [max-fragments 1024]
                        #:ping-interval [ping-interval 30]
                        #:idle-timeout [idle-timeout 90]
                        #:close-timeout [close-timeout 5]
                        #:fragment-size [fragment-size #f]
                        #:text [text 'string])
  (define who 'make-ws-config)
  (for ([v (list max-frame max-message max-fragments)] [n '(max-frame max-message max-fragments)])
    (unless (exact-positive-integer? v) (raise-argument-error who (format "~a: exact-positive-integer?" n) v)))
  (for ([v (list ping-interval idle-timeout)] [n '(ping-interval idle-timeout)])
    (unless (or (not v) (and (real? v) (positive? v))) (raise-argument-error who (format "~a: (or/c #f positive real)" n) v)))
  (unless (and (real? close-timeout) (positive? close-timeout)) (raise-argument-error who "close-timeout: positive real" close-timeout))
  (unless (or (not fragment-size) (exact-positive-integer? fragment-size))
    (raise-argument-error who "fragment-size: (or/c #f exact-positive-integer?)" fragment-size))
  (unless (memq text '(string bytes)) (raise-argument-error who "text: (or/c 'string 'bytes)" text))
  (ws-config max-frame max-message max-fragments ping-interval idle-timeout close-timeout fragment-size text))

(define default-ws-config (make-ws-config))
