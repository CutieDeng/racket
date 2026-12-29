#lang racket/base
(require "../common/check.rkt"
         "../path/path.rkt"
         "../path/split.rkt"
         "../format/main.rkt"
         "../file/host.rkt"
         "../file/error.rkt"
         "../file/main.rkt"
         "../host/rktio.rkt"
         "../host/thread.rkt"
         "../host/pthread.rkt"
         "../host/place-local.rkt"
         "../sandman/main.rkt"
         "../sandman/ltps.rkt"
         "../error/message.rkt")

(provide filesystem-change-evt?
         filesystem-change-evt
         filesystem-change-evt-cancel         
         filesystem-change-evt-ready?)

(module+ init
  (provide rktio-filesyste-change-evt-init!))

;; An rktio filesystem-change handle can use `shared-ltps`, which is
;; protected by rktio-sleep-relevant mode, so creating, polling, or
;; forgetting a handle needs both modes
(define-syntax-rule (rktio-sleep-relevantly e ...)
  (rktioly
   (start-rktio-sleep-relevant)
   (begin0
     (let () e ...)
     (end-rktio-sleep-relevant))))

;; fields are changed only in rktio plus rktio-sleep-relevant mode, so
;; either mode is enough to read them
(struct fs-change-evt ([rfc #:mutable]
                       [cust-ref #:mutable])
  #:reflection-name 'filesystem-change-evt
  #:property prop:evt (poller
                       ;; in atomic mode
                       (lambda (fc ctx)
                         (cond
                           [(fs-change-ready? fc) (values (list fc) #f)]
                           [else
                            (sandman-poll-ctx-add-poll-set-adder!
                             ctx
                             ;; atomic and in rktio-sleep-relevant (not rktio), must not start nested rktio
                             (lambda (ps)
                               ;; a parallel thread may have closed `fc` meanwhile
                               (define rfc (fs-change-evt-rfc fc))
                               (if rfc
                                   (rktio_poll_add_fs_change rktio rfc ps)
                                   (rktio_poll_set_add_nosleep rktio ps))))
                            (values #f fc)]))))

;; Whether checking a handle polls `shared-ltps`
(define check-polls-ltps?
  (not (eqv? 0 (bitwise-and (rktio_fs_change_properties rktio) RKTIO_FS_CHANGE_NEED_LTPS))))

;; *not* in rktio mode or rktio-sleep-relevant mode; in atomic mode if
;; `check-polls-ltps?`, because a poll of `shared-ltps` takes long enough
;; that a parallel thread that repeats it could keep the scheduler from
;; getting the locks
(define (fs-change-ready? fc)
  (rktio-sleep-relevantly
   (define rfc (fs-change-evt-rfc fc))
   (cond
     [(not rfc) #t]
     [else
      (define r (rktio_poll_fs_change_ready rktio rfc))
      ;; other handles in `shared-ltps` may have been signaled
      (fd-semaphore-signal-pending!)
      (eqv? r RKTIO_POLL_READY)])))

(define (filesystem-change-evt? v)
  (fs-change-evt? v))

(define/who (filesystem-change-evt p [fail #f])
  (check who path-string? p)
  (check who (procedure-arity-includes/c 0) #:or-false fail)
  (define fn (->host p who '(exists)))
  (start-atomic)
  (poll-filesystem-change-finalizations)
  (define file-rfc (rktio-sleep-relevantly
                    (rktio_fs_change rktio fn shared-ltps)))
  (define rfc
    (cond
      [(rktio-error? file-rfc)
       (cond
         [(rktioly
           (and (zero? (bitwise-and (rktio_fs_change_properties rktio) RKTIO_FS_CHANGE_FILE_LEVEL))
                (rktio_file_exists rktio fn)))
          ;; try directory containing the file; leave atomic mode, since
          ;; `->host` calls the current security guard
          (end-atomic)
          (define-values (base name dir) (split-path (host-> fn)))
          (define base-fn (->host base who '(exists)))
          (start-atomic)
          (rktio-sleep-relevantly
           (rktio_fs_change rktio base-fn shared-ltps))]
         [else
          file-rfc])]
      [else file-rfc]))
  (cond
    [(rktio-error? rfc)
     (end-atomic)
     (cond
       [fail (fail)]
       [(racket-error? rfc RKTIO_ERROR_UNSUPPORTED)
        (raise (exn:fail:unsupported
                (error-message->string 'filesystem-change-evt "unsupported")
                (current-continuation-marks)))]
       [else
        (raise-filesystem-error who rfc (format "error generating event\n  path: ~a"
                                                (host-> fn)))])]
    [else
     (define fc (fs-change-evt rfc #f))
     (define cust-ref (unsafe-custodian-register (current-custodian)
                                                 fc
                                                 ;; in atomic mode
                                                 (lambda (fc) (close-fc fc))
                                                 #f
                                                 #t))
     (set-fs-change-evt-cust-ref! fc cust-ref)     
     (unless filesystem-change-evt-will-executor
       (set! filesystem-change-evt-will-executor (make-will-executor)))
     (will-register filesystem-change-evt-will-executor fc (lambda (fc) (close-fc fc)))
     (end-atomic)
     fc]))

(define/who (filesystem-change-evt-cancel fc)
  (check who filesystem-change-evt? fc)
  (atomically
   (close-fc fc)))

(define/who (filesystem-change-evt-ready? fc)
  (check who filesystem-change-evt? fc)
  (if check-polls-ltps?
      (atomically (fs-change-ready? fc))
      (fs-change-ready? fc)))

;; in atomic mode, *not* in rktio mode or rktio-sleep-relevant mode
(define (close-fc fc)
  (rktio-sleep-relevantly
   (define rfc (fs-change-evt-rfc fc))
   (when rfc
     (unsafe-custodian-unregister fc (fs-change-evt-cust-ref fc))
     (set-fs-change-evt-cust-ref! fc #f)
     (set-fs-change-evt-rfc! fc #f)
     (rktio_fs_change_forget rktio rfc))))

(define-place-local filesystem-change-evt-will-executor #f)

(define (poll-filesystem-change-finalizations)
  (when (and filesystem-change-evt-will-executor
             (will-try-execute filesystem-change-evt-will-executor))
    (poll-filesystem-change-finalizations)))

(void (set-fs-change-properties!
       (let ([props (rktio_fs_change_properties rktio)])
         (define (set? a b) (not (eqv? 0 (bitwise-and a b))))
         (cond
           [(and (set? props RKTIO_FS_CHANGE_NEED_LTPS)
                 (eq? shared-ltps rktio_NULL))
            '#(#f #f #f #f)]
           [else
            (vector (and (set? props RKTIO_FS_CHANGE_SUPPORTED)
                         'supported)
                    (and (set? props RKTIO_FS_CHANGE_SCALABLE)
                         'scalable)
                    (and (set? props RKTIO_FS_CHANGE_LOW_LATENCY)
                         'low-latency)
                    (and (set? props RKTIO_FS_CHANGE_FILE_LEVEL)
                         'file-level))]))))

(define (rktio-filesyste-change-evt-init!)
  (set! filesystem-change-evt-will-executor #f))
