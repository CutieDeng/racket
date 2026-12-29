#lang racket/base
(require '#%unsafe
         '#%flfxnum
         '#%extfl
         "../private/kw.rkt"
         (for-syntax racket/base))

;; Like `(provide (except-out (all-from-out '#%unsafe) name ...) spec ...)`,
;; but also leaves out each `internal` name that '#%unsafe provides on
;; this VM: the core data-structure operations there are for
;; `racket/private` libraries, and not every VM has all of them.
(define-syntax (provide-unsafe stx)
  (syntax-case stx ()
    [(_ (internal ...) (name ...) spec ...)
     (with-syntax ([(present ...)
                    (for/list ([id (in-list (syntax->list #'(internal ...)))]
                               #:when (identifier-binding id))
                      id)])
       #'(provide (except-out (all-from-out '#%unsafe) present ... name ...)
                  spec ...))]))

(provide-unsafe (core-unsafe-pvector-length
                 core-unsafe-pvector-ref
                 core-unsafe-pvector-view-left
                 core-unsafe-pvector-view-right
                 core-unsafe-pvector-first
                 core-unsafe-pvector-last
                 core-unsafe-pvector-for-each
                 core-unsafe-pvector-fold-left
                 core-fresh-vector->pvector
                 core-immutable-vector->pvector
                 core-pvector-literal-emit!
                 core-pvector-install-struct-property!
                 core-intmap-install-struct-property!
                 core-sek-install-struct-property!
                 core-mutable-sek-install-struct-property!
                 core-swisstable-install-struct-property!)
                (unsafe-undefined
                     check-not-unsafe-undefined
                     check-not-unsafe-undefined/assign
                     prop:chaperone-unsafe-undefined
                     chaperone-struct-unsafe-undefined
                     unsafe-chaperone-procedure
                     unsafe-impersonate-procedure
                     unsafe-impersonate-hash
                     unsafe-start-atomic unsafe-end-atomic
                     unsafe-start-breakable-atomic unsafe-end-breakable-atomic
                     unsafe-in-atomic?
                     unsafe-start-uninterruptible unsafe-end-uninterruptible
                     unsafe-make-uninterruptible-lock
                     unsafe-uninterruptible-lock-acquire unsafe-uninterruptible-lock-release
                     unsafe-uninterruptible-custodian-lock-acquire
                     unsafe-uninterruptible-custodian-lock-release
                     unsafe-poller
                     unsafe-poll-ctx-fd-wakeup
                     unsafe-poll-ctx-eventmask-wakeup
                     unsafe-poll-ctx-milliseconds-wakeup
                     unsafe-signal-received unsafe-set-sleep-in-thread!
                     unsafe-file-descriptor->port
                     unsafe-port->file-descriptor
                     unsafe-file-descriptor->semaphore
                     unsafe-socket->port
                     unsafe-port->socket
                     unsafe-socket->semaphore
                     unsafe-thread-at-root
                     unsafe-make-custodian-at-root
                     unsafe-custodian-register
                     unsafe-custodian-unregister
                     unsafe-add-post-custodian-shutdown
                     unsafe-register-process-global
                     unsafe-get-place-table
                     unsafe-make-security-guard-at-root
                     unsafe-set-on-atomic-timeout!
                     unsafe-abort-current-continuation/no-wind
                     unsafe-call-with-composable-continuation/no-wind
                     unsafe-root-continuation-prompt-tag
                     unsafe-add-global-finalizer
                     unsafe-os-thread-enabled?
                     unsafe-call-in-os-thread
                     unsafe-make-os-semaphore
                     unsafe-os-semaphore-post
                     unsafe-os-semaphore-wait
                     unsafe-add-collect-callbacks
                     unsafe-remove-collect-callbacks
                     unsafe-make-place-local
                     unsafe-place-local-ref
                     unsafe-place-local-set!
                     unsafe-make-struct-type-property/guard-calls-no-arguments)
         (rename-out [new:unsafe-impersonate-procedure unsafe-impersonate-procedure]
                     [new:unsafe-chaperone-procedure unsafe-chaperone-procedure])
         (prefix-out unsafe-
                     (combine-out flsin flcos fltan
                                  flasin flacos flatan
                                  fltruncate flround flfloor flceiling
                                  flexp fllog flexpt

                                  extflsin extflcos extfltan
                                  extflasin extflacos extflatan
                                  extfltruncate extflround extflfloor extflceiling
                                  extflexp extfllog extflexpt)))
