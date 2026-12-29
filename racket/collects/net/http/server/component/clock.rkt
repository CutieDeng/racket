#lang racket/base
;; The system clock as an http-clock: monotonic milliseconds for timeouts, and the Date field text,
;; made once per second (README §7 item 4). The text is immutable, so that a response head with it can be
;; kept (conn/util/conn.rkt).

(require "../../message/util/date.rkt"
         "../util/config.rkt")

(provide make-system-http-clock)

(define (make-system-http-clock)
  ;; (cons seconds date-bytes), replaced as a whole so a reader never sees a mixed pair
  (define cache (box (cons #f #f)))
  (define clock
    (http-clock
     (lambda () (current-inexact-monotonic-milliseconds))
     (lambda ()
       (define s (current-seconds))
       (define c (unbox cache))
       (cond
         [(eqv? (car c) s) (cdr c)]
         [else
          (define d (bytes->immutable-bytes (seconds->http-date s)))
          (set-box! cache (cons s d))
          d]))))
  (set-http-clock-safe-date?! clock #t)
  clock)
