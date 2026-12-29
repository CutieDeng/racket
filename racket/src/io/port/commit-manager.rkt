#lang racket/base
(require "../host/thread.rkt")

;; A commit manager orchestrates attempts to commit peeked
;; bytes in potentially many threads

(provide make-commit-manager
         commit-manager-pause         
         commit-manager-wait
         poll-commit-evt)

(struct commit-manager (pause-channel commit-channel thread)
  #:authentic)

;; The manager keeps a request only while the requesting thread runs;
;; it answers by setting `result` and posting `done`, and it never
;; waits for the requesting thread
(struct commit-request (ext-evt progress-evt abandon-evt finish done thread
                                [result #:mutable])
  #:authentic)

;; in atomic mode
(define (answer! req v)
  (set-commit-request-result! req v)
  (semaphore-post (commit-request-done req)))

;; The manager thread serves every thread that uses the port, so it must
;; not end with the custodian of the thread that needed it first. It never
;; runs a user's procedure, and it holds nothing for a thread that is
;; suspended, so it can be garbage collected with the port.
(define (make-commit-manager)
  (define pause-ch (make-channel))
  (define commit-ch (make-channel))
  (commit-manager
   pause-ch
   commit-ch
   (unsafe-thread-at-root
    (lambda ()
      (let loop ([reqs '()])
        ;; Poll abandon evts:
        (define live-reqs (poll-commit-liveness reqs))
        (define-values (req-peek-evts remain-reqs)
          (for/fold ([req-peek-evts null] [reqs null]) ([req (in-list live-reqs)])
            ;; need to atomically succeed synchronizing and calling finish,
            ;; or gether a peek-style event that will tell us when it's worth
            ;; trying again
            (atomically
             (cond
               [(sync/timeout 0 (commit-request-progress-evt req))
                ;; commit fails due to progress
                (answer! req #f)
                (values req-peek-evts reqs)]
               [(not (thread-running? (commit-request-thread req)))
                ;; a suspended thread should not complete a commit;
                ;; it sends the request again when it resumes
                (answer! req 'retry)
                (values req-peek-evts reqs)]
               [else
                (define results-or-peeking-evt (poll-commit-evt (commit-request-ext-evt req)))
                (cond
                  [(list? results-or-peeking-evt)
                   ;; success, so call finishing function while
                   ;; still in atomic mode; note that this may
                   ;; cause some other requests to see progress
                   ((commit-request-finish req))
                   (answer! req #t)
                   (values req-peek-evts reqs)]
                  [else
                   ;; wake up and try again when the peeking evt is ready,
                   ;; or when the committing thread is suspended
                   (values (list* results-or-peeking-evt
                                  (thread-suspend-evt (commit-request-thread req))
                                  req-peek-evts)
                           (cons req reqs))])]))))
        (apply
         sync
         (handle-evt pause-ch
                     (lambda (evt)
                       ;; The port's state can change in other
                       ;; threads only while the manager thread is
                       ;; right here, before the `sync` completes:
                       (sync evt)
                       (loop remain-reqs)))
         (handle-evt commit-ch
                     (lambda (req)
                       (loop (cons req remain-reqs))))
         (append
          (for/list ([req-peek-evt (in-list req-peek-evts)])
            (handle-evt req-peek-evt
                        (lambda (v)
                          ;; loop to poll requests, since the corresponding
                          ;; request may now succeed
                          (loop remain-reqs))))
          ;; progress is normally made after `commit-manager-pause`,
          ;; but not when the port is closed; an abandoned request must
          ;; not keep this thread waiting, because that would retain the
          ;; port as long as the request's event is reachable
          (for/list ([req (in-list remain-reqs)])
            (handle-evt (choice-evt (list (commit-request-progress-evt req)
                                          (commit-request-abandon-evt req)))
                        (lambda (v)
                          (loop remain-reqs)))))))))))

;; in atomic mode
;; Returns a list if `evt` is ready, and `evt` is chosen in that case;
;; otherwise, returns an event that is ready when it's worth trying again.
;; The argument is constrained by `sync-atomic-poll-evt?`, and it is not
;; an impersonator, so no user's procedure is called. The list holds a
;; result of a channel, which can be #f.
(define (poll-commit-evt evt)
  (cond
    [(semaphore? evt)
     (if (sync/timeout 0 evt)
         null
         (semaphore-peek-evt evt))]
    [(channel? evt)
     (channel-get-poll-or-semaphore evt)]
    [(channel-put-evt? evt)
     (channel-put-poll-or-semaphore evt)]
    [else
     ;; anything else can be polled or `sync`ed multiple times
     (if (sync/timeout 0 evt)
         null
         evt)]))

(define (poll-commit-liveness reqs)
  (for/list ([req (in-list reqs)]
             #:unless (sync/timeout 0 (commit-request-abandon-evt req)))
    req))

;; in atomic mode; can leave it and return
;;  After this function returns, the committing thread
;;  is definitely not trying to sync to complete
;;  a commit, but it can resume as soon as we go back
;;  out of atomic mode
(define (commit-manager-pause mgr)
  (define lock (make-semaphore))
  (define suspend-evt #f)
  (dynamic-wind
   void
   (lambda ()
     (non-atomically
      (set! suspend-evt (thread-suspend-evt (current-thread)))
      ;; resume the manager thread, just in case:
      (thread-resume (commit-manager-thread mgr) (current-thread))
      ;; ask the manager to pause; syncing on the channel means that
      ;; it has stopped trying a commit sync; we let the manager
      ;; thread resume by posting to the lock --- but beware that
      ;; *this* thread might get suspended or killed
      (sync
       (channel-put-evt (commit-manager-pause-channel mgr)
                        (choice-evt (list lock
                                          suspend-evt
                                          (thread-dead-evt (current-thread))))))))
   (lambda ()
     ;; Either back in atomic mode or escaping, so it's ok for the
     ;; waiting thread to try again when it eventually gets to run
     (semaphore-post lock)))
  ;; If this thread was suspended during `pause-waiting-commit`, we
  ;; may have let the committing thread go, so try again
  (when (and suspend-evt (sync/timeout 0 suspend-evt))
    (commit-manager-pause mgr)))

;; in atomic mode; can leave it and return
(define (commit-manager-wait mgr progress-evt ext-evt finish)
  (define abandon-evt (make-semaphore))
  (dynamic-wind
   void
   (lambda ()
     (non-atomically
      (let retry ()
        (define req (commit-request ext-evt
                                    progress-evt
                                    ;; stays ready, so it can be checked again
                                    ;; after it wakes the manager
                                    (choice-evt (list (semaphore-peek-evt abandon-evt)
                                                      (thread-dead-evt (current-thread))))
                                    finish
                                    (make-semaphore)
                                    (current-thread)
                                    #f))
        (sync (channel-put-evt (commit-manager-commit-channel mgr) req))
        (sync (commit-request-done req))
        (define result (commit-request-result req))
        (if (eq? result 'retry)
            (retry)
            result))))
   (lambda ()
     (semaphore-post abandon-evt))))
