(export (rename (|#%thread-instance| |#%thread-instance|)
                (create-alarm-evt alarm-evt)
                (the-always-evt always-evt)
                (1/break-enabled break-enabled)
                (1/break-enabled-key break-enabled-key)
                (1/break-thread break-thread)
                (call-in-main-thread call-in-main-thread)
                (1/call-in-nested-thread call-in-nested-thread)
                (1/call-with-memory-region call-with-memory-region)
                (1/call-with-semaphore call-with-semaphore)
                (1/call-with-semaphore/enable-break
                 call-with-semaphore/enable-break)
                (channel-get channel-get)
                (channel-put channel-put)
                (1/channel-put-evt channel-put-evt)
                (1/channel-put-evt? channel-put-evt?)
                (1/channel? channel?)
                (1/chaperone-channel chaperone-channel)
                (1/chaperone-evt chaperone-evt)
                (1/check-for-break check-for-break)
                (1/choice-evt choice-evt)
                (1/continuation-marks continuation-marks)
                (1/current-custodian current-custodian)
                (1/current-evt-pseudo-random-generator
                 current-evt-pseudo-random-generator)
                (current-future$1 current-future)
                (current-future-prompt current-future-prompt)
                (1/current-plumber current-plumber)
                (1/current-process-milliseconds current-process-milliseconds)
                (1/current-thread current-thread)
                (1/current-thread-group current-thread-group)
                (1/current-thread-initial-stack-size
                 current-thread-initial-stack-size)
                (1/custodian-account-root! custodian-account-root!)
                (1/custodian-box-value custodian-box-value)
                (1/custodian-box? custodian-box?)
                (1/custodian-limit-evt custodian-limit-evt)
                (1/custodian-limit-memory custodian-limit-memory)
                (1/custodian-managed-list custodian-managed-list)
                (1/custodian-memory-accounting-available?
                 custodian-memory-accounting-available?)
                (1/custodian-memory-limits custodian-memory-limits)
                (1/custodian-require-memory custodian-require-memory)
                (1/custodian-resume-all custodian-resume-all)
                (1/custodian-set-memory-limit! custodian-set-memory-limit!)
                (1/custodian-shut-down? custodian-shut-down?)
                (1/custodian-shutdown-all custodian-shutdown-all)
                (1/custodian-shutdown-reason custodian-shutdown-reason)
                (custodian-shutdown-root-at-exit
                 custodian-shutdown-root-at-exit)
                (1/custodian-suspend-all custodian-suspend-all)
                (1/custodian-suspended? custodian-suspended?)
                (1/custodian? custodian?)
                (1/dynamic-place dynamic-place)
                (1/evt? evt?)
                (1/exit exit)
                (1/exit-handler exit-handler)
                (1/fsemaphore-count fsemaphore-count)
                (1/fsemaphore-post fsemaphore-post)
                (1/fsemaphore-try-wait? fsemaphore-try-wait?)
                (1/fsemaphore-wait fsemaphore-wait)
                (1/fsemaphore? fsemaphore?)
                (1/future future)
                (future-block future-block)
                (future-end-foreign future-end-foreign)
                (future-end-foreign-after-reset future-end-foreign-after-reset)
                (future-start-foreign future-start-foreign)
                (1/future? future?)
                (1/futures-enabled? futures-enabled?)
                (guard-evt guard-evt)
                (1/handle-evt handle-evt)
                (1/handle-evt? handle-evt?)
                (1/impersonate-channel impersonate-channel)
                (install-future-logging-procs! install-future-logging-procs!)
                (install-place-logging-procs! install-place-logging-procs!)
                (1/kill-thread kill-thread)
                (1/make-channel make-channel)
                (1/make-custodian make-custodian)
                (1/make-custodian-box make-custodian-box)
                (1/make-fsemaphore make-fsemaphore)
                (1/make-late-will-executor make-late-will-executor)
                (1/make-memory-region-custodian make-memory-region-custodian)
                (1/make-parallel-thread-pool make-parallel-thread-pool)
                (1/make-plumber make-plumber)
                (1/make-semaphore make-semaphore)
                (1/make-thread-group make-thread-group)
                (1/make-will-executor make-will-executor)
                (1/mark-future-trace-end! mark-future-trace-end!)
                (1/nack-guard-evt nack-guard-evt)
                (the-never-evt never-evt)
                (1/parallel-thread-pool-close parallel-thread-pool-close)
                (1/parallel-thread-pool? parallel-thread-pool?)
                (1/place-break place-break)
                (1/place-channel place-channel)
                (1/place-channel-get place-channel-get)
                (1/place-channel-put place-channel-put)
                (1/place-channel? place-channel?)
                (1/place-dead-evt place-dead-evt)
                (1/place-kill place-kill)
                (1/place-message-allowed? place-message-allowed?)
                (1/place-pumper-threads place-pumper-threads)
                (1/place-wait place-wait)
                (1/place? place?)
                (1/plumber-add-flush! plumber-add-flush!)
                (1/plumber-flush-all plumber-flush-all)
                (1/plumber-flush-handle-remove! plumber-flush-handle-remove!)
                (1/plumber-flush-handle? plumber-flush-handle?)
                (1/plumber? plumber?)
                (1/poll-guard-evt poll-guard-evt)
                (1/prop:evt prop:evt)
                (prop:place-message prop:place-message)
                (1/replace-evt replace-evt)
                (1/reset-future-logs-for-tracing!
                 reset-future-logs-for-tracing!)
                (scheduler-lock-break-cell scheduler-lock-break-cell)
                (scheduler-lock-region-key scheduler-lock-region-key)
                (1/semaphore-peek-evt semaphore-peek-evt)
                (1/semaphore-peek-evt? semaphore-peek-evt?)
                (1/semaphore-post semaphore-post)
                (semaphore-post-all semaphore-post-all)
                (1/semaphore-try-wait? semaphore-try-wait?)
                (1/semaphore-wait semaphore-wait)
                (1/semaphore-wait/enable-break semaphore-wait/enable-break)
                (1/semaphore? semaphore?)
                (set-make-place-ports+fds! set-make-place-ports+fds!)
                (set-processor-count! set-processor-count!)
                (set-schedule-quantum! set-schedule-quantum!)
                (1/sleep sleep)
                (1/sync sync)
                (1/sync/enable-break sync/enable-break)
                (1/sync/timeout sync/timeout)
                (1/sync/timeout/enable-break sync/timeout/enable-break)
                (get-system-idle-evt system-idle-evt)
                (make-thread thread)
                (get-thread-dead-evt thread-dead-evt)
                (thread-dead-evt? thread-dead-evt?)
                (1/thread-dead? thread-dead?)
                (1/thread-group? thread-group?)
                (1/thread-receive thread-receive)
                (1/thread-receive-evt thread-receive-evt)
                (1/thread-resume thread-resume)
                (1/thread-resume-evt thread-resume-evt)
                (1/thread-rewind-receive thread-rewind-receive)
                (1/thread-running? thread-running?)
                (1/thread-send thread-send)
                (1/thread-suspend thread-suspend)
                (1/thread-suspend-evt thread-suspend-evt)
                (1/thread-try-receive thread-try-receive)
                (1/thread-wait thread-wait)
                (1/thread/parallel thread/parallel)
                (1/thread/suspend-to-kill thread/suspend-to-kill)
                (1/thread? thread?)
                (1/touch touch)
                (1/unsafe-add-post-custodian-shutdown
                 unsafe-add-post-custodian-shutdown)
                (1/unsafe-call-in-os-thread unsafe-call-in-os-thread)
                (1/unsafe-custodian-register unsafe-custodian-register)
                (1/unsafe-custodian-unregister unsafe-custodian-unregister)
                (1/unsafe-end-atomic unsafe-end-atomic)
                (1/unsafe-end-breakable-atomic unsafe-end-breakable-atomic)
                (1/unsafe-end-uninterruptible unsafe-end-uninterruptible)
                (1/unsafe-in-atomic? unsafe-in-atomic?)
                (1/unsafe-make-custodian-at-root unsafe-make-custodian-at-root)
                (1/unsafe-make-os-semaphore unsafe-make-os-semaphore)
                (1/unsafe-make-uninterruptible-lock
                 unsafe-make-uninterruptible-lock)
                (1/unsafe-os-semaphore-post unsafe-os-semaphore-post)
                (1/unsafe-os-semaphore-wait unsafe-os-semaphore-wait)
                (1/unsafe-os-thread-enabled? unsafe-os-thread-enabled?)
                (unsafe-semaphore-post unsafe-semaphore-post)
                (unsafe-semaphore-wait unsafe-semaphore-wait)
                (unsafe-semaphore-wait/interruptible
                 unsafe-semaphore-wait/interruptible)
                (1/unsafe-set-on-atomic-timeout! unsafe-set-on-atomic-timeout!)
                (1/unsafe-start-atomic unsafe-start-atomic)
                (1/unsafe-start-breakable-atomic unsafe-start-breakable-atomic)
                (1/unsafe-start-uninterruptible unsafe-start-uninterruptible)
                (1/unsafe-thread-at-root unsafe-thread-at-root)
                (1/unsafe-uninterruptible-custodian-lock-acquire
                 unsafe-uninterruptible-custodian-lock-acquire)
                (1/unsafe-uninterruptible-custodian-lock-release
                 unsafe-uninterruptible-custodian-lock-release)
                (1/unsafe-uninterruptible-lock-acquire
                 unsafe-uninterruptible-lock-acquire)
                (1/unsafe-uninterruptible-lock-release
                 unsafe-uninterruptible-lock-release)
                (1/vector-set-performance-stats! vector-set-performance-stats!)
                (1/will-execute will-execute)
                (1/will-executor? will-executor?)
                (1/will-register will-register)
                (1/will-try-execute will-try-execute)
                (1/would-be-future would-be-future)
                (1/wrap-evt wrap-evt)))
(define hash2610 (hasheq))
(define current-parameterization
  (lambda () (continuation-mark-set-first #f parameterization-key)))
(define select-handler/no-breaks
  (lambda (e_0 bpz_0 l_0)
    (with-continuation-mark*
     authentic
     break-enabled-key
     (make-thread-cell #f)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (l_1)
           (if (null? l_1)
             (raise e_0)
             (if (|#%app| (caar l_1) e_0)
               (begin0
                 (|#%app| (cdar l_1) e_0)
                 (with-continuation-mark*
                  push-authentic
                  break-enabled-key
                  bpz_0
                  (check-for-break)))
               (loop_0 (cdr l_1))))))))
      (loop_0 l_0)))))
(define select-handler/breaks-as-is
  (lambda (e_0 bpz_0 l_0)
    (if (null? l_0)
      (raise e_0)
      (if (|#%app| (caar l_0) e_0)
        (with-continuation-mark*
         authentic
         break-enabled-key
         bpz_0
         (begin (check-for-break) (|#%app| (cdar l_0) e_0)))
        (select-handler/breaks-as-is e_0 bpz_0 (cdr l_0))))))
(define false-thread-cell (make-thread-cell #f))
(define handler-prompt-key (make-continuation-prompt-tag 'handler-prompt-tag))
(define call-handled-body
  (lambda (bpz_0 handle-proc_0 body-thunk_0)
    (with-continuation-mark*
     authentic
     break-enabled-key
     false-thread-cell
     (call-with-continuation-prompt
      (lambda (bpz_1 body-thunk_1)
        (with-continuation-mark*
         authentic
         break-enabled-key
         bpz_1
         (with-continuation-mark*
          authentic
          exception-handler-key
          (lambda (e_0) (abort-current-continuation handler-prompt-key e_0))
          (|#%app| body-thunk_1))))
      handler-prompt-key
      handle-proc_0
      bpz_0
      body-thunk_0))))
(define-values
 (prop:keyword-impersonator keyword-impersonator? keyword-impersonator-ref)
 (make-struct-type-property 'keyword-impersonator))
(define keyword-procedure-impersonator-of
  (lambda (v_0)
    (if (keyword-impersonator? v_0)
      (|#%app| (keyword-impersonator-ref v_0) v_0)
      #f)))
(define-values
 (struct:keyword-procedure
  mk-kw-proc
  keyword-procedure?
  keyword-procedure-ref
  keyword-procedure-set!)
 (let ((app_0
        (list
         (cons prop:checked-procedure #t)
         (cons prop:impersonator-of keyword-procedure-impersonator-of))))
   (make-struct-type
    'keyword-procedure
    #f
    4
    0
    #f
    app_0
    (current-inspector)
    #f
    '(0 1 2 3))))
(define keyword-procedure-required
  (make-struct-field-accessor keyword-procedure-ref 2))
(define keyword-procedure-allowed
  (make-struct-field-accessor keyword-procedure-ref 3))
(define-values
 (prop:procedure-accessor procedure-accessor? procedure-accessor-ref)
 (make-struct-type-property
  'procedure
  (lambda (v_0 info-l_0)
    (if (exact-integer? v_0)
      (make-struct-field-accessor (list-ref info-l_0 3) v_0)
      #f))))
(define-values
 (new-prop:procedure new-procedure? new-procedure-ref)
 (make-struct-type-property
  'procedure
  #f
  (list (cons prop:procedure values) (cons prop:procedure-accessor values))
  #t))
(define procedure-keywords
  (lambda (p_0)
    (if (keyword-procedure? p_0)
      (let ((app_0 (keyword-procedure-required p_0)))
        (values app_0 (keyword-procedure-allowed p_0)))
      (if (procedure? p_0)
        (if (new-procedure? p_0)
          (let ((v_0 (new-procedure-ref p_0)))
            (if (procedure? v_0)
              (procedure-keywords v_0)
              (let ((a_0 (procedure-accessor-ref p_0)))
                (if a_0
                  (procedure-keywords (|#%app| a_0 p_0))
                  (values null null)))))
          (values null null))
        (raise-argument-error*
         'procedure-keywords
         'racket/primitive
         "procedure?"
         p_0)))))
(define reverse$1
  (|#%name|
   reverse
   (lambda (l_0)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (a_0 l_1)
           (if (null? l_1)
             a_0
             (let ((app_0 (cons (car l_1) a_0))) (loop_0 app_0 (cdr l_1))))))))
      (loop_0 null l_0)))))
(define 1/raise-argument-error
  (|#%name|
   raise-argument-error
   (lambda (who_0 . args_0)
     (apply raise-argument-error* who_0 'racket/primitive args_0))))
(define 1/raise-arguments-error
  (|#%name|
   raise-arguments-error
   (lambda (who_0 . args_0)
     (apply raise-arguments-error* who_0 'racket/primitive args_0))))
(define 1/raise-range-error
  (|#%name|
   raise-range-error
   (lambda (who_0 . args_0)
     (apply raise-range-error* who_0 'racket/primitive args_0))))
(define-values
 (prop:stream stream-via-prop? stream-ref)
 (make-struct-type-property
  'stream
  (lambda (v_0 si_0)
    (begin
      (if (if (vector? v_0)
            (if (= 3 (vector-length v_0))
              (if (procedure? (vector-ref v_0 0))
                (if (procedure-arity-includes? (vector-ref v_0 0) 1)
                  (if (procedure? (vector-ref v_0 1))
                    (if (procedure-arity-includes? (vector-ref v_0 1) 1)
                      (if (procedure? (vector-ref v_0 2))
                        (procedure-arity-includes? (vector-ref v_0 2) 1)
                        #f)
                      #f)
                    #f)
                  #f)
                #f)
              #f)
            #f)
        (void)
        (1/raise-argument-error
         'guard-for-prop:stream
         (string-append
          "(vector/c (procedure-arity-includes/c 1)\n"
          "          (procedure-arity-includes/c 1)\n"
          "          (procedure-arity-includes/c 1))")
         v_0))
      (vector->immutable-vector v_0)))
  '()
  #t))
(define-values
 (prop:gen-sequence sequence-via-prop? sequence-ref)
 (make-struct-type-property
  'sequence
  (lambda (v_0 si_0)
    (begin
      (if (if (procedure? v_0) (procedure-arity-includes? v_0 1) #f)
        (void)
        (1/raise-argument-error
         'guard-for-prop:sequence
         "(procedure-arity-includes/c 1)"
         v_0))
      v_0))))
(define-values
 (struct:range make-range range? range-ref range-set!)
 (make-struct-type
  'stream
  #f
  5
  0
  #f
  (list
   (cons
    prop:stream
    (vector
     (lambda (v_0)
       (let ((cont?_0 (|#%app| range-ref v_0 2)))
         (if cont?_0 (not (|#%app| cont?_0 (|#%app| range-ref v_0 0))) #f)))
     (lambda (v_0) (|#%app| range-ref v_0 0))
     (lambda (v_0)
       (let ((app_0
              (let ((app_0 (|#%app| range-ref v_0 1)))
                (|#%app| app_0 (|#%app| range-ref v_0 0)))))
         (let ((app_1 (|#%app| range-ref v_0 1)))
           (make-range app_0 app_1 (|#%app| range-ref v_0 2) #f #f))))))
   (cons
    prop:gen-sequence
    (lambda (v_0)
      (let ((app_0 (|#%app| range-ref v_0 1)))
        (let ((app_1 (|#%app| range-ref v_0 0)))
          (values values #f app_0 app_1 (|#%app| range-ref v_0 2) #f #f))))))))
(define check-range
  (lambda (a_0 b_0 step_0) (check-range-generic 'in-range a_0 b_0 step_0)))
(define check-range-generic
  (lambda (who_0 a_0 b_0 step_0)
    (begin
      (if (real? a_0) (void) (1/raise-argument-error who_0 "real?" a_0))
      (if (real? b_0) (void) (1/raise-argument-error who_0 "real?" b_0))
      (if (real? step_0)
        (void)
        (1/raise-argument-error who_0 "real?" step_0)))))
(define-values
 (struct:list-stream
  make-list-stream
  list-stream?
  list-stream-ref
  list-stream-set!)
 (make-struct-type
  'stream
  #f
  1
  0
  #f
  (list
   (cons
    prop:stream
    (vector
     (lambda (v_0) (not (pair? (|#%app| list-stream-ref v_0 0))))
     (lambda (v_0) (car (|#%app| list-stream-ref v_0 0)))
     (lambda (v_0) (make-list-stream (cdr (|#%app| list-stream-ref v_0 0))))))
   (cons
    prop:gen-sequence
    (lambda (v_0)
      (values car cdr values (|#%app| list-stream-ref v_0 0) pair? #f #f))))))
(define check-list
  (lambda (l_0)
    (if (list? l_0) (void) (1/raise-argument-error 'in-list "list?" l_0))))
(define check-in-hash
  (lambda (ht_0)
    (if (hash? ht_0) (void) (1/raise-argument-error 'in-hash "hash?" ht_0))))
(define check-in-hash-keys
  (lambda (ht_0)
    (if (hash? ht_0)
      (void)
      (1/raise-argument-error 'in-hash-keys "hash?" ht_0))))
(define check-ranges
  (lambda (who_0 type-name_0 vec_0 start_0 stop_0 step_0 len_0)
    (begin
      (if (exact-nonnegative-integer? start_0)
        (void)
        (1/raise-argument-error who_0 "exact-nonnegative-integer?" start_0))
      (if (let ((or-part_0 (< start_0 len_0)))
            (if or-part_0 or-part_0 (= len_0 start_0 stop_0)))
        (void)
        (1/raise-range-error
         who_0
         type-name_0
         "starting "
         start_0
         vec_0
         0
         (sub1 len_0)))
      (if (exact-integer? stop_0)
        (void)
        (1/raise-argument-error who_0 "exact-integer?" stop_0))
      (if (if (<= -1 stop_0) (<= stop_0 len_0) #f)
        (void)
        (1/raise-range-error
         who_0
         type-name_0
         "stopping "
         stop_0
         vec_0
         -1
         len_0))
      (if (if (exact-integer? step_0) (not (zero? step_0)) #f)
        (void)
        (1/raise-argument-error
         who_0
         "(and/c exact-integer? (not/c zero?))"
         step_0))
      (if (if (< start_0 stop_0) (< step_0 0) #f)
        (1/raise-arguments-error
         who_0
         "starting index less than stopping index, but given a negative step"
         "starting index"
         start_0
         "stopping index"
         stop_0
         "step"
         step_0)
        (void))
      (if (if (< stop_0 start_0) (> step_0 0) #f)
        (1/raise-arguments-error
         who_0
         "starting index more than stopping index, but given a positive step"
         "starting index"
         start_0
         "stopping index"
         stop_0
         "step"
         step_0)
        (void)))))
(define normalise-inputs
  (lambda (who_0
           type-name_0
           vector?_0
           unsafe-vector-length_0
           vec_0
           start_0
           stop_0
           step_0)
    (begin
      (if (|#%app| vector?_0 vec_0)
        (void)
        (1/raise-argument-error who_0 (string-append type-name_0 "?") vec_0))
      (let ((len_0 (|#%app| unsafe-vector-length_0 vec_0)))
        (let ((stop*_0 (if stop_0 stop_0 len_0)))
          (begin
            (check-ranges who_0 type-name_0 vec_0 start_0 stop*_0 step_0 len_0)
            (values vec_0 start_0 stop*_0 step_0)))))))
(define unsafe-normalise-inputs
  (lambda (unsafe-vector-length_0 vec_0 start_0 stop_0 step_0)
    (values
     vec_0
     start_0
     (if stop_0 stop_0 (|#%app| unsafe-vector-length_0 vec_0))
     step_0)))
(define check-vector
  (lambda (v_0)
    (if (vector? v_0)
      (void)
      (1/raise-argument-error 'in-vector (string-append "vector" "?") v_0))))
(define-values
 (struct:do-stream make-do-stream do-stream? do-stream-ref do-stream-set!)
 (make-struct-type
  'stream
  #f
  3
  0
  #f
  (list
   (cons
    prop:stream
    (vector
     (lambda (v_0) (|#%app| (|#%app| do-stream-ref v_0 0)))
     (lambda (v_0) (|#%app| (|#%app| do-stream-ref v_0 1)))
     (lambda (v_0) (|#%app| (|#%app| do-stream-ref v_0 2))))))))
(define empty-stream (make-do-stream (lambda () #t) void void))
(define map_2353
  (|#%name|
   map
   (case-lambda
    ((f_0 l_0)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (l_1)
           (if (null? l_1)
             null
             (let ((r_0 (cdr l_1)))
               (let ((app_0 (|#%app| f_0 (car l_1))))
                 (cons app_0 (loop_0 r_0)))))))))
      (loop_0 l_0)))
    ((f_0 l1_0 l2_0)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (l1_1 l2_1)
           (if (null? l1_1)
             null
             (let ((r1_0 (cdr l1_1)))
               (let ((r2_0 (cdr l2_1)))
                 (let ((r1_1 r1_0))
                   (let ((app_0
                          (let ((app_0 (car l1_1)))
                            (|#%app| f_0 app_0 (car l2_1)))))
                     (cons app_0 (loop_0 r1_1 r2_0)))))))))))
      (loop_0 l1_0 l2_0)))
    ((f_0 l_0 . args_0) (gen-map f_0 (cons l_0 args_0))))))
(define for-each_2009
  (|#%name|
   for-each
   (case-lambda
    ((f_0 l_0)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (l_1)
           (if (null? l_1)
             (void)
             (let ((r_0 (cdr l_1)))
               (begin (|#%app| f_0 (car l_1)) (loop_0 r_0))))))))
      (loop_0 l_0)))
    ((f_0 l1_0 l2_0)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (l1_1 l2_1)
           (if (null? l1_1)
             (void)
             (let ((r1_0 (cdr l1_1)))
               (let ((r2_0 (cdr l2_1)))
                 (let ((r1_1 r1_0))
                   (begin
                     (let ((app_0 (car l1_1))) (|#%app| f_0 app_0 (car l2_1)))
                     (loop_0 r1_1 r2_0))))))))))
      (loop_0 l1_0 l2_0)))
    ((f_0 l_0 . args_0) (gen-for-each f_0 (cons l_0 args_0))))))
(define andmap_2814
  (|#%name|
   andmap
   (case-lambda
    ((f_0 l_0)
     (if (null? l_0)
       #t
       (letrec*
        ((loop_0
          (|#%name|
           loop
           (lambda (l_1)
             (if (null? (cdr l_1))
               (|#%app| f_0 (car l_1))
               (let ((r_0 (cdr l_1)))
                 (if (|#%app| f_0 (car l_1)) (loop_0 r_0) #f)))))))
        (loop_0 l_0))))
    ((f_0 l1_0 l2_0)
     (if (null? l1_0)
       #t
       (letrec*
        ((loop_0
          (|#%name|
           loop
           (lambda (l1_1 l2_1)
             (if (null? (cdr l1_1))
               (let ((app_0 (car l1_1))) (|#%app| f_0 app_0 (car l2_1)))
               (let ((r1_0 (cdr l1_1)))
                 (let ((r2_0 (cdr l2_1)))
                   (let ((r1_1 r1_0))
                     (if (let ((app_0 (car l1_1)))
                           (|#%app| f_0 app_0 (car l2_1)))
                       (loop_0 r1_1 r2_0)
                       #f)))))))))
        (loop_0 l1_0 l2_0))))
    ((f_0 l_0 . args_0) (gen-andmap f_0 (cons l_0 args_0))))))
(define check-args
  (lambda (who_0 f_0 ls_0)
    (begin
      (if (procedure? f_0)
        (void)
        (raise-argument-error who_0 "procedure?" f_0))
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (prev-len_0 ls_1 i_0)
            (if (null? ls_1)
              (void)
              (let ((l_0 (car ls_1)))
                (begin
                  (if (list? l_0)
                    (void)
                    (raise-argument-error who_0 "list?" l_0))
                  (let ((len_0 (length l_0)))
                    (begin
                      (if (if prev-len_0 (not (= len_0 prev-len_0)) #f)
                        (raise-arguments-error
                         who_0
                         "all lists must have same size"
                         "first list length"
                         prev-len_0
                         "other list length"
                         len_0
                         "procedure"
                         f_0)
                        (void))
                      (let ((app_0 (cdr ls_1)))
                        (loop_0 len_0 app_0 (add1 i_0))))))))))))
       (loop_0 #f ls_0 1))
      (if (procedure-arity-includes? f_0 (length ls_0))
        (void)
        (call-with-values
         (lambda () (procedure-keywords f_0))
         (lambda (required-keywords_0 optional-keywords_0)
           (let ((app_0
                  (if (pair? required-keywords_0)
                    (string-append
                     "argument mismatch;\n"
                     " the given procedure expects keyword arguments")
                    (string-append
                     "argument mismatch;\n"
                     " the given procedure's expected number of arguments does not match"
                     " the given number of lists"))))
             (let ((app_1
                    (unquoted-printing-string
                     (let ((or-part_0
                            (let ((n_0 (object-name f_0)))
                              (if (symbol? n_0) (symbol->string n_0) #f))))
                       (if or-part_0 or-part_0 "#<procedure>")))))
               (apply
                raise-arguments-error
                who_0
                app_0
                "given procedure"
                app_1
                (let ((app_2
                       (let ((a_0 (procedure-arity f_0)))
                         (if (pair? required-keywords_0)
                           null
                           (if (integer? a_0)
                             (list "expected" a_0)
                             (if (arity-at-least? a_0)
                               (list
                                "expected"
                                (unquoted-printing-string
                                 (string-append
                                  "at least "
                                  (number->string
                                   (arity-at-least-value a_0)))))
                               null))))))
                  (let ((app_3
                         (if (pair? required-keywords_0)
                           null
                           (list "given" (length ls_0)))))
                    (let ((app_4
                           (if (pair? required-keywords_0)
                             (list
                              "required keywords"
                              (unquoted-printing-string
                               (apply-string-append
                                0
                                (cdr
                                 (letrec*
                                  ((loop_0
                                    (|#%name|
                                     loop
                                     (lambda (kws_0)
                                       (if (null? kws_0)
                                         null
                                         (let ((app_4
                                                (string-append
                                                 "#:"
                                                 (keyword->string
                                                  (car kws_0)))))
                                           (list*
                                            " "
                                            app_4
                                            (loop_0 (cdr kws_0)))))))))
                                  (loop_0 required-keywords_0))))))
                             null)))
                      (append
                       app_2
                       app_3
                       app_4
                       (let ((w_0
                              (let ((app_5 (error-print-width)))
                                (quotient app_5 (length ls_0)))))
                         (if (> w_0 10)
                           (list
                            "argument lists..."
                            (unquoted-printing-string
                             (apply-string-append
                              0
                              (letrec*
                               ((loop_0
                                 (|#%name|
                                  loop
                                  (lambda (ls_1)
                                    (if (null? ls_1)
                                      null
                                      (let ((app_5
                                             (string-append
                                              "\n   "
                                              (let ((app_5
                                                     (error-value->string-handler)))
                                                (|#%app|
                                                 app_5
                                                 (car ls_1)
                                                 w_0)))))
                                        (cons app_5 (loop_0 (cdr ls_1)))))))))
                               (loop_0 ls_0)))))
                           null)))))))))))))))
(define gen-map
  (lambda (f_0 ls_0)
    (begin
      #t
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (ls_1)
            (if (null? (car ls_1))
              null
              (let ((next-ls_0 (map_2353 cdr ls_1)))
                (let ((app_0 (apply f_0 (map_2353 car ls_1))))
                  (cons app_0 (loop_0 next-ls_0)))))))))
       (loop_0 ls_0)))))
(define gen-for-each
  (lambda (f_0 ls_0)
    (begin
      #t
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (ls_1)
            (if (null? (car ls_1))
              (void)
              (let ((next-ls_0 (map_2353 cdr ls_1)))
                (begin
                  (apply f_0 (map_2353 car ls_1))
                  (loop_0 next-ls_0))))))))
       (loop_0 ls_0)))))
(define gen-andmap
  (lambda (f_0 ls_0)
    (begin
      #t
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (ls_1)
            (if (null? (car ls_1))
              #t
              (if (null? (cdar ls_1))
                (apply f_0 (map_2353 car ls_1))
                (let ((next-ls_0 (map_2353 cdr ls_1)))
                  (if (apply f_0 (map_2353 car ls_1))
                    (loop_0 next-ls_0)
                    #f))))))))
       (loop_0 ls_0)))))
(define -random
  (|#%name|
   random
   (case-lambda
    (() (random))
    ((x_0) (random x_0))
    ((x_0 y_0)
     (if (exact-integer? y_0)
       (begin
         (if (exact-integer? x_0)
           (void)
           (raise-argument-error 'random "exact-integer?" 0 x_0 y_0))
         (if (< x_0 y_0)
           (void)
           (raise-argument-error
            'random
            (string-append "(>/c " (number->string x_0) ")")
            1
            x_0
            y_0))
         (let ((d_0 (- y_0 x_0)))
           (begin
             (if (<= d_0 4294967087)
               (void)
               (raise-arguments-error
                'random
                "difference between arguments is greater than 4294967087"
                "min"
                x_0
                "max"
                y_0))
             (+ x_0 (random d_0)))))
       (if (pseudo-random-generator? y_0)
         (begin
           (if (if (exact-integer? x_0) (<= 1 x_0 4294967087) #f)
             (void)
             (raise-argument-error
              'random
              "(integer-in 1 4294967087)"
              0
              x_0
              y_0))
           (random x_0 y_0))
         (begin
           (if (exact-integer? x_0)
             (void)
             (raise-argument-error 'random "exact-integer?" 0 x_0 y_0))
           (raise-argument-error
            'random
            "(or/c exact-integer? pseudo-random-generator?)"
            1
            x_0
            y_0)))))
    ((min_0 max_0 prng_0)
     (begin
       (if (exact-integer? min_0)
         (void)
         (raise-argument-error 'random "exact-integer?" 0 min_0 max_0 prng_0))
       (if (exact-integer? max_0)
         (void)
         (raise-argument-error 'random "exact-integer?" 1 min_0 max_0 prng_0))
       (if (< min_0 max_0)
         (void)
         (raise-argument-error
          'random
          (string-append "(>/c " (number->string min_0) ")")
          1
          min_0
          max_0
          prng_0))
       (let ((d_0 (- max_0 min_0)))
         (begin
           (if (<= d_0 4294967087)
             (void)
             (raise-arguments-error
              'random
              "difference between first and second arguments is greater than 4294967087"
              "min"
              min_0
              "max"
              max_0
              "rand-gen"
              prng_0))
           (if (pseudo-random-generator? prng_0)
             (void)
             (raise-argument-error
              'random
              "pseudo-random-generator?"
              2
              min_0
              max_0
              prng_0))
           (+ min_0 (random d_0 prng_0)))))))))
(define hash-keys
  (let ((hash-keys_0
         (|#%name|
          hash-keys
          (lambda (h_0 try-order?_0)
            (if try-order?_0
              (hash-map h_0 (lambda (k_0 v_0) k_0) #t)
              (letrec*
               ((loop_0
                 (|#%name|
                  loop
                  (lambda (pos_0)
                    (if pos_0
                      (let ((k_0
                             (hash-iterate-key h_0 pos_0 unsafe-undefined)))
                        (let ((r_0 (loop_0 (hash-iterate-next h_0 pos_0))))
                          (let ((k_1 k_0))
                            (if (eq? k_1 unsafe-undefined)
                              r_0
                              (cons k_1 r_0)))))
                      null)))))
               (loop_0 (hash-iterate-first h_0))))))))
    (|#%name|
     hash-keys
     (case-lambda
      ((h_0)
       (begin
         (if (hash? h_0)
           (void)
           (raise-argument-error 'hash-keys "hash?" 0 h_0))
         (hash-keys_0 h_0 #f)))
      ((h_0 try-order?_0)
       (begin
         (if (hash? h_0)
           (void)
           (raise-argument-error 'hash-keys "hash?" 0 h_0 try-order?_0))
         (hash-keys_0 h_0 try-order?_0)))))))
(define hash-copy-clear.1
  (|#%name|
   hash-copy-clear
   (lambda (kind1_0 table3_0)
     (begin
       (if (hash? table3_0)
         (void)
         (raise-argument-error 'hash-copy-clear "hash?" table3_0))
       (if (memq kind1_0 '(#f immutable mutable weak ephemeron))
         (void)
         (raise-argument-error
          'hash-copy-clear
          "(or/c #f 'immutable 'mutable 'weak 'ephemeron)"
          kind1_0))
       (if (if kind1_0 (eq? 'immutable kind1_0) (immutable? table3_0))
         (if (hash-equal? table3_0)
           (hash)
           (if (hash-equal-always? table3_0)
             (hashalw)
             (if (hash-eqv? table3_0)
               (hasheqv)
               (if (hash-eq? table3_0) (hasheq) (void)))))
         (if (if kind1_0 (eq? 'weak kind1_0) (hash-weak? table3_0))
           (if (hash-equal? table3_0)
             (make-weak-hash)
             (if (hash-equal-always? table3_0)
               (make-weak-hashalw)
               (if (hash-eqv? table3_0)
                 (make-weak-hasheqv)
                 (if (hash-eq? table3_0) (make-weak-hasheq) (void)))))
           (if (if kind1_0 (eq? 'ephemeron kind1_0) (hash-ephemeron? table3_0))
             (if (hash-equal? table3_0)
               (make-ephemeron-hash)
               (if (hash-equal-always? table3_0)
                 (make-ephemeron-hashalw)
                 (if (hash-eqv? table3_0)
                   (make-ephemeron-hasheqv)
                   (if (hash-eq? table3_0) (make-ephemeron-hasheq) (void)))))
             (if (hash-equal? table3_0)
               (make-hash)
               (if (hash-equal-always? table3_0)
                 (make-hashalw)
                 (if (hash-eqv? table3_0)
                   (make-hasheqv)
                   (if (hash-eq? table3_0) (make-hasheq) (void))))))))))))
(define hash-map/copy.1
  (|#%name|
   hash-map/copy
   (lambda (kind5_0 table7_0 f8_0)
     (begin
       (if (hash? table7_0)
         (void)
         (raise-argument-error 'hash-map/copy "hash?" table7_0))
       (begin
         (if (if (procedure? f8_0) (procedure-arity-includes? f8_0 2) #f)
           (void)
           (raise-argument-error
            'hash-map/copy
            "(procedure-arity-includes/c 2)"
            f8_0))
         (begin
           (if (memq kind5_0 '(#f immutable mutable weak ephemeron))
             (void)
             (raise-argument-error
              'hash-map/copy
              "(or/c #f 'immutable 'mutable 'weak 'ephemeron)"
              kind5_0))
           (let ((acc_0 (hash-copy-clear.1 kind5_0 table7_0)))
             (if (immutable? acc_0)
               (letrec*
                ((for-loop_0
                  (|#%name|
                   for-loop
                   (lambda (acc_1 i_0)
                     (if i_0
                       (call-with-values
                        (lambda () (hash-iterate-key+value table7_0 i_0))
                        (lambda (k1_0 v1_0)
                          (let ((acc_2
                                 (let ((acc_2
                                        (call-with-values
                                         (lambda () (|#%app| f8_0 k1_0 v1_0))
                                         (lambda (k2_0 v2_0)
                                           (hash-set acc_1 k2_0 v2_0)))))
                                   (values acc_2))))
                            (for-loop_0
                             acc_2
                             (hash-iterate-next table7_0 i_0)))))
                       acc_1)))))
                (for-loop_0 acc_0 (hash-iterate-first table7_0)))
               (begin
                 (letrec*
                  ((for-loop_0
                    (|#%name|
                     for-loop
                     (lambda (i_0)
                       (if i_0
                         (call-with-values
                          (lambda () (hash-iterate-key+value table7_0 i_0))
                          (lambda (k1_0 v1_0)
                            (begin
                              (call-with-values
                               (lambda () (|#%app| f8_0 k1_0 v1_0))
                               (lambda (k2_0 v2_0)
                                 (hash-set! acc_0 k2_0 v2_0)))
                              (for-loop_0 (hash-iterate-next table7_0 i_0)))))
                         (values))))))
                  (for-loop_0 (hash-iterate-first table7_0)))
                 (void)
                 acc_0)))))))))
(define do-remove
  (lambda (who_0 item_0 list_0 equal?_0)
    (begin
      (if (list? list_0) (void) (raise-argument-error who_0 "list?" list_0))
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (list_1)
            (if (null? list_1)
              list_1
              (if (|#%app| equal?_0 item_0 (car list_1))
                (cdr list_1)
                (let ((next_0 (loop_0 (cdr list_1))))
                  (if (eq? next_0 (cdr list_1))
                    list_1
                    (cons (car list_1) next_0)))))))))
       (loop_0 list_0)))))
(define remq (lambda (item_0 list_0) (do-remove 'remq item_0 list_0 eq?)))
(define print-value-columns
  (make-parameter
   +inf.0
   (lambda (c_0)
     (if (let ((or-part_0 (eqv? c_0 +inf.0)))
           (if or-part_0 or-part_0 (if (exact-integer? c_0) (> c_0 5) #f)))
       c_0
       (raise-argument-error
        'print-value-columns
        "(or/c +inf.0 (and/c exact-integer? (>/c 5)))"
        c_0)))
   'print-value-columns))
(define finish_2164
  (make-struct-type-install-properties
   '(queue)
   2
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'queue))
(define struct:queue
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'queue
   #f
   (|#%nongenerative-uid| queue)
   #f
   #f
   '(2 . 3)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2998 (finish_2164 struct:queue))
(define queue1.1
  (|#%name|
   queue
   (record-constructor
    (make-record-constructor-descriptor struct:queue #f #f))))
(define queue? (|#%name| queue? (record-predicate struct:queue)))
(define queue-start (|#%name| queue-start (record-accessor struct:queue 0)))
(define queue-end (|#%name| queue-end (record-accessor struct:queue 1)))
(define set-queue-start!
  (|#%name| set-queue-start! (record-mutator struct:queue 0)))
(define set-queue-end!
  (|#%name| set-queue-end! (record-mutator struct:queue 1)))
(define finish_2845
  (make-struct-type-install-properties
   '(node)
   3
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0)
   #f
   'node))
(define struct:node$2
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'node
   #f
   (|#%nongenerative-uid| node)
   #f
   #f
   '(3 . 6)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_1943 (finish_2845 struct:node$2))
(define node2.1
  (|#%name|
   node
   (record-constructor
    (make-record-constructor-descriptor struct:node$2 #f #f))))
(define node?$2 (|#%name| node? (record-predicate struct:node$2)))
(define node-elem (|#%name| node-elem (record-accessor struct:node$2 0)))
(define node-prev$1 (|#%name| node-prev (record-accessor struct:node$2 1)))
(define node-next$1 (|#%name| node-next (record-accessor struct:node$2 2)))
(define set-node-prev!$1
  (|#%name| set-node-prev! (record-mutator struct:node$2 1)))
(define set-node-next!$1
  (|#%name| set-node-next! (record-mutator struct:node$2 2)))
(define make-queue (lambda () (queue1.1 #f #f)))
(define queue-empty? (lambda (q_0) (not (queue-start q_0))))
(define queue-remove!
  (lambda (q_0)
    (let ((qs_0 (queue-start q_0)))
      (if (not qs_0)
        #f
        (let ((n_0 (node-next$1 qs_0)))
          (begin
            (set-queue-start! q_0 n_0)
            (if n_0 (set-node-prev!$1 n_0 #f) (set-queue-end! q_0 #f))
            (node-elem qs_0)))))))
(define queue-fremove!
  (lambda (q_0 pred_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (qs_0)
          (if qs_0
            (let ((w_0 (node-elem qs_0)))
              (if (|#%app| pred_0 w_0)
                (begin (queue-remove-node! q_0 qs_0) w_0)
                (loop_0 (node-next$1 qs_0))))
            #f)))))
     (loop_0 (queue-start q_0)))))
(define queue-remove-all!
  (lambda (q_0 proc_0)
    (begin
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (qs_0)
            (if qs_0
              (begin
                (|#%app| proc_0 (node-elem qs_0))
                (loop_0 (node-next$1 qs_0)))
              (void))))))
       (loop_0 (queue-start q_0)))
      (set-queue-start! q_0 #f)
      (set-queue-end! q_0 #f))))
(define queue-add!
  (lambda (q_0 w_0)
    (let ((e_0 (queue-end q_0)))
      (let ((n_0 (node2.1 w_0 e_0 #f)))
        (begin
          (if (not e_0) (set-queue-start! q_0 n_0) (set-node-next!$1 e_0 n_0))
          (set-queue-end! q_0 n_0)
          n_0)))))
(define queue-add-front!
  (lambda (q_0 w_0)
    (let ((e_0 (queue-start q_0)))
      (let ((n_0 (node2.1 w_0 #f e_0)))
        (begin
          (if (not e_0)
            (begin (set-queue-start! q_0 n_0) (set-queue-end! q_0 n_0))
            (begin (set-node-prev!$1 e_0 n_0) (set-queue-start! q_0 n_0)))
          n_0)))))
(define queue-remove-node!
  (lambda (q_0 n_0)
    (begin
      (if (node-prev$1 n_0)
        (let ((app_0 (node-prev$1 n_0)))
          (set-node-next!$1 app_0 (node-next$1 n_0)))
        (set-queue-start! q_0 (node-next$1 n_0)))
      (if (node-next$1 n_0)
        (let ((app_0 (node-next$1 n_0)))
          (set-node-prev!$1 app_0 (node-prev$1 n_0)))
        (set-queue-end! q_0 (node-prev$1 n_0))))))
(define startup-error
  (lambda (s_0)
    (raise
     (let ((app_0 (string-append "startup error: " s_0)))
       (|#%app| exn:fail app_0 (current-continuation-marks))))))
(define effect_2811
  (begin
    (void
     (if (primitive-table '|#%engine|)
       (void)
       (startup-error "engines not provided by host")))
    (void)))
(define effect_3487
  (begin
    (void
     (if (primitive-table '|#%pthread|)
       (void)
       (startup-error "pthreads not provided by host")))
    (void)))
(define 1/make-pthread-parameter make-pthread-parameter)
(define 1/unsafe-make-place-local unsafe-make-place-local)
(define unsafe-place-local-ref$1 unsafe-place-local-ref)
(define unsafe-place-local-set!$1 unsafe-place-local-set!)
(define 1/unsafe-root-continuation-prompt-tag
  unsafe-root-continuation-prompt-tag)
(define 1/break-enabled-key break-enabled-key)
(define 1/engine-block engine-block)
(define 1/assert-push-lock-level! assert-push-lock-level!)
(define 1/assert-pop-lock-level! assert-pop-lock-level!)
(define get-pthread-id get-thread-id)
(define host:make-condition make-condition)
(define host:condition-wait condition-wait)
(define host:condition-signal condition-signal)
(define host:condition-broadcast condition-broadcast)
(define host:make-mutex make-mutex)
(define host:mutex-acquire mutex-acquire)
(define host:mutex-release mutex-release)
(define 1/threaded? threaded?)
(define make-engine (hash-ref (primitive-table '|#%engine|) 'make-engine #f))
(define make-engine-thread-cell-state
  (hash-ref (primitive-table '|#%engine|) 'make-engine-thread-cell-state #f))
(define set-engine-thread-cell-state!
  (hash-ref (primitive-table '|#%engine|) 'set-engine-thread-cell-state! #f))
(define engine-timeout
  (hash-ref (primitive-table '|#%engine|) 'engine-timeout #f))
(define engine-return
  (hash-ref (primitive-table '|#%engine|) 'engine-return #f))
(define engine-roots (hash-ref (primitive-table '|#%engine|) 'engine-roots #f))
(define call-with-engine-completion
  (hash-ref (primitive-table '|#%engine|) 'call-with-engine-completion #f))
(define current-process-milliseconds$1
  (hash-ref (primitive-table '|#%engine|) 'current-process-milliseconds #f))
(define set-ctl-c-handler!
  (hash-ref (primitive-table '|#%engine|) 'set-ctl-c-handler! #f))
(define set-break-enabled-transition-hook!
  (hash-ref
   (primitive-table '|#%engine|)
   'set-break-enabled-transition-hook!
   #f))
(define host:continuation-marks
  (hash-ref (primitive-table '|#%engine|) 'continuation-marks #f))
(define host:poll-will-executors
  (hash-ref (primitive-table '|#%engine|) 'poll-will-executors #f))
(define host:make-will-executor
  (hash-ref (primitive-table '|#%engine|) 'make-will-executor #f))
(define host:make-late-will-executor
  (hash-ref (primitive-table '|#%engine|) 'make-late-will-executor #f))
(define host:will-executor?
  (hash-ref (primitive-table '|#%engine|) 'will-executor? #f))
(define host:will-register
  (hash-ref (primitive-table '|#%engine|) 'will-register #f))
(define host:will-try-execute
  (hash-ref (primitive-table '|#%engine|) 'will-try-execute #f))
(define host:unsafe-make-hasheq
  (hash-ref (primitive-table '|#%engine|) 'unsafe-make-hasheq #f))
(define host:unsafe-make-weak-hasheq
  (hash-ref (primitive-table '|#%engine|) 'unsafe-make-weak-hasheq #f))
(define set-reachable-size-increments-callback!
  (hash-ref
   (primitive-table '|#%engine|)
   'set-reachable-size-increments-callback!
   #f))
(define set-accounting-trigger!
  (hash-ref (primitive-table '|#%engine|) 'set-accounting-trigger! #f))
(define set-custodian-memory-use-proc!
  (hash-ref (primitive-table '|#%engine|) 'set-custodian-memory-use-proc! #f))
(define set-immediate-allocation-check-proc!
  (hash-ref
   (primitive-table '|#%engine|)
   'set-immediate-allocation-check-proc!
   #f))
(define host:make-memory-region
  (hash-ref (primitive-table '|#%engine|) 'make-memory-region #f))
(define host:memory-region-bytes
  (hash-ref (primitive-table '|#%engine|) 'memory-region-bytes #f))
(define host:memory-region-ended!
  (hash-ref (primitive-table '|#%engine|) 'memory-region-ended! #f))
(define host:set-allocation-region!
  (hash-ref (primitive-table '|#%engine|) 'set-allocation-region! #f))
(define host:set-memory-region-limit!
  (hash-ref (primitive-table '|#%engine|) 'set-memory-region-limit! #f))
(define set-region-limit-callback!
  (hash-ref (primitive-table '|#%engine|) 'set-region-limit-callback! #f))
(define exn:break/non-engine
  (hash-ref (primitive-table '|#%engine|) 'exn:break/non-engine #f))
(define exn:break:hang-up/non-engine
  (hash-ref (primitive-table '|#%engine|) 'exn:break:hang-up/non-engine #f))
(define exn:break:terminate/non-engine
  (hash-ref (primitive-table '|#%engine|) 'exn:break:terminate/non-engine #f))
(define host:poll-async-callbacks
  (hash-ref (primitive-table '|#%engine|) 'poll-async-callbacks #f))
(define host:disable-interrupts
  (hash-ref (primitive-table '|#%engine|) 'disable-interrupts #f))
(define host:enable-interrupts
  (hash-ref (primitive-table '|#%engine|) 'enable-interrupts #f))
(define host:sleep (hash-ref (primitive-table '|#%engine|) 'sleep #f))
(define host:get-wakeup-handle
  (hash-ref (primitive-table '|#%engine|) 'get-wakeup-handle #f))
(define host:wakeup (hash-ref (primitive-table '|#%engine|) 'wakeup #f))
(define host:fork-place
  (hash-ref (primitive-table '|#%engine|) 'fork-place #f))
(define host:place-get-inherit
  (hash-ref (primitive-table '|#%engine|) 'place-get-inherit #f))
(define host:start-place
  (hash-ref (primitive-table '|#%engine|) 'start-place #f))
(define host:exit (hash-ref (primitive-table '|#%engine|) 'exit #f))
(define host:current-place-roots
  (hash-ref (primitive-table '|#%engine|) 'current-place-roots #f))
(define host:get-initial-place
  (hash-ref (primitive-table '|#%engine|) 'get-initial-place #f))
(define host:call-with-current-continuation-roots
  (hash-ref
   (primitive-table '|#%engine|)
   'call-with-current-continuation-roots
   #f))
(define fork-pthread (hash-ref (primitive-table '|#%engine|) 'fork-pthread #f))
(define host:fork-pthread/exit
  (hash-ref (primitive-table '|#%engine|) 'fork-pthread/exit #f))
(define pthread? (hash-ref (primitive-table '|#%engine|) 'pthread? #f))
(define host:call-as-asynchronous-callback
  (hash-ref (primitive-table '|#%engine|) 'call-as-asynchronous-callback #f))
(define host:post-as-asynchronous-callback
  (hash-ref (primitive-table '|#%engine|) 'post-as-asynchronous-callback #f))
(define host:post-as-asynchronous-scheduler-callback
  (hash-ref
   (primitive-table '|#%engine|)
   'post-as-asynchronous-scheduler-callback
   #f))
(define continuation-current-primitive
  (hash-ref (primitive-table '|#%engine|) 'continuation-current-primitive #f))
(define host:prop:unsafe-authentic-override
  (hash-ref (primitive-table '|#%engine|) 'prop:unsafe-authentic-override #f))
(define host:get-system-stats
  (hash-ref (primitive-table '|#%engine|) 'get-system-stats #f))
(define host:internal-error
  (hash-ref (primitive-table '|#%engine|) 'internal-error #f))
(define finish_2698
  (make-struct-type-install-properties
   '(node)
   5
   0
   #f
   null
   #f
   #f
   '(0 1 2 3 4)
   #f
   'node))
(define struct:node$1
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'node
   #f
   (|#%nongenerative-uid| node)
   #f
   #f
   '(5 . 0)
   'make-struct-type
   #f
   #f
   #f
   #f))
(define effect_1944 (finish_2698 struct:node$1))
(define node1.1$1
  (|#%name|
   node
   (record-constructor
    (make-record-constructor-descriptor struct:node$1 #f #f))))
(define node?$1_2258 (|#%name| node? (record-predicate struct:node$1)))
(define node?$1
  (|#%name|
   node?
   (lambda (v)
     (if (node?$1_2258 v)
       #t
       ($value
        (if (impersonator? v) (node?$1_2258 (impersonator-val v)) #f))))))
(define node-key_2296 (|#%name| node-key (record-accessor struct:node$1 0)))
(define node-key
  (|#%name|
   node-key
   (lambda (s)
     (if (node?$1_2258 s)
       (node-key_2296 s)
       ($value (impersonate-ref node-key_2296 struct:node$1 0 s 'key))))))
(define node-val_2531 (|#%name| node-val (record-accessor struct:node$1 1)))
(define node-val
  (|#%name|
   node-val
   (lambda (s)
     (if (node?$1_2258 s)
       (node-val_2531 s)
       ($value (impersonate-ref node-val_2531 struct:node$1 1 s 'val))))))
(define node-height_2814
  (|#%name| node-height (record-accessor struct:node$1 2)))
(define node-height
  (|#%name|
   node-height
   (lambda (s)
     (if (node?$1_2258 s)
       (node-height_2814 s)
       ($value
        (impersonate-ref node-height_2814 struct:node$1 2 s 'height))))))
(define node-left_2332 (|#%name| node-left (record-accessor struct:node$1 3)))
(define node-left
  (|#%name|
   node-left
   (lambda (s)
     (if (node?$1_2258 s)
       (node-left_2332 s)
       ($value (impersonate-ref node-left_2332 struct:node$1 3 s 'left))))))
(define node-right_2584
  (|#%name| node-right (record-accessor struct:node$1 4)))
(define node-right
  (|#%name|
   node-right
   (lambda (s)
     (if (node?$1_2258 s)
       (node-right_2584 s)
       ($value (impersonate-ref node-right_2584 struct:node$1 4 s 'right))))))
(define empty-tree #f)
(define is-empty? (lambda (t_0) (not t_0)))
(define tree-height (lambda (t_0) (if (not t_0) 0 (node-height t_0))))
(define tree-balance
  (lambda (t_0)
    (let ((app_0 (tree-height (node-left t_0))))
      (- app_0 (tree-height (node-right t_0))))))
(define combine
  (lambda (key_0 val_0 left_0 right_0)
    (node1.1$1
     key_0
     val_0
     (add1
      (let ((app_0 (tree-height left_0))) (max app_0 (tree-height right_0))))
     left_0
     right_0)))
(define reverse-combine
  (lambda (key_0 val_0 right_0 left_0) (combine key_0 val_0 left_0 right_0)))
(define lookup
  (lambda (t_0 key_0 <?_0)
    (if (not t_0)
      #f
      (if (|#%app| <?_0 key_0 (node-key t_0))
        (lookup (node-left t_0) key_0 <?_0)
        (if (|#%app| <?_0 (node-key t_0) key_0)
          (lookup (node-right t_0) key_0 <?_0)
          (node-val t_0))))))
(define insert
  (lambda (t_0 key_0 val_0 <?_0)
    (if (not t_0)
      (combine key_0 val_0 #f #f)
      (if (|#%app| <?_0 key_0 (node-key t_0))
        (insert-to t_0 key_0 val_0 <?_0 node-left node-right combine)
        (if (|#%app| <?_0 (node-key t_0) key_0)
          (insert-to t_0 key_0 val_0 <?_0 node-right node-left reverse-combine)
          (if (node?$1 t_0)
            (let ((app_0 (node-key t_0)))
              (let ((app_1 (node-height t_0)))
                (let ((app_2 (node-left t_0)))
                  (node1.1$1 app_0 val_0 app_1 app_2 (node-right t_0)))))
            (raise-argument-error 'struct-copy "node?" t_0)))))))
(define insert-to
  (lambda (t_0 new-key_0 new-val_0 <?_0 node-to_0 node-other_0 comb_0)
    (let ((new-to_0 (insert (|#%app| node-to_0 t_0) new-key_0 new-val_0 <?_0)))
      (let ((new-other_0 (|#%app| node-other_0 t_0)))
        (let ((new-t_0
               (let ((app_0 (node-key t_0)))
                 (|#%app| comb_0 app_0 (node-val t_0) new-to_0 new-other_0))))
          (check-rotate new-t_0 node-to_0 node-other_0 comb_0))))))
(define check-rotate
  (lambda (new-t_0 node-to_0 node-other_0 comb_0)
    (let ((new-to_0 (|#%app| node-to_0 new-t_0)))
      (let ((new-other_0 (|#%app| node-other_0 new-t_0)))
        (let ((to-height_0 (tree-height new-to_0)))
          (let ((other-height_0 (tree-height new-other_0)))
            (if (= (- to-height_0 other-height_0) 2)
              (rotate new-t_0 node-to_0 node-other_0 comb_0)
              new-t_0)))))))
(define rotate
  (lambda (t_0 node-to_0 node-other_0 comb_0)
    (let ((to_0 (|#%app| node-to_0 t_0)))
      (let ((to-balance_0
             (let ((app_0 (tree-height (|#%app| node-to_0 to_0))))
               (- app_0 (tree-height (|#%app| node-other_0 to_0))))))
        (if (negative? to-balance_0)
          (double-rotate t_0 node-to_0 node-other_0 comb_0)
          (single-rotate t_0 node-to_0 node-other_0 comb_0))))))
(define double-rotate
  (lambda (t_0 node-to_0 node-other_0 comb_0)
    (let ((orange_0 (|#%app| node-to_0 t_0)))
      (let ((yellow_0 (|#%app| node-other_0 orange_0)))
        (let ((A_0 (|#%app| node-to_0 orange_0)))
          (let ((B_0 (|#%app| node-to_0 yellow_0)))
            (let ((C_0 (|#%app| node-other_0 yellow_0)))
              (let ((D_0 (|#%app| node-other_0 t_0)))
                (single-rotate
                 (let ((app_0 (node-key t_0)))
                   (let ((app_1 (node-val t_0)))
                     (|#%app|
                      comb_0
                      app_0
                      app_1
                      (let ((app_2 (node-key yellow_0)))
                        (let ((app_3 (node-val yellow_0)))
                          (|#%app|
                           comb_0
                           app_2
                           app_3
                           (let ((app_4 (node-key orange_0)))
                             (|#%app|
                              comb_0
                              app_4
                              (node-val orange_0)
                              A_0
                              B_0))
                           C_0)))
                      D_0)))
                 node-to_0
                 node-other_0
                 comb_0)))))))))
(define single-rotate
  (lambda (t_0 node-to_0 node-other_0 comb_0)
    (let ((yellow_0 (|#%app| node-to_0 t_0)))
      (let ((app_0 (node-key yellow_0)))
        (let ((app_1 (node-val yellow_0)))
          (let ((app_2 (|#%app| node-to_0 yellow_0)))
            (|#%app|
             comb_0
             app_0
             app_1
             app_2
             (let ((app_3 (node-key t_0)))
               (let ((app_4 (node-val t_0)))
                 (let ((app_5 (|#%app| node-other_0 yellow_0)))
                   (|#%app|
                    comb_0
                    app_3
                    app_4
                    app_5
                    (|#%app| node-other_0 t_0))))))))))))
(define delete
  (lambda (t_0 key_0 <?_0)
    (if (not t_0)
      #f
      (if (|#%app| <?_0 key_0 (node-key t_0))
        (delete-at t_0 key_0 <?_0 node-left node-right combine reverse-combine)
        (if (|#%app| <?_0 (node-key t_0) key_0)
          (delete-at
           t_0
           key_0
           <?_0
           node-right
           node-left
           reverse-combine
           combine)
          (if (not (node-left t_0))
            (node-right t_0)
            (if (not (node-right t_0))
              (node-left t_0)
              (call-with-values
               (lambda () (max-key+value (node-left t_0)))
               (lambda (move-key_0 move-val_0)
                 (let ((new-left_0 (delete (node-left t_0) move-key_0 <?_0)))
                   (let ((new-t_0
                          (combine
                           move-key_0
                           move-val_0
                           new-left_0
                           (node-right t_0))))
                     (let ((balance_0 (tree-balance new-t_0)))
                       (if (= balance_0 -2)
                         (check-rotate
                          new-t_0
                          node-right
                          node-left
                          reverse-combine)
                         (check-rotate
                          new-t_0
                          node-left
                          node-right
                          combine))))))))))))))
(define delete-at
  (lambda (t_0 key_0 <?_0 node-to_0 node-from_0 combine_0 reverse-combine_0)
    (let ((new-to_0 (delete (|#%app| node-to_0 t_0) key_0 <?_0)))
      (if (eq? new-to_0 (|#%app| node-to_0 t_0))
        t_0
        (check-rotate
         (let ((app_0 (node-key t_0)))
           (let ((app_1 (node-val t_0)))
             (|#%app|
              combine_0
              app_0
              app_1
              new-to_0
              (|#%app| node-from_0 t_0))))
         node-from_0
         node-to_0
         reverse-combine_0)))))
(define min-key+value
  (lambda (t_0)
    (if (not (node-left t_0))
      (let ((app_0 (node-key t_0))) (values app_0 (node-val t_0)))
      (min-key+value (node-left t_0)))))
(define max-key+value
  (lambda (t_0)
    (if (not (node-right t_0))
      (let ((app_0 (node-key t_0))) (values app_0 (node-val t_0)))
      (max-key+value (node-right t_0)))))
(define finish_1970
  (make-struct-type-install-properties
   '(sandman)
   11
   0
   #f
   null
   'prefab
   #f
   '(0 1 2 3 4 5 6 7 8 9 10)
   #f
   'sandman))
(define struct:sandman
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'sandman
   #f
   (structure-type-lookup-prefab-uid
    'sandman
    #f
    11
    0
    #f
    '(0 1 2 3 4 5 6 7 8 9 10))
   #f
   #f
   '(11 . 2047)
   'make-struct-type
   #f
   #f
   #f
   'prefab))
(define effect_2951 (finish_1970 struct:sandman))
(define sandman1.1
  (|#%name|
   sandman
   (record-constructor
    (make-record-constructor-descriptor struct:sandman #f #f))))
(define sandman?_2599 (|#%name| sandman? (record-predicate struct:sandman)))
(define sandman?
  (|#%name|
   sandman?
   (lambda (v)
     (if (sandman?_2599 v)
       #t
       ($value
        (if (impersonator? v) (sandman?_2599 (impersonator-val v)) #f))))))
(define sandman-do-sleep_2487
  (|#%name| sandman-do-sleep (record-accessor struct:sandman 0)))
(define sandman-do-sleep
  (|#%name|
   sandman-do-sleep
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-sleep_2487 s)
       ($value
        (impersonate-ref
         sandman-do-sleep_2487
         struct:sandman
         0
         s
         'do-sleep))))))
(define sandman-do-poll_2411
  (|#%name| sandman-do-poll (record-accessor struct:sandman 1)))
(define sandman-do-poll
  (|#%name|
   sandman-do-poll
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-poll_2411 s)
       ($value
        (impersonate-ref sandman-do-poll_2411 struct:sandman 1 s 'do-poll))))))
(define sandman-do-get-wakeup_3028
  (|#%name| sandman-do-get-wakeup (record-accessor struct:sandman 2)))
(define sandman-do-get-wakeup
  (|#%name|
   sandman-do-get-wakeup
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-get-wakeup_3028 s)
       ($value
        (impersonate-ref
         sandman-do-get-wakeup_3028
         struct:sandman
         2
         s
         'do-get-wakeup))))))
(define sandman-do-wakeup_2562
  (|#%name| sandman-do-wakeup (record-accessor struct:sandman 3)))
(define sandman-do-wakeup
  (|#%name|
   sandman-do-wakeup
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-wakeup_2562 s)
       ($value
        (impersonate-ref
         sandman-do-wakeup_2562
         struct:sandman
         3
         s
         'do-wakeup))))))
(define sandman-do-any-sleepers?_2376
  (|#%name| sandman-do-any-sleepers? (record-accessor struct:sandman 4)))
(define sandman-do-any-sleepers?
  (|#%name|
   sandman-do-any-sleepers?
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-any-sleepers?_2376 s)
       ($value
        (impersonate-ref
         sandman-do-any-sleepers?_2376
         struct:sandman
         4
         s
         'do-any-sleepers?))))))
(define sandman-do-sleepers-external-events_2747
  (|#%name|
   sandman-do-sleepers-external-events
   (record-accessor struct:sandman 5)))
(define sandman-do-sleepers-external-events
  (|#%name|
   sandman-do-sleepers-external-events
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-sleepers-external-events_2747 s)
       ($value
        (impersonate-ref
         sandman-do-sleepers-external-events_2747
         struct:sandman
         5
         s
         'do-sleepers-external-events))))))
(define sandman-do-add-thread!_3210
  (|#%name| sandman-do-add-thread! (record-accessor struct:sandman 6)))
(define sandman-do-add-thread!
  (|#%name|
   sandman-do-add-thread!
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-add-thread!_3210 s)
       ($value
        (impersonate-ref
         sandman-do-add-thread!_3210
         struct:sandman
         6
         s
         'do-add-thread!))))))
(define sandman-do-remove-thread!_2183
  (|#%name| sandman-do-remove-thread! (record-accessor struct:sandman 7)))
(define sandman-do-remove-thread!
  (|#%name|
   sandman-do-remove-thread!
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-remove-thread!_2183 s)
       ($value
        (impersonate-ref
         sandman-do-remove-thread!_2183
         struct:sandman
         7
         s
         'do-remove-thread!))))))
(define sandman-do-merge-external-event-sets_2575
  (|#%name|
   sandman-do-merge-external-event-sets
   (record-accessor struct:sandman 8)))
(define sandman-do-merge-external-event-sets
  (|#%name|
   sandman-do-merge-external-event-sets
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-merge-external-event-sets_2575 s)
       ($value
        (impersonate-ref
         sandman-do-merge-external-event-sets_2575
         struct:sandman
         8
         s
         'do-merge-external-event-sets))))))
(define sandman-do-merge-timeout_2100
  (|#%name| sandman-do-merge-timeout (record-accessor struct:sandman 9)))
(define sandman-do-merge-timeout
  (|#%name|
   sandman-do-merge-timeout
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-merge-timeout_2100 s)
       ($value
        (impersonate-ref
         sandman-do-merge-timeout_2100
         struct:sandman
         9
         s
         'do-merge-timeout))))))
(define sandman-do-extract-timeout_2311
  (|#%name| sandman-do-extract-timeout (record-accessor struct:sandman 10)))
(define sandman-do-extract-timeout
  (|#%name|
   sandman-do-extract-timeout
   (lambda (s)
     (if (sandman?_2599 s)
       (sandman-do-extract-timeout_2311 s)
       ($value
        (impersonate-ref
         sandman-do-extract-timeout_2311
         struct:sandman
         10
         s
         'do-extract-timeout))))))
(define the-sandman #f)
(define current-sandman
  (case-lambda
   (() the-sandman)
   ((sm_0)
    (begin
      (if (sandman? sm_0)
        (void)
        (raise-argument-error 'current-sandman "sandman?" sm_0))
      (set! the-sandman sm_0)))))
(define sandman-merge-timeout
  (lambda (exts_0 timeout_0)
    (|#%app| (sandman-do-merge-timeout the-sandman) exts_0 timeout_0)))
(define sandman-merge-exts
  (lambda (a-exts_0 b-exts_0)
    (|#%app|
     (sandman-do-merge-external-event-sets the-sandman)
     a-exts_0
     b-exts_0)))
(define sandman-add-sleeping-thread!
  (lambda (th_0 exts_0)
    (|#%app| (sandman-do-add-thread! the-sandman) th_0 exts_0)))
(define sandman-remove-sleeping-thread!
  (lambda (th_0 h_0)
    (|#%app| (sandman-do-remove-thread! the-sandman) th_0 h_0)))
(define sandman-poll
  (lambda (thread-wakeup_0)
    (|#%app| (sandman-do-poll the-sandman) thread-wakeup_0)))
(define sandman-sleep
  (lambda (exts_0) (|#%app| (sandman-do-sleep the-sandman) exts_0)))
(define sandman-get-wakeup-handle
  (lambda () (|#%app| (sandman-do-get-wakeup the-sandman))))
(define sandman-wakeup
  (lambda (h_0) (|#%app| (sandman-do-wakeup the-sandman) h_0)))
(define sandman-any-sleepers?
  (lambda () (|#%app| (sandman-do-any-sleepers? the-sandman))))
(define sandman-sleepers-external-events
  (lambda () (|#%app| (sandman-do-sleepers-external-events the-sandman))))
(define cell.1$1_3069 (unsafe-make-place-local '()))
(define cell.2$7 (unsafe-make-place-local '()))
(define cell.3$3 (unsafe-make-place-local #f))
(define min*
  (lambda (a-sleep-until_0 b-sleep-until_0)
    (if (if a-sleep-until_0 b-sleep-until_0 #f)
      (min a-sleep-until_0 b-sleep-until_0)
      (if a-sleep-until_0 a-sleep-until_0 b-sleep-until_0))))
(define the-default-sandman
  (sandman1.1
   (lambda (timeout-at_0)
     (|#%app|
      host:sleep
      (max
       0.0
       (/
        (let ((app_0 (if timeout-at_0 timeout-at_0 (distant-future))))
          (- app_0 (current-inexact-monotonic-milliseconds)))
        1000.0))))
   (lambda (wakeup_0)
     (if (let ((t_0 (unsafe-place-local-ref cell.3$3))) (not t_0))
       (void)
       (call-with-values
        (lambda () (min-key+value (unsafe-place-local-ref cell.3$3)))
        (lambda (timeout-at_0 threads_0)
          (if (<= timeout-at_0 (current-inexact-monotonic-milliseconds))
            (if (null? threads_0)
              (void)
              (begin
                (letrec*
                 ((for-loop_0
                   (|#%name|
                    for-loop
                    (lambda (i_0)
                      (if i_0
                        (let ((t_0 (hash-iterate-key threads_0 i_0)))
                          (begin
                            (|#%app| wakeup_0 t_0)
                            (for-loop_0 (hash-iterate-next threads_0 i_0))))
                        (values))))))
                 (for-loop_0 (hash-iterate-first threads_0)))
                (void)))
            (void))))))
   (lambda () (|#%app| host:get-wakeup-handle))
   (lambda (h_0) (|#%app| host:wakeup h_0))
   (lambda () (not (let ((t_0 (unsafe-place-local-ref cell.3$3))) (not t_0))))
   (lambda ()
     (if (not (let ((t_0 (unsafe-place-local-ref cell.3$3))) (not t_0)))
       (call-with-values
        (lambda () (min-key+value (unsafe-place-local-ref cell.3$3)))
        (lambda (timeout-at_0 threads_0) timeout-at_0))
       #f))
   (lambda (t_0 sleep-until_0)
     (begin
       (unsafe-place-local-set!
        cell.3$3
        (let ((app_0 (unsafe-place-local-ref cell.3$3)))
          (insert
           app_0
           sleep-until_0
           (hash-set
            (let ((or-part_0
                   (lookup (unsafe-place-local-ref cell.3$3) sleep-until_0 <)))
              (if or-part_0 or-part_0 hash2610))
            t_0
            #t)
           <)))
       sleep-until_0))
   (lambda (t_0 sleep-until_0)
     (let ((threads_0
            (lookup (unsafe-place-local-ref cell.3$3) sleep-until_0 <)))
       (begin
         (if threads_0
           (void)
           (|#%app|
            host:internal-error
            "thread not found among sleeping threads"))
         (let ((new-threads_0 (hash-remove threads_0 t_0)))
           (unsafe-place-local-set!
            cell.3$3
            (if (zero? (hash-count new-threads_0))
              (delete (unsafe-place-local-ref cell.3$3) sleep-until_0 <)
              (insert
               (unsafe-place-local-ref cell.3$3)
               sleep-until_0
               new-threads_0
               <)))))))
   (lambda (a-sleep-until_0 b-sleep-until_0)
     (min* a-sleep-until_0 b-sleep-until_0))
   (lambda (sleep-until_0 timeout-at_0)
     (if sleep-until_0 (min sleep-until_0 timeout-at_0) timeout-at_0))
   (lambda (sleep-until_0) sleep-until_0)))
(define effect_2775
  (begin (void (current-sandman the-default-sandman)) (void)))
(define distant-future
  (lambda () (+ (current-inexact-monotonic-milliseconds) 31536000000.0)))
(define current-atomic (make-pthread-parameter 0))
(define current-thread/in-racket (make-pthread-parameter #f))
(define 1/current-future (make-pthread-parameter #f))
(define in-racket-thread? (lambda () (if (current-thread/in-racket) #t #f)))
(define in-future-thread? (lambda () (not (current-thread/in-racket))))
(define start-uninterruptible
  (lambda () (current-atomic (fx+ (current-atomic) 1))))
(define end-uninterruptible (lambda () (end-atomic/no-barrier-exit)))
(define start-atomic
  (lambda ()
    (begin (future-barrier) (current-atomic (fx+ (current-atomic) 1)))))
(define end-atomic
  (lambda ()
    (let ((n_0 (fx- (current-atomic) 1)))
      (if (fx= n_0 0)
        (begin
          (if (eq? 0 (end-atomic-callback))
            (current-atomic n_0)
            (do-end-atomic-callback))
          (future-barrier-exit))
        (if (fx< n_0 0) (bad-end-atomic) (current-atomic n_0))))))
(define end-atomic/no-barrier-exit
  (lambda ()
    (let ((n_0 (fx- (current-atomic) 1)))
      (if (fx= n_0 0)
        (if (eq? 0 (end-atomic-callback))
          (current-atomic n_0)
          (do-end-atomic-callback))
        (if (fx< n_0 0) (bad-end-atomic) (current-atomic n_0))))))
(define abort-atomic
  (lambda () (begin (current-atomic 0) (end-atomic-callback 0))))
(define do-end-atomic-callback
  (lambda ()
    (let ((cbs_0 (end-atomic-callback)))
      (begin
        (end-atomic-callback 0)
        (current-atomic 0)
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda (cbs_1)
              (if (eq? cbs_1 0)
                (void)
                (begin (|#%app| (car cbs_1)) (loop_0 (cdr cbs_1))))))))
         (loop_0 cbs_0))))))
(define bad-end-atomic
  (lambda () (|#%app| host:internal-error "not in atomic mode to end")))
(define start-atomic/no-gc-interrupts
  (lambda () (begin (start-atomic) (|#%app| host:disable-interrupts))))
(define end-atomic/no-gc-interrupts
  (lambda () (begin (|#%app| host:enable-interrupts) (end-atomic))))
(define start-uninterruptible/no-gc-interrupts
  (lambda ()
    (begin (start-uninterruptible) (|#%app| host:disable-interrupts))))
(define end-uninterruptible/no-gc-interrupts
  (lambda ()
    (begin (|#%app| host:enable-interrupts) (end-atomic/no-barrier-exit))))
(define in-atomic-mode? (lambda () (not (eqv? (current-atomic) 0))))
(define not-atomic-mode? (lambda () (eqv? (current-atomic) 0)))
(define future-barrier
  (lambda () (if (1/current-future) (|#%app| future-block-for-atomic) (void))))
(define future-barrier-exit
  (lambda ()
    (if (1/current-future) (|#%app| future-unblock-for-atomic) (void))))
(define end-atomic-callback (make-pthread-parameter 0))
(define add-end-atomic-callback!
  (lambda (cb_0)
    (begin
      (|#%app| host:disable-interrupts)
      (let ((all-cbs_0 (end-atomic-callback)))
        (begin
          (letrec*
           ((loop_0
             (|#%name|
              loop
              (lambda (cbs_0)
                (if (eq? cbs_0 0)
                  (end-atomic-callback (cons cb_0 all-cbs_0))
                  (if (eq? (car cbs_0) cb_0) (void) (loop_0 (cdr cbs_0))))))))
           (loop_0 all-cbs_0))
          (|#%app| host:enable-interrupts))))))
(define flush-end-atomic-callbacks! (lambda () (end-atomic-callback 0)))
(define future-block-for-atomic (lambda () (void)))
(define future-unblock-for-atomic (lambda () (void)))
(define set-future-block!
  (lambda (block_0 unblock_0)
    (begin
      (set! future-block-for-atomic block_0)
      (set! future-unblock-for-atomic unblock_0))))
(define finish_2546
  (make-struct-type-install-properties
   '(schedule-info)
   2
   0
   #f
   null
   (current-inspector)
   #f
   '()
   #f
   'schedule-info))
(define struct:schedule-info
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'schedule-info
   #f
   (|#%nongenerative-uid| schedule-info)
   #f
   #f
   '(2 . 3)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2462 (finish_2546 struct:schedule-info))
(define schedule-info1.1
  (|#%name|
   schedule-info
   (record-constructor
    (make-record-constructor-descriptor struct:schedule-info #f #f))))
(define schedule-info?_2650
  (|#%name| schedule-info? (record-predicate struct:schedule-info)))
(define schedule-info?
  (|#%name|
   schedule-info?
   (lambda (v)
     (if (schedule-info?_2650 v)
       #t
       ($value
        (if (impersonator? v)
          (schedule-info?_2650 (impersonator-val v))
          #f))))))
(define schedule-info-did-work?_2393
  (|#%name| schedule-info-did-work? (record-accessor struct:schedule-info 0)))
(define schedule-info-did-work?
  (|#%name|
   schedule-info-did-work?
   (lambda (s)
     (if (schedule-info?_2650 s)
       (schedule-info-did-work?_2393 s)
       ($value
        (impersonate-ref
         schedule-info-did-work?_2393
         struct:schedule-info
         0
         s
         'did-work?))))))
(define schedule-info-exts_2787
  (|#%name| schedule-info-exts (record-accessor struct:schedule-info 1)))
(define schedule-info-exts
  (|#%name|
   schedule-info-exts
   (lambda (s)
     (if (schedule-info?_2650 s)
       (schedule-info-exts_2787 s)
       ($value
        (impersonate-ref
         schedule-info-exts_2787
         struct:schedule-info
         1
         s
         'exts))))))
(define set-schedule-info-did-work?!_2489
  (|#%name|
   set-schedule-info-did-work?!
   (record-mutator struct:schedule-info 0)))
(define set-schedule-info-did-work?!
  (|#%name|
   set-schedule-info-did-work?!
   (lambda (s v)
     (if (schedule-info?_2650 s)
       (set-schedule-info-did-work?!_2489 s v)
       ($value
        (impersonate-set!
         set-schedule-info-did-work?!_2489
         struct:schedule-info
         0
         0
         s
         v
         'did-work?))))))
(define set-schedule-info-exts!_2592
  (|#%name| set-schedule-info-exts! (record-mutator struct:schedule-info 1)))
(define set-schedule-info-exts!
  (|#%name|
   set-schedule-info-exts!
   (lambda (s v)
     (if (schedule-info?_2650 s)
       (set-schedule-info-exts!_2592 s v)
       ($value
        (impersonate-set!
         set-schedule-info-exts!_2592
         struct:schedule-info
         1
         1
         s
         v
         'exts))))))
(define make-schedule-info.1
  (|#%name|
   make-schedule-info
   (lambda (did-work?2_0) (schedule-info1.1 did-work?2_0 #f))))
(define schedule-info-current-exts
  (case-lambda
   ((sched-info_0) (schedule-info-exts sched-info_0))
   ((sched-info_0 exts_0) (set-schedule-info-exts! sched-info_0 exts_0))))
(define schedule-info-add-timeout-at!
  (lambda (sched-info_0 timeout-at_0)
    (let ((exts_0 (schedule-info-exts sched-info_0)))
      (set-schedule-info-exts!
       sched-info_0
       (|#%app| (sandman-do-merge-timeout the-sandman) exts_0 timeout-at_0)))))
(define schedule-info-did-work!
  (lambda (sched-info_0) (set-schedule-info-did-work?! sched-info_0 #t)))
(define schedule-info-repoll?
  (lambda (sched-info_0)
    (let ((or-part_0 (schedule-info-did-work? sched-info_0)))
      (if or-part_0 or-part_0 (schedule-info-exts sched-info_0)))))
(define-values
 (1/prop:evt primary-evt? primary-evt-ref)
 (make-struct-type-property
  'evt
  (lambda (v_0 info_0)
    (if (poller? v_0)
      v_0
      (if (1/evt? v_0)
        v_0
        (if (if (procedure? v_0) (procedure-arity-includes? v_0 1) #f)
          v_0
          (if (exact-nonnegative-integer? v_0)
            (let ((init-count_0 (cadr info_0)))
              (begin
                (if (< v_0 init-count_0)
                  (void)
                  (raise-arguments-error
                   'guard-for-prop:evt
                   "index for immutable field >= initialized-field count"
                   "index"
                   v_0
                   "initialized-field count"
                   init-count_0))
                (if (memv v_0 (list-ref info_0 5))
                  (void)
                  (raise-arguments-error
                   'guard-for-prop:evt
                   "field index not declared immutable"
                   "field index"
                   v_0))
                (selector-prop-evt-value1.1
                 (make-struct-field-accessor (list-ref info_0 3) v_0))))
            (raise-argument-error
             'guard-for-prop:evt
             "(or/c evt? (procedure-arity-includes/c 1) exact-nonnegative-integer?)"
             v_0))))))))
(define finish_2832
  (make-struct-type-install-properties
   '(selector-prop-evt-value)
   1
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0)
   #f
   'selector-prop-evt-value))
(define struct:selector-prop-evt-value
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'selector-prop-evt-value
   #f
   (|#%nongenerative-uid| selector-prop-evt-value)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2735 (finish_2832 struct:selector-prop-evt-value))
(define selector-prop-evt-value1.1
  (|#%name|
   selector-prop-evt-value
   (record-constructor
    (make-record-constructor-descriptor
     struct:selector-prop-evt-value
     #f
     #f))))
(define selector-prop-evt-value?
  (|#%name|
   selector-prop-evt-value?
   (record-predicate struct:selector-prop-evt-value)))
(define selector-prop-evt-value-selector
  (|#%name|
   selector-prop-evt-value-selector
   (record-accessor struct:selector-prop-evt-value 0)))
(define-values
 (prop:secondary-evt secondary-evt? secondary-evt-ref)
 (make-struct-type-property 'secondary-evt))
(define 1/evt?
  (|#%name|
   evt?
   (lambda (v_0)
     (let ((or-part_0 (primary-evt? v_0)))
       (if or-part_0 or-part_0 (secondary-evt? v_0))))))
(define finish_2870
  (make-struct-type-install-properties
   '(poller)
   1
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0)
   #f
   'poller))
(define struct:poller
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'poller
   #f
   (|#%nongenerative-uid| poller)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2545 (finish_2870 struct:poller))
(define poller2.1
  (|#%name|
   poller
   (record-constructor
    (make-record-constructor-descriptor struct:poller #f #f))))
(define poller? (|#%name| poller? (record-predicate struct:poller)))
(define poller-proc (|#%name| poller-proc (record-accessor struct:poller 0)))
(define finish_2555
  (make-struct-type-install-properties
   '(poll-ctx)
   4
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1 2)
   #f
   'poll-ctx))
(define struct:poll-ctx
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'poll-ctx
   #f
   (|#%nongenerative-uid| poll-ctx)
   #f
   #f
   '(4 . 8)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2667 (finish_2555 struct:poll-ctx))
(define poll-ctx3.1
  (|#%name|
   poll-ctx
   (record-constructor
    (make-record-constructor-descriptor struct:poll-ctx #f #f))))
(define poll-ctx? (|#%name| poll-ctx? (record-predicate struct:poll-ctx)))
(define poll-ctx-poll?
  (|#%name| poll-ctx-poll? (record-accessor struct:poll-ctx 0)))
(define poll-ctx-select-proc
  (|#%name| poll-ctx-select-proc (record-accessor struct:poll-ctx 1)))
(define poll-ctx-sched-info
  (|#%name| poll-ctx-sched-info (record-accessor struct:poll-ctx 2)))
(define poll-ctx-incomplete?
  (|#%name| poll-ctx-incomplete? (record-accessor struct:poll-ctx 3)))
(define set-poll-ctx-incomplete?!
  (|#%name| set-poll-ctx-incomplete?! (record-mutator struct:poll-ctx 3)))
(define finish_2483
  (make-struct-type-install-properties
   '(never-evt)
   0
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '()
   #f
   'never-evt))
(define struct:never-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'never-evt
   #f
   (|#%nongenerative-uid| never-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2483 'proc)
   (finish_2483 'arity)
   #f
   |#%system-inspector|))
(define effect_2474 (finish_2483 struct:never-evt))
(define never-evt4.1
  (|#%name|
   never-evt
   (record-constructor
    (make-record-constructor-descriptor struct:never-evt #f #f))))
(define never-evt?_1958
  (|#%name| never-evt? (record-predicate struct:never-evt)))
(define never-evt?
  (|#%name|
   never-evt?
   (lambda (v)
     (if (never-evt?_1958 v)
       #t
       ($value
        (if (impersonator? v) (never-evt?_1958 (impersonator-val v)) #f))))))
(define the-never-evt (never-evt4.1))
(define finish_2218
  (make-struct-type-install-properties
   '(always-evt)
   0
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values (list self_0) #f)))))
   (current-inspector)
   #f
   '()
   #f
   'always-evt))
(define struct:always-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'always-evt
   #f
   (|#%nongenerative-uid| always-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2218 'proc)
   (finish_2218 'arity)
   #f
   |#%system-inspector|))
(define effect_2333 (finish_2218 struct:always-evt))
(define always-evt5.1
  (|#%name|
   always-evt
   (record-constructor
    (make-record-constructor-descriptor struct:always-evt #f #f))))
(define always-evt?_2466
  (|#%name| always-evt? (record-predicate struct:always-evt)))
(define always-evt?
  (|#%name|
   always-evt?
   (lambda (v)
     (if (always-evt?_2466 v)
       #t
       ($value
        (if (impersonator? v) (always-evt?_2466 (impersonator-val v)) #f))))))
(define the-always-evt (always-evt5.1))
(define finish_2449
  (make-struct-type-install-properties
   '(async-evt)
   0
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '()
   #f
   'async-evt))
(define struct:async-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'async-evt
   #f
   (|#%nongenerative-uid| async-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2449 'proc)
   (finish_2449 'arity)
   #f
   |#%system-inspector|))
(define effect_2210 (finish_2449 struct:async-evt))
(define async-evt6.1
  (|#%name|
   async-evt
   (record-constructor
    (make-record-constructor-descriptor struct:async-evt #f #f))))
(define async-evt?_2619
  (|#%name| async-evt? (record-predicate struct:async-evt)))
(define async-evt?
  (|#%name|
   async-evt?
   (lambda (v)
     (if (async-evt?_2619 v)
       #t
       ($value
        (if (impersonator? v) (async-evt?_2619 (impersonator-val v)) #f))))))
(define the-async-evt (async-evt6.1))
(define finish_3384
  (make-struct-type-install-properties
   '(evt)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'wrap-evt))
(define struct:wrap-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'evt
   #f
   (|#%nongenerative-uid| evt)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_3384 'proc)
   (finish_3384 'arity)
   #f
   |#%system-inspector|))
(define effect_2815 (finish_3384 struct:wrap-evt))
(define wrap-evt7.1
  (|#%name|
   wrap-evt
   (record-constructor
    (make-record-constructor-descriptor struct:wrap-evt #f #f))))
(define wrap-evt?_2747 (|#%name| evt? (record-predicate struct:wrap-evt)))
(define wrap-evt?
  (|#%name|
   evt?
   (lambda (v)
     (if (wrap-evt?_2747 v)
       #t
       ($value
        (if (impersonator? v) (wrap-evt?_2747 (impersonator-val v)) #f))))))
(define wrap-evt-evt_2872
  (|#%name| evt-evt (record-accessor struct:wrap-evt 0)))
(define wrap-evt-evt
  (|#%name|
   evt-evt
   (lambda (s)
     (if (wrap-evt?_2747 s)
       (wrap-evt-evt_2872 s)
       ($value
        (impersonate-ref wrap-evt-evt_2872 struct:wrap-evt 0 s 'evt))))))
(define wrap-evt-wrap_3005
  (|#%name| evt-wrap (record-accessor struct:wrap-evt 1)))
(define wrap-evt-wrap
  (|#%name|
   evt-wrap
   (lambda (s)
     (if (wrap-evt?_2747 s)
       (wrap-evt-wrap_3005 s)
       ($value
        (impersonate-ref wrap-evt-wrap_3005 struct:wrap-evt 1 s 'wrap))))))
(define finish_2655
  (make-struct-type-install-properties
   '(handle-evt)
   0
   0
   struct:wrap-evt
   null
   (current-inspector)
   #f
   '()
   #f
   'handle-evt))
(define struct:handle-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'handle-evt
   struct:wrap-evt
   (|#%nongenerative-uid| handle-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2655 'proc)
   (finish_2655 'arity)
   #f
   |#%system-inspector|))
(define effect_3118 (finish_2655 struct:handle-evt))
(define handle-evt8.1
  (|#%name|
   handle-evt
   (record-constructor
    (make-record-constructor-descriptor struct:handle-evt #f #f))))
(define handle-evt?$1_2894
  (|#%name| handle-evt? (record-predicate struct:handle-evt)))
(define handle-evt?$1
  (|#%name|
   handle-evt?
   (lambda (v)
     (if (handle-evt?$1_2894 v)
       #t
       ($value
        (if (impersonator? v)
          (handle-evt?$1_2894 (impersonator-val v))
          #f))))))
(define finish_3332
  (make-struct-type-install-properties
   '(control-state-evt)
   5
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '(0 1 2 3 4)
   #f
   'control-state-evt))
(define struct:control-state-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'control-state-evt
   #f
   (|#%nongenerative-uid| control-state-evt)
   #f
   #f
   '(5 . 0)
   'make-struct-type
   (finish_3332 'proc)
   (finish_3332 'arity)
   #f
   |#%system-inspector|))
(define effect_3002 (finish_3332 struct:control-state-evt))
(define control-state-evt9.1
  (|#%name|
   control-state-evt
   (record-constructor
    (make-record-constructor-descriptor struct:control-state-evt #f #f))))
(define control-state-evt?_2384
  (|#%name| control-state-evt? (record-predicate struct:control-state-evt)))
(define control-state-evt?
  (|#%name|
   control-state-evt?
   (lambda (v)
     (if (control-state-evt?_2384 v)
       #t
       ($value
        (if (impersonator? v)
          (control-state-evt?_2384 (impersonator-val v))
          #f))))))
(define control-state-evt-evt_2775
  (|#%name|
   control-state-evt-evt
   (record-accessor struct:control-state-evt 0)))
(define control-state-evt-evt
  (|#%name|
   control-state-evt-evt
   (lambda (s)
     (if (control-state-evt?_2384 s)
       (control-state-evt-evt_2775 s)
       ($value
        (impersonate-ref
         control-state-evt-evt_2775
         struct:control-state-evt
         0
         s
         'evt))))))
(define control-state-evt-wrap-proc_2332
  (|#%name|
   control-state-evt-wrap-proc
   (record-accessor struct:control-state-evt 1)))
(define control-state-evt-wrap-proc
  (|#%name|
   control-state-evt-wrap-proc
   (lambda (s)
     (if (control-state-evt?_2384 s)
       (control-state-evt-wrap-proc_2332 s)
       ($value
        (impersonate-ref
         control-state-evt-wrap-proc_2332
         struct:control-state-evt
         1
         s
         'wrap-proc))))))
(define control-state-evt-interrupt-proc_2271
  (|#%name|
   control-state-evt-interrupt-proc
   (record-accessor struct:control-state-evt 2)))
(define control-state-evt-interrupt-proc
  (|#%name|
   control-state-evt-interrupt-proc
   (lambda (s)
     (if (control-state-evt?_2384 s)
       (control-state-evt-interrupt-proc_2271 s)
       ($value
        (impersonate-ref
         control-state-evt-interrupt-proc_2271
         struct:control-state-evt
         2
         s
         'interrupt-proc))))))
(define control-state-evt-abandon-proc_2780
  (|#%name|
   control-state-evt-abandon-proc
   (record-accessor struct:control-state-evt 3)))
(define control-state-evt-abandon-proc
  (|#%name|
   control-state-evt-abandon-proc
   (lambda (s)
     (if (control-state-evt?_2384 s)
       (control-state-evt-abandon-proc_2780 s)
       ($value
        (impersonate-ref
         control-state-evt-abandon-proc_2780
         struct:control-state-evt
         3
         s
         'abandon-proc))))))
(define control-state-evt-retry-proc_2119
  (|#%name|
   control-state-evt-retry-proc
   (record-accessor struct:control-state-evt 4)))
(define control-state-evt-retry-proc
  (|#%name|
   control-state-evt-retry-proc
   (lambda (s)
     (if (control-state-evt?_2384 s)
       (control-state-evt-retry-proc_2119 s)
       ($value
        (impersonate-ref
         control-state-evt-retry-proc_2119
         struct:control-state-evt
         4
         s
         'retry-proc))))))
(define finish_2343
  (make-struct-type-install-properties
   '(evt)
   1
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '(0)
   #f
   'poll-guard-evt))
(define struct:poll-guard-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'evt
   #f
   (|#%nongenerative-uid| evt)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2343 'proc)
   (finish_2343 'arity)
   #f
   |#%system-inspector|))
(define effect_2169 (finish_2343 struct:poll-guard-evt))
(define poll-guard-evt10.1
  (|#%name|
   poll-guard-evt
   (record-constructor
    (make-record-constructor-descriptor struct:poll-guard-evt #f #f))))
(define poll-guard-evt?_2462
  (|#%name| evt? (record-predicate struct:poll-guard-evt)))
(define poll-guard-evt?
  (|#%name|
   evt?
   (lambda (v)
     (if (poll-guard-evt?_2462 v)
       #t
       ($value
        (if (impersonator? v)
          (poll-guard-evt?_2462 (impersonator-val v))
          #f))))))
(define poll-guard-evt-proc_2498
  (|#%name| evt-proc (record-accessor struct:poll-guard-evt 0)))
(define poll-guard-evt-proc
  (|#%name|
   evt-proc
   (lambda (s)
     (if (poll-guard-evt?_2462 s)
       (poll-guard-evt-proc_2498 s)
       ($value
        (impersonate-ref
         poll-guard-evt-proc_2498
         struct:poll-guard-evt
         0
         s
         'proc))))))
(define finish_2902
  (make-struct-type-install-properties
   '(evt)
   1
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '(0)
   #f
   'choice-evt))
(define struct:choice-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'evt
   #f
   (|#%nongenerative-uid| evt)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2902 'proc)
   (finish_2902 'arity)
   #f
   |#%system-inspector|))
(define effect_2613 (finish_2902 struct:choice-evt))
(define choice-evt11.1
  (|#%name|
   choice-evt
   (record-constructor
    (make-record-constructor-descriptor struct:choice-evt #f #f))))
(define choice-evt?_3069 (|#%name| evt? (record-predicate struct:choice-evt)))
(define choice-evt?
  (|#%name|
   evt?
   (lambda (v)
     (if (choice-evt?_3069 v)
       #t
       ($value
        (if (impersonator? v) (choice-evt?_3069 (impersonator-val v)) #f))))))
(define choice-evt-evts_2883
  (|#%name| evt-evts (record-accessor struct:choice-evt 0)))
(define choice-evt-evts
  (|#%name|
   evt-evts
   (lambda (s)
     (if (choice-evt?_3069 s)
       (choice-evt-evts_2883 s)
       ($value
        (impersonate-ref choice-evt-evts_2883 struct:choice-evt 0 s 'evts))))))
(define-values
 (impersonator-prop:evt evt-impersonator? evt-impersonator-ref)
 (make-impersonator-property 'evt-impersonator))
(define evt-impersonator-target
  (lambda (evt_0)
    (if (|#%app| evt-impersonator? evt_0)
      (let ((new-evt_0
             (call-with-continuation-barrier
              (lambda ()
                (|#%app| (|#%app| evt-impersonator-ref evt_0) evt_0)))))
        (evt-impersonator-target (wrap-evt-evt new-evt_0)))
      evt_0)))
(define evt-poll
  (lambda (evt_0 poll-ctx_0)
    (let ((v_0
           (if (|#%app| evt-impersonator? evt_0)
             (|#%app| evt-impersonator-ref evt_0)
             (if (primary-evt? evt_0)
               (primary-evt-ref evt_0)
               (secondary-evt-ref evt_0)))))
      (let ((v_1
             (if (selector-prop-evt-value? v_0)
               (|#%app| (selector-prop-evt-value-selector v_0) evt_0)
               v_0)))
        (if (procedure? v_1)
          (values
           #f
           (delayed-poll12.1
            (lambda ()
              (let ((v_2
                     (call-with-continuation-barrier
                      (lambda () (|#%app| v_1 evt_0)))))
                (begin
                  (let ((sched-info_0 (poll-ctx-sched-info poll-ctx_0)))
                    (set-schedule-info-did-work?! sched-info_0 #t))
                  (if (1/evt? v_2)
                    v_2
                    (if (poller? v_2)
                      (poller-evt13.1 v_2)
                      (wrap-evt7.1 the-always-evt (lambda (v_3) evt_0)))))))))
          (if (poller? v_1)
            (|#%app| (poller-proc v_1) evt_0 poll-ctx_0)
            (if (1/evt? v_1) (values #f v_1) (values #f the-never-evt))))))))
(define finish_2153
  (make-struct-type-install-properties
   '(delayed-poll)
   1
   0
   #f
   (list
    (cons prop:authentic #t)
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '(0)
   #f
   'delayed-poll))
(define struct:delayed-poll
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'delayed-poll
   #f
   (|#%nongenerative-uid| delayed-poll)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2153 'proc)
   (finish_2153 'arity)
   #f
   |#%system-inspector|))
(define effect_2263 (finish_2153 struct:delayed-poll))
(define delayed-poll12.1
  (|#%name|
   delayed-poll
   (record-constructor
    (make-record-constructor-descriptor struct:delayed-poll #f #f))))
(define delayed-poll?
  (|#%name| delayed-poll? (record-predicate struct:delayed-poll)))
(define delayed-poll-resume
  (|#%name| delayed-poll-resume (record-accessor struct:delayed-poll 0)))
(define finish_2235
  (make-struct-type-install-properties
   '(poller-evt)
   1
   0
   #f
   (list (cons 1/prop:evt 0))
   (current-inspector)
   #f
   '(0)
   #f
   'poller-evt))
(define struct:poller-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'poller-evt
   #f
   (|#%nongenerative-uid| poller-evt)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2235 'proc)
   (finish_2235 'arity)
   #f
   |#%system-inspector|))
(define effect_2260 (finish_2235 struct:poller-evt))
(define poller-evt13.1
  (|#%name|
   poller-evt
   (record-constructor
    (make-record-constructor-descriptor struct:poller-evt #f #f))))
(define poller-evt?_2710
  (|#%name| poller-evt? (record-predicate struct:poller-evt)))
(define poller-evt?
  (|#%name|
   poller-evt?
   (lambda (v)
     (if (poller-evt?_2710 v)
       #t
       ($value
        (if (impersonator? v) (poller-evt?_2710 (impersonator-val v)) #f))))))
(define poller-evt-poller_2477
  (|#%name| poller-evt-poller (record-accessor struct:poller-evt 0)))
(define poller-evt-poller
  (|#%name|
   poller-evt-poller
   (lambda (s)
     (if (poller-evt?_2710 s)
       (poller-evt-poller_2477 s)
       ($value
        (impersonate-ref
         poller-evt-poller_2477
         struct:poller-evt
         0
         s
         'poller))))))
(define-values
 (prop:waiter waiter? waiter-ref)
 (make-struct-type-property 'waiter))
(define finish_2743
  (make-struct-type-install-properties
   '(waiter-methods)
   2
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1)
   #f
   'waiter-methods))
(define struct:waiter-methods
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'waiter-methods
   #f
   (|#%nongenerative-uid| waiter-methods)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2191 (finish_2743 struct:waiter-methods))
(define waiter-methods1.1
  (|#%name|
   waiter-methods
   (record-constructor
    (make-record-constructor-descriptor struct:waiter-methods #f #f))))
(define waiter-methods?
  (|#%name| waiter-methods? (record-predicate struct:waiter-methods)))
(define waiter-methods-suspend
  (|#%name| waiter-methods-suspend (record-accessor struct:waiter-methods 0)))
(define waiter-methods-resume
  (|#%name| waiter-methods-resume (record-accessor struct:waiter-methods 1)))
(define make-waiter-methods.1
  (|#%name|
   make-waiter-methods
   (lambda (resume!3_0 suspend!2_0)
     (waiter-methods1.1 suspend!2_0 resume!3_0))))
(define waiter-resume!
  (lambda (w_0 s_0)
    (|#%app| (waiter-methods-resume (waiter-ref w_0)) w_0 s_0)))
(define waiter-suspend!
  (lambda (w_0 interrupt-cb_0)
    (|#%app| (waiter-methods-suspend (waiter-ref w_0)) w_0 interrupt-cb_0)))
(define finish_1876
  (make-struct-type-install-properties
   '(select-waiter)
   1
   0
   #f
   (list
    (cons
     prop:waiter
     (let ((temp10_0
            (lambda args_0
              (|#%app|
               host:internal-error
               "should not suspend a select-waiter"))))
       (let ((temp11_0 (lambda (w_0 s_0) (|#%app| (select-waiter-proc w_0)))))
         (make-waiter-methods.1 temp11_0 temp10_0)))))
   (current-inspector)
   #f
   '(0)
   #f
   'select-waiter))
(define struct:select-waiter
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'select-waiter
   #f
   (|#%nongenerative-uid| select-waiter)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_1876 'proc)
   (finish_1876 'arity)
   #f
   |#%system-inspector|))
(define effect_2826 (finish_1876 struct:select-waiter))
(define select-waiter7.1
  (|#%name|
   select-waiter
   (record-constructor
    (make-record-constructor-descriptor struct:select-waiter #f #f))))
(define select-waiter?_2648
  (|#%name| select-waiter? (record-predicate struct:select-waiter)))
(define select-waiter?
  (|#%name|
   select-waiter?
   (lambda (v)
     (if (select-waiter?_2648 v)
       #t
       ($value
        (if (impersonator? v)
          (select-waiter?_2648 (impersonator-val v))
          #f))))))
(define select-waiter-proc_2543
  (|#%name| select-waiter-proc (record-accessor struct:select-waiter 0)))
(define select-waiter-proc
  (|#%name|
   select-waiter-proc
   (lambda (s)
     (if (select-waiter?_2648 s)
       (select-waiter-proc_2543 s)
       ($value
        (impersonate-ref
         select-waiter-proc_2543
         struct:select-waiter
         0
         s
         'proc))))))
(define cell.1$9 (unsafe-make-place-local (make-mutex)))
(define lock-custodians
  (lambda ()
    (begin
      (start-uninterruptible)
      (assert-push-lock-level! 'custodian)
      (mutex-acquire (unsafe-place-local-ref cell.1$9)))))
(define unlock-custodians
  (lambda ()
    (begin
      (mutex-release (unsafe-place-local-ref cell.1$9))
      (assert-pop-lock-level! 'custodian)
      (end-atomic/no-barrier-exit))))
(define init-custodian-lock!
  (lambda () (unsafe-place-local-set! cell.1$9 (make-mutex))))
(define finish_2853
  (make-struct-type-install-properties
   '(custodian)
   18
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1 17)
   #f
   'custodian))
(define struct:custodian
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'custodian
   #f
   (|#%nongenerative-uid| custodian)
   #f
   #f
   '(18 . 131068)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2161 (finish_2853 struct:custodian))
(define custodian1.1
  (|#%name|
   custodian
   (record-constructor
    (make-record-constructor-descriptor struct:custodian #f #f))))
(define 1/custodian? (|#%name| custodian? (record-predicate struct:custodian)))
(define custodian-children
  (|#%name| custodian-children (record-accessor struct:custodian 0)))
(define custodian-shut-down?-box
  (|#%name| custodian-shut-down?-box (record-accessor struct:custodian 1)))
(define custodian-shutdown-sema
  (|#%name| custodian-shutdown-sema (record-accessor struct:custodian 2)))
(define custodian-parent-reference
  (|#%name| custodian-parent-reference (record-accessor struct:custodian 3)))
(define custodian-self-reference
  (|#%name| custodian-self-reference (record-accessor struct:custodian 4)))
(define custodian-place
  (|#%name| custodian-place (record-accessor struct:custodian 5)))
(define custodian-memory-use
  (|#%name| custodian-memory-use (record-accessor struct:custodian 6)))
(define custodian-gc-roots
  (|#%name| custodian-gc-roots (record-accessor struct:custodian 7)))
(define custodian-limits
  (|#%name| custodian-limits (record-accessor struct:custodian 8)))
(define custodian-immediate-limit
  (|#%name| custodian-immediate-limit (record-accessor struct:custodian 9)))
(define custodian-immediate-suspend-limit
  (|#%name|
   custodian-immediate-suspend-limit
   (record-accessor struct:custodian 10)))
(define custodian-sync-futures?
  (|#%name| custodian-sync-futures? (record-accessor struct:custodian 11)))
(define custodian-post-shutdown
  (|#%name| custodian-post-shutdown (record-accessor struct:custodian 12)))
(define custodian-reason
  (|#%name| custodian-reason (record-accessor struct:custodian 13)))
(define custodian-paused?
  (|#%name| custodian-paused? (record-accessor struct:custodian 14)))
(define custodian-limit-state
  (|#%name| custodian-limit-state (record-accessor struct:custodian 15)))
(define custodian-memory-region
  (|#%name| custodian-memory-region (record-accessor struct:custodian 16)))
(define custodian-own-memory-region?
  (|#%name|
   custodian-own-memory-region?
   (record-accessor struct:custodian 17)))
(define set-custodian-shutdown-sema!
  (|#%name| set-custodian-shutdown-sema! (record-mutator struct:custodian 2)))
(define set-custodian-parent-reference!
  (|#%name|
   set-custodian-parent-reference!
   (record-mutator struct:custodian 3)))
(define set-custodian-self-reference!
  (|#%name| set-custodian-self-reference! (record-mutator struct:custodian 4)))
(define set-custodian-place!
  (|#%name| set-custodian-place! (record-mutator struct:custodian 5)))
(define set-custodian-memory-use!
  (|#%name| set-custodian-memory-use! (record-mutator struct:custodian 6)))
(define set-custodian-gc-roots!
  (|#%name| set-custodian-gc-roots! (record-mutator struct:custodian 7)))
(define set-custodian-limits!
  (|#%name| set-custodian-limits! (record-mutator struct:custodian 8)))
(define set-custodian-immediate-limit!
  (|#%name|
   set-custodian-immediate-limit!
   (record-mutator struct:custodian 9)))
(define set-custodian-immediate-suspend-limit!
  (|#%name|
   set-custodian-immediate-suspend-limit!
   (record-mutator struct:custodian 10)))
(define set-custodian-sync-futures?!
  (|#%name| set-custodian-sync-futures?! (record-mutator struct:custodian 11)))
(define set-custodian-post-shutdown!
  (|#%name| set-custodian-post-shutdown! (record-mutator struct:custodian 12)))
(define set-custodian-reason!
  (|#%name| set-custodian-reason! (record-mutator struct:custodian 13)))
(define set-custodian-paused?!
  (|#%name| set-custodian-paused?! (record-mutator struct:custodian 14)))
(define set-custodian-limit-state!
  (|#%name| set-custodian-limit-state! (record-mutator struct:custodian 15)))
(define set-custodian-memory-region!
  (|#%name| set-custodian-memory-region! (record-mutator struct:custodian 16)))
(define create-custodian
  (let ((create-custodian_0
         (|#%name|
          create-custodian
          (lambda (parent4_0 memory-region2_0 own-memory-region?3_0)
            (let ((memory-region_0
                   (if (eq? memory-region2_0 unsafe-undefined)
                     (if parent4_0 (custodian-memory-region parent4_0) 0)
                     memory-region2_0)))
              (let ((app_0 (|#%app| host:unsafe-make-weak-hasheq)))
                (custodian1.1
                 app_0
                 (box #f)
                 #f
                 #f
                 #f
                 #f
                 0
                 #f
                 null
                 #f
                 #f
                 #f
                 null
                 #f
                 #f
                 #f
                 memory-region_0
                 own-memory-region?3_0)))))))
    (case-lambda
     ((parent_0) (create-custodian_0 parent_0 unsafe-undefined #f))
     ((parent_0 memory-region_0 own-memory-region?3_0)
      (create-custodian_0 parent_0 memory-region_0 own-memory-region?3_0))
     ((parent_0 memory-region2_0)
      (create-custodian_0 parent_0 memory-region2_0 #f)))))
(define 1/custodian-shut-down?
  (|#%name|
   custodian-shut-down?
   (lambda (c_0)
     (begin
       (lock-custodians)
       (let ((shut-down?_0 (unsafe-unbox* (custodian-shut-down?-box c_0))))
         (begin (unlock-custodians) shut-down?_0))))))
(define set-custodian-shut-down!
  (lambda (c_0)
    (if (unsafe-box*-cas! (custodian-shut-down?-box c_0) #f #t)
      (void)
      (set-custodian-shut-down! c_0))))
(define custodian-shut-down?/other-pthread
  (lambda (c_0)
    (if (unsafe-box*-cas! (custodian-shut-down?-box c_0) #f #f)
      #f
      (if (unsafe-box*-cas! (custodian-shut-down?-box c_0) #t #t)
        #t
        (custodian-shut-down?/other-pthread c_0)))))
(define initial-place-root-custodian (create-custodian #f))
(define cell.2$4 (unsafe-make-place-local initial-place-root-custodian))
(define immutable-prefab-struct-key
  (lambda (v_0)
    (let ((k_0 (prefab-struct-key v_0)))
      (if k_0 (if (all-fields-immutable? k_0) k_0 #f) #f))))
(define all-fields-immutable?
  (lambda (k_0)
    (let ((or-part_0 (symbol? k_0)))
      (if or-part_0
        or-part_0
        (let ((or-part_1 (null? k_0)))
          (if or-part_1
            or-part_1
            (let ((rk_0 (cdr k_0)))
              (let ((rk_1
                     (if (if (pair? rk_0) (exact-integer? (car rk_0)) #f)
                       (cdr rk_0)
                       rk_0)))
                (let ((rk_2
                       (if (if (pair? rk_1) (pair? (car rk_1)) #f)
                         (if (zero? (caar rk_1))
                           (cdr rk_1)
                           (cons '#(1) (cdr rk_1)))
                         rk_1)))
                  (if (if (pair? rk_2) (vector? (car rk_2)) #f)
                    (if (zero? (vector-length (car rk_2)))
                      (all-fields-immutable? (cdr rk_2))
                      #f)
                    (all-fields-immutable? rk_2)))))))))))
(define-values
 (prop:place-message place-message? place-message-ref)
 (make-struct-type-property 'place-message))
(define finish_3006
  (make-struct-type-install-properties
   '(message-ized)
   1
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0)
   #f
   'message-ized))
(define struct:message-ized
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'message-ized
   #f
   (|#%nongenerative-uid| message-ized)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2995 (finish_3006 struct:message-ized))
(define message-ized1.1
  (|#%name|
   message-ized
   (record-constructor
    (make-record-constructor-descriptor struct:message-ized #f #f))))
(define message-ized?
  (|#%name| message-ized? (record-predicate struct:message-ized)))
(define message-ized-unmessage
  (|#%name| message-ized-unmessage (record-accessor struct:message-ized 0)))
(define pvector-table (primitive-table '|#%pvector|))
(define pvector?
  (if pvector-table (hash-ref pvector-table 'pvector?) (lambda (v_0) #f)))
(define pvector-cursor-start
  (if pvector-table (hash-ref pvector-table 'pvector-cursor-start) #f))
(define pvector-cursor-value
  (if pvector-table (hash-ref pvector-table 'pvector-cursor-value) #f))
(define pvector-cursor-next
  (if pvector-table (hash-ref pvector-table 'pvector-cursor-next) #f))
(define pvector-place-atomics?
  (if pvector-table (hash-ref pvector-table 'pvector-place-atomics? #f) #f))
(define allowed?.1
  (|#%name|
   allowed?
   (lambda (direct?2_0 v4_0)
     (letrec*
      ((loop_0
        (|#%name|
         loop
         (lambda (v_0 graph_0 direct?_0)
           (let ((or-part_0 (number? v_0)))
             (if or-part_0
               or-part_0
               (let ((or-part_1 (char? v_0)))
                 (if or-part_1
                   or-part_1
                   (let ((or-part_2 (boolean? v_0)))
                     (if or-part_2
                       or-part_2
                       (let ((or-part_3 (keyword? v_0)))
                         (if or-part_3
                           or-part_3
                           (let ((or-part_4 (void? v_0)))
                             (if or-part_4
                               or-part_4
                               (let ((or-part_5 (symbol? v_0)))
                                 (if or-part_5
                                   or-part_5
                                   (let ((or-part_6
                                          (if (let ((or-part_6 (string? v_0)))
                                                (if or-part_6
                                                  or-part_6
                                                  (bytes? v_0)))
                                            (let ((or-part_6 (not direct?_0)))
                                              (if or-part_6
                                                or-part_6
                                                (let ((or-part_7
                                                       (immutable? v_0)))
                                                  (if or-part_7
                                                    or-part_7
                                                    (if (bytes? v_0)
                                                      (place-shared? v_0)
                                                      #f)))))
                                            #f)))
                                     (if or-part_6
                                       or-part_6
                                       (let ((or-part_7 (null? v_0)))
                                         (if or-part_7
                                           or-part_7
                                           (let ((or-part_8
                                                  (if (pair? v_0)
                                                    (let ((or-part_8
                                                           (hash-ref
                                                            graph_0
                                                            v_0
                                                            #f)))
                                                      (if or-part_8
                                                        or-part_8
                                                        (let ((graph_1
                                                               (hash-set
                                                                graph_0
                                                                v_0
                                                                #t)))
                                                          (if (loop_0
                                                               (car v_0)
                                                               graph_1
                                                               direct?_0)
                                                            (loop_0
                                                             (cdr v_0)
                                                             graph_1
                                                             direct?_0)
                                                            #f))))
                                                    #f)))
                                             (if or-part_8
                                               or-part_8
                                               (let ((or-part_9
                                                      (if (box? v_0)
                                                        (if (let ((or-part_9
                                                                   (not
                                                                    direct?_0)))
                                                              (if or-part_9
                                                                or-part_9
                                                                (if (immutable?
                                                                     v_0)
                                                                  (not
                                                                   (impersonator?
                                                                    v_0))
                                                                  #f)))
                                                          (let ((or-part_9
                                                                 (hash-ref
                                                                  graph_0
                                                                  v_0
                                                                  #f)))
                                                            (if or-part_9
                                                              or-part_9
                                                              (let ((graph_1
                                                                     (hash-set
                                                                      graph_0
                                                                      v_0
                                                                      #t)))
                                                                (loop_0
                                                                 (unbox v_0)
                                                                 graph_1
                                                                 direct?_0))))
                                                          #f)
                                                        #f)))
                                                 (if or-part_9
                                                   or-part_9
                                                   (let ((or-part_10
                                                          (if (vector? v_0)
                                                            (if (let ((or-part_10
                                                                       (not
                                                                        direct?_0)))
                                                                  (if or-part_10
                                                                    or-part_10
                                                                    (if (immutable?
                                                                         v_0)
                                                                      (not
                                                                       (impersonator?
                                                                        v_0))
                                                                      #f)))
                                                              (let ((or-part_10
                                                                     (hash-ref
                                                                      graph_0
                                                                      v_0
                                                                      #f)))
                                                                (if or-part_10
                                                                  or-part_10
                                                                  (let ((graph_1
                                                                         (hash-set
                                                                          graph_0
                                                                          v_0
                                                                          #t)))
                                                                    (let ((vec_0
                                                                           v_0)
                                                                          (len_0
                                                                           (unsafe-vector-length
                                                                            v_0)))
                                                                      (letrec*
                                                                       ((for-loop_0
                                                                         (|#%name|
                                                                          for-loop
                                                                          (lambda (result_0
                                                                                   pos_0)
                                                                            (if (unsafe-fx<
                                                                                 pos_0
                                                                                 len_0)
                                                                              (let ((e_0
                                                                                     (unsafe-vector-ref
                                                                                      vec_0
                                                                                      pos_0)))
                                                                                (let ((result_1
                                                                                       (let ((result_1
                                                                                              (loop_0
                                                                                               e_0
                                                                                               graph_1
                                                                                               direct?_0)))
                                                                                         (values
                                                                                          result_1))))
                                                                                  (if (if (not
                                                                                           (let ((x_0
                                                                                                  (list
                                                                                                   e_0)))
                                                                                             (not
                                                                                              result_1)))
                                                                                        #t
                                                                                        #f)
                                                                                    (for-loop_0
                                                                                     result_1
                                                                                     (unsafe-fx+
                                                                                      1
                                                                                      pos_0))
                                                                                    result_1)))
                                                                              result_0)))))
                                                                       (for-loop_0
                                                                        #t
                                                                        0))))))
                                                              #f)
                                                            #f)))
                                                     (if or-part_10
                                                       or-part_10
                                                       (let ((or-part_11
                                                              (if (immutable-prefab-struct-key
                                                                   v_0)
                                                                (if (let ((or-part_11
                                                                           (not
                                                                            direct?_0)))
                                                                      (if or-part_11
                                                                        or-part_11
                                                                        (not
                                                                         (impersonator?
                                                                          v_0))))
                                                                  (let ((or-part_11
                                                                         (hash-ref
                                                                          graph_0
                                                                          v_0
                                                                          #f)))
                                                                    (if or-part_11
                                                                      or-part_11
                                                                      (let ((graph_1
                                                                             (hash-set
                                                                              graph_0
                                                                              v_0
                                                                              #t)))
                                                                        (let ((vec_0
                                                                               (struct->vector
                                                                                v_0)))
                                                                          (let ((vec_1
                                                                                 vec_0)
                                                                                (len_0
                                                                                 (unsafe-vector-length
                                                                                  vec_0)))
                                                                            (letrec*
                                                                             ((for-loop_0
                                                                               (|#%name|
                                                                                for-loop
                                                                                (lambda (result_0
                                                                                         pos_0)
                                                                                  (if (unsafe-fx<
                                                                                       pos_0
                                                                                       len_0)
                                                                                    (let ((e_0
                                                                                           (unsafe-vector-ref
                                                                                            vec_1
                                                                                            pos_0)))
                                                                                      (let ((result_1
                                                                                             (let ((result_1
                                                                                                    (loop_0
                                                                                                     e_0
                                                                                                     graph_1
                                                                                                     direct?_0)))
                                                                                               (values
                                                                                                result_1))))
                                                                                        (if (if (not
                                                                                                 (let ((x_0
                                                                                                        (list
                                                                                                         e_0)))
                                                                                                   (not
                                                                                                    result_1)))
                                                                                              #t
                                                                                              #f)
                                                                                          (for-loop_0
                                                                                           result_1
                                                                                           (unsafe-fx+
                                                                                            1
                                                                                            pos_0))
                                                                                          result_1)))
                                                                                    result_0)))))
                                                                             (for-loop_0
                                                                              #t
                                                                              0)))))))
                                                                  #f)
                                                                #f)))
                                                         (if or-part_11
                                                           or-part_11
                                                           (let ((or-part_12
                                                                  (if (hash?
                                                                       v_0)
                                                                    (if (let ((or-part_12
                                                                               (not
                                                                                direct?_0)))
                                                                          (if or-part_12
                                                                            or-part_12
                                                                            (if (immutable?
                                                                                 v_0)
                                                                              (not
                                                                               (impersonator?
                                                                                v_0))
                                                                              #f)))
                                                                      (let ((or-part_12
                                                                             (hash-ref
                                                                              graph_0
                                                                              v_0
                                                                              #f)))
                                                                        (if or-part_12
                                                                          or-part_12
                                                                          (let ((graph_1
                                                                                 (hash-set
                                                                                  graph_0
                                                                                  v_0
                                                                                  #t)))
                                                                            (letrec*
                                                                             ((for-loop_0
                                                                               (|#%name|
                                                                                for-loop
                                                                                (lambda (result_0
                                                                                         i_0)
                                                                                  (if i_0
                                                                                    (call-with-values
                                                                                     (lambda ()
                                                                                       (hash-iterate-key+value
                                                                                        v_0
                                                                                        i_0))
                                                                                     (lambda (k_0
                                                                                              v_1)
                                                                                       (let ((result_1
                                                                                              (let ((result_1
                                                                                                     (if (loop_0
                                                                                                          k_0
                                                                                                          graph_1
                                                                                                          direct?_0)
                                                                                                       (loop_0
                                                                                                        v_1
                                                                                                        graph_1
                                                                                                        direct?_0)
                                                                                                       #f)))
                                                                                                (values
                                                                                                 result_1))))
                                                                                         (if (if (not
                                                                                                  (let ((x_0
                                                                                                         (list
                                                                                                          k_0
                                                                                                          v_1)))
                                                                                                    (not
                                                                                                     result_1)))
                                                                                               #t
                                                                                               #f)
                                                                                           (for-loop_0
                                                                                            result_1
                                                                                            (hash-iterate-next
                                                                                             v_0
                                                                                             i_0))
                                                                                           result_1))))
                                                                                    result_0)))))
                                                                             (for-loop_0
                                                                              #t
                                                                              (hash-iterate-first
                                                                               v_0))))))
                                                                      #f)
                                                                    #f)))
                                                             (if or-part_12
                                                               or-part_12
                                                               (let ((or-part_13
                                                                      (if (|#%app|
                                                                           pvector?
                                                                           v_0)
                                                                        (if (not
                                                                             (impersonator?
                                                                              v_0))
                                                                          (let ((or-part_13
                                                                                 (hash-ref
                                                                                  graph_0
                                                                                  v_0
                                                                                  #f)))
                                                                            (if or-part_13
                                                                              or-part_13
                                                                              (let ((or-part_14
                                                                                     (if pvector-place-atomics?
                                                                                       (|#%app|
                                                                                        pvector-place-atomics?
                                                                                        v_0)
                                                                                       #f)))
                                                                                (if or-part_14
                                                                                  or-part_14
                                                                                  (let ((graph_1
                                                                                         (hash-set
                                                                                          graph_0
                                                                                          v_0
                                                                                          #t)))
                                                                                    (letrec*
                                                                                     ((elem-loop_0
                                                                                       (|#%name|
                                                                                        elem-loop
                                                                                        (lambda (cur_0)
                                                                                          (if (not
                                                                                               cur_0)
                                                                                            #t
                                                                                            (if (loop_0
                                                                                                 (|#%app|
                                                                                                  pvector-cursor-value
                                                                                                  cur_0)
                                                                                                 graph_1
                                                                                                 #t)
                                                                                              (elem-loop_0
                                                                                               (|#%app|
                                                                                                pvector-cursor-next
                                                                                                cur_0))
                                                                                              #f))))))
                                                                                     (elem-loop_0
                                                                                      (|#%app|
                                                                                       pvector-cursor-start
                                                                                       v_0
                                                                                       #f))))))))
                                                                          #f)
                                                                        #f)))
                                                                 (if or-part_13
                                                                   or-part_13
                                                                   (if (not
                                                                        direct?_0)
                                                                     (let ((or-part_14
                                                                            (cpointer?
                                                                             v_0)))
                                                                       (if or-part_14
                                                                         or-part_14
                                                                         (let ((or-part_15
                                                                                (if (let ((or-part_15
                                                                                           (fxvector?
                                                                                            v_0)))
                                                                                      (if or-part_15
                                                                                        or-part_15
                                                                                        (let ((or-part_16
                                                                                               (flvector?
                                                                                                v_0)))
                                                                                          (if or-part_16
                                                                                            or-part_16
                                                                                            (bytes?
                                                                                             v_0)))))
                                                                                  (place-shared?
                                                                                   v_0)
                                                                                  #f)))
                                                                           (if or-part_15
                                                                             or-part_15
                                                                             (if (place-message?
                                                                                  v_0)
                                                                               (if (|#%app|
                                                                                    (place-message-ref
                                                                                     v_0)
                                                                                    v_0)
                                                                                 #t
                                                                                 #f)
                                                                               #f)))))
                                                                     #f)))))))))))))))))))))))))))))))))
      (loop_0 v4_0 hash2610 direct?2_0)))))
(define place-message-allowed-direct? (lambda (v_0) (allowed?.1 #t v_0)))
(define 1/place-message-allowed?
  (|#%name| place-message-allowed? (lambda (v_0) (allowed?.1 #f v_0))))
(define message-ize
  (lambda (v_0 fail_0)
    (let ((graph_0 #f))
      (let ((used_0 #f))
        (let ((maybe-ph_0
               (|#%name|
                maybe-ph
                (lambda (ph_0 v_1 new-v_0)
                  (if (if used_0 (hash-ref used_0 ph_0 #f) #f)
                    (begin (placeholder-set! ph_0 new-v_0) ph_0)
                    (begin (hash-remove! graph_0 v_1) new-v_0))))))
          (let ((new-v_0
                 (letrec*
                  ((loop_0
                    (|#%name|
                     loop
                     (lambda (v_1)
                       (if (let ((or-part_0 (number? v_1)))
                             (if or-part_0
                               or-part_0
                               (let ((or-part_1 (char? v_1)))
                                 (if or-part_1
                                   or-part_1
                                   (let ((or-part_2 (boolean? v_1)))
                                     (if or-part_2
                                       or-part_2
                                       (let ((or-part_3 (keyword? v_1)))
                                         (if or-part_3
                                           or-part_3
                                           (let ((or-part_4 (void? v_1)))
                                             (if or-part_4
                                               or-part_4
                                               (let ((or-part_5 (symbol? v_1)))
                                                 (if or-part_5
                                                   or-part_5
                                                   (null? v_1)))))))))))))
                         v_1
                         (if (string? v_1)
                           (string->immutable-string v_1)
                           (if (bytes? v_1)
                             (if (place-shared? v_1)
                               v_1
                               (bytes->immutable-bytes v_1))
                             (if (if (|#%app| pvector? v_1)
                                   (if (not (impersonator? v_1))
                                     (allowed?.1 #t v_1)
                                     #f)
                                   #f)
                               v_1
                               (begin
                                 (if graph_0
                                   (void)
                                   (set! graph_0 (make-hasheq)))
                                 (let ((cond-val_0 (hash-ref graph_0 v_1 #f)))
                                   (if cond-val_0
                                     (begin
                                       (if used_0
                                         (void)
                                         (set! used_0 (make-hasheq)))
                                       (hash-set! used_0 cond-val_0 #t)
                                       cond-val_0)
                                     (if (pair? v_1)
                                       (let ((ph_0 (make-placeholder #f)))
                                         (begin
                                           (hash-set! graph_0 v_1 ph_0)
                                           (maybe-ph_0
                                            ph_0
                                            v_1
                                            (let ((app_0 (loop_0 (car v_1))))
                                              (cons
                                               app_0
                                               (loop_0 (cdr v_1)))))))
                                       (if (box? v_1)
                                         (let ((ph_0 (make-placeholder #f)))
                                           (begin
                                             (hash-set! graph_0 v_1 ph_0)
                                             (maybe-ph_0
                                              ph_0
                                              v_1
                                              (box (loop_0 (unbox v_1))))))
                                         (if (vector? v_1)
                                           (let ((ph_0 (make-placeholder #f)))
                                             (begin
                                               (hash-set! graph_0 v_1 ph_0)
                                               (maybe-ph_0
                                                ph_0
                                                v_1
                                                (let ((len_0
                                                       (vector-length v_1)))
                                                  (begin
                                                    (if (exact-nonnegative-integer?
                                                         len_0)
                                                      (void)
                                                      (1/raise-argument-error
                                                       'for/vector
                                                       "exact-nonnegative-integer?"
                                                       len_0))
                                                    (let ((v_2
                                                           (make-vector
                                                            len_0
                                                            0)))
                                                      (begin
                                                        (if (zero? len_0)
                                                          (void)
                                                          (let ((vec_0 v_1)
                                                                (len_1
                                                                 (unsafe-vector-length
                                                                  v_1)))
                                                            (letrec*
                                                             ((for-loop_0
                                                               (|#%name|
                                                                for-loop
                                                                (lambda (i_0
                                                                         pos_0)
                                                                  (if (unsafe-fx<
                                                                       pos_0
                                                                       len_1)
                                                                    (let ((e_0
                                                                           (unsafe-vector-ref
                                                                            vec_0
                                                                            pos_0)))
                                                                      (let ((i_1
                                                                             (let ((i_1
                                                                                    (begin
                                                                                      (unsafe-vector*-set!
                                                                                       v_2
                                                                                       i_0
                                                                                       (loop_0
                                                                                        e_0))
                                                                                      (unsafe-fx+
                                                                                       1
                                                                                       i_0))))
                                                                               (values
                                                                                i_1))))
                                                                        (if (if (not
                                                                                 (let ((x_0
                                                                                        (list
                                                                                         e_0)))
                                                                                   (unsafe-fx=
                                                                                    i_1
                                                                                    len_0)))
                                                                              #t
                                                                              #f)
                                                                          (for-loop_0
                                                                           i_1
                                                                           (unsafe-fx+
                                                                            1
                                                                            pos_0))
                                                                          i_1)))
                                                                    i_0)))))
                                                             (for-loop_0
                                                              0
                                                              0))))
                                                        v_2)))))))
                                           (let ((cond-val_1
                                                  (immutable-prefab-struct-key
                                                   v_1)))
                                             (if cond-val_1
                                               (let ((ph_0
                                                      (make-placeholder #f)))
                                                 (begin
                                                   (hash-set! graph_0 v_1 ph_0)
                                                   (maybe-ph_0
                                                    ph_0
                                                    v_1
                                                    (apply
                                                     make-prefab-struct
                                                     cond-val_1
                                                     (reverse$1
                                                      (call-with-values
                                                       (lambda ()
                                                         (unsafe-normalise-inputs
                                                          unsafe-vector-length
                                                          (struct->vector v_1)
                                                          1
                                                          #f
                                                          1))
                                                       (lambda (v*_0
                                                                start*_0
                                                                stop*_0
                                                                step*_0)
                                                         (letrec*
                                                          ((for-loop_0
                                                            (|#%name|
                                                             for-loop
                                                             (lambda (fold-var_0
                                                                      idx_0)
                                                               (if (unsafe-fx<
                                                                    idx_0
                                                                    stop*_0)
                                                                 (let ((e_0
                                                                        (unsafe-vector-ref
                                                                         v*_0
                                                                         idx_0)))
                                                                   (let ((fold-var_1
                                                                          (let ((fold-var_1
                                                                                 (cons
                                                                                  (loop_0
                                                                                   e_0)
                                                                                  fold-var_0)))
                                                                            (values
                                                                             fold-var_1))))
                                                                     (for-loop_0
                                                                      fold-var_1
                                                                      (unsafe-fx+
                                                                       idx_0
                                                                       1))))
                                                                 fold-var_0)))))
                                                          (for-loop_0
                                                           null
                                                           start*_0)))))))))
                                               (if (hash? v_1)
                                                 (let ((ph_0
                                                        (make-placeholder #f)))
                                                   (begin
                                                     (hash-set!
                                                      graph_0
                                                      v_1
                                                      ph_0)
                                                     (maybe-ph_0
                                                      ph_0
                                                      v_1
                                                      (let ((temp14_0
                                                             (lambda (k_0 v_2)
                                                               (let ((app_0
                                                                      (loop_0
                                                                       k_0)))
                                                                 (values
                                                                  app_0
                                                                  (loop_0
                                                                   v_2))))))
                                                        (hash-map/copy.1
                                                         'immutable
                                                         v_1
                                                         temp14_0)))))
                                                 (if (cpointer? v_1)
                                                   (ptr-add v_1 0)
                                                   (if (if (let ((or-part_0
                                                                  (fxvector?
                                                                   v_1)))
                                                             (if or-part_0
                                                               or-part_0
                                                               (flvector?
                                                                v_1)))
                                                         (place-shared? v_1)
                                                         #f)
                                                     v_1
                                                     (if (place-message? v_1)
                                                       (let ((make-unmessager_0
                                                              (|#%app|
                                                               (place-message-ref
                                                                v_1)
                                                               v_1)))
                                                         (if make-unmessager_0
                                                           (message-ized1.1
                                                            (|#%app|
                                                             make-unmessager_0))
                                                           (|#%app| fail_0)))
                                                       (|#%app|
                                                        fail_0)))))))))))))))))))))
                  (loop_0 v_0))))
            (message-ized1.1 new-v_0)))))))
(define un-message-ize
  (lambda (v_0)
    (if (message-ized? v_0)
      (make-reader-graph (do-un-message-ize (message-ized-unmessage v_0)))
      v_0)))
(define do-un-message-ize
  (lambda (v_0)
    (let ((graph_0 #f))
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (v_1)
            (if (placeholder? v_1)
              (let ((ph_0 (make-placeholder #f)))
                (begin
                  (if graph_0 (void) (set! graph_0 (make-hasheq)))
                  (let ((cond-val_0 (hash-ref graph_0 v_1 #f)))
                    (if cond-val_0
                      cond-val_0
                      (begin
                        (hash-set! graph_0 v_1 ph_0)
                        (placeholder-set! ph_0 (loop_0 (placeholder-get v_1)))
                        ph_0)))))
              (if (pair? v_1)
                (let ((app_0 (loop_0 (car v_1))))
                  (cons app_0 (loop_0 (cdr v_1))))
                (if (box? v_1)
                  (box-immutable (loop_0 (unbox v_1)))
                  (if (vector? v_1)
                    (vector->immutable-vector
                     (let ((len_0 (vector-length v_1)))
                       (begin
                         (if (exact-nonnegative-integer? len_0)
                           (void)
                           (1/raise-argument-error
                            'for/vector
                            "exact-nonnegative-integer?"
                            len_0))
                         (let ((v_2 (make-vector len_0 0)))
                           (begin
                             (if (zero? len_0)
                               (void)
                               (let ((vec_0 v_1)
                                     (len_1 (unsafe-vector-length v_1)))
                                 (letrec*
                                  ((for-loop_0
                                    (|#%name|
                                     for-loop
                                     (lambda (i_0 pos_0)
                                       (if (unsafe-fx< pos_0 len_1)
                                         (let ((e_0
                                                (unsafe-vector-ref
                                                 vec_0
                                                 pos_0)))
                                           (let ((i_1
                                                  (let ((i_1
                                                         (begin
                                                           (unsafe-vector*-set!
                                                            v_2
                                                            i_0
                                                            (loop_0 e_0))
                                                           (unsafe-fx+
                                                            1
                                                            i_0))))
                                                    (values i_1))))
                                             (if (if (not
                                                      (let ((x_0 (list e_0)))
                                                        (unsafe-fx=
                                                         i_1
                                                         len_0)))
                                                   #t
                                                   #f)
                                               (for-loop_0
                                                i_1
                                                (unsafe-fx+ 1 pos_0))
                                               i_1)))
                                         i_0)))))
                                  (for-loop_0 0 0))))
                             v_2)))))
                    (let ((cond-val_0 (immutable-prefab-struct-key v_1)))
                      (if cond-val_0
                        (apply
                         make-prefab-struct
                         cond-val_0
                         (reverse$1
                          (call-with-values
                           (lambda ()
                             (unsafe-normalise-inputs
                              unsafe-vector-length
                              (struct->vector v_1)
                              1
                              #f
                              1))
                           (lambda (v*_0 start*_0 stop*_0 step*_0)
                             (letrec*
                              ((for-loop_0
                                (|#%name|
                                 for-loop
                                 (lambda (fold-var_0 idx_0)
                                   (if (unsafe-fx< idx_0 stop*_0)
                                     (let ((e_0
                                            (unsafe-vector-ref v*_0 idx_0)))
                                       (let ((fold-var_1
                                              (let ((fold-var_1
                                                     (cons
                                                      (loop_0 e_0)
                                                      fold-var_0)))
                                                (values fold-var_1))))
                                         (for-loop_0
                                          fold-var_1
                                          (unsafe-fx+ idx_0 1))))
                                     fold-var_0)))))
                              (for-loop_0 null start*_0))))))
                        (if (hash? v_1)
                          (let ((temp17_0
                                 (lambda (k_0 v_2)
                                   (let ((app_0 (loop_0 k_0)))
                                     (values app_0 (loop_0 v_2))))))
                            (hash-map/copy.1 'immutable v_1 temp17_0))
                          (if (if (cpointer? v_1)
                                (if v_1 (not (bytes? v_1)) #f)
                                #f)
                            (ptr-add v_1 0)
                            (if (message-ized? v_1)
                              (|#%app| (message-ized-unmessage v_1))
                              v_1)))))))))))))
       (loop_0 v_0)))))
(define finish_2464
  (make-struct-type-install-properties
   '(place)
   21
   0
   #f
   (list
    (cons prop:authentic #t)
    (cons
     prop:place-message
     (lambda (self_0) (lambda () (lambda () (place-pch self_0)))))
    (cons 1/prop:evt 3)
    (cons host:prop:unsafe-authentic-override #t))
   (current-inspector)
   #f
   '(0 1 2 3 6 15)
   #f
   'place))
(define struct:place
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'place
   #f
   (|#%nongenerative-uid| place)
   #f
   #f
   '(21 . 2064304)
   'make-struct-type
   (finish_2464 'proc)
   (finish_2464 'arity)
   #f
   |#%system-inspector|))
(define effect_2619 (finish_2464 struct:place))
(define place1.1
  (|#%name|
   place
   (record-constructor
    (make-record-constructor-descriptor struct:place #f #f))))
(define 1/place? (|#%name| place? (record-predicate struct:place)))
(define place-parent (|#%name| place-parent (record-accessor struct:place 0)))
(define place-lock (|#%name| place-lock (record-accessor struct:place 1)))
(define place-activity-canary
  (|#%name| place-activity-canary (record-accessor struct:place 2)))
(define place-pch (|#%name| place-pch (record-accessor struct:place 3)))
(define place-result (|#%name| place-result (record-accessor struct:place 4)))
(define place-queued-result
  (|#%name| place-queued-result (record-accessor struct:place 5)))
(define place-custodian
  (|#%name| place-custodian (record-accessor struct:place 6)))
(define place-custodian-ref
  (|#%name| place-custodian-ref (record-accessor struct:place 7)))
(define place-host-thread
  (|#%name| place-host-thread (record-accessor struct:place 8)))
(define place-id (|#%name| place-id (record-accessor struct:place 9)))
(define place-host-roots
  (|#%name| place-host-roots (record-accessor struct:place 10)))
(define place-current-thread
  (|#%name| place-current-thread (record-accessor struct:place 11)))
(define place-post-shutdown
  (|#%name| place-post-shutdown (record-accessor struct:place 12)))
(define place-pumpers
  (|#%name| place-pumpers (record-accessor struct:place 13)))
(define place-pending-break
  (|#%name| place-pending-break (record-accessor struct:place 14)))
(define place-done-waiting
  (|#%name| place-done-waiting (record-accessor struct:place 15)))
(define place-wakeup-handle
  (|#%name| place-wakeup-handle (record-accessor struct:place 16)))
(define place-dequeue-semas
  (|#%name| place-dequeue-semas (record-accessor struct:place 17)))
(define place-future-scheduler
  (|#%name| place-future-scheduler (record-accessor struct:place 18)))
(define place-schedulers
  (|#%name| place-schedulers (record-accessor struct:place 19)))
(define place-active-parallel
  (|#%name| place-active-parallel (record-accessor struct:place 20)))
(define set-place-result!
  (|#%name| set-place-result! (record-mutator struct:place 4)))
(define set-place-queued-result!
  (|#%name| set-place-queued-result! (record-mutator struct:place 5)))
(define set-place-custodian-ref!
  (|#%name| set-place-custodian-ref! (record-mutator struct:place 7)))
(define set-place-host-thread!
  (|#%name| set-place-host-thread! (record-mutator struct:place 8)))
(define set-place-id! (|#%name| set-place-id! (record-mutator struct:place 9)))
(define set-place-host-roots!
  (|#%name| set-place-host-roots! (record-mutator struct:place 10)))
(define set-place-current-thread!
  (|#%name| set-place-current-thread! (record-mutator struct:place 11)))
(define set-place-post-shutdown!
  (|#%name| set-place-post-shutdown! (record-mutator struct:place 12)))
(define set-place-pumpers!
  (|#%name| set-place-pumpers! (record-mutator struct:place 13)))
(define set-place-pending-break!
  (|#%name| set-place-pending-break! (record-mutator struct:place 14)))
(define set-place-wakeup-handle!
  (|#%name| set-place-wakeup-handle! (record-mutator struct:place 16)))
(define set-place-dequeue-semas!
  (|#%name| set-place-dequeue-semas! (record-mutator struct:place 17)))
(define set-place-future-scheduler!
  (|#%name| set-place-future-scheduler! (record-mutator struct:place 18)))
(define set-place-schedulers!
  (|#%name| set-place-schedulers! (record-mutator struct:place 19)))
(define set-place-active-parallel!
  (|#%name| set-place-active-parallel! (record-mutator struct:place 20)))
(define make-place.1
  (|#%name|
   make-place
   (lambda (parent2_0 place-channel3_0 lock6_0 cust7_0)
     (let ((app_0 (box #f)))
       (let ((app_1 (|#%app| host:unsafe-make-hasheq)))
         (place1.1
          parent2_0
          lock6_0
          app_0
          place-channel3_0
          #f
          #f
          cust7_0
          #f
          #f
          0
          #f
          #f
          '()
          #f
          #f
          app_1
          #f
          '()
          #f
          (hasheq)
          0))))))
(define increment-place-parallel-count!
  (lambda (delta_0)
    (let ((p_0 (unsafe-place-local-ref cell.1$2)))
      (begin
        (mutex-acquire (place-lock p_0))
        (let ((n_0 (+ (place-active-parallel p_0) delta_0)))
          (begin
            (set-place-active-parallel! p_0 n_0)
            (mutex-release (place-lock p_0))
            (eqv? n_0 0)))))))
(define initial-place
  (let ((temp10_0 (make-mutex)))
    (let ((root-custodian11_0 (unsafe-place-local-ref cell.2$4)))
      (let ((temp10_1 temp10_0))
        (make-place.1 #f #f temp10_1 root-custodian11_0)))))
(define cell.1$2 (unsafe-make-place-local initial-place))
(define effect_2788
  (begin
    (void (set-custodian-place! initial-place-root-custodian initial-place))
    (void)))
(define effect_2183
  (begin
    (void
     (set-place-host-thread! initial-place (|#%app| host:get-initial-place)))
    (void)))
(define pre-poll-callbacks null)
(define unsafe-add-pre-poll-callback!
  (lambda (proc_0) (set! pre-poll-callbacks (cons proc_0 pre-poll-callbacks))))
(define call-pre-poll-external-callbacks
  (lambda ()
    (if (eq? (unsafe-place-local-ref cell.1$2) initial-place)
      (if (null? pre-poll-callbacks)
        (void)
        (begin
          (|#%app| host:disable-interrupts)
          (let ((l_0 pre-poll-callbacks))
            (begin
              (set! pre-poll-callbacks null)
              (|#%app| host:enable-interrupts)
              (let ((lst_0 (reverse$1 l_0)))
                (letrec*
                 ((for-loop_0
                   (|#%name|
                    for-loop
                    (lambda (lst_1)
                      (if (pair? lst_1)
                        (let ((cb_0 (unsafe-car lst_1)))
                          (let ((rest_0 (unsafe-cdr lst_1)))
                            (begin (|#%app| cb_0) (for-loop_0 rest_0))))
                        (values))))))
                 (for-loop_0 lst_0)))
              (void)))))
      (void))))
(define error-message->string
  (lambda (who_0 msg_0)
    (error-message->adjusted-string
     who_0
     'racket/primitive
     msg_0
     'racket/primitive)))
(define finish_2797
  (make-struct-type-install-properties
   '(semaphore)
   1
   0
   struct:queue
   (list
    (cons prop:authentic #t)
    (cons
     1/prop:evt
     (poller2.1
      (lambda (s_0 poll-ctx_0)
        (semaphore-wait/poll.1 #f unsafe-undefined s_0 s_0 poll-ctx_0))))
    (cons host:prop:unsafe-authentic-override #t))
   (current-inspector)
   #f
   '()
   #f
   'semaphore))
(define struct:semaphore
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'semaphore
   struct:queue
   (|#%nongenerative-uid| semaphore)
   #f
   #f
   '(1 . 1)
   'make-struct-type
   (finish_2797 'proc)
   (finish_2797 'arity)
   #f
   |#%system-inspector|))
(define effect_2927 (finish_2797 struct:semaphore))
(define semaphore1.1
  (|#%name|
   semaphore
   (record-constructor
    (make-record-constructor-descriptor struct:semaphore #f #f))))
(define 1/semaphore? (|#%name| semaphore? (record-predicate struct:semaphore)))
(define semaphore-count
  (|#%name| semaphore-count (record-accessor struct:semaphore 0)))
(define set-semaphore-count!
  (|#%name| set-semaphore-count! (record-mutator struct:semaphore 0)))
(define count-field-pos 2)
(define finish_2060
  (make-struct-type-install-properties
   '(custodian-accessible-semaphore)
   0
   0
   struct:semaphore
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'custodian-accessible-semaphore))
(define struct:custodian-accessible-semaphore
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'custodian-accessible-semaphore
   struct:semaphore
   (|#%nongenerative-uid| custodian-accessible-semaphore)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2060 'proc)
   (finish_2060 'arity)
   #f
   |#%system-inspector|))
(define effect_2665 (finish_2060 struct:custodian-accessible-semaphore))
(define custodian-accessible-semaphore2.1
  (|#%name|
   custodian-accessible-semaphore
   (record-constructor
    (make-record-constructor-descriptor
     struct:custodian-accessible-semaphore
     #f
     #f))))
(define custodian-accessible-semaphore?
  (|#%name|
   custodian-accessible-semaphore?
   (record-predicate struct:custodian-accessible-semaphore)))
(define finish_2448
  (make-struct-type-install-properties
   '(semaphore-peek-evt)
   1
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (sp_0 poll-ctx_0)
        (let ((temp20_0 (semaphore-peek-evt-sema sp_0)))
          (semaphore-wait/poll.1 #t sp_0 temp20_0 sp_0 poll-ctx_0))))))
   (current-inspector)
   #f
   '(0)
   #f
   'semaphore-peek-evt))
(define struct:semaphore-peek-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'semaphore-peek-evt
   #f
   (|#%nongenerative-uid| semaphore-peek-evt)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2448 'proc)
   (finish_2448 'arity)
   #f
   |#%system-inspector|))
(define effect_2414 (finish_2448 struct:semaphore-peek-evt))
(define semaphore-peek-evt3.1
  (|#%name|
   semaphore-peek-evt
   (record-constructor
    (make-record-constructor-descriptor struct:semaphore-peek-evt #f #f))))
(define 1/semaphore-peek-evt?_2396
  (|#%name| semaphore-peek-evt? (record-predicate struct:semaphore-peek-evt)))
(define 1/semaphore-peek-evt?
  (|#%name|
   semaphore-peek-evt?
   (lambda (v)
     (if (1/semaphore-peek-evt?_2396 v)
       #t
       ($value
        (if (impersonator? v)
          (1/semaphore-peek-evt?_2396 (impersonator-val v))
          #f))))))
(define semaphore-peek-evt-sema_2184
  (|#%name|
   semaphore-peek-evt-sema
   (record-accessor struct:semaphore-peek-evt 0)))
(define semaphore-peek-evt-sema
  (|#%name|
   semaphore-peek-evt-sema
   (lambda (s)
     (if (1/semaphore-peek-evt?_2396 s)
       (semaphore-peek-evt-sema_2184 s)
       ($value
        (impersonate-ref
         semaphore-peek-evt-sema_2184
         struct:semaphore-peek-evt
         0
         s
         'sema))))))
(define finish_2668
  (make-struct-type-install-properties
   '(semaphore-peek-select-waiter)
   0
   0
   struct:select-waiter
   null
   (current-inspector)
   #f
   '()
   #f
   'semaphore-peek-select-waiter))
(define struct:semaphore-peek-select-waiter
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'semaphore-peek-select-waiter
   struct:select-waiter
   (|#%nongenerative-uid| semaphore-peek-select-waiter)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2668 'proc)
   (finish_2668 'arity)
   #f
   |#%system-inspector|))
(define effect_2387 (finish_2668 struct:semaphore-peek-select-waiter))
(define semaphore-peek-select-waiter4.1
  (|#%name|
   semaphore-peek-select-waiter
   (record-constructor
    (make-record-constructor-descriptor
     struct:semaphore-peek-select-waiter
     #f
     #f))))
(define semaphore-peek-select-waiter?_2529
  (|#%name|
   semaphore-peek-select-waiter?
   (record-predicate struct:semaphore-peek-select-waiter)))
(define semaphore-peek-select-waiter?
  (|#%name|
   semaphore-peek-select-waiter?
   (lambda (v)
     (if (semaphore-peek-select-waiter?_2529 v)
       #t
       ($value
        (if (impersonator? v)
          (semaphore-peek-select-waiter?_2529 (impersonator-val v))
          #f))))))
(define 1/make-semaphore
  (let ((make-semaphore_0
         (|#%name|
          make-semaphore
          (lambda (init5_0)
            (begin
              (if (exact-nonnegative-integer? init5_0)
                (void)
                (raise-argument-error
                 'make-semaphore
                 "exact-nonnegative-integer?"
                 init5_0))
              (if (fixnum? init5_0)
                (void)
                (raise
                 (let ((app_0
                        (let ((msg_0
                               (string-append
                                "starting value "
                                (number->string init5_0)
                                " is too large")))
                          (error-message->adjusted-string
                           'make-semaphore
                           'racket/primitive
                           msg_0
                           'racket/primitive))))
                   (|#%app| exn:fail app_0 (current-continuation-marks)))))
              (semaphore1.1 #f #f init5_0))))))
    (|#%name|
     make-semaphore
     (case-lambda
      (() (make-semaphore_0 0))
      ((init5_0) (make-semaphore_0 init5_0))))))
(define cell.1$8 (unsafe-make-place-local (hasheq)))
(define ready-nonempty-queue
  (lambda (s_0)
    (if (not (queue-start s_0))
      (if (unsafe-struct*-cas! s_0 2 0 -1)
        (begin
          (if (custodian-accessible-semaphore? s_0)
            (unsafe-place-local-set!
             cell.1$8
             (hash-set (unsafe-place-local-ref cell.1$8) s_0 #t))
            (void))
          #t)
        #f)
      #t)))
(define ready-empty-queue
  (lambda (s_0)
    (if (not (queue-start s_0))
      (if (unsafe-struct*-cas! s_0 2 -1 0)
        (if (custodian-accessible-semaphore? s_0)
          (unsafe-place-local-set!
           cell.1$8
           (hash-remove (unsafe-place-local-ref cell.1$8) s_0))
          (void))
        (ready-empty-queue s_0))
      (void))))
(define 1/semaphore-post
  (|#%name|
   semaphore-post
   (lambda (s_0)
     (begin
       (if (1/semaphore? s_0)
         (void)
         (raise-argument-error 'semaphore-post "semaphore?" s_0))
       (unsafe-semaphore-post s_0)))))
(define current-future-can-take-lock?
  (lambda ()
    (let ((or-part_0 (current-thread/in-racket)))
      (if or-part_0
        or-part_0
        (let ((f_0 (1/current-future)))
          (let ((or-part_1 (not f_0)))
            (if or-part_1 or-part_1 (|#%app| future-can-take-lock? f_0))))))))
(define cas-only-mode?
  (lambda ()
    (if (in-atomic-mode?)
      (if (not (current-thread/in-racket)) (1/current-future) #f)
      #f)))
(define unsafe-semaphore-post
  (lambda (s_0)
    (let ((c_0 (semaphore-count s_0)))
      (if (if (>= c_0 0)
            (if (current-future-can-take-lock?)
              (begin
                (memory-order-release)
                (unsafe-struct*-cas! s_0 2 c_0 (add1 c_0)))
              #f)
            #f)
        (void)
        (if (cas-only-mode?)
          (if (not (current-future-can-take-lock?))
            (|#%app|
             host:internal-error
             "posted to a semaphore from a future in uninterruptible mode")
            (if (unsafe-struct*-cas! s_0 2 -1 -1)
              (|#%app|
               host:internal-error
               "posted in uninterruptible mode to a semaphore that has been contested")
              (unsafe-semaphore-post s_0)))
          (begin (start-atomic) (semaphore-post/atomic s_0) (end-atomic)))))))
(define semaphore-post/atomic
  (lambda (s_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda ()
          (let ((w_0 (queue-remove! s_0)))
            (if (not w_0)
              (let ((c_0 (semaphore-count s_0)))
                (begin
                  (memory-order-release)
                  (if (unsafe-struct*-cas! s_0 2 c_0 (add1 c_0))
                    (void)
                    (loop_0))))
              (begin
                (ready-empty-queue s_0)
                (|#%app| (waiter-methods-resume (waiter-ref w_0)) w_0 s_0)
                (if (semaphore-peek-select-waiter? w_0) (loop_0) (void)))))))))
     (loop_0))))
(define semaphore-post-all/atomic
  (lambda (s_0)
    (let ((c_0 (semaphore-count s_0)))
      (begin
        (memory-order-release)
        (if (unsafe-struct*-cas! s_0 2 c_0 +inf.0)
          (begin
            (queue-remove-all!
             s_0
             (lambda (w_0)
               (|#%app| (waiter-methods-resume (waiter-ref w_0)) w_0 s_0)))
            (if (custodian-accessible-semaphore? s_0)
              (unsafe-place-local-set!
               cell.1$8
               (hash-remove (unsafe-place-local-ref cell.1$8) s_0))
              (void)))
          (semaphore-post-all/atomic s_0))))))
(define semaphore-post-all
  (lambda (s_0)
    (begin (start-atomic) (semaphore-post-all/atomic s_0) (end-atomic))))
(define semaphore-any-waiters? (lambda (s_0) (not (not (queue-start s_0)))))
(define 1/semaphore-try-wait?
  (|#%name|
   semaphore-try-wait?
   (lambda (s_0)
     (begin
       (if (1/semaphore? s_0)
         (void)
         (raise-argument-error 'semaphore-try-wait? "semaphore?" s_0))
       (unsafe-semaphore-try-wait? s_0 #t)))))
(define unsafe-semaphore-try-wait?
  (lambda (s_0 decrement?_0)
    (let ((c_0 (semaphore-count s_0)))
      (if (if (positive? c_0)
            (if (current-future-can-take-lock?)
              (unsafe-struct*-cas! s_0 2 c_0 (if decrement?_0 (sub1 c_0) c_0))
              #f)
            #f)
        (begin (memory-order-acquire) #t)
        (if (cas-only-mode?)
          (if (not (current-future-can-take-lock?))
            (|#%app|
             host:internal-error
             "waited on a semaphore from a future in uninterruptible mode")
            (if (if (not (positive? c_0))
                  (unsafe-struct*-cas! s_0 2 c_0 c_0)
                  #f)
              #f
              (unsafe-semaphore-try-wait? s_0 decrement?_0)))
          (begin
            (start-atomic)
            (begin0
              (begin
                (call-pre-poll-external-callbacks)
                (letrec*
                 ((loop_0
                   (|#%name|
                    loop
                    (lambda ()
                      (let ((c_1 (semaphore-count s_0)))
                        (if (positive? c_1)
                          (if (unsafe-struct*-cas!
                               s_0
                               2
                               c_1
                               (if decrement?_0 (sub1 c_1) c_1))
                            (begin (memory-order-acquire) #t)
                            (loop_0))
                          #f))))))
                 (loop_0)))
              (end-atomic))))))))
(define unsafe-semaphore-try-peek?
  (lambda (evt_0)
    (unsafe-semaphore-try-wait? (semaphore-peek-evt-sema evt_0) #f)))
(define 1/semaphore-wait
  (|#%name|
   semaphore-wait
   (lambda (s_0)
     (begin
       (if (1/semaphore? s_0)
         (void)
         (raise-argument-error 'semaphore-wait "semaphore?" s_0))
       (unsafe-semaphore-wait s_0)))))
(define unsafe-semaphore-wait
  (lambda (s_0)
    (begin
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda ()
            (let ((c_0 (semaphore-count s_0)))
              (if (if (positive? c_0)
                    (if (current-future-can-take-lock?)
                      (unsafe-struct*-cas! s_0 2 c_0 (sub1 c_0))
                      #f)
                    #f)
                (memory-order-acquire)
                (if (cas-only-mode?)
                  (if (not (current-future-can-take-lock?))
                    (|#%app|
                     host:internal-error
                     "waited on a semaphore from a future in uninterruptible mode")
                    (if (unsafe-struct*-cas! s_0 2 0 0)
                      (|#%app|
                       host:internal-error
                       "waited in uninterruptible mode on a not-ready semaphore")
                      (unsafe-semaphore-wait s_0)))
                  (|#%app|
                   (begin
                     (start-atomic)
                     (begin0
                       (let ((c_1 (semaphore-count s_0)))
                         (if (positive? c_1)
                           (lambda () (loop_0))
                           (if (ready-nonempty-queue s_0)
                             (let ((w_0 (current-thread/in-racket)))
                               (let ((n_0 (queue-add! s_0 w_0)))
                                 (let ((interrupt-cb_0
                                        (lambda ()
                                          (begin
                                            (queue-remove-node! s_0 n_0)
                                            (ready-empty-queue s_0)
                                            (lambda () (loop_0))))))
                                   (|#%app|
                                    (waiter-methods-suspend (waiter-ref w_0))
                                    w_0
                                    interrupt-cb_0))))
                             (lambda () (loop_0)))))
                       (end-atomic/no-barrier-exit)))))))))))
       (loop_0))
      (future-barrier-exit))))
(define unsafe-semaphore-wait/interruptible
  (lambda (s_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda ()
          (let ((c_0 (semaphore-count s_0)))
            (if (if (positive? c_0)
                  (if (current-future-can-take-lock?)
                    (unsafe-struct*-cas! s_0 2 c_0 (sub1 c_0))
                    #f)
                  #f)
              (begin (memory-order-acquire) (future-barrier-exit) #t)
              (if (cas-only-mode?)
                (if (not (current-future-can-take-lock?))
                  (|#%app|
                   host:internal-error
                   "waited on a semaphore from a future in uninterruptible mode")
                  (if (unsafe-struct*-cas! s_0 2 0 0)
                    (|#%app|
                     host:internal-error
                     "waited in uninterruptible mode on a not-ready semaphore")
                    (unsafe-semaphore-wait/interruptible s_0)))
                (let ((r_0
                       (|#%app|
                        (begin
                          (start-atomic)
                          (begin0
                            (let ((c_1 (semaphore-count s_0)))
                              (if (positive? c_1)
                                (lambda () (loop_0))
                                (if (ready-nonempty-queue s_0)
                                  (let ((w_0 (current-thread/in-racket)))
                                    (let ((n_0 (queue-add! s_0 w_0)))
                                      (let ((interrupt-cb_0
                                             (lambda ()
                                               (begin
                                                 (queue-remove-node! s_0 n_0)
                                                 (ready-empty-queue s_0)
                                                 (lambda () #f)))))
                                        (|#%app|
                                         (waiter-methods-suspend
                                          (waiter-ref w_0))
                                         w_0
                                         interrupt-cb_0))))
                                  (lambda () (loop_0)))))
                            (end-atomic/no-barrier-exit))))))
                  (begin (future-barrier-exit) (if r_0 #t #f))))))))))
     (loop_0))))
(define semaphore-wait/poll.1
  (|#%name|
   semaphore-wait/poll
   (lambda (peek?6_0 result7_0 s10_0 self11_0 poll-ctx12_0)
     (let ((result_0 (if (eq? result7_0 unsafe-undefined) s10_0 result7_0)))
       (letrec*
        ((loop_0
          (|#%name|
           loop
           (lambda ()
             (let ((c_0 (semaphore-count s10_0)))
               (if (positive? c_0)
                 (if (if peek?6_0
                       peek?6_0
                       (unsafe-struct*-cas! s10_0 2 c_0 (sub1 c_0)))
                   (begin (memory-order-acquire) (values (list result_0) #f))
                   (loop_0))
                 (if (poll-ctx-poll? poll-ctx12_0)
                   (values #f self11_0)
                   (if (ready-nonempty-queue s10_0)
                     (let ((w_0
                            (if peek?6_0
                              (semaphore-peek-select-waiter4.1
                               (poll-ctx-select-proc poll-ctx12_0))
                              (select-waiter7.1
                               (poll-ctx-select-proc poll-ctx12_0)))))
                       (let ((n_0 (queue-add! s10_0 w_0)))
                         (values
                          #f
                          (control-state-evt9.1
                           the-async-evt
                           (lambda (v_0) result_0)
                           (lambda ()
                             (begin
                               (queue-remove-node! s10_0 n_0)
                               (ready-empty-queue s10_0)))
                           void
                           (lambda ()
                             (letrec*
                              ((inner-loop_0
                                (|#%name|
                                 inner-loop
                                 (lambda ()
                                   (let ((c_1 (semaphore-count s10_0)))
                                     (if (positive? c_1)
                                       (if (if peek?6_0
                                             peek?6_0
                                             (unsafe-struct*-cas!
                                              s10_0
                                              2
                                              c_1
                                              (sub1 c_1)))
                                         (begin
                                           (memory-order-acquire)
                                           (values result_0 #t))
                                         (inner-loop_0))
                                       (if (ready-nonempty-queue s10_0)
                                         (begin
                                           (set! n_0 (queue-add! s10_0 w_0))
                                           (values #f #f))
                                         (inner-loop_0))))))))
                              (inner-loop_0)))))))
                     (loop_0)))))))))
        (loop_0))))))
(define semaphore-wait/atomic
  (lambda (s_0)
    (let ((c_0 (semaphore-count s_0)))
      (if (positive? c_0)
        (set-semaphore-count! s_0 (sub1 c_0))
        (|#%app|
         host:internal-error
         "semaphore-wait/atomic: cannot decrement semaphore")))))
(define future-can-take-lock? (lambda (f_0) #f))
(define set-future-can-take-lock?!
  (lambda (pred_0) (set! future-can-take-lock? pred_0)))
(define finish_2317
  (make-struct-type-install-properties
   '(node)
   2
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'node))
(define struct:node
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'node
   #f
   (|#%nongenerative-uid| node)
   #f
   #f
   '(2 . 3)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2547 (finish_2317 struct:node))
(define node1.1
  (|#%name|
   node
   (record-constructor
    (make-record-constructor-descriptor struct:node #f #f))))
(define node? (|#%name| node? (record-predicate struct:node)))
(define node-prev (|#%name| node-prev (record-accessor struct:node 0)))
(define node-next (|#%name| node-next (record-accessor struct:node 1)))
(define set-node-prev!
  (|#%name| set-node-prev! (record-mutator struct:node 0)))
(define set-node-next!
  (|#%name| set-node-next! (record-mutator struct:node 1)))
(define child-node (lambda (child_0) child_0))
(define node-child (lambda (n_0) n_0))
(define finish_2444
  (make-struct-type-install-properties
   '(thread-group)
   4
   0
   struct:node
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0)
   #f
   'thread-group))
(define struct:thread-group
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread-group
   struct:node
   (|#%nongenerative-uid| thread-group)
   #f
   #f
   '(4 . 14)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2514 (finish_2444 struct:thread-group))
(define thread-group2.1
  (|#%name|
   thread-group
   (record-constructor
    (make-record-constructor-descriptor struct:thread-group #f #f))))
(define 1/thread-group?
  (|#%name| thread-group? (record-predicate struct:thread-group)))
(define thread-group-parent
  (|#%name| thread-group-parent (record-accessor struct:thread-group 0)))
(define thread-group-chain-start
  (|#%name| thread-group-chain-start (record-accessor struct:thread-group 1)))
(define thread-group-chain
  (|#%name| thread-group-chain (record-accessor struct:thread-group 2)))
(define thread-group-chain-end
  (|#%name| thread-group-chain-end (record-accessor struct:thread-group 3)))
(define set-thread-group-chain-start!
  (|#%name|
   set-thread-group-chain-start!
   (record-mutator struct:thread-group 1)))
(define set-thread-group-chain!
  (|#%name| set-thread-group-chain! (record-mutator struct:thread-group 2)))
(define set-thread-group-chain-end!
  (|#%name|
   set-thread-group-chain-end!
   (record-mutator struct:thread-group 3)))
(define not-added-key #f)
(define assert-not-added (lambda (n_0) (void)))
(define assert-added (lambda (n_0) (void)))
(define make-root-thread-group (lambda () (thread-group2.1 #f #f #f #f #f #f)))
(define cell.1 (unsafe-make-place-local (make-root-thread-group)))
(define cell.2 (unsafe-make-place-local 0))
(define 1/current-thread-group
  (make-parameter
   (unsafe-place-local-ref cell.1)
   (lambda (v_0)
     (begin
       (if (1/thread-group? v_0)
         (void)
         (raise-argument-error 'current-thread-group "thread-group?" v_0))
       v_0))
   'current-thread-group))
(define make-another-initial-thread-group
  (lambda () (unsafe-place-local-set! cell.1 (make-root-thread-group))))
(define 1/make-thread-group
  (let ((make-thread-group_0
         (|#%name|
          make-thread-group
          (lambda (parent3_0)
            (let ((parent_0
                   (if (eq? parent3_0 unsafe-undefined)
                     (1/current-thread-group)
                     parent3_0)))
              (begin
                (if (1/thread-group? parent_0)
                  (void)
                  (raise-argument-error
                   'make-thread-group
                   "thread-group?"
                   parent_0))
                (let ((tg_0 (thread-group2.1 #f #f parent_0 #f #f #f)))
                  tg_0)))))))
    (|#%name|
     make-thread-group
     (case-lambda
      (() (make-thread-group_0 unsafe-undefined))
      ((parent3_0) (make-thread-group_0 parent3_0))))))
(define thread-group-next!
  (lambda (tg_0)
    (let ((n_0 (thread-group-chain tg_0)))
      (if (not n_0)
        (let ((n_1 (thread-group-chain-start tg_0)))
          (if (not n_1)
            #f
            (begin (set-thread-group-chain! tg_0 (node-next n_1)) n_1)))
        (begin (set-thread-group-chain! tg_0 (node-next n_0)) n_0)))))
(define thread-group-add!
  (lambda (parent_0 child_0)
    (let ((t_0 (thread-group-chain-start parent_0)))
      (let ((was-empty?_0 (not t_0)))
        (begin
          (set-node-next! child_0 t_0)
          (set-node-prev! child_0 #f)
          (if t_0
            (set-node-prev! t_0 child_0)
            (set-thread-group-chain-end! parent_0 child_0))
          (set-thread-group-chain-start! parent_0 child_0)
          (if (1/thread-group? child_0)
            (void)
            (unsafe-place-local-set!
             cell.2
             (add1 (unsafe-place-local-ref cell.2))))
          (if was-empty?_0
            (let ((parent-parent_0 (thread-group-parent parent_0)))
              (if parent-parent_0
                (thread-group-add! parent-parent_0 parent_0)
                (void)))
            (void)))))))
(define thread-group-remove!
  (lambda (parent_0 child_0)
    (begin
      (if (node-next child_0)
        (let ((app_0 (node-next child_0)))
          (set-node-prev! app_0 (node-prev child_0)))
        (set-thread-group-chain-end! parent_0 (node-prev child_0)))
      (if (node-prev child_0)
        (let ((app_0 (node-prev child_0)))
          (set-node-next! app_0 (node-next child_0)))
        (set-thread-group-chain-start! parent_0 (node-next child_0)))
      (if (eq? child_0 (thread-group-chain parent_0))
        (set-thread-group-chain! parent_0 (node-next child_0))
        (void))
      (set-node-next! child_0 #f)
      (set-node-prev! child_0 #f)
      (if (1/thread-group? child_0)
        (void)
        (unsafe-place-local-set!
         cell.2
         (sub1 (unsafe-place-local-ref cell.2))))
      (if (not (thread-group-chain-end parent_0))
        (let ((parent-parent_0 (thread-group-parent parent_0)))
          (if parent-parent_0
            (thread-group-remove! parent-parent_0 parent_0)
            (void)))
        (void)))))
(define thread-group-all-threads
  (lambda (parent_0 accum_0)
    (if (not (1/thread-group? parent_0))
      (cons parent_0 accum_0)
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (n_0 accum_1)
            (if (not n_0)
              accum_1
              (let ((app_0 (node-next n_0)))
                (loop_0 app_0 (thread-group-all-threads n_0 accum_1))))))))
       (loop_0 (thread-group-chain-start parent_0) accum_0)))))
(define max-region-limit
  (sub1 (arithmetic-shift 1 (if (fixnum? 1099511627776) 62 31))))
(define smallest-armed-amount
  (lambda (limits_0 armed?_0 amount_0)
    (letrec*
     ((for-loop_0
       (|#%name|
        for-loop
        (lambda (n_0 lst_0)
          (if (pair? lst_0)
            (let ((l_0 (unsafe-car lst_0)))
              (let ((rest_0 (unsafe-cdr lst_0)))
                (let ((n_1
                       (if (|#%app| armed?_0 l_0)
                         (let ((n_1
                                (let ((amt_0 (|#%app| amount_0 l_0)))
                                  (if (let ((or-part_0 (not n_0)))
                                        (if or-part_0 or-part_0 (< amt_0 n_0)))
                                    amt_0
                                    n_0))))
                           (values n_1))
                         n_0)))
                  (for-loop_0 n_1 rest_0))))
            n_0)))))
     (for-loop_0 #f limits_0))))
(define region-limit-bytes
  (lambda (amt_0) (max 1 (min amt_0 max-region-limit))))
(define reached-limits
  (lambda (limits_0 armed?_0 amount_0 use_0)
    (reverse$1
     (letrec*
      ((for-loop_0
        (|#%name|
         for-loop
         (lambda (fold-var_0 lst_0)
           (if (pair? lst_0)
             (let ((l_0 (unsafe-car lst_0)))
               (let ((rest_0 (unsafe-cdr lst_0)))
                 (let ((fold-var_1
                        (if (if (|#%app| armed?_0 l_0)
                              (<= (|#%app| amount_0 l_0) use_0)
                              #f)
                          (let ((fold-var_1 (cons l_0 fold-var_0)))
                            (values fold-var_1))
                          fold-var_0)))
                   (for-loop_0 fold-var_1 rest_0))))
             fold-var_0)))))
      (for-loop_0 null limits_0)))))
(define region-limit-custodians (|#%app| host:unsafe-make-hasheq))
(define set-region-limit!
  (lambda (c_0 amt_0)
    (if amt_0
      (begin
        (hash-set! region-limit-custodians c_0 #t)
        (let ((app_0 (custodian-memory-region c_0)))
          (|#%app|
           host:set-memory-region-limit!
           app_0
           (region-limit-bytes amt_0))))
      (begin
        (hash-remove! region-limit-custodians c_0)
        (|#%app|
         host:set-memory-region-limit!
         (custodian-memory-region c_0)
         0)))))
(define region-limit-custodian-list
  (lambda () (hash-keys region-limit-custodians)))
(define region-memory-use
  (lambda (c_0)
    (|#%app| host:memory-region-bytes (custodian-memory-region c_0))))
(define reference-sink (lambda (v_0) (begin (black-box v_0) (void))))
(define finish_2437
  (make-struct-type-install-properties
   '(plumber)
   2
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1)
   #f
   'plumber))
(define struct:plumber
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'plumber
   #f
   (|#%nongenerative-uid| plumber)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2412 (finish_2437 struct:plumber))
(define plumber1.1
  (|#%name|
   plumber
   (record-constructor
    (make-record-constructor-descriptor struct:plumber #f #f))))
(define 1/plumber? (|#%name| plumber? (record-predicate struct:plumber)))
(define plumber-callbacks
  (|#%name| plumber-callbacks (record-accessor struct:plumber 0)))
(define plumber-weak-callbacks
  (|#%name| plumber-weak-callbacks (record-accessor struct:plumber 1)))
(define 1/make-plumber
  (|#%name|
   make-plumber
   (lambda ()
     (let ((app_0 (make-hasheq))) (plumber1.1 app_0 (make-weak-hasheq))))))
(define 1/current-plumber
  (make-parameter
   (1/make-plumber)
   (lambda (v_0)
     (begin
       (if (1/plumber? v_0)
         (void)
         (raise-argument-error 'current-plumber "plumber?" v_0))
       v_0))
   'current-plumber))
(define finish_2219
  (make-struct-type-install-properties
   '(plumber-flush-handle)
   2
   0
   #f
   null
   (current-inspector)
   #f
   '(0 1)
   #f
   'plumber-flush-handle))
(define struct:plumber-flush-handle
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'plumber-flush-handle
   #f
   (|#%nongenerative-uid| plumber-flush-handle)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2328 (finish_2219 struct:plumber-flush-handle))
(define plumber-flush-handle2.1
  (|#%name|
   plumber-flush-handle
   (record-constructor
    (make-record-constructor-descriptor struct:plumber-flush-handle #f #f))))
(define 1/plumber-flush-handle?_2816
  (|#%name|
   plumber-flush-handle?
   (record-predicate struct:plumber-flush-handle)))
(define 1/plumber-flush-handle?
  (|#%name|
   plumber-flush-handle?
   (lambda (v)
     (if (1/plumber-flush-handle?_2816 v)
       #t
       ($value
        (if (impersonator? v)
          (1/plumber-flush-handle?_2816 (impersonator-val v))
          #f))))))
(define plumber-flush-handle-plumber_2929
  (|#%name|
   plumber-flush-handle-plumber
   (record-accessor struct:plumber-flush-handle 0)))
(define plumber-flush-handle-plumber
  (|#%name|
   plumber-flush-handle-plumber
   (lambda (s)
     (if (1/plumber-flush-handle?_2816 s)
       (plumber-flush-handle-plumber_2929 s)
       ($value
        (impersonate-ref
         plumber-flush-handle-plumber_2929
         struct:plumber-flush-handle
         0
         s
         'plumber))))))
(define plumber-flush-handle-proc_2551
  (|#%name|
   plumber-flush-handle-proc
   (record-accessor struct:plumber-flush-handle 1)))
(define plumber-flush-handle-proc
  (|#%name|
   plumber-flush-handle-proc
   (lambda (s)
     (if (1/plumber-flush-handle?_2816 s)
       (plumber-flush-handle-proc_2551 s)
       ($value
        (impersonate-ref
         plumber-flush-handle-proc_2551
         struct:plumber-flush-handle
         1
         s
         'proc))))))
(define 1/plumber-add-flush!
  (let ((plumber-add-flush!_0
         (|#%name|
          plumber-add-flush!
          (lambda (p4_0 proc5_0 weak?3_0)
            (begin
              (if (1/plumber? p4_0)
                (void)
                (raise-argument-error 'plumber-add-flush! "plumber?" p4_0))
              (begin
                (if (if (procedure? proc5_0)
                      (procedure-arity-includes? proc5_0 1)
                      #f)
                  (void)
                  (raise-argument-error
                   'plumber-add-flush!
                   "(procedure-arity-includes/c 1)"
                   proc5_0))
                (let ((h_0 (plumber-flush-handle2.1 p4_0 proc5_0)))
                  (begin
                    (lock-custodians)
                    (hash-set!
                     (if weak?3_0
                       (plumber-weak-callbacks p4_0)
                       (plumber-callbacks p4_0))
                     h_0
                     #t)
                    (unlock-custodians)
                    h_0))))))))
    (|#%name|
     plumber-add-flush!
     (case-lambda
      ((p_0 proc_0) (plumber-add-flush!_0 p_0 proc_0 #f))
      ((p_0 proc_0 weak?3_0) (plumber-add-flush!_0 p_0 proc_0 weak?3_0))))))
(define 1/plumber-flush-all
  (|#%name|
   plumber-flush-all
   (lambda (p_0)
     (begin
       (if (1/plumber? p_0)
         (void)
         (raise-argument-error 'plumber-flush-all "plumber?" p_0))
       (plumber-flush-all/wrap
        p_0
        (lambda (proc_0 h_0) (|#%app| proc_0 h_0)))))))
(define plumber-flush-all/wrap
  (lambda (p_0 app_0)
    (begin
      (lock-custodians)
      (let ((hs_0
             (reverse$1
              (let ((lst_0
                     (list
                      (plumber-callbacks p_0)
                      (plumber-weak-callbacks p_0))))
                (letrec*
                 ((for-loop_0
                   (|#%name|
                    for-loop
                    (lambda (fold-var_0 lst_1)
                      (if (pair? lst_1)
                        (let ((cbs_0 (unsafe-car lst_1)))
                          (let ((rest_0 (unsafe-cdr lst_1)))
                            (let ((fold-var_1
                                   (letrec*
                                    ((for-loop_1
                                      (|#%name|
                                       for-loop
                                       (lambda (fold-var_1 i_0)
                                         (if i_0
                                           (let ((h_0
                                                  (hash-iterate-key
                                                   cbs_0
                                                   i_0)))
                                             (let ((fold-var_2
                                                    (cons h_0 fold-var_1)))
                                               (let ((fold-var_3
                                                      (values fold-var_2)))
                                                 (for-loop_1
                                                  fold-var_3
                                                  (hash-iterate-next
                                                   cbs_0
                                                   i_0)))))
                                           fold-var_1)))))
                                    (for-loop_1
                                     fold-var_0
                                     (hash-iterate-first cbs_0)))))
                              (for-loop_0 fold-var_1 rest_0))))
                        fold-var_0)))))
                 (for-loop_0 null lst_0))))))
        (begin
          (unlock-custodians)
          (letrec*
           ((for-loop_0
             (|#%name|
              for-loop
              (lambda (lst_0)
                (if (pair? lst_0)
                  (let ((h_0 (unsafe-car lst_0)))
                    (let ((rest_0 (unsafe-cdr lst_0)))
                      (begin
                        (|#%app| app_0 (plumber-flush-handle-proc h_0) h_0)
                        (for-loop_0 rest_0))))
                  (values))))))
           (for-loop_0 hs_0))
          (void))))))
(define 1/plumber-flush-handle-remove!
  (|#%name|
   plumber-flush-handle-remove!
   (lambda (h_0)
     (begin
       (if (1/plumber-flush-handle? h_0)
         (void)
         (raise-argument-error
          'plumber-flush-handle-remove!
          "plumber-flush-handle?"
          h_0))
       (let ((p_0 (plumber-flush-handle-plumber h_0)))
         (begin
           (lock-custodians)
           (hash-remove! (plumber-callbacks p_0) h_0)
           (hash-remove! (plumber-weak-callbacks p_0) h_0)
           (unlock-custodians)))))))
(define 1/exit-handler
  (make-parameter
   (let ((root-plumber_0 (1/current-plumber)))
     (lambda (v_0)
       (begin (1/plumber-flush-all root-plumber_0) (force-exit v_0))))
   (lambda (p_0)
     (begin
       (if (if (procedure? p_0) (procedure-arity-includes? p_0 1) #f)
         (void)
         (raise-argument-error
          'exit-handler
          "(procedure-arity-includes/c 1)"
          p_0))
       p_0))
   'exit-handler))
(define force-exit
  (lambda (v_0)
    (if (byte? v_0) (|#%app| host:exit v_0) (|#%app| host:exit 0))))
(define 1/exit
  (let ((exit_0
         (|#%name|
          exit
          (lambda (v1_0) (begin (|#%app| (1/exit-handler) v1_0) (void))))))
    (|#%name| exit (case-lambda (() (exit_0 #t)) ((v1_0) (exit_0 v1_0))))))
(define finish_2536
  (make-struct-type-install-properties
   '(custodian-box)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (lambda (cb_0)
       (wrap-evt7.1 (custodian-box-sema cb_0) (lambda (v_0) cb_0)))))
   (current-inspector)
   #f
   '(1)
   #f
   'custodian-box))
(define struct:custodian-box
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'custodian-box
   #f
   (|#%nongenerative-uid| custodian-box)
   #f
   #f
   '(2 . 1)
   'make-struct-type
   (finish_2536 'proc)
   (finish_2536 'arity)
   #f
   |#%system-inspector|))
(define effect_2694 (finish_2536 struct:custodian-box))
(define custodian-box1.1
  (|#%name|
   custodian-box
   (record-constructor
    (make-record-constructor-descriptor struct:custodian-box #f #f))))
(define 1/custodian-box?_2920
  (|#%name| custodian-box? (record-predicate struct:custodian-box)))
(define 1/custodian-box?
  (|#%name|
   custodian-box?
   (lambda (v)
     (if (1/custodian-box?_2920 v)
       #t
       ($value
        (if (impersonator? v)
          (1/custodian-box?_2920 (impersonator-val v))
          #f))))))
(define custodian-box-v_2465
  (|#%name| custodian-box-v (record-accessor struct:custodian-box 0)))
(define custodian-box-v
  (|#%name|
   custodian-box-v
   (lambda (s)
     (if (1/custodian-box?_2920 s)
       (custodian-box-v_2465 s)
       ($value
        (impersonate-ref custodian-box-v_2465 struct:custodian-box 0 s 'v))))))
(define custodian-box-sema_2703
  (|#%name| custodian-box-sema (record-accessor struct:custodian-box 1)))
(define custodian-box-sema
  (|#%name|
   custodian-box-sema
   (lambda (s)
     (if (1/custodian-box?_2920 s)
       (custodian-box-sema_2703 s)
       ($value
        (impersonate-ref
         custodian-box-sema_2703
         struct:custodian-box
         1
         s
         'sema))))))
(define set-custodian-box-v!_2574
  (|#%name| set-custodian-box-v! (record-mutator struct:custodian-box 0)))
(define set-custodian-box-v!
  (|#%name|
   set-custodian-box-v!
   (lambda (s v)
     (if (1/custodian-box?_2920 s)
       (set-custodian-box-v!_2574 s v)
       ($value
        (impersonate-set!
         set-custodian-box-v!_2574
         struct:custodian-box
         0
         0
         s
         v
         'v))))))
(define finish_2585
  (make-struct-type-install-properties
   '(willed-callback)
   3
   0
   #f
   (list (cons prop:authentic #t) (cons new-prop:procedure 0))
   (current-inspector)
   #f
   '(0 1 2)
   #f
   'willed-callback))
(define struct:willed-callback
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'willed-callback
   #f
   (|#%nongenerative-uid| willed-callback)
   #f
   #f
   '(3 . 0)
   'make-struct-type
   (finish_2585 'proc)
   (finish_2585 'arity)
   #f
   |#%system-inspector|))
(define effect_2527 (finish_2585 struct:willed-callback))
(define willed-callback2.1
  (|#%name|
   willed-callback
   (record-constructor
    (make-record-constructor-descriptor struct:willed-callback #f #f))))
(define willed-callback?
  (|#%name| willed-callback? (record-predicate struct:willed-callback)))
(define willed-callback-proc
  (|#%name| willed-callback-proc (record-accessor struct:willed-callback 0)))
(define willed-callback-will
  (|#%name| willed-callback-will (record-accessor struct:willed-callback 1)))
(define willed-callback-late?
  (|#%name| willed-callback-late? (record-accessor struct:willed-callback 2)))
(define finish_2882
  (make-struct-type-install-properties
   '(at-exit-callback)
   0
   0
   struct:willed-callback
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'at-exit-callback))
(define struct:at-exit-callback
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'at-exit-callback
   struct:willed-callback
   (|#%nongenerative-uid| at-exit-callback)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2882 'proc)
   (finish_2882 'arity)
   #f
   |#%system-inspector|))
(define effect_2512 (finish_2882 struct:at-exit-callback))
(define at-exit-callback3.1
  (|#%name|
   at-exit-callback
   (record-constructor
    (make-record-constructor-descriptor struct:at-exit-callback #f #f))))
(define at-exit-callback?
  (|#%name| at-exit-callback? (record-predicate struct:at-exit-callback)))
(define finish_2323
  (make-struct-type-install-properties
   '(late-callback)
   1
   0
   #f
   (list (cons prop:authentic #t) (cons new-prop:procedure 0))
   (current-inspector)
   #f
   '(0)
   #f
   'late-callback))
(define struct:late-callback
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'late-callback
   #f
   (|#%nongenerative-uid| late-callback)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2323 'proc)
   (finish_2323 'arity)
   #f
   |#%system-inspector|))
(define effect_2709 (finish_2323 struct:late-callback))
(define late-callback4.1
  (|#%name|
   late-callback
   (record-constructor
    (make-record-constructor-descriptor struct:late-callback #f #f))))
(define late-callback?
  (|#%name| late-callback? (record-predicate struct:late-callback)))
(define late-callback-proc
  (|#%name| late-callback-proc (record-accessor struct:late-callback 0)))
(define finish_2398
  (make-struct-type-install-properties
   '(custodian-reference)
   1
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'custodian-reference))
(define struct:custodian-reference
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'custodian-reference
   #f
   (|#%nongenerative-uid| custodian-reference)
   #f
   #f
   '(1 . 1)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2141 (finish_2398 struct:custodian-reference))
(define custodian-reference5.1
  (|#%name|
   custodian-reference
   (record-constructor
    (make-record-constructor-descriptor struct:custodian-reference #f #f))))
(define custodian-reference?
  (|#%name|
   custodian-reference?
   (record-predicate struct:custodian-reference)))
(define custodian-reference-weak-c
  (|#%name|
   custodian-reference-weak-c
   (record-accessor struct:custodian-reference 0)))
(define set-custodian-reference-weak-c!
  (|#%name|
   set-custodian-reference-weak-c!
   (record-mutator struct:custodian-reference 0)))
(define cell.1$7
  (unsafe-make-place-local (|#%app| host:make-late-will-executor void #f)))
(define 1/current-custodian
  (make-parameter
   (unsafe-place-local-ref cell.2$4)
   (lambda (v_0)
     (begin
       (if (1/custodian? v_0)
         (void)
         (raise-argument-error 'current-custodian "custodian?" v_0))
       v_0))
   'current-custodian))
(define set-root-custodian!
  (lambda (c_0)
    (begin
      (unsafe-place-local-set! cell.2$4 c_0)
      (1/current-custodian c_0)
      (unsafe-place-local-set!
       cell.1$7
       (|#%app| host:make-late-will-executor void #f))
      (unsafe-place-local-set! cell.5$1 (make-hasheq))
      (init-custodian-lock!))))
(define 1/make-custodian
  (let ((make-custodian_0
         (|#%name|
          make-custodian
          (lambda (parent6_0)
            (let ((parent_0
                   (if (eq? parent6_0 unsafe-undefined)
                     (1/current-custodian)
                     parent6_0)))
              (begin
                (if (1/custodian? parent_0)
                  (void)
                  (raise-argument-error 'make-custodian "custodian?" parent_0))
                (do-make-custodian
                 'make-custodian
                 parent_0
                 (custodian-memory-region parent_0)
                 #f)))))))
    (|#%name|
     make-custodian
     (case-lambda
      (() (make-custodian_0 unsafe-undefined))
      ((parent6_0) (make-custodian_0 parent6_0))))))
(define 1/make-memory-region-custodian
  (let ((make-memory-region-custodian_0
         (|#%name|
          make-memory-region-custodian
          (lambda (parent7_0)
            (let ((parent_0
                   (if (eq? parent7_0 unsafe-undefined)
                     (1/current-custodian)
                     parent7_0)))
              (begin
                (if (1/custodian? parent_0)
                  (void)
                  (raise-argument-error
                   'make-memory-region-custodian
                   "custodian?"
                   parent_0))
                (do-make-custodian
                 'make-memory-region-custodian
                 parent_0
                 (|#%app|
                  host:make-memory-region
                  (custodian-memory-region parent_0))
                 #t)))))))
    (|#%name|
     make-memory-region-custodian
     (case-lambda
      (() (make-memory-region-custodian_0 unsafe-undefined))
      ((parent7_0) (make-memory-region-custodian_0 parent7_0))))))
(define do-make-custodian
  (lambda (who_0 parent_0 memory-region_0 own-memory-region?_0)
    (let ((c_0
           (create-custodian parent_0 memory-region_0 own-memory-region?_0)))
      (begin
        (set-custodian-place! c_0 (custodian-place parent_0))
        (let ((cref_0
               (let ((temp67_0
                      (let ((children_0 (custodian-children c_0)))
                        (|#%name|
                         temp67
                         (lambda (c_1)
                           (begin
                             (reference-sink children_0)
                             (do-custodian-shutdown-all c_1 #f 'parent)))))))
                 (do-custodian-register.1
                  #f
                  #f
                  #t
                  #f
                  #t
                  parent_0
                  c_0
                  temp67_0))))
          (begin
            (set-custodian-parent-reference! c_0 cref_0)
            (if cref_0
              (void)
              (raise-arguments-error
               who_0
               "the custodian has been shut down"
               "custodian"
               parent_0))
            (|#%app|
             host:will-register
             (unsafe-place-local-ref cell.1$7)
             c_0
             merge-custodian-into-parent)
            c_0))))))
(define 1/unsafe-make-custodian-at-root
  (|#%name|
   unsafe-make-custodian-at-root
   (lambda () (1/make-custodian (unsafe-place-local-ref cell.2$4)))))
(define do-custodian-register.1
  (|#%name|
   do-custodian-register
   (lambda (at-exit?9_0
            callback-wrapped?8_0
            gc-root?12_0
            late?11_0
            weak?10_0
            cust18_0
            obj19_0
            callback20_0)
     (begin
       (lock-custodians)
       (let ((cref_0
              (if (1/custodian-shut-down? cust18_0)
                #f
                (let ((we_0
                       (if (not callback-wrapped?8_0)
                         (if (not weak?10_0)
                           (if late?11_0
                             (|#%app| host:make-late-will-executor void #f)
                             (|#%app| host:make-will-executor void))
                           #f)
                         #f)))
                  (begin
                    (hash-set!
                     (custodian-children cust18_0)
                     obj19_0
                     (if callback-wrapped?8_0
                       callback20_0
                       (if weak?10_0
                         (if late?11_0
                           (late-callback4.1 callback20_0)
                           callback20_0)
                         (if at-exit?9_0
                           (at-exit-callback3.1 callback20_0 we_0 late?11_0)
                           (willed-callback2.1 callback20_0 we_0 late?11_0)))))
                    (if we_0
                      (|#%app| host:will-register we_0 obj19_0 void)
                      (void))
                    (if gc-root?12_0
                      (begin
                        (|#%app| host:disable-interrupts)
                        (if (custodian-gc-roots cust18_0)
                          (void)
                          (set-custodian-gc-roots!
                           cust18_0
                           (|#%app| host:unsafe-make-weak-hasheq)))
                        (hash-set! (custodian-gc-roots cust18_0) obj19_0 #t)
                        (check-limit-custodian cust18_0)
                        (|#%app| host:enable-interrupts))
                      (void))
                    (let ((or-part_0 (custodian-self-reference cust18_0)))
                      (if or-part_0
                        or-part_0
                        (let ((cref_0
                               (custodian-reference5.1
                                (make-weak-box cust18_0))))
                          (begin
                            (set-custodian-self-reference! cust18_0 cref_0)
                            cref_0)))))))))
         (begin (unlock-custodians) cref_0))))))
(define 1/unsafe-custodian-register
  (let ((unsafe-custodian-register_0
         (|#%name|
          unsafe-custodian-register
          (lambda (cust23_0
                   obj24_0
                   callback25_0
                   at-exit?26_0
                   weak?27_0
                   late?22_0)
            (do-custodian-register.1
             at-exit?26_0
             #f
             #f
             late?22_0
             weak?27_0
             cust23_0
             obj24_0
             callback25_0)))))
    (|#%name|
     unsafe-custodian-register
     (case-lambda
      ((cust_0 obj_0 callback_0 at-exit?_0 weak?_0)
       (unsafe-custodian-register_0
        cust_0
        obj_0
        callback_0
        at-exit?_0
        weak?_0
        #f))
      ((cust_0 obj_0 callback_0 at-exit?_0 weak?_0 late?22_0)
       (unsafe-custodian-register_0
        cust_0
        obj_0
        callback_0
        at-exit?_0
        weak?_0
        late?22_0))))))
(define custodian-register-thread
  (lambda (cust_0 obj_0 callback_0)
    (do-custodian-register.1 #f #f #t #f #t cust_0 obj_0 callback_0)))
(define custodian-register-place
  (lambda (cust_0 obj_0 callback_0)
    (do-custodian-register.1 #f #f #t #f #t cust_0 obj_0 callback_0)))
(define custodian-register-pool
  (lambda (cust_0 obj_0 callback_0)
    (do-custodian-register.1 #f #f #f #f #f cust_0 obj_0 callback_0)))
(define custodian-register-also
  (lambda (cref_0 obj_0 callback_0 at-exit?_0 weak?_0)
    (let ((c_0 (custodian-reference->custodian cref_0)))
      (if (hash-ref (custodian-children c_0) obj_0 #f)
        (void)
        (1/unsafe-custodian-register
         c_0
         obj_0
         callback_0
         at-exit?_0
         weak?_0)))))
(define 1/unsafe-custodian-unregister
  (|#%name|
   unsafe-custodian-unregister
   (lambda (obj_0 cref_0)
     (if cref_0
       (begin
         (lock-custodians)
         (let ((c_0 (custodian-reference->custodian cref_0)))
           (begin
             (if c_0
               (begin
                 (if (1/custodian-shut-down? c_0)
                   (void)
                   (hash-remove! (custodian-children c_0) obj_0))
                 (begin
                   (|#%app| host:disable-interrupts)
                   (let ((gc-roots_0 (custodian-gc-roots c_0)))
                     (begin
                       (if gc-roots_0
                         (begin
                           (hash-remove! gc-roots_0 obj_0)
                           (check-limit-custodian c_0))
                         (void))
                       (|#%app| host:enable-interrupts)))))
               (void))
             (unlock-custodians))))
       (void)))))
(define merge-custodian-into-parent
  (lambda (c_0)
    (begin
      (lock-custodians)
      (if (1/custodian-shut-down? c_0)
        (void)
        (let ((p-cref_0 (custodian-parent-reference c_0)))
          (let ((parent_0 (custodian-reference->custodian p-cref_0)))
            (let ((gc-roots_0 (custodian-gc-roots c_0)))
              (begin
                (1/unsafe-custodian-unregister c_0 p-cref_0)
                (begin
                  (let ((ht_0 (custodian-children c_0)))
                    (letrec*
                     ((for-loop_0
                       (|#%name|
                        for-loop
                        (lambda (i_0)
                          (if i_0
                            (call-with-values
                             (lambda () (hash-iterate-key+value ht_0 i_0 #f))
                             (lambda (child_0 callback_0)
                               (begin
                                 (if child_0
                                   (let ((gc-root?_0
                                          (if gc-roots_0
                                            (if (hash-ref
                                                 gc-roots_0
                                                 child_0
                                                 #f)
                                              #t
                                              #f)
                                            #f)))
                                     (do-custodian-register.1
                                      #f
                                      #t
                                      gc-root?_0
                                      #f
                                      #f
                                      parent_0
                                      child_0
                                      callback_0))
                                   (void))
                                 (for-loop_0 (hash-iterate-next ht_0 i_0)))))
                            (values))))))
                     (for-loop_0 (hash-iterate-first ht_0))))
                  (begin
                    (release-limit-triggers! c_0 #t)
                    (begin
                      (if gc-roots_0
                        (begin
                          (letrec*
                           ((for-loop_0
                             (|#%name|
                              for-loop
                              (lambda (i_0)
                                (if i_0
                                  (call-with-values
                                   (lambda ()
                                     (hash-iterate-key+value
                                      gc-roots_0
                                      i_0
                                      #f))
                                   (lambda (v_0 kind_0)
                                     (begin
                                       (if (eq? kind_0 'account)
                                         (add-account-root! parent_0 v_0)
                                         (void))
                                       (for-loop_0
                                        (hash-iterate-next gc-roots_0 i_0)))))
                                  (values))))))
                           (for-loop_0 (hash-iterate-first gc-roots_0)))
                          (void))
                        (void))
                      (let ((self-ref_0 (custodian-self-reference c_0)))
                        (begin
                          (if self-ref_0
                            (set-custodian-reference-weak-c!
                             self-ref_0
                             (custodian-self-reference parent_0))
                            (void))
                          (hash-clear! (custodian-children c_0))
                          (set-custodian-post-shutdown!
                           parent_0
                           (let ((app_0 (custodian-post-shutdown c_0)))
                             (append
                              app_0
                              (custodian-post-shutdown parent_0))))
                          (set-custodian-post-shutdown! c_0 null)
                          (if gc-roots_0 (hash-clear! gc-roots_0) (void))
                          (check-limit-custodian parent_0)))))))))))
      (unlock-custodians))))
(define poll-custodian-will-executor
  (lambda ()
    (let ((cond-val_0
           (|#%app| host:will-try-execute (unsafe-place-local-ref cell.1$7))))
      (if cond-val_0
        (begin
          (let ((app_0 (car cond-val_0))) (|#%app| app_0 (cdr cond-val_0)))
          (poll-custodian-will-executor))
        (void)))))
(define post-shutdown-action void)
(define set-post-shutdown-action!
  (lambda (proc_0) (set! post-shutdown-action proc_0)))
(define 1/custodian-shutdown-all
  (|#%name|
   custodian-shutdown-all
   (lambda (c_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'custodian-shutdown-all "custodian?" c_0))
       (start-atomic)
       (begin0 (do-custodian-shutdown-all c_0) (end-atomic/no-barrier-exit))
       (|#%app| post-shutdown-action)))))
(define custodian-shutdown-root-at-exit
  (lambda ()
    (begin
      (start-atomic)
      (do-custodian-shutdown-all
       (unsafe-place-local-ref cell.2$4)
       #t
       'parent))))
(define finish_2254
  (make-struct-type-install-properties
   '(limit-trigger)
   5
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1 2 3)
   #f
   'limit-trigger))
(define struct:limit-trigger
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'limit-trigger
   #f
   (|#%nongenerative-uid| limit-trigger)
   #f
   #f
   '(5 . 16)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2999 (finish_2254 struct:limit-trigger))
(define limit-trigger28.1
  (|#%name|
   limit-trigger
   (record-constructor
    (make-record-constructor-descriptor struct:limit-trigger #f #f))))
(define limit-trigger?
  (|#%name| limit-trigger? (record-predicate struct:limit-trigger)))
(define limit-trigger-limit-cust
  (|#%name| limit-trigger-limit-cust (record-accessor struct:limit-trigger 0)))
(define limit-trigger-limit
  (|#%name| limit-trigger-limit (record-accessor struct:limit-trigger 1)))
(define limit-trigger-stop
  (|#%name| limit-trigger-stop (record-accessor struct:limit-trigger 2)))
(define limit-trigger-used
  (|#%name| limit-trigger-used (record-accessor struct:limit-trigger 3)))
(define limit-trigger-sent-wakeup?
  (|#%name|
   limit-trigger-sent-wakeup?
   (record-accessor struct:limit-trigger 4)))
(define set-limit-trigger-sent-wakeup?!
  (|#%name|
   set-limit-trigger-sent-wakeup?!
   (record-mutator struct:limit-trigger 4)))
(define queued-triggers null)
(define queue-limit-trigger!
  (lambda (c_0 limit_0 used_0)
    (begin
      (set! queued-triggers
        (let ((app_0
               (limit-trigger28.1
                c_0
                limit_0
                (let ((or-part_0 (memory-limit-stop limit_0)))
                  (if or-part_0 or-part_0 c_0))
                used_0
                #f)))
          (cons app_0 queued-triggers)))
      (|#%app| place-wakeup-initial))))
(define check-queued-custodian-shutdown
  (lambda ()
    (begin
      (if (unsafe-place-local-ref cell.2$6)
        (begin (unsafe-place-local-set! cell.2$6 #f) (collect-garbage))
        (void))
      (if (null? queued-triggers)
        #f
        (begin
          (|#%app| host:disable-interrupts)
          (begin
            (mutex-acquire memory-limit-lock)
            (let ((queued_0 queued-triggers))
              (begin
                (set! queued-triggers
                  (reverse$1
                   (letrec*
                    ((for-loop_0
                      (|#%name|
                       for-loop
                       (lambda (fold-var_0 lst_0)
                         (if (pair? lst_0)
                           (let ((tr_0 (unsafe-car lst_0)))
                             (let ((rest_0 (unsafe-cdr lst_0)))
                               (let ((fold-var_1
                                      (if (custodian-this-place?
                                           (limit-trigger-stop tr_0))
                                        fold-var_0
                                        (if (place-result
                                             (custodian-place
                                              (limit-trigger-stop tr_0)))
                                          fold-var_0
                                          (let ((fold-var_1
                                                 (cons
                                                  (begin
                                                    (if (limit-trigger-sent-wakeup?
                                                         tr_0)
                                                      (void)
                                                      (begin
                                                        (set-limit-trigger-sent-wakeup?!
                                                         tr_0
                                                         #t)
                                                        (let ((app_0
                                                               place-wakeup))
                                                          (|#%app|
                                                           app_0
                                                           (custodian-place
                                                            (limit-trigger-stop
                                                             tr_0))))))
                                                    tr_0)
                                                  fold-var_0)))
                                            (values fold-var_1))))))
                                 (for-loop_0 fold-var_1 rest_0))))
                           fold-var_0)))))
                    (for-loop_0 null queued_0))))
                (begin
                  (mutex-release memory-limit-lock)
                  (begin
                    (|#%app| host:enable-interrupts)
                    (let ((shut-down-any?_0 #f))
                      (begin
                        (let ((lst_0 (reverse$1 queued_0)))
                          (letrec*
                           ((for-loop_0
                             (|#%name|
                              for-loop
                              (lambda (lst_1)
                                (if (pair? lst_1)
                                  (let ((tr_0 (unsafe-car lst_1)))
                                    (let ((rest_0 (unsafe-cdr lst_1)))
                                      (call-with-values
                                       (lambda ()
                                         (if (if (custodian-this-place?
                                                  (limit-trigger-stop tr_0))
                                               (limit-trigger-current? tr_0)
                                               #f)
                                           (begin
                                             (begin
                                               (let ((tmp_0
                                                      (memory-limit-action
                                                       (limit-trigger-limit
                                                        tr_0))))
                                                 (if (eq? tmp_0 'suspend)
                                                   (do-custodian-suspend-all
                                                    (limit-trigger-stop tr_0))
                                                   (begin
                                                     (do-custodian-shutdown-all
                                                      (limit-trigger-stop tr_0)
                                                      #f
                                                      'memory)
                                                     (set! shut-down-any?_0
                                                       #t))))
                                               (record-limit-trigger! tr_0))
                                             (values))
                                           (values)))
                                       (lambda () (for-loop_0 rest_0)))))
                                  (values))))))
                           (for-loop_0 lst_0)))
                        (void)
                        (if shut-down-any?_0
                          (unsafe-place-local-set! cell.2$6 #t)
                          (void))
                        #t))))))))))))
(define limit-trigger-current?
  (lambda (tr_0)
    (begin
      (lock-custodians)
      (let ((limit-cust_0 (limit-trigger-limit-cust tr_0)))
        (let ((current?_0
               (if (let ((or-part_0 (1/custodian-shut-down? limit-cust_0)))
                     (if or-part_0
                       or-part_0
                       (memq
                        (limit-trigger-limit tr_0)
                        (custodian-limits limit-cust_0))))
                 (if (not (1/custodian-shut-down? (limit-trigger-stop tr_0)))
                   #t
                   #f)
                 #f)))
          (begin (unlock-custodians) current?_0))))))
(define cell.2$6 (unsafe-make-place-local #f))
(define place-ensure-wakeup! (lambda () #f))
(define place-wakeup-initial void)
(define place-wakeup void)
(define set-place-custodian-procs!
  (lambda (ensure-wakeup!_0 wakeup-initial_0 wakeup_0)
    (begin
      (set! place-ensure-wakeup! ensure-wakeup!_0)
      (set! place-wakeup-initial wakeup-initial_0)
      (set! place-wakeup wakeup_0))))
(define custodian-this-place?
  (lambda (c_0)
    (let ((app_0 (custodian-place c_0)))
      (eq? app_0 (unsafe-place-local-ref cell.1$2)))))
(define cell.3$2 (unsafe-make-place-local null))
(define cell.4$1 (unsafe-make-place-local 0))
(define defer-pause-update!
  (lambda (v_0)
    (if (zero? (unsafe-place-local-ref cell.4$1))
      (|#%app| custodian-pause-callback v_0)
      (unsafe-place-local-set!
       cell.3$2
       (cons v_0 (unsafe-place-local-ref cell.3$2))))))
(define do-custodian-shutdown-all
  (let ((do-custodian-shutdown-all_0
         (|#%name|
          do-custodian-shutdown-all
          (lambda (c31_0 only-at-exit?29_0 reason30_0)
            (begin
              (unsafe-place-local-set!
               cell.4$1
               (add1 (unsafe-place-local-ref cell.4$1)))
              (begin
                (start-uninterruptible)
                (begin
                  (lock-custodians)
                  (let ((already?_0 (1/custodian-shut-down? c31_0)))
                    (begin
                      (if already?_0
                        (void)
                        (begin
                          (set-custodian-reason! c31_0 reason30_0)
                          (set-custodian-shut-down! c31_0)))
                      (unlock-custodians)
                      (if already?_0
                        (void)
                        (begin
                          (if (custodian-sync-futures? c31_0)
                            (|#%app|
                             futures-sync-for-custodian-shutdown
                             only-at-exit?29_0)
                            (void))
                          (begin
                            (let ((ht_0 (custodian-children c31_0)))
                              (letrec*
                               ((for-loop_0
                                 (|#%name|
                                  for-loop
                                  (lambda (i_0)
                                    (if i_0
                                      (call-with-values
                                       (lambda ()
                                         (hash-iterate-key+value ht_0 i_0 #f))
                                       (lambda (child_0 callback_0)
                                         (begin
                                           (if child_0
                                             (if (if only-at-exit?29_0
                                                   (1/custodian? child_0)
                                                   #f)
                                               (do-custodian-shutdown-all
                                                child_0
                                                #t
                                                'parent)
                                               (if (let ((or-part_0
                                                          (not
                                                           only-at-exit?29_0)))
                                                     (if or-part_0
                                                       or-part_0
                                                       (at-exit-callback?
                                                        callback_0)))
                                                 (if (procedure-arity-includes?
                                                      callback_0
                                                      2)
                                                   (|#%app|
                                                    callback_0
                                                    child_0
                                                    c31_0)
                                                   (|#%app|
                                                    callback_0
                                                    child_0))
                                                 (void)))
                                             (void))
                                           (for-loop_0
                                            (hash-iterate-next ht_0 i_0)))))
                                      (values))))))
                               (for-loop_0 (hash-iterate-first ht_0))))
                            (begin
                              (lock-custodians)
                              (begin
                                (hash-clear! (custodian-children c31_0))
                                (begin
                                  (if (custodian-gc-roots c31_0)
                                    (hash-clear! (custodian-gc-roots c31_0))
                                    (void))
                                  (let ((post-shutdown_0
                                         (custodian-post-shutdown c31_0)))
                                    (begin
                                      (set-custodian-post-shutdown! c31_0 null)
                                      (begin
                                        (unlock-custodians)
                                        (begin
                                          (letrec*
                                           ((for-loop_0
                                             (|#%name|
                                              for-loop
                                              (lambda (lst_0)
                                                (if (pair? lst_0)
                                                  (let ((proc_0
                                                         (unsafe-car lst_0)))
                                                    (let ((rest_0
                                                           (unsafe-cdr lst_0)))
                                                      (begin
                                                        (|#%app| proc_0)
                                                        (for-loop_0 rest_0))))
                                                  (values))))))
                                           (for-loop_0 post-shutdown_0))
                                          (begin
                                            (lock-custodians)
                                            (begin
                                              (let ((sema_0
                                                     (custodian-shutdown-sema
                                                      c31_0)))
                                                (if sema_0
                                                  (semaphore-post-all sema_0)
                                                  (void)))
                                              (begin
                                                (release-limit-triggers! c31_0)
                                                (begin
                                                  (if (custodian-paused? c31_0)
                                                    (hash-remove!
                                                     (unsafe-place-local-ref
                                                      cell.5$1)
                                                     c31_0)
                                                    (void))
                                                  (let ((p-cref_0
                                                         (custodian-parent-reference
                                                          c31_0)))
                                                    (begin
                                                      (if p-cref_0
                                                        (1/unsafe-custodian-unregister
                                                         c31_0
                                                         p-cref_0)
                                                        (void))
                                                      (|#%app|
                                                       host:disable-interrupts)
                                                      (remove-limit-custodian!
                                                       c31_0)
                                                      (set-custodian-limits!
                                                       c31_0
                                                       null)
                                                      (if (custodian-own-memory-region?
                                                           c31_0)
                                                        (|#%app|
                                                         host:memory-region-ended!
                                                         (custodian-memory-region
                                                          c31_0))
                                                        (void))
                                                      (set-custodian-memory-region!
                                                       c31_0
                                                       0)
                                                      (|#%app|
                                                       host:enable-interrupts)
                                                      (unlock-custodians)))))))))))))))))
                      (end-atomic/no-barrier-exit)
                      (unsafe-place-local-set!
                       cell.4$1
                       (sub1 (unsafe-place-local-ref cell.4$1)))
                      (if (if (zero? (unsafe-place-local-ref cell.4$1))
                            (pair? (unsafe-place-local-ref cell.3$2))
                            #f)
                        (let ((vs_0 (unsafe-place-local-ref cell.3$2)))
                          (begin
                            (unsafe-place-local-set! cell.3$2 null)
                            (update-pause! vs_0)))
                        (void)))))))))))
    (case-lambda
     ((c_0) (do-custodian-shutdown-all_0 c_0 #f 'explicit))
     ((c_0 only-at-exit?_0 reason30_0)
      (do-custodian-shutdown-all_0 c_0 only-at-exit?_0 reason30_0))
     ((c_0 only-at-exit?29_0)
      (do-custodian-shutdown-all_0 c_0 only-at-exit?29_0 'explicit)))))
(define custodian-lock-barrier (lambda () (future-barrier)))
(define 1/custodian-shutdown-reason
  (|#%name|
   custodian-shutdown-reason
   (lambda (c_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'custodian-shutdown-reason "custodian?" c_0))
       (begin
         (future-barrier)
         (begin
           (lock-custodians)
           (let ((reason_0 (custodian-reason c_0)))
             (begin (unlock-custodians) reason_0))))))))
(define custodian-get-shutdown-sema
  (lambda (c_0)
    (begin
      (lock-custodians)
      (let ((sema_0
             (let ((or-part_0 (custodian-shutdown-sema c_0)))
               (if or-part_0
                 or-part_0
                 (let ((sema_0 (1/make-semaphore)))
                   (begin
                     (set-custodian-shutdown-sema! c_0 sema_0)
                     sema_0))))))
        (let ((shut-down?_0 (1/custodian-shut-down? c_0)))
          (begin
            (unlock-custodians)
            (if shut-down?_0 (semaphore-post-all sema_0) (void))
            sema_0))))))
(define 1/unsafe-add-post-custodian-shutdown
  (let ((unsafe-add-post-custodian-shutdown_0
         (|#%name|
          unsafe-add-post-custodian-shutdown
          (lambda (proc33_0 custodian32_0)
            (begin
              (if (if (procedure? proc33_0)
                    (procedure-arity-includes? proc33_0 0)
                    #f)
                (void)
                (raise-argument-error
                 'unsafe-add-post-custodian-shutdown
                 "(procedure-arity-includes/c 0)"
                 proc33_0))
              (begin
                (if (let ((or-part_0 (not custodian32_0)))
                      (if or-part_0 or-part_0 (1/custodian? custodian32_0)))
                  (void)
                  (raise-argument-error
                   'unsafe-add-post-custodian-shutdown
                   "(or/c custodian? #f)"
                   custodian32_0))
                (let ((c_0
                       (if custodian32_0
                         custodian32_0
                         (place-custodian (unsafe-place-local-ref cell.1$2)))))
                  (if (if (not
                           (place-parent (unsafe-place-local-ref cell.1$2)))
                        (eq?
                         c_0
                         (place-custodian (unsafe-place-local-ref cell.1$2)))
                        #f)
                    (void)
                    (begin
                      (lock-custodians)
                      (set-custodian-post-shutdown!
                       c_0
                       (cons proc33_0 (custodian-post-shutdown c_0)))
                      (unlock-custodians))))))))))
    (|#%name|
     unsafe-add-post-custodian-shutdown
     (case-lambda
      ((proc_0) (unsafe-add-post-custodian-shutdown_0 proc_0 #f))
      ((proc_0 custodian32_0)
       (unsafe-add-post-custodian-shutdown_0 proc_0 custodian32_0))))))
(define custodian-subordinate?
  (lambda (c_0 super-c_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (p-cref_0)
          (let ((p_0
                 (if p-cref_0 (custodian-reference->custodian p-cref_0) #f)))
            (if (eq? p_0 super-c_0)
              #t
              (if (not p_0) #f (loop_0 (custodian-parent-reference p_0)))))))))
     (loop_0 (custodian-parent-reference c_0)))))
(define custodian-manages-reference?
  (lambda (c_0 cref_0)
    (let ((ref-c_0 (custodian-reference->custodian cref_0)))
      (let ((or-part_0 (eq? c_0 ref-c_0)))
        (if or-part_0 or-part_0 (custodian-subordinate? ref-c_0 c_0))))))
(define custodian-reference->custodian
  (lambda (cref_0)
    (let ((c_0 (custodian-reference-weak-c cref_0)))
      (if (custodian-reference? c_0)
        (let ((next-c_0 (custodian-reference-weak-c c_0)))
          (if (custodian-reference? next-c_0)
            (begin
              (set-custodian-reference-weak-c! cref_0 next-c_0)
              (custodian-reference->custodian cref_0))
            (weak-box-value next-c_0)))
        (weak-box-value c_0)))))
(define 1/custodian-managed-list
  (|#%name|
   custodian-managed-list
   (lambda (c_0 super-c_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'custodian-managed-list "custodian?" c_0))
       (begin
         (if (1/custodian? super-c_0)
           (void)
           (raise-argument-error
            'custodian-managed-list
            "custodian?"
            super-c_0))
         (begin
           (if (custodian-subordinate? c_0 super-c_0)
             (void)
             (raise-arguments-error
              'custodian-managed-list
              "the second custodian does not manage the first custodian"
              "first custodian"
              c_0
              "second custodian"
              super-c_0))
           (begin
             (lock-custodians)
             (let ((lst_0
                    (if (1/custodian-shut-down? c_0)
                      null
                      (reverse$1
                       (let ((ht_0 (custodian-children c_0)))
                         (letrec*
                          ((for-loop_0
                            (|#%name|
                             for-loop
                             (lambda (fold-var_0 i_0)
                               (if i_0
                                 (let ((v_0 (hash-iterate-key ht_0 i_0 #f)))
                                   (let ((fold-var_1
                                          (if (if v_0
                                                (not (1/custodian-box? v_0))
                                                #f)
                                            (let ((fold-var_1
                                                   (cons v_0 fold-var_0)))
                                              (values fold-var_1))
                                            fold-var_0)))
                                     (for-loop_0
                                      fold-var_1
                                      (hash-iterate-next ht_0 i_0))))
                                 fold-var_0)))))
                          (for-loop_0 null (hash-iterate-first ht_0))))))))
               (begin (unlock-custodians) lst_0)))))))))
(define 1/custodian-memory-accounting-available?
  (let ((custodian-memory-accounting-available?_0
         (|#%name|
          custodian-memory-accounting-available?
          (lambda (kind34_0)
            (begin
              (if (let ((or-part_0 (not kind34_0)))
                    (if or-part_0 or-part_0 (symbol? kind34_0)))
                (void)
                (raise-argument-error
                 'custodian-memory-accounting-available?
                 "(or/c #f symbol?)"
                 kind34_0))
              (if (if (eq? kind34_0 #f) #t (eq? kind34_0 'region)) #t #f))))))
    (|#%name|
     custodian-memory-accounting-available?
     (case-lambda
      (() (custodian-memory-accounting-available?_0 #f))
      ((kind34_0) (custodian-memory-accounting-available?_0 kind34_0))))))
(define 1/custodian-require-memory
  (|#%name|
   custodian-require-memory
   (lambda (limit-cust_0 need-amt_0 stop-cust_0)
     (begin
       (if (1/custodian? limit-cust_0)
         (void)
         (raise-argument-error
          'custodian-require-memory
          "custodian?"
          limit-cust_0))
       (if (exact-nonnegative-integer? need-amt_0)
         (void)
         (raise-argument-error
          'custodian-require-memory
          "exact-nonnegative-integer?"
          need-amt_0))
       (if (1/custodian? stop-cust_0)
         (void)
         (raise-argument-error
          'custodian-require-memory
          "custodian?"
          stop-cust_0))
       (raise
        (let ((app_0
               (let ((msg_0 "unsupported"))
                 (error-message->adjusted-string
                  'custodian-require-memory
                  'racket/primitive
                  msg_0
                  'racket/primitive))))
          (|#%app|
           exn:fail:unsupported
           app_0
           (current-continuation-marks))))))))
(define finish_2669
  (make-struct-type-install-properties
   '(memory-limit)
   5
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1 2)
   #f
   'memory-limit))
(define struct:memory-limit
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'memory-limit
   #f
   (|#%nongenerative-uid| memory-limit)
   #f
   #f
   '(5 . 24)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2830 (finish_2669 struct:memory-limit))
(define memory-limit35.1
  (|#%name|
   memory-limit
   (record-constructor
    (make-record-constructor-descriptor struct:memory-limit #f #f))))
(define memory-limit?
  (|#%name| memory-limit? (record-predicate struct:memory-limit)))
(define memory-limit-amount
  (|#%name| memory-limit-amount (record-accessor struct:memory-limit 0)))
(define memory-limit-action
  (|#%name| memory-limit-action (record-accessor struct:memory-limit 1)))
(define memory-limit-stop
  (|#%name| memory-limit-stop (record-accessor struct:memory-limit 2)))
(define memory-limit-armed?
  (|#%name| memory-limit-armed? (record-accessor struct:memory-limit 3)))
(define memory-limit-fired?
  (|#%name| memory-limit-fired? (record-accessor struct:memory-limit 4)))
(define set-memory-limit-armed?!
  (|#%name| set-memory-limit-armed?! (record-mutator struct:memory-limit 3)))
(define set-memory-limit-fired?!
  (|#%name| set-memory-limit-fired?! (record-mutator struct:memory-limit 4)))
(define limit-actions '(shutdown suspend))
(define check-limit-action
  (lambda (who_0 action_0)
    (if (memq action_0 limit-actions)
      (void)
      (raise-argument-error
       who_0
       (if (null? (cdr limit-actions)) "'shutdown" "(or/c 'shutdown 'suspend)")
       action_0))))
(define check-suspendable
  (lambda (who_0 c_0)
    (if (custodian-parent c_0)
      (void)
      (raise-arguments-error
       who_0
       "cannot suspend a custodian that has no superior"
       "custodian"
       c_0))))
(define check-strict-ancestor
  (lambda (who_0 c_0)
    (let ((cc_0 (1/current-custodian)))
      (if (custodian-subordinate? c_0 cc_0)
        (void)
        (raise-arguments-error
         who_0
         "the current custodian is not an ancestor of the given custodian"
         "custodian"
         c_0
         "current custodian"
         cc_0)))))
(define 1/custodian-limit-memory
  (let ((custodian-limit-memory_0
         (|#%name|
          custodian-limit-memory
          (lambda (limit-cust38_0 need-amt39_0 stop-cust36_0 action37_0)
            (let ((stop-cust_0
                   (if (eq? stop-cust36_0 unsafe-undefined)
                     limit-cust38_0
                     stop-cust36_0)))
              (begin
                (if (1/custodian? limit-cust38_0)
                  (void)
                  (raise-argument-error
                   'custodian-limit-memory
                   "custodian?"
                   limit-cust38_0))
                (if (exact-nonnegative-integer? need-amt39_0)
                  (void)
                  (raise-argument-error
                   'custodian-limit-memory
                   "exact-nonnegative-integer?"
                   need-amt39_0))
                (if (1/custodian? stop-cust_0)
                  (void)
                  (raise-argument-error
                   'custodian-limit-memory
                   "custodian?"
                   stop-cust_0))
                (check-limit-action 'custodian-limit-memory action37_0)
                (if (eq? action37_0 'suspend)
                  (check-suspendable 'custodian-limit-memory stop-cust_0)
                  (void))
                (future-barrier)
                (|#%app| place-ensure-wakeup!)
                (lock-custodians)
                (if (let ((or-part_0 (1/custodian-shut-down? limit-cust38_0)))
                      (if or-part_0
                        or-part_0
                        (1/custodian-shut-down? stop-cust_0)))
                  (void)
                  (begin
                    (|#%app| host:disable-interrupts)
                    (set-custodian-limits!
                     limit-cust38_0
                     (let ((app_0
                            (memory-limit35.1
                             need-amt39_0
                             action37_0
                             (if (eq? limit-cust38_0 stop-cust_0)
                               #f
                               stop-cust_0)
                             #t
                             #f)))
                       (cons app_0 (custodian-limits limit-cust38_0))))
                    (|#%app| host:enable-interrupts)
                    (update-immediate-limit! limit-cust38_0)
                    (check-limit-custodian limit-cust38_0)))
                (unlock-custodians)))))))
    (|#%name|
     custodian-limit-memory
     (case-lambda
      ((limit-cust_0 need-amt_0)
       (custodian-limit-memory_0
        limit-cust_0
        need-amt_0
        unsafe-undefined
        'shutdown))
      ((limit-cust_0 need-amt_0 stop-cust_0 action37_0)
       (custodian-limit-memory_0
        limit-cust_0
        need-amt_0
        stop-cust_0
        action37_0))
      ((limit-cust_0 need-amt_0 stop-cust36_0)
       (custodian-limit-memory_0
        limit-cust_0
        need-amt_0
        stop-cust36_0
        'shutdown))))))
(define 1/custodian-set-memory-limit!
  (let ((custodian-set-memory-limit!_0
         (|#%name|
          custodian-set-memory-limit!
          (lambda (cust42_0 amount43_0 action40_0 stop-cust41_0)
            (let ((stop-cust_0
                   (if (eq? stop-cust41_0 unsafe-undefined)
                     cust42_0
                     stop-cust41_0)))
              (begin
                (if (1/custodian? cust42_0)
                  (void)
                  (raise-argument-error
                   'custodian-set-memory-limit!
                   "custodian?"
                   cust42_0))
                (if (let ((or-part_0 (not amount43_0)))
                      (if or-part_0
                        or-part_0
                        (exact-nonnegative-integer? amount43_0)))
                  (void)
                  (raise-argument-error
                   'custodian-set-memory-limit!
                   "(or/c exact-nonnegative-integer? #f)"
                   amount43_0))
                (check-limit-action 'custodian-set-memory-limit! action40_0)
                (if (1/custodian? stop-cust_0)
                  (void)
                  (raise-argument-error
                   'custodian-set-memory-limit!
                   "custodian?"
                   stop-cust_0))
                (if (if amount43_0 (eq? action40_0 'suspend) #f)
                  (check-suspendable 'custodian-set-memory-limit! stop-cust_0)
                  (void))
                (check-strict-ancestor 'custodian-set-memory-limit! cust42_0)
                (future-barrier)
                (|#%app| place-ensure-wakeup!)
                (lock-custodians)
                (if (1/custodian-shut-down? cust42_0)
                  (void)
                  (let ((stop_0
                         (if (eq? stop-cust_0 cust42_0) #f stop-cust_0)))
                    (begin
                      (|#%app| host:disable-interrupts)
                      (let ((lst_0 (custodian-limits cust42_0)))
                        (call-with-values
                         (lambda ()
                           (call-with-values
                            (lambda ()
                              (letrec*
                               ((for-loop_0
                                 (|#%name|
                                  for-loop
                                  (lambda (kept_0 removed-fired_0 lst_1)
                                    (if (pair? lst_1)
                                      (let ((limit_0 (unsafe-car lst_1)))
                                        (let ((rest_0 (unsafe-cdr lst_1)))
                                          (call-with-values
                                           (lambda ()
                                             (call-with-values
                                              (lambda ()
                                                (if (eq?
                                                     (memory-limit-stop
                                                      limit_0)
                                                     stop_0)
                                                  (values
                                                   kept_0
                                                   (if (memory-limit-fired?
                                                        limit_0)
                                                     (add1 removed-fired_0)
                                                     removed-fired_0))
                                                  (values
                                                   (cons limit_0 kept_0)
                                                   removed-fired_0)))
                                              (lambda (kept_1 removed-fired_1)
                                                (values
                                                 kept_1
                                                 removed-fired_1))))
                                           (lambda (kept_1 removed-fired_1)
                                             (for-loop_0
                                              kept_1
                                              removed-fired_1
                                              rest_0)))))
                                      (values kept_0 removed-fired_0))))))
                               (for-loop_0 null 0 lst_0)))
                            (lambda (kept_0 removed-fired_0)
                              (values (reverse$1 kept_0) removed-fired_0))))
                         (lambda (kept_0 removed-fired_0)
                           (begin
                             (set-custodian-limits!
                              cust42_0
                              (if (if amount43_0
                                    (not (1/custodian-shut-down? stop-cust_0))
                                    #f)
                                (cons
                                 (memory-limit35.1
                                  amount43_0
                                  action40_0
                                  stop_0
                                  #t
                                  #f)
                                 kept_0)
                                kept_0))
                             (|#%app| host:enable-interrupts)
                             (if (zero? removed-fired_0)
                               (void)
                               (adjust-limit-triggers!
                                cust42_0
                                (- removed-fired_0)
                                #f))
                             (update-immediate-limit! cust42_0)
                             (check-limit-custodian cust42_0 #t))))))))
                (unlock-custodians)))))))
    (|#%name|
     custodian-set-memory-limit!
     (case-lambda
      ((cust_0 amount_0)
       (custodian-set-memory-limit!_0
        cust_0
        amount_0
        'shutdown
        unsafe-undefined))
      ((cust_0 amount_0 action_0 stop-cust41_0)
       (custodian-set-memory-limit!_0 cust_0 amount_0 action_0 stop-cust41_0))
      ((cust_0 amount_0 action40_0)
       (custodian-set-memory-limit!_0
        cust_0
        amount_0
        action40_0
        unsafe-undefined))))))
(define 1/custodian-memory-limits
  (|#%name|
   custodian-memory-limits
   (lambda (cust_0)
     (begin
       (if (1/custodian? cust_0)
         (void)
         (raise-argument-error 'custodian-memory-limits "custodian?" cust_0))
       (let ((cc_0 (1/current-custodian)))
         (begin
           (future-barrier)
           (begin
             (lock-custodians)
             (begin
               (|#%app| host:disable-interrupts)
               (let ((limits_0
                      (reverse$1
                       (let ((lst_0 (custodian-limits cust_0)))
                         (letrec*
                          ((for-loop_0
                            (|#%name|
                             for-loop
                             (lambda (fold-var_0 lst_1)
                               (if (pair? lst_1)
                                 (let ((limit_0 (unsafe-car lst_1)))
                                   (let ((rest_0 (unsafe-cdr lst_1)))
                                     (let ((fold-var_1
                                            (let ((fold-var_1
                                                   (cons
                                                    (let ((stop_0
                                                           (let ((or-part_0
                                                                  (memory-limit-stop
                                                                   limit_0)))
                                                             (if or-part_0
                                                               or-part_0
                                                               cust_0))))
                                                      (let ((app_0
                                                             (if (let ((or-part_0
                                                                        (eq?
                                                                         stop_0
                                                                         cc_0)))
                                                                   (if or-part_0
                                                                     or-part_0
                                                                     (custodian-subordinate?
                                                                      stop_0
                                                                      cc_0)))
                                                               stop_0
                                                               #f)))
                                                        (list
                                                         (memory-limit-amount
                                                          limit_0)
                                                         (memory-limit-action
                                                          limit_0)
                                                         app_0
                                                         (memory-limit-armed?
                                                          limit_0))))
                                                    fold-var_0)))
                                              (values fold-var_1))))
                                       (for-loop_0 fold-var_1 rest_0))))
                                 fold-var_0)))))
                          (for-loop_0 null lst_0))))))
                 (begin
                   (|#%app| host:enable-interrupts)
                   (unlock-custodians)
                   limits_0))))))))))
(define update-immediate-limit!
  (lambda (c_0)
    (begin
      (|#%app| host:disable-interrupts)
      (let ((smallest_0
             (|#%name|
              smallest
              (lambda (action_0)
                (let ((lst_0 (custodian-limits c_0)))
                  (letrec*
                   ((for-loop_0
                     (|#%name|
                      for-loop
                      (lambda (limit_0 lst_1)
                        (if (pair? lst_1)
                          (let ((l_0 (unsafe-car lst_1)))
                            (let ((rest_0 (unsafe-cdr lst_1)))
                              (let ((limit_1
                                     (if (if (memory-limit-armed? l_0)
                                           (if (not (memory-limit-stop l_0))
                                             (eq?
                                              action_0
                                              (memory-limit-action l_0))
                                             #f)
                                           #f)
                                       (let ((limit_1
                                              (if (let ((or-part_0
                                                         (not limit_0)))
                                                    (if or-part_0
                                                      or-part_0
                                                      (<
                                                       (memory-limit-amount
                                                        l_0)
                                                       limit_0)))
                                                (memory-limit-amount l_0)
                                                limit_0)))
                                         (values limit_1))
                                       limit_0)))
                                (for-loop_0 limit_1 rest_0))))
                          limit_0)))))
                   (for-loop_0 #f lst_0)))))))
        (let ((limit_0 (smallest_0 'shutdown)))
          (let ((suspend-limit_0 (smallest_0 'suspend)))
            (begin
              (|#%app| host:enable-interrupts)
              (set-custodian-immediate-limit! c_0 limit_0)
              (set-custodian-immediate-suspend-limit!
               c_0
               suspend-limit_0))))))))
(define any-armed-limit?
  (lambda (c_0)
    (let ((lst_0 (custodian-limits c_0)))
      (letrec*
       ((for-loop_0
         (|#%name|
          for-loop
          (lambda (result_0 lst_1)
            (if (pair? lst_1)
              (let ((l_0 (unsafe-car lst_1)))
                (let ((rest_0 (unsafe-cdr lst_1)))
                  (let ((result_1
                         (let ((result_1 (memory-limit-armed? l_0)))
                           (values result_1))))
                    (if (if (not (let ((x_0 (list l_0))) result_1)) #t #f)
                      (for-loop_0 result_1 rest_0)
                      result_1))))
              result_0)))))
       (for-loop_0 #f lst_0)))))
(define 1/custodian-account-root!
  (|#%name|
   custodian-account-root!
   (lambda (cust_0 v_0)
     (begin
       (if (1/custodian? cust_0)
         (void)
         (raise-argument-error 'custodian-account-root! "custodian?" cust_0))
       (begin
         (if (not
              (let ((or-part_0 (1/custodian? v_0)))
                (if or-part_0 or-part_0 (1/place? v_0))))
           (void)
           (raise-argument-error
            'custodian-account-root!
            "(not/c (or/c custodian? place?))"
            v_0))
         (begin
           (future-barrier)
           (begin
             (lock-custodians)
             (let ((ok?_0
                    (if (not (1/custodian-shut-down? cust_0))
                      (begin (add-account-root! cust_0 v_0) #t)
                      #f)))
               (begin
                 (unlock-custodians)
                 (if ok?_0
                   (void)
                   (raise-arguments-error
                    'custodian-account-root!
                    "the custodian has been shut down"
                    "custodian"
                    cust_0)))))))))))
(define cell.5$1 (unsafe-make-place-local (make-hasheq)))
(define custodian-pause-callback (lambda (v_0) (void)))
(define set-custodian-pause-callback!
  (lambda (proc_0) (set! custodian-pause-callback proc_0)))
(define custodian-parent
  (lambda (c_0)
    (let ((p-cref_0 (custodian-parent-reference c_0)))
      (if p-cref_0 (custodian-reference->custodian p-cref_0) #f))))
(define any-custodian-paused?
  (lambda () (positive? (hash-count (unsafe-place-local-ref cell.5$1)))))
(define custodian-paused-in-chain?
  (lambda (c_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (c_1)
          (if c_1
            (let ((or-part_0 (custodian-paused? c_1)))
              (if or-part_0 or-part_0 (loop_0 (custodian-parent c_1))))
            #f)))))
     (loop_0 c_0))))
(define managed-in-tree
  (lambda (c_0 accum_0)
    (let ((lst_0 (hash-keys (custodian-children c_0) #f)))
      (letrec*
       ((for-loop_0
         (|#%name|
          for-loop
          (lambda (accum_1 lst_1)
            (if (pair? lst_1)
              (let ((child_0 (unsafe-car lst_1)))
                (let ((rest_0 (unsafe-cdr lst_1)))
                  (let ((accum_2
                         (let ((accum_2
                                (if (not child_0)
                                  accum_1
                                  (if (1/custodian? child_0)
                                    (managed-in-tree child_0 accum_1)
                                    (cons child_0 accum_1)))))
                           (values accum_2))))
                    (for-loop_0 accum_2 rest_0))))
              accum_1)))))
       (for-loop_0 accum_0 lst_0)))))
(define update-pause!
  (lambda (vs_0)
    (begin
      (letrec*
       ((for-loop_0
         (|#%name|
          for-loop
          (lambda (lst_0)
            (if (pair? lst_0)
              (let ((v_0 (unsafe-car lst_0)))
                (let ((rest_0 (unsafe-cdr lst_0)))
                  (begin
                    (|#%app| custodian-pause-callback v_0)
                    (for-loop_0 rest_0))))
              (values))))))
       (for-loop_0 vs_0))
      (void))))
(define do-custodian-suspend-all
  (lambda (c_0)
    (begin
      (lock-custodians)
      (let ((vs_0
             (if (let ((or-part_0 (1/custodian-shut-down? c_0)))
                   (if or-part_0 or-part_0 (custodian-paused? c_0)))
               null
               (begin
                 (set-custodian-paused?! c_0 #t)
                 (hash-set! (unsafe-place-local-ref cell.5$1) c_0 #t)
                 (managed-in-tree c_0 null)))))
        (begin (unlock-custodians) (update-pause! vs_0))))))
(define do-custodian-resume-all
  (lambda (c_0)
    (begin
      (lock-custodians)
      (let ((vs_0
             (if (if (not (1/custodian-shut-down? c_0))
                   (custodian-paused? c_0)
                   #f)
               (begin
                 (set-custodian-paused?! c_0 #f)
                 (hash-remove! (unsafe-place-local-ref cell.5$1) c_0)
                 (managed-in-tree c_0 null))
               null)))
        (begin (unlock-custodians) (update-pause! vs_0))))))
(define check-manages
  (lambda (who_0 c_0)
    (let ((cc_0 (1/current-custodian)))
      (if (let ((or-part_0 (eq? c_0 cc_0)))
            (if or-part_0 or-part_0 (custodian-subordinate? c_0 cc_0)))
        (void)
        (raise-arguments-error
         who_0
         "the current custodian does not manage the given custodian"
         "custodian"
         c_0
         "current custodian"
         cc_0)))))
(define 1/custodian-suspend-all
  (|#%name|
   custodian-suspend-all
   (lambda (c_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'custodian-suspend-all "custodian?" c_0))
       (check-manages 'custodian-suspend-all c_0)
       (check-suspendable 'custodian-suspend-all c_0)
       (start-atomic)
       (begin0 (do-custodian-suspend-all c_0) (end-atomic/no-barrier-exit))
       (|#%app| post-shutdown-action)))))
(define 1/custodian-resume-all
  (|#%name|
   custodian-resume-all
   (lambda (c_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'custodian-resume-all "custodian?" c_0))
       (check-strict-ancestor 'custodian-resume-all c_0)
       (start-atomic)
       (begin0 (do-custodian-resume-all c_0) (end-atomic))))))
(define 1/custodian-suspended?
  (|#%name|
   custodian-suspended?
   (lambda (c_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'custodian-suspended? "custodian?" c_0))
       (begin
         (future-barrier)
         (begin
           (lock-custodians)
           (let ((paused?_0
                  (if (not (1/custodian-shut-down? c_0))
                    (custodian-paused-in-chain? c_0)
                    #f)))
             (begin (unlock-custodians) paused?_0))))))))
(define finish_2584
  (make-struct-type-install-properties
   '(limit-view)
   4
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'limit-view))
(define struct:limit-view
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'limit-view
   #f
   (|#%nongenerative-uid| limit-view)
   #f
   #f
   '(4 . 15)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_1700 (finish_2584 struct:limit-view))
(define limit-view44.1
  (|#%name|
   limit-view
   (record-constructor
    (make-record-constructor-descriptor struct:limit-view #f #f))))
(define limit-view?
  (|#%name| limit-view? (record-predicate struct:limit-view)))
(define limit-view-sema
  (|#%name| limit-view-sema (record-accessor struct:limit-view 0)))
(define limit-view-posted?
  (|#%name| limit-view-posted? (record-accessor struct:limit-view 1)))
(define limit-view-last
  (|#%name| limit-view-last (record-accessor struct:limit-view 2)))
(define limit-view-fired
  (|#%name| limit-view-fired (record-accessor struct:limit-view 3)))
(define set-limit-view-sema!
  (|#%name| set-limit-view-sema! (record-mutator struct:limit-view 0)))
(define set-limit-view-posted?!
  (|#%name| set-limit-view-posted?! (record-mutator struct:limit-view 1)))
(define set-limit-view-last!
  (|#%name| set-limit-view-last! (record-mutator struct:limit-view 2)))
(define set-limit-view-fired!
  (|#%name| set-limit-view-fired! (record-mutator struct:limit-view 3)))
(define finish_2403
  (make-struct-type-install-properties
   '(limit-state)
   2
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1)
   #f
   'limit-state))
(define struct:limit-state
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'limit-state
   #f
   (|#%nongenerative-uid| limit-state)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2440 (finish_2403 struct:limit-state))
(define limit-state45.1
  (|#%name|
   limit-state
   (record-constructor
    (make-record-constructor-descriptor struct:limit-state #f #f))))
(define limit-state?
  (|#%name| limit-state? (record-predicate struct:limit-state)))
(define limit-state-own
  (|#%name| limit-state-own (record-accessor struct:limit-state 0)))
(define limit-state-all
  (|#%name| limit-state-all (record-accessor struct:limit-state 1)))
(define get-limit-state
  (lambda (c_0)
    (let ((or-part_0 (custodian-limit-state c_0)))
      (if or-part_0
        or-part_0
        (let ((ls_0
               (limit-state45.1
                (limit-view44.1 #f #f #f 0)
                (limit-view44.1 #f #f #f 0))))
          (begin (set-custodian-limit-state! c_0 ls_0) ls_0))))))
(define view-ready?
  (lambda (c_0 v_0)
    (let ((or-part_0 (positive? (limit-view-fired v_0))))
      (if or-part_0
        or-part_0
        (if (limit-view-last v_0)
          (if (unsafe-unbox* (custodian-shut-down?-box c_0)) #t #f)
          #f)))))
(define refresh-view!
  (lambda (c_0 v_0)
    (if (limit-view-sema v_0)
      (let ((ready?_0 (view-ready? c_0 v_0)))
        (if (if ready?_0 (not (limit-view-posted? v_0)) #f)
          (begin
            (semaphore-post-all (limit-view-sema v_0))
            (set-limit-view-posted?! v_0 #t))
          (if (if (not ready?_0) (limit-view-posted? v_0) #f)
            (begin
              (set-limit-view-sema! v_0 (1/make-semaphore))
              (set-limit-view-posted?! v_0 #f))
            (void))))
      (void))))
(define refresh-limit-semas!
  (lambda (c_0)
    (let ((ls_0 (custodian-limit-state c_0)))
      (if ls_0
        (begin
          (refresh-view! c_0 (limit-state-own ls_0))
          (refresh-view! c_0 (limit-state-all ls_0)))
        (void)))))
(define adjust-limit-triggers!
  (let ((adjust-limit-triggers!_0
         (|#%name|
          adjust-limit-triggers!
          (lambda (c47_0 delta48_0 rec49_0 own?46_0)
            (letrec*
             ((loop_0
               (|#%name|
                loop
                (lambda (a_0)
                  (if (if a_0
                        (let ((or-part_0 (eq? a_0 c47_0)))
                          (if or-part_0
                            or-part_0
                            (not
                             (unsafe-unbox* (custodian-shut-down?-box a_0)))))
                        #f)
                    (let ((ls_0 (get-limit-state a_0)))
                      (let ((adjust!_0
                             (|#%name|
                              adjust!
                              (lambda (v_0)
                                (begin
                                  (if rec49_0
                                    (set-limit-view-last! v_0 rec49_0)
                                    (void))
                                  (set-limit-view-fired!
                                   v_0
                                   (+ (limit-view-fired v_0) delta48_0)))))))
                        (begin
                          (if (if own?46_0 (eq? a_0 c47_0) #f)
                            (adjust!_0 (limit-state-own ls_0))
                            (void))
                          (adjust!_0 (limit-state-all ls_0))
                          (refresh-limit-semas! a_0)
                          (loop_0 (custodian-parent a_0)))))
                    (void))))))
             (loop_0 c47_0))))))
    (case-lambda
     ((c_0 delta_0 rec_0) (adjust-limit-triggers!_0 c_0 delta_0 rec_0 #t))
     ((c_0 delta_0 rec_0 own?46_0)
      (adjust-limit-triggers!_0 c_0 delta_0 rec_0 own?46_0)))))
(define release-limit-triggers!
  (let ((release-limit-triggers!_0
         (|#%name|
          release-limit-triggers!
          (lambda (c51_0 own-only?50_0)
            (let ((ls_0 (custodian-limit-state c51_0)))
              (if ls_0
                (let ((n_0
                       (limit-view-fired
                        (if own-only?50_0
                          (limit-state-own ls_0)
                          (limit-state-all ls_0)))))
                  (begin
                    (if (zero? n_0)
                      (void)
                      (let ((p_0 (custodian-parent c51_0)))
                        (if p_0
                          (adjust-limit-triggers! p_0 (- n_0) #f #f)
                          (void))))
                    (refresh-limit-semas! c51_0)))
                (void)))))))
    (case-lambda
     ((c_0) (release-limit-triggers!_0 c_0 #f))
     ((c_0 own-only?50_0) (release-limit-triggers!_0 c_0 own-only?50_0)))))
(define record-limit-trigger!
  (lambda (tr_0)
    (let ((c_0 (limit-trigger-limit-cust tr_0)))
      (let ((limit_0 (limit-trigger-limit tr_0)))
        (let ((rec_0
               (vector
                'memory
                (limit-trigger-used tr_0)
                (memory-limit-amount limit_0)
                (limit-trigger-stop tr_0))))
          (begin
            (lock-custodians)
            (begin
              (|#%app| host:disable-interrupts)
              (let ((count?_0
                     (if (not (memory-limit-fired? limit_0))
                       (if (memq limit_0 (custodian-limits c_0)) #t #f)
                       #f)))
                (begin
                  (if count?_0 (set-memory-limit-fired?! limit_0 #t) (void))
                  (|#%app| host:enable-interrupts)
                  (adjust-limit-triggers! c_0 (if count?_0 1 0) rec_0)
                  (update-immediate-limit! c_0)
                  (unlock-custodians))))))))))
(define finish_2835
  (make-struct-type-install-properties
   '(custodian-limit-event)
   2
   0
   #f
   (list
    (cons prop:authentic #t)
    (cons
     1/prop:evt
     (lambda (e_0)
       (let ((c_0 (custodian-limit-event-c e_0)))
         (let ((get-view_0
                (|#%name|
                 get-view
                 (lambda ()
                   (let ((ls_0 (get-limit-state c_0)))
                     (if (custodian-limit-event-own? e_0)
                       (limit-state-own ls_0)
                       (limit-state-all ls_0)))))))
           (begin
             (lock-custodians)
             (let ((v_0 (get-view_0)))
               (begin
                 (if (limit-view-sema v_0)
                   (void)
                   (begin
                     (set-limit-view-sema! v_0 (1/make-semaphore))
                     (set-limit-view-posted?! v_0 #f)
                     (refresh-view! c_0 v_0)))
                 (let ((sema_0 (limit-view-sema v_0)))
                   (begin
                     (unlock-custodians)
                     (wrap-evt7.1
                      (semaphore-peek-evt3.1 sema_0)
                      (lambda (__0)
                        (begin
                          (lock-custodians)
                          (let ((last_0 (limit-view-last (get-view_0))))
                            (begin (unlock-custodians) last_0)))))))))))))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'custodian-limit-event))
(define struct:custodian-limit-event
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'custodian-limit-event
   #f
   (|#%nongenerative-uid| custodian-limit-event)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_2835 'proc)
   (finish_2835 'arity)
   #f
   |#%system-inspector|))
(define effect_2509 (finish_2835 struct:custodian-limit-event))
(define custodian-limit-event52.1
  (|#%name|
   custodian-limit-event
   (record-constructor
    (make-record-constructor-descriptor struct:custodian-limit-event #f #f))))
(define custodian-limit-event?
  (|#%name|
   custodian-limit-event?
   (record-predicate struct:custodian-limit-event)))
(define custodian-limit-event-c
  (|#%name|
   custodian-limit-event-c
   (record-accessor struct:custodian-limit-event 0)))
(define custodian-limit-event-own?
  (|#%name|
   custodian-limit-event-own?
   (record-accessor struct:custodian-limit-event 1)))
(define 1/custodian-limit-evt
  (let ((custodian-limit-evt_0
         (|#%name|
          custodian-limit-evt
          (lambda (c54_0 subordinates?53_0)
            (begin
              (if (1/custodian? c54_0)
                (void)
                (raise-argument-error 'custodian-limit-evt "custodian?" c54_0))
              (custodian-limit-event52.1 c54_0 (not subordinates?53_0)))))))
    (|#%name|
     custodian-limit-evt
     (case-lambda
      ((c_0) (custodian-limit-evt_0 c_0 #f))
      ((c_0 subordinates?53_0)
       (custodian-limit-evt_0 c_0 subordinates?53_0))))))
(define MB 1048576)
(define limit-check-budget
  (lambda (amount_0 use_0)
    (let ((app_0 (- (max 16777216 (quotient amount_0 10)) 8388608)))
      (max app_0 (- amount_0 use_0)))))
(define lower-accounting-trigger!
  (lambda (c_0)
    (begin
      (let ((lst_0 (custodian-limits c_0)))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((limit_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (call-with-values
                     (lambda ()
                       (if (if (memory-limit-armed? limit_0)
                             (eq? 'suspend (memory-limit-action limit_0))
                             #f)
                         (begin
                           (|#%app|
                            set-accounting-trigger!
                            (limit-check-budget
                             (memory-limit-amount limit_0)
                             (custodian-memory-use c_0))
                            'lower)
                           (values))
                         (values)))
                     (lambda () (for-loop_0 rest_0)))))
                (values))))))
         (for-loop_0 lst_0)))
      (void))))
(define add-account-root!
  (lambda (c_0 v_0)
    (begin
      (|#%app| host:disable-interrupts)
      (if (custodian-gc-roots c_0)
        (void)
        (set-custodian-gc-roots! c_0 (|#%app| host:unsafe-make-weak-hasheq)))
      (if (hash-ref (custodian-gc-roots c_0) v_0 #f)
        (void)
        (hash-set! (custodian-gc-roots c_0) v_0 'account))
      (check-limit-custodian c_0)
      (|#%app| host:enable-interrupts))))
(define custodians-with-limits (|#%app| host:unsafe-make-hasheq))
(define check-limit-custodian
  (let ((check-limit-custodian_0
         (|#%name|
          check-limit-custodian
          (lambda (limit-cust56_0 limits-changed?55_0)
            (begin
              (|#%app| host:disable-interrupts)
              (if (if limits-changed?55_0
                    limits-changed?55_0
                    (pair? (custodian-limits limit-cust56_0)))
                (begin
                  (mutex-acquire memory-limit-lock)
                  (if (custodian-own-memory-region? limit-cust56_0)
                    (begin
                      (hash-remove! custodians-with-limits limit-cust56_0)
                      (update-region-limit! limit-cust56_0))
                    (if (if (custodian-gc-roots limit-cust56_0)
                          (if (positive?
                               (hash-count
                                (custodian-gc-roots limit-cust56_0)))
                            (any-armed-limit? limit-cust56_0)
                            #f)
                          #f)
                      (begin
                        (hash-set! custodians-with-limits limit-cust56_0 #t)
                        (set! compute-memory-sizes
                          (max compute-memory-sizes 1))
                        (lower-accounting-trigger! limit-cust56_0))
                      (hash-remove! custodians-with-limits limit-cust56_0)))
                  (mutex-release memory-limit-lock))
                (void))
              (|#%app| host:enable-interrupts))))))
    (case-lambda
     ((limit-cust_0) (check-limit-custodian_0 limit-cust_0 #f))
     ((limit-cust_0 limits-changed?55_0)
      (check-limit-custodian_0 limit-cust_0 limits-changed?55_0)))))
(define update-region-limit!
  (lambda (c_0)
    (set-region-limit!
     c_0
     (if (not (unsafe-unbox* (custodian-shut-down?-box c_0)))
       (smallest-armed-amount
        (custodian-limits c_0)
        memory-limit-armed?
        memory-limit-amount)
       #f))))
(define check-region-limits!
  (lambda ()
    (begin
      (let ((lst_0 (region-limit-custodian-list)))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((c_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (begin
                      (let ((use_0
                             (|#%app|
                              host:memory-region-bytes
                              (custodian-memory-region c_0))))
                        (begin
                          (let ((lst_2
                                 (reached-limits
                                  (custodian-limits c_0)
                                  memory-limit-armed?
                                  memory-limit-amount
                                  use_0)))
                            (letrec*
                             ((for-loop_1
                               (|#%name|
                                for-loop
                                (lambda (lst_3)
                                  (if (pair? lst_3)
                                    (let ((limit_0 (unsafe-car lst_3)))
                                      (let ((rest_1 (unsafe-cdr lst_3)))
                                        (begin
                                          (begin
                                            (set-memory-limit-armed?!
                                             limit_0
                                             #f)
                                            (queue-limit-trigger!
                                             c_0
                                             limit_0
                                             use_0))
                                          (for-loop_1 rest_1))))
                                    (values))))))
                             (for-loop_1 lst_2)))
                          (void)
                          (update-region-limit! c_0)))
                      (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 lst_0)))
      (void))))
(define effect_2768
  (begin
    (void (|#%app| set-region-limit-callback! check-region-limits!))
    (void)))
(define remove-limit-custodian!
  (lambda (c_0)
    (begin
      (if (if (custodian-gc-roots c_0)
            (positive? (hash-count (custodian-gc-roots c_0)))
            #f)
        (|#%app|
         host:internal-error
         "remove-limit-custodian!: roots table is not empty")
        (void))
      (check-limit-custodian c_0))))
(define 1/make-custodian-box
  (|#%name|
   make-custodian-box
   (lambda (c_0 v_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'make-custodian-box "custodian?" c_0))
       (let ((b_0 (custodian-box1.1 v_0 (custodian-get-shutdown-sema c_0))))
         (begin
           (if (let ((temp116_0 (lambda (b_1) (set-custodian-box-v! b_1 #f))))
                 (do-custodian-register.1 #f #f #t #f #t c_0 b_0 temp116_0))
             (void)
             (raise-arguments-error
              'make-custodian-box
              "the custodian has been shut down"
              "custodian"
              c_0))
           b_0))))))
(define 1/custodian-box-value
  (|#%name|
   custodian-box-value
   (lambda (cb_0)
     (begin
       (if (1/custodian-box? cb_0)
         (void)
         (raise-argument-error 'custodian-box-value "custodian-box?" cb_0))
       (custodian-box-v cb_0)))))
(define raise-custodian-is-shut-down
  (lambda (who_0 c_0)
    (raise-arguments-error
     who_0
     "the custodian has been shut down"
     "custodian"
     c_0)))
(define thread-engine-for-roots (lambda (t_0) #f))
(define set-thread-engine-for-roots!
  (lambda (thread-engine_0) (set! thread-engine-for-roots thread-engine_0)))
(define futures-sync-for-custodian-shutdown (lambda (process-exit?_0) (void)))
(define future-scheduler-add-thread-custodian-mapping!
  (lambda (s_0 ht_0) (void)))
(define set-custodian-future-callbacks!
  (lambda (sync-shutdown_0 add-custodian-mapping_0)
    (begin
      (set! futures-sync-for-custodian-shutdown sync-shutdown_0)
      (set! future-scheduler-add-thread-custodian-mapping!
        add-custodian-mapping_0))))
(define add-place-future-thread-custodians!
  (lambda (pl_0 ht_0)
    (begin
      (let ((app_0 future-scheduler-add-thread-custodian-mapping!))
        (|#%app| app_0 (place-future-scheduler pl_0) ht_0))
      (let ((lst_0 (hash-keys (place-schedulers pl_0))))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((s_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (begin
                      (|#%app|
                       future-scheduler-add-thread-custodian-mapping!
                       s_0
                       ht_0)
                      (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 lst_0)))
      (void))))
(define memory-limit-lock (make-mutex))
(define compute-memory-sizes 0)
(define computed-memory-sizes? #f)
(define effect_2370
  (begin
    (void
     (|#%app|
      set-reachable-size-increments-callback!
      (lambda (call-with-size-increments_0)
        (if (zero? compute-memory-sizes)
          (begin
            (|#%app| set-accounting-trigger! #f 'replace)
            (|#%app|
             call-with-size-increments_0
             null
             null
             (lambda (sizes_0 custs_0) (void))))
          (|#%app|
           host:call-with-current-continuation-roots
           (lambda (k-roots_0)
             (let ((custodian-future-threads_0
                    (|#%app| host:unsafe-make-hasheq)))
               (begin
                 (add-place-future-thread-custodians!
                  initial-place
                  custodian-future-threads_0)
                 (call-with-values
                  (lambda ()
                    (letrec*
                     ((c-loop_0
                       (|#%name|
                        c-loop
                        (lambda (c_0 pl_0 accum-roots_0 accum-custs_0)
                          (begin
                            (set-custodian-memory-use! c_0 0)
                            (let ((gc-roots_0 (custodian-gc-roots c_0)))
                              (let ((roots_0
                                     (let ((app_0
                                            (hash-ref
                                             custodian-future-threads_0
                                             c_0
                                             null)))
                                       (append
                                        app_0
                                        (if gc-roots_0
                                          (hash-keys gc-roots_0)
                                          null)))))
                                (let ((host-regs_0
                                       (let ((pl_1 (custodian-place c_0)))
                                         (if (eq? (place-custodian pl_1) c_0)
                                           (list pl_1)
                                           null))))
                                  (letrec*
                                   ((loop_0
                                     (|#%name|
                                      loop
                                      (lambda (roots_1
                                               local-accum-roots_0
                                               accum-roots_1
                                               accum-custs_1)
                                        (if (null? roots_1)
                                          (let ((local-custs_0
                                                 (reverse$1
                                                  (letrec*
                                                   ((for-loop_0
                                                     (|#%name|
                                                      for-loop
                                                      (lambda (fold-var_0
                                                               lst_0)
                                                        (if (pair? lst_0)
                                                          (let ((root_0
                                                                 (unsafe-car
                                                                  lst_0)))
                                                            (let ((rest_0
                                                                   (unsafe-cdr
                                                                    lst_0)))
                                                              (let ((fold-var_1
                                                                     (cons
                                                                      c_0
                                                                      fold-var_0)))
                                                                (let ((fold-var_2
                                                                       (values
                                                                        fold-var_1)))
                                                                  (for-loop_0
                                                                   fold-var_2
                                                                   rest_0)))))
                                                          fold-var_0)))))
                                                   (for-loop_0
                                                    null
                                                    local-accum-roots_0)))))
                                            (let ((app_0
                                                   (append
                                                    (reverse$1
                                                     local-accum-roots_0)
                                                    accum-roots_1)))
                                              (values
                                               app_0
                                               (append
                                                local-custs_0
                                                accum-custs_1))))
                                          (if (1/custodian? (car roots_1))
                                            (call-with-values
                                             (lambda ()
                                               (c-loop_0
                                                (car roots_1)
                                                pl_0
                                                accum-roots_1
                                                accum-custs_1))
                                             (lambda (new-roots_0 new-custs_0)
                                               (loop_0
                                                (cdr roots_1)
                                                local-accum-roots_0
                                                new-roots_0
                                                new-custs_0)))
                                            (if (1/place? (car roots_1))
                                              (let ((pl_1 (car roots_1)))
                                                (let ((c_1
                                                       (place-custodian pl_1)))
                                                  (begin
                                                    (add-place-future-thread-custodians!
                                                     pl_1
                                                     custodian-future-threads_0)
                                                    (call-with-values
                                                     (lambda ()
                                                       (c-loop_0
                                                        c_1
                                                        pl_1
                                                        accum-roots_1
                                                        accum-custs_1))
                                                     (lambda (new-roots_0
                                                              new-custs_0)
                                                       (loop_0
                                                        (cdr roots_1)
                                                        local-accum-roots_0
                                                        new-roots_0
                                                        new-custs_0))))))
                                              (let ((root_0 (car roots_1)))
                                                (let ((new-local-roots_0
                                                       (cons
                                                        root_0
                                                        local-accum-roots_0)))
                                                  (let ((more-local-roots_0
                                                         (if (eq?
                                                              root_0
                                                              (place-current-thread
                                                               pl_0))
                                                           (let ((more-local-roots_0
                                                                  (cons
                                                                   (place-host-thread
                                                                    pl_0)
                                                                   new-local-roots_0)))
                                                             (if (eq?
                                                                  pl_0
                                                                  (unsafe-place-local-ref
                                                                   cell.1$2))
                                                               (append
                                                                k-roots_0
                                                                more-local-roots_0)
                                                               more-local-roots_0))
                                                           new-local-roots_0)))
                                                    (let ((even-more-local-roots_0
                                                           (let ((cond-val_0
                                                                  (|#%app|
                                                                   thread-engine-for-roots
                                                                   root_0)))
                                                             (if cond-val_0
                                                               (append
                                                                (|#%app|
                                                                 engine-roots
                                                                 cond-val_0)
                                                                more-local-roots_0)
                                                               more-local-roots_0))))
                                                      (loop_0
                                                       (cdr roots_1)
                                                       even-more-local-roots_0
                                                       accum-roots_1
                                                       accum-custs_1))))))))))))
                                   (loop_0
                                    roots_0
                                    (cons c_0 host-regs_0)
                                    accum-roots_0
                                    accum-custs_0))))))))))
                     (c-loop_0
                      initial-place-root-custodian
                      initial-place
                      null
                      null)))
                  (lambda (roots_0 custs_0)
                    (|#%app|
                     call-with-size-increments_0
                     roots_0
                     custs_0
                     (lambda (sizes_0 custs_1)
                       (begin
                         (letrec*
                          ((for-loop_0
                            (|#%name|
                             for-loop
                             (lambda (lst_0 lst_1)
                               (if (if (pair? lst_0) (pair? lst_1) #f)
                                 (let ((size_0 (unsafe-car lst_0)))
                                   (let ((rest_0 (unsafe-cdr lst_0)))
                                     (let ((c_0 (unsafe-car lst_1)))
                                       (let ((rest_1 (unsafe-cdr lst_1)))
                                         (begin
                                           (set-custodian-memory-use!
                                            c_0
                                            (+
                                             size_0
                                             (custodian-memory-use c_0)))
                                           (for-loop_0 rest_0 rest_1))))))
                                 (values))))))
                          (for-loop_0 sizes_0 custs_1))
                         (let ((next-trigger_0 #f))
                           (let ((any-limits?_0
                                  (letrec*
                                   ((c-loop_0
                                     (|#%name|
                                      c-loop
                                      (lambda (c_0)
                                        (let ((gc-roots_0
                                               (custodian-gc-roots c_0)))
                                          (let ((roots_1
                                                 (let ((app_0
                                                        (hash-ref
                                                         custodian-future-threads_0
                                                         c_0
                                                         null)))
                                                   (append
                                                    app_0
                                                    (if gc-roots_0
                                                      (hash-keys gc-roots_0)
                                                      null)))))
                                            (let ((any-limits?_0
                                                   (letrec*
                                                    ((for-loop_0
                                                      (|#%name|
                                                       for-loop
                                                       (lambda (any-limits?_0
                                                                lst_0)
                                                         (if (pair? lst_0)
                                                           (let ((root_0
                                                                  (unsafe-car
                                                                   lst_0)))
                                                             (let ((rest_0
                                                                    (unsafe-cdr
                                                                     lst_0)))
                                                               (let ((any-limits?_1
                                                                      (if (let ((or-part_0
                                                                                 (1/custodian?
                                                                                  root_0)))
                                                                            (if or-part_0
                                                                              or-part_0
                                                                              (1/place?
                                                                               root_0)))
                                                                        (let ((any-limits?_1
                                                                               (let ((next-c_0
                                                                                      (if (1/custodian?
                                                                                           root_0)
                                                                                        root_0
                                                                                        (place-custodian
                                                                                         root_0))))
                                                                                 (let ((root-any-limits?_0
                                                                                        (c-loop_0
                                                                                         next-c_0)))
                                                                                   (begin
                                                                                     (set-custodian-memory-use!
                                                                                      c_0
                                                                                      (let ((app_0
                                                                                             (custodian-memory-use
                                                                                              next-c_0)))
                                                                                        (+
                                                                                         app_0
                                                                                         (custodian-memory-use
                                                                                          c_0))))
                                                                                     (if root-any-limits?_0
                                                                                       root-any-limits?_0
                                                                                       any-limits?_0))))))
                                                                          (values
                                                                           any-limits?_1))
                                                                        any-limits?_0)))
                                                                 (for-loop_0
                                                                  any-limits?_1
                                                                  rest_0))))
                                                           any-limits?_0)))))
                                                    (for-loop_0 #f roots_1))))
                                              (let ((use_0
                                                     (custodian-memory-use
                                                      c_0)))
                                                (let ((limits_0
                                                       (if (custodian-own-memory-region?
                                                            c_0)
                                                         null
                                                         (custodian-limits
                                                          c_0))))
                                                  (let ((any-armed?_0
                                                         (letrec*
                                                          ((for-loop_0
                                                            (|#%name|
                                                             for-loop
                                                             (lambda (any-armed?_0
                                                                      lst_0)
                                                               (if (pair?
                                                                    lst_0)
                                                                 (let ((limit_0
                                                                        (unsafe-car
                                                                         lst_0)))
                                                                   (let ((rest_0
                                                                          (unsafe-cdr
                                                                           lst_0)))
                                                                     (let ((any-armed?_1
                                                                            (if (memory-limit-armed?
                                                                                 limit_0)
                                                                              (let ((any-armed?_1
                                                                                     (if (<=
                                                                                          (memory-limit-amount
                                                                                           limit_0)
                                                                                          use_0)
                                                                                       (begin
                                                                                         (set-memory-limit-armed?!
                                                                                          limit_0
                                                                                          #f)
                                                                                         (queue-limit-trigger!
                                                                                          c_0
                                                                                          limit_0
                                                                                          use_0)
                                                                                         any-armed?_0)
                                                                                       (begin
                                                                                         (if (eq?
                                                                                              'suspend
                                                                                              (memory-limit-action
                                                                                               limit_0))
                                                                                           (let ((budget_0
                                                                                                  (limit-check-budget
                                                                                                   (memory-limit-amount
                                                                                                    limit_0)
                                                                                                   use_0)))
                                                                                             (if (let ((or-part_0
                                                                                                        (not
                                                                                                         next-trigger_0)))
                                                                                                   (if or-part_0
                                                                                                     or-part_0
                                                                                                     (<
                                                                                                      budget_0
                                                                                                      next-trigger_0)))
                                                                                               (set! next-trigger_0
                                                                                                 budget_0)
                                                                                               (void)))
                                                                                           (void))
                                                                                         #t))))
                                                                                (values
                                                                                 any-armed?_1))
                                                                              any-armed?_0)))
                                                                       (for-loop_0
                                                                        any-armed?_1
                                                                        rest_0))))
                                                                 any-armed?_0)))))
                                                          (for-loop_0
                                                           #f
                                                           limits_0))))
                                                    (begin
                                                      (if (let ((or-part_0
                                                                 (not
                                                                  any-armed?_0)))
                                                            (if or-part_0
                                                              or-part_0
                                                              (let ((or-part_1
                                                                     (not
                                                                      (custodian-gc-roots
                                                                       c_0))))
                                                                (if or-part_1
                                                                  or-part_1
                                                                  (zero?
                                                                   (hash-count
                                                                    (custodian-gc-roots
                                                                     c_0)))))))
                                                        (hash-remove!
                                                         custodians-with-limits
                                                         c_0)
                                                        (void))
                                                      (if any-limits?_0
                                                        any-limits?_0
                                                        any-armed?_0))))))))))))
                                   (c-loop_0 initial-place-root-custodian))))
                             (begin
                               (|#%app|
                                set-accounting-trigger!
                                next-trigger_0
                                'replace)
                               (if any-limits?_0
                                 (void)
                                 (set! compute-memory-sizes
                                   (sub1 compute-memory-sizes)))
                               (set! computed-memory-sizes? #t)))))))))))))))))
    (void)))
(define effect_2316
  (begin
    (void
     (|#%app|
      set-custodian-memory-use-proc!
      (lambda (c_0 all_0)
        (begin
          (if (1/custodian? c_0)
            (void)
            (raise-argument-error
             'current-memory-use
             "(or/c #f 'cumulative 'peak custodian?)"
             c_0))
          (if (eq? c_0 initial-place-root-custodian)
            all_0
            (if (custodian-own-memory-region? c_0)
              (|#%app| host:memory-region-bytes (custodian-memory-region c_0))
              (begin
                (if (begin
                      (start-atomic/no-gc-interrupts)
                      (begin0
                        (begin
                          (mutex-acquire memory-limit-lock)
                          (if (zero? compute-memory-sizes)
                            (begin
                              (set! computed-memory-sizes? #f)
                              (set! compute-memory-sizes 2)
                              (mutex-release memory-limit-lock)
                              #t)
                            (let ((done?_0 computed-memory-sizes?))
                              (begin
                                (mutex-release memory-limit-lock)
                                (not done?_0)))))
                        (end-atomic/no-gc-interrupts)))
                  (collect-garbage)
                  (void))
                (custodian-memory-use c_0))))))))
    (void)))
(define custodian-check-immediate-limit
  (lambda (mref_0 n_0)
    (if (in-atomic-mode?)
      (void)
      (letrec*
       ((retry_0
         (|#%name|
          retry
          (lambda ()
            (let ((suspend-c_0
                   (letrec*
                    ((loop_0
                      (|#%name|
                       loop
                       (lambda (mref_1)
                         (let ((c_0
                                (if mref_1
                                  (custodian-reference->custodian mref_1)
                                  #f)))
                           (if (not c_0)
                             #f
                             (let ((limit_0 (custodian-immediate-limit c_0)))
                               (begin
                                 (if (if limit_0 (>= n_0 limit_0) #f)
                                   (raise
                                    (let ((app_0
                                           (let ((msg_0 "out of memory"))
                                             (error-message->adjusted-string
                                              #f
                                              'racket/primitive
                                              msg_0
                                              'racket/primitive))))
                                      (|#%app|
                                       exn:fail:out-of-memory
                                       app_0
                                       (current-continuation-marks))))
                                   (void))
                                 (let ((suspend-limit_0
                                        (custodian-immediate-suspend-limit
                                         c_0)))
                                   (if (if suspend-limit_0
                                         (>= n_0 suspend-limit_0)
                                         #f)
                                     c_0
                                     (loop_0
                                      (custodian-parent-reference
                                       c_0))))))))))))
                    (loop_0 mref_0))))
              (if suspend-c_0
                (begin
                  (start-atomic)
                  (begin0
                    (trigger-immediate-suspend! suspend-c_0 n_0)
                    (end-atomic/no-barrier-exit))
                  (|#%app| post-shutdown-action)
                  (retry_0))
                (void)))))))
       (retry_0)))))
(define trigger-immediate-suspend!
  (lambda (c_0 n_0)
    (begin
      (lock-custodians)
      (begin
        (|#%app| host:disable-interrupts)
        (let ((limit_0
               (let ((lst_0 (custodian-limits c_0)))
                 (letrec*
                  ((for-loop_0
                    (|#%name|
                     for-loop
                     (lambda (limit_0 lst_1)
                       (if (pair? lst_1)
                         (let ((l_0 (unsafe-car lst_1)))
                           (let ((rest_0 (unsafe-cdr lst_1)))
                             (let ((limit_1
                                    (if (if (memory-limit-armed? l_0)
                                          (if (not (memory-limit-stop l_0))
                                            (if (eq?
                                                 'suspend
                                                 (memory-limit-action l_0))
                                              (>=
                                               n_0
                                               (memory-limit-amount l_0))
                                              #f)
                                            #f)
                                          #f)
                                      (let ((limit_1
                                             (if (let ((or-part_0
                                                        (not limit_0)))
                                                   (if or-part_0
                                                     or-part_0
                                                     (<
                                                      (memory-limit-amount l_0)
                                                      (memory-limit-amount
                                                       limit_0))))
                                               l_0
                                               limit_0)))
                                        (values limit_1))
                                      limit_0)))
                               (for-loop_0 limit_1 rest_0))))
                         limit_0)))))
                  (for-loop_0 #f lst_0)))))
          (begin
            (if limit_0 (set-memory-limit-armed?! limit_0 #f) (void))
            (|#%app| host:enable-interrupts)
            (update-immediate-limit! c_0)
            (unlock-custodians)
            (if limit_0
              (begin
                (do-custodian-suspend-all c_0)
                (record-limit-trigger!
                 (limit-trigger28.1
                  c_0
                  limit_0
                  c_0
                  (+ (custodian-memory-use c_0) n_0)
                  #f)))
              (void))))))))
(define finish_2073
  (make-struct-type-install-properties
   '(thread)
   28
   0
   struct:node
   (let ((app_0 (cons prop:sealed #t)))
     (let ((app_1 (cons prop:authentic #t)))
       (let ((app_2 (cons prop:object-name 0)))
         (let ((app_3
                (cons
                 1/prop:evt
                 (lambda (t_0)
                   (wrap-evt7.1
                    (get-thread-dead-evt t_0)
                    (lambda (v_0) t_0))))))
           (let ((app_4
                  (cons
                   prop:waiter
                   (let ((temp65_0
                          (lambda (t_0 i-cb_0)
                            (thread-deschedule!.1 void t_0 #f i-cb_0))))
                     (let ((temp66_0
                            (lambda (t_0 v_0)
                              (begin (thread-reschedule! t_0) v_0))))
                       (make-waiter-methods.1 temp66_0 temp65_0))))))
             (list
              app_0
              app_1
              app_2
              app_3
              app_4
              (cons host:prop:unsafe-authentic-override #t)))))))
   (current-inspector)
   #f
   '(0 2 7)
   #f
   'thread))
(define struct:thread
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread
   struct:node
   (|#%nongenerative-uid| thread)
   #t
   #f
   '(28 . 268435322)
   'make-struct-type
   (finish_2073 'proc)
   (finish_2073 'arity)
   #f
   |#%system-inspector|))
(define effect_2668 (finish_2073 struct:thread))
(define thread1.1
  (|#%name|
   thread
   (record-constructor
    (make-record-constructor-descriptor struct:thread #f #f))))
(define 1/thread? (|#%name| thread? (record-predicate struct:thread)))
(define thread-name (|#%name| thread-name (record-accessor struct:thread 0)))
(define thread-engine
  (|#%name| thread-engine (record-accessor struct:thread 1)))
(define thread-parent
  (|#%name| thread-parent (record-accessor struct:thread 2)))
(define thread-sleeping
  (|#%name| thread-sleeping (record-accessor struct:thread 3)))
(define thread-sched-info
  (|#%name| thread-sched-info (record-accessor struct:thread 4)))
(define thread-custodian-references
  (|#%name| thread-custodian-references (record-accessor struct:thread 5)))
(define thread-transitive-resumes
  (|#%name| thread-transitive-resumes (record-accessor struct:thread 6)))
(define thread-suspend-to-kill?
  (|#%name| thread-suspend-to-kill? (record-accessor struct:thread 7)))
(define thread-kill-callbacks
  (|#%name| thread-kill-callbacks (record-accessor struct:thread 8)))
(define thread-suspend+resume-callbacks
  (|#%name| thread-suspend+resume-callbacks (record-accessor struct:thread 9)))
(define thread-descheduled?
  (|#%name| thread-descheduled? (record-accessor struct:thread 10)))
(define thread-interrupt-callback
  (|#%name| thread-interrupt-callback (record-accessor struct:thread 11)))
(define 1/thread-dead-evt
  (|#%name| thread-dead-evt (record-accessor struct:thread 12)))
(define thread-suspended-box
  (|#%name| thread-suspended-box (record-accessor struct:thread 13)))
(define thread-suspended-evt
  (|#%name| thread-suspended-evt (record-accessor struct:thread 14)))
(define thread-resumed-evt
  (|#%name| thread-resumed-evt (record-accessor struct:thread 15)))
(define thread-user-suspended?
  (|#%name| thread-user-suspended? (record-accessor struct:thread 16)))
(define thread-custodian-paused?
  (|#%name| thread-custodian-paused? (record-accessor struct:thread 17)))
(define thread-pending-break
  (|#%name| thread-pending-break (record-accessor struct:thread 18)))
(define thread-ignore-break-cells
  (|#%name| thread-ignore-break-cells (record-accessor struct:thread 19)))
(define thread-forward-break-to
  (|#%name| thread-forward-break-to (record-accessor struct:thread 20)))
(define thread-nested-lock-region
  (|#%name| thread-nested-lock-region (record-accessor struct:thread 21)))
(define thread-mailbox
  (|#%name| thread-mailbox (record-accessor struct:thread 22)))
(define thread-mailbox-wakeups
  (|#%name| thread-mailbox-wakeups (record-accessor struct:thread 23)))
(define thread-results
  (|#%name| thread-results (record-accessor struct:thread 24)))
(define thread-cpu-time
  (|#%name| thread-cpu-time (record-accessor struct:thread 25)))
(define thread-memory-region
  (|#%name| thread-memory-region (record-accessor struct:thread 26)))
(define thread-future
  (|#%name| thread-future (record-accessor struct:thread 27)))
(define set-thread-engine!
  (|#%name| set-thread-engine! (record-mutator struct:thread 1)))
(define set-thread-sleeping!
  (|#%name| set-thread-sleeping! (record-mutator struct:thread 3)))
(define set-thread-sched-info!
  (|#%name| set-thread-sched-info! (record-mutator struct:thread 4)))
(define set-thread-custodian-references!
  (|#%name| set-thread-custodian-references! (record-mutator struct:thread 5)))
(define set-thread-transitive-resumes!
  (|#%name| set-thread-transitive-resumes! (record-mutator struct:thread 6)))
(define set-thread-kill-callbacks!
  (|#%name| set-thread-kill-callbacks! (record-mutator struct:thread 8)))
(define set-thread-suspend+resume-callbacks!
  (|#%name|
   set-thread-suspend+resume-callbacks!
   (record-mutator struct:thread 9)))
(define set-thread-descheduled?!
  (|#%name| set-thread-descheduled?! (record-mutator struct:thread 10)))
(define set-thread-interrupt-callback!
  (|#%name| set-thread-interrupt-callback! (record-mutator struct:thread 11)))
(define set-thread-dead-evt!
  (|#%name| set-thread-dead-evt! (record-mutator struct:thread 12)))
(define set-thread-suspended-box!
  (|#%name| set-thread-suspended-box! (record-mutator struct:thread 13)))
(define set-thread-suspended-evt!
  (|#%name| set-thread-suspended-evt! (record-mutator struct:thread 14)))
(define set-thread-resumed-evt!
  (|#%name| set-thread-resumed-evt! (record-mutator struct:thread 15)))
(define set-thread-user-suspended?!
  (|#%name| set-thread-user-suspended?! (record-mutator struct:thread 16)))
(define set-thread-custodian-paused?!
  (|#%name| set-thread-custodian-paused?! (record-mutator struct:thread 17)))
(define set-thread-pending-break!
  (|#%name| set-thread-pending-break! (record-mutator struct:thread 18)))
(define set-thread-ignore-break-cells!
  (|#%name| set-thread-ignore-break-cells! (record-mutator struct:thread 19)))
(define set-thread-forward-break-to!
  (|#%name| set-thread-forward-break-to! (record-mutator struct:thread 20)))
(define set-thread-nested-lock-region!
  (|#%name| set-thread-nested-lock-region! (record-mutator struct:thread 21)))
(define set-thread-mailbox!
  (|#%name| set-thread-mailbox! (record-mutator struct:thread 22)))
(define set-thread-mailbox-wakeups!
  (|#%name| set-thread-mailbox-wakeups! (record-mutator struct:thread 23)))
(define set-thread-results!
  (|#%name| set-thread-results! (record-mutator struct:thread 24)))
(define set-thread-cpu-time!
  (|#%name| set-thread-cpu-time! (record-mutator struct:thread 25)))
(define set-thread-memory-region!
  (|#%name| set-thread-memory-region! (record-mutator struct:thread 26)))
(define set-thread-future!
  (|#%name| set-thread-future! (record-mutator struct:thread 27)))
(define cell.1$1 (unsafe-make-place-local #f))
(define 1/current-thread
  (|#%name|
   current-thread
   (lambda ()
     (let ((cond-val_0 (1/current-future)))
       (if cond-val_0
         (let ((or-part_0 (|#%app| future->thread cond-val_0)))
           (if or-part_0
             or-part_0
             (begin (future-barrier) (current-thread/in-racket))))
         (current-thread/in-racket))))))
(define thread-engine-block
  (lambda () (begin (future-barrier) (engine-block) (future-barrier-exit))))
(define do-make-thread.1
  (|#%name|
   do-make-thread
   (lambda (at-root?4_0
            break-enabled-cell7_0
            custodian3_0
            initial?5_0
            keep-result?9_0
            name2_0
            schedule?8_0
            suspend-to-kill?6_0
            when-registered10_0
            who20_0
            proc21_0)
     (let ((name_0
            (if (eq? name2_0 unsafe-undefined)
              (object-name proc21_0)
              name2_0)))
       (let ((c_0
              (if (eq? custodian3_0 unsafe-undefined)
                (1/current-custodian)
                custodian3_0)))
         (let ((break-enabled-cell_0
                (if (eq? break-enabled-cell7_0 unsafe-undefined)
                  (if (if initial?5_0 initial?5_0 at-root?4_0)
                    break-enabled-default-cell
                    (inheritable-break-enabled-cell))
                  break-enabled-cell7_0)))
           (let ((p_0
                  (if (if at-root?4_0 at-root?4_0 initial?5_0)
                    (unsafe-place-local-ref cell.1)
                    (1/current-thread-group))))
             (let ((cells_0
                    (|#%app|
                     make-engine-thread-cell-state
                     break-enabled-cell_0
                     at-root?4_0)))
               (let ((e_0
                      (|#%app|
                       make-engine
                       proc21_0
                       (default-continuation-prompt-tag)
                       no-results-on-abort-handler
                       cells_0
                       at-root?4_0)))
                 (let ((t_0
                        (let ((app_0 (make-queue)))
                          (thread1.1
                           'none
                           'none
                           name_0
                           e_0
                           p_0
                           #f
                           #f
                           null
                           null
                           suspend-to-kill?6_0
                           null
                           null
                           (not schedule?8_0)
                           (if schedule?8_0 #f 'future)
                           #f
                           #f
                           #f
                           #f
                           #f
                           #f
                           #f
                           #f
                           #f
                           #f
                           app_0
                           null
                           (if keep-result?9_0 'pending 'pending/none)
                           0
                           (if c_0 (custodian-memory-region c_0) 0)
                           #f))))
                   (begin
                     (|#%app|
                      (begin
                        (start-atomic)
                        (begin0
                          (let ((cref_0
                                 (if c_0
                                   (custodian-register-thread
                                    c_0
                                    t_0
                                    remove-thread-custodian)
                                   #f)))
                            (if (let ((or-part_0 (not c_0)))
                                  (if or-part_0 or-part_0 cref_0))
                              (begin
                                (set-thread-custodian-references!
                                 t_0
                                 (list cref_0))
                                (if schedule?8_0
                                  (if (if c_0
                                        (if (any-custodian-paused?)
                                          (custodian-paused-in-chain? c_0)
                                          #f)
                                        #f)
                                    (begin
                                      (set-thread-custodian-paused! t_0 #t)
                                      (set-thread-suspended?! t_0 #t)
                                      (set-thread-descheduled?! t_0 #t))
                                    (thread-group-add! p_0 t_0))
                                  (void))
                                (|#%app| when-registered10_0 t_0 cells_0)
                                void)
                              (lambda ()
                                (raise-arguments-error
                                 who20_0
                                 "the custodian has been shut down"
                                 "custodian"
                                 c_0))))
                          (end-atomic))))
                     t_0)))))))))))
(define make-thread
  (let ((thread_0
         (|#%name|
          thread
          (lambda (proc71_0 keep-result?70_0)
            (begin
              (if (if (procedure? proc71_0)
                    (procedure-arity-includes? proc71_0 0)
                    #f)
                (void)
                (raise-argument-error
                 'thread
                 "(procedure-arity-includes/c 0)"
                 proc71_0))
              (if (let ((or-part_0 (not keep-result?70_0)))
                    (if or-part_0 or-part_0 (eq? keep-result?70_0 'results)))
                (void)
                (raise-argument-error
                 'thread
                 "(or/c #f 'results)"
                 keep-result?70_0))
              (do-make-thread.1
               #f
               unsafe-undefined
               unsafe-undefined
               #f
               keep-result?70_0
               unsafe-undefined
               #t
               #f
               void
               'thread
               proc71_0))))))
    (|#%name|
     thread
     (case-lambda
      ((proc_0) (thread_0 proc_0 #f))
      ((proc_0 keep-result?70_0) (thread_0 proc_0 keep-result?70_0))))))
(define 1/thread/suspend-to-kill
  (|#%name|
   thread/suspend-to-kill
   (lambda (proc_0)
     (begin
       (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 0) #f)
         (void)
         (raise-argument-error
          'thread/suspend-to-kill
          "(procedure-arity-includes/c 0)"
          proc_0))
       (do-make-thread.1
        #f
        unsafe-undefined
        unsafe-undefined
        #f
        #f
        unsafe-undefined
        #t
        #t
        void
        'thread/suspend-to-kill
        proc_0)))))
(define make-initial-thread
  (lambda (thunk_0)
    (let ((t_0
           (do-make-thread.1
            #f
            unsafe-undefined
            unsafe-undefined
            #t
            #f
            unsafe-undefined
            #t
            #f
            void
            'thread
            thunk_0)))
      (begin (unsafe-place-local-set! cell.1$1 t_0) t_0))))
(define 1/unsafe-thread-at-root
  (|#%name|
   unsafe-thread-at-root
   (lambda (proc_0)
     (|#%app|
      (if (current-thread/in-racket)
        (lambda (thunk_0) (|#%app| thunk_0))
        host:call-as-asynchronous-callback)
      (lambda ()
        (let ((root-custodian85_0 (unsafe-place-local-ref cell.2$4)))
          (do-make-thread.1
           #t
           unsafe-undefined
           root-custodian85_0
           #f
           #f
           unsafe-undefined
           #t
           #f
           void
           'unsafe-thread-at-root
           proc_0)))))))
(define no-results-on-abort-handler
  (case-lambda
   ((abort-thunk_0)
    (begin
      (if (if (procedure? abort-thunk_0)
            (procedure-arity-includes? abort-thunk_0 0)
            #f)
        (void)
        (raise-argument-error
         'thread-continuation-prompt-handler
         "(procedure-arity-includes/c 0)"
         abort-thunk_0))
      (set-thread-results! (1/current-thread) #f)
      (call-with-continuation-prompt
       abort-thunk_0
       (default-continuation-prompt-tag)
       #f)))
   (args_0
    (apply
     raise-result-arity-error
     'call-with-continuation-prompt
     1
     "\n  in: application of thread prompt handler"
     args_0))))
(define thread-maybe-set-results!
  (lambda (t_0 results_0)
    (let ((v_0 (thread-results t_0)))
      (if v_0
        (set-thread-results!
         t_0
         (if (eq? v_0 'pending) results_0 (list (void))))
        (void)))))
(define thread-suspended?
  (lambda (t_0)
    (let ((b_0 (thread-suspended-box t_0)))
      (if b_0 (if (unbox b_0) #t #f) #f))))
(define set-thread-suspended?!
  (lambda (t_0 suspended?_0)
    (let ((b_0
           (let ((or-part_0 (thread-suspended-box t_0)))
             (if or-part_0
               or-part_0
               (let ((b_0 (box #f)))
                 (begin (set-thread-suspended-box! t_0 b_0) b_0))))))
      (set-box! b_0 (if suspended?_0 t_0 #f)))))
(define 1/thread-running?
  (|#%name|
   thread-running?
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'thread-running? "thread?" t_0))
       (start-atomic)
       (begin0
         (if (not (eq? 'done (thread-engine t_0)))
           (not (thread-suspended? t_0))
           #f)
         (end-atomic))))))
(define is-thread-dead? (lambda (t_0) (eq? 'done (thread-engine t_0))))
(define 1/thread-dead?
  (|#%name|
   thread-dead?
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'thread-dead? "thread?" t_0))
       (start-atomic)
       (begin0 (is-thread-dead? t_0) (end-atomic))))))
(define thread-dead!
  (lambda (t_0)
    (begin
      (set-thread-engine! t_0 'done)
      (if (eqv? (thread-memory-region t_0) 0)
        (void)
        (begin
          (set-thread-memory-region! t_0 0)
          (if (eq? t_0 (current-thread/in-racket))
            (|#%app| host:set-allocation-region! 0)
            (void))))
      (run-interrupt-callback t_0)
      (let ((dead-evt_0 (1/thread-dead-evt t_0)))
        (if dead-evt_0
          (begin
            (semaphore-post-all dead-evt_0)
            (if (dead-evt? dead-evt_0)
              (begin
                (let ((lst_0 (dead-evt-custodian-references dead-evt_0)))
                  (letrec*
                   ((for-loop_0
                     (|#%name|
                      for-loop
                      (lambda (lst_1)
                        (if (pair? lst_1)
                          (let ((cr_0 (unsafe-car lst_1)))
                            (let ((rest_0 (unsafe-cdr lst_1)))
                              (begin
                                (1/unsafe-custodian-unregister dead-evt_0 cr_0)
                                (for-loop_0 rest_0))))
                          (values))))))
                   (for-loop_0 lst_0)))
                (void)
                (set-dead-evt-custodian-references! dead-evt_0 null))
              (void)))
          (void)))
      (let ((suspended-evt_0 (thread-suspended-evt t_0)))
        (if (suspend-evt? suspended-evt_0)
          (let ((sema_0 (suspend-resume-evt-sema suspended-evt_0)))
            (if (suspend-semaphore? sema_0)
              (begin
                (let ((lst_0 (suspend-semaphore-custodian-references sema_0)))
                  (letrec*
                   ((for-loop_0
                     (|#%name|
                      for-loop
                      (lambda (lst_1)
                        (if (pair? lst_1)
                          (let ((cr_0 (unsafe-car lst_1)))
                            (let ((rest_0 (unsafe-cdr lst_1)))
                              (begin
                                (1/unsafe-custodian-unregister sema_0 cr_0)
                                (for-loop_0 rest_0))))
                          (values))))))
                   (for-loop_0 lst_0)))
                (void))
              (void)))
          (void)))
      (if (thread-descheduled? t_0)
        (void)
        (begin
          (thread-group-remove! (thread-parent t_0) t_0)
          (thread-did-work!)))
      (remove-from-sleeping-threads! t_0)
      (if (thread-custodian-paused? t_0)
        (set-thread-custodian-paused! t_0 #f)
        (void))
      (run-kill-callbacks! t_0)
      (set-thread-suspend+resume-callbacks! t_0 null)
      (set-thread-nested-lock-region! t_0 #f)
      (if (thread-forward-break-to t_0)
        (let ((temp89_0 (thread-forward-break-to t_0)))
          (do-break-thread.1 #t temp89_0 'break #f))
        (void))
      (let ((lst_0 (thread-custodian-references t_0)))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((cr_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (begin
                      (1/unsafe-custodian-unregister t_0 cr_0)
                      (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 lst_0)))
      (void)
      (set-thread-custodian-references! t_0 null)
      (set-thread-mailbox! t_0 #f)
      (set-thread-mailbox-wakeups! t_0 null))))
(define thread-init-kill-callback!
  (lambda (t_0 cb_0) (set-thread-kill-callbacks! t_0 (vector null cb_0))))
(define thread-push-kill-callback!
  (lambda (cb_0)
    (let ((t_0 (1/current-thread)))
      (let ((kcbs_0 (thread-kill-callbacks t_0)))
        (if (vector? kcbs_0)
          (letrec*
           ((loop_0
             (|#%name|
              loop
              (lambda ()
                (let ((cbs_0 (vector-ref kcbs_0 0)))
                  (if (unsafe-vector*-cas! kcbs_0 0 cbs_0 (cons cb_0 cbs_0))
                    (void)
                    (loop_0)))))))
           (loop_0))
          (set-thread-kill-callbacks! t_0 (cons cb_0 kcbs_0)))))))
(define thread-pop-kill-callback!
  (lambda ()
    (let ((t_0 (1/current-thread)))
      (let ((kcbs_0 (thread-kill-callbacks t_0)))
        (if (vector? kcbs_0)
          (letrec*
           ((loop_0
             (|#%name|
              loop
              (lambda ()
                (let ((cbs_0 (vector-ref kcbs_0 0)))
                  (if (unsafe-vector*-cas! kcbs_0 0 cbs_0 (cdr cbs_0))
                    (void)
                    (loop_0)))))))
           (loop_0))
          (set-thread-kill-callbacks! t_0 (cdr kcbs_0)))))))
(define 1/kill-thread
  (|#%name|
   kill-thread
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'kill-thread "thread?" t_0))
       (check-current-custodian-manages 'kill-thread t_0)
       (if (thread-suspend-to-kill? t_0)
         (|#%app|
          (begin (start-atomic) (begin0 (do-thread-suspend t_0) (end-atomic))))
         (begin
           (start-atomic)
           (begin0
             (begin (do-kill-thread t_0) (void))
             (end-atomic/no-barrier-exit))
           (if (eq? t_0 (1/current-thread))
             (begin
               (if (eq? t_0 (unsafe-place-local-ref cell.1$1))
                 (force-exit 0)
                 (void))
               (thread-engine-block))
             (void))
           (1/check-for-break)))))))
(define do-kill-thread
  (lambda (t_0) (if (is-thread-dead? t_0) (void) (thread-dead! t_0))))
(define remove-thread-custodian
  (lambda (t_0 c_0)
    (let ((new-crs_0
           (reverse$1
            (let ((lst_0 (thread-custodian-references t_0)))
              (letrec*
               ((for-loop_0
                 (|#%name|
                  for-loop
                  (lambda (fold-var_0 lst_1)
                    (if (pair? lst_1)
                      (let ((cref_0 (unsafe-car lst_1)))
                        (let ((rest_0 (unsafe-cdr lst_1)))
                          (let ((fold-var_1
                                 (if (custodian-manages-reference? c_0 cref_0)
                                   fold-var_0
                                   (let ((fold-var_1 (cons cref_0 fold-var_0)))
                                     (values fold-var_1)))))
                            (for-loop_0 fold-var_1 rest_0))))
                      fold-var_0)))))
               (for-loop_0 null lst_0))))))
      (begin
        (set-thread-custodian-references! t_0 new-crs_0)
        (if (null? new-crs_0)
          (if (thread-suspend-to-kill? t_0)
            (do-thread-suspend t_0)
            (do-kill-thread t_0))
          (void))
        (defer-pause-update! t_0)))))
(define remove-dead-evt-custodian
  (lambda (evt_0 c_0)
    (let ((new-crs_0
           (reverse$1
            (let ((lst_0 (dead-evt-custodian-references evt_0)))
              (letrec*
               ((for-loop_0
                 (|#%name|
                  for-loop
                  (lambda (fold-var_0 lst_1)
                    (if (pair? lst_1)
                      (let ((cref_0 (unsafe-car lst_1)))
                        (let ((rest_0 (unsafe-cdr lst_1)))
                          (let ((fold-var_1
                                 (if (custodian-manages-reference? c_0 cref_0)
                                   fold-var_0
                                   (let ((fold-var_1 (cons cref_0 fold-var_0)))
                                     (values fold-var_1)))))
                            (for-loop_0 fold-var_1 rest_0))))
                      fold-var_0)))))
               (for-loop_0 null lst_0))))))
      (begin
        (set-dead-evt-custodian-references! evt_0 new-crs_0)
        (if (null? new-crs_0) (semaphore-post-all evt_0) (void))))))
(define remove-suspend-semaphore-custodian
  (lambda (sema_0 c_0)
    (let ((new-crs_0
           (reverse$1
            (let ((lst_0 (suspend-semaphore-custodian-references sema_0)))
              (letrec*
               ((for-loop_0
                 (|#%name|
                  for-loop
                  (lambda (fold-var_0 lst_1)
                    (if (pair? lst_1)
                      (let ((cref_0 (unsafe-car lst_1)))
                        (let ((rest_0 (unsafe-cdr lst_1)))
                          (let ((fold-var_1
                                 (if (custodian-manages-reference? c_0 cref_0)
                                   fold-var_0
                                   (let ((fold-var_1 (cons cref_0 fold-var_0)))
                                     (values fold-var_1)))))
                            (for-loop_0 fold-var_1 rest_0))))
                      fold-var_0)))))
               (for-loop_0 null lst_0))))))
      (begin
        (set-suspend-semaphore-custodian-references! sema_0 new-crs_0)
        (if (null? new-crs_0) (semaphore-post-all sema_0) (void))))))
(define check-current-custodian-manages
  (lambda (who_0 t_0)
    (let ((c_0 (1/current-custodian)))
      (if (let ((lst_0 (thread-custodian-references t_0)))
            (letrec*
             ((for-loop_0
               (|#%name|
                for-loop
                (lambda (result_0 lst_1)
                  (if (pair? lst_1)
                    (let ((cr_0 (unsafe-car lst_1)))
                      (let ((rest_0 (unsafe-cdr lst_1)))
                        (let ((result_1
                               (let ((result_1
                                      (custodian-manages-reference? c_0 cr_0)))
                                 (values result_1))))
                          (if (if (not
                                   (let ((x_0 (list cr_0))) (not result_1)))
                                #t
                                #f)
                            (for-loop_0 result_1 rest_0)
                            result_1))))
                    result_0)))))
             (for-loop_0 #t lst_0)))
        (void)
        (raise-arguments-error
         who_0
         "the current custodian does not solely manage the specified thread"
         "thread"
         t_0)))))
(define thread-representative-custodian
  (lambda (t_0)
    (begin
      (start-uninterruptible)
      (let ((cs_0 (thread-custodian-references t_0)))
        (let ((c_0
               (if (pair? cs_0)
                 (custodian-reference->custodian (car cs_0))
                 #f)))
          (begin (end-atomic/no-barrier-exit) c_0))))))
(define run-kill-callbacks!
  (lambda (t_0)
    (let ((kcbs_0 (thread-kill-callbacks t_0)))
      (let ((cbs_0
             (if (vector? kcbs_0)
               (begin (|#%app| (vector-ref kcbs_0 1)) (vector-ref kcbs_0 0))
               kcbs_0)))
        (begin
          (letrec*
           ((for-loop_0
             (|#%name|
              for-loop
              (lambda (lst_0)
                (if (pair? lst_0)
                  (let ((cb_0 (unsafe-car lst_0)))
                    (let ((rest_0 (unsafe-cdr lst_0)))
                      (begin (|#%app| cb_0) (for-loop_0 rest_0))))
                  (values))))))
           (for-loop_0 cbs_0))
          (void)
          (set-thread-kill-callbacks! t_0 null))))))
(define check-for-break-after-kill (lambda () (1/check-for-break)))
(define effect_2292
  (begin
    (void
     (let ((proc_0
            (lambda ()
              (let ((t_0 (1/current-thread)))
                (if t_0
                  (begin
                    (if (let ((or-part_0 (is-thread-dead? t_0)))
                          (if or-part_0
                            or-part_0
                            (let ((or-part_1
                                   (null? (thread-custodian-references t_0))))
                              (if or-part_1
                                or-part_1
                                (thread-custodian-paused? t_0)))))
                      (thread-engine-block)
                      (void))
                    (1/check-for-break))
                  (void))))))
       (set! post-shutdown-action proc_0)))
    (void)))
(define 1/thread-wait
  (let ((thread-wait_0
         (|#%name|
          thread-wait
          (lambda (t24_0 fail-k23_0)
            (begin
              (if (1/thread? t24_0)
                (void)
                (raise-argument-error 'thread-wait "thread?" t24_0))
              (if (if (procedure? fail-k23_0)
                    (procedure-arity-includes? fail-k23_0 0)
                    #f)
                (void)
                (raise-argument-error
                 'thread-wait
                 "(procedure-arity-includes/c 0)"
                 fail-k23_0))
              (if (eq? t24_0 (1/current-thread))
                (1/semaphore-wait (1/make-semaphore))
                (1/semaphore-wait (get-thread-dead-evt t24_0)))
              (let ((v_0 (thread-results t24_0)))
                (if (let ((or-part_0 (pair? v_0)))
                      (if or-part_0 or-part_0 (null? v_0)))
                  (apply values v_0)
                  (|#%app| fail-k23_0))))))))
    (|#%name|
     thread-wait
     (case-lambda
      ((t_0) (thread-wait_0 t_0 void))
      ((t_0 fail-k23_0) (thread-wait_0 t_0 fail-k23_0))))))
(define finish_2598
  (make-struct-type-install-properties
   '(thread-dead-evt)
   1
   0
   struct:custodian-accessible-semaphore
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'dead-evt))
(define struct:dead-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread-dead-evt
   struct:custodian-accessible-semaphore
   (|#%nongenerative-uid| thread-dead-evt)
   #f
   #f
   '(1 . 1)
   'make-struct-type
   (finish_2598 'proc)
   (finish_2598 'arity)
   #f
   |#%system-inspector|))
(define effect_2691 (finish_2598 struct:dead-evt))
(define dead-evt25.1
  (|#%name|
   dead-evt
   (record-constructor
    (make-record-constructor-descriptor struct:dead-evt #f #f))))
(define dead-evt?
  (|#%name| thread-dead-evt? (record-predicate struct:dead-evt)))
(define dead-evt-custodian-references
  (|#%name|
   thread-dead-evt-custodian-references
   (record-accessor struct:dead-evt 0)))
(define set-dead-evt-custodian-references!
  (|#%name|
   set-thread-dead-evt-custodian-references!
   (record-mutator struct:dead-evt 0)))
(define finish_3414
  (make-struct-type-install-properties
   '(thread-dead-evt)
   0
   0
   struct:semaphore
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'dead-evt/suspend-to-kill))
(define struct:dead-evt/suspend-to-kill
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread-dead-evt
   struct:semaphore
   (|#%nongenerative-uid| thread-dead-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_3414 'proc)
   (finish_3414 'arity)
   #f
   |#%system-inspector|))
(define effect_2565 (finish_3414 struct:dead-evt/suspend-to-kill))
(define dead-evt/suspend-to-kill26.1
  (|#%name|
   dead-evt/suspend-to-kill
   (record-constructor
    (make-record-constructor-descriptor
     struct:dead-evt/suspend-to-kill
     #f
     #f))))
(define dead-evt/suspend-to-kill?
  (|#%name|
   thread-dead-evt?
   (record-predicate struct:dead-evt/suspend-to-kill)))
(define thread-dead-evt?
  (lambda (v_0)
    (let ((or-part_0 (dead-evt? v_0)))
      (if or-part_0 or-part_0 (dead-evt/suspend-to-kill? v_0)))))
(define get-thread-dead-evt
  (|#%name|
   thread-dead-evt
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'thread-dead-evt "thread?" t_0))
       (start-atomic)
       (begin0
         (if (1/thread-dead-evt t_0)
           (void)
           (let ((evt_0
                  (if (thread-suspend-to-kill? t_0)
                    (dead-evt/suspend-to-kill26.1 #f #f 0)
                    (dead-evt25.1 #f #f 0 null))))
             (begin
               (set-thread-dead-evt! t_0 evt_0)
               (if (eq? 'done (thread-engine t_0))
                 (semaphore-post-all evt_0)
                 (if (dead-evt? evt_0)
                   (let ((refs_0 (thread-custodian-references t_0)))
                     (begin
                       (set-dead-evt-custodian-references! evt_0 refs_0)
                       (lock-custodians)
                       (letrec*
                        ((for-loop_0
                          (|#%name|
                           for-loop
                           (lambda (lst_0)
                             (if (pair? lst_0)
                               (let ((cr_0 (unsafe-car lst_0)))
                                 (let ((rest_0 (unsafe-cdr lst_0)))
                                   (begin
                                     (custodian-register-also
                                      cr_0
                                      evt_0
                                      remove-dead-evt-custodian
                                      #f
                                      #t)
                                     (for-loop_0 rest_0))))
                               (values))))))
                        (for-loop_0 refs_0))
                       (void)
                       (unlock-custodians)))
                   (void))))))
         (end-atomic))
       (1/thread-dead-evt t_0)))))
(define remove-from-sleeping-threads!
  (lambda (t_0)
    (let ((sleeping_0 (thread-sleeping t_0)))
      (if sleeping_0
        (begin
          (set-thread-sleeping! t_0 #f)
          (|#%app| (sandman-do-remove-thread! the-sandman) t_0 sleeping_0))
        (void)))))
(define add-to-sleeping-threads!
  (lambda (t_0 ext-events_0)
    (let ((sleeping_0
           (|#%app| (sandman-do-add-thread! the-sandman) t_0 ext-events_0)))
      (set-thread-sleeping! t_0 sleeping_0))))
(define force-atomic-timeout-callback void)
(define set-force-atomic-timeout-callback!
  (lambda (proc_0) (set! force-atomic-timeout-callback proc_0)))
(define do-thread-deschedule!
  (lambda (t_0 timeout-at_0)
    (begin
      (if (thread-descheduled? t_0)
        (if (eq? (thread-descheduled? t_0) 'terribly-wrong)
          (void)
          (begin
            (set-thread-descheduled?! t_0 'terribly-wrong)
            (|#%app|
             host:internal-error
             "tried to deschedule a descheduled thread")))
        (begin
          (set-thread-descheduled?! t_0 #t)
          (thread-group-remove! (thread-parent t_0) t_0)
          (thread-did-work!)
          (if timeout-at_0
            (add-to-sleeping-threads!
             t_0
             (|#%app| (sandman-do-merge-timeout the-sandman) #f timeout-at_0))
            (void))))
      (lambda ()
        (if (eq? t_0 (1/current-thread))
          (begin
            (letrec*
             ((loop_0
               (|#%name|
                loop
                (lambda ()
                  (if (in-atomic-mode?)
                    (if (|#%app| force-atomic-timeout-callback)
                      (loop_0)
                      (begin
                        (abort-atomic)
                        (|#%app|
                         host:internal-error
                         "attempt to deschedule the current thread in atomic mode")))
                    (void))))))
             (loop_0))
            (thread-engine-block))
          (void))))))
(define thread-deschedule!.1
  (|#%name|
   thread-deschedule!
   (lambda (last-step27_0 t29_0 timeout-at30_0 interrupt-callback31_0)
     (let ((retry-callback_0 #f))
       (begin
         (start-atomic)
         (begin0
           (begin
             (set-thread-interrupt-callback!
              t29_0
              (if (eq? interrupt-callback31_0 'future)
                'future
                (lambda ()
                  (set! retry-callback_0 (|#%app| interrupt-callback31_0)))))
             (let ((finish_0 (do-thread-deschedule! t29_0 timeout-at30_0)))
               (begin
                 (|#%app| last-step27_0)
                 (lambda ()
                   (begin
                     (if (eq? t29_0 (1/current-thread))
                       (void)
                       (if (not-atomic-mode?) (future-barrier-exit) (void)))
                     (|#%app| finish_0)
                     (if retry-callback_0
                       (|#%app| retry-callback_0)
                       (void)))))))
           (end-atomic/no-barrier-exit)))))))
(define thread-reschedule!
  (lambda (t_0)
    (begin
      (if (is-thread-dead? t_0)
        (|#%app| host:internal-error "tried to reschedule a dead thread")
        (void))
      (if (thread-descheduled? t_0)
        (void)
        (|#%app| host:internal-error "tried to reschedule a scheduled thread"))
      (if (eq? 'future (thread-interrupt-callback t_0))
        (void)
        (begin
          (set-thread-descheduled?! t_0 #f)
          (set-thread-interrupt-callback! t_0 #f)
          (remove-from-sleeping-threads! t_0)
          (thread-group-add! (thread-parent t_0) t_0))))))
(define 1/thread-suspend
  (|#%name|
   thread-suspend
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'thread-suspend "thread?" t_0))
       (check-current-custodian-manages 'thread-suspend t_0)
       (|#%app|
        (begin
          (start-atomic)
          (begin0 (do-thread-suspend t_0) (end-atomic/no-barrier-exit))))
       (future-barrier-exit)))))
(define do-thread-suspend
  (lambda (t_0)
    (if (is-thread-dead? t_0)
      void
      (begin (set-thread-user-suspended?! t_0 #t) (stop-thread! t_0)))))
(define stop-thread!
  (lambda (t_0)
    (begin
      (if (thread-suspended? t_0)
        (void)
        (begin
          (set-thread-suspended?! t_0 #t)
          (begin
            (run-interrupt-callback t_0)
            (begin
              (run-suspend/resume-callbacks t_0 car)
              (let ((suspended-evt_0 (thread-suspended-evt t_0)))
                (if suspended-evt_0
                  (begin
                    (set-suspend-resume-evt-thread! suspended-evt_0 t_0)
                    (semaphore-post-all
                     (suspend-resume-evt-sema suspended-evt_0))
                    (set-thread-suspended-evt! t_0 #f))
                  (void)))))))
      (if (not (thread-descheduled? t_0))
        (do-thread-deschedule! t_0 #f)
        (begin (remove-from-sleeping-threads! t_0) void)))))
(define restart-thread!
  (let ((restart-thread!_0
         (|#%name|
          restart-thread!
          (lambda (t34_0 transitive?33_0)
            (let ((resumed-evt_0 (thread-resumed-evt t34_0)))
              (begin
                (if resumed-evt_0
                  (begin
                    (set-suspend-resume-evt-thread! resumed-evt_0 t34_0)
                    (semaphore-post-all
                     (suspend-resume-evt-sema resumed-evt_0))
                    (set-thread-resumed-evt! t34_0 #f))
                  (void))
                (set-thread-suspended?! t34_0 #f)
                (run-suspend/resume-callbacks t34_0 cdr)
                (thread-reschedule! t34_0)
                (if transitive?33_0
                  (do-resume-transitive-resumes t34_0 #f)
                  (void))))))))
    (case-lambda
     ((t_0) (restart-thread!_0 t_0 #t))
     ((t_0 transitive?33_0) (restart-thread!_0 t_0 transitive?33_0)))))
(define maybe-restart-thread!
  (let ((maybe-restart-thread!_0
         (|#%name|
          maybe-restart-thread!
          (lambda (t36_0 transitive?35_0)
            (if (if (thread-suspended? t36_0)
                  (if (not (thread-user-suspended? t36_0))
                    (if (not (thread-custodian-paused? t36_0))
                      (pair? (thread-custodian-references t36_0))
                      #f)
                    #f)
                  #f)
              (restart-thread! t36_0 transitive?35_0)
              (void))))))
    (case-lambda
     ((t_0) (maybe-restart-thread!_0 t_0 #t))
     ((t_0 transitive?35_0) (maybe-restart-thread!_0 t_0 transitive?35_0)))))
(define thread-custodians-suspended?
  (lambda (t_0)
    (let ((crs_0 (thread-custodian-references t_0)))
      (if (pair? crs_0)
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (result_0 lst_0)
              (if (pair? lst_0)
                (let ((cr_0 (unsafe-car lst_0)))
                  (let ((rest_0 (unsafe-cdr lst_0)))
                    (let ((result_1
                           (let ((result_1
                                  (let ((c_0
                                         (custodian-reference->custodian
                                          cr_0)))
                                    (if c_0
                                      (custodian-paused-in-chain? c_0)
                                      #f))))
                             (values result_1))))
                      (if (if (not (let ((x_0 (list cr_0))) (not result_1)))
                            #t
                            #f)
                        (for-loop_0 result_1 rest_0)
                        result_1))))
                result_0)))))
         (for-loop_0 #t crs_0))
        #f))))
(define thread-update-custodian-pause!
  (let ((thread-update-custodian-pause!_0
         (|#%name|
          thread-update-custodian-pause!
          (lambda (t38_0 transitive?37_0)
            (if (is-thread-dead? t38_0)
              #f
              (let ((paused?_0 (thread-custodians-suspended? t38_0)))
                (begin
                  (if (eq? paused?_0 (thread-custodian-paused? t38_0))
                    (void)
                    (begin
                      (set-thread-custodian-paused! t38_0 paused?_0)
                      (if paused?_0
                        (void (stop-thread! t38_0))
                        (maybe-restart-thread! t38_0 transitive?37_0))))
                  paused?_0)))))))
    (case-lambda
     ((t_0) (thread-update-custodian-pause!_0 t_0 #f))
     ((t_0 transitive?37_0)
      (thread-update-custodian-pause!_0 t_0 transitive?37_0)))))
(define cell.2$5 (unsafe-make-place-local #f))
(define set-thread-custodian-paused!
  (lambda (t_0 paused?_0)
    (begin
      (set-thread-custodian-paused?! t_0 paused?_0)
      (if (unsafe-place-local-ref cell.2$5)
        (void)
        (unsafe-place-local-set! cell.2$5 (make-hasheq)))
      (if paused?_0
        (hash-set! (unsafe-place-local-ref cell.2$5) t_0 #t)
        (hash-remove! (unsafe-place-local-ref cell.2$5) t_0)))))
(define effect_2349
  (begin
    (void
     (let ((proc_0
            (lambda (v_0)
              (if (1/thread? v_0)
                (thread-update-custodian-pause! v_0)
                (void)))))
       (set! custodian-pause-callback proc_0)))
    (void)))
(define 1/thread-resume
  (let ((thread-resume_0
         (|#%name|
          thread-resume
          (lambda (t40_0 benefactor39_0)
            (begin
              (if (1/thread? t40_0)
                (void)
                (raise-argument-error 'thread-resume "thread?" t40_0))
              (if (let ((or-part_0 (not benefactor39_0)))
                    (if or-part_0
                      or-part_0
                      (let ((or-part_1 (1/thread? benefactor39_0)))
                        (if or-part_1
                          or-part_1
                          (1/custodian? benefactor39_0)))))
                (void)
                (raise-argument-error
                 'thread-resume
                 "(or/c #f thread? custodian?)"
                 benefactor39_0))
              (if (begin
                    (start-atomic)
                    (begin0
                      (do-thread-resume t40_0 benefactor39_0)
                      (end-atomic)))
                (void)
                (raise-arguments-error
                 'thread-resume
                 "the custodian has been shut down"
                 "custodian"
                 benefactor39_0)))))))
    (|#%name|
     thread-resume
     (case-lambda
      ((t_0) (thread-resume_0 t_0 #f))
      ((t_0 benefactor39_0) (thread-resume_0 t_0 benefactor39_0))))))
(define do-thread-resume
  (lambda (t_0 benefactor_0)
    (if (is-thread-dead? t_0)
      (not
       (if (1/custodian? benefactor_0)
         (1/custodian-shut-down? benefactor_0)
         #f))
      (let ((add-ok?_0
             (if (1/thread? benefactor_0)
               (begin
                 (let ((lst_0 (thread-custodian-references benefactor_0)))
                   (letrec*
                    ((for-loop_0
                      (|#%name|
                       for-loop
                       (lambda (lst_1)
                         (if (pair? lst_1)
                           (let ((cr_0 (unsafe-car lst_1)))
                             (let ((rest_0 (unsafe-cdr lst_1)))
                               (begin
                                 (add-custodian-to-thread!
                                  t_0
                                  (custodian-reference->custodian cr_0))
                                 (for-loop_0 rest_0))))
                           (values))))))
                    (for-loop_0 lst_0)))
                 (void)
                 (add-transitive-resume-to-thread! benefactor_0 t_0)
                 #t)
               (if (1/custodian? benefactor_0)
                 (add-custodian-to-thread! t_0 benefactor_0)
                 #t))))
        (begin
          (if (pair? (thread-custodian-references t_0))
            (begin
              (set-thread-user-suspended?! t_0 #f)
              (thread-update-custodian-pause! t_0 #t)
              (maybe-restart-thread! t_0))
            (void))
          add-ok?_0)))))
(define add-custodian-to-thread!
  (lambda (t_0 c_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (crs_0 accum_0)
          (if (null? crs_0)
            (let ((cr_0
                   (custodian-register-thread
                    c_0
                    t_0
                    remove-thread-custodian)))
              (if (not cr_0)
                #f
                (let ((refs_0 (cons cr_0 accum_0)))
                  (begin
                    (set-thread-custodian-references! t_0 refs_0)
                    (let ((evt_0 (1/thread-dead-evt t_0)))
                      (if (dead-evt? evt_0)
                        (begin
                          (lock-custodians)
                          (custodian-register-also
                           cr_0
                           evt_0
                           remove-dead-evt-custodian
                           #f
                           #t)
                          (unlock-custodians)
                          (set-dead-evt-custodian-references! evt_0 refs_0))
                        (void)))
                    (let ((suspended-evt_0 (thread-suspended-evt t_0)))
                      (if (suspend-evt? suspended-evt_0)
                        (let ((sema_0
                               (suspend-resume-evt-sema suspended-evt_0)))
                          (if (suspend-semaphore? sema_0)
                            (begin
                              (lock-custodians)
                              (custodian-register-also
                               cr_0
                               sema_0
                               remove-suspend-semaphore-custodian
                               #f
                               #t)
                              (unlock-custodians)
                              (set-suspend-semaphore-custodian-references!
                               sema_0
                               refs_0))
                            (void)))
                        (void)))
                    (do-resume-transitive-resumes t_0 c_0)
                    #t))))
            (let ((old-c_0 (custodian-reference->custodian (car crs_0))))
              (if (let ((or-part_0 (eq? c_0 old-c_0)))
                    (if or-part_0
                      or-part_0
                      (custodian-subordinate? c_0 old-c_0)))
                #t
                (if (custodian-subordinate? old-c_0 c_0)
                  (loop_0 (cdr crs_0) accum_0)
                  (let ((app_0 (cdr crs_0)))
                    (loop_0 app_0 (cons (car crs_0) accum_0)))))))))))
     (loop_0 (thread-custodian-references t_0) null))))
(define finish_2826
  (make-struct-type-install-properties
   '(transitive-resume)
   2
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1)
   #f
   'transitive-resume))
(define struct:transitive-resume
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'transitive-resume
   #f
   (|#%nongenerative-uid| transitive-resume)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_3100 (finish_2826 struct:transitive-resume))
(define transitive-resume41.1
  (|#%name|
   transitive-resume
   (record-constructor
    (make-record-constructor-descriptor struct:transitive-resume #f #f))))
(define transitive-resume?
  (|#%name| transitive-resume? (record-predicate struct:transitive-resume)))
(define transitive-resume-weak-box
  (|#%name|
   transitive-resume-weak-box
   (record-accessor struct:transitive-resume 0)))
(define transitive-resume-box
  (|#%name|
   transitive-resume-box
   (record-accessor struct:transitive-resume 1)))
(define add-transitive-resume-to-thread!
  (lambda (t_0 b-t_0)
    (let ((new-l_0
           (letrec*
            ((loop_0
              (|#%name|
               loop
               (lambda (l_0)
                 (if (null? l_0)
                   (begin
                     (set-thread-suspended?! b-t_0 (thread-suspended? b-t_0))
                     (list
                      (let ((app_0 (make-weak-box b-t_0)))
                        (transitive-resume41.1
                         app_0
                         (thread-suspended-box b-t_0)))))
                   (let ((o-t_0
                          (weak-box-value
                           (transitive-resume-weak-box (car l_0)))))
                     (if (not o-t_0)
                       (loop_0 (cdr l_0))
                       (if (is-thread-dead? o-t_0)
                         (loop_0 (cdr l_0))
                         (if (eq? b-t_0 o-t_0)
                           l_0
                           (let ((app_0 (car l_0)))
                             (cons app_0 (loop_0 (cdr l_0)))))))))))))
            (loop_0 (thread-transitive-resumes t_0)))))
      (set-thread-transitive-resumes! t_0 new-l_0))))
(define do-resume-transitive-resumes
  (lambda (t_0 c_0)
    (begin
      (let ((lst_0 (thread-transitive-resumes t_0)))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((tr_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (begin
                      (let ((b-t_0
                             (weak-box-value
                              (transitive-resume-weak-box tr_0))))
                        (if b-t_0 (do-thread-resume b-t_0 c_0) (void)))
                      (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 lst_0)))
      (void))))
(define thread-push-suspend+resume-callbacks!
  (let ((thread-push-suspend+resume-callbacks!_0
         (|#%name|
          thread-push-suspend+resume-callbacks!
          (lambda (s-cb43_0 r-cb44_0 t42_0)
            (let ((t_0
                   (if (eq? t42_0 unsafe-undefined)
                     (current-thread/in-racket)
                     t42_0)))
              (set-thread-suspend+resume-callbacks!
               t_0
               (let ((app_0 (cons s-cb43_0 r-cb44_0)))
                 (cons app_0 (thread-suspend+resume-callbacks t_0)))))))))
    (case-lambda
     ((s-cb_0 r-cb_0)
      (thread-push-suspend+resume-callbacks!_0 s-cb_0 r-cb_0 unsafe-undefined))
     ((s-cb_0 r-cb_0 t42_0)
      (thread-push-suspend+resume-callbacks!_0 s-cb_0 r-cb_0 t42_0)))))
(define thread-pop-suspend+resume-callbacks!
  (lambda ()
    (let ((t_0 (current-thread/in-racket)))
      (set-thread-suspend+resume-callbacks!
       t_0
       (cdr (thread-suspend+resume-callbacks t_0))))))
(define run-suspend/resume-callbacks
  (lambda (t_0 sel_0)
    (begin
      (let ((lst_0 (thread-suspend+resume-callbacks t_0)))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((cbs_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (begin
                      (|#%app| (|#%app| sel_0 cbs_0))
                      (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 lst_0)))
      (void))))
(define run-interrupt-callback
  (lambda (t_0)
    (let ((interrupt-callback_0 (thread-interrupt-callback t_0)))
      (if interrupt-callback_0
        (if (eq? interrupt-callback_0 'future)
          (void)
          (begin
            (set-thread-interrupt-callback! t_0 #f)
            (|#%app| interrupt-callback_0)))
        (void)))))
(define finish_2360
  (make-struct-type-install-properties
   '(suspend-resume-evt)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (lambda (se_0)
       (wrap-evt7.1
        (suspend-resume-evt-sema se_0)
        (lambda (s_0) (suspend-resume-evt-thread se_0))))))
   (current-inspector)
   #f
   '(0)
   #f
   'suspend-resume-evt))
(define struct:suspend-resume-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'suspend-resume-evt
   #f
   (|#%nongenerative-uid| suspend-resume-evt)
   #f
   #f
   '(2 . 2)
   'make-struct-type
   (finish_2360 'proc)
   (finish_2360 'arity)
   #f
   |#%system-inspector|))
(define effect_2478 (finish_2360 struct:suspend-resume-evt))
(define suspend-resume-evt45.1
  (|#%name|
   suspend-resume-evt
   (record-constructor
    (make-record-constructor-descriptor struct:suspend-resume-evt #f #f))))
(define suspend-resume-evt?_2231
  (|#%name| suspend-resume-evt? (record-predicate struct:suspend-resume-evt)))
(define suspend-resume-evt?
  (|#%name|
   suspend-resume-evt?
   (lambda (v)
     (if (suspend-resume-evt?_2231 v)
       #t
       ($value
        (if (impersonator? v)
          (suspend-resume-evt?_2231 (impersonator-val v))
          #f))))))
(define suspend-resume-evt-sema_2220
  (|#%name|
   suspend-resume-evt-sema
   (record-accessor struct:suspend-resume-evt 0)))
(define suspend-resume-evt-sema
  (|#%name|
   suspend-resume-evt-sema
   (lambda (s)
     (if (suspend-resume-evt?_2231 s)
       (suspend-resume-evt-sema_2220 s)
       ($value
        (impersonate-ref
         suspend-resume-evt-sema_2220
         struct:suspend-resume-evt
         0
         s
         'sema))))))
(define suspend-resume-evt-thread_2163
  (|#%name|
   suspend-resume-evt-thread
   (record-accessor struct:suspend-resume-evt 1)))
(define suspend-resume-evt-thread
  (|#%name|
   suspend-resume-evt-thread
   (lambda (s)
     (if (suspend-resume-evt?_2231 s)
       (suspend-resume-evt-thread_2163 s)
       ($value
        (impersonate-ref
         suspend-resume-evt-thread_2163
         struct:suspend-resume-evt
         1
         s
         'thread))))))
(define set-suspend-resume-evt-thread!_3086
  (|#%name|
   set-suspend-resume-evt-thread!
   (record-mutator struct:suspend-resume-evt 1)))
(define set-suspend-resume-evt-thread!
  (|#%name|
   set-suspend-resume-evt-thread!
   (lambda (s v)
     (if (suspend-resume-evt?_2231 s)
       (set-suspend-resume-evt-thread!_3086 s v)
       ($value
        (impersonate-set!
         set-suspend-resume-evt-thread!_3086
         struct:suspend-resume-evt
         1
         1
         s
         v
         'thread))))))
(define finish_2344
  (make-struct-type-install-properties
   '(thread-suspend-evt)
   0
   0
   struct:suspend-resume-evt
   null
   (current-inspector)
   #f
   '()
   #f
   'suspend-evt))
(define struct:suspend-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread-suspend-evt
   struct:suspend-resume-evt
   (|#%nongenerative-uid| thread-suspend-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2344 'proc)
   (finish_2344 'arity)
   #f
   |#%system-inspector|))
(define effect_2442 (finish_2344 struct:suspend-evt))
(define suspend-evt46.1
  (|#%name|
   suspend-evt
   (record-constructor
    (make-record-constructor-descriptor struct:suspend-evt #f #f))))
(define suspend-evt?_3224
  (|#%name| thread-suspend-evt? (record-predicate struct:suspend-evt)))
(define suspend-evt?
  (|#%name|
   thread-suspend-evt?
   (lambda (v)
     (if (suspend-evt?_3224 v)
       #t
       ($value
        (if (impersonator? v) (suspend-evt?_3224 (impersonator-val v)) #f))))))
(define finish_2494
  (make-struct-type-install-properties
   '(thread-resume-evt)
   0
   0
   struct:suspend-resume-evt
   null
   (current-inspector)
   #f
   '()
   #f
   'resume-evt))
(define struct:resume-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread-resume-evt
   struct:suspend-resume-evt
   (|#%nongenerative-uid| thread-resume-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2494 'proc)
   (finish_2494 'arity)
   #f
   |#%system-inspector|))
(define effect_2874 (finish_2494 struct:resume-evt))
(define resume-evt47.1
  (|#%name|
   resume-evt
   (record-constructor
    (make-record-constructor-descriptor struct:resume-evt #f #f))))
(define resume-evt?_2037
  (|#%name| thread-resume-evt? (record-predicate struct:resume-evt)))
(define resume-evt?
  (|#%name|
   thread-resume-evt?
   (lambda (v)
     (if (resume-evt?_2037 v)
       #t
       ($value
        (if (impersonator? v) (resume-evt?_2037 (impersonator-val v)) #f))))))
(define finish_2484
  (make-struct-type-install-properties
   '(suspend-semaphore)
   1
   0
   struct:custodian-accessible-semaphore
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '()
   #f
   'suspend-semaphore))
(define struct:suspend-semaphore
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'suspend-semaphore
   struct:custodian-accessible-semaphore
   (|#%nongenerative-uid| suspend-semaphore)
   #f
   #f
   '(1 . 1)
   'make-struct-type
   (finish_2484 'proc)
   (finish_2484 'arity)
   #f
   |#%system-inspector|))
(define effect_3021 (finish_2484 struct:suspend-semaphore))
(define suspend-semaphore48.1
  (|#%name|
   suspend-semaphore
   (record-constructor
    (make-record-constructor-descriptor struct:suspend-semaphore #f #f))))
(define suspend-semaphore?
  (|#%name| suspend-semaphore? (record-predicate struct:suspend-semaphore)))
(define suspend-semaphore-custodian-references
  (|#%name|
   suspend-semaphore-custodian-references
   (record-accessor struct:suspend-semaphore 0)))
(define set-suspend-semaphore-custodian-references!
  (|#%name|
   set-suspend-semaphore-custodian-references!
   (record-mutator struct:suspend-semaphore 0)))
(define 1/thread-resume-evt
  (|#%name|
   thread-resume-evt
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'thread-resume-evt "thread?" t_0))
       (start-atomic)
       (begin0
         (if (is-thread-dead? t_0)
           (resume-evt47.1 the-never-evt #f)
           (if (thread-suspended? t_0)
             (let ((or-part_0 (thread-resumed-evt t_0)))
               (if or-part_0
                 or-part_0
                 (let ((r_0 (resume-evt47.1 (1/make-semaphore) #f)))
                   (begin (set-thread-resumed-evt! t_0 r_0) r_0))))
             (resume-evt47.1 the-always-evt t_0)))
         (end-atomic))))))
(define 1/thread-suspend-evt
  (|#%name|
   thread-suspend-evt
   (lambda (t_0)
     (begin
       (if (1/thread? t_0)
         (void)
         (raise-argument-error 'thread-suspend-evt "thread?" t_0))
       (start-atomic)
       (begin0
         (if (is-thread-dead? t_0)
           (suspend-evt46.1 the-never-evt #f)
           (if (thread-suspended? t_0)
             (suspend-evt46.1 the-always-evt t_0)
             (let ((or-part_0 (thread-suspended-evt t_0)))
               (if or-part_0
                 or-part_0
                 (let ((sema_0
                        (if (thread-suspend-to-kill? t_0)
                          (let ((refs_0 (thread-custodian-references t_0)))
                            (let ((sema_0
                                   (suspend-semaphore48.1 #f #f 0 refs_0)))
                              (begin
                                (lock-custodians)
                                (letrec*
                                 ((for-loop_0
                                   (|#%name|
                                    for-loop
                                    (lambda (lst_0)
                                      (if (pair? lst_0)
                                        (let ((cr_0 (unsafe-car lst_0)))
                                          (let ((rest_0 (unsafe-cdr lst_0)))
                                            (begin
                                              (custodian-register-also
                                               cr_0
                                               sema_0
                                               remove-suspend-semaphore-custodian
                                               #f
                                               #t)
                                              (for-loop_0 rest_0))))
                                        (values))))))
                                 (for-loop_0 refs_0))
                                (void)
                                (unlock-custodians)
                                sema_0)))
                          (1/make-semaphore))))
                   (let ((s_0
                          (suspend-evt46.1
                           sema_0
                           (if (thread-suspend-to-kill? t_0) t_0 #f))))
                     (begin (set-thread-suspended-evt! t_0 s_0) s_0)))))))
         (end-atomic))))))
(define thread-yield
  (let ((thread-yield_0
         (|#%name|
          thread-yield
          (lambda (sched-info50_0 poll-again?49_0)
            (let ((poll-again?_0
                   (if (eq? poll-again?49_0 unsafe-undefined)
                     (|#%name| poll-again? (lambda () #f))
                     poll-again?49_0)))
              (begin
                (start-atomic)
                (begin0
                  (begin
                    (if (let ((or-part_0 (not sched-info50_0)))
                          (if or-part_0
                            or-part_0
                            (let ((or-part_1
                                   (schedule-info-did-work? sched-info50_0)))
                              (if or-part_1
                                or-part_1
                                (|#%app| poll-again?_0)))))
                      (thread-did-work!)
                      (thread-poll-done! (current-thread/in-racket)))
                    (set-thread-sched-info!
                     (current-thread/in-racket)
                     sched-info50_0))
                  (end-atomic/no-barrier-exit))
                (if sched-info50_0 (engine-block) (thread-engine-block))))))))
    (case-lambda
     ((sched-info_0) (thread-yield_0 sched-info_0 unsafe-undefined))
     ((sched-info_0 poll-again?49_0)
      (thread-yield_0 sched-info_0 poll-again?49_0)))))
(define 1/sleep
  (let ((sleep_0
         (|#%name|
          sleep
          (lambda (secs51_0)
            (begin
              (if (if (real? secs51_0) (>= secs51_0 0) #f)
                (void)
                (raise-argument-error 'sleep "(>=/c 0)" secs51_0))
              (if (if (zero? secs51_0) (not-atomic-mode?) #f)
                (thread-yield #f)
                (let ((until-msecs_0
                       (let ((app_0 (* secs51_0 1000.0)))
                         (+ app_0 (current-inexact-monotonic-milliseconds)))))
                  (letrec*
                   ((loop_0
                     (|#%name|
                      loop
                      (lambda ()
                        (|#%app|
                         (let ((temp107_0 (1/current-thread)))
                           (let ((temp109_0 (lambda () (lambda () (loop_0)))))
                             (let ((temp107_1 temp107_0))
                               (thread-deschedule!.1
                                void
                                temp107_1
                                until-msecs_0
                                temp109_0)))))))))
                   (loop_0)))))))))
    (|#%name|
     sleep
     (case-lambda (() (sleep_0 0)) ((secs51_0) (sleep_0 secs51_0))))))
(define cell.3$1 (unsafe-make-place-local hash2610))
(define thread-poll-done!
  (lambda (t_0)
    (unsafe-place-local-set!
     cell.3$1
     (hash-set (unsafe-place-local-ref cell.3$1) t_0 #t))))
(define thread-poll-not-done!
  (lambda (t_0)
    (unsafe-place-local-set!
     cell.3$1
     (hash-remove (unsafe-place-local-ref cell.3$1) t_0))))
(define thread-did-work!
  (lambda () (unsafe-place-local-set! cell.3$1 hash2610)))
(define thread-unscheduled-for-work-tracking!
  (lambda (t_0) (thread-did-work!)))
(define break-enabled-default-cell (make-thread-cell #t))
(define parallel-break-disabled-cell (make-thread-cell #f))
(define scheduler-lock-break-cell (make-thread-cell #f #t))
(define scheduler-lock-region-key (string->uninterned-symbol "lock-region"))
(define current-breakable-atomic (make-pthread-parameter 0))
(define current-break-enabled-cell
  (lambda ()
    (continuation-mark-set-first
     #f
     break-enabled-key
     break-enabled-default-cell
     (unsafe-root-continuation-prompt-tag))))
(define inheritable-break-enabled-cell
  (lambda ()
    (let ((c_0 (current-break-enabled-cell)))
      (if (eq? c_0 scheduler-lock-break-cell) (make-thread-cell #f #t) c_0))))
(define 1/break-enabled
  (|#%name|
   break-enabled
   (case-lambda
    (()
     (let ((c_0 (current-break-enabled-cell)))
       (if (not (eq? c_0 scheduler-lock-break-cell))
         (thread-cell-ref c_0)
         #f)))
    ((on?_0)
     (let ((c_0 (current-break-enabled-cell)))
       (if (eq? c_0 scheduler-lock-break-cell)
         (void)
         (begin
           (thread-cell-set! c_0 on?_0)
           (if on?_0 (1/check-for-break) (void)))))))))
(define in-scheduler-lock-region?
  (lambda (t_0)
    (let ((n_0 (thread-nested-lock-region t_0)))
      (if (if n_0
            (let ((lst_0 (cdr n_0)))
              (letrec*
               ((for-loop_0
                 (|#%name|
                  for-loop
                  (lambda (result_0 lst_1)
                    (if (pair? lst_1)
                      (let ((a_0 (unsafe-car lst_1)))
                        (let ((rest_0 (unsafe-cdr lst_1)))
                          (let ((result_1
                                 (let ((result_1 (is-thread-dead? a_0)))
                                   (values result_1))))
                            (if (if (not (let ((x_0 (list a_0))) result_1))
                                  #t
                                  #f)
                              (for-loop_0 result_1 rest_0)
                              result_1))))
                      result_0)))))
               (for-loop_0 #f lst_0)))
            #f)
        #f
        (if (if n_0 (car n_0) #f)
          #t
          (if (continuation-mark-set-first
               #f
               scheduler-lock-region-key
               #f
               (unsafe-root-continuation-prompt-tag))
            #t
            #f))))))
(define nested-thread-lock-region
  (lambda ()
    (let ((t_0 (1/current-thread)))
      (let ((n_0 (thread-nested-lock-region t_0)))
        (let ((app_0 (in-scheduler-lock-region? t_0)))
          (cons app_0 (cons t_0 (if n_0 (cdr n_0) null))))))))
(define 1/check-for-break
  (|#%name|
   check-for-break
   (lambda ()
     (if (let ((or-part_0
                (if (1/current-future)
                  (if (in-future-thread?)
                    (let ((or-part_0
                           (not
                            (let ((app_0 future->thread))
                              (|#%app| app_0 (1/current-future))))))
                      (if or-part_0
                        or-part_0
                        (let ((app_0 future-swapping-out?$1))
                          (|#%app| app_0 (1/current-future)))))
                    #f)
                  #f)))
           (if or-part_0 or-part_0 (in-atomic-mode?)))
       (void)
       (let ((t_0
              (let ((or-part_0 (current-thread/in-racket)))
                (if or-part_0 or-part_0 (1/current-thread)))))
         (if (if t_0 (thread-pending-break t_0) #f)
           (let ((exit-barrier?_0
                  (if (1/current-future) (in-future-thread?) #f)))
             (|#%app|
              (begin
                (start-atomic)
                (let ((finish_0
                       (if (if (thread-pending-break t_0)
                             (if (let ((app_0
                                        (add1 (current-breakable-atomic))))
                                   (>= app_0 (current-atomic)))
                               (if (1/break-enabled)
                                 (if (not
                                      (thread-ignore-break-cell?
                                       t_0
                                       (current-break-enabled-cell)))
                                   (not (in-scheduler-lock-region? t_0))
                                   #f)
                                 #f)
                               #f)
                             #f)
                         (let ((exn:break*_0
                                (let ((tmp_0 (thread-pending-break t_0)))
                                  (if (eq? tmp_0 'hang-up)
                                    exn:break:hang-up/non-engine
                                    (if (eq? tmp_0 'terminate)
                                      exn:break:terminate/non-engine
                                      exn:break/non-engine)))))
                           (begin
                             (set-thread-pending-break! t_0 #f)
                             (|#%name|
                              finish
                              (lambda ()
                                (call-with-escape-continuation
                                 (lambda (k_0)
                                   (raise
                                    (let ((app_0
                                           (let ((msg_0 "user break"))
                                             (error-message->adjusted-string
                                              #f
                                              'racket/primitive
                                              msg_0
                                              'racket/primitive))))
                                      (|#%app|
                                       exn:break*_0
                                       app_0
                                       (current-continuation-marks)
                                       k_0)))))))))
                         void)))
                  (begin
                    (if exit-barrier?_0
                      (end-atomic)
                      (end-atomic/no-barrier-exit))
                    finish_0)))))
           (void)))))))
(define effect_2492
  (begin
    (void (|#%app| set-break-enabled-transition-hook! 1/check-for-break))
    (void)))
(define 1/break-thread
  (let ((break-thread_0
         (|#%name|
          break-thread
          (lambda (t53_0 kind52_0)
            (begin
              (if (1/thread? t53_0)
                (void)
                (raise-argument-error 'break-thread "thread?" t53_0))
              (if (let ((or-part_0 (not kind52_0)))
                    (if or-part_0
                      or-part_0
                      (let ((or-part_1 (eq? kind52_0 'hang-up)))
                        (if or-part_1 or-part_1 (eq? kind52_0 'terminate)))))
                (void)
                (raise-argument-error
                 'break-thread
                 "(or/c #f 'hang-up 'terminate)"
                 kind52_0))
              (let ((temp112_0 (if kind52_0 kind52_0 'break)))
                (let ((temp113_0 (1/current-thread)))
                  (let ((temp112_1 temp112_0))
                    (do-break-thread.1 #f t53_0 temp112_1 temp113_0)))))))))
    (|#%name|
     break-thread
     (case-lambda
      ((t_0) (break-thread_0 t_0 #f))
      ((t_0 kind52_0) (break-thread_0 t_0 kind52_0))))))
(define do-break-thread.1
  (|#%name|
   do-break-thread
   (lambda (recheck?54_0 t56_0 kind57_0 check-t58_0)
     (begin
       (|#%app|
        (begin
          (start-atomic)
          (begin0
            (if (is-thread-dead? t56_0)
              void
              (let ((cond-val_0 (thread-forward-break-to t56_0)))
                (if cond-val_0
                  (lambda ()
                    (do-break-thread.1
                     recheck?54_0
                     cond-val_0
                     kind57_0
                     check-t58_0))
                  (begin
                    (if (if (thread-pending-break t56_0)
                          (break>? kind57_0 (thread-pending-break t56_0))
                          #f)
                      (set-thread-pending-break! t56_0 kind57_0)
                      (void))
                    (if (if recheck?54_0
                          recheck?54_0
                          (not (thread-pending-break t56_0)))
                      (begin
                        (if (thread-pending-break t56_0)
                          (void)
                          (set-thread-pending-break! t56_0 kind57_0))
                        (thread-did-work!)
                        (if (thread-suspended? t56_0)
                          (void)
                          (begin
                            (run-suspend/resume-callbacks t56_0 car)
                            (run-suspend/resume-callbacks t56_0 cdr)))
                        (if (if (thread-descheduled? t56_0)
                              (not
                               (eq? 'future (thread-interrupt-callback t56_0)))
                              #f)
                          (if (thread-suspended? t56_0)
                            (void)
                            (begin
                              (run-interrupt-callback t56_0)
                              (thread-reschedule! t56_0)))
                          (void)))
                      (void))
                    void))))
            (end-atomic/no-barrier-exit))))
       (if (eq? t56_0 check-t58_0)
         (begin
           (1/check-for-break)
           (if (in-atomic-mode?)
             (add-end-atomic-callback! 1/check-for-break)
             (void)))
         (if (not-atomic-mode?) (future-barrier-exit) (void)))))))
(define break>?
  (lambda (k1_0 k2_0)
    (if (eq? k1_0 'break)
      #f
      (if (eq? k1_0 'hang-up) (eq? k2_0 'break) (not (eq? k2_0 'terminate))))))
(define break-max
  (lambda (k1_0 k2_0)
    (if (not (if k1_0 k2_0 #f))
      (if k1_0 k1_0 k2_0)
      (if (break>? k1_0 k2_0) k1_0 k2_0))))
(define effect_1779
  (begin
    (void
     (|#%app|
      set-ctl-c-handler!
      (lambda (kind_0)
        (let ((root-thread118_0 (unsafe-place-local-ref cell.1$1)))
          (do-break-thread.1 #f root-thread118_0 kind_0 #f)))))
    (void)))
(define thread-ignore-break-cell?
  (lambda (t_0 bc_0)
    (let ((ignore_0 (thread-ignore-break-cells t_0)))
      (let ((or-part_0 (eq? ignore_0 bc_0)))
        (if or-part_0
          or-part_0
          (if (hash? ignore_0) (hash-ref ignore_0 bc_0 #f) #f))))))
(define thread-ignore-break-cell!
  (lambda (t_0 bc_0)
    (let ((ignore_0 (thread-ignore-break-cells t_0)))
      (set-thread-ignore-break-cells!
       t_0
       (if (not ignore_0)
         bc_0
         (if (hash? ignore_0)
           (hash-set ignore_0 bc_0 #t)
           (hasheq ignore_0 #t bc_0 #t)))))))
(define thread-remove-ignored-break-cell!
  (lambda (t_0 bc_0)
    (begin
      (start-atomic)
      (if (thread-ignore-break-cell? t_0 bc_0)
        (let ((ignore_0 (thread-ignore-break-cells t_0)))
          (set-thread-ignore-break-cells!
           t_0
           (if (eq? ignore_0 bc_0) #f (hash-remove ignore_0 bc_0))))
        (void))
      (end-atomic))))
(define enqueue-mail!
  (lambda (thd_0 v_0) (queue-add! (thread-mailbox thd_0) v_0)))
(define dequeue-mail!
  (lambda (thd_0)
    (let ((mbx_0 (thread-mailbox thd_0)))
      (if (not (queue-start mbx_0))
        (|#%app| host:internal-error "no mail!")
        (queue-remove! mbx_0)))))
(define is-mail?
  (lambda (thd_0)
    (not (let ((q_0 (thread-mailbox thd_0))) (not (queue-start q_0))))))
(define push-mail!
  (lambda (thd_0 v_0) (queue-add-front! (thread-mailbox thd_0) v_0)))
(define add-mailbox-wakeup!
  (lambda (thd_0 wakeup_0)
    (set-thread-mailbox-wakeups!
     thd_0
     (cons wakeup_0 (thread-mailbox-wakeups thd_0)))))
(define remove-mailbox-wakeup!
  (lambda (thd_0 wakeup_0)
    (set-thread-mailbox-wakeups!
     thd_0
     (let ((list_0 (thread-mailbox-wakeups thd_0)))
       (do-remove 'remq wakeup_0 list_0 eq?)))))
(define run-mailbox-wakeups!
  (lambda (thd_0)
    (let ((wakeups_0 (thread-mailbox-wakeups thd_0)))
      (if (null? wakeups_0)
        (void)
        (begin
          (set-thread-mailbox-wakeups! thd_0 null)
          (let ((lst_0 (reverse$1 wakeups_0)))
            (letrec*
             ((for-loop_0
               (|#%name|
                for-loop
                (lambda (lst_1)
                  (if (pair? lst_1)
                    (let ((wakeup_0 (unsafe-car lst_1)))
                      (let ((rest_0 (unsafe-cdr lst_1)))
                        (begin (|#%app| wakeup_0) (for-loop_0 rest_0))))
                    (values))))))
             (for-loop_0 lst_0)))
          (void))))))
(define 1/thread-send
  (let ((thread-send_0
         (|#%name|
          thread-send
          (lambda (thd61_0 v62_0 fail-thunk60_0)
            (let ((fail-thunk_0
                   (if (eq? fail-thunk60_0 unsafe-undefined)
                     (|#%name|
                      fail-thunk
                      (lambda ()
                        (raise-arguments-error
                         'thread-send
                         "target thread is not running")))
                     fail-thunk60_0)))
              (begin
                (if (1/thread? thd61_0)
                  (void)
                  (raise-argument-error 'thread-send "thread?" thd61_0))
                (if (let ((or-part_0 (not fail-thunk_0)))
                      (if or-part_0
                        or-part_0
                        (if (procedure? fail-thunk_0)
                          (procedure-arity-includes? fail-thunk_0 0)
                          #f)))
                  (void)
                  (raise-argument-error
                   'thread-send
                   "(or/c (procedure-arity-includes/c 0) #f)"
                   fail-thunk_0))
                (|#%app|
                 (begin
                   (start-atomic)
                   (begin0
                     (if (not (is-thread-dead? thd61_0))
                       (begin
                         (queue-add! (thread-mailbox thd61_0) v62_0)
                         (run-mailbox-wakeups! thd61_0)
                         void)
                       (if fail-thunk_0 fail-thunk_0 (lambda () #f)))
                     (end-atomic))))))))))
    (|#%name|
     thread-send
     (case-lambda
      ((thd_0 v_0) (thread-send_0 thd_0 v_0 unsafe-undefined))
      ((thd_0 v_0 fail-thunk60_0) (thread-send_0 thd_0 v_0 fail-thunk60_0))))))
(define 1/thread-receive
  (|#%name|
   thread-receive
   (lambda ()
     (|#%app|
      (begin
        (start-atomic)
        (begin0
          (let ((t_0 (current-thread/in-racket)))
            (if (is-mail? t_0)
              (let ((v_0 (dequeue-mail! t_0)))
                (lambda () (begin (future-barrier-exit) v_0)))
              (let ((wakeup_0
                     (|#%name| wakeup (lambda () (thread-reschedule! t_0)))))
                (begin
                  (add-mailbox-wakeup! t_0 wakeup_0)
                  (let ((temp124_0
                         (lambda ()
                           (begin
                             (remove-mailbox-wakeup! t_0 wakeup_0)
                             void))))
                    (let ((do-yield_0
                           (thread-deschedule!.1 void t_0 #f temp124_0)))
                      (lambda ()
                        (begin (|#%app| do-yield_0) (1/thread-receive)))))))))
          (end-atomic/no-barrier-exit)))))))
(define 1/thread-try-receive
  (|#%name|
   thread-try-receive
   (lambda ()
     (begin
       (start-atomic)
       (begin0
         (let ((t_0 (current-thread/in-racket)))
           (if (is-mail? t_0) (dequeue-mail! t_0) #f))
         (end-atomic))))))
(define 1/thread-rewind-receive
  (|#%name|
   thread-rewind-receive
   (lambda (lst_0)
     (begin
       (if (list? lst_0)
         (void)
         (raise-argument-error 'thread-rewind-receive "list?" lst_0))
       (begin
         (start-atomic)
         (let ((t_0 (current-thread/in-racket)))
           (begin
             (for-each_2009
              (lambda (msg_0) (queue-add-front! (thread-mailbox t_0) msg_0))
              lst_0)
             (if (is-mail? t_0) (run-mailbox-wakeups! t_0) (void))
             (end-atomic))))))))
(define finish_3486
  (make-struct-type-install-properties
   '(thread-receive-evt)
   0
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (self_0 poll-ctx_0)
        (let ((t_0 (current-thread/in-racket)))
          (if (is-mail? t_0)
            (values (list self_0) #f)
            (if (poll-ctx-poll? poll-ctx_0)
              (values #f self_0)
              (let ((select-proc_0 (poll-ctx-select-proc poll-ctx_0)))
                (let ((waiting?_0 #t))
                  (let ((wakeup_0
                         (|#%name|
                          wakeup
                          (lambda ()
                            (if waiting?_0
                              (|#%app| select-proc_0 'notify)
                              (void))))))
                    (begin
                      (add-mailbox-wakeup! t_0 wakeup_0)
                      (values
                       #f
                       (control-state-evt9.1
                        the-async-evt
                        (lambda (v_0) self_0)
                        (lambda ()
                          (begin
                            (set! waiting?_0 #f)
                            (remove-mailbox-wakeup! t_0 wakeup_0)))
                        void
                        (lambda ()
                          (if (is-mail? t_0)
                            (values self_0 #t)
                            (begin
                              (set! waiting?_0 #t)
                              (add-mailbox-wakeup! t_0 wakeup_0)
                              (values #f #f)))))))))))))))))
   (current-inspector)
   #f
   '()
   #f
   'thread-receiver-evt))
(define struct:thread-receiver-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'thread-receive-evt
   #f
   (|#%nongenerative-uid| thread-receive-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_3486 'proc)
   (finish_3486 'arity)
   #f
   |#%system-inspector|))
(define effect_2506 (finish_3486 struct:thread-receiver-evt))
(define thread-receiver-evt63.1
  (|#%name|
   thread-receiver-evt
   (record-constructor
    (make-record-constructor-descriptor struct:thread-receiver-evt #f #f))))
(define thread-receiver-evt?_2591
  (|#%name| thread-receive-evt? (record-predicate struct:thread-receiver-evt)))
(define thread-receiver-evt?
  (|#%name|
   thread-receive-evt?
   (lambda (v)
     (if (thread-receiver-evt?_2591 v)
       #t
       ($value
        (if (impersonator? v)
          (thread-receiver-evt?_2591 (impersonator-val v))
          #f))))))
(define 1/thread-receive-evt
  (|#%name| thread-receive-evt (lambda () (thread-receiver-evt63.1))))
(define future->thread (lambda (f_0) #f))
(define future-swapping-out?$1
  (|#%name| future-swapping-out? (lambda (f_0) #f)))
(define set-future->thread!
  (lambda (f->t_0 swapping-out?_0)
    (begin
      (set! future->thread f->t_0)
      (set! future-swapping-out?$1 swapping-out?_0))))
(define effect_2329
  (begin
    (void
     (|#%app|
      set-immediate-allocation-check-proc!
      (lambda (n_0)
        (let ((t_0 (1/current-thread)))
          (if t_0
            (let ((mrefs_0 (thread-custodian-references t_0)))
              (if (null? mrefs_0)
                (void)
                (custodian-check-immediate-limit (car mrefs_0) n_0)))
            (void))))))
    (void)))
(define effect_2552
  (begin
    (void
     (let ((thread-engine_0
            (lambda (v_0)
              (if (1/thread? v_0)
                (let ((e_0 (thread-engine v_0)))
                  (if (not (eq? e_0 'done))
                    (if (not (eq? e_0 'running)) e_0 #f)
                    #f))
                #f))))
       (set! thread-engine-for-roots thread-engine_0)))
    (void)))
(define 1/call-with-memory-region
  (|#%name|
   call-with-memory-region
   (lambda (c_0 thunk_0)
     (begin
       (if (1/custodian? c_0)
         (void)
         (raise-argument-error 'call-with-memory-region "custodian?" c_0))
       (begin
         (if (if (procedure? thunk_0) (procedure-arity-includes? thunk_0 0) #f)
           (void)
           (raise-argument-error
            'call-with-memory-region
            "(procedure-arity-includes/c 0)"
            thunk_0))
         (let ((cc_0 (1/current-custodian)))
           (begin
             (if (let ((or-part_0 (eq? c_0 cc_0)))
                   (if or-part_0 or-part_0 (custodian-subordinate? c_0 cc_0)))
               (void)
               (raise-arguments-error
                'call-with-memory-region
                "the current custodian does not manage the given custodian"
                "custodian"
                c_0
                "current custodian"
                cc_0))
             (begin
               (future-barrier)
               (let ((t_0 (current-thread/in-racket)))
                 (let ((region_0 (custodian-memory-region c_0)))
                   (let ((saved_0 #f))
                     (dynamic-wind
                      (lambda ()
                        (set! saved_0
                          (set-current-memory-region! t_0 region_0)))
                      thunk_0
                      (lambda ()
                        (set-current-memory-region! t_0 saved_0))))))))))))))
(define set-current-memory-region!
  (lambda (t_0 region_0)
    (begin
      (start-atomic)
      (let ((old_0 (thread-memory-region t_0)))
        (begin
          (if (eqv? old_0 region_0)
            (void)
            (begin
              (set-thread-memory-region! t_0 region_0)
              (|#%app| host:set-allocation-region! region_0)))
          (end-atomic)
          old_0)))))
(define finish_2112
  (make-struct-type-install-properties
   '(channel)
   4
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (ch_0 poll-ctx_0) (channel-get/poll ch_0 poll-ctx_0)))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'channel))
(define struct:channel
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'channel
   #f
   (|#%nongenerative-uid| channel)
   #f
   #f
   '(4 . 12)
   'make-struct-type
   (finish_2112 'proc)
   (finish_2112 'arity)
   #f
   |#%system-inspector|))
(define effect_2481 (finish_2112 struct:channel))
(define channel1.1
  (|#%name|
   channel
   (record-constructor
    (make-record-constructor-descriptor struct:channel #f #f))))
(define 1/channel?_2784 (|#%name| channel? (record-predicate struct:channel)))
(define 1/channel?
  (|#%name|
   channel?
   (lambda (v)
     (if (1/channel?_2784 v)
       #t
       ($value
        (if (impersonator? v) (1/channel?_2784 (impersonator-val v)) #f))))))
(define channel-get-queue_2731
  (|#%name| channel-get-queue (record-accessor struct:channel 0)))
(define channel-get-queue
  (|#%name|
   channel-get-queue
   (lambda (s)
     (if (1/channel?_2784 s)
       (channel-get-queue_2731 s)
       ($value
        (impersonate-ref
         channel-get-queue_2731
         struct:channel
         0
         s
         'get-queue))))))
(define channel-put-queue_2027
  (|#%name| channel-put-queue (record-accessor struct:channel 1)))
(define channel-put-queue
  (|#%name|
   channel-put-queue
   (lambda (s)
     (if (1/channel?_2784 s)
       (channel-put-queue_2027 s)
       ($value
        (impersonate-ref
         channel-put-queue_2027
         struct:channel
         1
         s
         'put-queue))))))
(define channel-get-queued-sema_2275
  (|#%name| channel-get-queued-sema (record-accessor struct:channel 2)))
(define channel-get-queued-sema
  (|#%name|
   channel-get-queued-sema
   (lambda (s)
     (if (1/channel?_2784 s)
       (channel-get-queued-sema_2275 s)
       ($value
        (impersonate-ref
         channel-get-queued-sema_2275
         struct:channel
         2
         s
         'get-queued-sema))))))
(define channel-put-queued-sema_2136
  (|#%name| channel-put-queued-sema (record-accessor struct:channel 3)))
(define channel-put-queued-sema
  (|#%name|
   channel-put-queued-sema
   (lambda (s)
     (if (1/channel?_2784 s)
       (channel-put-queued-sema_2136 s)
       ($value
        (impersonate-ref
         channel-put-queued-sema_2136
         struct:channel
         3
         s
         'put-queued-sema))))))
(define set-channel-get-queued-sema!_2643
  (|#%name| set-channel-get-queued-sema! (record-mutator struct:channel 2)))
(define set-channel-get-queued-sema!
  (|#%name|
   set-channel-get-queued-sema!
   (lambda (s v)
     (if (1/channel?_2784 s)
       (set-channel-get-queued-sema!_2643 s v)
       ($value
        (impersonate-set!
         set-channel-get-queued-sema!_2643
         struct:channel
         2
         2
         s
         v
         'get-queued-sema))))))
(define set-channel-put-queued-sema!_2735
  (|#%name| set-channel-put-queued-sema! (record-mutator struct:channel 3)))
(define set-channel-put-queued-sema!
  (|#%name|
   set-channel-put-queued-sema!
   (lambda (s v)
     (if (1/channel?_2784 s)
       (set-channel-put-queued-sema!_2735 s v)
       ($value
        (impersonate-set!
         set-channel-put-queued-sema!_2735
         struct:channel
         3
         3
         s
         v
         'put-queued-sema))))))
(define finish_1979
  (make-struct-type-install-properties
   '(channel-put-evt)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (cp_0 poll-ctx_0)
        (let ((app_0 (channel-put-evt*-ch cp_0)))
          (channel-put/poll
           app_0
           (channel-put-evt*-v cp_0)
           cp_0
           poll-ctx_0))))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'channel-put-evt*))
(define struct:channel-put-evt*
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'channel-put-evt
   #f
   (|#%nongenerative-uid| channel-put-evt)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_1979 'proc)
   (finish_1979 'arity)
   #f
   |#%system-inspector|))
(define effect_2715 (finish_1979 struct:channel-put-evt*))
(define channel-put-evt*2.1
  (|#%name|
   channel-put-evt*
   (record-constructor
    (make-record-constructor-descriptor struct:channel-put-evt* #f #f))))
(define channel-put-evt*?_2795
  (|#%name| channel-put-evt? (record-predicate struct:channel-put-evt*)))
(define channel-put-evt*?
  (|#%name|
   channel-put-evt?
   (lambda (v)
     (if (channel-put-evt*?_2795 v)
       #t
       ($value
        (if (impersonator? v)
          (channel-put-evt*?_2795 (impersonator-val v))
          #f))))))
(define channel-put-evt*-ch_2175
  (|#%name| channel-put-evt-ch (record-accessor struct:channel-put-evt* 0)))
(define channel-put-evt*-ch
  (|#%name|
   channel-put-evt-ch
   (lambda (s)
     (if (channel-put-evt*?_2795 s)
       (channel-put-evt*-ch_2175 s)
       ($value
        (impersonate-ref
         channel-put-evt*-ch_2175
         struct:channel-put-evt*
         0
         s
         'ch))))))
(define channel-put-evt*-v_2260
  (|#%name| channel-put-evt-v (record-accessor struct:channel-put-evt* 1)))
(define channel-put-evt*-v
  (|#%name|
   channel-put-evt-v
   (lambda (s)
     (if (channel-put-evt*?_2795 s)
       (channel-put-evt*-v_2260 s)
       ($value
        (impersonate-ref
         channel-put-evt*-v_2260
         struct:channel-put-evt*
         1
         s
         'v))))))
(define finish_2400
  (make-struct-type-install-properties
   '(channel-select-waiter)
   1
   0
   struct:select-waiter
   null
   (current-inspector)
   #f
   '(0)
   #f
   'channel-select-waiter))
(define struct:channel-select-waiter
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'channel-select-waiter
   struct:select-waiter
   (|#%nongenerative-uid| channel-select-waiter)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2400 'proc)
   (finish_2400 'arity)
   #f
   |#%system-inspector|))
(define effect_2956 (finish_2400 struct:channel-select-waiter))
(define channel-select-waiter3.1
  (|#%name|
   channel-select-waiter
   (record-constructor
    (make-record-constructor-descriptor struct:channel-select-waiter #f #f))))
(define channel-select-waiter?_2334
  (|#%name|
   channel-select-waiter?
   (record-predicate struct:channel-select-waiter)))
(define channel-select-waiter?
  (|#%name|
   channel-select-waiter?
   (lambda (v)
     (if (channel-select-waiter?_2334 v)
       #t
       ($value
        (if (impersonator? v)
          (channel-select-waiter?_2334 (impersonator-val v))
          #f))))))
(define channel-select-waiter-thread_2342
  (|#%name|
   channel-select-waiter-thread
   (record-accessor struct:channel-select-waiter 0)))
(define channel-select-waiter-thread
  (|#%name|
   channel-select-waiter-thread
   (lambda (s)
     (if (channel-select-waiter?_2334 s)
       (channel-select-waiter-thread_2342 s)
       ($value
        (impersonate-ref
         channel-select-waiter-thread_2342
         struct:channel-select-waiter
         0
         s
         'thread))))))
(define 1/make-channel
  (|#%name|
   make-channel
   (lambda ()
     (let ((app_0 (make-queue))) (channel1.1 app_0 (make-queue) #f #f)))))
(define channel-get
  (lambda (ch_0)
    (begin
      (if (1/channel? ch_0)
        (void)
        (raise-argument-error 'channel-get "channel?" ch_0))
      (if (|#%app| evt-impersonator? ch_0)
        (|#%app| sync-on-channel ch_0)
        (let ((b_0 (box #f)))
          (begin
            (letrec*
             ((receive_0
               (|#%name|
                receive
                (lambda ()
                  (|#%app|
                   (begin
                     (start-atomic)
                     (begin0
                       (let ((pw+v_0 (queue-remove! (channel-put-queue ch_0))))
                         (let ((gw_0 (current-thread/in-racket)))
                           (if (not pw+v_0)
                             (let ((gq_0 (channel-get-queue ch_0)))
                               (let ((n_0 (queue-add! gq_0 (cons gw_0 b_0))))
                                 (begin
                                   (post-queued-get ch_0)
                                   (let ((interrupt-cb_0
                                          (lambda ()
                                            (begin
                                              (queue-remove-node! gq_0 n_0)
                                              (lambda () (receive_0))))))
                                     (|#%app|
                                      (waiter-methods-suspend
                                       (waiter-ref gw_0))
                                      gw_0
                                      interrupt-cb_0)))))
                             (begin
                               (set-box! b_0 (cdr pw+v_0))
                               (let ((w_0 (car pw+v_0)))
                                 (|#%app|
                                  (waiter-methods-resume (waiter-ref w_0))
                                  w_0
                                  (void)))
                               void))))
                       (end-atomic/no-barrier-exit))))))))
             (receive_0))
            (unbox b_0)))))))
(define channel-get-poll-or-semaphore
  (lambda (ch_0)
    (call-with-values
     (lambda () (channel-get/poll ch_0 'sema))
     (lambda (results_0 sema_0) (if results_0 results_0 sema_0)))))
(define channel-get/poll
  (lambda (ch_0 poll-ctx_0)
    (let ((pq_0 (channel-put-queue ch_0)))
      (let ((pw+v_0 (queue-fremove! pq_0 not-matching-select-waiter)))
        (if pw+v_0
          (begin
            (let ((w_0 (car pw+v_0)))
              (|#%app| (waiter-methods-resume (waiter-ref w_0)) w_0 (void)))
            (values (list (cdr pw+v_0)) #f))
          (if (eq? poll-ctx_0 'sema)
            (begin
              (if (channel-put-queued-sema ch_0)
                (void)
                (set-channel-put-queued-sema! ch_0 (1/make-semaphore)))
              (values #f (channel-put-queued-sema ch_0)))
            (if (poll-ctx-poll? poll-ctx_0)
              (values #f ch_0)
              (let ((b_0 (box #f)))
                (let ((gq_0 (channel-get-queue ch_0)))
                  (let ((gw_0
                         (channel-select-waiter3.1
                          (poll-ctx-select-proc poll-ctx_0)
                          (current-thread/in-racket))))
                    (let ((n_0 (queue-add! gq_0 (cons gw_0 b_0))))
                      (begin
                        (post-queued-get ch_0)
                        (values
                         #f
                         (control-state-evt9.1
                          the-async-evt
                          (lambda (v_0) (unbox b_0))
                          (lambda () (queue-remove-node! gq_0 n_0))
                          void
                          (lambda ()
                            (let ((pw+v_1
                                   (queue-fremove!
                                    pq_0
                                    not-matching-select-waiter)))
                              (if pw+v_1
                                (begin
                                  (let ((w_0 (car pw+v_1)))
                                    (|#%app|
                                     (waiter-methods-resume (waiter-ref w_0))
                                     w_0
                                     (void)))
                                  (set-box! b_0 (cdr pw+v_1))
                                  (values #t #t))
                                (begin
                                  (set! n_0 (queue-add! gq_0 (cons gw_0 b_0)))
                                  (post-queued-get ch_0)
                                  (values #f #f)))))))))))))))))))
(define post-queued-get
  (lambda (ch_0)
    (let ((sema_0 (channel-get-queued-sema ch_0)))
      (if sema_0
        (begin
          (semaphore-post-all/atomic sema_0)
          (set-channel-get-queued-sema! ch_0 #f))
        (void)))))
(define channel-put
  (lambda (ch_0 v_0)
    (begin
      (if (1/channel? ch_0)
        (void)
        (raise-argument-error 'channel-put "channel?" ch_0))
      (if (|#%app| channel-put-impersonator? ch_0)
        (channel-impersonator-put ch_0 v_0 channel-put)
        (|#%app|
         (begin
           (start-atomic)
           (begin0
             (let ((gw+b_0 (queue-remove! (channel-get-queue ch_0))))
               (let ((pw_0 (current-thread/in-racket)))
                 (if (not gw+b_0)
                   (let ((pq_0 (channel-put-queue ch_0)))
                     (let ((n_0 (queue-add! pq_0 (cons pw_0 v_0))))
                       (begin
                         (post-queued-put ch_0)
                         (let ((interrupt-cb_0
                                (lambda ()
                                  (begin
                                    (queue-remove-node! pq_0 n_0)
                                    (lambda () (channel-put ch_0 v_0))))))
                           (|#%app|
                            (waiter-methods-suspend (waiter-ref pw_0))
                            pw_0
                            interrupt-cb_0)))))
                   (begin
                     (set-box! (cdr gw+b_0) v_0)
                     (let ((w_0 (car gw+b_0)))
                       (|#%app|
                        (waiter-methods-resume (waiter-ref w_0))
                        w_0
                        v_0))
                     void))))
             (end-atomic/no-barrier-exit))))))))
(define channel-put-poll-or-semaphore
  (lambda (put-evt_0)
    (let ((ch_0 (channel-put-evt*-ch put-evt_0)))
      (let ((v_0 (channel-put-evt*-v put-evt_0)))
        (call-with-values
         (lambda () (channel-put/poll ch_0 v_0 put-evt_0 'sema))
         (lambda (results_0 sema_0) (if results_0 results_0 sema_0)))))))
(define channel-put/poll
  (lambda (ch_0 v_0 self_0 poll-ctx_0)
    (let ((gq_0 (channel-get-queue ch_0)))
      (let ((gw+b_0 (queue-fremove! gq_0 not-matching-select-waiter)))
        (if gw+b_0
          (begin
            (set-box! (cdr gw+b_0) v_0)
            (let ((w_0 (car gw+b_0)))
              (|#%app| (waiter-methods-resume (waiter-ref w_0)) w_0 v_0))
            (values (list self_0) #f))
          (if (eq? poll-ctx_0 'sema)
            (begin
              (if (channel-get-queued-sema ch_0)
                (void)
                (set-channel-get-queued-sema! ch_0 (1/make-semaphore)))
              (values #f (channel-get-queued-sema ch_0)))
            (if (poll-ctx-poll? poll-ctx_0)
              (values #f self_0)
              (let ((pq_0 (channel-put-queue ch_0)))
                (let ((pw_0
                       (channel-select-waiter3.1
                        (poll-ctx-select-proc poll-ctx_0)
                        (current-thread/in-racket))))
                  (let ((n_0 (queue-add! pq_0 (cons pw_0 v_0))))
                    (begin
                      (post-queued-put ch_0)
                      (values
                       #f
                       (control-state-evt9.1
                        the-async-evt
                        (lambda (v_1) self_0)
                        (lambda () (queue-remove-node! pq_0 n_0))
                        void
                        (lambda ()
                          (let ((gw+b_1
                                 (queue-fremove!
                                  gq_0
                                  not-matching-select-waiter)))
                            (if gw+b_1
                              (begin
                                (set-box! (cdr gw+b_1) v_0)
                                (let ((w_0 (car gw+b_1)))
                                  (|#%app|
                                   (waiter-methods-resume (waiter-ref w_0))
                                   w_0
                                   v_0))
                                (values self_0 #t))
                              (begin
                                (set! n_0 (queue-add! pq_0 (cons pw_0 v_0)))
                                (post-queued-put ch_0)
                                (values #f #f))))))))))))))))))
(define post-queued-put
  (lambda (ch_0)
    (let ((sema_0 (channel-put-queued-sema ch_0)))
      (if sema_0
        (begin
          (semaphore-post-all/atomic sema_0)
          (set-channel-put-queued-sema! ch_0 #f))
        (void)))))
(define 1/channel-put-evt
  (|#%name|
   channel-put-evt
   (lambda (ch_0 v_0)
     (begin
       (if (1/channel? ch_0)
         (void)
         (raise-argument-error 'channel-put-evt "channel?" ch_0))
       (if (|#%app| channel-put-impersonator? ch_0)
         (channel-impersonator-put ch_0 v_0 1/channel-put-evt)
         (channel-put-evt*2.1 ch_0 v_0))))))
(define 1/channel-put-evt?
  (|#%name| channel-put-evt? (lambda (v_0) (channel-put-evt*? v_0))))
(define channel-impersonator-put
  (lambda (ch_0 v_0 channel-put_0)
    (let ((ch+put-proc_0 (|#%app| channel-put-impersonator-ref ch_0)))
      (let ((old-ch_0 (car ch+put-proc_0)))
        (let ((new-v_0 (|#%app| (cdr ch+put-proc_0) old-ch_0 v_0)))
          (|#%app| channel-put_0 old-ch_0 new-v_0))))))
(define channel-put-do
  (lambda (v_0)
    (let ((app_0 (channel-put-evt*-ch v_0)))
      (channel-put app_0 (channel-put-evt*-v v_0)))))
(define not-matching-select-waiter
  (lambda (w+b/v_0)
    (let ((w_0 (car w+b/v_0)))
      (let ((or-part_0 (not (channel-select-waiter? w_0))))
        (if or-part_0
          or-part_0
          (not
           (let ((app_0 (current-thread/in-racket)))
             (eq? app_0 (channel-select-waiter-thread w_0)))))))))
(define sync-on-channel #f)
(define set-sync-on-channel! (lambda (sync_0) (set! sync-on-channel sync_0)))
(define-values
 (impersonator-prop:channel-put
  channel-put-impersonator?
  channel-put-impersonator-ref)
 (make-impersonator-property 'channel-put-impersonator))
(define 1/chaperone-evt
  (|#%name|
   chaperone-evt
   (lambda (evt_0 proc_0 . args_0)
     (begin
       (if (1/evt? evt_0)
         (void)
         (raise-argument-error 'chaperone-evt "evt?" evt_0))
       (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 1) #f)
         (void)
         (raise-argument-error proc_0 "(procedure-arity-includes/c 1)" proc_0))
       (do-chaperone-evt
        'chaperone-evt
        "evt"
        #t
        evt_0
        proc_0
        args_0
        (lambda (v_0)
          (if (1/evt? v_0)
            (void)
            (raise-result-error 'chaperone-evt "evt?" v_0))))))))
(define do-chaperone-evt
  (lambda (who_0 what_0 chaperone?_0 evt_0 proc_0 args_0 check-evt_0)
    (begin
      (check-impersonator-properties who_0 args_0)
      (apply
       chaperone-struct
       evt_0
       (if (primary-evt? evt_0)
         primary-evt-ref
         (if (secondary-evt? evt_0)
           secondary-evt-ref
           (|#%app| host:internal-error "unrecognized evt to impersonate")))
       (lambda (evt_1 v_0) v_0)
       impersonator-prop:evt
       (lambda (also-evt_0)
         (call-with-values
          (lambda () (|#%app| proc_0 evt_0))
          (case-lambda
           ((new-evt_0 wrap_0)
            (begin
              (if chaperone?_0
                (check-chaperone-of what_0 new-evt_0 evt_0)
                (void))
              (|#%app| check-evt_0 new-evt_0)
              (if (if (procedure? wrap_0)
                    (procedure-arity-includes? wrap_0 1)
                    #f)
                (void)
                (raise-result-error
                 who_0
                 "(procedure-arity-includes/c 1)"
                 wrap_0))
              (handle-evt8.1
               new-evt_0
               (lambda rs_0
                 (call-with-values
                  (lambda () (apply wrap_0 rs_0))
                  (lambda new-rs_0
                    (begin
                      (if (let ((app_0 (length rs_0)))
                            (= app_0 (length new-rs_0)))
                        (void)
                        (raise
                         (let ((app_0
                                (let ((who_1
                                       (string-append
                                        what_0
                                        " "
                                        (if chaperone?_0
                                          "chaperone"
                                          "impersonator"))))
                                  (let ((msg_0
                                         (let ((app_0
                                                (number->string
                                                 (length rs_0))))
                                           (string-append
                                            "result wrapper returned wrong number of values\n"
                                            "  expected count: "
                                            app_0
                                            "\n"
                                            "  returned count: "
                                            (number->string
                                             (length new-rs_0))))))
                                    (let ((who_2 who_1))
                                      (error-message->adjusted-string
                                       who_2
                                       'racket/primitive
                                       msg_0
                                       'racket/primitive))))))
                           (|#%app|
                            exn:fail:contract:arity
                            app_0
                            (current-continuation-marks)))))
                      (if chaperone?_0
                        (begin
                          (letrec*
                           ((for-loop_0
                             (|#%name|
                              for-loop
                              (lambda (lst_0 lst_1)
                                (if (if (pair? lst_0) (pair? lst_1) #f)
                                  (let ((r_0 (unsafe-car lst_0)))
                                    (let ((rest_0 (unsafe-cdr lst_0)))
                                      (let ((new-r_0 (unsafe-car lst_1)))
                                        (let ((rest_1 (unsafe-cdr lst_1)))
                                          (begin
                                            (check-chaperone-of
                                             what_0
                                             new-r_0
                                             r_0)
                                            (for-loop_0 rest_0 rest_1))))))
                                  (values))))))
                           (for-loop_0 rs_0 new-rs_0))
                          (void))
                        (void))
                      (apply values new-rs_0))))))))
           (args_1
            (raise
             (let ((app_0
                    (let ((who_1
                           (string-append
                            what_0
                            " "
                            (if chaperone?_0 "chaperone" "impersonator"))))
                      (let ((msg_0
                             (string-append
                              "returned wrong number of values\n"
                              "  expected count: 2\n"
                              "  returned count: "
                              (number->string (length args_1)))))
                        (let ((who_2 who_1))
                          (error-message->adjusted-string
                           who_2
                           'racket/primitive
                           msg_0
                           'racket/primitive))))))
               (|#%app|
                exn:fail:contract:arity
                app_0
                (current-continuation-marks))))))))
       args_0))))
(define 1/chaperone-channel
  (|#%name|
   chaperone-channel
   (lambda (ch_0 get-proc_0 put-proc_0 . args_0)
     (do-impersonate-channel
      'chaperone-channel
      #t
      ch_0
      get-proc_0
      put-proc_0
      args_0))))
(define 1/impersonate-channel
  (|#%name|
   impersonate-channel
   (lambda (ch_0 get-proc_0 put-proc_0 . args_0)
     (do-impersonate-channel
      'impersonate-channel
      #f
      ch_0
      get-proc_0
      put-proc_0
      args_0))))
(define do-impersonate-channel
  (lambda (who_0 chaperone?_0 ch_0 get-proc_0 put-proc_0 args_0)
    (begin
      (if (1/channel? ch_0)
        (void)
        (raise-argument-error who_0 "channel?" ch_0))
      (if (if (procedure? get-proc_0)
            (procedure-arity-includes? get-proc_0 1)
            #f)
        (void)
        (raise-argument-error
         who_0
         "(procedure-arity-includes/c 1)"
         get-proc_0))
      (if (if (procedure? put-proc_0)
            (procedure-arity-includes? put-proc_0 2)
            #f)
        (void)
        (raise-argument-error
         who_0
         "(procedure-arity-includes/c 2)"
         put-proc_0))
      (do-chaperone-evt
       who_0
       "channel"
       chaperone?_0
       ch_0
       get-proc_0
       (list*
        impersonator-prop:channel-put
        (cons
         ch_0
         (lambda (ch_1 v_0)
           (let ((new-v_0 (|#%app| put-proc_0 ch_1 v_0)))
             (begin
               (if chaperone?_0
                 (check-chaperone-of "channel" new-v_0 v_0)
                 (void))
               new-v_0))))
        args_0)
       (lambda (v_0)
         (if (1/channel? v_0)
           (void)
           (raise-result-error who_0 "channel?" v_0)))))))
(define check-chaperone-of
  (lambda (what_0 new-r_0 r_0)
    (if (chaperone-of? new-r_0 r_0)
      (void)
      (let ((app_0 (string->symbol (string-append what_0 " chaperone"))))
        (raise-arguments-error
         app_0
         (string-append
          "non-chaperone result;\n"
          " received a value that is not a chaperone of the original value\n")
         "value"
         r_0
         "non-chaperone value"
         new-r_0)))))
(define check-impersonator-properties
  (lambda (who_0 args_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (args_1)
          (if (null? args_1)
            (void)
            (begin
              (if (impersonator-property? (car args_1))
                (void)
                (raise-argument-error
                 who_0
                 "impersonator-property?"
                 (car args_1)))
              (if (null? (cdr args_1))
                (raise-arguments-error
                 who_0
                 "missing an argument after an impersonator-property argument"
                 "impersonator property"
                 (car args_1))
                (loop_0 (cddr args_1)))))))))
     (loop_0 args_0))))
(define finish_2580
  (make-struct-type-install-properties
   '(syncing)
   5
   0
   #f
   null
   (current-inspector)
   #f
   '()
   #f
   'syncing))
(define struct:syncing
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'syncing
   #f
   (|#%nongenerative-uid| syncing)
   #f
   #f
   '(5 . 31)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2363 (finish_2580 struct:syncing))
(define syncing1.1
  (|#%name|
   syncing
   (record-constructor
    (make-record-constructor-descriptor struct:syncing #f #f))))
(define syncing?_2448 (|#%name| syncing? (record-predicate struct:syncing)))
(define syncing?
  (|#%name|
   syncing?
   (lambda (v)
     (if (syncing?_2448 v)
       #t
       ($value
        (if (impersonator? v) (syncing?_2448 (impersonator-val v)) #f))))))
(define syncing-selected_2375
  (|#%name| syncing-selected (record-accessor struct:syncing 0)))
(define syncing-selected
  (|#%name|
   syncing-selected
   (lambda (s)
     (if (syncing?_2448 s)
       (syncing-selected_2375 s)
       ($value
        (impersonate-ref
         syncing-selected_2375
         struct:syncing
         0
         s
         'selected))))))
(define syncing-syncers_2564
  (|#%name| syncing-syncers (record-accessor struct:syncing 1)))
(define syncing-syncers
  (|#%name|
   syncing-syncers
   (lambda (s)
     (if (syncing?_2448 s)
       (syncing-syncers_2564 s)
       ($value
        (impersonate-ref syncing-syncers_2564 struct:syncing 1 s 'syncers))))))
(define syncing-wakeup_2421
  (|#%name| syncing-wakeup (record-accessor struct:syncing 2)))
(define syncing-wakeup
  (|#%name|
   syncing-wakeup
   (lambda (s)
     (if (syncing?_2448 s)
       (syncing-wakeup_2421 s)
       ($value
        (impersonate-ref syncing-wakeup_2421 struct:syncing 2 s 'wakeup))))))
(define syncing-disable-break_2747
  (|#%name| syncing-disable-break (record-accessor struct:syncing 3)))
(define syncing-disable-break
  (|#%name|
   syncing-disable-break
   (lambda (s)
     (if (syncing?_2448 s)
       (syncing-disable-break_2747 s)
       ($value
        (impersonate-ref
         syncing-disable-break_2747
         struct:syncing
         3
         s
         'disable-break))))))
(define syncing-need-retry?_2343
  (|#%name| syncing-need-retry? (record-accessor struct:syncing 4)))
(define syncing-need-retry?
  (|#%name|
   syncing-need-retry?
   (lambda (s)
     (if (syncing?_2448 s)
       (syncing-need-retry?_2343 s)
       ($value
        (impersonate-ref
         syncing-need-retry?_2343
         struct:syncing
         4
         s
         'need-retry?))))))
(define set-syncing-selected!_2425
  (|#%name| set-syncing-selected! (record-mutator struct:syncing 0)))
(define set-syncing-selected!
  (|#%name|
   set-syncing-selected!
   (lambda (s v)
     (if (syncing?_2448 s)
       (set-syncing-selected!_2425 s v)
       ($value
        (impersonate-set!
         set-syncing-selected!_2425
         struct:syncing
         0
         0
         s
         v
         'selected))))))
(define set-syncing-syncers!_2653
  (|#%name| set-syncing-syncers! (record-mutator struct:syncing 1)))
(define set-syncing-syncers!
  (|#%name|
   set-syncing-syncers!
   (lambda (s v)
     (if (syncing?_2448 s)
       (set-syncing-syncers!_2653 s v)
       ($value
        (impersonate-set!
         set-syncing-syncers!_2653
         struct:syncing
         1
         1
         s
         v
         'syncers))))))
(define set-syncing-wakeup!_2835
  (|#%name| set-syncing-wakeup! (record-mutator struct:syncing 2)))
(define set-syncing-wakeup!
  (|#%name|
   set-syncing-wakeup!
   (lambda (s v)
     (if (syncing?_2448 s)
       (set-syncing-wakeup!_2835 s v)
       ($value
        (impersonate-set!
         set-syncing-wakeup!_2835
         struct:syncing
         2
         2
         s
         v
         'wakeup))))))
(define set-syncing-disable-break!_2672
  (|#%name| set-syncing-disable-break! (record-mutator struct:syncing 3)))
(define set-syncing-disable-break!
  (|#%name|
   set-syncing-disable-break!
   (lambda (s v)
     (if (syncing?_2448 s)
       (set-syncing-disable-break!_2672 s v)
       ($value
        (impersonate-set!
         set-syncing-disable-break!_2672
         struct:syncing
         3
         3
         s
         v
         'disable-break))))))
(define set-syncing-need-retry?!_2470
  (|#%name| set-syncing-need-retry?! (record-mutator struct:syncing 4)))
(define set-syncing-need-retry?!
  (|#%name|
   set-syncing-need-retry?!
   (lambda (s v)
     (if (syncing?_2448 s)
       (set-syncing-need-retry?!_2470 s v)
       ($value
        (impersonate-set!
         set-syncing-need-retry?!_2470
         struct:syncing
         4
         4
         s
         v
         'need-retry?))))))
(define finish_2341
  (make-struct-type-install-properties
   '(syncer)
   9
   0
   #f
   null
   #f
   #f
   '()
   #f
   'syncer))
(define struct:syncer
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'syncer
   #f
   (|#%nongenerative-uid| syncer)
   #f
   #f
   '(9 . 511)
   'make-struct-type
   #f
   #f
   #f
   #f))
(define effect_2176 (finish_2341 struct:syncer))
(define syncer2.1
  (|#%name|
   syncer
   (record-constructor
    (make-record-constructor-descriptor struct:syncer #f #f))))
(define syncer?_2220 (|#%name| syncer? (record-predicate struct:syncer)))
(define syncer?
  (|#%name|
   syncer?
   (lambda (v)
     (if (syncer?_2220 v)
       #t
       ($value
        (if (impersonator? v) (syncer?_2220 (impersonator-val v)) #f))))))
(define syncer-evt_2678
  (|#%name| syncer-evt (record-accessor struct:syncer 0)))
(define syncer-evt
  (|#%name|
   syncer-evt
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-evt_2678 s)
       ($value (impersonate-ref syncer-evt_2678 struct:syncer 0 s 'evt))))))
(define syncer-wraps_2709
  (|#%name| syncer-wraps (record-accessor struct:syncer 1)))
(define syncer-wraps
  (|#%name|
   syncer-wraps
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-wraps_2709 s)
       ($value
        (impersonate-ref syncer-wraps_2709 struct:syncer 1 s 'wraps))))))
(define syncer-commits_2120
  (|#%name| syncer-commits (record-accessor struct:syncer 2)))
(define syncer-commits
  (|#%name|
   syncer-commits
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-commits_2120 s)
       ($value
        (impersonate-ref syncer-commits_2120 struct:syncer 2 s 'commits))))))
(define syncer-interrupted?_2265
  (|#%name| syncer-interrupted? (record-accessor struct:syncer 3)))
(define syncer-interrupted?
  (|#%name|
   syncer-interrupted?
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-interrupted?_2265 s)
       ($value
        (impersonate-ref
         syncer-interrupted?_2265
         struct:syncer
         3
         s
         'interrupted?))))))
(define syncer-interrupt_2546
  (|#%name| syncer-interrupt (record-accessor struct:syncer 4)))
(define syncer-interrupt
  (|#%name|
   syncer-interrupt
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-interrupt_2546 s)
       ($value
        (impersonate-ref
         syncer-interrupt_2546
         struct:syncer
         4
         s
         'interrupt))))))
(define syncer-abandons_1792
  (|#%name| syncer-abandons (record-accessor struct:syncer 5)))
(define syncer-abandons
  (|#%name|
   syncer-abandons
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-abandons_1792 s)
       ($value
        (impersonate-ref syncer-abandons_1792 struct:syncer 5 s 'abandons))))))
(define syncer-retry_2570
  (|#%name| syncer-retry (record-accessor struct:syncer 6)))
(define syncer-retry
  (|#%name|
   syncer-retry
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-retry_2570 s)
       ($value
        (impersonate-ref syncer-retry_2570 struct:syncer 6 s 'retry))))))
(define syncer-prev_3082
  (|#%name| syncer-prev (record-accessor struct:syncer 7)))
(define syncer-prev
  (|#%name|
   syncer-prev
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-prev_3082 s)
       ($value (impersonate-ref syncer-prev_3082 struct:syncer 7 s 'prev))))))
(define syncer-next_2299
  (|#%name| syncer-next (record-accessor struct:syncer 8)))
(define syncer-next
  (|#%name|
   syncer-next
   (lambda (s)
     (if (syncer?_2220 s)
       (syncer-next_2299 s)
       ($value (impersonate-ref syncer-next_2299 struct:syncer 8 s 'next))))))
(define set-syncer-evt!_2722
  (|#%name| set-syncer-evt! (record-mutator struct:syncer 0)))
(define set-syncer-evt!
  (|#%name|
   set-syncer-evt!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-evt!_2722 s v)
       ($value
        (impersonate-set! set-syncer-evt!_2722 struct:syncer 0 0 s v 'evt))))))
(define set-syncer-wraps!_2694
  (|#%name| set-syncer-wraps! (record-mutator struct:syncer 1)))
(define set-syncer-wraps!
  (|#%name|
   set-syncer-wraps!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-wraps!_2694 s v)
       ($value
        (impersonate-set!
         set-syncer-wraps!_2694
         struct:syncer
         1
         1
         s
         v
         'wraps))))))
(define set-syncer-commits!_2064
  (|#%name| set-syncer-commits! (record-mutator struct:syncer 2)))
(define set-syncer-commits!
  (|#%name|
   set-syncer-commits!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-commits!_2064 s v)
       ($value
        (impersonate-set!
         set-syncer-commits!_2064
         struct:syncer
         2
         2
         s
         v
         'commits))))))
(define set-syncer-interrupted?!_1948
  (|#%name| set-syncer-interrupted?! (record-mutator struct:syncer 3)))
(define set-syncer-interrupted?!
  (|#%name|
   set-syncer-interrupted?!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-interrupted?!_1948 s v)
       ($value
        (impersonate-set!
         set-syncer-interrupted?!_1948
         struct:syncer
         3
         3
         s
         v
         'interrupted?))))))
(define set-syncer-interrupt!_2374
  (|#%name| set-syncer-interrupt! (record-mutator struct:syncer 4)))
(define set-syncer-interrupt!
  (|#%name|
   set-syncer-interrupt!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-interrupt!_2374 s v)
       ($value
        (impersonate-set!
         set-syncer-interrupt!_2374
         struct:syncer
         4
         4
         s
         v
         'interrupt))))))
(define set-syncer-abandons!_1983
  (|#%name| set-syncer-abandons! (record-mutator struct:syncer 5)))
(define set-syncer-abandons!
  (|#%name|
   set-syncer-abandons!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-abandons!_1983 s v)
       ($value
        (impersonate-set!
         set-syncer-abandons!_1983
         struct:syncer
         5
         5
         s
         v
         'abandons))))))
(define set-syncer-retry!_2583
  (|#%name| set-syncer-retry! (record-mutator struct:syncer 6)))
(define set-syncer-retry!
  (|#%name|
   set-syncer-retry!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-retry!_2583 s v)
       ($value
        (impersonate-set!
         set-syncer-retry!_2583
         struct:syncer
         6
         6
         s
         v
         'retry))))))
(define set-syncer-prev!_2849
  (|#%name| set-syncer-prev! (record-mutator struct:syncer 7)))
(define set-syncer-prev!
  (|#%name|
   set-syncer-prev!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-prev!_2849 s v)
       ($value
        (impersonate-set!
         set-syncer-prev!_2849
         struct:syncer
         7
         7
         s
         v
         'prev))))))
(define set-syncer-next!_2406
  (|#%name| set-syncer-next! (record-mutator struct:syncer 8)))
(define set-syncer-next!
  (|#%name|
   set-syncer-next!
   (lambda (s v)
     (if (syncer?_2220 s)
       (set-syncer-next!_2406 s v)
       ($value
        (impersonate-set!
         set-syncer-next!_2406
         struct:syncer
         8
         8
         s
         v
         'next))))))
(define make-syncer
  (lambda (evt_0 wraps_0 prev_0)
    (syncer2.1 evt_0 wraps_0 null #f #f null #f prev_0 #f)))
(define none-syncer (syncer2.1 #f null null #f #f null #f #f #f))
(define make-syncing.1
  (|#%name|
   make-syncing
   (lambda (disable-break3_0 syncers5_0)
     (syncing1.1 #f syncers5_0 void disable-break3_0 #f))))
(define sync-atomic-poll-evt?
  (lambda (evt_0)
    (let ((or-part_0 (channel-put-evt*? evt_0)))
      (if or-part_0
        or-part_0
        (let ((or-part_1 (1/channel? evt_0)))
          (if or-part_1
            or-part_1
            (let ((or-part_2 (1/semaphore? evt_0)))
              (if or-part_2
                or-part_2
                (let ((or-part_3 (1/semaphore-peek-evt? evt_0)))
                  (if or-part_3
                    or-part_3
                    (let ((or-part_4 (eq? the-always-evt evt_0)))
                      (if or-part_4
                        or-part_4
                        (eq? the-never-evt evt_0)))))))))))))
(define MAX-POLLS-AFTER-TIMEOUT 10)
(define do-sync.1
  (|#%name|
   do-sync
   (lambda (enable-break?7_0 who9_0 timeout10_0 args11_0)
     (begin
       (if (let ((or-part_0 (not timeout10_0)))
             (if or-part_0
               or-part_0
               (let ((or-part_1
                      (if (real? timeout10_0) (>= timeout10_0 0) #f)))
                 (if or-part_1
                   or-part_1
                   (if (procedure? timeout10_0)
                     (procedure-arity-includes? timeout10_0 0)
                     #f)))))
         (void)
         (raise-argument-error
          who9_0
          "(or/c #f (and/c real? (not/c negative?)) (-> any))"
          timeout10_0))
       (let ((local-break-cell_0
              (if enable-break?7_0 (make-thread-cell #t) #f)))
         (let ((s_0
                (let ((temp43_0
                       (random-rotate (evts->syncers who9_0 args11_0))))
                  (let ((temp44_0
                         (if local-break-cell_0
                           (let ((t_0 (1/current-thread)))
                             (|#%name|
                              temp44
                              (lambda ()
                                (thread-ignore-break-cell!
                                 t_0
                                 local-break-cell_0))))
                           #f)))
                    (let ((temp43_1 temp43_0))
                      (make-syncing.1 temp44_0 temp43_1))))))
           (begin
             (if (let ((or-part_0
                        (if (real? timeout10_0) (zero? timeout10_0) #f)))
                   (if or-part_0 or-part_0 (procedure? timeout10_0)))
               (begin
                 (start-atomic)
                 (call-pre-poll-external-callbacks)
                 (end-atomic))
               (void))
             (let ((go_0
                    (|#%name|
                     go
                     (lambda (thunk-result?40_0)
                       (let ((success-k_0
                              (if local-break-cell_0
                                (|#%name|
                                 success-k
                                 (lambda (thunk_0)
                                   (begin
                                     (set-syncing-disable-break! s_0 #f)
                                     thunk_0)))
                                (if thunk-result?40_0
                                  (|#%name|
                                   success-k
                                   (lambda (thunk_0) thunk_0))
                                  #f))))
                         (dynamic-wind
                          (lambda ()
                            (begin
                              (start-atomic)
                              (thread-push-kill-callback!
                               (lambda () (syncing-abandon! s_0)))
                              (thread-push-suspend+resume-callbacks!
                               (lambda () (syncing-interrupt! s_0))
                               (lambda () (set-syncing-need-retry?! s_0 #t)))
                              (end-atomic)))
                          (lambda ()
                            (begin
                              (if enable-break?7_0 (1/check-for-break) (void))
                              (if (let ((or-part_0
                                         (if (real? timeout10_0)
                                           (zero? timeout10_0)
                                           #f)))
                                    (if or-part_0
                                      or-part_0
                                      (procedure? timeout10_0)))
                                (letrec*
                                 ((poll-loop_0
                                   (|#%name|
                                    poll-loop
                                    (lambda ()
                                      (let ((temp47_0
                                             (lambda (sched-info_0
                                                      polled-all?_0
                                                      no-wrappers?_0)
                                               (if (not polled-all?_0)
                                                 (poll-loop_0)
                                                 (if (procedure? timeout10_0)
                                                   (if thunk-result?40_0
                                                     timeout10_0
                                                     (begin
                                                       (future-barrier-exit)
                                                       (|#%app| timeout10_0)))
                                                   (if thunk-result?40_0
                                                     (lambda () #f)
                                                     #f))))))
                                        (sync-poll.1
                                         #f
                                         #t
                                         temp47_0
                                         #f
                                         #t
                                         unsafe-undefined
                                         unsafe-undefined
                                         success-k_0
                                         s_0))))))
                                 (poll-loop_0))
                                (let ((timeout-at_0
                                       (if timeout10_0
                                         (let ((app_0 (* timeout10_0 1000)))
                                           (+
                                            app_0
                                            (current-inexact-monotonic-milliseconds)))
                                         #f)))
                                  (letrec*
                                   ((loop_0
                                     (|#%name|
                                      loop
                                      (lambda (did-work?_0
                                               polled-all?_0
                                               last-polled-all?_0
                                               late-polls_0)
                                        (if (if polled-all?_0
                                              (if timeout10_0
                                                (<=
                                                 timeout-at_0
                                                 (current-inexact-monotonic-milliseconds))
                                                #f)
                                              #f)
                                          (begin
                                            (start-atomic)
                                            (if (let ((or-part_0
                                                       (syncing-selected s_0)))
                                                  (if or-part_0
                                                    or-part_0
                                                    (if (> late-polls_0 0)
                                                      (let ((or-part_1
                                                             (not
                                                              last-polled-all?_0)))
                                                        (if or-part_1
                                                          or-part_1
                                                          (selected-or-nested-selected?
                                                           s_0)))
                                                      #f)))
                                              (begin
                                                (end-atomic)
                                                (let ((temp53_0
                                                       (lambda (sched-info_0
                                                                now-polled-all?_0
                                                                no-wrappers?_0)
                                                         (loop_0
                                                          #f
                                                          #t
                                                          now-polled-all?_0
                                                          (sub1
                                                           late-polls_0)))))
                                                  (sync-poll.1
                                                   #f
                                                   #f
                                                   temp53_0
                                                   #f
                                                   #t
                                                   unsafe-undefined
                                                   unsafe-undefined
                                                   success-k_0
                                                   s_0)))
                                              (begin
                                                (syncing-done! s_0 none-syncer)
                                                (end-atomic)
                                                (if thunk-result?40_0
                                                  (lambda () #f)
                                                  #f))))
                                          (if (if (all-asynchronous? s_0)
                                                (if (not
                                                     (syncing-selected s_0))
                                                  (not
                                                   (syncing-need-retry? s_0))
                                                  #f)
                                                #f)
                                            (begin
                                              (suspend-syncing-thread
                                               s_0
                                               timeout-at_0)
                                              (set-syncing-wakeup! s_0 void)
                                              (loop_0 #f #t #t late-polls_0))
                                            (let ((temp57_0
                                                   (lambda (sched-info_0
                                                            now-polled-all?_0
                                                            no-wrappers?_0)
                                                     (begin
                                                       (if timeout-at_0
                                                         (schedule-info-add-timeout-at!
                                                          sched-info_0
                                                          timeout-at_0)
                                                         (void))
                                                       (thread-yield
                                                        sched-info_0
                                                        (lambda ()
                                                          (let ((or-part_0
                                                                 (nested-need-retry?
                                                                  s_0)))
                                                            (if or-part_0
                                                              or-part_0
                                                              (selected-or-nested-selected?
                                                               s_0)))))
                                                       (loop_0
                                                        #f
                                                        (if polled-all?_0
                                                          polled-all?_0
                                                          now-polled-all?_0)
                                                        now-polled-all?_0
                                                        late-polls_0)))))
                                              (sync-poll.1
                                               did-work?_0
                                               #t
                                               temp57_0
                                               #f
                                               #f
                                               unsafe-undefined
                                               unsafe-undefined
                                               success-k_0
                                               s_0))))))))
                                   (loop_0 #t #f #f 10))))))
                          (lambda ()
                            (begin
                              (start-atomic)
                              (thread-pop-suspend+resume-callbacks!)
                              (thread-pop-kill-callback!)
                              (syncing-abandon! s_0)
                              (if (if local-break-cell_0
                                    (syncing-disable-break s_0)
                                    #f)
                                (thread-remove-ignored-break-cell!
                                 (current-thread/in-racket)
                                 local-break-cell_0)
                                (void))
                              (end-atomic)))))))))
               (if enable-break?7_0
                 (let ((thunk_0
                        (with-continuation-mark*
                         push-authentic
                         break-enabled-key
                         local-break-cell_0
                         (go_0 #t))))
                   (begin
                     (thread-remove-ignored-break-cell!
                      (1/current-thread)
                      local-break-cell_0)
                     (1/check-for-break)
                     (|#%app| thunk_0)))
                 (let ((temp59_0
                        (lambda (sched-info_0 polled-all?_0 no-wrappers?_0)
                          (begin
                            (future-barrier-exit)
                            (if polled-all?_0
                              (if (if (real? timeout10_0)
                                    (zero? timeout10_0)
                                    #f)
                                #f
                                (if (procedure? timeout10_0)
                                  (|#%app| timeout10_0)
                                  (if no-wrappers?_0
                                    (go_0 #f)
                                    (|#%app| (go_0 #t)))))
                              (|#%app| (go_0 #t)))))))
                   (sync-poll.1
                    #f
                    #t
                    temp59_0
                    #t
                    #t
                    unsafe-undefined
                    unsafe-undefined
                    #f
                    s_0)))))))))))
(define 1/sync
  (|#%name|
   sync
   (case-lambda
    ((evt_0)
     (if (|#%app| evt-impersonator? evt_0)
       (let ((temp65_0 (list evt_0))) (do-sync.1 #f 'sync #f temp65_0))
       (if (1/semaphore? evt_0)
         (begin (1/semaphore-wait evt_0) evt_0)
         (if (1/channel? evt_0)
           (channel-get evt_0)
           (if (channel-put-evt*? evt_0)
             (begin (channel-put-do evt_0) evt_0)
             (let ((temp68_0 (list evt_0)))
               (do-sync.1 #f 'sync #f temp68_0)))))))
    (args_0
     (let ((simpler-args_0 (simplify-evts args_0)))
       (if (if (pair? simpler-args_0) (null? (cdr simpler-args_0)) #f)
         (1/sync (car simpler-args_0))
         (do-sync.1 #f 'sync #f simpler-args_0)))))))
(define 1/sync/timeout
  (|#%name|
   sync/timeout
   (case-lambda
    ((timeout_0 evt_0)
     (if (|#%app| evt-impersonator? evt_0)
       (let ((temp74_0 (list evt_0)))
         (do-sync.1 #f 'sync/timeout timeout_0 temp74_0))
       (if (if (eqv? timeout_0 0)
             (let ((or-part_0 (1/semaphore? evt_0)))
               (if or-part_0 or-part_0 (1/semaphore-peek-evt? evt_0)))
             #f)
         (if (if (1/semaphore? evt_0)
               (unsafe-semaphore-try-wait? evt_0 #t)
               (unsafe-semaphore-try-peek? evt_0))
           evt_0
           #f)
         (if (not timeout_0)
           (if (1/semaphore? evt_0)
             (begin (1/semaphore-wait evt_0) evt_0)
             (if (1/channel? evt_0)
               (channel-get evt_0)
               (if (channel-put-evt*? evt_0)
                 (begin (channel-put-do evt_0) evt_0)
                 (let ((temp77_0 (list evt_0)))
                   (do-sync.1 #f 'sync/timeout #f temp77_0)))))
           (let ((temp80_0 (list evt_0)))
             (do-sync.1 #f 'sync/timeout timeout_0 temp80_0))))))
    ((timeout_0 . args_0)
     (let ((simpler-args_0 (simplify-evts args_0)))
       (if (if (pair? simpler-args_0) (null? (cdr simpler-args_0)) #f)
         (1/sync/timeout timeout_0 (car simpler-args_0))
         (do-sync.1 #f 'sync/timeout timeout_0 simpler-args_0)))))))
(define simplify-evts
  (lambda (args_0)
    (if (null? args_0)
      args_0
      (let ((arg_0 (car args_0)))
        (if (eq? the-never-evt arg_0)
          (simplify-evts (cdr args_0))
          (if (if (choice-evt? arg_0)
                (if (not (|#%app| evt-impersonator? arg_0))
                  (< (length (choice-evt-evts arg_0)) 3)
                  #f)
                #f)
            (simplify-evts
             (let ((app_0 (choice-evt-evts arg_0)))
               (append app_0 (cdr args_0))))
            (cons arg_0 (simplify-evts (cdr args_0)))))))))
(define 1/sync/enable-break
  (|#%name|
   sync/enable-break
   (lambda args_0 (do-sync.1 #t 'sync/enable-break #f args_0))))
(define 1/sync/timeout/enable-break
  (|#%name|
   sync/timeout/enable-break
   (lambda (timeout_0 . args_0)
     (do-sync.1 #t 'sync/timeout/enable-break timeout_0 args_0))))
(define effect_2330 (begin (void (set! sync-on-channel 1/sync)) (void)))
(define evts->syncers
  (let ((evts->syncers_0
         (|#%name|
          evts->syncers
          (lambda (who16_0 evts17_0 wraps13_0 commits14_0 abandons15_0)
            (call-with-values
             (lambda () (cross-commits-and-abandons commits14_0 abandons15_0))
             (lambda (extended-commits_0 guarded-abandons_0)
               (letrec*
                ((loop_0
                  (|#%name|
                   loop
                   (lambda (evts_0 first_0 last_0)
                     (if (null? evts_0)
                       first_0
                       (let ((arg_0 (car evts_0)))
                         (begin
                           (if who16_0
                             (if (1/evt? arg_0)
                               (void)
                               (raise-argument-error who16_0 "evt?" arg_0))
                             (void))
                           (if (if (choice-evt? arg_0)
                                 (not (|#%app| evt-impersonator? arg_0))
                                 #f)
                             (loop_0
                              (let ((app_0 (choice-evt-evts arg_0)))
                                (append app_0 (cdr evts_0)))
                              first_0
                              last_0)
                             (let ((sr_0
                                    (syncer2.1
                                     arg_0
                                     wraps13_0
                                     null
                                     #f
                                     #f
                                     null
                                     #f
                                     last_0
                                     #f)))
                               (begin
                                 (if (if (null? extended-commits_0)
                                       (null? guarded-abandons_0)
                                       #f)
                                   (void)
                                   (begin
                                     (set-syncer-commits!
                                      sr_0
                                      extended-commits_0)
                                     (set-syncer-abandons!
                                      sr_0
                                      guarded-abandons_0)))
                                 (if last_0
                                   (set-syncer-next! last_0 sr_0)
                                   (void))
                                 (loop_0
                                  (cdr evts_0)
                                  (if first_0 first_0 sr_0)
                                  sr_0)))))))))))
                (loop_0 evts17_0 #f #f))))))))
    (case-lambda
     ((who_0 evts_0) (evts->syncers_0 who_0 evts_0 null null null))
     ((who_0 evts_0 wraps_0 commits_0 abandons15_0)
      (evts->syncers_0 who_0 evts_0 wraps_0 commits_0 abandons15_0))
     ((who_0 evts_0 wraps_0 commits14_0)
      (evts->syncers_0 who_0 evts_0 wraps_0 commits14_0 null))
     ((who_0 evts_0 wraps13_0)
      (evts->syncers_0 who_0 evts_0 wraps13_0 null null)))))
(define cross-commits-and-abandons
  (lambda (commits_0 abandons_0)
    (if (if (null? commits_0) (null? abandons_0) #f)
      (values null null)
      (let ((selected?_0 #f))
        (values
         (list
          (lambda ()
            (begin
              (set! selected?_0 #t)
              (let ((lst_0 commits_0))
                (letrec*
                 ((for-loop_0
                   (|#%name|
                    for-loop
                    (lambda (lst_1)
                      (if (pair? lst_1)
                        (let ((commit_0 (unsafe-car lst_1)))
                          (let ((rest_0 (unsafe-cdr lst_1)))
                            (begin (|#%app| commit_0) (for-loop_0 rest_0))))
                        (values))))))
                 (for-loop_0 lst_0)))
              (void)
              (set! commits_0 null))))
         (list
          (lambda ()
            (begin
              (if selected?_0
                (void)
                (begin
                  (let ((lst_0 abandons_0))
                    (letrec*
                     ((for-loop_0
                       (|#%name|
                        for-loop
                        (lambda (lst_1)
                          (if (pair? lst_1)
                            (let ((abandon_0 (unsafe-car lst_1)))
                              (let ((rest_0 (unsafe-cdr lst_1)))
                                (begin
                                  (|#%app| abandon_0)
                                  (for-loop_0 rest_0))))
                            (values))))))
                     (for-loop_0 lst_0)))
                  (void)))
              (set! abandons_0 null)))))))))
(define syncer-remove!
  (lambda (sr_0 s_0)
    (begin
      (if (syncer-prev sr_0)
        (let ((app_0 (syncer-prev sr_0)))
          (set-syncer-next! app_0 (syncer-next sr_0)))
        (set-syncing-syncers! s_0 (syncer-next sr_0)))
      (if (syncer-next sr_0)
        (let ((app_0 (syncer-next sr_0)))
          (set-syncer-prev! app_0 (syncer-prev sr_0)))
        (void)))))
(define syncer-replace!
  (lambda (sr_0 new-syncers_0 s_0)
    (begin
      (let ((prev_0 (syncer-prev sr_0)))
        (begin
          (set-syncer-prev! new-syncers_0 prev_0)
          (if prev_0
            (set-syncer-next! prev_0 new-syncers_0)
            (set-syncing-syncers! s_0 new-syncers_0))))
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (new-syncers_1)
            (let ((cond-val_0 (syncer-next new-syncers_1)))
              (if cond-val_0
                (loop_0 cond-val_0)
                (let ((next_0 (syncer-next sr_0)))
                  (begin
                    (set-syncer-next! new-syncers_1 next_0)
                    (if next_0
                      (set-syncer-prev! next_0 new-syncers_1)
                      (void))))))))))
       (loop_0 new-syncers_0)))))
(define MAX-SYNC-TRIES-ON-ONE-EVT 10)
(define sync-poll.1
  (|#%name|
   sync-poll
   (lambda (did-work?24_0
            done-after-poll?23_0
            fail-k19_0
            fast-only?22_0
            just-poll?21_0
            root18_0
            schedule-info25_0
            success-k20_0
            s34_0)
     (let ((root-s_0 (if (eq? root18_0 unsafe-undefined) s34_0 root18_0)))
       (let ((sched-info_0
              (if (eq? schedule-info25_0 unsafe-undefined)
                (make-schedule-info.1 did-work?24_0)
                schedule-info25_0)))
         (letrec*
          ((loop_0
            (|#%name|
             loop
             (lambda (sr_0 retries_0 polled-all-so-far?_0 no-wrappers?_0)
               (begin
                 (start-atomic)
                 (if (syncing-need-retry? root-s_0)
                   (syncing-retry! root-s_0)
                   (void))
                 (if (syncing-need-retry? s34_0) (syncing-retry! s34_0) (void))
                 (let ((cond-val_0 (syncing-selected s34_0)))
                   (if cond-val_0
                     (make-result
                      cond-val_0
                      (list (syncer-evt cond-val_0))
                      success-k20_0)
                     (if (not sr_0)
                       (begin
                         (if (if just-poll?21_0
                               (if done-after-poll?23_0
                                 (if polled-all-so-far?_0
                                   (not fast-only?22_0)
                                   #f)
                                 #f)
                               #f)
                           (syncing-done! s34_0 none-syncer)
                           (void))
                         (end-atomic/no-barrier-exit)
                         (|#%app|
                          fail-k19_0
                          sched-info_0
                          polled-all-so-far?_0
                          no-wrappers?_0))
                       (if (= retries_0 10)
                         (begin
                           (set-schedule-info-did-work?! sched-info_0 #t)
                           (end-atomic/no-barrier-exit)
                           (loop_0 (syncer-next sr_0) 0 #f #f))
                         (if (nested-sync-evt? (syncer-evt sr_0))
                           (begin
                             (end-atomic/no-barrier-exit)
                             (call-with-values
                              (lambda ()
                                (poll-nested-sync
                                 (syncer-evt sr_0)
                                 root-s_0
                                 just-poll?21_0
                                 fast-only?22_0
                                 sched-info_0))
                              (lambda (same?_0 new-evt_0)
                                (if same?_0
                                  (loop_0
                                   (syncer-next sr_0)
                                   0
                                   polled-all-so-far?_0
                                   no-wrappers?_0)
                                  (begin
                                    (start-atomic)
                                    (begin0
                                      (begin
                                        (if (syncing-selected s34_0)
                                          (void)
                                          (set-syncer-evt! sr_0 new-evt_0))
                                        (void))
                                      (end-atomic/no-barrier-exit))
                                    (if fast-only?22_0
                                      (|#%app| fail-k19_0 sched-info_0 #f #f)
                                      (loop_0
                                       sr_0
                                       (add1 retries_0)
                                       polled-all-so-far?_0
                                       no-wrappers?_0)))))))
                           (let ((t_0 (current-thread/in-racket)))
                             (let ((ctx_0
                                    (poll-ctx3.1
                                     just-poll?21_0
                                     (case-lambda
                                      (()
                                       (begin
                                         (syncing-done! s34_0 sr_0)
                                         (thread-poll-not-done! t_0)))
                                      ((notify_0)
                                       (begin
                                         (syncing-notify! s34_0 sr_0 root-s_0)
                                         (thread-poll-not-done! t_0))))
                                     sched-info_0
                                     #f)))
                               (call-with-values
                                (lambda () (evt-poll (syncer-evt sr_0) ctx_0))
                                (lambda (results_0 new-evt_0)
                                  (if results_0
                                    (begin
                                      (syncing-done! s34_0 sr_0)
                                      (make-result
                                       sr_0
                                       results_0
                                       success-k20_0))
                                    (if (delayed-poll? new-evt_0)
                                      (begin
                                        (if fast-only?22_0
                                          (set-syncer-evt! sr_0 new-evt_0)
                                          (void))
                                        (end-atomic/no-barrier-exit)
                                        (if fast-only?22_0
                                          (|#%app|
                                           fail-k19_0
                                           sched-info_0
                                           #f
                                           #f)
                                          (begin
                                            (if (eq?
                                                 new-evt_0
                                                 (syncer-evt sr_0))
                                              (set-schedule-info-did-work?!
                                               sched-info_0
                                               #t)
                                              (void))
                                            (let ((new-evt_1
                                                   (|#%app|
                                                    (delayed-poll-resume
                                                     new-evt_0))))
                                              (begin
                                                (start-atomic)
                                                (begin0
                                                  (begin
                                                    (if (syncing-selected
                                                         s34_0)
                                                      (void)
                                                      (set-syncer-evt!
                                                       sr_0
                                                       new-evt_1))
                                                    (void))
                                                  (end-atomic/no-barrier-exit))
                                                (loop_0
                                                 sr_0
                                                 (add1 retries_0)
                                                 polled-all-so-far?_0
                                                 #f))))))
                                      (if (if (impersonator? new-evt_0)
                                            (|#%app|
                                             evt-impersonator?
                                             new-evt_0)
                                            #f)
                                        (begin
                                          (set-syncer-evt! sr_0 new-evt_0)
                                          (end-atomic/no-barrier-exit)
                                          (loop_0
                                           sr_0
                                           (add1 retries_0)
                                           polled-all-so-far?_0
                                           no-wrappers?_0))
                                        (if (choice-evt? new-evt_0)
                                          (begin
                                            (if (let ((or-part_0
                                                       (syncer-interrupt
                                                        sr_0)))
                                                  (if or-part_0
                                                    or-part_0
                                                    (syncer-retry sr_0)))
                                              (begin
                                                (end-atomic)
                                                (|#%app|
                                                 host:internal-error
                                                 "choice event discovered after interrupt/retry callback"))
                                              (void))
                                            (let ((new-syncers_0
                                                   (random-rotate
                                                    (let ((app_0
                                                           (choice-evt-evts
                                                            new-evt_0)))
                                                      (let ((app_1
                                                             (syncer-wraps
                                                              sr_0)))
                                                        (let ((app_2
                                                               (syncer-commits
                                                                sr_0)))
                                                          (evts->syncers
                                                           #f
                                                           app_0
                                                           app_1
                                                           app_2
                                                           (syncer-abandons
                                                            sr_0))))))))
                                              (if (not new-syncers_0)
                                                (begin
                                                  (set-syncer-evt!
                                                   sr_0
                                                   the-never-evt)
                                                  (end-atomic/no-barrier-exit)
                                                  (loop_0
                                                   sr_0
                                                   (add1 retries_0)
                                                   polled-all-so-far?_0
                                                   no-wrappers?_0))
                                                (begin
                                                  (syncer-replace!
                                                   sr_0
                                                   new-syncers_0
                                                   s34_0)
                                                  (end-atomic/no-barrier-exit)
                                                  (loop_0
                                                   new-syncers_0
                                                   (add1 retries_0)
                                                   polled-all-so-far?_0
                                                   no-wrappers?_0)))))
                                          (if (wrap-evt? new-evt_0)
                                            (begin
                                              (set-syncer-wraps!
                                               sr_0
                                               (let ((app_0
                                                      (wrap-evt-wrap
                                                       new-evt_0)))
                                                 (cons
                                                  app_0
                                                  (let ((l_0
                                                         (syncer-wraps sr_0)))
                                                    (if (if (null? l_0)
                                                          (not
                                                           (handle-evt?$1
                                                            new-evt_0))
                                                          #f)
                                                      (list values)
                                                      l_0)))))
                                              (let ((inner-new-evt_0
                                                     (wrap-evt-evt new-evt_0)))
                                                (begin
                                                  (set-syncer-evt!
                                                   sr_0
                                                   inner-new-evt_0)
                                                  (if (eq?
                                                       inner-new-evt_0
                                                       the-always-evt)
                                                    (begin
                                                      (syncing-done!
                                                       s34_0
                                                       sr_0)
                                                      (make-result
                                                       sr_0
                                                       (list the-always-evt)
                                                       success-k20_0))
                                                    (begin
                                                      (end-atomic/no-barrier-exit)
                                                      (loop_0
                                                       sr_0
                                                       (add1 retries_0)
                                                       polled-all-so-far?_0
                                                       #f))))))
                                            (if (control-state-evt? new-evt_0)
                                              (let ((wrap-proc_0
                                                     (control-state-evt-wrap-proc
                                                      new-evt_0)))
                                                (let ((interrupt-proc_0
                                                       (control-state-evt-interrupt-proc
                                                        new-evt_0)))
                                                  (let ((abandon-proc_0
                                                         (control-state-evt-abandon-proc
                                                          new-evt_0)))
                                                    (let ((retry-proc_0
                                                           (control-state-evt-retry-proc
                                                            new-evt_0)))
                                                      (begin
                                                        (if (eq?
                                                             wrap-proc_0
                                                             values)
                                                          (void)
                                                          (set-syncer-wraps!
                                                           sr_0
                                                           (cons
                                                            wrap-proc_0
                                                            (syncer-wraps
                                                             sr_0))))
                                                        (if (eq?
                                                             interrupt-proc_0
                                                             void)
                                                          (void)
                                                          (if (eq?
                                                               interrupt-proc_0
                                                               'reset)
                                                            (set-syncer-interrupt!
                                                             sr_0
                                                             #f)
                                                            (begin
                                                              (if (syncer-interrupt
                                                                   sr_0)
                                                                (|#%app|
                                                                 host:internal-error
                                                                 "syncer already has an interrupt callback")
                                                                (void))
                                                              (set-syncer-interrupt!
                                                               sr_0
                                                               interrupt-proc_0))))
                                                        (if (eq?
                                                             abandon-proc_0
                                                             void)
                                                          (void)
                                                          (set-syncer-abandons!
                                                           sr_0
                                                           (cons
                                                            abandon-proc_0
                                                            (syncer-abandons
                                                             sr_0))))
                                                        (if (eq?
                                                             retry-proc_0
                                                             void)
                                                          (void)
                                                          (if (eq?
                                                               retry-proc_0
                                                               'reset)
                                                            (set-syncer-retry!
                                                             sr_0
                                                             #f)
                                                            (begin
                                                              (if (syncer-retry
                                                                   sr_0)
                                                                (|#%app|
                                                                 host:internal-error
                                                                 "syncer already has an retry callback")
                                                                (void))
                                                              (set-syncer-retry!
                                                               sr_0
                                                               retry-proc_0))))
                                                        (set-syncer-evt!
                                                         sr_0
                                                         (control-state-evt-evt
                                                          new-evt_0))
                                                        (end-atomic/no-barrier-exit)
                                                        (if (if fast-only?22_0
                                                              (not
                                                               (if (eq?
                                                                    interrupt-proc_0
                                                                    void)
                                                                 (if (eq?
                                                                      abandon-proc_0
                                                                      void)
                                                                   (eq?
                                                                    retry-proc_0
                                                                    void)
                                                                   #f)
                                                                 #f))
                                                              #f)
                                                          (|#%app|
                                                           fail-k19_0
                                                           sched-info_0
                                                           #f
                                                           #f)
                                                          (loop_0
                                                           sr_0
                                                           (add1 retries_0)
                                                           polled-all-so-far?_0
                                                           no-wrappers?_0)))))))
                                              (if (poll-guard-evt? new-evt_0)
                                                (begin
                                                  (end-atomic/no-barrier-exit)
                                                  (if fast-only?22_0
                                                    (|#%app|
                                                     fail-k19_0
                                                     sched-info_0
                                                     #f
                                                     #f)
                                                    (let ((generated_0
                                                           (call-with-continuation-barrier
                                                            (lambda ()
                                                              (|#%app|
                                                               (poll-guard-evt-proc
                                                                new-evt_0)
                                                               just-poll?21_0)))))
                                                      (begin
                                                        (set-schedule-info-did-work?!
                                                         sched-info_0
                                                         #t)
                                                        (set-syncer-evt!
                                                         sr_0
                                                         (if (1/evt?
                                                              generated_0)
                                                           generated_0
                                                           (wrap-evt7.1
                                                            the-always-evt
                                                            (lambda (a_0)
                                                              new-evt_0))))
                                                        (loop_0
                                                         sr_0
                                                         (add1 retries_0)
                                                         polled-all-so-far?_0
                                                         #f)))))
                                                (if (if (never-evt? new-evt_0)
                                                      (if (not
                                                           (syncer-interrupt
                                                            sr_0))
                                                        (if (null?
                                                             (syncer-commits
                                                              sr_0))
                                                          (null?
                                                           (syncer-abandons
                                                            sr_0))
                                                          #f)
                                                        #f)
                                                      #f)
                                                  (begin
                                                    (syncer-remove! sr_0 s34_0)
                                                    (end-atomic/no-barrier-exit)
                                                    (loop_0
                                                     (syncer-next sr_0)
                                                     0
                                                     polled-all-so-far?_0
                                                     no-wrappers?_0))
                                                  (if (if (eq?
                                                           new-evt_0
                                                           (syncer-evt sr_0))
                                                        (not
                                                         (poll-ctx-incomplete?
                                                          ctx_0))
                                                        #f)
                                                    (begin
                                                      (end-atomic/no-barrier-exit)
                                                      (loop_0
                                                       (syncer-next sr_0)
                                                       0
                                                       polled-all-so-far?_0
                                                       no-wrappers?_0))
                                                    (begin
                                                      (set-syncer-evt!
                                                       sr_0
                                                       new-evt_0)
                                                      (end-atomic/no-barrier-exit)
                                                      (loop_0
                                                       sr_0
                                                       (add1 retries_0)
                                                       polled-all-so-far?_0
                                                       no-wrappers?_0)))))))))))))))))))))))))
          (loop_0 (syncing-syncers s34_0) 0 #t #t)))))))
(define make-result
  (lambda (sr_0 results_0 success-k_0)
    (let ((wraps_0 (syncer-wraps sr_0)))
      (begin
        (end-atomic)
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda (wraps_1 results_1)
              (if (null? wraps_1)
                (if success-k_0
                  (|#%app| success-k_0 (lambda () (apply values results_1)))
                  (apply values results_1))
                (if (null? (cdr wraps_1))
                  (let ((proc_0 (car wraps_1)))
                    (if success-k_0
                      (|#%app|
                       success-k_0
                       (lambda () (apply proc_0 results_1)))
                      (apply proc_0 results_1)))
                  (let ((app_0 (cdr wraps_1)))
                    (loop_0
                     app_0
                     (call-with-values
                      (lambda () (apply (car wraps_1) results_1))
                      list)))))))))
         (loop_0 wraps_0 results_0))))))
(define syncing-done!
  (lambda (s_0 selected-sr_0)
    (begin
      (set-syncing-selected! s_0 selected-sr_0)
      (let ((lst_0 (syncer-commits selected-sr_0)))
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_1)
              (if (pair? lst_1)
                (let ((callback_0 (unsafe-car lst_1)))
                  (let ((rest_0 (unsafe-cdr lst_1)))
                    (begin (|#%app| callback_0) (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 lst_0)))
      (void)
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (sr_0)
            (if sr_0
              (begin
                (if (eq? sr_0 selected-sr_0)
                  (void)
                  (begin
                    (if (syncer-interrupted? sr_0)
                      (void)
                      (let ((interrupt_0 (syncer-interrupt sr_0)))
                        (if interrupt_0 (|#%app| interrupt_0) (void))))
                    (let ((lst_0 (syncer-abandons sr_0)))
                      (letrec*
                       ((for-loop_0
                         (|#%name|
                          for-loop
                          (lambda (lst_1)
                            (if (pair? lst_1)
                              (let ((abandon_0 (unsafe-car lst_1)))
                                (let ((rest_0 (unsafe-cdr lst_1)))
                                  (begin
                                    (|#%app| abandon_0)
                                    (for-loop_0 rest_0))))
                              (values))))))
                       (for-loop_0 lst_0)))
                    (void)))
                (set-syncer-interrupt! sr_0 #f)
                (loop_0 (syncer-next sr_0)))
              (void))))))
       (loop_0 (syncing-syncers s_0)))
      (if (if (syncing-disable-break s_0)
            (not (eq? selected-sr_0 none-syncer))
            #f)
        (|#%app| (syncing-disable-break s_0))
        (void))
      (|#%app| (syncing-wakeup s_0)))))
(define syncing-abandon!
  (lambda (s_0)
    (if (syncing-selected s_0) (void) (syncing-done! s_0 none-syncer))))
(define syncing-interrupt!
  (lambda (s_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (sr_0)
          (if sr_0
            (begin
              (if (syncer-interrupted? sr_0)
                (void)
                (begin
                  (set-syncer-interrupted?! sr_0 #t)
                  (let ((interrupt_0 (syncer-interrupt sr_0)))
                    (if interrupt_0 (|#%app| interrupt_0) (void)))))
              (loop_0 (syncer-next sr_0)))
            (void))))))
     (loop_0 (syncing-syncers s_0)))))
(define syncing-retry!
  (lambda (s_0)
    (begin
      (set-syncing-need-retry?! s_0 #f)
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda (sr_0)
            (if (if sr_0 (not (syncing-selected s_0)) #f)
              (begin
                (if (syncer-interrupted? sr_0)
                  (begin
                    (set-syncer-interrupted?! sr_0 #f)
                    (let ((retry_0 (syncer-retry sr_0)))
                      (if retry_0
                        (call-with-values
                         (lambda () (|#%app| retry_0))
                         (lambda (result_0 ready?_0)
                           (if ready?_0
                             (begin
                               (set-syncer-wraps!
                                sr_0
                                (cons
                                 (lambda args_0 result_0)
                                 (syncer-wraps sr_0)))
                               (syncing-done! s_0 sr_0))
                             (void))))
                        (void))))
                  (void))
                (loop_0 (syncer-next sr_0)))
              (void))))))
       (loop_0 (syncing-syncers s_0))))))
(define syncing-queue-retry! (lambda (s_0) (set-syncing-need-retry?! s_0 #t)))
(define syncing-notify!
  (lambda (s_0 sr_0 root-s_0)
    (if (eq? void (syncing-wakeup root-s_0))
      (begin
        (set-syncer-interrupted?! sr_0 #t)
        (set-syncing-need-retry?! s_0 #t))
      (syncing-done! s_0 sr_0))))
(define all-asynchronous?
  (lambda (s_0)
    (begin
      (start-atomic)
      (begin0
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda (sr_0)
              (if (not sr_0)
                #t
                (let ((e_0 (syncer-evt sr_0)))
                  (if (let ((or-part_0 (async-evt? e_0)))
                        (if or-part_0
                          or-part_0
                          (let ((or-part_1 (never-evt? e_0)))
                            (if or-part_1
                              or-part_1
                              (if (nested-sync-evt? e_0)
                                (let ((s_1 (nested-sync-evt-s e_0)))
                                  (if (not (syncing-selected s_1))
                                    (if (not (syncing-need-retry? s_1))
                                      (all-asynchronous? s_1)
                                      #f)
                                    #f))
                                #f)))))
                    (if (not (|#%app| evt-impersonator? e_0))
                      (loop_0 (syncer-next sr_0))
                      #f)
                    #f)))))))
         (loop_0 (syncing-syncers s_0)))
        (end-atomic/no-barrier-exit)))))
(define selected-or-nested-selected?
  (lambda (s_0)
    (let ((or-part_0 (syncing-selected s_0)))
      (if or-part_0
        or-part_0
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda (sr_0)
              (if sr_0
                (let ((or-part_1
                       (let ((e_0 (syncer-evt sr_0)))
                         (if (nested-sync-evt? e_0)
                           (selected-or-nested-selected?
                            (nested-sync-evt-s e_0))
                           #f))))
                  (if or-part_1 or-part_1 (loop_0 (syncer-next sr_0))))
                #f)))))
         (loop_0 (syncing-syncers s_0)))))))
(define nested-need-retry?
  (lambda (s_0)
    (let ((or-part_0 (syncing-need-retry? s_0)))
      (if or-part_0
        or-part_0
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda (sr_0)
              (if sr_0
                (let ((or-part_1
                       (let ((e_0 (syncer-evt sr_0)))
                         (if (nested-sync-evt? e_0)
                           (nested-need-retry? (nested-sync-evt-s e_0))
                           #f))))
                  (if or-part_1 or-part_1 (loop_0 (syncer-next sr_0))))
                #f)))))
         (loop_0 (syncing-syncers s_0)))))))
(define nested-syncings
  (lambda (s_0 orig-s_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (sr_0)
          (if (not sr_0)
            null
            (let ((e_0 (syncer-evt sr_0)))
              (if (nested-sync-evt? e_0)
                (let ((s_1 (nested-sync-evt-s e_0)))
                  (begin
                    (set-syncing-wakeup!
                     s_1
                     (lambda () (|#%app| (syncing-wakeup orig-s_0))))
                    (let ((app_0 (nested-syncings s_1 orig-s_0)))
                      (append app_0 (cons s_1 (loop_0 (syncer-next sr_0)))))))
                (loop_0 (syncer-next sr_0)))))))))
     (loop_0 (syncing-syncers s_0)))))
(define suspend-syncing-thread
  (lambda (s_0 timeout-at_0)
    (|#%app|
     (begin
       (start-atomic)
       (begin0
         (letrec*
          ((retry_0
            (|#%name|
             retry
             (lambda ()
               (let ((nss_0 (nested-syncings s_0 s_0)))
                 (if (let ((or-part_0 (syncing-selected s_0)))
                       (if or-part_0
                         or-part_0
                         (let ((or-part_1 (syncing-need-retry? s_0)))
                           (if or-part_1
                             or-part_1
                             (letrec*
                              ((for-loop_0
                                (|#%name|
                                 for-loop
                                 (lambda (result_0 lst_0)
                                   (if (pair? lst_0)
                                     (let ((ns_0 (unsafe-car lst_0)))
                                       (let ((rest_0 (unsafe-cdr lst_0)))
                                         (let ((result_1
                                                (let ((result_1
                                                       (let ((or-part_2
                                                              (syncing-selected
                                                               ns_0)))
                                                         (if or-part_2
                                                           or-part_2
                                                           (syncing-need-retry?
                                                            ns_0)))))
                                                  (values result_1))))
                                           (if (if (not
                                                    (let ((x_0 (list ns_0)))
                                                      result_1))
                                                 #t
                                                 #f)
                                             (for-loop_0 result_1 rest_0)
                                             result_1))))
                                     result_0)))))
                              (for-loop_0 #f nss_0))))))
                   future-barrier-exit
                   (let ((t_0 (current-thread/in-racket)))
                     (begin
                       (set-syncing-wakeup!
                        s_0
                        (lambda ()
                          (begin
                            (set-syncing-wakeup! s_0 void)
                            (if (if (thread-descheduled? t_0)
                                  (not (is-thread-dead? t_0))
                                  #f)
                              (thread-reschedule! t_0)
                              (void)))))
                       (let ((temp95_0
                              (lambda ()
                                (begin
                                  (set-syncing-wakeup! s_0 void)
                                  (if (syncing-selected s_0)
                                    (void)
                                    (syncing-interrupt! s_0))
                                  (lambda ()
                                    (|#%app|
                                     (begin
                                       (start-atomic)
                                       (begin0
                                         (begin
                                           (if (syncing-selected s_0)
                                             (void)
                                             (syncing-retry! s_0))
                                           (retry_0))
                                         (end-atomic/no-barrier-exit)))))))))
                         (thread-deschedule!.1
                          void
                          t_0
                          timeout-at_0
                          temp95_0))))))))))
          (retry_0))
         (end-atomic/no-barrier-exit))))))
(define finish_2891
  (make-struct-type-install-properties
   '(evt)
   1
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (self_0 poll-ctx_0) (|#%app| (replacing-evt-guard self_0))))))
   (current-inspector)
   #f
   '(0)
   #f
   'replacing-evt))
(define struct:replacing-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'evt
   #f
   (|#%nongenerative-uid| evt)
   #f
   #f
   '(1 . 0)
   'make-struct-type
   (finish_2891 'proc)
   (finish_2891 'arity)
   #f
   |#%system-inspector|))
(define effect_2704 (finish_2891 struct:replacing-evt))
(define replacing-evt36.1
  (|#%name|
   replacing-evt
   (record-constructor
    (make-record-constructor-descriptor struct:replacing-evt #f #f))))
(define replacing-evt?_2294
  (|#%name| evt? (record-predicate struct:replacing-evt)))
(define replacing-evt?
  (|#%name|
   evt?
   (lambda (v)
     (if (replacing-evt?_2294 v)
       #t
       ($value
        (if (impersonator? v)
          (replacing-evt?_2294 (impersonator-val v))
          #f))))))
(define replacing-evt-guard_2603
  (|#%name| evt-guard (record-accessor struct:replacing-evt 0)))
(define replacing-evt-guard
  (|#%name|
   evt-guard
   (lambda (s)
     (if (replacing-evt?_2294 s)
       (replacing-evt-guard_2603 s)
       ($value
        (impersonate-ref
         replacing-evt-guard_2603
         struct:replacing-evt
         0
         s
         'guard))))))
(define finish_2391
  (make-struct-type-install-properties
   '(evt)
   3
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1 (lambda (self_0 poll-ctx_0) (values #f self_0)))))
   (current-inspector)
   #f
   '(0 1 2)
   #f
   'nested-sync-evt))
(define struct:nested-sync-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'evt
   #f
   (|#%nongenerative-uid| evt)
   #f
   #f
   '(3 . 0)
   'make-struct-type
   (finish_2391 'proc)
   (finish_2391 'arity)
   #f
   |#%system-inspector|))
(define effect_2461 (finish_2391 struct:nested-sync-evt))
(define nested-sync-evt37.1
  (|#%name|
   nested-sync-evt
   (record-constructor
    (make-record-constructor-descriptor struct:nested-sync-evt #f #f))))
(define nested-sync-evt?_2757
  (|#%name| evt? (record-predicate struct:nested-sync-evt)))
(define nested-sync-evt?
  (|#%name|
   evt?
   (lambda (v)
     (if (nested-sync-evt?_2757 v)
       #t
       ($value
        (if (impersonator? v)
          (nested-sync-evt?_2757 (impersonator-val v))
          #f))))))
(define nested-sync-evt-s_2315
  (|#%name| evt-s (record-accessor struct:nested-sync-evt 0)))
(define nested-sync-evt-s
  (|#%name|
   evt-s
   (lambda (s)
     (if (nested-sync-evt?_2757 s)
       (nested-sync-evt-s_2315 s)
       ($value
        (impersonate-ref
         nested-sync-evt-s_2315
         struct:nested-sync-evt
         0
         s
         's))))))
(define nested-sync-evt-next_2802
  (|#%name| evt-next (record-accessor struct:nested-sync-evt 1)))
(define nested-sync-evt-next
  (|#%name|
   evt-next
   (lambda (s)
     (if (nested-sync-evt?_2757 s)
       (nested-sync-evt-next_2802 s)
       ($value
        (impersonate-ref
         nested-sync-evt-next_2802
         struct:nested-sync-evt
         1
         s
         'next))))))
(define nested-sync-evt-orig-evt_2620
  (|#%name| evt-orig-evt (record-accessor struct:nested-sync-evt 2)))
(define nested-sync-evt-orig-evt
  (|#%name|
   evt-orig-evt
   (lambda (s)
     (if (nested-sync-evt?_2757 s)
       (nested-sync-evt-orig-evt_2620 s)
       ($value
        (impersonate-ref
         nested-sync-evt-orig-evt_2620
         struct:nested-sync-evt
         2
         s
         'orig-evt))))))
(define 1/replace-evt
  (|#%name|
   replace-evt
   (lambda (evt_0 next_0)
     (begin
       (if (1/evt? evt_0)
         (void)
         (raise-argument-error 'replace-evt "evt?" evt_0))
       (begin
         (if (procedure? next_0)
           (void)
           (raise-argument-error 'replace-evt "procedure?" next_0))
         (let ((orig-evt_0 #f))
           (begin
             (set! orig-evt_0
               (replacing-evt36.1
                (lambda ()
                  (let ((s_0
                         (let ((temp99_0
                                (evts->syncers 'replace-evt (list evt_0))))
                           (make-syncing.1 #f temp99_0))))
                    (values
                     #f
                     (control-state-evt9.1
                      (nested-sync-evt37.1 s_0 next_0 orig-evt_0)
                      values
                      (lambda () (syncing-interrupt! s_0))
                      (lambda () (syncing-abandon! s_0))
                      (lambda ()
                        (begin (syncing-retry! s_0) (values #f #f)))))))))
             orig-evt_0)))))))
(define poll-nested-sync
  (lambda (ns_0 root-s_0 just-poll?_0 fast-only?_0 sched-info_0)
    (let ((temp100_0 (nested-sync-evt-s ns_0)))
      (let ((temp102_0
             (lambda (sched-info_1 polled-all?_0 no-wrappers?_0)
               (values polled-all?_0 ns_0))))
        (let ((temp103_0
               (lambda (thunk_0)
                 (let ((next_0 (nested-sync-evt-next ns_0)))
                   (let ((orig-evt_0 (nested-sync-evt-orig-evt ns_0)))
                     (values
                      #f
                      (control-state-evt9.1
                       (poll-guard-evt10.1
                        (lambda (poll?_0)
                          (let ((r_0 (|#%call-with-values| thunk_0 next_0)))
                            (if (1/evt? r_0)
                              r_0
                              (wrap-evt7.1
                               the-always-evt
                               (lambda (v_0) orig-evt_0))))))
                       values
                       'reset
                       void
                       'reset)))))))
          (let ((temp102_1 temp102_0) (temp100_1 temp100_0))
            (sync-poll.1
             #f
             #f
             temp102_1
             fast-only?_0
             just-poll?_0
             root-s_0
             sched-info_0
             temp103_0
             temp100_1)))))))
(define 1/current-evt-pseudo-random-generator
  (make-parameter
   (make-pseudo-random-generator)
   (lambda (v_0)
     (begin
       (if (pseudo-random-generator? v_0)
         (void)
         (raise-argument-error
          'current-evt-pseudo-random-generator
          "pseudo-random-generator?"
          v_0))
       v_0))
   'current-evt-pseudo-random-generator))
(define init-sync-place!
  (lambda ()
    (1/current-evt-pseudo-random-generator (make-pseudo-random-generator))))
(define random-rotate
  (lambda (first-sr_0)
    (let ((n_0
           (letrec*
            ((loop_0
              (|#%name|
               loop
               (lambda (sr_0 n_0)
                 (if (not sr_0)
                   n_0
                   (let ((app_0 (syncer-next sr_0)))
                     (loop_0 app_0 (add1 n_0))))))))
            (loop_0 first-sr_0 0))))
      (if (<= n_0 1)
        first-sr_0
        (let ((m_0 (-random n_0 (1/current-evt-pseudo-random-generator))))
          (if (zero? m_0)
            first-sr_0
            (letrec*
             ((loop_0
               (|#%name|
                loop
                (lambda (sr_0 m_1)
                  (if (zero? m_1)
                    (let ((new-first-sr_0 (syncer-next sr_0)))
                      (begin
                        (set-syncer-next! sr_0 #f)
                        (set-syncer-prev! new-first-sr_0 #f)
                        (letrec*
                         ((loop_1
                           (|#%name|
                            loop
                            (lambda (next-sr_0)
                              (let ((next-next-sr_0 (syncer-next next-sr_0)))
                                (if (not next-next-sr_0)
                                  (begin
                                    (set-syncer-next! next-sr_0 first-sr_0)
                                    (set-syncer-prev! first-sr_0 next-sr_0)
                                    new-first-sr_0)
                                  (loop_1 next-next-sr_0)))))))
                         (loop_1 new-first-sr_0))))
                    (let ((app_0 (syncer-next sr_0)))
                      (loop_0 app_0 (sub1 m_1))))))))
             (loop_0 first-sr_0 (sub1 m_0)))))))))
(define cell.1$6 (unsafe-make-place-local (1/make-semaphore)))
(define cell.2$3
  (unsafe-make-place-local
   (wrap-evt7.1 (unsafe-place-local-ref cell.1$6) void)))
(define finish_2856
  (make-struct-type-install-properties
   '(system-idle-evt)
   0
   0
   #f
   (list (cons 1/prop:evt (lambda (i_0) (unsafe-place-local-ref cell.2$3))))
   (current-inspector)
   #f
   '()
   #f
   'system-idle-evt))
(define struct:system-idle-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'system-idle-evt
   #f
   (|#%nongenerative-uid| system-idle-evt)
   #f
   #f
   '(0 . 0)
   'make-struct-type
   (finish_2856 'proc)
   (finish_2856 'arity)
   #f
   |#%system-inspector|))
(define effect_2195 (finish_2856 struct:system-idle-evt))
(define system-idle-evt1.1
  (|#%name|
   system-idle-evt
   (record-constructor
    (make-record-constructor-descriptor struct:system-idle-evt #f #f))))
(define system-idle-evt?_2250
  (|#%name| system-idle-evt? (record-predicate struct:system-idle-evt)))
(define system-idle-evt?
  (|#%name|
   system-idle-evt?
   (lambda (v)
     (if (system-idle-evt?_2250 v)
       #t
       ($value
        (if (impersonator? v)
          (system-idle-evt?_2250 (impersonator-val v))
          #f))))))
(define the-idle-evt (system-idle-evt1.1))
(define get-system-idle-evt
  (|#%name| system-idle-evt (lambda () the-idle-evt)))
(define any-idle-waiters?
  (lambda ()
    (let ((s_0 (unsafe-place-local-ref cell.1$6)))
      (not (not (queue-start s_0))))))
(define post-idle
  (lambda ()
    (if (let ((s_0 (unsafe-place-local-ref cell.1$6)))
          (not (not (queue-start s_0))))
      (begin (semaphore-post/atomic (unsafe-place-local-ref cell.1$6)) #t)
      #f)))
(define init-system-idle-evt!
  (lambda ()
    (begin
      (unsafe-place-local-set! cell.1$6 (1/make-semaphore))
      (unsafe-place-local-set!
       cell.2$3
       (wrap-evt7.1 (unsafe-place-local-ref cell.1$6) void)))))
(define TICKS 100000)
(define set-schedule-quantum! (lambda (n_0) (set! TICKS n_0)))
(define finish_2351
  (make-struct-type-install-properties
   '(future)
   14
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 1 2)
   #f
   'future*))
(define struct:future*
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'future
   #f
   (|#%nongenerative-uid| future)
   #f
   #f
   '(14 . 16376)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2258 (finish_2351 struct:future*))
(define future*1.1
  (|#%name|
   future*
   (record-constructor
    (make-record-constructor-descriptor struct:future* #f #f))))
(define future*? (|#%name| future? (record-predicate struct:future*)))
(define future*-id (|#%name| future-id (record-accessor struct:future* 0)))
(define future*-lock (|#%name| future-lock (record-accessor struct:future* 1)))
(define future*-custodian
  (|#%name| future-custodian (record-accessor struct:future* 2)))
(define future*-parallel
  (|#%name| future-parallel (record-accessor struct:future* 3)))
(define future*-kind (|#%name| future-kind (record-accessor struct:future* 4)))
(define future*-thunk
  (|#%name| future-thunk (record-accessor struct:future* 5)))
(define future*-prev (|#%name| future-prev (record-accessor struct:future* 6)))
(define future*-next (|#%name| future-next (record-accessor struct:future* 7)))
(define future*-results
  (|#%name| future-results (record-accessor struct:future* 8)))
(define future*-state
  (|#%name| future-state (record-accessor struct:future* 9)))
(define future*-dependents
  (|#%name| future-dependents (record-accessor struct:future* 10)))
(define future*-suspend-pthread-id
  (|#%name| future-suspend-pthread-id (record-accessor struct:future* 11)))
(define future*-suspend-timestamp
  (|#%name| future-suspend-timestamp (record-accessor struct:future* 12)))
(define future*-worker
  (|#%name| future-worker (record-accessor struct:future* 13)))
(define set-future*-parallel!
  (|#%name| set-future-parallel! (record-mutator struct:future* 3)))
(define set-future*-kind!
  (|#%name| set-future-kind! (record-mutator struct:future* 4)))
(define set-future*-thunk!
  (|#%name| set-future-thunk! (record-mutator struct:future* 5)))
(define set-future*-prev!
  (|#%name| set-future-prev! (record-mutator struct:future* 6)))
(define set-future*-next!
  (|#%name| set-future-next! (record-mutator struct:future* 7)))
(define set-future*-results!
  (|#%name| set-future-results! (record-mutator struct:future* 8)))
(define set-future*-state!
  (|#%name| set-future-state! (record-mutator struct:future* 9)))
(define set-future*-dependents!
  (|#%name| set-future-dependents! (record-mutator struct:future* 10)))
(define set-future*-suspend-pthread-id!
  (|#%name| set-future-suspend-pthread-id! (record-mutator struct:future* 11)))
(define set-future*-suspend-timestamp!
  (|#%name| set-future-suspend-timestamp! (record-mutator struct:future* 12)))
(define set-future*-worker!
  (|#%name| set-future-worker! (record-mutator struct:future* 13)))
(define finish_2033
  (make-struct-type-install-properties
   '(parallel-thread-pool)
   4
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0)
   #f
   'parallel-thread-pool))
(define struct:parallel-thread-pool
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'parallel-thread-pool
   #f
   (|#%nongenerative-uid| parallel-thread-pool)
   #f
   #f
   '(4 . 14)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2753 (finish_2033 struct:parallel-thread-pool))
(define parallel-thread-pool2.1
  (|#%name|
   parallel-thread-pool
   (record-constructor
    (make-record-constructor-descriptor struct:parallel-thread-pool #f #f))))
(define 1/parallel-thread-pool?
  (|#%name|
   parallel-thread-pool?
   (record-predicate struct:parallel-thread-pool)))
(define parallel-thread-pool-scheduler
  (|#%name|
   parallel-thread-pool-scheduler
   (record-accessor struct:parallel-thread-pool 0)))
(define parallel-thread-pool-capacity
  (|#%name|
   parallel-thread-pool-capacity
   (record-accessor struct:parallel-thread-pool 1)))
(define parallel-thread-pool-swimmers
  (|#%name|
   parallel-thread-pool-swimmers
   (record-accessor struct:parallel-thread-pool 2)))
(define parallel-thread-pool-custodian-reference
  (|#%name|
   parallel-thread-pool-custodian-reference
   (record-accessor struct:parallel-thread-pool 3)))
(define set-parallel-thread-pool-capacity!
  (|#%name|
   set-parallel-thread-pool-capacity!
   (record-mutator struct:parallel-thread-pool 1)))
(define set-parallel-thread-pool-swimmers!
  (|#%name|
   set-parallel-thread-pool-swimmers!
   (record-mutator struct:parallel-thread-pool 2)))
(define set-parallel-thread-pool-custodian-reference!
  (|#%name|
   set-parallel-thread-pool-custodian-reference!
   (record-mutator struct:parallel-thread-pool 3)))
(define finish_3025
  (make-struct-type-install-properties
   '(parallel*)
   4
   0
   #f
   null
   (current-inspector)
   #f
   '(0 1 3)
   #f
   'parallel*))
(define struct:parallel*
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'parallel*
   #f
   (|#%nongenerative-uid| parallel*)
   #f
   #f
   '(4 . 4)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2913 (finish_3025 struct:parallel*))
(define parallel*3.1
  (|#%name|
   parallel*
   (record-constructor
    (make-record-constructor-descriptor struct:parallel* #f #f))))
(define parallel*?_2681
  (|#%name| parallel*? (record-predicate struct:parallel*)))
(define parallel*?
  (|#%name|
   parallel*?
   (lambda (v)
     (if (parallel*?_2681 v)
       #t
       ($value
        (if (impersonator? v) (parallel*?_2681 (impersonator-val v)) #f))))))
(define parallel*-pool_2302
  (|#%name| parallel*-pool (record-accessor struct:parallel* 0)))
(define parallel*-pool
  (|#%name|
   parallel*-pool
   (lambda (s)
     (if (parallel*?_2681 s)
       (parallel*-pool_2302 s)
       ($value
        (impersonate-ref parallel*-pool_2302 struct:parallel* 0 s 'pool))))))
(define parallel*-thread_2834
  (|#%name| parallel*-thread (record-accessor struct:parallel* 1)))
(define parallel*-thread
  (|#%name|
   parallel*-thread
   (lambda (s)
     (if (parallel*?_2681 s)
       (parallel*-thread_2834 s)
       ($value
        (impersonate-ref
         parallel*-thread_2834
         struct:parallel*
         1
         s
         'thread))))))
(define parallel*-stop?_2480
  (|#%name| parallel*-stop? (record-accessor struct:parallel* 2)))
(define parallel*-stop?
  (|#%name|
   parallel*-stop?
   (lambda (s)
     (if (parallel*?_2681 s)
       (parallel*-stop?_2480 s)
       ($value
        (impersonate-ref parallel*-stop?_2480 struct:parallel* 2 s 'stop?))))))
(define parallel*-cells_2936
  (|#%name| parallel*-cells (record-accessor struct:parallel* 3)))
(define parallel*-cells
  (|#%name|
   parallel*-cells
   (lambda (s)
     (if (parallel*?_2681 s)
       (parallel*-cells_2936 s)
       ($value
        (impersonate-ref parallel*-cells_2936 struct:parallel* 3 s 'cells))))))
(define set-parallel*-stop?!_2540
  (|#%name| set-parallel*-stop?! (record-mutator struct:parallel* 2)))
(define set-parallel*-stop?!
  (|#%name|
   set-parallel*-stop?!
   (lambda (s v)
     (if (parallel*?_2681 s)
       (set-parallel*-stop?!_2540 s v)
       ($value
        (impersonate-set!
         set-parallel*-stop?!_2540
         struct:parallel*
         2
         2
         s
         v
         'stop?))))))
(define finish_2789
  (make-struct-type-install-properties
   '(fsemaphore-waiter)
   3
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 2)
   #f
   'fsemaphore-waiter))
(define struct:fsemaphore-waiter
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'fsemaphore-waiter
   #f
   (|#%nongenerative-uid| fsemaphore-waiter)
   #f
   #f
   '(3 . 2)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2443 (finish_2789 struct:fsemaphore-waiter))
(define fsemaphore-waiter4.1
  (|#%name|
   fsemaphore-waiter
   (record-constructor
    (make-record-constructor-descriptor struct:fsemaphore-waiter #f #f))))
(define fsemaphore-waiter?
  (|#%name| fsemaphore-waiter? (record-predicate struct:fsemaphore-waiter)))
(define fsemaphore-waiter-future
  (|#%name|
   fsemaphore-waiter-future
   (record-accessor struct:fsemaphore-waiter 0)))
(define fsemaphore-waiter-granted?
  (|#%name|
   fsemaphore-waiter-granted?
   (record-accessor struct:fsemaphore-waiter 1)))
(define fsemaphore-waiter-remove!
  (|#%name|
   fsemaphore-waiter-remove!
   (record-accessor struct:fsemaphore-waiter 2)))
(define set-fsemaphore-waiter-granted?!
  (|#%name|
   set-fsemaphore-waiter-granted?!
   (record-mutator struct:fsemaphore-waiter 1)))
(define future-stop?
  (lambda (f_0)
    (let ((p_0 (future*-parallel f_0))) (if p_0 (parallel*-stop? p_0) #f))))
(define currently-running-future-key (gensym 'future))
(define currently-running-future
  (lambda ()
    (let ((f_0 (1/current-future)))
      (if (if f_0 (not (future*-parallel f_0)) #f)
        f_0
        (continuation-mark-set-first
         #f
         currently-running-future-key
         #f
         (unsafe-root-continuation-prompt-tag))))))
(define ID (box 1))
(define get-next-id
  (lambda ()
    (let ((id_0 (unbox ID)))
      (if (unsafe-box*-cas! ID id_0 (+ 1 id_0)) id_0 (get-next-id)))))
(define make-lock (lambda () (box 0)))
(define lock-acquire
  (lambda (lock_0)
    (begin
      (start-uninterruptible)
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda ()
            (if (unsafe-box*-cas! lock_0 0 1)
              (memory-order-acquire)
              (loop_0))))))
       (loop_0)))))
(define lock-release
  (lambda (lock_0)
    (begin
      (memory-order-release)
      (if (unsafe-box*-cas! lock_0 1 0)
        (end-atomic/no-barrier-exit)
        (if (eq? (unbox lock_0) 0)
          (|#%app| host:internal-error "lock release failed!")
          (lock-release lock_0))))))
(define finish_2387
  (make-struct-type-install-properties
   '(future-event)
   6
   0
   #f
   null
   'prefab
   #f
   '(0 1 2 3 4 5)
   #f
   'future-event))
(define struct:future-event
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'future-event
   #f
   (structure-type-lookup-prefab-uid 'future-event #f 6 0 #f '(0 1 2 3 4 5))
   #f
   #f
   '(6 . 63)
   'make-struct-type
   #f
   #f
   #f
   'prefab))
(define effect_2115 (finish_2387 struct:future-event))
(define future-event1.1
  (|#%name|
   future-event
   (record-constructor
    (make-record-constructor-descriptor struct:future-event #f #f))))
(define future-event?_2528
  (|#%name| future-event? (record-predicate struct:future-event)))
(define future-event?
  (|#%name|
   future-event?
   (lambda (v)
     (if (future-event?_2528 v)
       #t
       ($value
        (if (impersonator? v)
          (future-event?_2528 (impersonator-val v))
          #f))))))
(define future-event-future-id_2042
  (|#%name| future-event-future-id (record-accessor struct:future-event 0)))
(define future-event-future-id
  (|#%name|
   future-event-future-id
   (lambda (s)
     (if (future-event?_2528 s)
       (future-event-future-id_2042 s)
       ($value
        (impersonate-ref
         future-event-future-id_2042
         struct:future-event
         0
         s
         'future-id))))))
(define future-event-proc-id_3059
  (|#%name| future-event-proc-id (record-accessor struct:future-event 1)))
(define future-event-proc-id
  (|#%name|
   future-event-proc-id
   (lambda (s)
     (if (future-event?_2528 s)
       (future-event-proc-id_3059 s)
       ($value
        (impersonate-ref
         future-event-proc-id_3059
         struct:future-event
         1
         s
         'proc-id))))))
(define future-event-action_1972
  (|#%name| future-event-action (record-accessor struct:future-event 2)))
(define future-event-action
  (|#%name|
   future-event-action
   (lambda (s)
     (if (future-event?_2528 s)
       (future-event-action_1972 s)
       ($value
        (impersonate-ref
         future-event-action_1972
         struct:future-event
         2
         s
         'action))))))
(define future-event-time_3029
  (|#%name| future-event-time (record-accessor struct:future-event 3)))
(define future-event-time
  (|#%name|
   future-event-time
   (lambda (s)
     (if (future-event?_2528 s)
       (future-event-time_3029 s)
       ($value
        (impersonate-ref
         future-event-time_3029
         struct:future-event
         3
         s
         'time))))))
(define future-event-prim-name_2605
  (|#%name| future-event-prim-name (record-accessor struct:future-event 4)))
(define future-event-prim-name
  (|#%name|
   future-event-prim-name
   (lambda (s)
     (if (future-event?_2528 s)
       (future-event-prim-name_2605 s)
       ($value
        (impersonate-ref
         future-event-prim-name_2605
         struct:future-event
         4
         s
         'prim-name))))))
(define future-event-user-data_2504
  (|#%name| future-event-user-data (record-accessor struct:future-event 5)))
(define future-event-user-data
  (|#%name|
   future-event-user-data
   (lambda (s)
     (if (future-event?_2528 s)
       (future-event-user-data_2504 s)
       ($value
        (impersonate-ref
         future-event-user-data_2504
         struct:future-event
         5
         s
         'user-data))))))
(define cell.1$5 (unsafe-make-place-local (box null)))
(define init-future-logging-place!
  (lambda () (unsafe-place-local-set! cell.1$5 (box null))))
(define log-future.1
  (|#%name|
   log-future
   (lambda (data4_0
            prim-name2_0
            pthread-id3_0
            timestamp5_0
            action11_0
            future-id10_0)
     (let ((timestamp_0
            (if (eq? timestamp5_0 unsafe-undefined)
              (current-inexact-milliseconds)
              timestamp5_0)))
       (let ((cond-val_0 (1/current-future)))
         (if cond-val_0
           (let ((e_0
                  (future-event1.1
                   (if future-id10_0 future-id10_0 (future*-id cond-val_0))
                   (if pthread-id3_0 pthread-id3_0 (get-thread-id))
                   action11_0
                   timestamp_0
                   prim-name2_0
                   data4_0)))
             (letrec*
              ((loop_0
                (|#%name|
                 loop
                 (lambda ()
                   (let ((old-events_0
                          (unbox (unsafe-place-local-ref cell.1$5))))
                     (if (let ((app_0 (unsafe-place-local-ref cell.1$5)))
                           (unsafe-box*-cas!
                            app_0
                            old-events_0
                            (cons e_0 old-events_0)))
                       (void)
                       (loop_0)))))))
              (loop_0)))
           (if (|#%app| logging-future-events?)
             (begin
               (flush-future-log)
               (let ((id_0
                      (if future-id10_0
                        future-id10_0
                        (let ((f_0 (currently-running-future)))
                          (if f_0 (future*-id f_0) #f)))))
                 (log-future-event*
                  (future-event1.1
                   id_0
                   (if pthread-id3_0 pthread-id3_0 0)
                   action11_0
                   timestamp_0
                   prim-name2_0
                   data4_0))))
             (void))))))))
(define logging-futures? (lambda () (|#%app| logging-future-events?)))
(define flush-future-log
  (lambda ()
    (let ((new-events_0 (unsafe-unbox* (unsafe-place-local-ref cell.1$5))))
      (if (null? new-events_0)
        (void)
        (if (unsafe-box*-cas!
             (unsafe-place-local-ref cell.1$5)
             new-events_0
             null)
          (if (|#%app| logging-future-events?)
            (begin
              (let ((lst_0 (reverse$1 new-events_0)))
                (letrec*
                 ((for-loop_0
                   (|#%name|
                    for-loop
                    (lambda (lst_1)
                      (if (pair? lst_1)
                        (let ((e_0 (unsafe-car lst_1)))
                          (let ((rest_0 (unsafe-cdr lst_1)))
                            (begin
                              (log-future-event* e_0)
                              (for-loop_0 rest_0))))
                        (values))))))
                 (for-loop_0 lst_0)))
              (void))
            (void))
          (flush-future-log))))))
(define log-future-event*
  (lambda (e_0)
    (let ((proc-id_0 (future-event-proc-id e_0)))
      (let ((action_0 (future-event-action e_0)))
        (let ((msg_0
               (let ((app_0
                      (let ((id_0 (future-event-future-id e_0)))
                        (if id_0
                          (number->string (future-event-future-id e_0))
                          "-1"))))
                 (let ((app_1 (number->string proc-id_0)))
                   (let ((app_2
                          (if (if (eqv? proc-id_0 0)
                                (let ((or-part_0 (eq? action_0 'block)))
                                  (if or-part_0
                                    or-part_0
                                    (eq? action_0 'sync)))
                                #f)
                            (string-append
                             (if (eq? action_0 'block)
                               "HANDLING: "
                               "synchronizing: ")
                             (symbol->string
                              (let ((or-part_0 (future-event-prim-name e_0)))
                                (if or-part_0 or-part_0 '|[unknown]|))))
                            (action->string action_0))))
                     (string-append
                      "id "
                      app_0
                      ", process "
                      app_1
                      ": "
                      app_2
                      "; time: "
                      (number->string (future-event-time e_0))))))))
          (|#%app| log-future-event msg_0 e_0))))))
(define action->string
  (lambda (a_0)
    (if (eq? a_0 'create)
      "created"
      (if (eq? a_0 'complete)
        "completed"
        (if (eq? a_0 'start-work)
          "started work"
          (if (eq? a_0 'end-work)
            "ended work"
            (if (eq? a_0 'block)
              "BLOCKING on process 0"
              (if (eq? a_0 'sync)
                "synchronizing with process 0"
                (if (eq? a_0 'touch)
                  "touching future: touch"
                  (if (eq? a_0 'result)
                    "result determined"
                    (if (eq? a_0 'suspend)
                      "suspended"
                      (if (eq? a_0 'touch-pause)
                        "paused for touch"
                        (if (eq? a_0 'touch-resume)
                          "resumed for touch"
                          "[unknown action]")))))))))))))
(define continuation-current-primitive*
  (lambda (thunk_0)
    (|#%app|
     continuation-current-primitive
     thunk_0
     '(unsafe-start-atomic dynamic-wind)
     '(thread-yield))))
(define logging-future-events? (lambda () #f))
(define log-future-event (lambda (msg_0 e_0) (void)))
(define install-future-logging-procs!
  (lambda (logging?_0 log_0)
    (begin
      (set! logging-future-events? logging?_0)
      (set! log-future-event log_0))))
(define init-future-place!
  (lambda ()
    (begin
      (init-future-logging-place!)
      (init-parallel-thread-will-executor!))))
(define 1/futures-enabled? (|#%name| futures-enabled? (lambda () (threaded?))))
(define finish_2892
  (make-struct-type-install-properties
   '(future-evt)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (fe_0 poll-ctx_0)
        (let ((f_0 (future-evt-future fe_0)))
          (begin
            (lock-acquire (future*-lock f_0))
            (let ((s_0 (future*-state f_0)))
              (begin
                (lock-release (future*-lock f_0))
                (if (if (future-evt-wait-done? fe_0)
                      (not (eq? s_0 'done))
                      (let ((or-part_0 (eq? s_0 'running)))
                        (if or-part_0 or-part_0 (fsemaphore-waiter? s_0))))
                  (values #f fe_0)
                  (values '(#t) #f))))))))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'future-evt))
(define struct:future-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'future-evt
   #f
   (|#%nongenerative-uid| future-evt)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_2892 'proc)
   (finish_2892 'arity)
   #f
   |#%system-inspector|))
(define effect_2000 (finish_2892 struct:future-evt))
(define future-evt1.1
  (|#%name|
   future-evt
   (record-constructor
    (make-record-constructor-descriptor struct:future-evt #f #f))))
(define future-evt?_2974
  (|#%name| future-evt? (record-predicate struct:future-evt)))
(define future-evt?
  (|#%name|
   future-evt?
   (lambda (v)
     (if (future-evt?_2974 v)
       #t
       ($value
        (if (impersonator? v) (future-evt?_2974 (impersonator-val v)) #f))))))
(define future-evt-future_3037
  (|#%name| future-evt-future (record-accessor struct:future-evt 0)))
(define future-evt-future
  (|#%name|
   future-evt-future
   (lambda (s)
     (if (future-evt?_2974 s)
       (future-evt-future_3037 s)
       ($value
        (impersonate-ref
         future-evt-future_3037
         struct:future-evt
         0
         s
         'future))))))
(define future-evt-wait-done?_3127
  (|#%name| future-evt-wait-done? (record-accessor struct:future-evt 1)))
(define future-evt-wait-done?
  (|#%name|
   future-evt-wait-done?
   (lambda (s)
     (if (future-evt?_2974 s)
       (future-evt-wait-done?_3127 s)
       ($value
        (impersonate-ref
         future-evt-wait-done?_3127
         struct:future-evt
         1
         s
         'wait-done?))))))
(define cell.1$4 (unsafe-make-place-local #f))
(define create-future
  (lambda (thunk_0 cust_0 would-be?_0)
    (let ((id_0 (get-next-id)))
      (begin
        (log-future.1 id_0 #f #f unsafe-undefined 'create #f)
        (future*1.1
         id_0
         (make-lock)
         cust_0
         #f
         (if would-be?_0 'would-be #f)
         thunk_0
         #f
         #f
         #f
         #f
         hash2610
         #f
         #f
         #f)))))
(define 1/future? (|#%name| future? (lambda (v_0) (future*? v_0))))
(define current-future-in-future-thread
  (lambda ()
    (let ((f_0 (1/current-future)))
      (if f_0
        (if (let ((or-part_0 (in-future-thread?)))
              (if or-part_0 or-part_0 (eq? (future*-kind f_0) 'would-be)))
          f_0
          #f)
        #f))))
(define current-parallel-future-in-racket-thread
  (lambda ()
    (let ((f_0 (1/current-future)))
      (if f_0
        (if (let ((t_0 (current-thread/in-racket)))
              (if t_0 (future*-parallel f_0) #f))
          f_0
          #f)
        #f))))
(define future-scheduler-prompt-tag
  (make-continuation-prompt-tag 'future-scheduler))
(define future-start-prompt-tag (make-continuation-prompt-tag 'future-start))
(define current-future-prompt
  (lambda ()
    (let ((f_0 (1/current-future)))
      (if (not f_0)
        #f
        (if (future*-parallel f_0) #f future-scheduler-prompt-tag)))))
(define run-future.1
  (|#%name|
   run-future
   (lambda (as-unblock?3_0 was-blocked?2_0 f6_0)
     (begin
       (set-future*-state! f6_0 (if as-unblock?3_0 #f 'running))
       (let ((thunk_0 (future*-thunk f6_0)))
         (begin
           (set-future*-thunk! f6_0 #f)
           (begin
             (lock-release (future*-lock f6_0))
             (begin
               (if was-blocked?2_0
                 (if (|#%app| logging-future-events?)
                   (let ((prim-name_0
                          (continuation-current-primitive* thunk_0)))
                     (begin
                       (let ((temp42_0 (if as-unblock?3_0 'sync 'block)))
                         (let ((temp43_0 (future*-id f6_0)))
                           (let ((temp44_0
                                  (if (future*-kind f6_0)
                                    (current-inexact-milliseconds)
                                    (future*-suspend-timestamp f6_0))))
                             (let ((temp45_0
                                    (if (not (future*-kind f6_0))
                                      (future*-suspend-pthread-id f6_0)
                                      #f)))
                               (let ((temp44_1 temp44_0)
                                     (temp43_1 temp43_0)
                                     (temp42_1 temp42_0))
                                 (log-future.1
                                  #f
                                  prim-name_0
                                  temp45_0
                                  temp44_1
                                  temp42_1
                                  temp43_1))))))
                       (let ((temp47_0 (if as-unblock?3_0 'sync 'result)))
                         (let ((temp48_0 (future*-id f6_0)))
                           (log-future.1
                            #f
                            prim-name_0
                            #f
                            unsafe-undefined
                            temp47_0
                            temp48_0)))))
                   (void))
                 (void))
               (begin
                 (if (eq? (future*-kind f6_0) 'was)
                   (void)
                   (let ((temp51_0 (future*-id f6_0)))
                     (log-future.1
                      #f
                      #f
                      #f
                      unsafe-undefined
                      'start-work
                      temp51_0)))
                 (let ((finish!_0
                        (|#%name|
                         finish!
                         (lambda (results_0 state_0)
                           (begin
                             (start-uninterruptible)
                             (begin
                               (lock-acquire (future*-lock f6_0))
                               (begin
                                 (future-maybe-notify-stop f6_0)
                                 (begin
                                   (set-future*-results! f6_0 results_0)
                                   (begin
                                     (set-future*-state! f6_0 state_0)
                                     (let ((deps_0 (future*-dependents f6_0)))
                                       (begin
                                         (set-future*-dependents!
                                          f6_0
                                          hash2610)
                                         (lock-release (future*-lock f6_0))
                                         (future-notify-dependents deps_0 f6_0)
                                         (wakeup-racket-thread f6_0)
                                         (end-atomic/no-barrier-exit)
                                         (let ((temp53_0 (future*-id f6_0)))
                                           (log-future.1
                                            #f
                                            #f
                                            #f
                                            unsafe-undefined
                                            'complete
                                            temp53_0)))))))))))))
                   (if (current-future-in-future-thread)
                     (let ((p_0 (future*-parallel f6_0)))
                       (begin
                         (if p_0
                           (|#%app|
                            set-engine-thread-cell-state!
                            (parallel*-cells p_0))
                           (void))
                         (call-with-values
                          (lambda ()
                            (call-with-continuation-prompt
                             (lambda ()
                               (begin
                                 (flush-end-atomic-callbacks!)
                                 (end-atomic/no-barrier-exit)
                                 (|#%app| thunk_0)))
                             future-start-prompt-tag
                             (lambda args_0 (void))))
                          (lambda results_0 (finish!_0 results_0 'done)))))
                     (if as-unblock?3_0
                       (begin
                         (1/current-future f6_0)
                         (|#%app|
                          set-engine-thread-cell-state!
                          (parallel*-cells (future*-parallel f6_0)))
                         (|#%app| thunk_0))
                       (if (if (eq? (future*-kind f6_0) 'would-be)
                             (not (1/current-future))
                             #f)
                         (call-with-values
                          (lambda ()
                            (call-with-continuation-prompt
                             (lambda ()
                               (begin
                                 (1/current-future f6_0)
                                 (begin0
                                   (|#%app| thunk_0)
                                   (if (eq? (1/current-future) f6_0)
                                     (1/current-future #f)
                                     (void)))))
                             future-start-prompt-tag
                             (lambda args_0 (1/touch f6_0))))
                          (lambda results_0
                            (if (eq? (future*-state f6_0) 'running)
                              (begin
                                (finish!_0 results_0 'done)
                                (let ((temp55_0 (future*-id f6_0)))
                                  (log-future.1
                                   #f
                                   #f
                                   #f
                                   unsafe-undefined
                                   'end-work
                                   temp55_0)))
                              (void))))
                         (dynamic-wind
                          (lambda () (void))
                          (lambda ()
                            (with-continuation-mark*
                             general
                             currently-running-future-key
                             f6_0
                             (|#%call-with-values|
                              thunk_0
                              (lambda results_0 (finish!_0 results_0 'done)))))
                          (lambda ()
                            (begin
                              (if (eq? (future*-state f6_0) 'done)
                                (void)
                                (finish!_0 #f 'aborted))
                              (let ((temp57_0 (future*-id f6_0)))
                                (log-future.1
                                 #f
                                 #f
                                 #f
                                 unsafe-undefined
                                 'end-work
                                 temp57_0))))))))))))))))))
(define 1/future
  (|#%name|
   future
   (lambda (thunk_0)
     (begin
       (if (if (procedure? thunk_0) (procedure-arity-includes? thunk_0 0) #f)
         (void)
         (raise-argument-error
          'future
          "(procedure-arity-includes/c 0)"
          thunk_0))
       (if (not (1/futures-enabled?))
         (1/would-be-future thunk_0)
         (let ((me-f_0 (1/current-future)))
           (begin
             (if (if me-f_0 (future*-parallel me-f_0) #f)
               (future-block)
               (void))
             (let ((cust_0 (future-custodian me-f_0)))
               (begin
                 (if (if cust_0
                       (let ((or-part_0 (not me-f_0)))
                         (if or-part_0 or-part_0 (in-racket-thread?)))
                       #f)
                   (begin
                     (maybe-start-scheduler)
                     (set-custodian-sync-futures?! cust_0 #t))
                   (void))
                 (begin
                   (if (if me-f_0 (future*-parallel me-f_0) #f)
                     (future-unblock)
                     (void))
                   (let ((f_0 (create-future thunk_0 cust_0 #f)))
                     (begin
                       (if cust_0 (schedule-future!.1 #f f_0) (void))
                       f_0))))))))))))
(define 1/would-be-future
  (|#%name|
   would-be-future
   (lambda (thunk_0)
     (begin
       (if (if (procedure? thunk_0) (procedure-arity-includes? thunk_0 0) #f)
         (void)
         (raise-argument-error
          'would-be-future
          "(procedure-arity-includes/c 0)"
          thunk_0))
       (let ((me-f_0 (1/current-future)))
         (begin
           (if (if me-f_0 (future*-parallel me-f_0) #f) (future-block) (void))
           (begin
             (|#%app| ensure-place-wakeup-handle)
             (let ((cust_0 (future-custodian me-f_0)))
               (begin
                 (if (if me-f_0 (future*-parallel me-f_0) #f)
                   (future-unblock)
                   (void))
                 (let ((f_0 (create-future thunk_0 cust_0 #t))) f_0))))))))))
(define future-custodian
  (lambda (me-f_0)
    (if (if me-f_0 (not (future*-parallel me-f_0)) #f)
      (future*-custodian me-f_0)
      (thread-representative-custodian (current-thread/in-racket)))))
(define custodian-shut-down?/other-pthread*
  (lambda (c_0) (if c_0 (custodian-shut-down?/other-pthread c_0) #f)))
(define 1/make-parallel-thread-pool
  (let ((make-parallel-thread-pool_0
         (|#%name|
          make-parallel-thread-pool
          (lambda (n8_0)
            (let ((n_0 (if (eq? n8_0 unsafe-undefined) pthread-count n8_0)))
              (begin
                (if (exact-positive-integer? n_0)
                  (void)
                  (raise-argument-error
                   'make-parallel-thread-pool
                   "exact-positive-integer?"
                   n_0))
                (make-phantom-bytes (* n_0 1024))
                (let ((app_0 +inf.0))
                  (create-parallel-thread-pool
                   'make-parallel-thread-pool
                   n_0
                   app_0
                   (1/current-custodian)
                   #f))))))))
    (|#%name|
     make-parallel-thread-pool
     (case-lambda
      (() (make-parallel-thread-pool_0 unsafe-undefined))
      ((n8_0) (make-parallel-thread-pool_0 n8_0))))))
(define create-parallel-thread-pool
  (lambda (who_0 n_0 capacity_0 cust_0 own?_0)
    (let ((or-part_0
           (begin
             (start-atomic)
             (begin0
               (let ((s_0 (start-scheduler n_0 #t)))
                 (begin
                   (let ((app_0 (unsafe-place-local-ref cell.1$2)))
                     (set-place-schedulers!
                      app_0
                      (hash-set
                       (place-schedulers (unsafe-place-local-ref cell.1$2))
                       s_0
                       #t)))
                   (let ((pool_0
                          (parallel-thread-pool2.1 s_0 capacity_0 0 #f)))
                     (if own?_0
                       pool_0
                       (if (not cust_0)
                         pool_0
                         (let ((cref_0
                                (custodian-register-pool
                                 cust_0
                                 pool_0
                                 (lambda (pool_1 c_0)
                                   (do-parallel-thread-pool-close pool_1)))))
                           (begin
                             (set-parallel-thread-pool-custodian-reference!
                              pool_0
                              cref_0)
                             (if cref_0
                               pool_0
                               (begin
                                 (do-parallel-thread-pool-close pool_0)
                                 #f)))))))))
               (end-atomic)))))
      (if or-part_0
        or-part_0
        (raise-arguments-error
         who_0
         "the custodian has been shut down"
         "custodian"
         cust_0)))))
(define 1/parallel-thread-pool-close
  (|#%name|
   parallel-thread-pool-close
   (lambda (pool_0)
     (begin
       (if (1/parallel-thread-pool? pool_0)
         (void)
         (raise-argument-error
          'parallel-thread-pool-close
          "parallel-thread-pool?"
          pool_0))
       (start-atomic)
       (begin0 (do-parallel-thread-pool-close pool_0) (end-atomic))))))
(define do-parallel-thread-pool-close
  (lambda (pool_0)
    (let ((s_0 (parallel-thread-pool-scheduler pool_0)))
      (begin
        (mutex-acquire (scheduler-mutex s_0))
        (set-parallel-thread-pool-capacity! pool_0 0)
        (mutex-release (scheduler-mutex s_0))
        (thread-pool-departure pool_0 0)
        (1/unsafe-custodian-unregister
         pool_0
         (parallel-thread-pool-custodian-reference pool_0))))))
(define cell.2$2
  (unsafe-make-place-local (|#%app| host:make-late-will-executor void)))
(define init-parallel-thread-will-executor!
  (lambda ()
    (unsafe-place-local-set! cell.2$2 (|#%app| host:make-will-executor void))))
(define poll-parallel-thread-will-executor
  (lambda ()
    (let ((cond-val_0
           (|#%app| host:will-try-execute (unsafe-place-local-ref cell.2$2))))
      (if cond-val_0
        (begin
          (let ((app_0 (car cond-val_0))) (|#%app| app_0 (cdr cond-val_0)))
          (poll-parallel-thread-will-executor))
        (void)))))
(define 1/thread/parallel
  (let ((thread/parallel_0
         (|#%name|
          thread/parallel
          (lambda (thunk11_0 pool-in9_0 keep-result?10_0)
            (begin
              (if (if (procedure? thunk11_0)
                    (procedure-arity-includes? thunk11_0 0)
                    #f)
                (void)
                (raise-argument-error
                 'thread
                 "(procedure-arity-includes/c 0)"
                 thunk11_0))
              (if (let ((or-part_0 (eq? pool-in9_0 'own)))
                    (if or-part_0
                      or-part_0
                      (1/parallel-thread-pool? pool-in9_0)))
                (void)
                (raise-argument-error
                 'thread
                 "(or/c #f 'own parallel-thread-pool?)"
                 pool-in9_0))
              (if (let ((or-part_0 (not keep-result?10_0)))
                    (if or-part_0 or-part_0 (eq? keep-result?10_0 'results)))
                (void)
                (raise-argument-error
                 'thread
                 "(or/c #f 'results)"
                 keep-result?10_0))
              (if (not (1/futures-enabled?))
                (make-thread thunk11_0)
                (let ((cust_0 (1/current-custodian)))
                  (let ((pool_0
                         (if (eq? pool-in9_0 'own)
                           (create-parallel-thread-pool 'thread 1 1 cust_0 #t)
                           pool-in9_0)))
                    (let ((paramz_0 (current-parameterization)))
                      (let ((break-enabled_0 (inheritable-break-enabled-cell)))
                        (let ((thunk-in-prompt_0
                               (|#%name|
                                thunk-in-prompt
                                (lambda ()
                                  (call-with-continuation-prompt
                                   (lambda ()
                                     (with-continuation-mark*
                                      authentic
                                      parameterization-key
                                      paramz_0
                                      (with-continuation-mark*
                                       authentic
                                       break-enabled-key
                                       break-enabled_0
                                       (begin
                                         (1/check-for-break)
                                         (if keep-result?10_0
                                           (|#%app| thunk11_0)
                                           (begin
                                             (|#%app| thunk11_0)
                                             (void)))))))
                                   (default-continuation-prompt-tag)
                                   no-results-on-abort-handler)))))
                          (let ((me-f_0
                                 (create-future thunk-in-prompt_0 #f #f)))
                            (let ((pool-closed?_0 #f))
                              (let ((connect-to-future!_0
                                     (|#%name|
                                      connect-to-future!
                                      (lambda (th_0 cells_0)
                                        (begin
                                          (set-future*-parallel!
                                           me-f_0
                                           (parallel*3.1
                                            pool_0
                                            th_0
                                            #t
                                            cells_0))
                                          (if (enter-pool! pool_0)
                                            (let ((departure-box_0
                                                   (box pool_0)))
                                              (begin
                                                (let ((cb_0
                                                       (lambda ()
                                                         (begin
                                                           (future-external-stop
                                                            me-f_0)
                                                           (set-box!
                                                            departure-box_0
                                                            #f)
                                                           (thread-pool-departure
                                                            pool_0
                                                            -1)))))
                                                  (set-thread-kill-callbacks!
                                                   th_0
                                                   (vector null cb_0)))
                                                (thread-push-suspend+resume-callbacks!
                                                 (lambda ()
                                                   (future-external-stop
                                                    me-f_0))
                                                 (lambda ()
                                                   (future-external-resume
                                                    me-f_0))
                                                 th_0)
                                                (|#%app|
                                                 host:will-register
                                                 (unsafe-place-local-ref
                                                  cell.2$2)
                                                 departure-box_0
                                                 parallel-thread-unreachable)
                                                (thread-update-custodian-pause!
                                                 th_0)
                                                (if (thread-suspended? th_0)
                                                  (void)
                                                  (future-external-resume
                                                   me-f_0))))
                                            (begin
                                              (set! pool-closed?_0 #t)
                                              (do-kill-thread th_0))))))))
                                (let ((with-handlers-predicate63_0
                                       (|#%name|
                                        with-handlers-predicate63
                                        (lambda (e_0) (eq? pool-in9_0 'own)))))
                                  (let ((th_0
                                         (let ((with-handlers-handler64_0
                                                (|#%name|
                                                 with-handlers-handler64
                                                 (lambda (e_0)
                                                   (begin
                                                     (start-atomic)
                                                     (begin0
                                                       (do-parallel-thread-pool-close
                                                        pool_0)
                                                       (end-atomic))
                                                     (raise e_0))))))
                                           (let ((bpz_0
                                                  (continuation-mark-set-first
                                                   #f
                                                   break-enabled-key)))
                                             (call-handled-body
                                              bpz_0
                                              (lambda (e_0)
                                                (select-handler/breaks-as-is
                                                 e_0
                                                 bpz_0
                                                 (list
                                                  (cons
                                                   with-handlers-predicate63_0
                                                   with-handlers-handler64_0))))
                                              (lambda ()
                                                (let ((temp66_0
                                                       (object-name
                                                        thunk11_0)))
                                                  (let ((temp72_0
                                                         (lambda ()
                                                           (letrec*
                                                            ((loop_0
                                                              (|#%name|
                                                               loop
                                                               (lambda ()
                                                                 (call-with-continuation-prompt
                                                                  (lambda ()
                                                                    (touch-blocked
                                                                     me-f_0))
                                                                  future-start-prompt-tag
                                                                  (lambda args_0
                                                                    (loop_0)))))))
                                                            (loop_0)))))
                                                    (let ((temp66_1 temp66_0))
                                                      (do-make-thread.1
                                                       #f
                                                       parallel-break-disabled-cell
                                                       cust_0
                                                       #f
                                                       keep-result?10_0
                                                       temp66_1
                                                       #f
                                                       #f
                                                       connect-to-future!_0
                                                       'thread
                                                       temp72_0))))))))))
                                    (begin
                                      (if pool-closed?_0
                                        (raise-arguments-error
                                         'thread
                                         "the parallel thread pool has been closed")
                                        (void))
                                      th_0)))))))))))))))))
    (|#%name|
     thread/parallel
     (case-lambda
      ((thunk_0) (thread/parallel_0 thunk_0 'own #f))
      ((thunk_0 pool-in_0 keep-result?10_0)
       (thread/parallel_0 thunk_0 pool-in_0 keep-result?10_0))
      ((thunk_0 pool-in9_0) (thread/parallel_0 thunk_0 pool-in9_0 #f))))))
(define parallel-thread-unreachable
  (lambda (departure-box_0)
    (let ((pool_0 (unbox departure-box_0)))
      (if pool_0 (thread-pool-departure pool_0 -1) (void)))))
(define call-in-future
  (lambda (thunk_0)
    (let ((me-f_0
           (if (1/futures-enabled?)
             (let ((me-f_0 (create-future thunk_0 #f #f)))
               (let ((pool_0
                      (begin
                        (start-atomic)
                        (begin0
                          (let ((or-part_0 (unsafe-place-local-ref cell.1$4)))
                            (if or-part_0
                              or-part_0
                              (let ((pool_0
                                     (create-parallel-thread-pool
                                      'call-in-future
                                      1
                                      +inf.0
                                      #f
                                      #f)))
                                (begin
                                  (unsafe-place-local-set! cell.1$4 pool_0)
                                  pool_0))))
                          (end-atomic)))))
                 (begin
                   (set-future*-parallel!
                    me-f_0
                    (parallel*3.1 pool_0 #f #t #f))
                   (set-future*-dependents!
                    me-f_0
                    (hash-set (future*-dependents me-f_0) 'place #t))
                   me-f_0)))
             (1/would-be-future thunk_0))))
      (dynamic-wind
       (lambda ()
         (begin
           (start-atomic)
           (begin0
             (begin
               (thread-push-kill-callback!
                (lambda () (future-external-stop me-f_0)))
               (thread-push-suspend+resume-callbacks!
                (lambda () (future-external-stop me-f_0))
                (lambda () (future-external-resume me-f_0)))
               (future-external-resume me-f_0))
             (end-atomic))))
       (lambda () (1/sync (future-evt1.1 me-f_0 #t)))
       (lambda ()
         (begin
           (start-atomic)
           (begin0
             (begin
               (future-external-stop me-f_0)
               (thread-pop-suspend+resume-callbacks!)
               (thread-pop-kill-callback!))
             (end-atomic))))))))
(define lock-acquire-both
  (lambda (f_0)
    (let ((me-f_0 (current-future-in-future-thread)))
      (if (let ((or-part_0 (not me-f_0)))
            (if or-part_0 or-part_0 (eq? me-f_0 f_0)))
        (lock-acquire (future*-lock f_0))
        (if (< (future*-id me-f_0) (future*-id f_0))
          (begin
            (lock-acquire (future*-lock me-f_0))
            (lock-acquire (future*-lock f_0)))
          (begin
            (lock-acquire (future*-lock f_0))
            (lock-acquire (future*-lock me-f_0))))))))
(define lock-release-both
  (lambda (f_0)
    (begin (lock-release-current) (lock-release (future*-lock f_0)))))
(define lock-release-current
  (lambda ()
    (let ((me-f_0 (current-future-in-future-thread)))
      (if me-f_0 (lock-release (future*-lock me-f_0)) (void)))))
(define 1/touch
  (|#%name|
   touch
   (lambda (f_0)
     (begin
       (if (future*? f_0) (void) (raise-argument-error 'touch "future*?" f_0))
       (begin
         (lock-acquire-both f_0)
         (let ((s_0 (future*-state f_0)))
           (if (eq? s_0 'done)
             (begin
               (lock-release-both f_0)
               (apply values (future*-results f_0)))
             (if (eq? s_0 'aborted)
               (begin
                 (lock-release-both f_0)
                 (raise
                  (let ((app_0
                         (let ((msg_0 "future previously aborted"))
                           (error-message->adjusted-string
                            'touch
                            'racket/primitive
                            msg_0
                            'racket/primitive))))
                    (|#%app| exn:fail app_0 (current-continuation-marks)))))
               (if (let ((cf_0 (current-future-in-future-thread)))
                     (if cf_0 (future*-parallel cf_0) #f))
                 (begin
                   (lock-release-both f_0)
                   (future-block)
                   (begin0 (1/touch f_0) (future-barrier-exit)))
                 (if (eq? s_0 'blocked)
                   (if (current-future-in-future-thread)
                     (dependent-on-future f_0)
                     (begin
                       (run-future.1 #f #t f_0)
                       (apply values (future*-results f_0))))
                   (if (eq? s_0 #f)
                     (if (current-future-in-future-thread)
                       (dependent-on-future f_0)
                       (if (future*-kind f_0)
                         (begin
                           (lock-release-current)
                           (run-future.1 #f #f f_0)
                           (apply values (future*-results f_0)))
                         (begin
                           (try-deschedule-future?.1 #f f_0)
                           (run-future.1 #f #f f_0)
                           (apply values (future*-results f_0)))))
                     (if (eq? s_0 'running)
                       (if (current-future-in-future-thread)
                         (dependent-on-future f_0)
                         (begin (wait-while-in-progress f_0) (1/touch f_0)))
                       (if (future*? s_0)
                         (if (current-future-in-future-thread)
                           (dependent-on-future f_0)
                           (begin
                             (lock-release (future*-lock f_0))
                             (let ((in-progress-f_0 (find-in-progress s_0)))
                               (if in-progress-f_0
                                 (begin
                                   (wait-while-in-progress in-progress-f_0)
                                   (1/touch f_0))
                                 (begin
                                   (lock-acquire (future*-lock f_0))
                                   (if (eq? (future*-state f_0) s_0)
                                     (begin
                                       (run-future.1 #f #f f_0)
                                       (apply values (future*-results f_0)))
                                     (begin
                                       (lock-release (future*-lock f_0))
                                       (1/touch f_0))))))))
                         (if (fsemaphore-waiter? s_0)
                           (if (current-future-in-future-thread)
                             (dependent-on-future f_0)
                             (begin
                               (wait-while-in-progress f_0)
                               (1/touch f_0)))
                           (begin
                             (lock-release (future*-lock f_0))
                             (|#%app|
                              host:internal-error
                              "unrecognized future state"))))))))))))))))
(define wait-while-in-progress
  (lambda (f_0)
    (begin
      (set-future*-dependents!
       f_0
       (hash-set (future*-dependents f_0) 'place #t))
      (lock-release (future*-lock f_0))
      (let ((temp81_0 (future*-id f_0)))
        (log-future.1 #f #f #f unsafe-undefined 'touch-pause temp81_0))
      (1/sync (future-evt1.1 f_0 #f))
      (let ((temp83_0 (future*-id f_0)))
        (log-future.1 #f #f #f unsafe-undefined 'touch-resume temp83_0)))))
(define find-in-progress
  (lambda (f_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (f_1 seen_0)
          (begin
            (lock-acquire (future*-lock f_1))
            (let ((s_0 (future*-state f_1)))
              (if (let ((or-part_0 (eq? s_0 'running)))
                    (if or-part_0 or-part_0 (fsemaphore-waiter? s_0)))
                f_1
                (begin
                  (lock-release (future*-lock f_1))
                  (if (future*? s_0)
                    (if (not (memq s_0 seen_0))
                      (loop_0 s_0 (cons s_0 seen_0))
                      #f)
                    #f)))))))))
     (loop_0 f_0 (list f_0)))))
(define touch-blocked
  (lambda (f_0)
    (begin
      (lock-acquire (future*-lock f_0))
      (let ((s_0 (future*-state f_0)))
        (if (eq? s_0 'blocked)
          (run-future.1 #t #t f_0)
          (if (eq? s_0 'done)
            (begin
              (lock-release (future*-lock f_0))
              (apply values (future*-results f_0)))
            (if (eq? s_0 'aborted)
              (begin (lock-release (future*-lock f_0)) #f)
              (begin
                (|#%app|
                 (let ((temp88_0
                        (lambda () (lock-release (future*-lock f_0)))))
                   (let ((temp89_0 (current-thread/in-racket)))
                     (let ((temp88_1 temp88_0))
                       (thread-deschedule!.1 temp88_1 temp89_0 #f 'future)))))
                (touch-blocked f_0)))))))))
(define dependent-on-future
  (lambda (f_0)
    (let ((me-f_0 (1/current-future)))
      (begin
        (set-future*-dependents!
         f_0
         (hash-set (future*-dependents f_0) me-f_0 #t))
        (set-future*-state! me-f_0 f_0)
        (on-transition-to-unfinished)
        (if (eq? me-f_0 f_0) (void) (lock-release (future*-lock f_0)))
        (future-suspend.1 #f #f #f f_0)
        (1/touch f_0)))))
(define future-block
  (lambda ()
    (begin
      (start-uninterruptible)
      (let ((me-f_0 (current-future-in-future-thread)))
        (if me-f_0
          (begin
            (lock-acquire (future*-lock me-f_0))
            (end-atomic/no-barrier-exit)
            (future-maybe-notify-stop me-f_0)
            (set-future*-state! me-f_0 'blocked)
            (on-transition-to-unfinished)
            (future-suspend.1 #f #f #f #f))
          (end-atomic/no-barrier-exit))))))
(define future-unblock
  (lambda ()
    (if (not-atomic-mode?)
      (let ((me-f_0 (current-parallel-future-in-racket-thread)))
        (if (if me-f_0 (not (future-stop? me-f_0)) #f)
          (begin
            (lock-acquire (future*-lock me-f_0))
            (let ((break-cell_0 (current-break-enabled-cell)))
              (with-continuation-mark*
               authentic
               break-enabled-key
               parallel-break-disabled-cell
               (let ((temp95_0
                      (lambda ()
                        (begin
                          (1/current-future #f)
                          (unsafe-abort-current-continuation/no-wind
                           future-start-prompt-tag
                           (void))))))
                 (future-suspend.1 break-cell_0 temp95_0 #t #f)))))
          (void)))
      (void))))
(define future-suspend.1
  (|#%name|
   future-suspend
   (lambda (break-enabled-cell14_0
            reschedule13_0
            reschedule?12_0
            touching-f18_0)
     (let ((me-f_0 (1/current-future)))
       (let ((th_0
              (let ((p_0 (future*-parallel me-f_0)))
                (if p_0 (parallel*-thread p_0) #f))))
         (let ((pending-break_0 (if th_0 (thread-pending-break th_0) #f)))
           (unsafe-call-with-composable-continuation/no-wind
            (lambda (k_0)
              (begin
                (if (eqv? (current-atomic) 1)
                  (set-future*-thunk!
                   me-f_0
                   (if (not th_0)
                     (lambda () (|#%app| k_0 (void)))
                     (if (in-future-thread?)
                       (lambda () (call-in-continuation k_0 1/check-for-break))
                       (lambda ()
                         (if (eq? pending-break_0 (thread-pending-break th_0))
                           (|#%app| k_0 (void))
                           (call-in-continuation
                            k_0
                            (lambda ()
                              (if break-enabled-cell14_0
                                (with-continuation-mark*
                                 authentic
                                 break-enabled-key
                                 break-enabled-cell14_0
                                 (1/check-for-break))
                                (1/check-for-break)))))))))
                  (|#%app|
                   host:internal-error
                   "attempting to suspend a future in uninterruptible mode"))
                (begin
                  (if (in-racket-thread?)
                    (void)
                    (if (future*-parallel me-f_0)
                      (current-swapping-out-future me-f_0)
                      (void)))
                  (let ((timestamp_0
                         (if (not (future*-kind me-f_0))
                           (current-inexact-milliseconds)
                           #f)))
                    (begin
                      (if timestamp_0
                        (begin
                          (set-future*-suspend-pthread-id!
                           me-f_0
                           (get-thread-id))
                          (set-future*-suspend-timestamp! me-f_0 timestamp_0))
                        (void))
                      (if reschedule?12_0
                        (schedule-future!.1 #f me-f_0)
                        (void))
                      (if (in-racket-thread?)
                        (void)
                        (flush-end-atomic-callbacks!))
                      (lock-release (future*-lock me-f_0))
                      (if touching-f18_0
                        (let ((temp98_0 (future*-id me-f_0)))
                          (let ((temp99_0 (future*-id touching-f18_0)))
                            (let ((temp100_0
                                   (if timestamp_0
                                     timestamp_0
                                     (current-inexact-milliseconds))))
                              (let ((temp99_1 temp99_0) (temp98_1 temp98_0))
                                (log-future.1
                                 temp99_1
                                 #f
                                 #f
                                 temp100_0
                                 'touch
                                 temp98_1)))))
                        (void))
                      (if timestamp_0
                        (let ((temp102_0 (future*-id me-f_0)))
                          (log-future.1
                           #f
                           #f
                           #f
                           timestamp_0
                           'suspend
                           temp102_0))
                        (void))
                      (if reschedule13_0
                        (|#%app| reschedule13_0)
                        (if (future*-kind me-f_0)
                          (begin
                            (1/current-future #f)
                            (set-future*-kind! me-f_0 'was)
                            (unsafe-abort-current-continuation/no-wind
                             future-start-prompt-tag
                             (void)))
                          (begin
                            (wakeup-racket-thread me-f_0)
                            (unsafe-abort-current-continuation/no-wind
                             future-scheduler-prompt-tag
                             (void))))))))))
            future-start-prompt-tag)))))))
(define current-swapping-out-future (make-pthread-parameter #f))
(define future-swapping-out?
  (lambda (f_0) (eq? (current-swapping-out-future) f_0)))
(define wakeup-racket-thread
  (lambda (me-f_0)
    (let ((p_0 (future*-parallel me-f_0)))
      (if p_0
        (if (parallel*-stop? p_0)
          (void)
          (let ((th_0 (parallel*-thread p_0)))
            (if th_0
              (begin
                (|#%app| set-engine-thread-cell-state! #f)
                (|#%app|
                 host:post-as-asynchronous-scheduler-callback
                 (lambda ()
                   (if (thread-descheduled? th_0)
                     (if (eq? 'future (thread-interrupt-callback th_0))
                       (begin
                         (set-thread-interrupt-callback! th_0 #f)
                         (if (let ((or-part_0 (is-thread-dead? th_0)))
                               (if or-part_0
                                 or-part_0
                                 (thread-suspended? th_0)))
                           (void)
                           (thread-reschedule! th_0)))
                       (void))
                     (void)))))
              (void))))
        (void)))))
(define future-external-stop
  (lambda (f_0)
    (if (1/futures-enabled?)
      (begin
        (lock-acquire (future*-lock f_0))
        (if (try-deschedule-future?.1 #f f_0)
          (begin
            (set-parallel*-stop?! (future*-parallel f_0) #t)
            (lock-release (future*-lock f_0)))
          (begin
            (set-parallel*-stop?! (future*-parallel f_0) #t)
            (letrec*
             ((loop_0
               (|#%name|
                loop
                (lambda ()
                  (let ((s_0 (future*-state f_0)))
                    (if (eq? s_0 'running)
                      (begin
                        (lock-release (future*-lock f_0))
                        (drain-async-callbacks$1)
                        (|#%app| sleep-this-place #f)
                        (lock-acquire (future*-lock f_0))
                        (loop_0))
                      (if (fsemaphore-waiter? s_0)
                        (begin
                          (set-future*-state! f_0 #f)
                          (lock-release (future*-lock f_0))
                          (|#%app| (fsemaphore-waiter-remove! s_0) s_0))
                        (lock-release (future*-lock f_0)))))))))
             (loop_0)))))
      (if (eq? (future*-state f_0) 'running)
        (set-future*-state! f_0 'stop)
        (void)))))
(define future-maybe-notify-stop
  (lambda (f_0)
    (let ((p_0 (future*-parallel f_0)))
      (if (if p_0
            (if (parallel*-stop? p_0) (eq? (future*-state f_0) 'running) #f)
            #f)
        (|#%app| wakeup-this-place)
        (void)))))
(define future-external-resume
  (lambda (f_0)
    (if (1/futures-enabled?)
      (let ((p_0 (future*-parallel f_0)))
        (begin
          (lock-acquire (future*-lock f_0))
          (if (parallel*-stop? p_0)
            (begin
              (set-parallel*-stop?! p_0 #f)
              (if (not (future*-state f_0))
                (if (future*-thunk f_0) (schedule-future!.1 #f f_0) (void))
                (let ((th_0 (parallel*-thread p_0)))
                  (if (if th_0
                        (eq? 'future (thread-interrupt-callback th_0))
                        #f)
                    (set-thread-interrupt-callback! th_0 #f)
                    (void)))))
            (void))
          (lock-release (future*-lock f_0))))
      (if (eq? (future*-state f_0) 'stop)
        (set-future*-state! f_0 'running)
        (void)))))
(define pthread-count 1)
(define set-processor-count! (lambda (n_0) (set! pthread-count n_0)))
(define finish_2662
  (make-struct-type-install-properties
   '(scheduler)
   7
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(3 4 5)
   #f
   'scheduler))
(define struct:scheduler
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'scheduler
   #f
   (|#%nongenerative-uid| scheduler)
   #f
   #f
   '(7 . 71)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2657 (finish_2662 struct:scheduler))
(define scheduler20.1
  (|#%name|
   scheduler
   (record-constructor
    (make-record-constructor-descriptor struct:scheduler #f #f))))
(define scheduler? (|#%name| scheduler? (record-predicate struct:scheduler)))
(define scheduler-workers
  (|#%name| scheduler-workers (record-accessor struct:scheduler 0)))
(define scheduler-futures-head
  (|#%name| scheduler-futures-head (record-accessor struct:scheduler 1)))
(define scheduler-futures-tail
  (|#%name| scheduler-futures-tail (record-accessor struct:scheduler 2)))
(define scheduler-mutex
  (|#%name| scheduler-mutex (record-accessor struct:scheduler 3)))
(define scheduler-cond
  (|#%name| scheduler-cond (record-accessor struct:scheduler 4)))
(define scheduler-round-robin
  (|#%name| scheduler-round-robin (record-accessor struct:scheduler 5)))
(define scheduler-capacity
  (|#%name| scheduler-capacity (record-accessor struct:scheduler 6)))
(define set-scheduler-workers!
  (|#%name| set-scheduler-workers! (record-mutator struct:scheduler 0)))
(define set-scheduler-futures-head!
  (|#%name| set-scheduler-futures-head! (record-mutator struct:scheduler 1)))
(define set-scheduler-futures-tail!
  (|#%name| set-scheduler-futures-tail! (record-mutator struct:scheduler 2)))
(define set-scheduler-capacity!
  (|#%name| set-scheduler-capacity! (record-mutator struct:scheduler 6)))
(define finish_2843
  (make-struct-type-install-properties
   '(worker)
   6
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 2 4)
   #f
   'worker))
(define struct:worker
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'worker
   #f
   (|#%nongenerative-uid| worker)
   #f
   #f
   '(6 . 42)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2821 (finish_2843 struct:worker))
(define worker21.1
  (|#%name|
   worker
   (record-constructor
    (make-record-constructor-descriptor struct:worker #f #f))))
(define worker? (|#%name| worker? (record-predicate struct:worker)))
(define worker-id (|#%name| worker-id (record-accessor struct:worker 0)))
(define worker-pthread
  (|#%name| worker-pthread (record-accessor struct:worker 1)))
(define worker-current-future-box
  (|#%name| worker-current-future-box (record-accessor struct:worker 2)))
(define worker-state (|#%name| worker-state (record-accessor struct:worker 3)))
(define worker-status-vec
  (|#%name| worker-status-vec (record-accessor struct:worker 4)))
(define worker-exit (|#%name| worker-exit (record-accessor struct:worker 5)))
(define set-worker-pthread!
  (|#%name| set-worker-pthread! (record-mutator struct:worker 1)))
(define set-worker-state!
  (|#%name| set-worker-state! (record-mutator struct:worker 3)))
(define set-worker-exit!
  (|#%name| set-worker-exit! (record-mutator struct:worker 5)))
(define FOREIGN 1)
(define FOREIGN+PING 2)
(define ABANDONED 3)
(define STATUS-VEC-LEN 34)
(define PING-POS 16)
(define FOREIGN-POS 17)
(define FOREIGN-POLL-INTERVAL 1.0)
(define current-scheduler
  (case-lambda
   (() (place-future-scheduler (unsafe-place-local-ref cell.1$2)))
   ((s_0)
    (set-place-future-scheduler! (unsafe-place-local-ref cell.1$2) s_0))))
(define future-scheduler
  (lambda (f_0)
    (let ((p_0 (future*-parallel f_0)))
      (if p_0
        (parallel-thread-pool-scheduler (parallel*-pool p_0))
        (current-scheduler)))))
(define make-worker
  (lambda (id_0)
    (let ((app_0 (box #f)))
      (worker21.1 id_0 #f app_0 #f (make-vector 34 #f) #f))))
(define maybe-start-scheduler
  (lambda ()
    (begin
      (start-uninterruptible)
      (if (current-scheduler)
        (void)
        (current-scheduler (start-scheduler pthread-count #f)))
      (end-atomic/no-barrier-exit))))
(define start-scheduler
  (lambda (pthread-count_0 round-robin?_0)
    (begin
      (|#%app| ensure-place-wakeup-handle)
      (let ((s_0
             (let ((app_0 (make-mutex)))
               (scheduler20.1
                '()
                #f
                #f
                app_0
                (make-condition)
                (if round-robin?_0 'round #f)
                pthread-count_0))))
        (let ((workers_0
               (reverse$1
                (let ((end_0 (add1 pthread-count_0)))
                  (letrec*
                   ((for-loop_0
                     (|#%name|
                      for-loop
                      (lambda (fold-var_0 pos_0)
                        (if (< pos_0 end_0)
                          (let ((fold-var_1
                                 (let ((fold-var_1
                                        (cons
                                         (let ((w_0 (make-worker pos_0)))
                                           (begin (start-worker w_0 s_0) w_0))
                                         fold-var_0)))
                                   (values fold-var_1))))
                            (for-loop_0 fold-var_1 (+ pos_0 1)))
                          fold-var_0)))))
                   (for-loop_0 null 1))))))
          (begin (set-scheduler-workers! s_0 workers_0) s_0))))))
(define kill-future-schedulers
  (lambda ()
    (let ((s_0 (current-scheduler)))
      (begin
        (if s_0
          (begin (kill-future-scheduler.1 #f s_0) (current-scheduler #f))
          (void))
        (let ((ht_0 (place-schedulers (unsafe-place-local-ref cell.1$2))))
          (letrec*
           ((for-loop_0
             (|#%name|
              for-loop
              (lambda (i_0)
                (if i_0
                  (let ((s_1 (hash-iterate-key ht_0 i_0)))
                    (begin
                      (kill-future-scheduler.1 #t s_1)
                      (for-loop_0 (hash-iterate-next ht_0 i_0))))
                  (values))))))
           (for-loop_0 (hash-iterate-first ht_0))))
        (void)
        (let ((app_0 (unsafe-place-local-ref cell.1$2)))
          (set-place-schedulers! app_0 (hasheq)))))))
(define kill-future-scheduler.1
  (|#%name|
   kill-future-scheduler
   (lambda (for-parallel?22_0 s24_0)
     (scheduler-sync-for-shutdown.1 #t s24_0 'exit-request))))
(define enter-pool!
  (lambda (pool_0)
    (let ((s_0 (parallel-thread-pool-scheduler pool_0)))
      (begin
        (mutex-acquire (scheduler-mutex s_0))
        (let ((capacity_0 (sub1 (parallel-thread-pool-capacity pool_0))))
          (let ((ok?_0 (>= capacity_0 0)))
            (begin
              (if ok?_0
                (begin
                  (set-parallel-thread-pool-capacity! pool_0 capacity_0)
                  (set-parallel-thread-pool-swimmers!
                   pool_0
                   (add1 (parallel-thread-pool-swimmers pool_0))))
                (void))
              (mutex-release (scheduler-mutex s_0))
              ok?_0)))))))
(define schedule-future!.1
  (|#%name|
   schedule-future!
   (lambda (front?26_0 f28_0)
     (begin
       (start-uninterruptible)
       (begin
         (if (future*-parallel f28_0)
           (increment-place-parallel-count! 1)
           (void))
         (let ((s_0 (future-scheduler f28_0)))
           (begin
             (mutex-acquire (scheduler-mutex s_0))
             (let ((old_0
                    (if front?26_0
                      (scheduler-futures-head s_0)
                      (scheduler-futures-tail s_0))))
               (begin
                 (if (not old_0)
                   (begin
                     (set-scheduler-futures-head! s_0 f28_0)
                     (set-scheduler-futures-tail! s_0 f28_0))
                   (if front?26_0
                     (begin
                       (set-future*-next! f28_0 old_0)
                       (set-future*-prev! old_0 f28_0)
                       (set-scheduler-futures-head! s_0 f28_0))
                     (begin
                       (set-future*-prev! f28_0 old_0)
                       (set-future*-next! old_0 f28_0)
                       (set-scheduler-futures-tail! s_0 f28_0))))
                 (condition-signal (scheduler-cond s_0))
                 (mutex-release (scheduler-mutex s_0))
                 (end-atomic/no-barrier-exit))))))))))
(define try-deschedule-future?.1
  (|#%name|
   try-deschedule-future?
   (lambda (to-run?30_0 f32_0)
     (let ((s_0 (future-scheduler f32_0)))
       (begin
         (mutex-acquire (scheduler-mutex s_0))
         (let ((ok?_0
                (if (let ((or-part_0 (future*-prev f32_0)))
                      (if or-part_0 or-part_0 (future*-next f32_0)))
                  (begin
                    (if (future*-prev f32_0)
                      (let ((app_0 (future*-prev f32_0)))
                        (set-future*-next! app_0 (future*-next f32_0)))
                      (set-scheduler-futures-head! s_0 (future*-next f32_0)))
                    (if (future*-next f32_0)
                      (let ((app_0 (future*-next f32_0)))
                        (set-future*-prev! app_0 (future*-prev f32_0)))
                      (set-scheduler-futures-tail! s_0 (future*-prev f32_0)))
                    (set-future*-prev! f32_0 #f)
                    (set-future*-next! f32_0 #f)
                    #t)
                  (if (eq? f32_0 (scheduler-futures-head s_0))
                    (begin
                      (set-scheduler-futures-head! s_0 #f)
                      (set-scheduler-futures-tail! s_0 #f)
                      #t)
                    #f))))
           (begin
             (if (if ok?_0 to-run?30_0 #f)
               (set-scheduler-capacity! s_0 (- (scheduler-capacity s_0) 1))
               (void))
             (mutex-release (scheduler-mutex s_0))
             (if (if ok?_0
                   (if (not to-run?30_0) (future*-parallel f32_0) #f)
                   #f)
               (if (increment-place-parallel-count! -1)
                 (|#%app| wakeup-this-place)
                 (void))
               (void))
             ok?_0)))))))
(define future-notify-dependents
  (lambda (deps_0 done-f_0)
    (begin
      (letrec*
       ((for-loop_0
         (|#%name|
          for-loop
          (lambda (i_0)
            (if i_0
              (let ((f_0 (hash-iterate-key deps_0 i_0)))
                (begin
                  (if (eq? f_0 'place)
                    (|#%app| wakeup-this-place)
                    (future-notify-dependent f_0 done-f_0))
                  (for-loop_0 (hash-iterate-next deps_0 i_0))))
              (values))))))
       (for-loop_0 (hash-iterate-first deps_0)))
      (void))))
(define future-notify-dependent
  (lambda (f_0 waiting-on_0)
    (begin
      (lock-acquire (future*-lock f_0))
      (if (let ((or-part_0 (not (eq? (future*-state f_0) waiting-on_0))))
            (if or-part_0 or-part_0 (future-stop? f_0)))
        (begin (lock-release (future*-lock f_0)) #f)
        (begin
          (if (fsemaphore-waiter? waiting-on_0)
            (set-fsemaphore-waiter-granted?! waiting-on_0 #t)
            (void))
          (begin
            (set-future*-state! f_0 #f)
            (begin
              (if (future*-kind f_0) (void) (schedule-future!.1 #t f_0))
              (let ((touched?_0 (hash-ref (future*-dependents f_0) 'place #f)))
                (begin
                  (lock-release (future*-lock f_0))
                  (on-transition-to-unfinished)
                  (if (if touched?_0 touched?_0 (future*-kind f_0))
                    (|#%app| wakeup-this-place)
                    (void))
                  #t)))))))))
(define thread-pool-departure
  (lambda (pool_0 delta_0)
    (let ((s_0 (parallel-thread-pool-scheduler pool_0)))
      (begin
        (mutex-acquire (scheduler-mutex s_0))
        (let ((swimmers_0 (+ (parallel-thread-pool-swimmers pool_0) delta_0)))
          (begin
            (set-parallel-thread-pool-swimmers! pool_0 swimmers_0)
            (let ((capacity_0 (parallel-thread-pool-capacity pool_0)))
              (begin
                (mutex-release (scheduler-mutex s_0))
                (if (if (zero? swimmers_0) (zero? capacity_0) #f)
                  (begin
                    (kill-future-scheduler.1 #t s_0)
                    (let ((app_0 (unsafe-place-local-ref cell.1$2)))
                      (set-place-schedulers!
                       app_0
                       (hash-remove
                        (place-schedulers (unsafe-place-local-ref cell.1$2))
                        s_0))))
                  (void))))))))))
(define start-worker
  (lambda (w_0 s_0)
    (let ((th_0
           (|#%app|
            host:fork-pthread/exit
            (lambda (exit_0)
              (begin
                (current-thread/in-racket #f)
                (1/current-future 'worker)
                (set-worker-exit! w_0 exit_0)
                (mutex-acquire (scheduler-mutex s_0))
                (letrec*
                 ((loop_0
                   (|#%name|
                    loop
                    (lambda ()
                      (if (eq? (worker-state w_0) 'exit-request)
                        (begin
                          (set-worker-state! w_0 'exited)
                          (|#%app| wakeup-this-place)
                          (mutex-release (scheduler-mutex s_0)))
                        (let ((cond-val_0 (scheduler-futures-head s_0)))
                          (if cond-val_0
                            (begin
                              (worker-check-in w_0)
                              (set-box!
                               (worker-current-future-box w_0)
                               cond-val_0)
                              (mutex-release (scheduler-mutex s_0))
                              (lock-acquire (future*-lock cond-val_0))
                              (if (try-deschedule-future?.1 #t cond-val_0)
                                (begin
                                  (maybe-run-future-in-worker
                                   cond-val_0
                                   w_0
                                   s_0)
                                  (set-box! (worker-current-future-box w_0) #f)
                                  (mutex-acquire (scheduler-mutex s_0))
                                  (set-scheduler-capacity!
                                   s_0
                                   (+ (scheduler-capacity s_0) 1))
                                  (loop_0))
                                (begin
                                  (lock-release (future*-lock cond-val_0))
                                  (set-box! (worker-current-future-box w_0) #f)
                                  (mutex-acquire (scheduler-mutex s_0))
                                  (loop_0))))
                            (begin
                              (worker-check-in w_0)
                              (condition-wait
                               (scheduler-cond s_0)
                               (scheduler-mutex s_0))
                              (loop_0)))))))))
                 (loop_0)))))))
      (set-worker-pthread! w_0 th_0))))
(define maybe-run-future-in-worker
  (lambda (f_0 w_0 s_0)
    (if (let ((or-part_0
               (custodian-shut-down?/other-pthread* (future*-custodian f_0))))
          (if or-part_0 or-part_0 (future-stop? f_0)))
      (begin
        (future-maybe-notify-stop f_0)
        (set-future*-state! f_0 #f)
        (on-transition-to-unfinished)
        (if (future*-parallel f_0)
          (if (increment-place-parallel-count! -1)
            (|#%app| wakeup-this-place)
            (void))
          (void))
        (lock-release (future*-lock f_0)))
      (run-future-in-worker f_0 w_0 s_0))))
(define run-future-in-worker
  (lambda (f_0 w_0 s_0)
    (begin
      (1/current-future f_0)
      (begin
        (set-future*-worker! f_0 w_0)
        (let ((memory-region_0 (future-memory-region f_0)))
          (begin
            (if (eqv? memory-region_0 0)
              (void)
              (|#%app| host:set-allocation-region! memory-region_0))
            (let ((e_0
                   (|#%app|
                    make-engine
                    (lambda () (run-future.1 #f #f f_0))
                    future-scheduler-prompt-tag
                    void
                    (|#%app|
                     make-engine-thread-cell-state
                     break-enabled-default-cell
                     #t)
                    #t)))
              (begin
                (start-uninterruptible)
                (|#%app|
                 call-with-engine-completion
                 (lambda (done_0)
                   (letrec*
                    ((loop_0
                      (|#%name|
                       loop
                       (lambda (e_1)
                         (|#%app|
                          e_1
                          TICKS
                          (lambda ()
                            (if (not-atomic-mode?)
                              (if (if (eq? (future*-state f_0) 'running)
                                    (not
                                     (eq? (current-swapping-out-future) f_0))
                                    #f)
                                (check-in-running-future f_0 w_0 s_0)
                                (void))
                              (add-end-atomic-callback! expire-future-engine)))
                          (lambda (e_2 results_0 leftover-ticks_0)
                            (if e_2
                              (loop_0 e_2)
                              (begin
                                (flush-end-atomic-callbacks!)
                                (if (future*-parallel f_0)
                                  (if (increment-place-parallel-count! -1)
                                    (|#%app| wakeup-this-place)
                                    (void))
                                  (void))
                                (|#%app| done_0 (void))))))))))
                    (loop_0 e_0))))
                (if (eqv? memory-region_0 0)
                  (void)
                  (|#%app| host:set-allocation-region! 0))
                (let ((temp119_0 (future*-id f_0)))
                  (log-future.1 #f #f #f unsafe-undefined 'end-work temp119_0))
                (1/current-future 'worker)
                (current-swapping-out-future #f)))))))))
(define future-memory-region
  (lambda (f_0)
    (let ((c_0 (future*-custodian f_0)))
      (if c_0
        (custodian-memory-region c_0)
        (let ((p_0 (future*-parallel f_0)))
          (let ((th_0 (if p_0 (parallel*-thread p_0) #f)))
            (if (1/thread? th_0) (thread-memory-region th_0) 0)))))))
(define expire-future-engine
  (lambda ()
    (if (future*? (1/current-future)) (|#%app| engine-timeout) (void))))
(define check-in-running-future
  (lambda (f_0 w_0 s_0)
    (call-with-values
     (lambda ()
       (if (unsafe-vector*-ref (worker-status-vec w_0) 16)
         (begin
           (mutex-acquire (scheduler-mutex s_0))
           (let ((exit?_0 (eq? (worker-state w_0) 'exit-request)))
             (let ((shut-down?_0
                    (custodian-shut-down?/other-pthread*
                     (future*-custodian f_0))))
               (begin
                 (worker-check-in w_0)
                 (mutex-release (scheduler-mutex s_0))
                 (values exit?_0 shut-down?_0)))))
         (values #f #f)))
     (lambda (exit?_0 shut-down?_0)
       (begin
         (if (if exit?_0
               exit?_0
               (if shut-down?_0 shut-down?_0 (future-stop? f_0)))
           (begin
             (lock-acquire (future*-lock f_0))
             (future-maybe-notify-stop f_0)
             (set-future*-state! f_0 #f)
             (on-transition-to-unfinished)
             (future-suspend.1 #f #f #f #f))
           (void))
         (if (scheduler-round-robin s_0)
           (begin
             (1/check-for-break)
             (begin
               (mutex-acquire (scheduler-mutex s_0))
               (let ((others?_0
                      (if (scheduler-futures-head s_0)
                        (zero? (scheduler-capacity s_0))
                        #f)))
                 (begin
                   (mutex-release (scheduler-mutex s_0))
                   (if others?_0
                     (begin
                       (lock-acquire (future*-lock f_0))
                       (begin
                         (future-maybe-notify-stop f_0)
                         (let ((stop?_0 (future-stop? f_0)))
                           (begin
                             (set-future*-state! f_0 #f)
                             (let ((temp121_0 (not stop?_0)))
                               (let ((temp122_0
                                      (lambda ()
                                        (begin
                                          (|#%app|
                                           set-engine-thread-cell-state!
                                           #f)
                                          (unsafe-abort-current-continuation/no-wind
                                           future-scheduler-prompt-tag
                                           (void))))))
                                 (future-suspend.1 #f temp122_0 temp121_0 #f)))
                             (void)))))
                     (void))))))
           (void)))))))
(define scheduler-sync-for-shutdown.1
  (|#%name|
   scheduler-sync-for-shutdown
   (lambda (wait?34_0 s36_0 request37_0)
     (begin
       (mutex-acquire (scheduler-mutex s36_0))
       (let ((lst_0 (scheduler-workers s36_0)))
         (letrec*
          ((for-loop_0
            (|#%name|
             for-loop
             (lambda (lst_1)
               (if (pair? lst_1)
                 (let ((w_0 (unsafe-car lst_1)))
                   (let ((rest_0 (unsafe-cdr lst_1)))
                     (begin
                       (if (eq? (worker-state w_0) 'exited)
                         (void)
                         (begin
                           (if (eq? (worker-state w_0) 'exit-request)
                             (void)
                             (set-worker-state! w_0 request37_0))
                           (unsafe-vector*-set!
                            (worker-status-vec w_0)
                            16
                            #t)))
                       (for-loop_0 rest_0))))
                 (values))))))
          (for-loop_0 lst_0)))
       (void)
       (condition-broadcast (scheduler-cond s36_0))
       (mutex-release (scheduler-mutex s36_0))
       (if wait?34_0 (wait-for-workers s36_0 request37_0) (void))))))
(define wait-for-workers
  (lambda (s_0 request_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda ()
          (begin
            (mutex-acquire (scheduler-mutex s_0))
            (let ((done?_0
                   (let ((lst_0 (scheduler-workers s_0)))
                     (letrec*
                      ((for-loop_0
                        (|#%name|
                         for-loop
                         (lambda (result_0 lst_1)
                           (if (pair? lst_1)
                             (let ((w_0 (unsafe-car lst_1)))
                               (let ((rest_0 (unsafe-cdr lst_1)))
                                 (let ((result_1
                                        (let ((result_1
                                               (if (eq?
                                                    (worker-state w_0)
                                                    'exited)
                                                 #t
                                                 (if (eq?
                                                      request_0
                                                      'cust-request)
                                                   (let ((or-part_0
                                                          (eq?
                                                           (worker-state w_0)
                                                           'cust)))
                                                     (if or-part_0
                                                       or-part_0
                                                       (let ((or-part_1
                                                              (not
                                                               (worker-in-shut-down-custodian?
                                                                w_0))))
                                                         (if or-part_1
                                                           or-part_1
                                                           (tell-worker-in-foreign!
                                                            w_0
                                                            2)))))
                                                   (tell-worker-in-foreign!
                                                    w_0
                                                    3)))))
                                          (values result_1))))
                                   (if (if (not
                                            (let ((x_0 (list w_0)))
                                              (not result_1)))
                                         #t
                                         #f)
                                     (for-loop_0 result_1 rest_0)
                                     result_1))))
                             result_0)))))
                      (for-loop_0 #t lst_0)))))
              (begin
                (memory-order-acquire)
                (mutex-release (scheduler-mutex s_0))
                (if done?_0
                  (void)
                  (begin
                    (drain-async-callbacks$1)
                    (let ((app_0 sleep-this-place))
                      (|#%app|
                       app_0
                       (+ (current-inexact-monotonic-milliseconds) 1.0)))
                    (loop_0))))))))))
     (loop_0))))
(define worker-in-shut-down-custodian?
  (lambda (w_0)
    (let ((f_0 (unbox (worker-current-future-box w_0))))
      (if f_0
        (custodian-shut-down?/other-pthread* (future*-custodian f_0))
        #f))))
(define futures-sync-for-shutdown
  (lambda (process-exit?_0)
    (if (current-scheduler)
      (let ((temp123_0 (current-scheduler)))
        (let ((temp125_0 (not process-exit?_0)))
          (let ((temp123_1 temp123_0))
            (scheduler-sync-for-shutdown.1
             temp125_0
             temp123_1
             'cust-request))))
      (void))))
(define tell-worker-in-foreign!
  (lambda (w_0 new-state_0)
    (let ((state_0 (unsafe-vector*-ref (worker-status-vec w_0) 17)))
      (if (not state_0)
        #f
        (if (let ((or-part_0 (eqv? state_0 new-state_0)))
              (if or-part_0 or-part_0 (eqv? state_0 3)))
          #t
          (if (unsafe-vector*-cas!
               (worker-status-vec w_0)
               17
               state_0
               new-state_0)
            #t
            (tell-worker-in-foreign! w_0 new-state_0)))))))
(define future-start-foreign
  (lambda ()
    (let ((f_0 (1/current-future)))
      (if (if (future*? f_0)
            (if (not (future*-parallel f_0)) (in-future-thread?) #f)
            #f)
        (let ((w_0 (future*-worker f_0)))
          (begin
            (start-uninterruptible)
            (memory-order-release)
            (unsafe-vector*-set! (worker-status-vec w_0) 17 1)
            w_0))
        #f))))
(define future-end-foreign
  (lambda (w_0)
    (begin
      (if (unsafe-vector*-cas! (worker-status-vec w_0) 17 1 #f)
        (void)
        (future-end-foreign/slow w_0 void))
      (end-atomic/no-barrier-exit))))
(define future-end-foreign-after-reset
  (lambda ()
    (let ((f_0 (1/current-future)))
      (if (if (future*? f_0)
            (if (not (future*-parallel f_0)) (in-future-thread?) #f)
            #f)
        (let ((w_0 (future*-worker f_0)))
          (if (unsafe-vector*-ref (worker-status-vec w_0) 17)
            (future-end-foreign w_0)
            (void)))
        (void)))))
(define future-end-foreign/slow
  (lambda (w_0 before-exit_0)
    (if (unsafe-vector*-cas! (worker-status-vec w_0) 17 1 #f)
      (void)
      (if (unsafe-vector*-cas! (worker-status-vec w_0) 17 2 #f)
        (add-end-atomic-callback! expire-future-engine)
        (if (eqv? 3 (unsafe-vector*-ref (worker-status-vec w_0) 17))
          (begin
            (|#%app| before-exit_0)
            (|#%app| host:set-allocation-region! 0)
            (|#%app| (worker-exit w_0)))
          (future-end-foreign/slow w_0 before-exit_0))))))
(define mutex-acquire/shutdown-continues
  (lambda (m_0)
    (if (mutex-acquire m_0 #f)
      (void)
      (let ((w_0 (future-start-foreign)))
        (begin
          (mutex-acquire m_0)
          (if w_0
            (begin
              (if (unsafe-vector*-cas! (worker-status-vec w_0) 17 1 #f)
                (void)
                (future-end-foreign/slow w_0 (lambda () (mutex-release m_0))))
              (end-atomic/no-barrier-exit))
            (void)))))))
(define worker-check-in
  (lambda (w_0)
    (begin
      (unsafe-vector*-set! (worker-status-vec w_0) 16 #f)
      (if (eq? (worker-state w_0) 'cust-request)
        (begin (set-worker-state! w_0 'cust) (|#%app| wakeup-this-place))
        (void)))))
(define drain-async-callbacks$1
  (|#%name|
   drain-async-callbacks
   (lambda ()
     (let ((callbacks_0 (|#%app| host:poll-async-callbacks)))
       (begin
         (letrec*
          ((for-loop_0
            (|#%name|
             for-loop
             (lambda (lst_0)
               (if (pair? lst_0)
                 (let ((callback_0 (unsafe-car lst_0)))
                   (let ((rest_0 (unsafe-cdr lst_0)))
                     (begin
                       (if (box? callback_0)
                         (|#%app| (unbox callback_0))
                         (|#%app| callback_0))
                       (for-loop_0 rest_0))))
                 (values))))))
          (for-loop_0 callbacks_0))
         (void))))))
(define scheduler-add-thread-custodian-mapping!
  (lambda (s_0 ht_0)
    (let ((future-custodian_0
           (|#%name|
            future-custodian
            (lambda (f_0)
              (let ((or-part_0 (future*-custodian f_0)))
                (if or-part_0
                  or-part_0
                  (let ((p_0 (future*-parallel f_0)))
                    (if p_0
                      (let ((th_0 (parallel*-thread p_0)))
                        (if (1/thread? th_0)
                          (thread-representative-custodian th_0)
                          #f))
                      #f))))))))
      (let ((add!_0
             (|#%name|
              add!
              (lambda (c_0 v_0)
                (hash-set! ht_0 c_0 (cons v_0 (hash-ref ht_0 c_0 null)))))))
        (if s_0
          (begin
            (let ((lst_0 (scheduler-workers s_0)))
              (letrec*
               ((for-loop_0
                 (|#%name|
                  for-loop
                  (lambda (lst_1)
                    (if (pair? lst_1)
                      (let ((w_0 (unsafe-car lst_1)))
                        (let ((rest_0 (unsafe-cdr lst_1)))
                          (begin
                            (let ((f_0
                                   (unbox (worker-current-future-box w_0))))
                              (if f_0
                                (let ((c_0 (future-custodian_0 f_0)))
                                  (if c_0
                                    (add!_0 c_0 (worker-pthread w_0))
                                    (void)))
                                (void)))
                            (for-loop_0 rest_0))))
                      (values))))))
               (for-loop_0 lst_0)))
            (void)
            (letrec*
             ((loop_0
               (|#%name|
                loop
                (lambda (f_0)
                  (if f_0
                    (let ((c_0 (future-custodian_0 f_0)))
                      (begin
                        (if c_0 (add!_0 c_0 f_0) (void))
                        (loop_0 (future*-next f_0))))
                    (void))))))
             (loop_0 (scheduler-futures-head s_0))))
          (void))))))
(define 1/reset-future-logs-for-tracing!
  (|#%name|
   reset-future-logs-for-tracing!
   (lambda ()
     (begin (start-atomic) (begin0 (flush-future-log) (end-atomic))))))
(define 1/mark-future-trace-end!
  (|#%name|
   mark-future-trace-end!
   (lambda () (log-future.1 #f #f #f unsafe-undefined 'stop-trace #f))))
(define on-transition-to-unfinished
  (lambda ()
    (let ((me-f_0 (1/current-future)))
      (if (if me-f_0 (in-future-thread?) #f)
        (|#%app| wakeup-this-place)
        (void)))))
(define wakeup-this-place (lambda () (void)))
(define sleep-this-place (lambda (timeout-at_0) (void)))
(define ensure-place-wakeup-handle (lambda () (void)))
(define set-place-future-procs!
  (lambda (wakeup_0 sleep*_0 ensure_0)
    (begin
      (set! wakeup-this-place wakeup_0)
      (set! sleep-this-place sleep*_0)
      (set! ensure-place-wakeup-handle ensure_0))))
(define effect_2452
  (begin (void (set-future-block! future-block future-unblock)) (void)))
(define effect_2841
  (begin
    (void
     (set-custodian-future-callbacks!
      futures-sync-for-shutdown
      scheduler-add-thread-custodian-mapping!))
    (void)))
(define effect_2405
  (begin
    (void
     (set-future->thread!
      (lambda (f_0)
        (let ((p_0 (future*-parallel f_0)))
          (if p_0 (parallel*-thread p_0) #f)))
      future-swapping-out?))
    (void)))
(define effect_2407
  (begin (void (set! future-can-take-lock? future*-parallel)) (void)))
(define call-in-main-thread
  (lambda (thunk_0)
    (call-in-new-main-thread
     (lambda ()
       (begin
         (set-place-host-roots!
          initial-place
          (|#%app| host:current-place-roots))
         (|#%app| thunk_0))))))
(define call-in-another-main-thread
  (lambda (c_0 thunk_0)
    (begin
      (make-another-initial-thread-group)
      (set-root-custodian! c_0)
      (init-system-idle-evt!)
      (init-future-place!)
      (init-schedule-counters!)
      (init-sync-place!)
      (call-in-new-main-thread thunk_0))))
(define call-in-new-main-thread
  (lambda (thunk_0)
    (begin
      (make-initial-thread thunk_0)
      (|#%app|
       call-with-engine-completion
       (lambda (done_0) (poll-and-select-thread! 0))))))
(define cell.1$3 (unsafe-make-place-local 0))
(define cell.2$1 (unsafe-make-place-local 0))
(define cell.3 (unsafe-make-place-local 0))
(define init-schedule-counters!
  (lambda ()
    (begin
      (unsafe-place-local-set! cell.1$3 0)
      (unsafe-place-local-set! cell.2$1 0)
      (unsafe-place-local-set! cell.3 0))))
(define exit-if-root-thread-dead
  (lambda ()
    (if (is-thread-dead? (unsafe-place-local-ref cell.1$1))
      (force-exit 0)
      (void))))
(define poll-and-select-thread!
  (let ((poll-and-select-thread!_0
         (|#%name|
          poll-and-select-thread!
          (lambda (leftover-ticks2_0 pending-callbacks1_0)
            (begin
              (exit-if-root-thread-dead)
              (let ((callbacks_0
                     (if (null? pending-callbacks1_0)
                       (|#%app| host:poll-async-callbacks)
                       pending-callbacks1_0)))
                (let ((poll-now?_0 (<= leftover-ticks2_0 0)))
                  (begin
                    (|#%app| host:poll-will-executors)
                    (begin
                      (poll-custodian-will-executor)
                      (begin
                        (poll-parallel-thread-will-executor)
                        (begin
                          (if poll-now?_0 (check-external-events) (void))
                          (begin
                            (call-pre-poll-external-callbacks)
                            (begin
                              (|#%app| check-place-activity callbacks_0)
                              (begin
                                (if (check-queued-custodian-shutdown)
                                  (exit-if-root-thread-dead)
                                  (void))
                                (begin
                                  (flush-future-log)
                                  (let ((run-callbacks-in-new-thread_0
                                         (|#%name|
                                          run-callbacks-in-new-thread
                                          (lambda (callbacks_1)
                                            (let ((remaining-callbacks_0
                                                   (make-thread-or-run-callbacks
                                                    callbacks_1)))
                                              (poll-and-select-thread!
                                               TICKS
                                               remaining-callbacks_0))))))
                                    (if (all-threads-poll-done?)
                                      (if (not (null? callbacks_0))
                                        (run-callbacks-in-new-thread_0
                                         callbacks_0)
                                        (if (if (not poll-now?_0)
                                              (check-external-events)
                                              #f)
                                          (poll-and-select-thread!
                                           TICKS
                                           callbacks_0)
                                          (let ((cond-val_0 (try-post-idle)))
                                            (if cond-val_0
                                              (if (null? cond-val_0)
                                                (select-thread!
                                                 leftover-ticks2_0
                                                 cond-val_0)
                                                (run-callbacks-in-new-thread_0
                                                 cond-val_0))
                                              (begin
                                                (process-sleep)
                                                (poll-and-select-thread!
                                                 0
                                                 callbacks_0))))))
                                      (select-thread!
                                       (if poll-now?_0 TICKS leftover-ticks2_0)
                                       callbacks_0))))))))))))))))))
    (case-lambda
     ((leftover-ticks_0) (poll-and-select-thread!_0 leftover-ticks_0 null))
     ((leftover-ticks_0 pending-callbacks1_0)
      (poll-and-select-thread!_0 leftover-ticks_0 pending-callbacks1_0)))))
(define select-thread!
  (lambda (leftover-ticks_0 callbacks_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (g_0 callbacks_1 none-k_0)
          (let ((child_0 (thread-group-next! g_0)))
            (if (not child_0)
              (|#%app| none-k_0 callbacks_1)
              (if (1/thread? child_0)
                (swap-in-thread child_0 leftover-ticks_0 callbacks_1)
                (loop_0
                 child_0
                 callbacks_1
                 (lambda (callbacks_2)
                   (loop_0 g_0 none-k_0 callbacks_2))))))))))
     (loop_0 (unsafe-place-local-ref cell.1) callbacks_0 maybe-done))))
(define swap-in-thread
  (lambda (t_0 leftover-ticks_0 callbacks_0)
    (begin
      (current-thread/in-racket t_0)
      (let ((e_0 (thread-engine t_0)))
        (begin
          (clear-sched-info! t_0)
          (1/current-future (thread-future t_0))
          (set-place-current-thread! (unsafe-place-local-ref cell.1$2) t_0)
          (unsafe-place-local-set!
           cell.3
           (add1 (unsafe-place-local-ref cell.3)))
          (run-callbacks-in-engine e_0 callbacks_0 t_0 leftover-ticks_0))))))
(define clear-sched-info!
  (lambda (t_0)
    (let ((sched-info_0 (thread-sched-info t_0)))
      (if sched-info_0
        (begin
          (set-thread-sched-info! t_0 #f)
          (if (schedule-info-repoll? sched-info_0)
            (thread-poll-not-done! t_0)
            (void)))
        (void)))))
(define current-thread-now-running!
  (lambda () (set-thread-engine! (current-thread/in-racket) 'running)))
(define swap-in-engine
  (lambda (e_0 t_0 leftover-ticks_0)
    (letrec*
     ((loop_0
       (|#%name|
        loop
        (lambda (e_1 prefix_0)
          (begin
            (let ((r_0 (thread-memory-region t_0)))
              (if (eqv? r_0 0)
                (void)
                (|#%app| host:set-allocation-region! r_0)))
            (|#%app|
             e_1
             TICKS
             prefix_0
             (lambda (e_2 results_0 remaining-ticks_0)
               (begin
                 (if (eqv? (thread-memory-region t_0) 0)
                   (void)
                   (|#%app| host:set-allocation-region! 0))
                 (if (not e_2)
                   (begin
                     (thread-maybe-set-results! t_0 results_0)
                     (accum-cpu-time! t_0 #t)
                     (set-thread-future! t_0 #f)
                     (current-thread/in-racket #f)
                     (set-place-current-thread!
                      (unsafe-place-local-ref cell.1$2)
                      #f)
                     (1/current-future #f)
                     (if (in-atomic-mode?)
                       (begin
                         (abort-atomic)
                         (|#%app|
                          host:internal-error
                          "terminated in atomic mode!"))
                       (void))
                     (flush-end-atomic-callbacks!)
                     (thread-dead! t_0)
                     (poll-and-select-thread!
                      (- leftover-ticks_0 (- TICKS remaining-ticks_0))))
                   (if (not-atomic-mode?)
                     (begin
                       (flush-end-atomic-callbacks!)
                       (let ((new-leftover-ticks_0
                              (-
                               leftover-ticks_0
                               (- TICKS remaining-ticks_0))))
                         (begin
                           (accum-cpu-time! t_0 (<= new-leftover-ticks_0 0))
                           (set-thread-future! t_0 (1/current-future))
                           (1/current-future #f)
                           (set-place-current-thread!
                            (unsafe-place-local-ref cell.1$2)
                            #f)
                           (if (eq? (thread-engine t_0) 'done)
                             (void)
                             (set-thread-engine! t_0 e_2))
                           (current-thread/in-racket #f)
                           (poll-and-select-thread! new-leftover-ticks_0))))
                     (begin
                       (add-end-atomic-callback! engine-timeout)
                       (loop_0 e_2 check-for-atomic-timeout))))))))))))
     (loop_0 e_0 check-break-prefix))))
(define check-break-prefix
  (lambda ()
    (begin
      (current-thread-now-running!)
      (1/check-for-break)
      (check-for-atomic-timeout))))
(define check-for-atomic-timeout
  (lambda ()
    (if (unsafe-place-local-ref cell.4)
      (if (let ((app_0 (unsafe-place-local-ref cell.5)))
            (eq? app_0 (current-atomic)))
        (|#%app| (unsafe-place-local-ref cell.4) #f)
        (void))
      (void))))
(define maybe-done
  (lambda (callbacks_0)
    (if (pair? callbacks_0)
      (let ((remaining-callbacks_0 (make-thread-or-run-callbacks callbacks_0)))
        (poll-and-select-thread! 0 remaining-callbacks_0))
      (if (if (not (sandman-any-sleepers?)) (not (any-idle-waiters?)) #f)
        (if (let ((or-part_0
                   (1/thread-running? (unsafe-place-local-ref cell.1$1))))
              (if or-part_0 or-part_0 (|#%app| any-running-parallel-threads?)))
          (begin (process-sleep) (poll-and-select-thread! 0))
          (let ((callbacks_1 (|#%app| host:poll-async-callbacks)))
            (if (pair? callbacks_1) (maybe-done callbacks_1) (void))))
        (poll-and-select-thread! 0)))))
(define check-external-events
  (lambda ()
    (let ((did?_0 #f))
      (begin
        (let ((thread-wakeup_0
               (lambda (t_0)
                 (begin
                   (if t_0 (thread-reschedule! t_0) (void))
                   (set! did?_0 #t)))))
          (|#%app| (sandman-do-poll the-sandman) thread-wakeup_0))
        (if did?_0 (thread-did-work!) (void))
        did?_0))))
(define run-callbacks-in-engine
  (lambda (e_0 callbacks_0 t_0 leftover-ticks_0)
    (if (null? callbacks_0)
      (swap-in-engine e_0 t_0 leftover-ticks_0)
      (let ((done?_0 #f))
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda (e_1 callbacks_1)
              (begin
                (let ((r_0 (thread-memory-region t_0)))
                  (if (eqv? r_0 0)
                    (void)
                    (|#%app| host:set-allocation-region! r_0)))
                (|#%app|
                 e_1
                 TICKS
                 (if (pair? callbacks_1)
                   (lambda ()
                     (begin
                       (current-thread-now-running!)
                       (run-callbacks callbacks_1)
                       (set! done?_0 #t)
                       (engine-block)))
                   void)
                 (lambda (e_2 result_0 remaining_0)
                   (begin
                     (if (eqv? (thread-memory-region t_0) 0)
                       (void)
                       (|#%app| host:set-allocation-region! 0))
                     (if e_2
                       (void)
                       (|#%app|
                        host:internal-error
                        "thread ended while it should run callbacks atomically"))
                     (if done?_0
                       (swap-in-engine e_2 t_0 leftover-ticks_0)
                       (loop_0 e_2 null))))))))))
         (loop_0 e_0 callbacks_0))))))
(define run-callbacks
  (lambda (callbacks_0)
    (begin
      (start-atomic)
      (letrec*
       ((for-loop_0
         (|#%name|
          for-loop
          (lambda (lst_0)
            (if (pair? lst_0)
              (let ((callback_0 (unsafe-car lst_0)))
                (let ((rest_0 (unsafe-cdr lst_0)))
                  (begin
                    (if (box? callback_0)
                      (|#%app| (unbox callback_0))
                      (|#%app| callback_0))
                    (for-loop_0 rest_0))))
              (values))))))
       (for-loop_0 callbacks_0))
      (void)
      (end-atomic/no-barrier-exit))))
(define make-thread-or-run-callbacks
  (lambda (callbacks_0)
    (if (andmap_2814 box? callbacks_0)
      (begin
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_0)
              (if (pair? lst_0)
                (let ((callback_0 (unsafe-car lst_0)))
                  (let ((rest_0 (unsafe-cdr lst_0)))
                    (begin (|#%app| (unbox callback_0)) (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 callbacks_0))
        (void)
        null)
      (begin
        (let ((temp4_0 (lambda () (void))))
          (do-make-thread.1
           #t
           unsafe-undefined
           #f
           #f
           #f
           unsafe-undefined
           #t
           #f
           void
           'callbacks
           temp4_0))
        callbacks_0))))
(define all-threads-poll-done?
  (lambda ()
    (let ((app_0 (hash-count (unsafe-place-local-ref cell.3$1))))
      (= app_0 (unsafe-place-local-ref cell.2)))))
(define process-sleep
  (lambda ()
    (let ((ts_0
           (thread-group-all-threads (unsafe-place-local-ref cell.1) null)))
      (let ((sleeping-exts_0 (sandman-sleepers-external-events)))
        (let ((exts_0
               (letrec*
                ((for-loop_0
                  (|#%name|
                   for-loop
                   (lambda (exts_0 lst_0)
                     (if (pair? lst_0)
                       (let ((t_0 (unsafe-car lst_0)))
                         (let ((rest_0 (unsafe-cdr lst_0)))
                           (let ((exts_1
                                  (let ((exts_1
                                         (let ((sched-info_0
                                                (thread-sched-info t_0)))
                                           (let ((t-exts_0
                                                  (if sched-info_0
                                                    (schedule-info-exts
                                                     sched-info_0)
                                                    #f)))
                                             (|#%app|
                                              (sandman-do-merge-external-event-sets
                                               the-sandman)
                                              exts_0
                                              t-exts_0)))))
                                    (values exts_1))))
                             (for-loop_0 exts_1 rest_0))))
                       exts_0)))))
                (for-loop_0 sleeping-exts_0 ts_0))))
          (begin
            (|#%app| (sandman-do-sleep the-sandman) exts_0)
            (thread-did-work!)))))))
(define try-post-idle
  (lambda ()
    (if (not (|#%app| any-running-parallel-threads?))
      (let ((callbacks_0 (|#%app| host:poll-async-callbacks)))
        (if (null? callbacks_0)
          (if (post-idle) (begin (thread-did-work!) null) #f)
          callbacks_0))
      #f)))
(define accum-cpu-time!
  (lambda (t_0 timeout?_0)
    (if (not timeout?_0)
      (let ((n_0 (unsafe-place-local-ref cell.2$1)))
        (begin
          (unsafe-place-local-set! cell.2$1 (add1 n_0))
          (if (= n_0 100) (accum-cpu-time! t_0 #t) (void))))
      (let ((start_0 (unsafe-place-local-ref cell.1$3)))
        (let ((now_0 (|#%app| current-process-milliseconds$1)))
          (begin
            (unsafe-place-local-set! cell.1$3 now_0)
            (unsafe-place-local-set! cell.2$1 0)
            (set-thread-cpu-time!
             t_0
             (let ((app_0 (thread-cpu-time t_0)))
               (+ app_0 (- now_0 start_0))))))))))
(define cell.4 (unsafe-make-place-local #f))
(define cell.5 (unsafe-make-place-local #f))
(define set-atomic-timeout-callback!
  (lambda (cb_0)
    (begin0
      (unsafe-place-local-ref cell.4)
      (unsafe-place-local-set! cell.5 (current-atomic))
      (unsafe-place-local-set! cell.4 cb_0))))
(define effect_2656
  (begin
    (void
     (let ((proc_0
            (lambda ()
              (if (unsafe-place-local-ref cell.4)
                (if (let ((app_0 (unsafe-place-local-ref cell.5)))
                      (eq? app_0 (current-atomic)))
                  (begin (|#%app| (unsafe-place-local-ref cell.4) #t) #t)
                  #f)
                #f))))
       (set! force-atomic-timeout-callback proc_0)))
    (void)))
(define check-place-activity void)
(define any-running-parallel-threads? (lambda () #f))
(define set-check-place-activity!
  (lambda (proc_0 running-parallel?_0)
    (begin
      (set! check-place-activity proc_0)
      (set! any-running-parallel-threads? running-parallel?_0))))
(define finish_2553
  (make-struct-type-install-properties
   '(alarm-evt)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (e_0 ctx_0)
        (let ((msecs_0 (alarm-evt-msecs e_0)))
          (let ((monotonic?_0 (alarm-evt-monotonic e_0)))
            (let ((current-ms_0
                   (if monotonic?_0
                     current-inexact-monotonic-milliseconds
                     current-inexact-milliseconds)))
              (if (>= (|#%app| current-ms_0) msecs_0)
                (values (list e_0) #f)
                (begin
                  (schedule-info-add-timeout-at!
                   (poll-ctx-sched-info ctx_0)
                   (if monotonic?_0
                     msecs_0
                     (let ((app_0 (current-inexact-monotonic-milliseconds)))
                       (+ app_0 (- msecs_0 (current-inexact-milliseconds))))))
                  (values #f e_0))))))))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'alarm-evt))
(define struct:alarm-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'alarm-evt
   #f
   (|#%nongenerative-uid| alarm-evt)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_2553 'proc)
   (finish_2553 'arity)
   #f
   |#%system-inspector|))
(define effect_2822 (finish_2553 struct:alarm-evt))
(define alarm-evt1.1
  (|#%name|
   alarm-evt
   (record-constructor
    (make-record-constructor-descriptor struct:alarm-evt #f #f))))
(define alarm-evt?_2440
  (|#%name| alarm-evt? (record-predicate struct:alarm-evt)))
(define alarm-evt?
  (|#%name|
   alarm-evt?
   (lambda (v)
     (if (alarm-evt?_2440 v)
       #t
       ($value
        (if (impersonator? v) (alarm-evt?_2440 (impersonator-val v)) #f))))))
(define alarm-evt-msecs_2883
  (|#%name| alarm-evt-msecs (record-accessor struct:alarm-evt 0)))
(define alarm-evt-msecs
  (|#%name|
   alarm-evt-msecs
   (lambda (s)
     (if (alarm-evt?_2440 s)
       (alarm-evt-msecs_2883 s)
       ($value
        (impersonate-ref alarm-evt-msecs_2883 struct:alarm-evt 0 s 'msecs))))))
(define alarm-evt-monotonic_2115
  (|#%name| alarm-evt-monotonic (record-accessor struct:alarm-evt 1)))
(define alarm-evt-monotonic
  (|#%name|
   alarm-evt-monotonic
   (lambda (s)
     (if (alarm-evt?_2440 s)
       (alarm-evt-monotonic_2115 s)
       ($value
        (impersonate-ref
         alarm-evt-monotonic_2115
         struct:alarm-evt
         1
         s
         'monotonic))))))
(define create-alarm-evt
  (let ((create-alarm-evt_0
         (|#%name|
          create-alarm-evt
          (lambda (msecs3_0 monotonic?2_0)
            (begin
              (if (real? msecs3_0)
                (void)
                (raise-argument-error 'create-alarm-evt "real?" msecs3_0))
              (alarm-evt1.1 msecs3_0 monotonic?2_0))))))
    (case-lambda
     ((msecs_0) (create-alarm-evt_0 msecs_0 #f))
     ((msecs_0 monotonic?2_0) (create-alarm-evt_0 msecs_0 monotonic?2_0)))))
(define 1/call-in-nested-thread
  (let ((call-in-nested-thread_0
         (|#%name|
          call-in-nested-thread
          (lambda (thunk2_0 cust1_0)
            (let ((cust_0
                   (if (eq? cust1_0 unsafe-undefined)
                     (1/current-custodian)
                     cust1_0)))
              (begin
                (if (if (procedure? thunk2_0)
                      (procedure-arity-includes? thunk2_0 0)
                      #f)
                  (void)
                  (raise-argument-error
                   'call-in-nested-thread
                   "(procedure-arity-includes/c 0)"
                   thunk2_0))
                (begin
                  (if (1/custodian? cust_0)
                    (void)
                    (raise-argument-error
                     'call-in-nested-thread
                     "custodian?"
                     cust_0))
                  (let ((init-break-cell_0 (inheritable-break-enabled-cell)))
                    (let ((nested-lock-region_0 (nested-thread-lock-region)))
                      (let ((result_0 #f))
                        (let ((result-kind_0 #f))
                          (let ((ready-sema_0 (1/make-semaphore)))
                            (let ((t_0 #f))
                              (begin
                                (set! t_0
                                  (with-continuation-mark*
                                   push-authentic
                                   break-enabled-key
                                   (make-thread-cell #f)
                                   (let ((temp5_0
                                          (lambda ()
                                            (begin
                                              (1/semaphore-wait ready-sema_0)
                                              (let ((with-handlers-predicate7_0
                                                     (|#%name|
                                                      with-handlers-predicate7
                                                      (lambda (x_0) #t))))
                                                (let ((with-handlers-handler8_0
                                                       (|#%name|
                                                        with-handlers-handler8
                                                        (lambda (x_0)
                                                          (begin
                                                            (set! result-kind_0
                                                              'exn)
                                                            (set! result_0
                                                              x_0))))))
                                                  (let ((bpz_0
                                                         (continuation-mark-set-first
                                                          #f
                                                          break-enabled-key)))
                                                    (call-handled-body
                                                     bpz_0
                                                     (lambda (e_0)
                                                       (select-handler/no-breaks
                                                        e_0
                                                        bpz_0
                                                        (list
                                                         (cons
                                                          with-handlers-predicate7_0
                                                          with-handlers-handler8_0))))
                                                     (lambda ()
                                                       (with-continuation-mark*
                                                        authentic
                                                        break-enabled-key
                                                        init-break-cell_0
                                                        (begin
                                                          (set! result_0
                                                            (call-with-continuation-barrier
                                                             (lambda ()
                                                               (call-with-values
                                                                (lambda ()
                                                                  (call-with-continuation-prompt
                                                                   thunk2_0
                                                                   (default-continuation-prompt-tag)
                                                                   (lambda (thunk_0)
                                                                     (abort-current-continuation
                                                                      (default-continuation-prompt-tag)
                                                                      thunk_0))))
                                                                list))))
                                                          (begin
                                                            (start-atomic)
                                                            (begin0
                                                              (begin
                                                                (set! result-kind_0
                                                                  'value)
                                                                (thread-dead!
                                                                 t_0))
                                                              (end-atomic)))
                                                          (thread-engine-block))))))))))))
                                     (do-make-thread.1
                                      #f
                                      unsafe-undefined
                                      cust_0
                                      #f
                                      #f
                                      unsafe-undefined
                                      #t
                                      #f
                                      void
                                      'call-in-nested-thread
                                      temp5_0))))
                                (begin
                                  (start-atomic)
                                  (begin
                                    (begin0
                                      (begin
                                        (set-thread-nested-lock-region!
                                         t_0
                                         nested-lock-region_0)
                                        (let ((app_0
                                               (current-thread/in-racket)))
                                          (set-thread-forward-break-to!
                                           app_0
                                           t_0)))
                                      (end-atomic))
                                    (begin
                                      (1/semaphore-post ready-sema_0)
                                      (let ((pending-break_0
                                             (letrec*
                                              ((loop_0
                                                (|#%name|
                                                 loop
                                                 (lambda (t_1 pending-break_0)
                                                   (begin
                                                     (1/thread-wait t_1)
                                                     (let ((next-pending-break_0
                                                            (break-max
                                                             pending-break_0
                                                             (thread-pending-break
                                                              t_1))))
                                                       (let ((sub-t_0
                                                              (thread-forward-break-to
                                                               t_1)))
                                                         (if sub-t_0
                                                           (loop_0
                                                            sub-t_0
                                                            next-pending-break_0)
                                                           next-pending-break_0))))))))
                                              (loop_0 t_0 #f))))
                                        (begin
                                          (start-atomic)
                                          (begin0
                                            (set-thread-forward-break-to!
                                             (current-thread/in-racket)
                                             #f)
                                            (end-atomic))
                                          (with-continuation-mark*
                                           push-authentic
                                           break-enabled-key
                                           (make-thread-cell #f)
                                           (begin
                                             (if pending-break_0
                                               (1/break-thread
                                                (1/current-thread)
                                                (if (eq?
                                                     pending-break_0
                                                     'break)
                                                  #f
                                                  pending-break_0))
                                               (void))
                                             (if (eq? result-kind_0 'exn)
                                               (raise result_0)
                                               (void))
                                             (if (eq? result-kind_0 'value)
                                               (void)
                                               (raise
                                                (|#%app|
                                                 exn:fail
                                                 "call-in-nested-thread: the thread was killed, or it exited via the default error escape handler"
                                                 (current-continuation-marks))))))
                                          (1/check-for-break)
                                          (apply
                                           values
                                           result_0))))))))))))))))))))
    (|#%name|
     call-in-nested-thread
     (case-lambda
      ((thunk_0) (call-in-nested-thread_0 thunk_0 unsafe-undefined))
      ((thunk_0 cust1_0) (call-in-nested-thread_0 thunk_0 cust1_0))))))
(define 1/continuation-marks
  (let ((continuation-marks_0
         (|#%name|
          continuation-marks
          (lambda (k2_0 prompt-tag1_0)
            (let ((prompt-tag_0
                   (if (eq? prompt-tag1_0 unsafe-undefined)
                     (default-continuation-prompt-tag)
                     prompt-tag1_0)))
              (begin
                (if (let ((or-part_0 (not k2_0)))
                      (if or-part_0
                        or-part_0
                        (let ((or-part_1 (continuation? k2_0)))
                          (if or-part_1 or-part_1 (1/thread? k2_0)))))
                  (void)
                  (raise-argument-error
                   'continuation-marks
                   "(or/c continuation? thread? #f)"
                   k2_0))
                (if (continuation-prompt-tag? prompt-tag_0)
                  (void)
                  (raise-argument-error
                   'continuation-marks
                   "continuation-prompt-tag?"
                   prompt-tag_0))
                (if (1/thread? k2_0)
                  (let ((e_0 (thread-engine k2_0)))
                    (if (eq? e_0 'done)
                      (|#%app| host:continuation-marks #f prompt-tag_0)
                      (if (eq? e_0 'running)
                        (current-continuation-marks prompt-tag_0)
                        (|#%app| host:continuation-marks e_0 prompt-tag_0))))
                  (|#%app| host:continuation-marks k2_0 prompt-tag_0))))))))
    (|#%name|
     continuation-marks
     (case-lambda
      ((k_0) (continuation-marks_0 k_0 unsafe-undefined))
      ((k_0 prompt-tag1_0) (continuation-marks_0 k_0 prompt-tag1_0))))))
(define current-future$1
  (|#%name| current-future (lambda () (currently-running-future))))
(define 1/choice-evt
  (|#%name|
   choice-evt
   (lambda args_0
     (begin
       (letrec*
        ((for-loop_0
          (|#%name|
           for-loop
           (lambda (lst_0)
             (if (pair? lst_0)
               (let ((arg_0 (unsafe-car lst_0)))
                 (let ((rest_0 (unsafe-cdr lst_0)))
                   (begin
                     (if (1/evt? arg_0)
                       (void)
                       (raise-argument-error 'choice-evt "evt?" arg_0))
                     (for-loop_0 rest_0))))
               (values))))))
        (for-loop_0 args_0))
       (void)
       (choice-evt11.1 args_0)))))
(define 1/wrap-evt
  (|#%name|
   wrap-evt
   (lambda (evt_0 proc_0)
     (begin
       (if (1/evt? evt_0) (void) (raise-argument-error 'wrap-evt "evt?" evt_0))
       (if (procedure? proc_0)
         (void)
         (raise-argument-error 'wrap-evt "procedure?" proc_0))
       (wrap-evt7.1 evt_0 proc_0)))))
(define 1/handle-evt
  (|#%name|
   handle-evt
   (lambda (evt_0 proc_0)
     (begin
       (if (1/evt? evt_0)
         (void)
         (raise-argument-error 'handle-evt "evt?" evt_0))
       (if (procedure? proc_0)
         (void)
         (raise-argument-error 'handle-evt "procedure?" proc_0))
       (handle-evt8.1 evt_0 proc_0)))))
(define 1/handle-evt?
  (|#%name|
   handle-evt?
   (lambda (evt_0)
     (begin
       (if (1/evt? evt_0)
         (void)
         (raise-argument-error 'handle-evt? "evt?" evt_0))
       (letrec*
        ((loop_0
          (|#%name|
           loop
           (lambda (evt_1)
             (let ((or-part_0 (handle-evt?$1 evt_1)))
               (if or-part_0
                 or-part_0
                 (if (choice-evt? evt_1)
                   (let ((lst_0 (choice-evt-evts evt_1)))
                     (letrec*
                      ((for-loop_0
                        (|#%name|
                         for-loop
                         (lambda (result_0 lst_1)
                           (if (pair? lst_1)
                             (let ((evt_2 (unsafe-car lst_1)))
                               (let ((rest_0 (unsafe-cdr lst_1)))
                                 (let ((result_1
                                        (let ((result_1 (loop_0 evt_2)))
                                          (values result_1))))
                                   (if (if (not
                                            (let ((x_0 (list evt_2)))
                                              result_1))
                                         #t
                                         #f)
                                     (for-loop_0 result_1 rest_0)
                                     result_1))))
                             result_0)))))
                      (for-loop_0 #f lst_0)))
                   #f)))))))
        (loop_0 evt_0))))))
(define guard-evt
  (lambda (proc_0)
    (begin
      (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 0) #f)
        (void)
        (raise-argument-error
         'guard-evt
         "(procedure-arity-includes/c 0)"
         proc_0))
      (poll-guard-evt10.1 (lambda (poll?_0) (|#%app| proc_0))))))
(define 1/poll-guard-evt
  (|#%name|
   poll-guard-evt
   (lambda (proc_0)
     (begin
       (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 1) #f)
         (void)
         (raise-argument-error
          'poll-guard-evt
          "(procedure-arity-includes/c 1)"
          proc_0))
       (poll-guard-evt10.1 proc_0)))))
(define 1/nack-guard-evt
  (|#%name|
   nack-guard-evt
   (lambda (proc_0)
     (begin
       (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 1) #f)
         (void)
         (raise-argument-error
          'nack-guard-evt
          "(procedure-arity-includes/c 1)"
          proc_0))
       (let ((self_0 #f))
         (begin
           (set! self_0
             (poll-guard-evt10.1
              (lambda (poll?_0)
                (let ((s_0 (1/make-semaphore)))
                  (control-state-evt9.1
                   (poll-guard-evt10.1
                    (lambda (poll?_1)
                      (let ((v_0
                             (|#%app|
                              proc_0
                              (1/wrap-evt (semaphore-peek-evt3.1 s_0) void))))
                        (if (1/evt? v_0)
                          v_0
                          (1/wrap-evt the-always-evt (lambda (a_0) self_0))))))
                   values
                   void
                   (lambda () (1/semaphore-post s_0))
                   void)))))
           self_0))))))
(define 1/semaphore-peek-evt
  (|#%name|
   semaphore-peek-evt
   (lambda (s_0)
     (begin
       (if (1/semaphore? s_0)
         (void)
         (raise-argument-error 'semaphore-peek-evt "semaphore?" s_0))
       (semaphore-peek-evt3.1 s_0)))))
(define 1/semaphore-wait/enable-break
  (|#%name|
   semaphore-wait/enable-break
   (lambda (s_0)
     (begin
       (if (1/semaphore? s_0)
         (void)
         (raise-argument-error 'semaphore-wait/enable-break "semaphore?" s_0))
       (1/sync/enable-break s_0)
       (void)))))
(define do-call-with-semaphore.1
  (|#%name|
   do-call-with-semaphore
   (lambda (enable-break?1_0 who3_0 s4_0 proc5_0 try-fail6_0 args7_0)
     (begin
       (if (1/semaphore? s4_0)
         (void)
         (raise-argument-error who3_0 "semaphore?" s4_0))
       (begin
         (if (procedure? proc5_0)
           (void)
           (raise-argument-error who3_0 "procedure?" proc5_0))
         (begin
           (if (let ((or-part_0 (not try-fail6_0)))
                 (if or-part_0
                   or-part_0
                   (if (procedure? try-fail6_0)
                     (procedure-arity-includes? try-fail6_0 0)
                     #f)))
             (void)
             (raise-argument-error
              who3_0
              "(or/c (procedure-arity-includes/c 0) #f)"
              try-fail6_0))
           (let ((breaks-on?_0
                  (if enable-break?1_0 enable-break?1_0 (break-enabled))))
             (let ((results_0 #t))
               (begin
                 (dynamic-wind
                  (lambda ()
                    (if try-fail6_0
                      (set! results_0 (1/semaphore-try-wait? s4_0))
                      (if breaks-on?_0
                        (1/semaphore-wait/enable-break s4_0)
                        (1/semaphore-wait s4_0))))
                  (lambda ()
                    (if results_0
                      (call-with-continuation-barrier
                       (lambda ()
                         (set! results_0
                           (call-with-values
                            (lambda () (apply proc5_0 args7_0))
                            list))))
                      (void)))
                  (lambda () (if results_0 (1/semaphore-post s4_0) (void))))
                 (if results_0
                   (apply values results_0)
                   (|#%app| try-fail6_0)))))))))))
(define 1/call-with-semaphore
  (let ((call-with-semaphore_0
         (|#%name|
          call-with-semaphore
          (lambda (s10_0 proc11_0 try-fail9_0 new-rest_0)
            (do-call-with-semaphore.1
             #f
             'call-with-semaphore
             s10_0
             proc11_0
             try-fail9_0
             new-rest_0)))))
    (|#%name|
     call-with-semaphore
     (case-lambda
      ((s_0 proc_0) (call-with-semaphore_0 s_0 proc_0 #f null))
      ((s_0 proc_0 try-fail9_0 . args_0)
       (call-with-semaphore_0 s_0 proc_0 try-fail9_0 args_0))))))
(define 1/call-with-semaphore/enable-break
  (let ((call-with-semaphore/enable-break_0
         (|#%name|
          call-with-semaphore/enable-break
          (lambda (s13_0 proc14_0 try-fail12_0 new-rest_0)
            (do-call-with-semaphore.1
             #t
             'call-with-semaphore/enable-break
             s13_0
             proc14_0
             try-fail12_0
             new-rest_0)))))
    (|#%name|
     call-with-semaphore/enable-break
     (case-lambda
      ((s_0 proc_0) (call-with-semaphore/enable-break_0 s_0 proc_0 #f null))
      ((s_0 proc_0 try-fail12_0 . args_0)
       (call-with-semaphore/enable-break_0 s_0 proc_0 try-fail12_0 args_0))))))
(define finish_2875
  (make-struct-type-install-properties
   '(will-executor)
   2
   0
   #f
   (list
    (cons prop:authentic #t)
    (cons
     1/prop:evt
     (lambda (we_0)
       (wrap-evt7.1
        (semaphore-peek-evt3.1 (will-executor-sema we_0))
        (lambda (v_0) we_0))))
    (cons host:prop:unsafe-authentic-override #t))
   (current-inspector)
   #f
   '(0 1)
   #f
   'will-executor))
(define struct:will-executor
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'will-executor
   #f
   (|#%nongenerative-uid| will-executor)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_2875 'proc)
   (finish_2875 'arity)
   #f
   |#%system-inspector|))
(define effect_2170 (finish_2875 struct:will-executor))
(define will-executor1.1
  (|#%name|
   will-executor
   (record-constructor
    (make-record-constructor-descriptor struct:will-executor #f #f))))
(define 1/will-executor?
  (|#%name| will-executor? (record-predicate struct:will-executor)))
(define will-executor-host-we
  (|#%name| will-executor-host-we (record-accessor struct:will-executor 0)))
(define will-executor-sema
  (|#%name| will-executor-sema (record-accessor struct:will-executor 1)))
(define do-make-will-executor
  (lambda (host:make-will-executor_0)
    (let ((sema_0 (1/make-semaphore)))
      (will-executor1.1
       (|#%app|
        host:make-will-executor_0
        (lambda () (semaphore-post/atomic sema_0)))
       sema_0))))
(define 1/make-will-executor
  (|#%name|
   make-will-executor
   (lambda () (do-make-will-executor host:make-will-executor))))
(define 1/make-late-will-executor
  (|#%name|
   make-late-will-executor
   (lambda () (do-make-will-executor host:make-late-will-executor))))
(define 1/will-register
  (|#%name|
   will-register
   (lambda (we_0 v_0 proc_0)
     (begin
       (if (1/will-executor? we_0)
         (void)
         (raise-argument-error 'will-register "will-executor?" we_0))
       (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 1) #f)
         (void)
         (raise-argument-error
          'will-register
          "(procedure-arity-includes/c 1)"
          proc_0))
       (|#%app| host:will-register (will-executor-host-we we_0) v_0 proc_0)))))
(define do-will-execute
  (lambda (who_0 we_0 fail-k_0)
    (begin
      (if (1/will-executor? we_0)
        (void)
        (raise-argument-error who_0 "will-executor?" we_0))
      (|#%app|
       (begin
         (start-atomic)
         (begin0
           (let ((cond-val_0
                  (|#%app|
                   host:will-try-execute
                   (will-executor-host-we we_0))))
             (if cond-val_0
               (begin
                 (semaphore-wait/atomic (will-executor-sema we_0))
                 (lambda ()
                   (let ((app_0 (car cond-val_0)))
                     (|#%app| app_0 (cdr cond-val_0)))))
               fail-k_0))
           (end-atomic)))))))
(define 1/will-execute
  (|#%name|
   will-execute
   (lambda (we_0)
     (do-will-execute
      'will-execute
      we_0
      (lambda () (begin (1/sync we_0) (1/will-execute we_0)))))))
(define 1/will-try-execute
  (let ((will-try-execute_0
         (|#%name|
          will-try-execute
          (lambda (we3_0 default2_0)
            (do-will-execute
             'will-try-execute
             we3_0
             (lambda () default2_0))))))
    (|#%name|
     will-try-execute
     (case-lambda
      ((we_0) (will-try-execute_0 we_0 #f))
      ((we_0 default2_0) (will-try-execute_0 we_0 default2_0))))))
(define 1/unsafe-start-breakable-atomic
  (|#%name|
   unsafe-start-breakable-atomic
   (lambda ()
     (begin
       (start-atomic)
       (current-breakable-atomic (fx+ (current-breakable-atomic) 1))))))
(define 1/unsafe-end-breakable-atomic
  (|#%name|
   unsafe-end-breakable-atomic
   (lambda ()
     (begin
       (current-breakable-atomic (fx- (current-breakable-atomic) 1))
       (end-atomic)))))
(define 1/unsafe-start-atomic
  (|#%name| unsafe-start-atomic (lambda () (start-atomic))))
(define 1/unsafe-end-atomic
  (|#%name| unsafe-end-atomic (lambda () (end-atomic))))
(define 1/unsafe-in-atomic?
  (|#%name| unsafe-in-atomic? (lambda () (positive? (current-atomic)))))
(define 1/unsafe-set-on-atomic-timeout!
  (|#%name|
   unsafe-set-on-atomic-timeout!
   (lambda (proc_0) (set-atomic-timeout-callback! proc_0))))
(define 1/unsafe-start-uninterruptible
  (|#%name| unsafe-start-uninterruptible (lambda () (start-uninterruptible))))
(define 1/unsafe-end-uninterruptible
  (|#%name|
   unsafe-end-uninterruptible
   (lambda () (end-atomic/no-barrier-exit))))
(define 1/unsafe-make-uninterruptible-lock
  (|#%name|
   unsafe-make-uninterruptible-lock
   (lambda () (if (threaded?) (make-mutex) 'dummy-lock))))
(define 1/unsafe-uninterruptible-lock-acquire
  (|#%name|
   unsafe-uninterruptible-lock-acquire
   (lambda (m_0)
     (begin
       (start-uninterruptible)
       (if (threaded?) (mutex-acquire/shutdown-continues m_0) (void))))))
(define 1/unsafe-uninterruptible-lock-release
  (|#%name|
   unsafe-uninterruptible-lock-release
   (lambda (m_0)
     (begin
       (if (threaded?) (mutex-release m_0) (void))
       (end-atomic/no-barrier-exit)))))
(define 1/unsafe-uninterruptible-custodian-lock-acquire
  (|#%name|
   unsafe-uninterruptible-custodian-lock-acquire
   (lambda () (lock-custodians))))
(define 1/unsafe-uninterruptible-custodian-lock-release
  (|#%name|
   unsafe-uninterruptible-custodian-lock-release
   (lambda () (unlock-custodians))))
(define 1/current-process-milliseconds
  (let ((current-process-milliseconds_0
         (|#%name|
          current-process-milliseconds
          (lambda (scope1_0)
            (if (not scope1_0)
              (|#%app| current-process-milliseconds$1)
              (if (1/thread? scope1_0)
                (thread-cpu-time scope1_0)
                (if (eq? scope1_0 'subprocesses)
                  (|#%app| get-subprocesses-time)
                  (raise-argument-error
                   'current-process-milliseconds
                   "(or/c #f thread? 'subprocesses)"
                   scope1_0))))))))
    (|#%name|
     current-process-milliseconds
     (case-lambda
      (() (current-process-milliseconds_0 #f))
      ((scope1_0) (current-process-milliseconds_0 scope1_0))))))
(define get-subprocesses-time (lambda () 0))
(define set-get-subprocesses-time!
  (lambda (f_0) (set! get-subprocesses-time f_0)))
(define |#%thread-instance|
  (hasheq
   'thread
   make-thread
   'unsafe-thread-at-root
   1/unsafe-thread-at-root
   'thread-suspend-evt
   1/thread-suspend-evt
   'thread-dead-evt
   get-thread-dead-evt
   'current-thread
   1/current-thread
   'thread-resume
   1/thread-resume
   'make-semaphore
   1/make-semaphore
   'semaphore-post
   1/semaphore-post
   'semaphore-post-all
   semaphore-post-all
   'semaphore-wait
   1/semaphore-wait
   'semaphore-peek-evt
   semaphore-peek-evt3.1
   'make-channel
   1/make-channel
   'channel-put-evt
   1/channel-put-evt
   'channel-get-poll-or-semaphore
   channel-get-poll-or-semaphore
   'channel-put-poll-or-semaphore
   channel-put-poll-or-semaphore
   'wrap-evt
   wrap-evt7.1
   'handle-evt
   handle-evt8.1
   'always-evt
   the-always-evt
   'choice-evt
   choice-evt11.1
   'sync
   1/sync
   'sync/timeout
   1/sync/timeout
   'evt?
   1/evt?
   'sync-atomic-poll-evt?
   sync-atomic-poll-evt?
   'evt-impersonator-target
   evt-impersonator-target
   'prop:evt
   1/prop:evt
   'prop:secondary-evt
   prop:secondary-evt
   'poller
   poller2.1
   'poller-evt
   poller-evt13.1
   'poll-ctx-poll?
   poll-ctx-poll?
   'poll-ctx-select-proc
   poll-ctx-select-proc
   'poll-ctx-sched-info
   poll-ctx-sched-info
   'set-poll-ctx-incomplete?!
   set-poll-ctx-incomplete?!
   'delayed-poll
   delayed-poll12.1
   'control-state-evt
   control-state-evt9.1
   'async-evt
   the-async-evt
   'current-sandman
   current-sandman
   'schedule-info-current-exts
   schedule-info-current-exts
   'schedule-info-did-work!
   schedule-info-did-work!
   'unsafe-start-atomic
   1/unsafe-start-atomic
   'unsafe-end-atomic
   1/unsafe-end-atomic
   'start-atomic/no-gc-interrupts
   start-atomic/no-gc-interrupts
   'end-atomic/no-gc-interrupts
   end-atomic/no-gc-interrupts
   'start-uninterruptible/no-gc-interrupts
   start-uninterruptible/no-gc-interrupts
   'end-uninterruptible/no-gc-interrupts
   end-uninterruptible/no-gc-interrupts
   'in-atomic-mode?
   in-atomic-mode?
   'current-custodian
   1/current-custodian
   'custodian-shut-down?
   1/custodian-shut-down?
   'current-plumber
   1/current-plumber
   'plumber-add-flush!
   1/plumber-add-flush!
   'plumber-flush-handle-remove!
   1/plumber-flush-handle-remove!
   'unsafe-custodian-register
   1/unsafe-custodian-register
   'unsafe-custodian-unregister
   1/unsafe-custodian-unregister
   'unsafe-make-custodian-at-root
   1/unsafe-make-custodian-at-root
   'thread-push-kill-callback!
   thread-push-kill-callback!
   'thread-pop-kill-callback!
   thread-pop-kill-callback!
   'unsafe-add-pre-poll-callback!
   unsafe-add-pre-poll-callback!
   'set-get-subprocesses-time!
   set-get-subprocesses-time!
   'prop:place-message
   prop:place-message))
(define 1/vector-set-performance-stats!
  (let ((vector-set-performance-stats!_0
         (|#%name|
          vector-set-performance-stats!
          (lambda (vec2_0 thd1_0)
            (begin
              (if (if (vector? vec2_0) (not (immutable? vec2_0)) #f)
                (void)
                (raise-argument-error
                 'vector-set-performance-stats!
                 "(and/c vector? (not/c immutable?))"
                 vec2_0))
              (begin
                (if (let ((or-part_0 (not thd1_0)))
                      (if or-part_0 or-part_0 (1/thread? thd1_0)))
                  (void)
                  (raise-argument-error
                   'vector-set-performance-stats!
                   "(or/c thread? #f)"
                   thd1_0))
                (let ((maybe-set!_0
                       (|#%name|
                        maybe-set!
                        (lambda (i_0 v_0)
                          (if (< i_0 (vector-length vec2_0))
                            (vector-set! vec2_0 i_0 v_0)
                            (void))))))
                  (if (not thd1_0)
                    (let ((gc-count_0 (|#%app| host:get-system-stats)))
                      (begin
                        (maybe-set!_0 0 (1/current-process-milliseconds))
                        (maybe-set!_0 1 (current-milliseconds))
                        (maybe-set!_0 2 (current-gc-milliseconds))
                        (maybe-set!_0 3 gc-count_0)
                        (maybe-set!_0 4 (unsafe-place-local-ref cell.3))
                        (maybe-set!_0 5 0)
                        (maybe-set!_0 6 (unsafe-place-local-ref cell.2))
                        (maybe-set!_0 7 0)
                        (maybe-set!_0 8 0)
                        (maybe-set!_0 9 0)
                        (maybe-set!_0 10 0)
                        (maybe-set!_0 11 (current-memory-use 'peak))
                        (void)))
                    (begin
                      (maybe-set!_0 0 (1/thread-running? thd1_0))
                      (maybe-set!_0 1 (1/thread-dead? thd1_0))
                      (maybe-set!_0
                       2
                       (begin
                         (start-atomic)
                         (begin0
                           (if (not (is-thread-dead? thd1_0))
                             (let ((or-part_0 (thread-descheduled? thd1_0)))
                               (if or-part_0
                                 or-part_0
                                 (thread-sched-info thd1_0)))
                             #f)
                           (end-atomic))))
                      (maybe-set!_0 3 0)
                      (void))))))))))
    (|#%name|
     vector-set-performance-stats!
     (case-lambda
      ((vec_0) (vector-set-performance-stats!_0 vec_0 #f))
      ((vec_0 thd1_0) (vector-set-performance-stats!_0 vec_0 thd1_0))))))
(define 1/current-thread-initial-stack-size
  (make-parameter
   64
   (lambda (v_0)
     (begin
       (if (exact-positive-integer? v_0)
         (void)
         (raise-argument-error
          'current-thread-initial-stack-size
          "exact-positive-integer?"
          v_0))
       v_0))
   'current-thread-initial-stack-size))
(define finish_2691
  (make-struct-type-install-properties
   '(place-event)
   4
   0
   #f
   null
   'prefab
   #f
   '(0 1 2 3)
   #f
   'place-event))
(define struct:place-event
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'place-event
   #f
   (structure-type-lookup-prefab-uid 'place-event #f 4 0 #f '(0 1 2 3))
   #f
   #f
   '(4 . 15)
   'make-struct-type
   #f
   #f
   #f
   'prefab))
(define effect_2598 (finish_2691 struct:place-event))
(define place-event1.1
  (|#%name|
   place-event
   (record-constructor
    (make-record-constructor-descriptor struct:place-event #f #f))))
(define place-event?_2380
  (|#%name| place-event? (record-predicate struct:place-event)))
(define place-event?
  (|#%name|
   place-event?
   (lambda (v)
     (if (place-event?_2380 v)
       #t
       ($value
        (if (impersonator? v) (place-event?_2380 (impersonator-val v)) #f))))))
(define place-event-id_2098
  (|#%name| place-event-id (record-accessor struct:place-event 0)))
(define place-event-id
  (|#%name|
   place-event-id
   (lambda (s)
     (if (place-event?_2380 s)
       (place-event-id_2098 s)
       ($value
        (impersonate-ref place-event-id_2098 struct:place-event 0 s 'id))))))
(define place-event-action_2875
  (|#%name| place-event-action (record-accessor struct:place-event 1)))
(define place-event-action
  (|#%name|
   place-event-action
   (lambda (s)
     (if (place-event?_2380 s)
       (place-event-action_2875 s)
       ($value
        (impersonate-ref
         place-event-action_2875
         struct:place-event
         1
         s
         'action))))))
(define place-event-data_2440
  (|#%name| place-event-data (record-accessor struct:place-event 2)))
(define place-event-data
  (|#%name|
   place-event-data
   (lambda (s)
     (if (place-event?_2380 s)
       (place-event-data_2440 s)
       ($value
        (impersonate-ref
         place-event-data_2440
         struct:place-event
         2
         s
         'data))))))
(define place-event-time_2569
  (|#%name| place-event-time (record-accessor struct:place-event 3)))
(define place-event-time
  (|#%name|
   place-event-time
   (lambda (s)
     (if (place-event?_2380 s)
       (place-event-time_2569 s)
       ($value
        (impersonate-ref
         place-event-time_2569
         struct:place-event
         3
         s
         'time))))))
(define log-place.1
  (|#%name|
   log-place
   (lambda (action2_0 data3_0 msg6_0)
     (let ((action_0
            (if (eq? action2_0 unsafe-undefined)
              (string->symbol msg6_0)
              action2_0)))
       (if (|#%app| logging-place-events?)
         (let ((id_0 (place-id (unsafe-place-local-ref cell.1$2))))
           (let ((app_0 log-place-event))
             (let ((app_1
                    (let ((app_1 (number->string id_0)))
                      (string-append
                       "id "
                       app_1
                       ": "
                       msg6_0
                       (if data3_0
                         (string-append " " (number->string data3_0))
                         "")))))
               (|#%app|
                app_0
                app_1
                (place-event1.1
                 id_0
                 action_0
                 data3_0
                 (current-inexact-milliseconds))))))
         (void))))))
(define logging-place-events? (lambda () #f))
(define log-place-event (lambda (msg_0 e_0) (void)))
(define install-place-logging-procs!
  (lambda (logging?_0 log_0)
    (begin
      (set! logging-place-events? logging?_0)
      (set! log-place-event log_0))))
(define 1/dynamic-place
  (|#%name|
   dynamic-place
   (lambda (path_0 sym_0 in_0 out_0 err_0)
     (begin
       (if (eq? initial-place (unsafe-place-local-ref cell.1$2))
         (begin (start-atomic) (begin0 (ensure-wakeup-handle!) (end-atomic)))
         (void))
       (let ((inherited_0 (|#%app| host:place-get-inherit)))
         (let ((orig-cust_0 (create-custodian #f)))
           (let ((lock_0 (make-mutex)))
             (let ((started_0 (make-condition)))
               (call-with-values
                (lambda () (1/place-channel))
                (lambda (place-pch_0 child-pch_0)
                  (let ((orig-plumber_0 (1/make-plumber)))
                    (let ((new-place_0
                           (let ((current-place15_0
                                  (unsafe-place-local-ref cell.1$2)))
                             (make-place.1
                              current-place15_0
                              place-pch_0
                              lock_0
                              orig-cust_0))))
                      (begin
                        (set-custodian-place! orig-cust_0 new-place_0)
                        (let ((done-waiting_0
                               (place-done-waiting new-place_0)))
                          (let ((default-exit_0
                                 (|#%name|
                                  default-exit
                                  (lambda (explicit?7_0 v9_0)
                                    (begin
                                      (let ((temp17_0
                                             (if explicit?7_0
                                               "exit (via `exit`)"
                                               "exit")))
                                        (log-place.1
                                         unsafe-undefined
                                         #f
                                         temp17_0))
                                      (let ((flush-failed?_0 #f))
                                        (begin
                                          (plumber-flush-all/wrap
                                           orig-plumber_0
                                           (lambda (proc_0 h_0)
                                             (call-with-continuation-prompt
                                              (lambda () (|#%app| proc_0 h_0))
                                              (default-continuation-prompt-tag)
                                              (lambda (thunk_0)
                                                (begin
                                                  (set! flush-failed?_0 #t)
                                                  (call-with-continuation-prompt
                                                   thunk_0))))))
                                          (start-atomic)
                                          (begin0
                                            (begin
                                              (mutex-acquire lock_0)
                                              (set-place-queued-result!
                                               new-place_0
                                               (if flush-failed?_0
                                                 1
                                                 (if (byte? v9_0) v9_0 0)))
                                              (place-has-activity! new-place_0)
                                              (mutex-release lock_0))
                                            (end-atomic))
                                          (engine-block))))))))
                            (begin
                              (start-atomic)
                              (let ((cref_0
                                     (custodian-register-place
                                      (1/current-custodian)
                                      new-place_0
                                      shutdown-place)))
                                (begin
                                  (if cref_0
                                    (void)
                                    (begin
                                      (end-atomic)
                                      (let ((c_0 (1/current-custodian)))
                                        (raise-arguments-error
                                         'dynamic-place
                                         "the custodian has been shut down"
                                         "custodian"
                                         c_0))))
                                  (begin
                                    (set-place-custodian-ref!
                                     new-place_0
                                     cref_0)
                                    (call-with-values
                                     (lambda ()
                                       (|#%app|
                                        make-place-ports+fds
                                        in_0
                                        out_0
                                        err_0))
                                     (lambda (parent-in_0
                                              parent-out_0
                                              parent-err_0
                                              child-in-fd_0
                                              child-out-fd_0
                                              child-err-fd_0)
                                       (begin
                                         (mutex-acquire lock_0)
                                         (let ((host-thread_0
                                                (|#%app|
                                                 host:fork-place
                                                 (lambda ()
                                                   (begin
                                                     (unsafe-place-local-set!
                                                      cell.1$2
                                                      new-place_0)
                                                     (call-in-another-main-thread
                                                      orig-cust_0
                                                      (lambda ()
                                                        (begin
                                                          (set-place-id!
                                                           new-place_0
                                                           (get-thread-id))
                                                          (begin
                                                            (set-place-host-roots!
                                                             new-place_0
                                                             (|#%app|
                                                              host:current-place-roots))
                                                            (begin
                                                              (1/current-thread-group
                                                               (unsafe-place-local-ref
                                                                cell.1))
                                                              (begin
                                                                (1/current-custodian
                                                                 orig-cust_0)
                                                                (begin
                                                                  (1/current-plumber
                                                                   orig-plumber_0)
                                                                  (begin
                                                                    (1/exit-handler
                                                                     (lambda (v_0)
                                                                       (default-exit_0
                                                                        #t
                                                                        v_0)))
                                                                    (begin
                                                                      (current-pseudo-random-generator
                                                                       (make-pseudo-random-generator))
                                                                      (begin
                                                                        (1/current-evt-pseudo-random-generator
                                                                         (make-pseudo-random-generator))
                                                                        (let ((finish_0
                                                                               (|#%app|
                                                                                host:start-place
                                                                                child-pch_0
                                                                                path_0
                                                                                sym_0
                                                                                child-in-fd_0
                                                                                child-out-fd_0
                                                                                child-err-fd_0
                                                                                orig-cust_0
                                                                                orig-plumber_0
                                                                                inherited_0)))
                                                                          (call-with-continuation-prompt
                                                                           (lambda ()
                                                                             (begin
                                                                               (mutex-acquire
                                                                                lock_0)
                                                                               (set-place-wakeup-handle!
                                                                                new-place_0
                                                                                (sandman-get-wakeup-handle))
                                                                               (condition-signal
                                                                                started_0)
                                                                               (mutex-release
                                                                                lock_0)
                                                                               (let ((temp20_0
                                                                                      "enter"))
                                                                                 (log-place.1
                                                                                  unsafe-undefined
                                                                                  #f
                                                                                  temp20_0))
                                                                               (|#%app|
                                                                                finish_0)
                                                                               (default-exit_0
                                                                                #f
                                                                                0)))
                                                                           (default-continuation-prompt-tag)
                                                                           (lambda (thunk_0)
                                                                             (begin
                                                                               (call-with-continuation-prompt
                                                                                thunk_0)
                                                                               (default-exit_0
                                                                                #f
                                                                                1)))))))))))))))))
                                                 (lambda (result_0)
                                                   (begin
                                                     (do-custodian-shutdown-all
                                                      orig-cust_0
                                                      #f
                                                      'parent)
                                                     (let ((lst_0
                                                            (place-post-shutdown
                                                             new-place_0)))
                                                       (letrec*
                                                        ((for-loop_0
                                                          (|#%name|
                                                           for-loop
                                                           (lambda (lst_1)
                                                             (if (pair? lst_1)
                                                               (let ((proc_0
                                                                      (unsafe-car
                                                                       lst_1)))
                                                                 (let ((rest_0
                                                                        (unsafe-cdr
                                                                         lst_1)))
                                                                   (begin
                                                                     (|#%app|
                                                                      proc_0)
                                                                     (for-loop_0
                                                                      rest_0))))
                                                               (values))))))
                                                        (for-loop_0 lst_0)))
                                                     (void)
                                                     (kill-future-schedulers)
                                                     (mutex-acquire lock_0)
                                                     (set-place-result!
                                                      new-place_0
                                                      result_0)
                                                     (mutex-release lock_0)
                                                     (letrec*
                                                      ((for-loop_0
                                                        (|#%name|
                                                         for-loop
                                                         (lambda (i_0)
                                                           (if i_0
                                                             (let ((pl_0
                                                                    (hash-iterate-key
                                                                     done-waiting_0
                                                                     i_0)))
                                                               (begin
                                                                 (wakeup-waiting
                                                                  pl_0)
                                                                 (for-loop_0
                                                                  (hash-iterate-next
                                                                   done-waiting_0
                                                                   i_0))))
                                                             (values))))))
                                                      (for-loop_0
                                                       (hash-iterate-first
                                                        done-waiting_0)))
                                                     (void)
                                                     (hash-clear!
                                                      done-waiting_0))))))
                                           (begin
                                             (set-place-host-thread!
                                              new-place_0
                                              host-thread_0)
                                             (condition-wait started_0 lock_0)
                                             (mutex-release lock_0)
                                             (end-atomic)
                                             (let ((temp11_0 "create"))
                                               (let ((temp12_0
                                                      (place-id new-place_0)))
                                                 (let ((temp11_1 temp11_0))
                                                   (log-place.1
                                                    unsafe-undefined
                                                    temp12_0
                                                    temp11_1))))
                                             (values
                                              new-place_0
                                              parent-in_0
                                              parent-out_0
                                              parent-err_0)))))))))))))))))))))))))
(define 1/place-break
  (let ((place-break_0
         (|#%name|
          place-break
          (lambda (p2_0 kind1_0)
            (begin
              (if (1/place? p2_0)
                (void)
                (raise-argument-error 'place-break "place?" p2_0))
              (if (let ((or-part_0 (not kind1_0)))
                    (if or-part_0
                      or-part_0
                      (let ((or-part_1 (eq? kind1_0 'hang-up)))
                        (if or-part_1 or-part_1 (eq? kind1_0 'terminate)))))
                (void)
                (raise-argument-error
                 'place-break
                 "(or/c #f 'hang-up 'terminate)"
                 kind1_0))
              (start-atomic)
              (begin0
                (begin
                  (mutex-acquire (place-lock p2_0))
                  (let ((pending-break_0 (place-pending-break p2_0)))
                    (begin
                      (if (let ((or-part_0 (not pending-break_0)))
                            (if or-part_0
                              or-part_0
                              (break>?
                               (if kind1_0 kind1_0 'break)
                               pending-break_0)))
                        (begin
                          (set-place-pending-break!
                           p2_0
                           (if kind1_0 kind1_0 'break))
                          (place-has-activity! p2_0))
                        (void))
                      (mutex-release (place-lock p2_0)))))
                (end-atomic)))))))
    (|#%name|
     place-break
     (case-lambda
      ((p_0) (place-break_0 p_0 #f))
      ((p_0 kind1_0) (place-break_0 p_0 kind1_0))))))
(define place-has-activity!
  (lambda (p_0)
    (let ((canary_0 (place-activity-canary p_0)))
      (begin
        (letrec*
         ((loop_0
           (|#%name|
            loop
            (lambda ()
              (let ((or-part_0 (unsafe-box*-cas! canary_0 #f #t)))
                (if or-part_0
                  or-part_0
                  (let ((or-part_1 (unsafe-box*-cas! canary_0 #t #t)))
                    (if or-part_1 or-part_1 (loop_0)))))))))
         (loop_0))
        (let ((h_0 (place-wakeup-handle p_0)))
          (|#%app| (sandman-do-wakeup the-sandman) h_0))))))
(define place-wait-activity
  (lambda (p_0 timeout-at_0)
    (let ((exts_0
           (if timeout-at_0
             (|#%app| (sandman-do-merge-timeout the-sandman) #f timeout-at_0)
             #f)))
      (|#%app| (sandman-do-sleep the-sandman) exts_0))))
(define effect_2528
  (begin
    (void
     (set-check-place-activity!
      (lambda (callbacks_0)
        (let ((p_0 (unsafe-place-local-ref cell.1$2)))
          (let ((canary_0 (place-activity-canary p_0)))
            (if (letrec*
                 ((loop_0
                   (|#%name|
                    loop
                    (lambda ()
                      (if (unsafe-box*-cas! canary_0 #f #f)
                        #f
                        (if (unsafe-box*-cas! canary_0 #t #t) #t (loop_0)))))))
                 (loop_0))
              (begin
                (set-box! (place-activity-canary p_0) #f)
                (begin
                  (mutex-acquire (place-lock p_0))
                  (let ((queued-result_0 (place-queued-result p_0)))
                    (let ((break_0 (place-pending-break p_0)))
                      (let ((dequeue-semas_0 (place-dequeue-semas p_0)))
                        (begin
                          (if break_0 (set-place-pending-break! p_0 #f) (void))
                          (if (pair? dequeue-semas_0)
                            (set-place-dequeue-semas! p_0 null)
                            (void))
                          (mutex-release (place-lock p_0))
                          (if queued-result_0
                            (begin
                              (|#%app|
                               host:post-as-asynchronous-callback
                               (lambda ()
                                 (begin
                                   (letrec*
                                    ((for-loop_0
                                      (|#%name|
                                       for-loop
                                       (lambda (lst_0)
                                         (if (pair? lst_0)
                                           (let ((callback_0
                                                  (unsafe-car lst_0)))
                                             (let ((rest_0 (unsafe-cdr lst_0)))
                                               (begin
                                                 (if (box? callback_0)
                                                   (|#%app| (unbox callback_0))
                                                   (|#%app| callback_0))
                                                 (for-loop_0 rest_0))))
                                           (values))))))
                                    (for-loop_0 callbacks_0))
                                   (void))))
                              (force-exit queued-result_0))
                            (void))
                          (letrec*
                           ((for-loop_0
                             (|#%name|
                              for-loop
                              (lambda (lst_0)
                                (if (pair? lst_0)
                                  (let ((s_0 (unsafe-car lst_0)))
                                    (let ((rest_0 (unsafe-cdr lst_0)))
                                      (begin
                                        (begin
                                          (thread-did-work!)
                                          (semaphore-post-all/atomic s_0))
                                        (for-loop_0 rest_0))))
                                  (values))))))
                           (for-loop_0 dequeue-semas_0))
                          (void)
                          (if break_0
                            (begin
                              (thread-did-work!)
                              (let ((root-thread24_0
                                     (unsafe-place-local-ref cell.1$1)))
                                (do-break-thread.1
                                 #f
                                 root-thread24_0
                                 break_0
                                 #f)))
                            (void))))))))
              (void)))))
      (lambda ()
        (let ((p_0 (unsafe-place-local-ref cell.1$2)))
          (begin
            (mutex-acquire (place-lock p_0))
            (let ((n_0 (place-active-parallel p_0)))
              (begin (mutex-release (place-lock p_0)) (> n_0 0))))))))
    (void)))
(define do-place-kill
  (lambda (p_0)
    (begin
      (mutex-acquire (place-lock p_0))
      (if (let ((or-part_0 (place-result p_0)))
            (if or-part_0 or-part_0 (place-queued-result p_0)))
        (void)
        (begin (set-place-queued-result! p_0 1) (place-has-activity! p_0)))
      (mutex-release (place-lock p_0)))))
(define 1/place-kill
  (|#%name|
   place-kill
   (lambda (p_0)
     (begin
       (if (1/place? p_0)
         (void)
         (raise-argument-error 'place-kill "place?" p_0))
       (start-atomic)
       (begin0 (do-place-kill p_0) (end-atomic))
       (1/place-wait p_0)
       (void)))))
(define 1/place-wait
  (|#%name|
   place-wait
   (lambda (p_0)
     (begin
       (if (1/place? p_0)
         (void)
         (raise-argument-error 'place-wait "place?" p_0))
       (let ((result_0 (1/sync (place-done-evt3.1 p_0 #t))))
         (let ((vec_0 (place-pumpers p_0)))
           (begin
             (if vec_0
               (begin
                 (let ((vec_1 vec_0) (len_0 (unsafe-vector-length vec_0)))
                   (letrec*
                    ((for-loop_0
                      (|#%name|
                       for-loop
                       (lambda (pos_0)
                         (if (unsafe-fx< pos_0 len_0)
                           (let ((s_0 (unsafe-vector-ref vec_1 pos_0)))
                             (begin
                               (if (1/thread? s_0) (1/thread-wait s_0) (void))
                               (for-loop_0 (unsafe-fx+ 1 pos_0))))
                           (values))))))
                    (for-loop_0 0)))
                 (void)
                 (set-place-pumpers! p_0 #f))
               (void))
             (begin
               (if (place-host-thread p_0)
                 (if (begin
                       (start-atomic)
                       (begin0
                         (if (place-host-thread p_0)
                           (begin (set-place-host-thread! p_0 #f) #t)
                           #f)
                         (end-atomic)))
                   (let ((temp29_0 "reap"))
                     (let ((temp30_0 (place-id p_0)))
                       (let ((temp29_1 temp29_0))
                         (log-place.1 unsafe-undefined temp30_0 temp29_1))))
                   (void))
                 (void))
               (let ((cref_0 (place-custodian-ref p_0)))
                 (begin
                   (if cref_0
                     (begin
                       (1/unsafe-custodian-unregister p_0 cref_0)
                       (set-place-custodian-ref! p_0 #f))
                     (void))
                   result_0))))))))))
(define shutdown-place
  (lambda (p_0 c_0)
    (begin
      (do-place-kill p_0)
      (letrec*
       ((loop_0
         (|#%name|
          loop
          (lambda ()
            (begin
              (mutex-acquire (place-lock p_0))
              (let ((result_0 (place-result p_0)))
                (begin
                  (if result_0
                    (void)
                    (hash-set!
                     (place-done-waiting p_0)
                     (unsafe-place-local-ref cell.1$2)
                     #t))
                  (mutex-release (place-lock p_0))
                  (if result_0
                    (void)
                    (begin
                      (|#%app| (sandman-do-sleep the-sandman) #f)
                      (drain-async-callbacks)
                      (loop_0))))))))))
       (loop_0)))))
(define drain-async-callbacks
  (lambda ()
    (let ((callbacks_0 (|#%app| host:poll-async-callbacks)))
      (begin
        (letrec*
         ((for-loop_0
           (|#%name|
            for-loop
            (lambda (lst_0)
              (if (pair? lst_0)
                (let ((callback_0 (unsafe-car lst_0)))
                  (let ((rest_0 (unsafe-cdr lst_0)))
                    (begin
                      (if (box? callback_0)
                        (|#%app| (unbox callback_0))
                        (|#%app| callback_0))
                      (for-loop_0 rest_0))))
                (values))))))
         (for-loop_0 callbacks_0))
        (void)))))
(define finish_2272
  (make-struct-type-install-properties
   '(place-dead-evt)
   2
   0
   #f
   (list
    (cons
     1/prop:evt
     (poller2.1
      (lambda (self_0 poll-ctx_0)
        (begin
          (ensure-wakeup-handle!)
          (let ((p_0 (place-done-evt-p self_0)))
            (begin
              (mutex-acquire (place-lock p_0))
              (let ((result_0 (place-result p_0)))
                (begin
                  (if result_0
                    (void)
                    (hash-set!
                     (place-done-waiting p_0)
                     (unsafe-place-local-ref cell.1$2)
                     #t))
                  (mutex-release (place-lock p_0))
                  (if result_0
                    (if (place-done-evt-get-result? self_0)
                      (values (list result_0) #f)
                      (values (list self_0) #f))
                    (values #f self_0)))))))))))
   (current-inspector)
   #f
   '(0 1)
   #f
   'place-done-evt))
(define struct:place-done-evt
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'place-dead-evt
   #f
   (|#%nongenerative-uid| place-dead-evt)
   #f
   #f
   '(2 . 0)
   'make-struct-type
   (finish_2272 'proc)
   (finish_2272 'arity)
   #f
   |#%system-inspector|))
(define effect_2480 (finish_2272 struct:place-done-evt))
(define place-done-evt3.1
  (|#%name|
   place-done-evt
   (record-constructor
    (make-record-constructor-descriptor struct:place-done-evt #f #f))))
(define place-done-evt?_2138
  (|#%name| place-dead-evt? (record-predicate struct:place-done-evt)))
(define place-done-evt?
  (|#%name|
   place-dead-evt?
   (lambda (v)
     (if (place-done-evt?_2138 v)
       #t
       ($value
        (if (impersonator? v)
          (place-done-evt?_2138 (impersonator-val v))
          #f))))))
(define place-done-evt-p_2323
  (|#%name| place-dead-evt-p (record-accessor struct:place-done-evt 0)))
(define place-done-evt-p
  (|#%name|
   place-dead-evt-p
   (lambda (s)
     (if (place-done-evt?_2138 s)
       (place-done-evt-p_2323 s)
       ($value
        (impersonate-ref
         place-done-evt-p_2323
         struct:place-done-evt
         0
         s
         'p))))))
(define place-done-evt-get-result?_2601
  (|#%name|
   place-dead-evt-get-result?
   (record-accessor struct:place-done-evt 1)))
(define place-done-evt-get-result?
  (|#%name|
   place-dead-evt-get-result?
   (lambda (s)
     (if (place-done-evt?_2138 s)
       (place-done-evt-get-result?_2601 s)
       ($value
        (impersonate-ref
         place-done-evt-get-result?_2601
         struct:place-done-evt
         1
         s
         'get-result?))))))
(define 1/place-dead-evt
  (|#%name|
   place-dead-evt
   (lambda (p_0)
     (begin
       (if (1/place? p_0)
         (void)
         (raise-argument-error 'place-dead-evt "place?" p_0))
       (place-done-evt3.1 p_0 #f)))))
(define finish_2512
  (make-struct-type-install-properties
   '(message-queue)
   6
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(0 3 5)
   #f
   'message-queue))
(define struct:message-queue
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'message-queue
   #f
   (|#%nongenerative-uid| message-queue)
   #f
   #f
   '(6 . 22)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2109 (finish_2512 struct:message-queue))
(define message-queue4.1
  (|#%name|
   message-queue
   (record-constructor
    (make-record-constructor-descriptor struct:message-queue #f #f))))
(define message-queue?
  (|#%name| message-queue? (record-predicate struct:message-queue)))
(define message-queue-lock
  (|#%name| message-queue-lock (record-accessor struct:message-queue 0)))
(define message-queue-q
  (|#%name| message-queue-q (record-accessor struct:message-queue 1)))
(define message-queue-rev-q
  (|#%name| message-queue-rev-q (record-accessor struct:message-queue 2)))
(define message-queue-out-key-box
  (|#%name|
   message-queue-out-key-box
   (record-accessor struct:message-queue 3)))
(define message-queue-waiters
  (|#%name| message-queue-waiters (record-accessor struct:message-queue 4)))
(define message-queue-in-key-box
  (|#%name| message-queue-in-key-box (record-accessor struct:message-queue 5)))
(define set-message-queue-q!
  (|#%name| set-message-queue-q! (record-mutator struct:message-queue 1)))
(define set-message-queue-rev-q!
  (|#%name| set-message-queue-rev-q! (record-mutator struct:message-queue 2)))
(define set-message-queue-waiters!
  (|#%name|
   set-message-queue-waiters!
   (record-mutator struct:message-queue 4)))
(define make-message-queue
  (lambda ()
    (let ((app_0 (make-mutex)))
      (message-queue4.1 app_0 '() '() (box #f) hash2610 (box #f)))))
(define enqueue!
  (lambda (mq_0 msg_0 wk_0)
    (let ((lock_0 (message-queue-lock mq_0)))
      (begin
        (start-atomic)
        (begin0
          (begin
            (mutex-acquire lock_0)
            (begin
              (set-message-queue-rev-q!
               mq_0
               (cons msg_0 (message-queue-rev-q mq_0)))
              (let ((waiters_0 (message-queue-waiters mq_0)))
                (begin
                  (set-message-queue-waiters! mq_0 hash2610)
                  (set-box! (message-queue-out-key-box mq_0) wk_0)
                  (set-box! (message-queue-in-key-box mq_0) #f)
                  (mutex-release lock_0)
                  (letrec*
                   ((for-loop_0
                     (|#%name|
                      for-loop
                      (lambda (i_0)
                        (if i_0
                          (call-with-values
                           (lambda () (hash-iterate-key+value waiters_0 i_0))
                           (lambda (pl_0 s_0)
                             (begin
                               (begin
                                 (mutex-acquire (place-lock pl_0))
                                 (set-place-dequeue-semas!
                                  pl_0
                                  (cons s_0 (place-dequeue-semas pl_0)))
                                 (place-has-activity! pl_0)
                                 (mutex-release (place-lock pl_0))
                                 (wakeup-waiting pl_0))
                               (for-loop_0
                                (hash-iterate-next waiters_0 i_0)))))
                          (values))))))
                   (for-loop_0 (hash-iterate-first waiters_0)))
                  (void)))))
          (end-atomic))))))
(define dequeue!
  (lambda (mq_0 rk_0 success-k_0 fail-k_0)
    (begin
      (ensure-wakeup-handle!)
      (let ((lock_0 (message-queue-lock mq_0)))
        (begin
          (mutex-acquire lock_0)
          (begin
            (if (if (null? (message-queue-q mq_0))
                  (not (null? (message-queue-rev-q mq_0)))
                  #f)
              (begin
                (set-message-queue-q!
                 mq_0
                 (reverse$1 (message-queue-rev-q mq_0)))
                (set-message-queue-rev-q! mq_0 null))
              (void))
            (let ((q_0 (message-queue-q mq_0)))
              (if (null? q_0)
                (let ((waiters_0 (message-queue-waiters mq_0)))
                  (let ((cond-val_0
                         (hash-ref
                          waiters_0
                          (unsafe-place-local-ref cell.1$2)
                          #f)))
                    (if cond-val_0
                      (begin
                        (mutex-release lock_0)
                        (|#%app| fail-k_0 cond-val_0))
                      (let ((s_0 (1/make-semaphore)))
                        (begin
                          (set-message-queue-waiters!
                           mq_0
                           (hash-set
                            waiters_0
                            (unsafe-place-local-ref cell.1$2)
                            s_0))
                          (set-box! (message-queue-in-key-box mq_0) rk_0)
                          (mutex-release lock_0)
                          (|#%app| fail-k_0 s_0))))))
                (let ((new-q_0 (cdr q_0)))
                  (begin
                    (set-message-queue-q! mq_0 new-q_0)
                    (if (null? new-q_0)
                      (set-box! (message-queue-out-key-box mq_0) #f)
                      (void))
                    (mutex-release lock_0)
                    (|#%app| success-k_0 (car q_0))))))))))))
(define finish_2441
  (make-struct-type-install-properties
   '(place-channel)
   6
   0
   #f
   (list
    (cons prop:place-message (lambda (self_0) (lambda () (lambda () self_0))))
    (cons
     1/prop:evt
     (poller2.1
      (lambda (self_0 poll-ctx_0)
        (let ((in-mq_0 (ephemeron-value (pchannel-in-mq-e self_0))))
          (if in-mq_0
            (dequeue!
             in-mq_0
             (pchannel-reader-key self_0)
             (lambda (v_0)
               (values
                #f
                (wrap-evt7.1
                 the-always-evt
                 (lambda (a_0) (un-message-ize v_0)))))
             (lambda (sema_0)
               (values #f (1/replace-evt sema_0 (lambda (s_0) self_0)))))
            (values #f the-never-evt)))))))
   (current-inspector)
   #f
   '(0 1 2 3 4 5)
   #f
   'pchannel))
(define struct:pchannel
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'place-channel
   #f
   (|#%nongenerative-uid| place-channel)
   #f
   #f
   '(6 . 0)
   'make-struct-type
   (finish_2441 'proc)
   (finish_2441 'arity)
   #f
   |#%system-inspector|))
(define effect_2172 (finish_2441 struct:pchannel))
(define pchannel5.1
  (|#%name|
   pchannel
   (record-constructor
    (make-record-constructor-descriptor struct:pchannel #f #f))))
(define pchannel?_3032
  (|#%name| place-channel? (record-predicate struct:pchannel)))
(define pchannel?
  (|#%name|
   place-channel?
   (lambda (v)
     (if (pchannel?_3032 v)
       #t
       ($value
        (if (impersonator? v) (pchannel?_3032 (impersonator-val v)) #f))))))
(define pchannel-in-mq-e_2571
  (|#%name| place-channel-in-mq-e (record-accessor struct:pchannel 0)))
(define pchannel-in-mq-e
  (|#%name|
   place-channel-in-mq-e
   (lambda (s)
     (if (pchannel?_3032 s)
       (pchannel-in-mq-e_2571 s)
       ($value
        (impersonate-ref
         pchannel-in-mq-e_2571
         struct:pchannel
         0
         s
         'in-mq-e))))))
(define pchannel-out-mq-e_2865
  (|#%name| place-channel-out-mq-e (record-accessor struct:pchannel 1)))
(define pchannel-out-mq-e
  (|#%name|
   place-channel-out-mq-e
   (lambda (s)
     (if (pchannel?_3032 s)
       (pchannel-out-mq-e_2865 s)
       ($value
        (impersonate-ref
         pchannel-out-mq-e_2865
         struct:pchannel
         1
         s
         'out-mq-e))))))
(define pchannel-reader-key_2908
  (|#%name| place-channel-reader-key (record-accessor struct:pchannel 2)))
(define pchannel-reader-key
  (|#%name|
   place-channel-reader-key
   (lambda (s)
     (if (pchannel?_3032 s)
       (pchannel-reader-key_2908 s)
       ($value
        (impersonate-ref
         pchannel-reader-key_2908
         struct:pchannel
         2
         s
         'reader-key))))))
(define pchannel-writer-key_2620
  (|#%name| place-channel-writer-key (record-accessor struct:pchannel 3)))
(define pchannel-writer-key
  (|#%name|
   place-channel-writer-key
   (lambda (s)
     (if (pchannel?_3032 s)
       (pchannel-writer-key_2620 s)
       ($value
        (impersonate-ref
         pchannel-writer-key_2620
         struct:pchannel
         3
         s
         'writer-key))))))
(define pchannel-in-key-box_2626
  (|#%name| place-channel-in-key-box (record-accessor struct:pchannel 4)))
(define pchannel-in-key-box
  (|#%name|
   place-channel-in-key-box
   (lambda (s)
     (if (pchannel?_3032 s)
       (pchannel-in-key-box_2626 s)
       ($value
        (impersonate-ref
         pchannel-in-key-box_2626
         struct:pchannel
         4
         s
         'in-key-box))))))
(define pchannel-out-key-box_2914
  (|#%name| place-channel-out-key-box (record-accessor struct:pchannel 5)))
(define pchannel-out-key-box
  (|#%name|
   place-channel-out-key-box
   (lambda (s)
     (if (pchannel?_3032 s)
       (pchannel-out-key-box_2914 s)
       ($value
        (impersonate-ref
         pchannel-out-key-box_2914
         struct:pchannel
         5
         s
         'out-key-box))))))
(define 1/place-channel?
  (|#%name|
   place-channel?
   (lambda (v_0)
     (let ((or-part_0 (pchannel? v_0)))
       (if or-part_0 or-part_0 (1/place? v_0))))))
(define unwrap-place-channel
  (lambda (in-pch_0) (if (1/place? in-pch_0) (place-pch in-pch_0) in-pch_0)))
(define 1/place-channel
  (|#%name|
   place-channel
   (lambda ()
     (let ((mq1_0 (make-message-queue)))
       (let ((mq2_0 (make-message-queue)))
         (let ((rk1_0 (gensym 'read)))
           (let ((wk1_0 (gensym 'write)))
             (let ((rk2_0 (gensym 'read)))
               (let ((wk2_0 (gensym 'write)))
                 (let ((app_0
                        (pchannel5.1
                         (make-ephemeron wk1_0 mq1_0)
                         (make-ephemeron rk2_0 mq2_0)
                         rk1_0
                         wk2_0
                         (message-queue-out-key-box mq1_0)
                         (message-queue-in-key-box mq2_0))))
                   (values
                    app_0
                    (pchannel5.1
                     (make-ephemeron wk2_0 mq2_0)
                     (make-ephemeron rk1_0 mq1_0)
                     rk2_0
                     wk1_0
                     (message-queue-out-key-box mq2_0)
                     (message-queue-in-key-box mq1_0)))))))))))))
(define 1/place-channel-get
  (|#%name|
   place-channel-get
   (lambda (in-pch_0)
     (begin
       (if (1/place-channel? in-pch_0)
         (void)
         (raise-argument-error 'place-channel-get "place-channel?" in-pch_0))
       (let ((pch_0 (unwrap-place-channel in-pch_0)))
         (let ((in-mq_0 (ephemeron-value (pchannel-in-mq-e pch_0))))
           (if in-mq_0
             (begin
               (start-atomic)
               (dequeue!
                in-mq_0
                (pchannel-reader-key pch_0)
                (lambda (v_0)
                  (begin
                    (end-atomic)
                    (let ((temp36_0 "get message"))
                      (log-place.1 'get #f temp36_0))
                    (un-message-ize v_0)))
                (lambda (sema_0)
                  (begin
                    (end-atomic)
                    (1/semaphore-wait sema_0)
                    (1/place-channel-get pch_0)))))
             (1/sync the-never-evt))))))))
(define 1/place-channel-put
  (|#%name|
   place-channel-put
   (lambda (in-pch_0 in-v_0)
     (begin
       (if (1/place-channel? in-pch_0)
         (void)
         (raise-argument-error 'place-channel-put "place-channel?" in-pch_0))
       (let ((v_0
              (if (place-message-allowed-direct? in-v_0)
                in-v_0
                (message-ize
                 in-v_0
                 (lambda ()
                   (raise-argument-error
                    'place-channel-put
                    "place-message-allowed?"
                    in-v_0))))))
         (begin
           (let ((temp39_0 "put message")) (log-place.1 'put #f temp39_0))
           (let ((pch_0 (unwrap-place-channel in-pch_0)))
             (let ((out-mq_0 (ephemeron-value (pchannel-out-mq-e pch_0))))
               (if out-mq_0
                 (enqueue! out-mq_0 v_0 (pchannel-writer-key pch_0))
                 (void))))))))))
(define ensure-wakeup-handle!
  (lambda ()
    (if (place-wakeup-handle (unsafe-place-local-ref cell.1$2))
      (void)
      (let ((app_0 (unsafe-place-local-ref cell.1$2)))
        (set-place-wakeup-handle! app_0 (sandman-get-wakeup-handle))))))
(define wakeup-waiting
  (lambda (pl_0)
    (begin
      (mutex-acquire (place-lock pl_0))
      (if (place-result pl_0)
        (void)
        (let ((h_0 (place-wakeup-handle pl_0)))
          (|#%app| (sandman-do-wakeup the-sandman) h_0)))
      (mutex-release (place-lock pl_0)))))
(define wakeup-initial-place
  (lambda ()
    (let ((h_0 (place-wakeup-handle initial-place)))
      (|#%app| (sandman-do-wakeup the-sandman) h_0))))
(define make-place-ports+fds
  (lambda (in_0 out_0 err_0) (values #f #f #f in_0 out_0 err_0)))
(define set-make-place-ports+fds!
  (lambda (proc_0) (set! make-place-ports+fds proc_0)))
(define 1/place-pumper-threads
  (|#%name|
   place-pumper-threads
   (lambda (p_0 vec_0) (set-place-pumpers! p_0 vec_0))))
(define effect_2262
  (begin
    (void
     (set-place-custodian-procs!
      (lambda ()
        (begin
          (start-atomic)
          (begin0 (ensure-wakeup-handle!) (end-atomic))
          (unsafe-place-local-ref cell.1$2)))
      (lambda () (wakeup-initial-place))
      (lambda (pl_0) (wakeup-waiting pl_0))))
    (void)))
(define effect_2059
  (begin
    (void
     (set-place-future-procs!
      (lambda () (place-has-activity! (unsafe-place-local-ref cell.1$2)))
      (lambda (timeout-at_0)
        (place-wait-activity (unsafe-place-local-ref cell.1$2) timeout-at_0))
      (lambda () (ensure-wakeup-handle!))))
    (void)))
(define finish_2299
  (make-struct-type-install-properties
   '(fsemaphore)
   4
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(1)
   #f
   'fsemaphore))
(define struct:fsemaphore
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'fsemaphore
   #f
   (|#%nongenerative-uid| fsemaphore)
   #f
   #f
   '(4 . 13)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2529 (finish_2299 struct:fsemaphore))
(define fsemaphore1.1
  (|#%name|
   fsemaphore
   (record-constructor
    (make-record-constructor-descriptor struct:fsemaphore #f #f))))
(define 1/fsemaphore?
  (|#%name| fsemaphore? (record-predicate struct:fsemaphore)))
(define fsemaphore-c
  (|#%name| fsemaphore-c (record-accessor struct:fsemaphore 0)))
(define fsemaphore-lock
  (|#%name| fsemaphore-lock (record-accessor struct:fsemaphore 1)))
(define fsemaphore-queue-head
  (|#%name| fsemaphore-queue-head (record-accessor struct:fsemaphore 2)))
(define fsemaphore-queue-tail
  (|#%name| fsemaphore-queue-tail (record-accessor struct:fsemaphore 3)))
(define set-fsemaphore-c!
  (|#%name| set-fsemaphore-c! (record-mutator struct:fsemaphore 0)))
(define set-fsemaphore-queue-head!
  (|#%name| set-fsemaphore-queue-head! (record-mutator struct:fsemaphore 2)))
(define set-fsemaphore-queue-tail!
  (|#%name| set-fsemaphore-queue-tail! (record-mutator struct:fsemaphore 3)))
(define 1/make-fsemaphore
  (|#%name|
   make-fsemaphore
   (lambda (init_0)
     (begin
       (if (exact-nonnegative-integer? init_0)
         (void)
         (raise-argument-error
          'make-fsemaphore
          "exact-nonnegative-integer?"
          init_0))
       (fsemaphore1.1 init_0 (make-lock) null null)))))
(define 1/fsemaphore-post
  (|#%name|
   fsemaphore-post
   (lambda (fs_0)
     (begin
       (if (1/fsemaphore? fs_0)
         (void)
         (raise-argument-error 'fsemaphore-post "fsemaphore?" fs_0))
       (let ((lock_0 (fsemaphore-lock fs_0)))
         (begin
           (lock-acquire lock_0)
           (begin0
             (let ((c_0 (fsemaphore-c fs_0)))
               (if (zero? c_0)
                 (letrec*
                  ((loop_0
                    (|#%name|
                     loop
                     (lambda ()
                       (let ((queue-head_0 (fsemaphore-queue-head fs_0)))
                         (if (pair? queue-head_0)
                           (let ((w_0 (car queue-head_0)))
                             (begin
                               (set-fsemaphore-queue-head!
                                fs_0
                                (cdr queue-head_0))
                               (if (future-notify-dependent
                                    (fsemaphore-waiter-future w_0)
                                    w_0)
                                 (void)
                                 (loop_0))))
                           (if (pair? (fsemaphore-queue-tail fs_0))
                             (begin
                               (set-fsemaphore-queue-head!
                                fs_0
                                (reverse$1 (fsemaphore-queue-tail fs_0)))
                               (set-fsemaphore-queue-tail! fs_0 null)
                               (loop_0))
                             (set-fsemaphore-c! fs_0 1))))))))
                  (loop_0))
                 (set-fsemaphore-c! fs_0 (add1 c_0))))
             (lock-release lock_0))))))))
(define fsemaphore-remove-waiter!
  (lambda (fs_0 w_0)
    (let ((lock_0 (fsemaphore-lock fs_0)))
      (begin
        (lock-acquire lock_0)
        (begin0
          (begin
            (set-fsemaphore-queue-head!
             fs_0
             (let ((list_0 (fsemaphore-queue-head fs_0)))
               (do-remove 'remq w_0 list_0 eq?)))
            (set-fsemaphore-queue-tail!
             fs_0
             (let ((list_0 (fsemaphore-queue-tail fs_0)))
               (do-remove 'remq w_0 list_0 eq?))))
          (lock-release lock_0))))))
(define 1/fsemaphore-wait
  (|#%name|
   fsemaphore-wait
   (lambda (fs_0)
     (begin
       (if (1/fsemaphore? fs_0)
         (void)
         (raise-argument-error 'fsemaphore-wait "fsemaphore?" fs_0))
       (do-fsemaphore-wait fs_0)))))
(define do-fsemaphore-wait
  (lambda (fs_0)
    (begin
      (future-unblock)
      (begin
        (lock-acquire (fsemaphore-lock fs_0))
        (let ((c_0 (fsemaphore-c fs_0)))
          (if (zero? c_0)
            (let ((me-f_0 (1/current-future)))
              (if me-f_0
                (let ((w_0
                       (fsemaphore-waiter4.1
                        me-f_0
                        #f
                        (lambda (w_0) (fsemaphore-remove-waiter! fs_0 w_0)))))
                  (begin
                    (lock-acquire (future*-lock me-f_0))
                    (set-fsemaphore-queue-tail!
                     fs_0
                     (cons w_0 (fsemaphore-queue-tail fs_0)))
                    (future-maybe-notify-stop me-f_0)
                    (set-future*-state! me-f_0 w_0)
                    (lock-release (fsemaphore-lock fs_0))
                    (future-suspend.1 #f #f #f #f)
                    (if (fsemaphore-waiter-granted? w_0)
                      (void)
                      (do-fsemaphore-wait fs_0))))
                (begin
                  (lock-release (fsemaphore-lock fs_0))
                  (call-in-future (lambda () (1/fsemaphore-wait fs_0))))))
            (begin
              (set-fsemaphore-c! fs_0 (sub1 c_0))
              (lock-release (fsemaphore-lock fs_0)))))))))
(define 1/fsemaphore-try-wait?
  (|#%name|
   fsemaphore-try-wait?
   (lambda (fs_0)
     (begin
       (if (1/fsemaphore? fs_0)
         (void)
         (raise-argument-error 'fsemaphore-try-wait? "fsemaphore?" fs_0))
       (let ((lock_0 (fsemaphore-lock fs_0)))
         (begin
           (lock-acquire lock_0)
           (begin0
             (let ((c_0 (fsemaphore-c fs_0)))
               (if (zero? c_0)
                 #f
                 (begin (set-fsemaphore-c! fs_0 (sub1 c_0)) #t)))
             (lock-release lock_0))))))))
(define 1/fsemaphore-count
  (|#%name|
   fsemaphore-count
   (lambda (fs_0)
     (begin
       (if (1/fsemaphore? fs_0)
         (void)
         (raise-argument-error 'fsemaphore-count "fsemaphore?" fs_0))
       (let ((lock_0 (fsemaphore-lock fs_0)))
         (begin
           (lock-acquire lock_0)
           (begin0 (fsemaphore-c fs_0) (lock-release lock_0))))))))
(define 1/unsafe-os-thread-enabled?
  (|#%name| unsafe-os-thread-enabled? (lambda () (threaded?))))
(define 1/unsafe-call-in-os-thread
  (|#%name|
   unsafe-call-in-os-thread
   (lambda (proc_0)
     (begin
       (if (if (procedure? proc_0) (procedure-arity-includes? proc_0 0) #f)
         (void)
         (raise-argument-error
          'unsafe-call-in-os-thread
          "(procedure-arity-includes/c 0)"
          proc_0))
       (if threaded? (void) (raise-unsupported 'unsafe-call-in-os-thread))
       (|#%app|
        fork-pthread
        (lambda ()
          (begin
            (start-atomic)
            (current-thread/in-racket #f)
            (|#%app| proc_0))))
       (void)))))
(define finish_2628
  (make-struct-type-install-properties
   '(os-semaphore)
   3
   0
   #f
   (list (cons prop:authentic #t))
   (current-inspector)
   #f
   '(1 2)
   #f
   'os-semaphore))
(define struct:os-semaphore
  (|#%make-record-type-descriptor|
   |#%racket-base-rtd|
   'os-semaphore
   #f
   (|#%nongenerative-uid| os-semaphore)
   #f
   #f
   '(3 . 1)
   'make-struct-type
   #f
   #f
   #f
   |#%system-inspector|))
(define effect_2703 (finish_2628 struct:os-semaphore))
(define os-semaphore1.1
  (|#%name|
   os-semaphore
   (record-constructor
    (make-record-constructor-descriptor struct:os-semaphore #f #f))))
(define os-semaphore?
  (|#%name| os-semaphore? (record-predicate struct:os-semaphore)))
(define os-semaphore-count
  (|#%name| os-semaphore-count (record-accessor struct:os-semaphore 0)))
(define os-semaphore-mutex
  (|#%name| os-semaphore-mutex (record-accessor struct:os-semaphore 1)))
(define os-semaphore-condition
  (|#%name| os-semaphore-condition (record-accessor struct:os-semaphore 2)))
(define set-os-semaphore-count!
  (|#%name| set-os-semaphore-count! (record-mutator struct:os-semaphore 0)))
(define 1/unsafe-make-os-semaphore
  (|#%name|
   unsafe-make-os-semaphore
   (lambda ()
     (begin
       (if threaded? (void) (raise-unsupported 'unsafe-make-os-semaphore))
       (let ((app_0 (make-mutex)))
         (os-semaphore1.1 0 app_0 (make-condition)))))))
(define 1/unsafe-os-semaphore-post
  (|#%name|
   unsafe-os-semaphore-post
   (lambda (s_0)
     (begin
       (if (os-semaphore? s_0)
         (void)
         (raise-argument-error 'unsafe-os-semaphore-post "os-semaphore?" s_0))
       (mutex-acquire (os-semaphore-mutex s_0))
       (if (zero? (os-semaphore-count s_0))
         (condition-signal (os-semaphore-condition s_0))
         (void))
       (set-os-semaphore-count! s_0 (add1 (os-semaphore-count s_0)))
       (mutex-release (os-semaphore-mutex s_0))))))
(define 1/unsafe-os-semaphore-wait
  (|#%name|
   unsafe-os-semaphore-wait
   (lambda (s_0)
     (begin
       (if (os-semaphore? s_0)
         (void)
         (raise-argument-error 'unsafe-os-semaphore-wait "os-semaphore?" s_0))
       (let ((foreign_0 (future-start-foreign)))
         (begin
           (mutex-acquire (os-semaphore-mutex s_0))
           (letrec*
            ((loop_0
              (|#%name|
               loop
               (lambda ()
                 (if (zero? (os-semaphore-count s_0))
                   (begin
                     (condition-wait
                      (os-semaphore-condition s_0)
                      (os-semaphore-mutex s_0))
                     (loop_0))
                   (set-os-semaphore-count!
                    s_0
                    (sub1 (os-semaphore-count s_0))))))))
            (loop_0))
           (mutex-release (os-semaphore-mutex s_0))
           (if foreign_0 (future-end-foreign foreign_0) (void))))))))
(define raise-unsupported
  (lambda (who_0)
    (raise
     (let ((app_0
            (let ((msg_0 "unsupported on this platform"))
              (error-message->adjusted-string
               who_0
               'racket/primitive
               msg_0
               'racket/primitive))))
       (|#%app| exn:fail:unsupported app_0 (current-continuation-marks))))))
