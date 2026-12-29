(load-relative "loadtest.rktl")

(require racket/future)

(Section 'future)

(test 2
  (let ([futures (make-hasheq)])
    (for/async ([_ (in-range 2)])
      (hash-set! futures (current-future) #t))
    (hash-count futures)))

(test 1
  (let ([futures (make-hasheq)])
    (for/async ([i (in-range 10)])
      #:break (= i 1)
      (hash-set! futures (current-future) #t))
    (hash-count futures)))

(test (void)
  (for*/async ([i (in-range 2)]
               [j (in-range 2)])
    (list i j)))

;; --------------------
;; Futures that run in a future pthread while the main pthread touches
;; them, waits for them, or shuts down their custodian

(let ()
  (define WAIT 20)

  (define (wait-until ready?)
    (define end (+ (current-inexact-milliseconds) (* 1000 WAIT)))
    (let loop ()
      (cond
        [(ready?) #t]
        [((current-inexact-milliseconds) . > . end) #f]
        [else (sleep) (loop)])))

  ;; Creates a future and waits until it is running in a future pthread
  (define (make-running-future thunk)
    (define started? (box #f))
    (define f (future (lambda ()
                        (set-box! started? #t)
                        (thunk))))
    (test #t 'future-started (wait-until (lambda () (unbox started?))))
    ;; let the future get to the point where it is blocked or finished
    (sleep 0.02)
    f)

  ;; Result of calling `thunk` in a thread, or 'timeout or 'died
  (define (thread-result thunk [act void])
    (define t (thread #:keep 'results thunk))
    (act)
    (cond
      [(sync/timeout WAIT t) (thread-wait t (lambda () 'died))]
      [else (kill-thread t) 'timeout]))

  ;; For a test that is about the first use of futures in a process or
  ;; that can hang the process; checks what the expression prints
  (define (test-in-process expected name expr)
    (define exe (find-system-path 'exec-file))
    ;; `subprocess` needs a file-stream port, `#f` or 'stdout for stderr, and the
    ;; current error port is neither when the suite runs through `quiet.rktl`, so
    ;; take a pipe and copy it along instead
    (define-values (sp o i e)
      (subprocess #f #f #f
                  (or (find-executable-path exe) exe)
                  "-l" "racket/base" "-l" "racket/future"
                  "-l" "ffi/unsafe" "-l" "ffi/unsafe/os-thread"
                  "-l" "ffi/unsafe/atomic" "-l" "racket/crypto/kdf"
                  "-e" (format "~s" expr)))
    (close-output-port i)
    ;; drain the pipe as it fills, so that a child writing to stderr cannot block
    (define e-copy (thread (lambda () (copy-port e (current-error-port)))))
    (unless (sync/timeout WAIT sp)
      (subprocess-kill sp #t)
      (sync sp))
    (define r (read-bytes 1000 o))
    (close-input-port o)
    (thread-wait e-copy)
    (close-input-port e)
    (test expected name (if (eof-object? r) "" (bytes->string/utf-8 r)))
    (test 0 name (subprocess-status sp)))

  ;; The first future in a process is created by a would-be future
  (test-in-process "in" 'future-in-would-be-future
                   '(write (touch (would-be-future (lambda () (touch (future (lambda () 'in))))))))

  ;; Shutdown while a future is in a foreign call or a similar wait. A
  ;; shutdown must not wait for the call, but the future must not
  ;; continue after the call.
  (when (futures-enabled?)
    (define setup
      '(begin
         (define c (make-custodian))
         (define (run-future thunk)
           (define started? (box #f))
           (define f #f)
           (parameterize ([current-custodian c])
             (thread-wait
              (thread (lambda ()
                        (set! f (future (lambda ()
                                          (set-box! started? #t)
                                          (thunk))))))))
           (let loop () (unless (unbox started?) (sleep) (loop)))
           (sleep 0.05)
           f)
         ;; calls `callback` in the main thread, and waits for it
         (define (call-foreign callback)
           (define buf (malloc 8 'raw))
           (qsort buf 2 4 (lambda (a b) (callback) 0))
           (free buf))
         (define qsort
           (get-ffi-obj "qsort" (and (eq? 'windows (system-type)) (ffi-lib "msvcrt"))
                        (_fun #:blocking? #t
                              _pointer _intptr _intptr
                              (_fun #:async-apply (lambda (th) (th)) _pointer _pointer -> _int)
                              -> _void)))))
    (test-in-process
     "(shutdown #f done #t)" 'shutdown-during-wait
     `(begin
        ,setup
        (define s (make-os-semaphore))
        (define continued? (box #f))
        (define f (run-future (lambda ()
                                (os-semaphore-wait s)
                                (set-box! continued? #t)
                                'done)))
        (custodian-shutdown-all c)
        (os-semaphore-post s)
        (sleep 0.05)
        (define c? (unbox continued?))
        (write (list 'shutdown c? (touch f) (unbox continued?)))))
    (test-in-process
     "exiting" 'exit-during-wait
     `(begin
        ,setup
        (define f (run-future (lambda () (os-semaphore-wait (make-os-semaphore)))))
        (write 'exiting)))
    ;; In uninterruptible mode, the future runs until the end of that mode
    (test-in-process
     "(shutdown (in) done (in out))" 'shutdown-during-uninterruptible-wait
     `(begin
        ,setup
        (define s (make-os-semaphore))
        (define progress (box '()))
        (define f (run-future (lambda ()
                                (call-as-uninterruptible
                                 (lambda ()
                                   (os-semaphore-wait s)
                                   (set-box! progress '(in))))
                                (set-box! progress '(in out))
                                'done)))
        (custodian-shutdown-all c)
        (os-semaphore-post s)
        (sleep 0.05)
        (define p (unbox progress))
        (write (list 'shutdown p (touch f) (unbox progress)))))
    (test-in-process
     "exiting" 'exit-during-uninterruptible-wait
     `(begin
        ,setup
        (define f (run-future (lambda ()
                                (call-as-uninterruptible
                                 (lambda () (os-semaphore-wait (make-os-semaphore)))))))
        (write 'exiting)))
    (test-in-process
     "(callback #f done)" 'shutdown-in-callback-of-uninterruptible-foreign-call
     `(begin
        ,setup
        (define called (make-semaphore))
        (define continued? (box #f))
        (define f (run-future (lambda ()
                                (call-as-uninterruptible
                                 (lambda ()
                                   (call-foreign (lambda ()
                                                   (custodian-shutdown-all c)
                                                   (semaphore-post called)))))
                                (set-box! continued? #t)
                                'done)))
        (sync called)
        (sleep 0.05)
        (define c? (unbox continued?))
        (write (list 'callback c? (touch f)))))
    ;; The main thread holds a lock that the future is waiting for
    (test-in-process
     "(shutdown (wait) done (wait in out))" 'shutdown-while-holding-lock
     `(begin
        ,setup
        (define l (make-uninterruptible-lock))
        (define locked? (box #f))
        (define progress (box '()))
        (define (add! v) (set-box! progress (append (unbox progress) (list v))))
        (define f (run-future (lambda ()
                                (let loop () (unless (unbox locked?) (loop)))
                                (add! 'wait)
                                (uninterruptible-lock-acquire l)
                                (add! 'in)
                                (uninterruptible-lock-release l)
                                (add! 'out)
                                'done)))
        (define p
          (begin
            (uninterruptible-lock-acquire l)
            (set-box! locked? #t)
            (let loop () (unless (pair? (unbox progress)) (loop)))
            (let ([end (+ (current-inexact-milliseconds) 50)])
              (let loop () (when (< (current-inexact-milliseconds) end) (loop))))
            (custodian-shutdown-all c)
            (begin0
              (unbox progress)
              (uninterruptible-lock-release l))))
        (write (list 'shutdown p (touch f) (unbox progress)))))
    ;; A primitive that takes much longer than `WAIT` if a shutdown or exit
    ;; waits for it. A garbage collection would wait, too, so before the
    ;; primitive starts, everything is compiled and the worker threads are
    ;; started; with hundreds of processors, starting them allocates enough
    ;; to trigger a collection.
    (when ((dynamic-require 'racket/private/crypto-core 'crypto-primitives-available?))
      (test-in-process
       "shutdown" 'shutdown-during-crypto-primitive
       `(let ()
          ,setup
          (touch (future void))
          (sleep 0.1)
          (collect-garbage)
          (define f (run-future (lambda ()
                                  (argon2id #"password" #"saltsaltsaltsalt"
                                            #:iterations 1000000 #:memory 1024 #:length 32))))
          (custodian-shutdown-all c)
          (write 'shutdown))))
    (test-in-process
     "(callback #f done)" 'shutdown-in-callback-of-foreign-call
     `(begin
        ,setup
        (define called (make-semaphore))
        (define continued? (box #f))
        (define f (run-future (lambda ()
                                (call-foreign (lambda ()
                                                (custodian-shutdown-all c)
                                                (semaphore-post called)))
                                (set-box! continued? #t)
                                'done)))
        (sync called)
        (sleep 0.05)
        (define c? (unbox continued?))
        (write (list 'callback c? (touch f)))))
    (test-in-process
     "" 'exit-in-callback-of-foreign-call
     `(begin
        ,setup
        (define f (run-future (lambda () (call-foreign (lambda () (exit 0))))))
        (sleep ,WAIT)
        (write 'not-reached)))
    ;; A foreign call that can escape through an exception
    (test-in-process
     "(5 5)" 'callback-exns-in-future
     `(begin
        ,setup
        (define abs/exns
          (get-ffi-obj "abs" (and (eq? 'windows (system-type)) (ffi-lib "msvcrt"))
                       (_fun #:callback-exns? #t _int -> _int)))
        (define f (run-future (lambda () (abs/exns -5))))
        (define t (thread #:pool 'own #:keep 'results (lambda () (abs/exns -5))))
        (write (list (touch f) (thread-wait t))))))

  (when (futures-enabled?)
    ;; Touch a future that is waiting on an fsemaphore
    (for/and ([i (in-range 20)])
      (define s (make-fsemaphore 0))
      (define f (make-running-future (lambda () (fsemaphore-wait s) 'posted)))
      (define r (thread-result (lambda () (touch f))
                               (lambda ()
                                 (sleep 0.01) ; let the thread touch
                                 (thread (lambda () (fsemaphore-post s))))))
      (test 'posted 'touch-future-in-fsemaphore-wait r)
      (eq? r 'posted))

    ;; Wait on an fsemaphore in a thread while a parallel thread is running
    (let ()
      (define spinning? (box #f))
      (define spin-t (thread #:pool 'own
                             (lambda ()
                               (set-box! spinning? #t)
                               (let loop () (loop)))))
      (test #t 'spinning (wait-until (lambda () (unbox spinning?))))
      (for/and ([i (in-range 5)])
        (define s (make-fsemaphore 0))
        (define r (thread-result (lambda () (fsemaphore-wait s) 'posted)
                                 (lambda ()
                                   (sleep 0.01)
                                   (thread (lambda () (fsemaphore-post s))))))
        (test 'posted 'fsemaphore-wait-in-thread r)
        (eq? r 'posted))
      (kill-thread spin-t))

    ;; A future is not running when a shutdown of its custodian returns
    (for ([nested? (in-list '(#f #t))])
      ;; stop at the first failure, because the future keeps running
      (for/and ([i (in-range 20)])
        (define c (make-custodian))
        (define count (box 0))
        (define (make)
          (future (lambda ()
                    (let loop ([n 1])
                      (set-box! count n)
                      (loop (add1 n))))))
        (parameterize ([current-custodian c])
          (thread (lambda ()
                    (if nested?
                        (touch (would-be-future make))
                        (make)))))
        (test #t 'counting (wait-until (lambda () (positive? (unbox count)))))
        (custodian-shutdown-all c)
        (define n (unbox count))
        (sleep 0.01)
        (define stopped? (= n (unbox count)))
        (test #t (list 'future-stopped-by-custodian nested?) stopped?)
        stopped?))

    ;; An exception that is raised in a future pthread is handled in the
    ;; context of `touch`, whether or not it is an `exn` structure
    (let ()
      (define (check expected thunk)
        (define f (make-running-future thunk))
        (test expected 'raise-in-future
              (thread-result
               (lambda ()
                 (with-handlers ([(lambda (x) #t) (lambda (x) (list 'caught x))])
                   (touch f)))))
        (test 'aborted 'raise-in-future
              (thread-result
               (lambda ()
                 (with-handlers ([exn:fail? (lambda (x) 'aborted)])
                   (touch f))))))
      (check '(caught oops) (lambda () (raise 'oops)))
      (check '(caught oops) (lambda () (raise 'oops #f)))
      (check '(caught 5) (lambda () (with-handlers ([string? values]) (raise 5))))
      (check '(caught (2 (1 oops)))
             (lambda ()
               (call-with-exception-handler
                (lambda (x) (list 2 x))
                (lambda ()
                  (call-with-exception-handler
                   (lambda (x) (list 1 x))
                   (lambda () (raise 'oops)))))))
      ;; a handler moves the future to the touching thread
      (check '(caught (1 oops))
             (lambda ()
               (call-with-exception-handler
                (lambda (x) (semaphore-wait (make-semaphore 1)) (list 1 x))
                (lambda () (raise 'oops)))))
      ;; handled within the future
      (define f (make-running-future
                 (lambda () (with-handlers ([symbol? (lambda (x) (list 'inside x))])
                              (raise 'oops)))))
      (test '(inside oops) touch f)
      (test '(inside oops) touch f))

    ;; An exception in a future is raised in the context of a `touch` by
    ;; another future, even if that future is waiting already
    (define (spin ms)
      (define end (+ ms (current-inexact-milliseconds)))
      (let loop ()
        (when ((current-inexact-milliseconds) . < . end)
          (loop))))
    (for ([wait '(0 0.02 0.1)])
      (define s (future (lambda ()
                          (spin 50)
                          (current-thread) ; blocks
                          (raise 'from-s))))
      (define f (future (lambda ()
                          ;; `with-handlers` would block before the `touch`
                          (let/ec k
                            (call-with-exception-handler
                             (lambda (x) (k (list 'f x)))
                             (lambda () (touch s)))))))
      (define g (future (lambda () (list 'g (touch f)))))
      (sleep wait)
      (test '(g (f from-s)) 'raise-to-waiting-future (thread-result (lambda () (touch g))))
      (test '(f from-s) touch f))

    ;; ----------------------------------------
    ;; fsemaphores and stopped threads

    (for ([pool '(#f own)])
      ;; a post while the thread is suspended
      (let ()
        (define fs (make-fsemaphore 0))
        (define t (thread #:pool pool #:keep 'results (lambda () (fsemaphore-wait fs) 'got)))
        (sleep 0.02)
        (thread-suspend t)
        (fsemaphore-post fs)
        (test 1 'fsemaphore-count-suspended (fsemaphore-count fs))
        (thread-resume t)
        (test 'got (list 'fsemaphore-suspend pool)
              (thread-result (lambda () (thread-wait t))))
        (test 0 fsemaphore-count fs))
      ;; suspend and resume first
      (let ()
        (define fs (make-fsemaphore 0))
        (define t (thread #:pool pool #:keep 'results (lambda () (fsemaphore-wait fs) 'got)))
        (sleep 0.02)
        (thread-suspend t)
        (thread-resume t)
        (sleep 0.02)
        (fsemaphore-post fs)
        (test 'got (list 'fsemaphore-suspend+resume pool)
              (thread-result (lambda () (thread-wait t)))))
      ;; a break, and then a killed thread; neither one uses up a post
      (let ()
        (define fs (make-fsemaphore 0))
        (define t (thread #:pool pool #:keep 'results
                          (lambda ()
                            (with-handlers ([exn:break? (lambda (x) 'break)])
                              (fsemaphore-wait fs)
                              'got))))
        (sleep 0.02)
        (break-thread t)
        (test 'break (list 'fsemaphore-break pool)
              (thread-result (lambda () (thread-wait t))))
        (define t2 (thread #:pool pool (lambda () (fsemaphore-wait fs))))
        (sleep 0.02)
        (kill-thread t2)
        (fsemaphore-post fs)
        (test 1 (list 'fsemaphore-count-break+kill pool) (fsemaphore-count fs)))
      ;; an ignored break
      (let ()
        (define fs (make-fsemaphore 0))
        (define t (thread #:pool pool #:keep 'results
                          (lambda ()
                            (with-handlers ([exn:break? (lambda (x) 'late-break)])
                              (parameterize-break #f
                                (fsemaphore-wait fs)
                                (fsemaphore-wait fs))
                              (sleep)
                              'got))))
        (sleep 0.02)
        (break-thread t)
        (sleep 0.02)
        (fsemaphore-post fs)
        (fsemaphore-post fs)
        (test 'late-break (list 'fsemaphore-ignored-break pool)
              (thread-result (lambda () (thread-wait t))))
        (test 0 fsemaphore-count fs)))

    ;; a break that arrives while the thread waits for a pool worker after
    ;; it moved back from its Racket thread, just before `fsemaphore-wait`;
    ;; the pool's only worker is kept busy, so the thread waits in the queue
    (let ()
      (define pool (make-parallel-thread-pool 1))
      (define stop? #f)
      (define spinner (thread #:pool pool (lambda () (let loop () (unless stop? (loop))))))
      (test #f 'fsemaphore-break-while-queued
            (for/or ([i (in-range 20)])
              (define fs (make-fsemaphore 0))
              (define ready (make-semaphore))
              (define t (parameterize-break #f
                          (thread #:pool pool #:keep 'results
                                  (lambda ()
                                    (with-handlers ([exn:break? (lambda (x) 'break)])
                                      (parameterize-break #t
                                        (sleep 0)
                                        (semaphore-post ready)
                                        (fsemaphore-wait fs)
                                        'got))))))
              (sync/timeout WAIT ready)
              (break-thread t)
              (define r (and (sync/timeout WAIT t) (thread-wait t)))
              (kill-thread t)
              (and (not (eq? r 'break)) (list i r))))
      (set! stop? #t)
      (thread-wait spinner)
      (parallel-thread-pool-close pool))

    ;; a break to a thread in `fsemaphore-wait` is delivered while other
    ;; threads of the same pool keep moving to and from their Racket threads
    (let ()
      (define pool (make-parallel-thread-pool 3))
      (define stop? #f)
      (define churn-s (make-semaphore))
      (define churners
        (for/list ([i (in-range 2)])
          (thread #:pool pool (lambda ()
                                (let loop ()
                                  (unless stop?
                                    (semaphore-post churn-s)
                                    (loop)))))))
      (define fs (make-fsemaphore 0))
      (define ready (make-semaphore))
      (define caught (make-semaphore))
      (define t (parameterize-break #f
                  (thread #:pool pool
                          (lambda ()
                            (let loop ()
                              (with-handlers* ([exn:break? (lambda (x) (semaphore-post caught))])
                                (parameterize-break #t
                                  (semaphore-post ready)
                                  (let wait-loop ()
                                    (fsemaphore-wait fs)
                                    (wait-loop))))
                              (loop))))))
      (test #f 'fsemaphore-break-with-busy-pool
            (for/or ([i (in-range 300)])
              (sync/timeout WAIT ready)
              (sleep (* 0.0001 (random 10)))
              (break-thread t)
              (and (not (sync/timeout WAIT caught)) i)))
      (kill-thread t)
      (set! stop? #t)
      (for-each thread-wait churners)
      (parallel-thread-pool-close pool))

    ;; every post is received by a thread, even if threads are stopped
    ;; and started at the same time
    (let ()
      (define N 4)
      (define POSTS 2000)
      (define fs (make-fsemaphore 0))
      (define done (make-semaphore))
      (define ts (for/list ([i (in-range N)])
                   (thread #:pool 'own
                           (lambda ()
                             (let loop ()
                               (fsemaphore-wait fs)
                               (semaphore-post done)
                               (loop))))))
      (define stopper
        (thread (lambda ()
                  (let loop ()
                    (for ([t (in-list ts)])
                      (thread-suspend t)
                      (sleep)
                      (thread-resume t))
                    (loop)))))
      (define poster
        (thread #:pool 'own
                (lambda ()
                  (for ([i (in-range POSTS)])
                    (fsemaphore-post fs)
                    (spin 0.01)))))
      (test POSTS 'fsemaphore-posts-received
            (for/sum ([i (in-range POSTS)])
              #:break (not (sync/timeout WAIT done))
              1))
      (kill-thread stopper)
      (for-each kill-thread ts)
      (test 0 fsemaphore-count fs))

    ;; ----------------------------------------
    ;; After many threads have gone through a pool, all threads in the
    ;; pool still share its OS threads; use several pools, because a lost
    ;; update of a pool's count of idle OS threads does not always happen

    (test #t 'pool-shared
          (for/and ([round 5])
            (define pool (make-parallel-thread-pool 2))
            (for-each thread-wait
                      (for/list ([k (in-range 4)])
                        (thread #:pool pool (lambda () (for ([i (in-range 3000)]) (sleep 0))))))
            (define counts (for/list ([i (in-range 4)]) (box 0)))
            (define ts (for/list ([b (in-list counts)])
                         (thread #:pool pool
                                 (lambda ()
                                   (let loop ([n 1])
                                     (set-box! b n)
                                     (loop (add1 n)))))))
            (begin0
              (wait-until (lambda () (for/and ([b (in-list counts)]) (positive? (unbox b)))))
              (for-each kill-thread ts)
              (parallel-thread-pool-close pool))))))

(report-errs)
