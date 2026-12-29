#lang racket/base
(require racket/fixnum
         racket/future
         racket/place
         ffi/unsafe)

;; Check that a foreign call that fails with an invalid memory reference
;; in a future leaves the future's OS thread in a state where it can run
;; other futures, and where a custodian shutdown, place exit, or place
;; kill can stop the futures that it runs.

;; Since this test may hang on failure, run with a `--timeout` argument on `raco test`.

(provide run)

(define WAIT 60)
(define N (processor-count))
(define FAILURES (* 4 N))

(define bad (cast 4096 _intptr _pointer))

(define-syntax-rule (define-calls id [opt ...] ...)
  (define id
    (list (get-ffi-obj "strlen" #f (_fun opt ... _pointer -> _size)) ...)))

(define-calls strlens
  []
  [#:save-errno 'posix]
  [#:blocking? #t]
  [#:lock-name "strlen"]
  [#:lock-name "strlen" #:blocking? #t]
  [#:lock-name "strlen" #:blocking? #t #:save-errno 'posix]
  [#:in-original-place? #t]
  [#:in-original-place? #t #:lock-name "strlen"]
  [#:in-original-place? #t #:save-errno 'posix])

(define-syntax-rule (check who expr)
  (unless expr
    (error 'foreign-failure "failed: ~a" who)))

(define (failure? f)
  (with-handlers ([exn:fail? (lambda (x) (regexp-match? #rx"invalid memory reference" (exn-message x)))])
    (touch f)
    #f))

(define (make-failures strlen)
  (for/list ([i (in-range FAILURES)])
    (future (lambda () (strlen bad)))))

;; futures that don't end, each changing its own element of `counts`
(define (make-busy counts)
  (define s (make-fsemaphore 0))
  (for ([i (in-range N)])
    (future (lambda ()
              (fsemaphore-post s)
              (let loop ([n 1])
                (fxvector-set! counts i n)
                (loop (if (eq? n 1000000) 1 (add1 n)))))))
  (for ([i (in-range N)])
    (fsemaphore-wait s)))

(define (check-stopped who counts)
  (define at-end (fxvector-copy counts))
  (sleep 0.02)
  (check who (equal? at-end (fxvector-copy counts))))

(define (go-custodian strlen)
  (define c (make-custodian))
  (define counts (make-fxvector N 0))
  (define ready (make-semaphore))
  (define fs #f)
  (parameterize ([current-custodian c])
    (thread (lambda ()
              (set! fs (make-failures strlen))
              (sleep 0.01)
              (make-busy counts)
              (semaphore-post ready)
              (sync never-evt))))
  (check 'busy (sync/timeout WAIT ready))
  (check 'shutdown (sync/timeout WAIT (thread (lambda () (custodian-shutdown-all c)))))
  (check-stopped 'futures-stopped counts)
  (for ([f (in-list fs)])
    (check 'failure (failure? f)))
  (check 'touch (= 5 (touch (future (lambda () 5))))))

(define (run pch)
  (define strlen (list-ref strlens (place-channel-get pch)))
  (define mode (place-channel-get pch))
  (define counts (place-channel-get pch))
  (define fs (make-failures strlen))
  (sleep 0.01)
  (make-busy counts)
  (case mode
    [(kill)
     (place-channel-put pch 'ready)
     (sync never-evt)]
    [else
     (for ([f (in-list fs)])
       (check 'failure (failure? f)))
     (place-channel-put pch 'ready)
     (exit 7)]))

(define (go-place which mode)
  (define pl (dynamic-place (variable-reference->module-source (#%variable-reference))
                            'run))
  (define counts (make-shared-fxvector N 0))
  (place-channel-put pl which)
  (place-channel-put pl mode)
  (place-channel-put pl counts)
  (check 'start (sync/timeout WAIT pl))
  (case mode
    [(kill)
     (check 'kill (sync/timeout WAIT (thread (lambda () (place-kill pl)))))]
    [else
     (check 'exit (sync/timeout WAIT (place-dead-evt pl)))
     (check 'status (= 7 (place-wait pl)))])
  (check-stopped 'place-futures-stopped counts))

(module+ main
  (when (and (futures-enabled?)
             (eq? 'chez-scheme (system-type 'vm))
             (memq (system-type) '(unix macosx)))
    (for ([strlen (in-list strlens)]
          [which (in-naturals)])
      (go-custodian strlen)
      (when (place-enabled?)
        (go-place which 'kill)
        (go-place which 'exit))
      (printf "ok ~a\n" which)
      (flush-output))))

(module+ test
  (require (submod ".." main)))
