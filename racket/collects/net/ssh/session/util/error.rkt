#lang racket/base
;; What the session components raise.

(provide (struct-out exn:fail:ssh:closed)
         (struct-out exn:fail:ssh:auth)
         (struct-out exn:fail:ssh:open)
         raise-closed)

;; the connection has ended. code: the reason code of the peer's SSH_MSG_DISCONNECT or of ours, or #f
;; when the network connection just ended; by-peer?: whether the peer sent it
(struct exn:fail:ssh:closed exn:fail (code by-peer?))
;; no credential was accepted. methods: what the server would still take; notes: why some were not used
(struct exn:fail:ssh:auth exn:fail (methods notes))
;; the peer refused to open a channel, or to listen for us (code #f)
(struct exn:fail:ssh:open exn:fail (code))

;; raises e anew, with the marks of the place where it matters
(define (raise-closed e)
  (raise (if (exn:fail:ssh:closed? e)
             (exn:fail:ssh:closed (exn-message e) (current-continuation-marks) (exn:fail:ssh:closed-code e) (exn:fail:ssh:closed-by-peer? e))
             e)))
