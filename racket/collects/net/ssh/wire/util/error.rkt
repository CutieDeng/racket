#lang racket/base
;; Errors of the SSH engine and the disconnection reason codes (RFC 4253 §11.1).

(provide (struct-out exn:fail:ssh)
         ssh-fail
         DISCONNECT-PROTOCOL-ERROR
         DISCONNECT-KEY-EXCHANGE-FAILED
         DISCONNECT-MAC-ERROR
         DISCONNECT-COMPRESSION-ERROR
         DISCONNECT-SERVICE-NOT-AVAILABLE
         DISCONNECT-VERSION-NOT-SUPPORTED
         DISCONNECT-HOST-KEY-NOT-VERIFIABLE
         DISCONNECT-CONNECTION-LOST
         DISCONNECT-BY-APPLICATION
         DISCONNECT-TOO-MANY-CONNECTIONS
         DISCONNECT-AUTH-CANCELLED
         DISCONNECT-NO-MORE-AUTH-METHODS)

(define DISCONNECT-PROTOCOL-ERROR 2)
(define DISCONNECT-KEY-EXCHANGE-FAILED 3)
(define DISCONNECT-MAC-ERROR 5)
(define DISCONNECT-COMPRESSION-ERROR 6)
(define DISCONNECT-SERVICE-NOT-AVAILABLE 7)
(define DISCONNECT-VERSION-NOT-SUPPORTED 8)
(define DISCONNECT-HOST-KEY-NOT-VERIFIABLE 9)
(define DISCONNECT-CONNECTION-LOST 10)
(define DISCONNECT-BY-APPLICATION 11)
(define DISCONNECT-TOO-MANY-CONNECTIONS 12)
(define DISCONNECT-AUTH-CANCELLED 13)
(define DISCONNECT-NO-MORE-AUTH-METHODS 14)

;; code: the reason code to send in SSH_MSG_DISCONNECT
(struct exn:fail:ssh exn:fail (code))

(define (ssh-fail code fmt . args)
  (raise (exn:fail:ssh (string-append "ssh: " (apply format fmt args)) (current-continuation-marks) code)))
