#lang racket/base
;; Idle TCP connections with plain racket/tcp (no net/http): opens N connections to itself, a thread
;; per accepted end waits for input, and counts wakes that read nothing over 3 s. On Racket CS for
;; macOS built without _DARWIN_UNLIMITED_SELECT, every socket whose fd is 1024 or more reads as ready
;; (README "H7 的实现", defect 4): empty wakes go into the millions once the highest fd passes 1023.
;;   racket idle-floor.rkt N
(module test racket/base)   ; raco test: not a test
(require racket/tcp ffi/unsafe/port)
(define n (string->number (vector-ref (current-command-line-arguments) 0)))
(define l (tcp-listen 0 4096 #t "127.0.0.1"))
(define-values (lh port rh rp) (tcp-addresses l #t))
(define empty 0)
(define buf (make-bytes 4096))
(define max-fd
  (for/fold ([m 0]) ([i n])
    (define-values (cin cout) (tcp-connect "127.0.0.1" port))
    (define-values (in out) (tcp-accept l))
    (thread (lambda ()
              (let wait ()
                (sync in)
                (define k (read-bytes-avail!* buf in))
                (cond [(eqv? k 0) (set! empty (add1 empty)) (wait)]
                      [(eof-object? k) (void)]
                      [else (wait)]))))
    (max m (unsafe-port->file-descriptor in) (unsafe-port->file-descriptor cin))))
(sleep 1)
(define c0 (current-process-milliseconds))
(define e0 empty)
(sleep 3)
(printf "~a connections, highest fd ~a: ~a empty wakes and ~a ms CPU in 3 s\n"
        n max-fd (- empty e0) (- (current-process-milliseconds) c0))
