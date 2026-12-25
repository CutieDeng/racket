#lang racket/base
(require "check.rkt"
         "parameter.rkt"
         "future-object.rkt"
         "future-lock.rkt"
         (submod "future.rkt" for-fsemaphore))

(provide fsemaphore?
         make-fsemaphore
         fsemaphore-post
         fsemaphore-wait
         fsemaphore-try-wait?
         fsemaphore-count)

(struct fsemaphore ([c #:mutable] ; counter
                    lock
                    ;; queue of `fsemaphore-waiter`s:
                    [queue-head #:mutable]
                    [queue-tail #:mutable])
  #:authentic)

(define/who (make-fsemaphore init)
  (check who exact-nonnegative-integer? init)
  (fsemaphore init
              (make-lock)
              null
              null))

(define/who (fsemaphore-post fs)
  (check who fsemaphore? fs)
  (with-lock (fsemaphore-lock fs)
    (define c (fsemaphore-c fs))
    (cond
      [(zero? c)
       (let loop ()
         (define queue-head (fsemaphore-queue-head fs))
         (cond
           [(pair? queue-head)
            (define w (car queue-head))
            (set-fsemaphore-queue-head! fs (cdr queue-head))
            (unless (future-notify-dependent (fsemaphore-waiter-future w) w)
              ;; future for `thread/parallel` was terminated or suspended; try next
              (loop))]
           [(pair? (fsemaphore-queue-tail fs))
            (set-fsemaphore-queue-head! fs (reverse (fsemaphore-queue-tail fs)))
            (set-fsemaphore-queue-tail! fs null)
            (loop)]
           [else
            (set-fsemaphore-c! fs 1)]))]
      [else
       (set-fsemaphore-c! fs (add1 c))])))

(define (fsemaphore-remove-waiter! fs w)
  (with-lock (fsemaphore-lock fs)
    (set-fsemaphore-queue-head! fs (remq w (fsemaphore-queue-head fs)))
    (set-fsemaphore-queue-tail! fs (remq w (fsemaphore-queue-tail fs)))))

(define/who (fsemaphore-wait fs)
  (check who fsemaphore? fs)
  (do-fsemaphore-wait fs))

(define (do-fsemaphore-wait fs)
  (future-unblock) ; in case we should be a in a future pthread, but aren't
  (lock-acquire (fsemaphore-lock fs))
  (define c (fsemaphore-c fs))
  (cond
    [(zero? c)
     (define me-f (current-future))
     (cond
       [me-f
        (define w (fsemaphore-waiter me-f #f (lambda (w) (fsemaphore-remove-waiter! fs w))))
        (lock-acquire (future*-lock me-f))
        (set-fsemaphore-queue-tail! fs (cons w (fsemaphore-queue-tail fs)))
        (future-maybe-notify-stop me-f)
        (set-future*-state! me-f w)
        (lock-release (fsemaphore-lock fs))
        (future-suspend) ; expects lock on me-f and releases it
        ;; without a grant, the future was stopped and then resumed
        (unless (fsemaphore-waiter-granted? w)
          (do-fsemaphore-wait fs))]
       [else
        (lock-release (fsemaphore-lock fs))
        (call-in-future (lambda () (fsemaphore-wait fs)))])]
    [else
     (set-fsemaphore-c! fs (sub1 c))
     (lock-release (fsemaphore-lock fs))]))

(define/who (fsemaphore-try-wait? fs)
  (check who fsemaphore? fs)
  (with-lock (fsemaphore-lock fs)
    (define c (fsemaphore-c fs))
    (cond
      [(zero? c) #f]
      [else
       (set-fsemaphore-c! fs (sub1 c))
       #t])))

(define/who (fsemaphore-count fs)
  (check who fsemaphore? fs)
  (with-lock (fsemaphore-lock fs)
    (fsemaphore-c fs)))
