#lang racket/base

;; A mutual-exclusion lock that survives the death of its holder.
;;
;; A plain semaphore used as a lock stays taken when the thread holding it
;; is killed (kill-thread, custodian-shutdown-all): dynamic-wind post thunks
;; do not run on a kill, so every later thread that waits for the lock waits
;; forever. This lock records its holder. A waiter also waits for the
;; holder's death; when the holder died without releasing the lock, the
;; waiter takes the lock over and is told so, together with the payload the
;; dead holder gave when it acquired the lock, so that it can deal with
;; state the dead holder may have left half-updated. Such payloads stay in
;; the lock until the new holder says it dealt with them
;; (kill-safe-lock-handled!): a holder that dies or escapes while dealing
;; with them passes them on to the next holder, together with its own.
;;
;; The state is one immutable `hold` in a box, changed only by box-cas!
;; (retried on failure, which can be spurious), so the lock needs no atomic
;; region and works for threads in different parallel thread pools: an
;; acquire fence follows every acquisition and a release fence precedes
;; every release, so the data the lock protects is ordered as with a
;; semaphore. A holder that is suspended rather than dead keeps
;; the lock, as with a semaphore.

(provide make-kill-safe-lock
         kill-safe-lock?
         kill-safe-lock-acquire!
         kill-safe-lock-try-acquire!
         kill-safe-lock-handled!
         kill-safe-lock-release!
         kill-safe-lock-free-evt
         (struct-out taken-over)
         with-kill-safe-lock
         call-with-kill-safe-lock
         call-with-kill-safe-lock/try)

;; owner: the holding thread, or #f when the lock is free.
;; payload: what the holder gave to acquire.
;; done: #f, or a semaphore posted when this hold ends; a waiter adds it.
;; pending: payloads of dead holders not yet dealt with, newest first.
(struct hold (owner payload done pending))
(define FREE (hold #f #f #f '()))

(struct kill-safe-lock (b))

;; what acquire returns when there are payloads of dead holders to deal
;; with: the list, oldest first
(struct taken-over (payloads))

(define (make-kill-safe-lock) (kill-safe-lock (box FREE)))

;; -> #f (held by a live thread), #t (acquired), or a taken-over (acquired,
;; and payloads of dead holders are pending; see kill-safe-lock-handled!)
(define (kill-safe-lock-try-acquire! l [payload #f])
  (define b (kill-safe-lock-b l))
  (define me (current-thread))
  (define (result pending) (if (null? pending) #t (taken-over (reverse pending))))
  (let loop ()
    (define h (unbox b))
    (define owner (hold-owner h))
    (cond
      [(not owner)
       (cond
         [(box-cas! b h (hold me payload #f (hold-pending h)))
          (memory-order-acquire)
          (result (hold-pending h))]
         [else (loop)])]
      [(eq? owner me)
       (raise-arguments-error 'kill-safe-lock-acquire! "the current thread already holds the lock")]
      [(thread-dead? owner)
       (define pending (cons (hold-payload h) (hold-pending h)))
       (cond
         [(box-cas! b h (hold me payload #f pending))
          (memory-order-acquire)
          ;; other waiters re-check and find the lock held again
          (when (hold-done h) (semaphore-post (hold-done h)))
          (result pending)]
         [else (loop)])]
      [else #f])))

;; Waits until the lock is acquired. The wait is not breakable. A caller
;; that releases in a dynamic-wind post thunk must disable breaks around
;; this call and the entry to that dynamic-wind (call-with-kill-safe-lock
;; does).
;; -> #t or a taken-over, as kill-safe-lock-try-acquire!
(define (kill-safe-lock-acquire! l [payload #f])
  (let loop ()
    (or (kill-safe-lock-try-acquire! l payload)
        (begin
          (parameterize-break #f (sync (kill-safe-lock-free-evt l)))
          (loop)))))

;; The current holder dealt with the pending payloads of dead holders.
(define (kill-safe-lock-handled! l)
  (update-own-hold! l 'kill-safe-lock-handled!
                    (lambda (h) (hold (hold-owner h) (hold-payload h) (hold-done h) '()))))

;; An evt ready when the lock may be acquirable: it was free when the evt
;; was made, or the hold seen then ended (released, or the holder died).
;; Its result is unspecified; try to acquire again after it.
(define (kill-safe-lock-free-evt l)
  (define b (kill-safe-lock-b l))
  (let loop ()
    (define h (unbox b))
    (define owner (hold-owner h))
    (cond
      [(not owner) always-evt]
      [(hold-done h)
       => (lambda (s) (choice-evt (semaphore-peek-evt s) (thread-dead-evt owner)))]
      [else
       (define s (make-semaphore 0))
       (if (box-cas! b h (hold owner (hold-payload h) s (hold-pending h)))
           (choice-evt (semaphore-peek-evt s) (thread-dead-evt owner))
           (loop))])))

;; Releases a lock the current thread holds. Pending payloads not dealt
;; with stay for the next holder.
(define (kill-safe-lock-release! l)
  (memory-order-release)
  (define h (update-own-hold! l 'kill-safe-lock-release!
                              (lambda (h) (if (null? (hold-pending h)) FREE (hold #f #f #f (hold-pending h))))))
  (when (hold-done h) (semaphore-post (hold-done h))))

;; replaces the current thread's hold by (f hold); -> the old hold
(define (update-own-hold! l who f)
  (define b (kill-safe-lock-b l))
  (define me (current-thread))
  (let loop ()
    (define h (unbox b))
    (unless (eq? (hold-owner h) me)
      (raise-arguments-error who "the current thread does not hold the lock"))
    (if (box-cas! b h (f h)) h (loop))))

;; Runs body with the lock held; released on return or escape (a kill
;; leaves it to the next waiter's take-over). When payloads of dead holders
;; are pending, (on-take-over payload) runs first for each, oldest first,
;; with breaks disabled, the lock held, and inside the extent that releases
;; it. Breaks are disabled from the wait until the releasing extent is
;; entered, so a break cannot fall between acquiring and that extent; body
;; runs with the caller's break state. Body cannot be re-entered through a
;; continuation (the lock is not taken again).
(define-syntax-rule (with-kill-safe-lock lock-expr payload-expr on-take-over-expr body ...)
  (call-with-kill-safe-lock lock-expr payload-expr on-take-over-expr (lambda () body ...)))

(define (call-with-kill-safe-lock l payload on-take-over thunk)
  (define enabled? (break-enabled))
  (parameterize-break #f
    (locked-extent l (kill-safe-lock-acquire! l payload) on-take-over enabled? thunk)))

;; As call-with-kill-safe-lock, but when a live thread holds the lock,
;; returns (busy-thunk) at once instead of waiting.
(define (call-with-kill-safe-lock/try l payload on-take-over thunk busy-thunk)
  (define enabled? (break-enabled))
  (parameterize-break #f
    (define r (kill-safe-lock-try-acquire! l payload))
    (if r
        (locked-extent l r on-take-over enabled? thunk)
        (parameterize-break enabled? (busy-thunk)))))

;; called with breaks disabled and the lock just acquired (r: #t or a taken-over)
(define (locked-extent l r on-take-over enabled? thunk)
  (define entered? #f)
  (dynamic-wind
   (lambda ()
     (when entered? (error 'kill-safe-lock "cannot re-enter a locked extent"))
     (set! entered? #t))
   (lambda ()
     (when (taken-over? r)
       (for ([p (in-list (taken-over-payloads r))]) (on-take-over p))
       (kill-safe-lock-handled! l))
     (parameterize-break enabled? (thunk)))
   (lambda () (kill-safe-lock-release! l))))
