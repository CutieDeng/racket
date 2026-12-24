#lang racket/base
(require "../common/check.rkt"
         "../host/thread.rkt"
         "check.rkt"
         "port.rkt"
         "output-port.rkt"
         "lock.rkt"
         "file-stream.rkt")

(provide prop:file-truncate
         file-truncate)

(define-values (prop:file-truncate file-truncate? file-truncate-ref)
  (make-struct-type-property 'file-truncate))

(define/who (file-truncate p pos)
  (unless (and (output-port? p)
               (file-stream-port? p))
    (raise-argument-error who "(and/c output-port? file-stream-port?)" p))
  (check 'file-truncate exact-nonnegative-integer? pos)
  (let ([cp (->core-output-port p)])
    ;; if `p` is also an input port, then `file-stream-port?` is about
    ;; that side of `p`
    (unless (file-truncate? cp)
      (raise-argument-error who "(and/c output-port? file-stream-port?)" p))
    (with-lock cp
      (check-not-closed who cp)
      ((file-truncate-ref cp) cp pos))))
