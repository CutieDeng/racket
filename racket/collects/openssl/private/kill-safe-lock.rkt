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
;; A thread that takes the lock again and again does not shut out the others:
;; a release hands the lock over to the oldest waiter once it has waited for
;; `hand-over-ms` milliseconds, and then the releasing thread waits behind the
;; others, as with a semaphore. A release before that time leaves the lock
;; free and wakes the oldest waiter to take it, so a thread that takes the
;; lock again at once can go first: handing over at every release would make
;; every acquisition by two busy threads a thread switch. With 0, every
;; release hands over. `hand-over-ms` is make-kill-safe-lock's keyword; its
;; default is the value of the parameter current-kill-safe-lock-hand-over-ms
;; (at first 1) when the lock is made, so an application chooses it for the
;; TLS connections, QUIC endpoints and WebSockets it makes.
;; (kill-safe-lock-try-acquire! and kill-safe-lock-free-evt have no part in
;; that order; see the latter.)
;;
;; The state is one immutable `hold` in a box, changed only by box-cas!
;; (retried on failure, which can be spurious), so taking and releasing a
;; lock that nobody waits for needs no atomic region, and the lock works for
;; threads in different parallel thread pools: an acquire fence follows
;; every acquisition and a release fence precedes every release, so the data
;; the lock protects is ordered as with a semaphore. A holder that is
;; suspended rather than dead keeps the lock, as with a semaphore; a
;; suspended thread that waits is passed over, and waits again, as the last
;; one, when it is resumed.
;;
;; How a waiter finds out that the holder died: waking all waiters at every
;; release would cost a square number of wakeups, so each waiter watches one
;; thread, the last one ahead of it that can run (the holder, or a waiter).
;; Waiters are only added at the end, and one that cannot run is taken out
;; by whoever finds it, so the watched thread stays directly ahead until it
;; dies, is suspended, or releases the lock to the waiter that watches it.
;; Whoever dies, the next live waiter is thus woken and looks again.

(require (only-in ffi/unsafe/atomic start-atomic end-atomic in-atomic-mode?))

