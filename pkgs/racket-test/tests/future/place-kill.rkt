#lang racket/base
(require racket/fixnum
         racket/future
         racket/place
         ffi/unsafe
         ffi/unsafe/atomic)

;; Check that the future pthreads of a place are done when the place
;; is, because they otherwise use resources of the place that have been
;; released. A future pthread in a foreign call is the exception: the
;; place doesn't wait for it, and it must exit without using the place.

;; Since this test may hang on failure, run with a `--timeout` argument on `raco test`.

(provide run)

(define THREADS 3)
(define WAIT 60)

(define sleep-usec
  (if (eq? (system-type) 'windows)
      (let ([Sleep (get-ffi-obj "Sleep" (ffi-lib "kernel32") (_fun #:blocking? #t _int -> _void))])
        (lambda (usec) (Sleep (quotient (+ usec 999) 1000))))
      (get-ffi-obj "usleep" #f (_fun #:blocking? #t _int -> _int))))

;; mode 'touch: threads create and touch futures, and the place can be
;;              killed while its future pthreads are starting
;; mode 'busy: all future pthreads are running futures that don't end,
;;             each changing its own element of `counts`
;; mode 'foreign: like 'busy, but mostly in foreign calls that return at
;;                about the time that the place is done
;; mode 'long-foreign: all future pthreads are in a long foreign call
;; mode 'lock: one future pthread is in a foreign call while it holds an
;;             uninterruptible lock, and the others wait for the lock
;; Half of the foreign calls are in uninterruptible mode.
(define (run pch)
  (define mode (place-channel-get pch))
  (define counts (place-channel-get pch))
  (define (start-all thunk)
    (define n (processor-count))
    (define s (make-fsemaphore 0))
    (for ([i (in-range n)])
      (future (lambda ()
                (fsemaphore-post s)
                (thunk i))))
    (for ([i (in-range n)])
      (fsemaphore-wait s)))
  (case mode
    [(touch)
     (for ([i (in-range THREADS)])
       (thread (lambda ()
                 (let loop ()
                   (touch (future (lambda () 1)))
                   (loop)))))]
    [(busy)
     (start-all (lambda (i)
                  (let loop ([n 1])
                    (fxvector-set! counts i n)
                    (loop (if (eq? n 1000000) 1 (add1 n))))))]
    [(foreign)
     (start-all (lambda (i)
                  (let loop ([n 1])
                    (define (go)
                      (sleep-usec (* 200 (modulo (+ i n) 10)))
                      (fxvector-set! counts i n))
                    (if (even? i) (go) (call-as-uninterruptible go))
                    (loop (add1 n)))))]
    [(long-foreign)
     (start-all (lambda (i)
                  (define (go) (sleep-usec (* 1000 1000 2 WAIT)))
                  (if (even? i) (go) (call-as-uninterruptible go))))]
    [(lock)
     (define l (make-uninterruptible-lock))
     (start-all (lambda (i)
                  (let loop ()
                    (uninterruptible-lock-acquire l)
                    (sleep-usec 1000)
                    (uninterruptible-lock-release l)
                    (loop))))])
  (place-channel-put pch 'ready)
  (sync never-evt))

(define-syntax-rule (check who expr)
  (unless expr
    (error 'place-kill "failed: ~a" who)))

(define (go mode n)
  (for ([i (in-range n)])
    (define pl (dynamic-place (variable-reference->module-source (#%variable-reference))
                              'run))
    (define counts (make-shared-fxvector (processor-count) 0))
    (place-channel-put pl mode)
    (place-channel-put pl counts)
    (check 'start (sync/timeout WAIT pl))
    (sleep (* 0.0005 (random 10)))
    (define t (thread (lambda () (place-kill pl))))
    (check 'kill (sync/timeout WAIT t))
    (when (memq mode '(busy foreign))
      (define at-end (fxvector-copy counts))
      (sleep 0.02)
      (check 'futures-stopped (equal? at-end (fxvector-copy counts)))))
  (printf "ok ~a\n" mode)
  (flush-output))

(module+ main
  (when (and (place-enabled?)
             (futures-enabled?))
    (go 'busy 10)
    (go 'foreign 50)
    (go 'long-foreign 3)
    (go 'touch 100)
    ;; last, because waiting pthreads remain when the holder exits
    (go 'lock 3)))

(module+ test
  (require (submod ".." main)))
