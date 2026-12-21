#lang racket/base
;; Limits and times of a session, the same for client and server.

(provide (struct-out session-config)
         make-session-config)

;; login-timeout: seconds from the start of the connection until the user is authenticated, or #f
;; keepalive: seconds without input until the peer is asked for a sign of life, or #f; keepalive-count:
;;   unanswered questions until the connection counts as lost
;; window: bytes a channel's peer may send before the application has read them; max-channels:
;;   open at once; what the peer started with a channel that is closed counts until it has ended
;; output-buffer: bytes of an application's output kept per channel; output-limit: bytes ready for the
;;   network from which on channels wait; linger: seconds to get rid of the last output when closing
;;
;; output-buffer is the pipe between an application's thread and the connection's own. The connection
;; takes at most a packet's worth from a channel at a time and keeps taking while its backlog is under
;; output-limit, so a pipe this one empties is a pipe the connection then waits on, and the two threads
;; trade places once for every pipe-full. Below a quarter of a mebibyte that trade is what bounds bulk
;; transfer: uploading a mebibyte to OpenSSH's sshd took about sixteen turns of the connection's loop
;; at 131072 bytes and under two at 262144, the rate rose about a fifth, and the processor time a
;; mebibyte fell about a tenth. Larger buys nothing: 393216 and 524288 measured the same as 262144.
;; (One machine, one peer; sizes between the two were swept and the step is at 262144.)
;;
;; A channel holds one pipe of this size, or two when its standard error is kept apart, so an
;; application with very many channels may want it smaller.
(struct session-config (login-timeout keepalive keepalive-count window max-channels output-buffer output-limit linger) #:transparent)

(define (make-session-config #:login-timeout [login-timeout 120]
                             #:keepalive [keepalive #f]
                             #:keepalive-count [keepalive-count 3]
                             #:window [window 2097152]
                             #:max-channels [max-channels 1000]
                             #:output-buffer [output-buffer 262144]
                             #:output-limit [output-limit 1048576]
                             #:linger [linger 5])
  (define who 'make-session-config)
  (for ([v (list login-timeout keepalive)])
    (unless (or (not v) (and (real? v) (positive? v))) (raise-argument-error who "(or/c #f positive real)" v)))
  (unless (and (real? linger) (>= linger 0)) (raise-argument-error who "nonnegative real" linger))
  (for ([v (list keepalive-count max-channels output-buffer output-limit)])
    (unless (exact-positive-integer? v) (raise-argument-error who "exact-positive-integer?" v)))
  (unless (and (exact-integer? window) (<= 32768 window #x7FFFFFFF)) (raise-argument-error who "a window of 32768 to 2^31-1 bytes" window))
  (session-config login-timeout keepalive keepalive-count window max-channels output-buffer output-limit linger))