(provide make-kill-safe-lock
         current-kill-safe-lock-hand-over-ms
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
;; grant: #f, or, from the release that made the owner the holder until the
;;   owner runs again, the owner's waiter. Meanwhile the owner has done
;;   nothing under the lock, and it can still lose it by dying or by being
;;   suspended.
;; done: #f, or a semaphore posted when this hold ends; kill-safe-lock-free-evt
;;   adds it.
;; pending: payloads of dead holders not yet dealt with, newest first.
;; front, back: the waiters, oldest first in front and newest first in back;
;;   those in front are older. A released lock that was not handed over can
;;   be free with waiters.
;; called: #f, or the waiter woken by a release to take the free lock, until
;;   it looks at the lock again; a release does not wake it twice.
(struct hold (owner payload grant done pending front back called) #:authentic)
(define FREE (hold #f #f #f #f '() '() '() #f))

;; a thread that waits. wake: posted when it should look at the lock again:
;; the lock is its own now or free, or it was taken out of the queue.
;; since: when it began to wait, in milliseconds
(struct waiter (thread payload wake since) #:authentic)

;; hand-over-ms: see the top of the file
(struct kill-safe-lock (b hand-over-ms))

;; what acquire returns when there are payloads of dead holders to deal
;; with: the list, oldest first
(struct taken-over (payloads))

(define (check-hand-over-ms who v)
  (unless (and (real? v) (>= v 0)) (raise-argument-error who "(>=/c 0)" v))
  v)

(define current-kill-safe-lock-hand-over-ms
  (make-parameter 1 (lambda (v) (check-hand-over-ms 'current-kill-safe-lock-hand-over-ms v))))

(define (make-kill-safe-lock #:hand-over-ms [hand-over-ms (current-kill-safe-lock-hand-over-ms)])
  (kill-safe-lock (box FREE) (check-hand-over-ms 'make-kill-safe-lock hand-over-ms)))

(define (now) (current-inexact-monotonic-milliseconds))

(define (pending->result pending) (if (null? pending) #t (taken-over (reverse pending))))

;; Whether the lock is there to be taken: it is free, its holder died, or the
;; thread it was handed to can no longer run and had not begun to use it.
(define (takeable? h)
  (define owner (hold-owner h))
  (or (not owner)
      (thread-dead? owner)
      (and (hold-grant h) (not (thread-running? owner)))))

;; Takes a takeable lock h for the current thread, which does not wait.
;; -> as kill-safe-lock-try-acquire!, but #f when the box has changed
(define (take! b h payload)
  (take-with! b h payload #f (hold-front h) (hold-back h) '()))

;; ... w: the current thread's waiter, or #f; front, back: the queue it
;; leaves; gone: the waiters it takes out. A waiter that was called and has
;; not looked yet stays called: it looks again and finds the lock held.
(define (take-with! b h payload w front back gone)
  (define pending
    (if (and (hold-owner h) (not (hold-grant h)))
        (cons (hold-payload h) (hold-pending h))
        (hold-pending h)))
  ;; what waits for the end of h looks again and finds the lock held, and so
  ;; does a suspended thread that loses the lock here
  (cond
    [(swap! b h (hold (current-thread) payload #f #f pending front back
                      (if (eq? (hold-called h) w) #f (hold-called h)))
            (if (hold-done h) (list (hold-done h)) '())
            (if (hold-grant h) (cons (hold-grant h) gone) gone))
     (memory-order-acquire)
     (pending->result pending)]
    [else #f]))

;; Replaces h by h*, then posts the semaphores and wakes the waiters. With
;; something to wake, all of it is one atomic region: a thread killed after
;; the replacement would leave the others asleep. -> whether h was replaced
(define (swap! b h h* semas waiters)
  (cond
    [(and (null? semas) (null? waiters)) (box-cas! b h h*)]
    [else
     (start-atomic)
     (define ok? (box-cas! b h h*))
     (when ok?
       (for ([s (in-list semas)]) (semaphore-post s))
       (for ([w (in-list waiters)]) (semaphore-post (waiter-wake w))))
     (end-atomic)
     ok?]))

;; -> #f (held by a live thread), #t (acquired), or a taken-over (acquired,
;; and payloads of dead holders are pending; see kill-safe-lock-handled!)
(define (kill-safe-lock-try-acquire! l [payload #f])
  (define b (kill-safe-lock-b l))
  (define me (current-thread))
  (let loop ()
    (define h (unbox b))
    (cond
      [(eq? (hold-owner h) me)
       (raise-arguments-error 'kill-safe-lock-acquire! "the current thread already holds the lock")]
      [(takeable? h) (or (take! b h payload) (loop))]
      [else #f])))

;; Waits until the lock is acquired. The wait is not breakable. A caller
;; that releases in a dynamic-wind post thunk must disable breaks around
;; this call and the entry to that dynamic-wind (call-with-kill-safe-lock
;; does).
;; -> #t or a taken-over, as kill-safe-lock-try-acquire!
(define (kill-safe-lock-acquire! l [payload #f])
  (or (kill-safe-lock-try-acquire! l payload)
      (parameterize-break #f
        (wait-for-lock (kill-safe-lock-b l) (waiter (current-thread) payload (make-semaphore 0) (now))))))

(define (wait-for-lock b w)
  (define me (waiter-thread w))
  (let loop ()
    (define h (unbox b))
    (cond
      [(eq? (hold-owner h) me)
       ;; handed over: from here on the lock is used
       (cond
         [(box-cas! b h (hold me (hold-payload h) #f (hold-done h) (hold-pending h) (hold-front h) (hold-back h) (hold-called h)))
          (memory-order-acquire)
          (pending->result (hold-pending h))]
         [else (loop)])]
      [else
       (define queued? (or (memq w (hold-back h)) (memq w (hold-front h))))
       ;; the nearest waiter ahead that can run, and those before it, which
       ;; cannot and are taken out. The suspend evt is made before the look at
       ;; the thread, so a suspension after the look is not missed.
       (define-values (ahead ahead-suspended gone)
         (let find ([ws (waiters-ahead h w)] [gone '()])
           (cond
             [(null? ws) (values #f #f gone)]
             [else
              (define t (waiter-thread (car ws)))
              (define s (thread-suspend-evt t))
              (if (thread-running? t)
                  (values t s gone)
                  (find (cdr ws) (cons (car ws) gone)))])))
       (define (without ws . more)
         (if (and (null? gone) (null? more))
             ws
             (for/list ([x (in-list ws)] #:unless (or (memq x gone) (memq x more))) x)))
       (cond
         [(and (not ahead) (takeable? h))
          (or (take-with! b h (waiter-payload w) w (without (hold-front h) w) (without (hold-back h) w) gone)
              (loop))]
         [else
          ;; no longer called: the next release wakes this waiter again
          (define called (if (eq? (hold-called h) w) #f (hold-called h)))
          (define h*
            (if (and queued? (null? gone) (eq? called (hold-called h)))
                h
                (hold (hold-owner h) (hold-payload h) (hold-grant h) (hold-done h) (hold-pending h)
                      (without (hold-front h))
                      (if queued? (without (hold-back h)) (cons w (without (hold-back h))))
                      called)))
          (when (or (eq? h* h) (swap! b h h* '() gone))
            (define owner (hold-owner h))
            (cond
              [ahead (sync (waiter-wake w) (thread-dead-evt ahead) ahead-suspended)]
              [(hold-grant h)     ; the holder can still lose the lock by being suspended
               (define suspended (thread-suspend-evt owner))
               (when (thread-running? owner)
                 (sync (waiter-wake w) (thread-dead-evt owner) suspended))]
              [else (sync (waiter-wake w) (thread-dead-evt owner))]))
          (loop)])])))

;; the waiters ahead of w (all of them, when w is not queued), nearest first
(define (waiters-ahead h w)
  (define back (hold-back h))
  (define front (hold-front h))
  (cond
    [(memq w front) => (lambda (l)
                         (let loop ([f front] [acc '()]) (if (eq? f l) acc (loop (cdr f) (cons (car f) acc)))))]
    [else
     (define newer (memq w back))
     (define in-back (if newer (cdr newer) back))
     (if (and (pair? in-back) (thread-running? (waiter-thread (car in-back))))
         in-back                       ; the rest is not looked at
         (append in-back (reverse front)))]))

;; The current holder dealt with the pending payloads of dead holders.
(define (kill-safe-lock-handled! l)
  (define b (kill-safe-lock-b l))
  (let loop ()
    (define h (unbox b))
    (check-held 'kill-safe-lock-handled! h)
    (unless (box-cas! b h (hold (hold-owner h) (hold-payload h) #f (hold-done h) '() (hold-front h) (hold-back h) (hold-called h)))
      (loop))))

;; An evt ready when the lock may be acquirable: it was free when the evt
;; was made, or the hold seen then ended (released, or the holder died).
;; Its result is unspecified; try to acquire again after it. A thread that
;; waits this way has no place among those that wait in
;; kill-safe-lock-acquire!: a release hands the lock over only to them. When
;; it does not hand over, the thread that releases the lock lets other
;; threads run once, so one that takes the lock again at once does not shut
;; out those that try.
(define (kill-safe-lock-free-evt l)
  (define b (kill-safe-lock-b l))
  (let loop ()
    (define h (unbox b))
    (define owner (hold-owner h))
    (cond
      [(takeable? h) always-evt]
      [(hold-done h)
       => (lambda (s) (choice-evt (semaphore-peek-evt s) (thread-dead-evt owner)))]
      [else
       (define s (make-semaphore 0))
       (if (box-cas! b h (hold owner (hold-payload h) (hold-grant h) s (hold-pending h) (hold-front h) (hold-back h) (hold-called h)))
           (choice-evt (semaphore-peek-evt s) (thread-dead-evt owner))
           (loop))])))

;; Releases a lock the current thread holds: the oldest waiter that can run
;; holds it then, or, when it has not waited long enough yet, is woken to
;; take it (see the top of the file). Pending payloads not dealt with stay
;; for the next holder.
(define (kill-safe-lock-release! l)
  (define b (kill-safe-lock-b l))
  (memory-order-release)
  (let loop ()
    (define h (unbox b))
    (check-held 'kill-safe-lock-release! h)
    (define pending (hold-pending h))
    (define done (hold-done h))
    ;; passed: waiters that cannot run now; they are woken to look again when
    ;; they are resumed
    (define-values (next front back passed)
      (let find ([front (hold-front h)] [back (hold-back h)] [passed '()])
        (cond
          [(pair? front)
           (if (thread-running? (waiter-thread (car front)))
               (values (car front) (cdr front) back passed)
               (find (cdr front) back (cons (car front) passed)))]
          [(pair? back) (find (reverse back) '() passed)]
          [else (values #f '() '() passed)])))
    (define hand-over?
      (and next
           (let ([ms (kill-safe-lock-hand-over-ms l)])
             (or (zero? ms) (>= (- (now) (waiter-since next)) ms)))))
    (define h*
      (cond
        [hand-over? (hold (waiter-thread next) (waiter-payload next) next #f pending front back #f)]
        [next (hold #f #f #f #f pending (cons next front) back next)]
        [(null? pending) FREE]
        [else (hold #f #f #f #f pending '() '() #f)]))
    (define wake
      (if (and next (or hand-over? (not (eq? (hold-called h) next))))
          (cons next passed)
          passed))
    (cond
      [(swap! b h h* (if done (list done) '()) wake)
       ;; let those that wait with kill-safe-lock-free-evt look at the free
       ;; lock before this thread takes it again
       ;; (not in atomic mode, where a thread cannot yield)
       (when (and done (not hand-over?) (not (in-atomic-mode?))) (sleep 0))]
      [else (loop)])))

(define (check-held who h)
  (unless (eq? (hold-owner h) (current-thread))
    (raise-arguments-error who "the current thread does not hold the lock")))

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
