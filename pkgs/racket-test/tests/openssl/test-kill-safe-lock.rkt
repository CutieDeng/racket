#lang racket/base

;; The lock of the TLS driver, the QUIC endpoint and the WebSocket layer
;; (openssl/private/kill-safe-lock): who gets it after a release, and what
;; happens when threads that hold it or wait for it are killed or suspended.
;;
;; 1. a thread that takes the lock again and again does not keep others from
;;    it, whether they wait for it or try and wait for a change; with
;;    #:hand-over-ms 0 (or current-kill-safe-lock-hand-over-ms 0 when the
;;    lock is made) at most a turn or two goes first
;; 2. waiters get it in the order in which they began to wait
;; 3. a killed holder: the next one takes the lock over, with the payload
;; 4. a waiter killed between the release that made it the holder and its first
;;    step is no killed holder: nothing was done under the lock
;; 5. waiters killed together with the holder do not keep the others waiting
;; 6. a suspended waiter is passed over, also right after the release; it gets
;;    the lock after it is resumed
;; 7. random kills and suspensions, in one OS thread and in parallel ones:
;;    never two holders, never a lock nobody gets

(module+ test
  (require rackunit
           openssl/private/kill-safe-lock)

  (define LIMIT 20)     ; seconds for what should take no time

  (define (acquire! l payload) (kill-safe-lock-acquire! l payload))
  (define (release! l) (kill-safe-lock-release! l))
  (define (with l payload thunk)
    (define over '())
    (call-with-kill-safe-lock l payload (lambda (p) (set! over (cons p over))) thunk)
    (reverse over))
  ;; a thread that waits for l: runs until it does (it blocks in the wait)
  (define (waiter l payload note)
    (define t (thread (lambda () (define over (with l payload (lambda () (note payload)))) (note (cons payload over)))))
    (settle)
    t)
  (define (settle) (for ([i 20]) (sleep 0)) (sleep 0.01))
  (define (ends? t what) (check-not-false (sync/timeout LIMIT t) what))

  ;; 1. with #:hand-over-ms 0, between the moment a thread begins to wait and
  ;; its turn, the busy thread gets the lock at most once more (twice for a
  ;; thread that tries: it can find the lock taken just before it waits for
  ;; the change). With the default, the busy thread goes on for about a
  ;; millisecond before it hands over; the bound is loose, since a turn is
  ;; a few microseconds.
  (define (with/try l payload thunk)
    (let loop ()
      (define r (call-with-kill-safe-lock/try l payload void thunk (lambda () 'busy)))
      (when (eq? r 'busy)
        (sync (kill-safe-lock-free-evt l))
        (loop))))
  (for ([with/other (list with with/try with with)] [limit '(2 4 2000 2)] [ms '(0 0 1 param-0)])
    (define l (if (eq? ms 'param-0)
                  (parameterize ([current-kill-safe-lock-hand-over-ms 0]) (make-kill-safe-lock))
                  (make-kill-safe-lock #:hand-over-ms ms)))
    (define turns 0)
    (define stop? #f)
    (define busy
      (thread (lambda ()
                (let loop ()
                  (unless stop?
                    (with l 'busy (lambda () (set! turns (add1 turns)) (for ([i 200]) (random 10))))
                    (loop))))))
    (define worst 0)
    (define other
      (thread (lambda ()
                (for ([i 300])
                  (define before turns)
                  (with/other l 'other (lambda () (set! worst (max worst (- turns before)))))
                  (sleep 0)))))
    (ends? other "1: the other thread gets its turns")
    (set! stop? #t)
    (ends? busy "1: the busy thread ends")
    (check-true (<= worst limit) (format "1 (~a ms): the busy thread went first ~a times in a row" ms worst)))

  (check-exn exn:fail:contract? (lambda () (current-kill-safe-lock-hand-over-ms -1)))
  (check-exn exn:fail:contract? (lambda () (make-kill-safe-lock #:hand-over-ms 'x)))

  ;; 2.
  (let ()
    (define l (make-kill-safe-lock))
    (define order '())
    (define (note x) (unless (pair? x) (set! order (cons x order))))
    (acquire! l 'main)
    (define ts (for/list ([i 10]) (waiter l i note)))
    (release! l)
    ;; the thread that released waits behind them
    (with l 'main (lambda () (note 'main)))
    (for ([t ts]) (ends? t "2: a waiter ends"))
    (check-equal? (reverse order) '(0 1 2 3 4 5 6 7 8 9 main) "2: first come, first served"))

  ;; 3. and 5.: kill the holder, and the first `k` of 6 waiters, at once
  (for ([k '(0 1 3 5)])
    (define l (make-kill-safe-lock))
    (define notes '())
    (define (note x) (set! notes (cons x notes)))
    (define held (make-semaphore 0))
    (define c (make-custodian))
    (define holder
      (parameterize ([current-custodian c])
        (thread (lambda () (with l 'holder (lambda () (semaphore-post held) (sync never-evt)))))))
    (semaphore-wait held)
    (define dying (for/list ([i k]) (parameterize ([current-custodian c]) (waiter l (list 'dying i) note))))
    (define living (for/list ([i (- 6 k)]) (waiter l i note)))
    (custodian-shutdown-all c)
    (for ([t living]) (ends? t (format "5: a waiter behind ~a dead ones ends" k)))
    (check-equal? (filter pair? (reverse notes))
                  (cons (list 0 'holder) (for/list ([i (in-range 1 (- 6 k))]) (list i)))
                  (format "3: the payload of the dead holder comes once, to the first waiter (~a dead)" k)))

  ;; 4.: killed after the release that made it the holder
  (let ()
    (define hits 0)
    (for ([i 200] #:unless (>= hits 20))
      (define l (make-kill-safe-lock #:hand-over-ms 0))
      (define ran? #f)
      (acquire! l 'main)
      (define first-one (thread (lambda () (with l 'first (lambda () (set! ran? #t))))))
      (for ([i 5]) (sleep 0))
      (define over #f)
      (define second-one (thread (lambda () (set! over (with l 'second void)))))
      (for ([i 5]) (sleep 0))
      (release! l)
      (kill-thread first-one)
      (ends? second-one "4: the next waiter ends")
      (unless ran?
        (set! hits (add1 hits))
        (check-equal? over '() "4: a holder that had not run left nothing behind")))
    (check-true (positive? hits) "4: a thread was killed before its first step"))

  ;; 6.
  (let ()
    (define l (make-kill-safe-lock #:hand-over-ms 0))
    (define notes '())
    (define (note x) (set! notes (cons x notes)))
    (acquire! l 'main)
    (define a (waiter l 'a note))
    (define b (waiter l 'b note))
    (define c (waiter l 'c note))
    (thread-suspend a)
    (settle)
    (release! l)
    (ends? b "6: the waiter behind a suspended one ends")
    (ends? c "6: the last waiter ends")
    (check-equal? (kill-safe-lock-try-acquire! l) #t "6: the lock is free")
    (thread-resume a)
    (settle)
    (check-false (memq 'a notes) "6: a resumed thread waits")
    (release! l)
    (ends? a "6: the resumed thread gets the lock")
    ;; suspended right after the release that made it the holder
    (acquire! l 'main)
    (define ran? #f)
    (define d (thread (lambda () (with l 'd (lambda () (set! ran? #t))))))
    (for ([i 5]) (sleep 0))
    (define e (waiter l 'e note))
    (release! l)
    (thread-suspend d)
    (ends? e "6: the waiter behind a holder suspended before its first step ends")
    (ends? (thread (lambda () (with l 'f void))) "6: and so does a later one")
    (thread-resume d)
    (ends? d "6: the suspended holder gets the lock again")
    (check-true ran?)
    ;; a suspended holder that has begun keeps the lock
    (define in (make-semaphore 0))
    (define g (thread (lambda () (with l 'g (lambda () (semaphore-post in) (sync (alarm-evt (+ 200 (current-inexact-milliseconds)))))))))
    (semaphore-wait in)
    (thread-suspend g)
    (check-false (kill-safe-lock-try-acquire! l) "6: a suspended holder keeps the lock")
    (define h (waiter l 'h note))
    (check-false (sync/timeout 0.05 h))
    (thread-resume g)
    (ends? h "6: and gives it up after it is resumed"))

  ;; 7.
  (define (stress make-thread n-threads ms [hand-over-ms 1])
    (define l (make-kill-safe-lock #:hand-over-ms hand-over-ms))
    (define holder (box #f))
    (define clashes 0)
    (define turns 0)
    (define end (+ (current-inexact-milliseconds) ms))
    ;; a holder killed inside leaves its name in `holder` and hands its payload on
    (define (work)
      (let loop ()
        (define me (current-thread))
        (define over '())
        (call-with-kill-safe-lock l me
                                  (lambda (dead) (when (eq? (unbox holder) dead) (set-box! holder #f)))
                                  (lambda ()
                                    (when (unbox holder) (set! clashes (add1 clashes)))
                                    (set-box! holder me)
                                    (set! turns (add1 turns))
                                    (for ([i (random 40)]) (random 10))
                                    (when (zero? (random 50)) (sleep 0))
                                    (unless (eq? (unbox holder) me) (set! clashes (add1 clashes)))
                                    (set-box! holder #f)))
        (when (zero? (random 4)) (sleep 0))
        (loop)))
    (define threads (for/vector ([i n-threads]) (make-thread work)))
    (let loop ()
      (when (< (current-inexact-milliseconds) end)
        (define i (random n-threads))
        (define t (vector-ref threads i))
        (case (random 3)
          [(0) (kill-thread t) (vector-set! threads i (make-thread work))]
          [(1) (thread-suspend t) (sleep 0) (thread-resume t)]
          [else (void)])
        (sleep (if (zero? (random 5)) 0.001 0))
        (loop)))
    ;; everybody still gets a turn
    (define before turns)
    (define last-one (thread (lambda () (for ([i 20]) (call-with-kill-safe-lock l #f void void)))))
    (ends? last-one "7: a new thread gets the lock")
    (for ([t threads]) (kill-thread t))
    (ends? (thread (lambda () (call-with-kill-safe-lock l #f void void))) "7: also after all others were killed")
    (check-equal? clashes 0 "7: one holder at a time")
    (check-true (> turns 100) (format "7: ~a turns" turns)))
  (stress (lambda (work) (thread work)) 8 2000)
  (stress (lambda (work) (thread work)) 8 1000 0)
  (when (eq? (system-type 'vm) 'chez-scheme)
    (define pool (make-parallel-thread-pool 4))
    (stress (lambda (work) (thread #:pool pool work)) 6 2000)
    (parallel-thread-pool-close pool)))
