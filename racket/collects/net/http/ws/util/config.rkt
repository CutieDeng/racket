#lang racket/base
;; Configuration of the WebSocket connection engine: the limits and timers of README §5.

(require "../../wire/util/define-config.rkt")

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
(define-config ws-config make-ws-config default-ws-config
  [max-frame (* 1024 1024) positive-integer]
  [max-message (* 16 1024 1024) positive-integer]
  [max-fragments 1024 positive-integer]
  [ping-interval 30 positive-real/false]
  [idle-timeout 90 positive-real/false]
  [close-timeout 5 positive-real]
  [fragment-size #f positive-integer/false]
  [text 'string (cons (lambda (v) (memq v '(string bytes))) "(or/c 'string 'bytes)")])
