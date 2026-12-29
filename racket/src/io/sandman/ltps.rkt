#lang racket/base
(require "../host/rktio.rkt"
         "../host/thread.rkt"
         "../host/pthread.rkt"
         "../host/place-local.rkt")

(provide shared-ltps
         shared-ltps-place-init!

         fd-semaphore-update!
         fd-semaphore-update!*
         fd-semaphore-poll-ready?
         fd-semaphore-signal-pending?
         fd-semaphore-signal-pending!

         fd-waiter-update!
         fd-waiter-sema
         fd-waiter-signaled?)

(define (make-ltps)
  (define ltps (rktio_ltps_open rktio))
  (unless (rktio-error? ltps)
    (unsafe-custodian-register (current-custodian)
                               ltps
                               ;; in atomic mode
                               (lambda (ltps)
                                 ;; a parallel thread can be using `shared-ltps`
                                 ;; in rktio-sleep-relevant mode, such as to close
                                 ;; a port
                                 (start-rktio)
                                 (start-rktio-sleep-relevant)
                                 (shared-ltps-reset!)
                                 (rktio_ltps_remove_all rktio ltps)
                                 (rktio_ltps_close rktio ltps)
                                 (end-rktio-sleep-relevant)
                                 (end-rktio))
                               #f
                               #f))
  (if (rktio-error? ltps)
      rktio_NULL
      ltps))

(define-place-local shared-ltps (make-ltps))

(define (shared-ltps-place-init!)
  (set! shared-ltps (make-ltps)))

(define (shared-ltps-reset!)
  (set! shared-ltps rktio_NULL))

;; Whether a handle may have been signaled by a 'remove or by a poll of
;; `shared-ltps` since the last `fd-semaphore-poll-ready?`; set and
;; checked in rktio-sleep-relevant mode, so a scheduler that is about to
;; sleep doesn't miss a signal that a parallel thread triggered
(define-place-local signal-pending? #f)

(define (fd-semaphore-signal-pending?)
  signal-pending?)

;; in rktio-sleep-relevant mode; needed after any rktio function that
;; polls `shared-ltps`, other than in `fd-semaphore-poll-ready?`
(define (fd-semaphore-signal-pending!)
  (set! signal-pending? #t))

;; ----------------------------------------

;; The data of a handle. The `signaled?` field is set just before `sema`
;; is posted, so a thread can check without a lock whether the OS-level
;; table still has to signal the handle; a #f may be out of date.
(struct fd-waiter (sema [signaled? #:mutable])
  #:authentic)

;; The 'read-kept mode is like 'read, but the fd stays registered with
;; the OS until a 'remove. It can be used only for a socket whose close
;; is always preceded by 'remove, and only by a thread that holds the
;; lock that also covers reads from the fd.

;; *not* in in rktio-sleep-relevant mode
(define (fd-semaphore-update! fd mode)
  (define w (fd-waiter-update! fd mode))
  (and w (fd-waiter-sema w)))

;; *not* in in rktio-sleep-relevant mode; like `fd-semaphore-update!`,
;; but returns an `fd-waiter`
(define (fd-waiter-update! fd mode)
  (start-rktio-sleep-relevant)
  (define w (fd-waiter-update!* fd mode))
  (end-rktio-sleep-relevant)
  w)

;; in rktio-sleep-relevant mode (not necesarily rktio mode)
(define (fd-semaphore-update!* fd mode)
  (define w (fd-waiter-update!* fd mode))
  (and w (fd-waiter-sema w)))

;; in rktio-sleep-relevant mode (not necesarily rktio mode)
(define (fd-waiter-update!* fd mode)
  (cond
    [(eq? shared-ltps rktio_NULL) #f]
    [else
     (define h (rktio_ltps_add rktio shared-ltps fd (case mode
                                                      [(read) RKTIO_LTPS_CREATE_READ]
                                                      [(read-kept) RKTIO_LTPS_CREATE_READ_KEPT]
                                                      [(write) RKTIO_LTPS_CREATE_WRITE]
                                                      [(check-read) RKTIO_LTPS_CHECK_READ]
                                                      [(check-write) RKTIO_LTPS_CHECK_WRITE]
                                                      [else RKTIO_LTPS_REMOVE])))
     (when (eq? mode 'remove)
       (set! signal-pending? #t))
     (cond
       [(rktio-error? h)
        ;; We could log failures that are not RKTIO_ERROR_LTPS_REMOVED or RKTIO_ERROR_LTPS_NOT_FOUND
        #f]
       [else
        (define ib (rktio_ltps_handle_get_data rktio h))
        (cond
          [(not (eq? ib rktio_NULL))
           (immobile-cell-ref (address->immobile-cell ib))]
          [else
           (define w (fd-waiter (make-semaphore) #f))
           (define ib (malloc-immobile-cell w))
           (rktio_ltps_handle_set_data rktio h (immobile-cell->address ib))
           w])])]))

;; in atomic mode, *not* rktio mode or rktio-sleep-relevant mode
(define (fd-semaphore-poll-ready?)
  (cond
    [(eq? shared-ltps rktio_NULL) #f]
    [else
     (start-rktio)
     (start-rktio-sleep-relevant)
     (rktio_ltps_poll rktio shared-ltps)
     (set! signal-pending? #f)
     (let loop ([did? #f])
       (define h (rktio_ltps_get_signaled_handle rktio shared-ltps))
       (cond
         [(rktio-error? h)
          ;; Could log an error if it isn't RKTIO_ERROR_LTPS_NOT_FOUND
          (end-rktio-sleep-relevant)
          (end-rktio)
          did?]
         [else
          (define ib (address->immobile-cell (rktio_ltps_handle_get_data rktio h)))
          (define w (immobile-cell-ref ib))
          (set-fd-waiter-signaled?! w #t)
          (semaphore-post-all (fd-waiter-sema w))
          (free-immobile-cell ib)
          (rktio_free h)
          (loop #t)]))]))
