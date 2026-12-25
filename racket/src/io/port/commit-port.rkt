#lang racket/base
(require racket/fixnum
         "../common/class.rkt"
         "port.rkt"
         "input-port.rkt"
         "lock.rkt"
         "commit-manager.rkt")

(provide commit-input-port
         commit-input-port?)

(class commit-input-port #:extends core-input-port
  #:field
  [progress-sema #f]
  [pending-progress-evt #f] ; the event for `progress-sema`, #f if there's no `progress-sema`
  [commit-manager #f]

  #:static
  ;; with lock held, and in atomic mode if a progress-evt
  ;; was created for the port
  [progress!
   (lambda ()
     (when progress-sema
       (semaphore-post progress-sema)
       (set! progress-sema #f)
       (set! pending-progress-evt #f)
       (send commit-input-port this no-more-atomic-for-progress)))]

  ;; with lock held
  ;; Checks whether `evt`, which must be a result of `get-progress-evt`
  ;; for this port, is ready. Unlike a `sync`, this check doesn't need
  ;; atomic mode, which the lock no longer requires after progress.
  [progress-made?
   (lambda (evt)
     (not (eq? evt pending-progress-evt)))]

  #:public
  ;; with lock held
  [no-more-atomic-for-progress
   (lambda ()
     (unless closed-sema
       (port-lock-require-atomic! this #f)))]

  #:static
  ;; with lock held [can leave locked mode temporarily].
  ;; There's a commit manager only if there has been a progress-evt
  ;; for the port, but atomic mode may no longer be required.
  ;; After this function returns, complete any commit-changing work
  ;; before leaving atomic mode again.
  [pause-waiting-commit
   (lambda ()
     ;; `commit-manager` can change when the lock is released
     (define mgr commit-manager)
     (when mgr
       (merely-atomically
        this
        (commit-manager-pause mgr))))]

  ;; with lock held
  ;; A progress event that was created after the port was closed is
  ;; never ready, so it doesn't make a commit fail. Bytes that were
  ;; peeked before the close must not be committed.
  [commit-to-closed?
   (lambda (amt)
     (and (core-port-closed? this)
          (not (eqv? 0 amt))))]

  ;; with lock held [can leave locked mode temporarily].
  ;; Atomic mode is required if `progress-evt` is not ready, but
  ;; it may be ready already. Other threads may use the port before
  ;; `merely-atomically` starts its body, so check the events there.
  [wait-commit
   (lambda (progress-evt ext-evt finish)
     (merely-atomically
      this
      (cond
        [(sync/timeout 0 progress-evt) #f]
        [(and (not commit-manager)
              ;; Try shortcut:
              (list? (poll-commit-evt ext-evt)))
         (finish)
         #t]
        [else
         ;; General case to support blocking and potentially multiple
         ;; committing threads:
         (define mgr (or commit-manager (make-commit-manager)))
         (set! commit-manager mgr)
         (commit-manager-wait mgr progress-evt ext-evt finish)])))]

  ;; with lock held
  [make-progress-evt
   (lambda ()
     (unless progress-sema
       (set! progress-sema (make-semaphore))
       (set! pending-progress-evt (semaphore-peek-evt progress-sema))
       (port-lock-require-atomic! this #t))
     pending-progress-evt)])
