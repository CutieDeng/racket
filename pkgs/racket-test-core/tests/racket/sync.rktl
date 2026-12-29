
(load-relative "loadtest.rktl")

(require ffi/unsafe/schedule
         (only-in ffi/unsafe/atomic start-atomic end-atomic))

(Section 'synchronization)

(define SYNC-SLEEP-DELAY 0.025)
(define SYNC-BUSY-DELAY 0.1) ; go a little slower to check busy waits

(define starting-monotonic-time (current-inexact-monotonic-milliseconds))

;; ----------------------------------------
;;  Semaphore peeks

(let* ([s (make-semaphore)]
       [p (semaphore-peek-evt s)]
       [ch (make-channel)])
  (test #t semaphore? s)
  (test #t semaphore-peek-evt? p)
  (test #f semaphore? p)
  (test #f semaphore-peek-evt? s)
  (test #f sync/timeout 0 s p)
  (test #f sync/timeout 0 s p)
  (test 'nope sync/timeout (lambda () 'nope) s p)
  (semaphore-post s)
  (test p sync/timeout 0 p)
  (test p sync p)
  (test s sync s)
  (test #f sync/timeout 0 p)
  (thread (lambda () (sync (system-idle-evt)) (semaphore-post s)))
  (test p sync p)
  (test p sync p)
  (test p sync/timeout (lambda () 'nope) p)
  (test s sync s)
  (test #f sync/timeout 0 p)
  (thread (lambda () (sync/timeout 0 p) (channel-put ch 7)))
  (thread (lambda () (sync/timeout 0 p) (channel-put ch 7)))
  (thread (lambda () (sync/timeout 0 p) (channel-put ch 7)))
  (semaphore-post s)
  (test 7 channel-get ch)
  (test 7 channel-get ch)
  (test 7 channel-get ch)
  (test #f channel-try-get ch)
  (thread (lambda () (channel-put ch 9)))
  (sync (system-idle-evt))
  (test 9 channel-try-get ch)
  (test #f channel-try-get ch))

(arity-test semaphore-peek-evt 1 1)
(err/rt-test (semaphore-peek-evt #f))
(err/rt-test (semaphore-peek-evt (semaphore-peek-evt (make-semaphore))))

;; ----------------------------------------
;; Channels

(arity-test make-channel 0 0)

(let ([c (make-channel)]
      [v 'nope])
  (test #f sync/timeout 0 c)
  (thread (lambda () (sync (system-idle-evt)) (set! v (channel-get c))))
  (test (void) channel-put c 10)
  (sync (system-idle-evt))
  (test 10 'thread-v v)
  (thread (lambda () (sync (system-idle-evt)) (channel-put c 11)))
  (test #f sync/timeout 0 c)
  (test 11 sync c)
  (let ([p (channel-put-evt c 45)])
    (test #t channel-put-evt? p)
    (test #f channel-put-evt? c)
    (thread (lambda () (sync (system-idle-evt)) (set! v (sync c))))
    (test #f sync/timeout 0 p)
    (test p sync p)
    (test #f sync/timeout 0 p)
    (sync (system-idle-evt))
    (test 45 'thread-v v))
  ;;;;; Make sure break/kill before action => break/kill only
  ;; get:
  (let ([try (lambda (break-thread)
	       (let ([t (thread (lambda ()
				  (set! v (channel-get c))))])
		 (test #t thread-running? t)
		 (sync (system-idle-evt))
		 (test #t thread-running? t)
		 (test (void) break-thread t)
		 (test #f sync/timeout 0 (channel-put-evt c 32))
                 (sync (system-idle-evt))
		 (test #f thread-running? t)
		 (test 45 'old-v v)))])
    (try break-thread)
    (try kill-thread))
  ;; put:
  (let ([try (lambda (break-thread)
	       (let ([t (thread (lambda () (channel-put c 17)))])
		 (test #t thread-running? t)
		 (sync (system-idle-evt))
		 (test #t thread-running? t)
		 (test (void) break-thread t)
		 (test #f sync/timeout 0 c)
		 (sync (system-idle-evt))
		 (test #f thread-running? t)))])
    (try break-thread)
    (try kill-thread))
  ;; put in main thread:
  (let ([t (current-thread)])
    (thread (lambda () 
	      (sync (system-idle-evt))
	      (break-thread t) 
	      (set! v (channel-get c)))))
  (test 77
	'broken
	(with-handlers ([exn:break? (lambda (x) 77)])
	  (sync (channel-put-evt c 32))))
  (test 45 'old-v v)
  (channel-put c 89)
  (sync (system-idle-evt))
  (test 89 'new-v v)
  ;; get in main thread:
  (let ([t (current-thread)])
    (thread (lambda () 
	      (sync (system-idle-evt))
	      (break-thread t) 
	      (channel-put c 66))))
  (test 99
	'broken
	(with-handlers ([exn:break? (lambda (x) 99)])
	  (sync c)))
  (test 66 sync/timeout 0 c)

  ;;; Can't sync with self!
  (test #f sync/timeout 0 c (channel-put-evt c 100))
  ;; Test cross sync:
  (let ([c2 (make-channel)]
	[ok-result? (lambda (r)
		      (or (eq? r 100) (evt? r)))])
    (thread (lambda () (channel-put c2 (sync c (channel-put-evt c 100)))))
    (thread (lambda () (channel-put c2 (sync c (channel-put-evt c 100)))))
    (test #t ok-result? (channel-get c2))
    (test #t ok-result? (channel-get c2))))

;; ----------------------------------------
;; Alarms

;; These tests are inherently flaky, because they rely on Racket
;; running fast enough relative to wall-clock time.

(when (run-unreliable-tests? 'timing)
  
  (test #f sync/timeout 0.1 (alarm-evt (+ (current-inexact-milliseconds) 200)))
  (test 'ok sync/timeout 0.1
        (wrap-evt
         (alarm-evt (+ (current-inexact-milliseconds) 50))
         (lambda (x) 'ok)))
  (test 'ok sync/timeout 100
        (wrap-evt
         (alarm-evt (+ (current-inexact-milliseconds) 50))
         (lambda (x) 'ok)))

  (test #f sync/timeout 0.1 (alarm-evt (+ (current-inexact-monotonic-milliseconds) 200) #t))
  (test 'ok sync/timeout 0.1
        (wrap-evt
         (alarm-evt (+ (current-inexact-monotonic-milliseconds) 50) #t)
         (lambda (x) 'ok)))
  (test 'ok sync/timeout 100
        (wrap-evt
         (alarm-evt (+ (current-inexact-monotonic-milliseconds) 50) #t)
         (lambda (x) 'ok))))

;; ----------------------------------------
;; Waitable sets

(err/rt-test (choice-evt 7))
(err/rt-test (choice-evt (make-semaphore) 7))

(arity-test choice-evt 0 -1)

(test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt))
(test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt) (choice-evt))
(test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt (choice-evt) (choice-evt)))

(let ([s1 (make-semaphore)]
      [s2 (make-semaphore)]
      [s3 (make-semaphore)])
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2 s3))
  (semaphore-post s2)
  (test s2 sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2 s3))
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2 s3))
  (let ([set (choice-evt s1 s2 s3)])
    (test #f sync/timeout SYNC-SLEEP-DELAY set)
    (semaphore-post s2)
    (test s2 sync/timeout SYNC-SLEEP-DELAY set)
    (test #f sync/timeout SYNC-SLEEP-DELAY set))
  (thread (lambda () (sleep) (semaphore-post s3)))
  (sync (system-idle-evt))
  (test s3 sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2 s3))
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2 s3))
  (semaphore-post s3)
  (test s3 sync/timeout SYNC-SLEEP-DELAY s1 (choice-evt s2 s3))
  (test #f sync/timeout SYNC-SLEEP-DELAY s1 (choice-evt s2 s3))
  (semaphore-post s3)
  (test s3 sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2) s3)
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 s2) s3)
  (let ([set (choice-evt s1 s2)])
    (test #f sync/timeout SYNC-SLEEP-DELAY s1 set s3)
    (semaphore-post s2)
    (test s2 sync/timeout SYNC-SLEEP-DELAY set s3)
    (test #f sync/timeout SYNC-SLEEP-DELAY set s3))
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 (choice-evt s2 s3)))
  (semaphore-post s3)
  (test s3 sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 (choice-evt s2 s3)))
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt s1 (choice-evt s2 s3)))
  (semaphore-post s3)
  (test s3 sync/timeout SYNC-SLEEP-DELAY (choice-evt (choice-evt s1 s2) s3))
  (test #f sync/timeout SYNC-SLEEP-DELAY (choice-evt (choice-evt s1 s2) s3))
  (let ([set (choice-evt s1 (choice-evt s2 s3))])
    (test #f sync/timeout SYNC-SLEEP-DELAY set)
    (semaphore-post s3)
    (test s3 sync/timeout SYNC-SLEEP-DELAY set)
    (test #f sync/timeout SYNC-SLEEP-DELAY set))

  (let* ([c (make-channel)]
	 [set (choice-evt s1 s2 c)])
    (test #f sync/timeout SYNC-SLEEP-DELAY set)
    (thread (lambda () (channel-put c 12)))
    (sync (system-idle-evt))
    (test 12 sync/timeout SYNC-SLEEP-DELAY set)
    (test #f sync/timeout SYNC-SLEEP-DELAY set)
    (let* ([p (channel-put-evt c 85)]
	   [set (choice-evt s1 s2 p)])
      (test #f sync/timeout SYNC-SLEEP-DELAY set)
      (thread (lambda () (channel-get c)))
      (sync (system-idle-evt))
      (test p sync/timeout SYNC-SLEEP-DELAY set)
      (test #f sync/timeout SYNC-SLEEP-DELAY set))))

(test 77 sync/timeout 
      #f 
      (wrap-evt (make-semaphore) void) 
      (guard-evt 
       (lambda () 
	 (choice-evt 
	  (make-semaphore) (make-semaphore) (make-semaphore) (make-semaphore) 
	  (make-semaphore) (make-semaphore) (make-semaphore) (make-semaphore) 
	  (let ([sema (make-semaphore 1)])
	    (wrap-evt sema (lambda (x)
                             (test sema values x)
                             77)))))))

;; More alarms:
(let ([make-delay
       (lambda (amt)
	 (guard-evt
	  (lambda ()
	    (wrap-evt
	     (alarm-evt (+ (current-inexact-milliseconds) (* 1000 amt)))
	     (lambda (v) amt)))))])
  (define fast SYNC-SLEEP-DELAY)
  (define slow1 (* 100 SYNC-SLEEP-DELAY))
  (define slow2 (* 99 SYNC-SLEEP-DELAY))
  (test #f sync/timeout fast (make-delay slow1) (make-delay slow1))
  (test fast sync/timeout slow1 (make-delay fast) (make-delay slow2))
  (test fast sync/timeout slow1 (make-delay slow2) (make-delay fast))
  (test fast sync/timeout slow2 (make-delay fast) (make-delay slow1))
  (test fast sync/timeout slow2 (make-delay slow1) (make-delay fast))
  (test fast sync/timeout slow2
	(choice-evt (make-delay slow1) (make-delay fast))))

;;check flattening of choice evts returned by a guard:
(let ()
  (define s1 (make-semaphore))
  (define s2 (make-semaphore))
  (define s3 (make-semaphore))
  (define s4 (make-semaphore))
  
  (define evt1 (choice-evt s1 s2))
  (define evt2 (choice-evt s3 s4))

  (thread (lambda () 
            (sync (system-idle-evt))
            (semaphore-post
             (list-ref (list s1 s2 s3 s4)
                       (random 4)))))

  (test #t
        semaphore?
        (sync (guard-evt
               (lambda ()
                 (choice-evt evt1 evt2))))))

;; ----------------------------------------
;; Wrapped waitables

(arity-test wrap-evt 2 2)

(err/rt-test (wrap-evt 1 void))
(err/rt-test (wrap-evt (make-semaphore) 10))

(test 17 sync (wrap-evt (make-semaphore 1) (lambda (sema) 17)))
(test 17 sync (choice-evt
               (make-semaphore)
               (wrap-evt (make-semaphore 1) (lambda (sema) 17))))
(test #t sync (wrap-evt (make-semaphore 1) semaphore?))
(test 18 'sync
      (let ([n 17]
	    [s (make-semaphore)])
	(thread (lambda () (sync (system-idle-evt)) (semaphore-post s)))
	(sync 
         (wrap-evt 
          s 
          (lambda (sema) (set! n (add1 n)) n))
         (wrap-evt 
          s 
          (lambda (sema) (set! n (add1 n)) n)))))

(let ([c (make-channel)])
  (thread (lambda () (channel-put c 76)))
  (test 77 sync (wrap-evt c add1)))

(test 78 sync 
      (wrap-evt (choice-evt (make-semaphore 1) (make-semaphore 1))
			     (lambda (x) 78)))

(test-values '() (lambda () (sync (wrap-evt always-evt (lambda (x) (values))))))
(test-values '(1 2) (lambda () (sync (wrap-evt always-evt (lambda (x) (values 1 2))))))
(test-values '(1 2 3) (lambda () (sync (wrap-evt (wrap-evt always-evt
                                                           (lambda (_) (values 1 2)))
                                                 (lambda (a b) (values a b 3))))))

(err/rt-test (sync (wrap-evt always-evt (lambda () #f))))
(err/rt-test (sync (wrap-evt always-evt (lambda (a b) #f))))

;; ----------------------------------------
;; handle evt

(test 10 sync (handle-evt always-evt (lambda (x) 10)))
(test 11 sync (handle-evt (wrap-evt always-evt (lambda (x) 10)) add1))
(test-values '(1 2) (lambda () (sync (handle-evt always-evt (lambda (x) (values 1 2))))))
(test-values '(1 2 3) (lambda () (sync (handle-evt (wrap-evt always-evt
                                                             (lambda (_) (values 1 2)))
                                                   (lambda (a b) (values a b 3))))))
(err/rt-test (sync (handle-evt always-evt (lambda () #f))))
(err/rt-test (sync (handle-evt always-evt (lambda (a b) #f))))

;; check tail call via loop:
(test 'ok sync (let loop ([n 1000000])
                 (if (zero? n)
                     (handle-evt always-evt (lambda (x) 'ok))
                     (sync
                      (handle-evt always-evt (lambda (x) (loop (sub1 n))))))))

;; cac wrap a `handle-evt' with a wrap or another handle, although it
;; defeats tail behavior of the `handle-evt'.
(test (list (void)) sync (handle-evt (handle-evt always-evt void) list))
(test (box (void)) sync (wrap-evt (handle-evt always-evt void) box))
(test (vector (void)) sync (handle-evt (choice-evt (handle-evt always-evt void) never-evt) vector))
(test (void) sync (chaperone-evt (handle-evt always-evt void) (lambda (x) (values x values))))

;; can handle a wrap evt:
(test #t evt? (handle-evt (wrap-evt always-evt void) void))
(test #t evt? (handle-evt (choice-evt (wrap-evt always-evt void)
                                      (wrap-evt never-evt void))
                          void))

(test #t handle-evt? (handle-evt always-evt void))
(test #t handle-evt? (choice-evt (wrap-evt always-evt void) (handle-evt always-evt void)))
(test #f handle-evt? (wrap-evt always-evt void))
(test #f handle-evt? (choice-evt (wrap-evt always-evt void) (wrap-evt always-evt void)))

(let ()
  (define (check-handle evt)
    (test 'yes 'handle-evt-tail
          (with-continuation-mark
           'here 'yes
           (sync (handle-evt evt
                             (lambda (v)
                               (call-with-immediate-continuation-mark
                                'here
                                (lambda (v) v))))))))
  (check-handle always-evt)
  (let ([t (thread (lambda () (void)))])
    (check-handle (thread-dead-evt t))))

;; ----------------------------------------
;; Nack waitables

(arity-test nack-guard-evt 1 1)
(arity-test guard-evt 1 1)

(err/rt-test (nack-guard-evt 10))
(err/rt-test (nack-guard-evt (lambda () 10)))
(err/rt-test (guard-evt 10))
(err/rt-test (guard-evt (lambda (x) 10)))

(let ([s (make-semaphore 1)]
      [nack-try-wait? (lambda (n)
                        (unless (evt? n)
                          (error "NACK isn't ready for try-wait"))
			(let ([v (sync/timeout 0 n)])
			  (when v
			    (test #t void? v)
			    (test (void) sync n))
			  (and v #t)))])
  (test s sync (nack-guard-evt (lambda (nack) s)))
  (test #f semaphore-try-wait? s)
  (semaphore-post s)
  (let ([v #f])
    (test #f sync/timeout 0
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            (make-semaphore))))
    (test #t nack-try-wait? v)
    (set! v #f)
    (test #f sync/timeout SYNC-SLEEP-DELAY
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            (make-semaphore))))
    (test #t nack-try-wait? v)
    (set! v #f)
    (test #f sync/timeout 0
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            (make-semaphore)))
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            (make-semaphore))))
    (test #t nack-try-wait? v)
    (set! v #f)
    (test #f sync/timeout SYNC-SLEEP-DELAY
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            (make-semaphore)))
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            (make-semaphore))))
    (test #t nack-try-wait? v)
    (set! v #f)
    (test #f sync/timeout SYNC-SLEEP-DELAY
	  (choice-evt 
	   (nack-guard-evt (lambda (nack) 
                             (set! v nack)
                             (make-semaphore)))
	   (nack-guard-evt (lambda (nack) 
                             (set! v nack)
                             (make-semaphore)))))
    (test #t nack-try-wait? v)
    (set! v #f)
    (test s sync/timeout 0
	  (nack-guard-evt (lambda (nack) 
                            (set! v nack)
                            s)))
    (test #f nack-try-wait? v) ; ... but not an exception!
    (semaphore-post s)
    (set! v #f)
    (let loop ()
      (test s sync/timeout 0
	    (nack-guard-evt (lambda (nack) 
                              (set! v nack)
                              (make-semaphore)))
	    s)
      (if v
	  (test #t nack-try-wait? v)
	  (begin  ; tried the 2nd first, so do test again
	    (semaphore-post s)
	    (loop))))
    (set! v #f)
    (let loop ()
      (err/rt-test (sync/timeout 0
				 (nack-guard-evt (lambda (nack) 
						   (set! v nack)
						   (make-semaphore)))
				 (nack-guard-evt (lambda (nack)
						   (/ 1 0))))
		   exn:fail:contract:divide-by-zero?)
      (if v
	  (test #t nack-try-wait? v)
	  (loop)))
    (set! v #f)
    (let loop ()
      (err/rt-test (sync/timeout 0
				 (nack-guard-evt (lambda (nack)
						   (/ 10 0)))
				 (nack-guard-evt (lambda (nack) 
						   (set! v nack)
						   (make-semaphore))))
		   exn:fail:contract:divide-by-zero?)
      (if v
	  (begin
	    (set! v #f)
	    (loop))
	  (test #t not v)))
    (set! v null)
    (test #f sync/timeout 0
	  (nack-guard-evt (lambda (nack) 
			    (set! v (cons nack v))
			    (make-semaphore)))
	  (nack-guard-evt (lambda (nack) 
			    (set! v (cons nack v))
			    (make-semaphore))))
    (test '(#t #t) map nack-try-wait? v)

    ;; Check that thread kill also implies nack:
    (set! v #f)
    (let* ([ready (make-semaphore)]
	   [t (thread (lambda ()
			(sync/timeout 
			 #f
			 (nack-guard-evt
			  (lambda (nack)
			    (set! v nack)
			    (semaphore-post ready)
			    (make-semaphore))))))])
      (semaphore-wait ready)
      (kill-thread t)
      (test #t nack-try-wait? v))))
		       

(let ([s (make-semaphore 1)])
  (test s sync/timeout 0 (guard-evt (lambda () s))))

(let ([v #f])
  (test #f sync/timeout 0
	(nack-guard-evt
	 (lambda (nack)
	   (set! v nack)
	   (choice-evt (make-semaphore) (make-semaphore)))))
  (unless (evt? v) (error "the NACK isn't ready!"))
  (test (void) sync/timeout 0 v))

(let ([ch (make-channel)]
      [n #f])
  (let ([t (thread
	    (lambda ()
	      (sync
	       (nack-guard-evt
		(lambda (nack)
		  (set! n nack)
		  never-evt))
	       (channel-put-evt ch 10))))])
    (sync (system-idle-evt))
    (test 10 channel-get ch)
    (test (void) sync/timeout 0 n)))
	       
(let ()
  (define ok? 'not-ready)
  (thread-wait
   (thread
    (lambda ()
      (sync (nack-guard-evt 
             (lambda (nack)
               (thread (lambda () 
                         (sync nack) 
                         (set! ok? #f)))
               (sync (system-idle-evt))
               always-evt))))))
  (sync (system-idle-evt))
  (test 'not-ready values ok?))

;; If a `nack-guard-evt` function returns a `choice-evt`,
;; then choosing any of those should avoid a NACK:
(let ([n #f])
  (sync (nack-guard-evt (lambda (nack)
                          (set! n nack)
                          (choice-evt always-evt never-evt))))
  (test #f sync/timeout 0 n)
  
  (define ns null)
  (sync (let loop ([n 100])
          (nack-guard-evt (lambda (nack)
                            (set! ns (cons nack ns))
                            (if (zero? n)
                                (choice-evt always-evt never-evt)
                                (loop (sub1 n)))))))
  (test #f ormap (lambda (n) (sync/timeout 0 n)) ns))
  

;; ----------------------------------------
;; Poll waitables

(arity-test poll-guard-evt 1 1)

(err/rt-test (poll-guard-evt 10))
(err/rt-test (poll-guard-evt (lambda () 10)))

(let ([s (semaphore-peek-evt (make-semaphore 1))])
  (test s sync/timeout 0 (poll-guard-evt (lambda (poll?)
                                           (test #t values poll?)
                                           s)))
  (test s sync (poll-guard-evt (lambda (poll?)
                                 (test #f values poll?)
                                 s)))
  (test s sync/timeout 0 (choice-evt
                          (poll-guard-evt (lambda (poll?)
                                            (test #t values poll?)
                                            s))
                          (make-semaphore)))
  (test s sync (choice-evt
                (poll-guard-evt (lambda (poll?)
                                  (test #f values poll?)
                                  s))
                (make-semaphore))))

(let ()
  (define k #f)
  (test always-evt sync (poll-guard-evt
                         (lambda (poll?)
                           (let/cc now-k
                             (set! k now-k))
                           always-evt)))
  (err/rt-test (k 10)))

;; ----------------------------------------
;; Replace waitables

(arity-test replace-evt 2 2)

(err/rt-test (replace-evt 10 void))
(err/rt-test (replace-evt always-evt 10))

(test 10 sync (replace-evt always-evt
                           (lambda (r)
                             (wrap-evt always-evt (lambda (v) 10)))))

(test 10 sync (let loop ([n 10])
                (if (zero? n)
                    (wrap-evt always-evt (lambda (_) 0))
                    (replace-evt always-evt
                                 (lambda (r)
                                   (wrap-evt
                                    (loop (sub1 n))
                                    add1))))))

(let ()
  (define nacks null)

  (define (deep nacks? base n)
    (if (zero? n)
        base
        (deep
         nacks?
         (choice-evt
          (if nacks?
              (nack-guard-evt (lambda (s)
                                (set! nacks (cons s nacks))
                                never-evt))
              never-evt)
          (replace-evt base
                       (lambda (v) v)))
         (sub1 n))))

  (sync (deep #t always-evt 10))
  (for-each sync nacks)

  ;; - - - - - - - - - - - - - - - - - - - - - - - -

  (set! nacks null)
  (define-values (i o) (make-pipe))
  (define t0
    (thread
     (lambda ()
       (sync (deep #t i 10)))))
  (sync (system-idle-evt))
  (test #f sync/timeout 0 t0)
  (write-byte 1 o)
  (sync t0)
  (for-each sync nacks)

  ;; - - - - - - - - - - - - - - - - - - - - - - - -

  ;; Pick something large enough that it would overflow if
  ;; the implementation used the C stack. Note that quadratic
  ;; behavior of nested `replace-evt`s means that we could
  ;; never get an answe back from this depth:
  (define overflow-depth 40000)

  (read-byte i)
  (set! nacks null)
  (define t
    (thread (lambda ()
              (with-handlers ([exn:break? void])
                (sync (deep #t i overflow-depth))))))
  (sync (system-idle-evt))

  (test #f sync/timeout 0 t)
  (break-thread t)
  (sync t)

  (for-each sync nacks))

(let ([e (replace-evt always-evt (lambda (x) 'non-evt))])
  (test e sync e))

(test always-evt sync always-evt (replace-evt never-evt (lambda () 10)))
(err/rt-test (sync (replace-evt always-evt (lambda () 10))))

(test 17 sync (replace-evt (wrap-evt always-evt 
                                     (lambda (_)
                                       (values 3 14)))
                           (lambda (a b)
                             (wrap-evt always-evt
                                       (lambda (_)
                                         (+ a b))))))

(let ()
  (define (chain-evts e1 e2)
    (sync (make-semaphore) (replace-evt e1
                                        (lambda (v)
                                          (choice-evt
                                           e2
                                           (make-semaphore))))))
  (test always-evt chain-evts always-evt always-evt)
  (test always-evt chain-evts (make-semaphore 1) always-evt)
  (let ([s (make-semaphore 1)])
    (test always-evt chain-evts s always-evt))
  (let ([s (make-semaphore 1)])
    (test s chain-evts (make-semaphore 1) s))
  (let ([s (make-semaphore 2)])
    (test s chain-evts s s)
    (test #f sync/timeout 0 s))
  (let ([s (make-semaphore)])
    (thread (lambda () (semaphore-post s)))
    (test always-evt chain-evts s always-evt))
  (let ([s (make-semaphore)])
    (thread (lambda () (semaphore-post s) (sleep) (semaphore-post s)))
    (test s chain-evts s s)))

;; indirectly check that a `guard-evt` callabck in a `replace-evt`
;; is not called in atomic mode; if it is, then the thread won't
;; escape and terminate right
(test #t thread? (sync
                  (thread
                   (lambda ()
                     (let/cc esc
                       (sync (replace-evt
                              (guard-evt
                               (lambda ()
                                 (esc 'done)))
                              void)))))))

;; ----------------------------------------
;; Suspend and resume or break (while breaks are disabled) a thread
;; while a guard runs inside `replace-evt`: the thread must wait at
;; most once on each event, so that no post is lost, and it must not
;; wait at all while it is suspended or after it is killed

(let ()
  (define (replaced evt) (replace-evt evt (lambda (v) (wrap-evt always-evt (lambda (_) v)))))
  (define (gated ready go evt)
    (guard-evt (lambda ()
                 (semaphore-post ready)
                 (semaphore-wait go)
                 evt)))
  (define (suspend+resume t)
    (thread-suspend t)
    (thread-resume t))
  (define (sync-thread evt)
    (parameterize-break #f
      (thread (lambda () (sync evt)))))

  (for* ([wrap (in-list (list values replaced (lambda (evt) (replaced (replaced evt)))))]
         [interrupt (in-list (list suspend+resume break-thread))])
    ;; interrupted in the guard; the second post is not for the thread
    (let* ([s (make-semaphore)]
           [ready (make-semaphore)]
           [go (make-semaphore)]
           [t (sync-thread (wrap (gated ready go s)))])
      (semaphore-wait ready)
      (interrupt t)
      (semaphore-post go)
      (sync (system-idle-evt))
      (semaphore-post s)
      (test t sync/timeout 10 t)
      (semaphore-post s)
      (test #t semaphore-try-wait? s))

    ;; the same with a channel; a second message has no receiver
    (let* ([ch (make-channel)]
           [ready (make-semaphore)]
           [go (make-semaphore)]
           [t (sync-thread (wrap (gated ready go ch)))])
      (semaphore-wait ready)
      (interrupt t)
      (semaphore-post go)
      (sync (system-idle-evt))
      (channel-put ch 'message)
      (test t sync/timeout 10 t)
      (test #f sync/timeout 0 (channel-put-evt ch 'message)))

    ;; interrupted in the guard, and an event outside of `wrap` is
    ;; ready before the thread continues: a post is left for others
    (let* ([s (make-semaphore)]
           [outer-s (make-semaphore)]
           [ready (make-semaphore)]
           [go (make-semaphore)]
           [t (sync-thread (choice-evt outer-s (wrap (gated ready go s))))])
      (semaphore-wait ready)
      (interrupt t)
      (semaphore-post outer-s)
      (semaphore-post go)
      (test t sync/timeout 10 t)
      (test #f semaphore-try-wait? outer-s)
      (semaphore-post s)
      (test #t semaphore-try-wait? s))

    ;; interrupted in the first guard, then suspended or killed in the
    ;; second guard, when the thread already waits on `s`; both guards
    ;; are the same, since their order may be random
    (for ([stop (in-list (list thread-suspend kill-thread))])
      (define s (make-semaphore))
      (define ready (make-semaphore))
      (define go (make-semaphore))
      (define t (sync-thread (wrap (choice-evt (gated ready go s)
                                               (gated ready go s)))))
      (semaphore-wait ready)
      (interrupt t)
      (semaphore-post go)
      (semaphore-wait ready)
      (stop t)
      (semaphore-post s)
      (test #t semaphore-try-wait? s)
      (when (eq? stop thread-suspend)
        (thread-resume t)
        (semaphore-post go)
        (sync (system-idle-evt))
        (semaphore-post s)
        (test t sync/timeout 10 t)
        (semaphore-post s)
        (test #t semaphore-try-wait? s)))))

;; Checks that `run`, which gets a time to sleep, returns true. The
;; checks below look for a thread that is never woken while the rest of
;; the process sleeps. Waking up this thread to look again would hide
;; the problem, so start over with a longer sleep if the thread might
;; just be slow.
(define (woken-during-sleep? run)
  (or (run 0.05)
      (run 1.0)))

;; ----------------------------------------
;; An event inside `replace-evt` is selected without selecting anything
;; in the enclosing `sync`; the enclosing `sync` must notice when it
;; goes to sleep and when it times out

(let ()
  (define (replaced evt) (replace-evt evt (lambda (v) (wrap-evt always-evt (lambda (_) v)))))
  (define (own-thread thunk) (thread thunk #:pool 'own))

  ;; `a` is posted while the replacement for `b` is computed, and maybe
  ;; after `a` was polled in the same round, depending on a random
  ;; order. Nothing else happens in the process until the sleep is over,
  ;; and then this thread runs before `t` can poll again.
  (for* ([thread (in-list (list thread own-thread))]
         [wrap (in-list (list replaced (lambda (evt) (replaced (replaced evt)))))]
         [i (in-range 12)])
    (test #t woken-during-sleep?
          (lambda (secs)
            (define a (make-semaphore))
            (define b (make-semaphore))
            (define c (make-semaphore))
            (define ready (make-semaphore))
            (define go (make-semaphore))
            (define t (thread
                       (lambda ()
                         (sync (wrap a)
                               (replace-evt b (lambda (v)
                                                (semaphore-post ready)
                                                (semaphore-wait go)
                                                c))))))
            (sync (system-idle-evt))
            (semaphore-post b)
            (semaphore-wait ready)
            (semaphore-post a)
            (semaphore-post go)
            (sleep secs)
            (begin0
              (thread-dead? t)
              (kill-thread t)))))

  ;; More steps than the number that is tried in one poll
  (define (many-steps v)
    (for/fold ([evt (wrap-evt always-evt (lambda (_) v))])
              ([i (in-range 25)])
      (guard-evt (lambda () evt))))

  ;; The post precedes the timeout, but the thread continues only after
  ;; the timeout. If this thread is so slow that the timeout is first,
  ;; then the post must be left.
  (define (sync/late-timeout evt post [thread thread])
    (define result 'none)
    (define t (thread (lambda () (set! result (sync/timeout 0.1 evt)))))
    (sync (system-idle-evt))
    (post)
    (thread-suspend t)
    (sleep 0.15)
    (thread-resume t)
    (test t sync/timeout 10 t)
    (kill-thread t)
    result)
  (for* ([thread (in-list (list thread own-thread))]
         [wrap (in-list (list values
                              replaced
                              (lambda (evt) (replaced (replaced evt)))
                              (lambda (evt) (choice-evt never-evt (replaced evt)))
                              (lambda (evt) (replace-evt evt many-steps))))])
    (define s (make-semaphore))
    (define result (sync/late-timeout (wrap s) (lambda () (semaphore-post s)) thread))
    (test (not result) semaphore-try-wait? s))

  ;; A sequence of replacements, where all events are ready in time
  (let ([ss (for/list ([i (in-range 6)]) (make-semaphore))])
    (define result
      (sync/late-timeout (let loop ([ss ss])
                           (if (null? ss)
                               always-evt
                               (replace-evt (car ss) (lambda (v) (loop (cdr ss))))))
                         (lambda () (for-each semaphore-post ss))))
    (for ([s (in-list ss)])
      (test (not result) semaphore-try-wait? s)))

  ;; The timeout passes while the replacement is computed
  (let ()
    (define s (make-semaphore))
    (define result 'none)
    (define t (thread (lambda ()
                        (set! result (sync/timeout 0.1 (replace-evt s (lambda (v)
                                                                        (sleep 0.15)
                                                                        (many-steps v))))))))
    (sync (system-idle-evt))
    (semaphore-post s)
    (test t sync/timeout 10 t)
    (test (not result) semaphore-try-wait? s))

  ;; A timeout still applies to a replacement that is not ready...
  (let ([s (make-semaphore)])
    (test #f sync/late-timeout
          (replace-evt s (lambda (v) never-evt))
          (lambda () (semaphore-post s))))

  ;; ... and a post that comes in reply to the replacement is too late,
  ;; so it is left for others
  (let ()
    (define s (make-semaphore))
    (define request (make-semaphore))
    (define reply (make-semaphore))
    (define replier (thread (lambda ()
                              (semaphore-wait request)
                              (semaphore-post reply))))
    (test #f sync/late-timeout
          (replace-evt s (lambda (v)
                           (semaphore-post request)
                           (replaced reply)))
          (lambda () (semaphore-post s)))
    (semaphore-post request) ; in case the timeout was first
    (test replier sync/timeout 10 replier)
    (test #t semaphore-try-wait? reply))

  ;; ... and when every replacement leads to another one, which is
  ;; selected immediately
  (let ([s (make-semaphore)])
    (define (forever v)
      (replace-evt always-evt forever))
    (test #f sync/late-timeout
          (replace-evt s forever)
          (lambda () (semaphore-post s))))

  ;; ... or which is selected by a post from another thread
  (let ()
    (define s (make-semaphore))
    (define again (make-semaphore 1))
    (define poster (thread (lambda ()
                             (let loop ()
                               (semaphore-wait again)
                               (semaphore-post s)
                               (loop)))))
    (define (repeat)
      (replace-evt s (lambda (v)
                       (semaphore-post again)
                       (repeat))))
    (define t (thread (lambda () (sync/timeout 0.05 (repeat)))))
    (test t sync/timeout 10 t)
    (kill-thread t)
    (kill-thread poster))

  ;; Selecting an event inside `replace-evt` does not end the wait, so
  ;; breaks must stay enabled
  (let ()
    (define s (make-semaphore))
    (define result 'none)
    (define t (parameterize-break #f
                (thread (lambda ()
                          (with-handlers ([exn:break? (lambda (exn) (set! result 'break))])
                            (sync/enable-break (replace-evt s (lambda (v) never-evt))))))))
    (sync (system-idle-evt))
    (semaphore-post s)
    (sync (system-idle-evt))
    (break-thread t)
    (test t sync/timeout 10 t)
    (test 'break values result)
    (kill-thread t)))

;; ----------------------------------------
;; A thread that has polled all of its events and yielded must poll
;; again if one of the events is selected before the scheduler sleeps

(let ()
  (define (replaced evt) (replace-evt evt (lambda (v) (wrap-evt always-evt (lambda (_) v)))))
  (define (own-thread thunk) (thread thunk #:pool 'own))

  ;; Never ready, but a thread that waits on it keeps polling
  (struct polled-evt ()
    #:property prop:evt (unsafe-poller (lambda (self wakeups) (values #f self))))

  ;; When `x` is posted, `poster` makes the event of `waiter` ready while
  ;; it polls, and it makes no other progress. The order of the threads
  ;; determines whether `waiter` is polled before or after that in the
  ;; same round. As above, nothing else happens until the sleep is over.
  ;; The `make` procedure returns an event for `waiter`, a procedure
  ;; that receives `waiter` and makes the event ready, and a procedure
  ;; for more checks. The `make-replacement` procedure gets a thunk to
  ;; make the event ready.
  (define (check-wakes thread waiter-first? make
                       [make-replacement (lambda (make-ready)
                                           (make-ready)
                                           never-evt)])
    (define check-more void)
    (test #t woken-during-sleep?
          (lambda (secs)
            (define-values (evt make-ready more) (make))
            (define x (make-semaphore))
            (define waiter #f)
            (define poster #f)
            (define (start-waiter!)
              (set! waiter (thread (lambda () (sync (polled-evt) evt)))))
            (define (start-poster!)
              (set! poster (thread (lambda ()
                                     (sync (polled-evt)
                                           (replace-evt x (lambda (v)
                                                            (make-replacement
                                                             (lambda () (make-ready waiter))))))))))
            (when waiter-first? (start-waiter!))
            (start-poster!)
            (unless waiter-first? (start-waiter!))
            (sleep 0.01)
            (semaphore-post x)
            (sleep secs)
            (set! check-more more)
            (begin0
              (thread-dead? waiter)
              (kill-thread waiter)
              (kill-thread poster))))
    (check-more))

  (define ((make-pipe-event make-ready expected) [wrap values])
    (define-values (i o) (make-pipe))
    (values (wrap i)
            (lambda (waiter) (make-ready o))
            (lambda () (test expected read-byte i))))
  (define make-written-pipe (make-pipe-event (lambda (o) (write-byte 65 o)) 65))
  (define make-closed-pipe (make-pipe-event close-output-port eof))

  (for* ([thread (in-list (list thread own-thread))]
         [waiter-first? (in-list '(#t #f))])
    (for ([wrap (in-list (list values (lambda (evt) (replaced (replaced evt)))))])
      (define (check make)
        (check-wakes thread waiter-first? make))
      (check (lambda ()
               (define s (make-semaphore))
               (values (wrap s)
                       (lambda (waiter) (semaphore-post s))
                       (lambda () (test #f semaphore-try-wait? s)))))
      (check (lambda ()
               (define s (make-semaphore))
               (values (wrap (semaphore-peek-evt s))
                       (lambda (waiter) (semaphore-post s))
                       (lambda () (test #t semaphore-try-wait? s)))))
      (check (lambda ()
               (define ch (make-channel))
               (values (wrap ch)
                       (lambda (waiter) (channel-put ch 'message))
                       void)))
      (check (lambda ()
               (define ch (make-channel))
               (values (wrap (channel-put-evt ch 'message))
                       (lambda (waiter) (channel-get ch))
                       void)))
      (check (lambda ()
               (values (wrap (thread-receive-evt))
                       (lambda (waiter) (thread-send waiter 'message))
                       void)))
      (check (lambda ()
               (define lg (make-logger))
               (values (wrap (make-log-receiver lg 'info))
                       (lambda (waiter) (log-message lg 'info "message" #f))
                       void)))
      (check (lambda ()
               (define t (thread (lambda () (semaphore-wait (make-semaphore)))))
               (values (wrap (thread-dead-evt t))
                       (lambda (waiter) (kill-thread t))
                       void)))
      ;; A pipe is ready without selecting the event of a waiting thread
      (check (lambda () (make-written-pipe wrap)))
      (check (lambda () (make-closed-pipe wrap))))

    ;; Make a pipe ready in a later poll than the one where the
    ;; replacement is computed, since there are more steps than the
    ;; number that is tried in one poll. A `guard-evt` is a structure
    ;; with a `prop:evt` procedure, unlike a `poll-guard-evt`. Use two
    ;; numbers of steps, because a poll that happens to end with the
    ;; last step that is tried is always followed by another one.
    (for* ([make-step (in-list (list guard-evt
                                     (lambda (next) (poll-guard-evt (lambda (poll?) (next))))))]
           [steps (in-list '(13 15))])
      (check-wakes thread waiter-first?
                   make-written-pipe
                   (lambda (make-ready)
                     (let loop ([n steps])
                       (make-step (lambda ()
                                    (cond
                                      [(zero? n) (make-ready) never-evt]
                                      [else (loop (sub1 n))])))))))))

;; ----------------------------------------
;; Structures as waitables

;; Bad property value:
(err/rt-test (make-struct-type 'wt #f 2 0 #f (list (cons prop:evt -1))) exn:application:mismatch?)
;; slot index 1 not immutable:
(err/rt-test (make-struct-type 'wt #f 2 0 #f (list (cons prop:evt 1))) exn:application:mismatch?)

(define-values (struct:wt make-wt wt? wt-ref wt-set!)
  (make-struct-type 'wt #f 2 0 #f (list (cons prop:evt 1)) (make-inspector) #f '(1)))

(define-values (struct:wt2 make-wt2 wt2? wt2-ref wt2-set!)
  (make-struct-type 'wt2 #f 2 0 #f (list (cons prop:evt 1))
                    (make-inspector) 0 '(1)))

(let ([test-wt
       (lambda (make-wt)
         (let ([always-ready (make-wt (lambda () 10) (lambda (self) #t))]
               [always-stuck (make-wt 1 2)])
           (test always-ready sync always-ready)
           (test always-ready sync/timeout 0 always-ready)
           (test #f sync/timeout 0 always-stuck)
           (test #f sync/timeout SYNC-SLEEP-DELAY always-stuck)))])
  (test-wt make-wt)
  (test-wt make-wt2))

;; Test with multiple values
(let ([wt-v  (make-wt #f (lambda (_) (wrap-evt always-evt (lambda (_) (values 1 2)))))]
      [wt-fail (make-wt #f (lambda (_) (wrap-evt always-evt (lambda () #f))))])
  (test-values '(1 2) (lambda () (sync wt-v)))
  (err/rt-test (sync wt-fail)))

;; Check whether something that takes at least SYNC-SLEEP-DELAY
;;  seconds in fact takes roughly that much CPU time. We
;;  expect non-busy-wait takes to take a very small fraction
;;  of the time.
;; This test only works well if there are no other
;;  threads running and the underlying OS is not loaded.
(define (check-busy-wait go busy?)
  (collect-garbage) ; reduces false-positives in detecting busy wait
  (let ([msecs (current-process-milliseconds)]
	[gc-msecs (current-gc-milliseconds)]
	[real-msecs (current-milliseconds)])
    (go)
    (let ([took (/ (abs (- (current-process-milliseconds) msecs
			   (abs (- (current-gc-milliseconds) gc-msecs))))
		   1000.0)]
	  [real-took (/ (abs (- (current-milliseconds) real-msecs)) 1000.0)]
	  [boundary (/ SYNC-BUSY-DELAY 6)])
      ;; Run unreliable timing test only in non-parallel mode:
      (when (and (run-unreliable-tests? 'timing)
                 (equal? "" Section-prefix))
	(test busy? (lambda (a ax b c d) (> b c)) 'busy-wait? go took boundary real-took)))))

(define (test-good-waitable wrap-sema make-wt)
  (let ([sema (make-semaphore)])
    (letrec-values ([(sema-ready-part get-sema-result) (wrap-sema sema sema (lambda () sema-ready))]
		    [(sema-ready) (make-wt 1 sema-ready-part)])
      (test #f 'initial-sema (sync/timeout 0 sema-ready))
      (semaphore-post sema)
      (test (get-sema-result) sync/timeout 0 sema-ready)
      (test #f semaphore-try-wait? sema)
      (test #f sync/timeout 0 sema-ready)
      (semaphore-post sema)
      (let ()
	(define (non-busy-wait waitable get-result)
          (begin
            (thread (lambda ()
                      (sync (system-idle-evt))
                      (semaphore-post sema)))
            (test (get-result) sync waitable))
	  (test #f sync/timeout 0 waitable)
	  (semaphore-post sema)
	  (test (get-result) sync waitable)
	  (test #f sync/timeout 0 waitable)
	  (semaphore-post sema)
	  (test (get-result) sync waitable)
	  (test #f semaphore-try-wait? sema)
	  (test #f sync/timeout 0 waitable))
	(non-busy-wait sema-ready get-sema-result)
	(semaphore-post sema)
	(letrec-values ([(wrapped-part get-wrapped-result)
			 (wrap-sema (make-wt 2 (lambda (self) sema-ready))
				    (get-sema-result)
				    (lambda () sema-ready))]
			[(wrapped) (make-wt 3 wrapped-part)])
	  (non-busy-wait (get-wrapped-result) get-wrapped-result))))))

(map
 (lambda (make-wt)
   (test-good-waitable (lambda (x x-result get-self)
                         (values x (lambda () x-result)))
                       make-wt)
   (test-good-waitable (lambda (x x-result get-self)
                         (let ([ws (choice-evt
                                    x
                                    (make-wt 99 (lambda (self) (make-semaphore))))])
                           (values ws (lambda () x-result))))
                       make-wt))
 (list make-wt make-wt2))

(check-busy-wait
 (letrec ([s (make-semaphore)]
	  [wt (make-wt 1 (lambda (self) (unless (or (eq? wt s)
						    (eq? self wt) )
					  (error 'wt "yikes: ~s != ~s" self wt)) 
				 wt))])
   (thread (lambda () (sleep (/ SYNC-BUSY-DELAY 2)) (set! wt s)))
   (lambda ()
     (test #f sync/timeout SYNC-BUSY-DELAY wt)))
 #t)

;; ----------------------------------------

(define (test-stuck-port ready-waitable make-waitable-unready make-waitable-ready)
  (let* ([go? #f]
	 [bad-stuck-port (make-input-port
			  'name
			  (lambda (str)
			    (if go?
				(begin
				  (bytes-set! str 0 (char->integer #\x))
				  1)
				(if (zero? (random 2))
				    0
				    ready-waitable)))
			  #f
			  void)])
    (make-waitable-unready ready-waitable)
    (test #f char-ready? bad-stuck-port)
    (test #f sync/timeout SYNC-SLEEP-DELAY bad-stuck-port)
    (test 0 read-bytes-avail!* (make-bytes 10) bad-stuck-port)
    (set! go? #t)
    (test #t char-ready? bad-stuck-port)
    (test bad-stuck-port sync/timeout SYNC-SLEEP-DELAY bad-stuck-port)
    (test #t positive? (read-bytes-avail!* (make-bytes 10) bad-stuck-port))
    (set! go? #f)
    (test #f char-ready? bad-stuck-port)
    (test #f sync/timeout SYNC-SLEEP-DELAY bad-stuck-port)
    (test 0 read-bytes-avail!* (make-bytes 10) bad-stuck-port)
    (set! ready-waitable 0)
    (test #f sync/timeout 0 bad-stuck-port)
    (test #f sync/timeout 0 bad-stuck-port)
    (check-busy-wait
     (lambda ()
       (test #f sync/timeout SYNC-BUSY-DELAY bad-stuck-port))
     #t)
    (check-busy-wait
     (lambda ()
       (thread (lambda ()
		 (sleep SYNC-BUSY-DELAY)
		 (set! go? #t)))
       (test bad-stuck-port sync bad-stuck-port))
     #t)))

(map
 (lambda (make-wt)
   (test-stuck-port (make-semaphore 1) semaphore-try-wait? semaphore-post)
   (let ([ready? #t])
     (test-stuck-port (make-wt 77 (lambda (self)
                                    (if ready?
                                        #t
                                        (make-semaphore))))
                      (lambda (wt) (set! ready? #f))
                      (lambda (wt) (set! ready? #t))))
   (let ([s (make-semaphore 1)])
     (test-stuck-port (make-wt 77 s)
                      (lambda (wt) (semaphore-try-wait? s))
                      (lambda (wt) (semaphore-post s))))
   (let ([s (make-semaphore 1)])
     (test-stuck-port (make-wt 177 (lambda (self) s))
                      (lambda (wt) (semaphore-try-wait? s))
                      (lambda (wt) (semaphore-post s)))))
 (list make-wt make-wt2))

;; ----------------------------------------

;; In the current implementation, a depth of 10 for 
;;  waitable chains is a magic number; it causes the scheduler to
;;  swap a thread in to check whether it can run, instead of
;;  checking in the thread. (For a well-behaved chain, this 
;;  swap in will lead to a more friendly semaphore wait, for
;;  example.)

(letrec ([stack-em (lambda (n s)
		     ;; This needs to be tail-recursive to
		     ;; the find-depth check below (to check
		     ;; blocking depth, not precdure depth)
		     (if (zero? n)
			 s
			 (stack-em (sub1 n) (make-wt n s))))])
  (let* ([s1 (make-semaphore 1)]
	 [s20 (make-semaphore 1)]
	 [wt1 (stack-em 1 s1)]
	 [wt20 (stack-em 20 s20)])
    (test s1 sync/timeout 0 wt1)
    (test s20 sync/timeout 0 wt20)
    (test #f semaphore-try-wait? s1)
    (test #f semaphore-try-wait? s20)
    (let ([t20
	   (thread (lambda ()
		     (test s20 sync/timeout 1.0 wt20)))])
      (let loop ([n 20])
	(unless (zero? n)
	  (sleep)
	  (loop (sub1 n))))
      (semaphore-post s20)
      (test (void) thread-wait t20))))


;; ----------------------------------------
;;  Thread suspend, resume, and dead waitables

(let ([d (thread-dead-evt (thread void))])
  (test d sync d))

(let* ([sema (make-semaphore)]
       [t (thread (lambda () (semaphore-wait sema)))]
       [r (thread-resume-evt t)]
       [s (thread-suspend-evt t)])
  (test #f sync/timeout 0 t s)
  (test t sync/timeout 0 t s r)
  (test t sync/timeout 0 r)
  (thread-suspend t)
  (test t sync/timeout 0 r)
  (test t sync/timeout 0 s)
  (let* ([r (thread-resume-evt t)]
	 [s (thread-suspend-evt t)])
    (test #f sync/timeout 0 t r)
    (test t sync/timeout 0 t s r)
    (test t sync/timeout 0 s)
    (thread-resume t)
    (test t sync/timeout 0 s)
    (test t sync/timeout 0 r)
    (let* ([s (thread-suspend-evt t)])
      (thread (lambda () (sync (system-idle-evt)) (thread-suspend t)))
      (test #f sync/timeout 0 s)
      (test t sync s)
      (let* ([r (thread-resume-evt t)]
	     [d (thread-dead-evt t)])
	(thread (lambda () (sync (system-idle-evt)) (thread-resume t)))
	(test #f sync/timeout 0 r)
	(test t sync r)

	(test #f sync/timeout 0 d)
	(semaphore-post sema)
	(test d sync d)
	(test t sync r)
	(test t sync s)
	(test #f sync/timeout 0 (thread-resume-evt t))
	(test #f sync/timeout 0 (thread-suspend-evt t))
	(test d thread-dead-evt t)))))

;; ----------------------------------------
;;  thread mbox

(test #f thread-try-receive)
(test #f sync/timeout 0 (thread-receive-evt))
(test (void) thread-send (current-thread) 10)
(let ([t (thread-receive-evt)])
  (test t sync/timeout 10 t))
(test 10 thread-try-receive)
(test #f thread-try-receive)
(let ([t (current-thread)])
  (thread (lambda ()
            (sync (system-idle-evt))
            (thread-send t 35))))
(test 35 thread-receive)
(test #f thread-try-receive)
(test (void) thread-rewind-receive '(1 2 3))
(test 3 thread-try-receive)
(test 2 thread-try-receive)
(test (void) thread-rewind-receive '(4))
(test 4 thread-try-receive)
(test 1 thread-try-receive)
(test #f thread-try-receive)
(test (void) thread-rewind-receive (vector->list (make-vector 500 'x)))
(let loop ([n 500])
  (unless (zero? n)
    (test 'x thread-try-receive)
    (loop (sub1 n))))
(test #f thread-try-receive)
(let* ([s #f]
       [t1 (let ([t (current-thread)])
             (thread (lambda ()
                       (set! s (thread-receive)))))])
  (sync (system-idle-evt))
  (thread-suspend t1)
  (thread-send t1 'apple)
  (sync (system-idle-evt))
  (test #f values s)
  (thread-resume t1)
  (sync (system-idle-evt))
  (test 'apple values s))
(let* ([s 0]
       [t (thread (lambda ()
                    (set! s (list (thread-receive)
                                  (thread-receive)
                                  (thread-receive)))))])
  (thread-send t 0)
  (thread-send t 1)
  (thread-send t 2)
  (sync (system-idle-evt))
  (test '(0 1 2) values s))
(let ([t (thread void)])
  (sync (system-idle-evt))
  (test 'z thread-send t 'x (lambda () 'z))
  (test-values '(a z) (lambda ()
                        (thread-send t 'x (lambda () (values 'a 'z)))))
  (err/rt-test (thread-send t 'x)))

;; make sure it's ok for rewind to be the first action:
(test (void) thread-wait (thread (lambda () (thread-rewind-receive '(1 2 3)))))

(let* ([t (thread/suspend-to-kill
           (lambda ()
             (let loop ()
               (sync
                (handle-evt
                 (thread-receive-evt)
                 (λ (_)
                   (channel-put (thread-receive) 'ok)
                   (loop)))))))]
       [res (for/list ([_ (in-range 2)])
              (thread-suspend t)
              (thread-resume t (current-thread))
              (define ch (make-channel))
              (thread-send t ch)
              (channel-get ch))])
  (test '(ok ok) values res))

;; ----------------------------------------
;; Unsafe poller

(let ()
  (struct p (results)
    #:property prop:evt (unsafe-poller
                         (lambda (self wakeups)
                           (values (p-results self) #f))))

  (test 17 sync (p '(17)))
  (test add1 sync (p (list add1)))
  (test-values '(16 17) (lambda () (sync (p '(16 17)))))
  (test-values '() (lambda () (sync (p '())))))

(let ()
  ;; Let the scheduler poll up to `counter` times:
  (define counter 20)
  (struct p ()
    #:property prop:evt (unsafe-poller
                         (lambda (self wakeups)
                           (cond
                             [(zero? counter)
                              (values '(#t) #f)]
                             [else
                              (set! counter (sub1 counter))
                              (when wakeups
                                ;; Cancel any sleep:
                                (unsafe-poll-ctx-milliseconds-wakeup wakeups (current-inexact-monotonic-milliseconds)))
                              (values #f self)]))))
  (test #t sync (p)))

(let ()
  (struct not-ever-evt ()
    #:property prop:evt
    (unsafe-poller
     (lambda (self wakeups)
       (printf "~s\n" wakeups)
       (values #f never-evt))))
  (test #f sync/timeout 0 (not-ever-evt)))

;; ----------------------------------------
;;  Garbage collection

(define (num-scheduled)
  (let ([v (make-vector 7)])
    (vector-set-performance-stats! v)
    (vector-ref v 6)))

(define (check-threads-gcable label blocking-thunk)
  ;; Actually, we approximate the gcable check as a num-scheduled check,
  ;;  even though there's still a lot of machinery here to try to check
  ;;  GCing. The explicit gc has been commented out.
  (define orig-scheduled (num-scheduled))
  (let ([l (let loop ([n 20][die? #f])
	     (if (zero? n)
		 null
		 (cons (make-weak-box (thread (if die? void blocking-thunk)))
		       (loop (if die? n (sub1 n)) (not die?)))))]
	[sl (lambda ()
	      (let loop ([n 20])
		(unless (zero? n) (sleep) (loop (sub1 n)))))]
	[ok-done? (lambda (r) 
                    (or (<= (list-ref r 3) orig-scheduled)
                        ;; If we're running parallel threads, 
                        ;; just give up on the comparison.
                        (not (equal? "" Section-prefix))))])
    (test #t
	  ok-done?
	  (let loop ([tries 0][n 100])
	    (if (or (= tries 3) (< n 10))
		(list tries n label (num-scheduled))
		(begin
		  (sl) 
		  ;; (collect-garbage)
		  (loop (add1 tries)
			(apply + (map (lambda (b) (if (weak-box-value b) 1 0)) l)))))))))

(check-threads-gcable 'sema (lambda () (semaphore-wait (make-semaphore))))
(define (check/combine c)
  (check-threads-gcable 'semaw (lambda () (sync (c (make-semaphore)))))
  (check-threads-gcable 'semap (lambda () (sync (c (semaphore-peek-evt (make-semaphore))))))
  (check-threads-gcable 'ch (lambda () (sync (c (make-channel)))))
  (check-threads-gcable 'chput (lambda () (sync (c (channel-put-evt (make-channel) 10)))))
  (check-threads-gcable 'wrapped (lambda () (sync (c (wrap-evt (make-semaphore) void)))))
  (check-threads-gcable 'guard (lambda () (sync (c (guard-evt (lambda () (make-semaphore)))))))
  (check-threads-gcable 'nack (lambda () (sync (c (nack-guard-evt (lambda (nack) (make-semaphore)))))))
  (check-threads-gcable 'poll (lambda () (sync (c (poll-guard-evt (lambda (poll?) (make-semaphore)))))))
  (check-threads-gcable 'never (lambda () (sync (c never-evt))))
  (check-threads-gcable 'replace (lambda () (sync (c (replace-evt always-evt (lambda (always) (make-semaphore))))))))
(check/combine values)
(check/combine (lambda (x) (choice-evt x (make-semaphore))))
(check/combine (lambda (x) (choice-evt (make-semaphore) x)))
(check/combine (lambda (x) (choice-evt (make-semaphore) x)))

(check-threads-gcable 'nested (lambda () (call-in-nested-thread (lambda () (semaphore-wait (make-semaphore))))))
(pseudo-random-generator? 10)
(check-threads-gcable 'suspended (lambda () (thread-suspend (current-thread))))
(check-threads-gcable 'nested-suspend (lambda () (call-in-nested-thread (lambda () (thread-suspend (current-thread))))))

(check-threads-gcable 'resume (lambda () (let ([t (thread (lambda () (sleep 10)))])
					   (thread-suspend t)
					   (sync (thread-resume-evt t)))))
(check-threads-gcable 'suspend (lambda () (let ([t (thread (lambda () (semaphore-wait (make-semaphore))))])
					    (sync (thread-suspend-evt t)))))
(check-threads-gcable 'suspend-self (lambda () (sync (thread-suspend-evt (current-thread)))))

;; ----------------------------------------
;;  Fairness in wait selection

(let ([try (lambda (t1 t2 r min max)
             (test #t 
                   < 
                   min
                   (let loop ([n 1000][r-n 0])
                     (if (zero? n)
                         r-n
                         (loop (sub1 n) (+ r-n
                                           (if (eq? r (sync t1 t2))
                                               1
                                               0)))))
                   max))])
  (let ([t1 (semaphore-peek-evt (make-semaphore 1))]
        [t2 (semaphore-peek-evt (make-semaphore 1))])
    (let-values ([(r w) (make-pipe)])
      (fprintf w "Hi!\n")
      ;; Between 20% and 80% is fair, and surely < 20% or > 80% is unlikely
      (try t1 t2 t1 200 800)
      (try t1 t2 t2 200 800)
      (try t1 w w 200 800)
      (try w t1 w 200 800)
      (try t1 (choice-evt t2 w) t1 100 500)
      (try t1 (choice-evt t2 w) w 100 500)
      (try (choice-evt t2 w) t1 w 100 500))))

;; ----------------------------------------
;;  No starvation, despite hack to increase throughput for
;;  semaphore-protected data structures:

(let ([s1 (make-semaphore)])
  (define t1
    (thread (lambda ()
	      (semaphore-wait s1)
	      (semaphore-post s1))))
  (let loop ()
    (sleep)
    (semaphore-post s1)
    (semaphore-wait s1)
    (when (thread-running? t1)
      (loop)))
  (test #t string? "No starvation - good!"))

(let ([s1 (make-semaphore)]
      [s2 (make-semaphore)])
  (define t1
    (thread (lambda ()
	      (semaphore-post (sync s1 s2)))))
  (define t2
    (thread (lambda ()
	      (semaphore-post (sync s1 s2)))))
  (let loop ()
    (sleep)
    (semaphore-post s1)
    (semaphore-wait s1)
    (semaphore-post s2)
    (semaphore-wait s2)
    (when (or (thread-running? t1)
	      (thread-running? t2))
      (loop)))
  (test #t string? "No starvation - good!"))

;; ----------------------------------------
;;  Breaks and dynamic-wind

(let ([s #f]
      [p #f]
      [/dev/null-for-err
       (make-output-port #f always-evt (lambda (s start end ? ??) (- end start)) void void)]
      [did-pre1 #f]
      [did-pre2 #f]
      [did-act1 #f]
      [did-act2 #f]
      [did-post1 #f]
      [did-post2 #f]
      [did-done #f]
      [break-on (lambda () (break-enabled #t))]
      [sync-idle/break-thread (lambda (t)
                                (sync (system-idle-evt))
                                (break-thread t))]
      [sw semaphore-wait])
  (let ([mk-t
	 (lambda (init ;; how to start
		  ;; functions that can capture the continuation:
		  capture-pre capture-act capture-post
		  ;; whether to start the thread with breaks off (imperatively)
		  break-off?
		  ;; things to do in pre, act, and post
		  pre-thunk act-thunk post-thunk
		  ;; sema-wait or sema-wait/enable-break:
		  pre-semaphore-wait act-semaphore-wait post-semaphore-wait)
	   ;; This reset function is called for a captured continuation
	   ;;  to reset the effective arguments
	   (define (reset
		    -capture-pre -capture-act -capture-post
		    -break-off?
		    -pre-thunk -act-thunk -post-thunk
		    -pre-semaphore-wait -act-semaphore-wait -post-semaphore-wait)
	     (when -break-off?
	       (break-enabled #f))
	     (set! capture-pre -capture-pre)
	     (set! capture-act -capture-act)
	     (set! capture-post -capture-post)
	     (set! pre-thunk -pre-thunk)
	     (set! act-thunk -act-thunk)
	     (set! post-thunk -post-thunk)
	     (set! pre-semaphore-wait -pre-semaphore-wait)
	     (set! act-semaphore-wait -act-semaphore-wait)
	     (set! post-semaphore-wait -post-semaphore-wait))
	   ;; initially, thread hasn't gotten anywhere:
	   (set! did-pre1 #f) (set! did-pre2 #f)
	   (set! did-act1 #f) (set! did-act2 #f)
	   (set! did-post1 #f) (set! did-post2 #f)
	   (set! did-done #f)
	   (thread 
	    (lambda ()
	      (current-error-port /dev/null-for-err)
	      (when break-off?
		(break-enabled #f))
	      (init ;; init function gets to decide whether to do the normal body:
	       (lambda ()
		 (dynamic-wind
		     (lambda ()
		       (capture-pre
			reset
			(lambda ()
			  (set! did-pre1 #t)
			  (pre-thunk)
			  (semaphore-post p)
			  (pre-semaphore-wait s)
			  (set! did-pre2 #t))))
		     (lambda () 
		       (capture-act
			reset
			(lambda ()
			  (set! did-act1 #t)
			  (act-thunk)
			  (semaphore-post p)
			  (act-semaphore-wait s)
			  (set! did-act2 #t))))
		     (lambda ()
		       (capture-post
			reset
			(lambda ()
			  (set! did-post1 #t)
			  (post-thunk)
			  (semaphore-post p)
			  (post-semaphore-wait s)
			  (set! did-post2 #t)))))
		 (set! did-done #t))))))])
    ;; `go' runs the tests, parameterized by when to break the other
    ;;  thread and when it should take effect in the other thread
    (define (go
	     mk-t* break-off?
	     pre-thunk act-thunk post-thunk
	     pre-semaphore-wait act-semaphore-wait post-semaphore-wait
	     try-pre-break 
	     should-pre-break?
	     should-preact-break?
	     try-act-break 
	     should-act-break?
	     try-post-break 
	     should-post-break?
	     should-done-break?)
      ;; print the state for this test:
      (test #t list? (list 'go
                           mk-t* break-off?
			   pre-thunk act-thunk post-thunk
			   pre-semaphore-wait act-semaphore-wait post-semaphore-wait
			   try-pre-break 
			   should-pre-break?
			   should-preact-break?
			   try-act-break 
			   should-act-break?
			   try-post-break 
			   should-post-break?
			   should-done-break?))
      ;; create fresh semaphores
      (set! s (make-semaphore))
      (set! p (make-semaphore))
      (printf "mk ~s\n" mk-t*)
      ;; create the thread
      (let ([t (mk-t* break-off?
		      pre-thunk act-thunk post-thunk
		      pre-semaphore-wait act-semaphore-wait post-semaphore-wait)])
	(semaphore-wait p)
	(test #t 'pre1 did-pre1)
	(try-pre-break t)
	(semaphore-post s)
	(if should-pre-break?
	    (begin
              (thread-wait t)
              (test #t semaphore-try-wait? s)
	      (test #f 'pre2 did-pre2))
	    (if should-preact-break?
		(begin
		  (semaphore-post s) ; for post
		  (thread-wait t)
		  (test #t 'pre2 did-pre2)
		  (test #f 'act1 did-act1))
		(begin
		  (semaphore-wait p)
		  (test #t 'pre2 did-pre2)
		  (test #t 'act1 did-act1)
		  (try-act-break t)
		  (semaphore-post s)
		  (if should-act-break?
		      (begin
			(semaphore-post s) ; for post
			(thread-wait t)
			(test #f 'act2 did-act2))
		      (begin
			(semaphore-wait p)
			(test #t 'act2 did-act2)
			(test #t 'post1 did-post1)
			(try-post-break t)
			(semaphore-post s)
			(if should-post-break?
			    (begin
			      (thread-wait t)
                              (test #t semaphore-try-wait? s)
			      (test #f 'post2 did-post2))
			    (begin
			      (thread-wait t)
			      (test #t 'post2 did-post2)
			      (test (not should-done-break?) 'done did-done))))))))))
    (for-each 
     (lambda (mk-t)
       (for-each 
	(lambda (nada)
          (for-each
           (lambda (break-thread)
             ;; Basic checks --- dynamic-wind thunks don't explicitly enable breaks
             (go mk-t #f  nada nada nada  sw sw sw  void #f #f void #f void #f #f)
             (go mk-t #f  nada nada nada  sw sw sw  break-thread #f 'pre-act void #f void #f #f)
             (go mk-t #f  nada nada nada  sw sw sw  void #f #f break-thread 'act void #f #f)
             (go mk-t #f  nada nada nada  sw sw sw  void #f #f void #f break-thread #f 'done)

             ;; All dynamic-wind thunks enable breaks
             (map (lambda (break-on sw)
                    (go mk-t #f  break-on break-on break-on  sw sw sw  void #f #f void #f void #f #f)
                    (go mk-t #f  break-on break-on break-on  sw sw sw  break-thread 'pre #f void #f void #f #f)
                    (go mk-t #f  break-on break-on break-on  sw sw sw  void #f #f break-thread 'act void #f #f)
                    (go mk-t #f  break-on break-on break-on  sw sw sw  void #f #f void #f break-thread 'post #f))
                  (list break-on void)
                  (list sw semaphore-wait/enable-break))

             ;; Enable break in pre or act shouldn't affect post
             (go mk-t #f  break-on nada nada  sw sw sw  void #f #f void #f break-thread #f 'done)
             (go mk-t #f  nada break-on nada  sw sw sw  void #f #f void #f break-thread #f 'done)

             ;; Enable break in pre shouldn't affect act/done
             (go mk-t #t  break-on nada nada  sw sw sw  void #f #f break-thread #f void #f #f)
             (go mk-t #t  break-on nada nada  sw sw sw  void #f #f void #f break-thread #f #f))
           (list break-thread sync-idle/break-thread)))
        (list void sleep)))
     ;; We'll make threads in three modes: normal, restore a continuation into pre,
     ;;  and restore a continuation into act
     (let* ([no-capture (lambda (reset body) (body))]
	    [plain-mk-t (lambda args
			  (apply mk-t 
				 (lambda (f) (f))
				 no-capture no-capture no-capture
				 args))]
	    [mk-capturing (lambda (which)
			    (let* ([k+reset #f]
				   [capture (lambda (reset body)
					      (let/cc k 
						(set! k+reset (cons k reset)))
					      (body))])
			      ;; Grab a continuation for the dyn-wind's pre/act/post
			      (go (lambda args
				    (apply mk-t 
					   (lambda (f) (f))
					   (if (eq? which 'pre) capture no-capture)
					   (if (eq? which 'act) capture no-capture)
					   (if (eq? which 'post) capture no-capture)
					   args))
				  #f  void void void  sw sw sw  void #f #f void #f void #f #f)
			      (lambda args
				(apply mk-t 
				       (lambda (f)
					 ;; First, reset the arguments that are in the continuation's
					 ;;  state
					 (apply (cdr k+reset) no-capture no-capture no-capture args)
					 ;; Now restore the continuation
					 ((car k+reset)))
				       no-capture no-capture no-capture
				       args))))])
       (list plain-mk-t
	     (procedure-rename (mk-capturing 'pre) 'pre-capturing)
	     (procedure-rename (mk-capturing 'act) 'act-capturing))))))

;; ----------------------------------------
;; Check wrap-evt result superseded by internally
;;  installed constant (i.e., the input port):

(let ([p (make-input-port
	  'test
	  (lambda (bstr) never-evt)
	  (lambda (bstr skip-count progress-evt)
	    (wrap-evt always-evt (lambda (_) 1)))
	  void)])
  ;; Make sure we don't get 1
  (test p sync p))

;; ----------------------------------------
;; Check large `choice-evt' chain in reasonable time (e.g., not quadratic)

(let ([N 50000])
  (test
   #t
   (lambda (v) (< -1 v N))
   (sync
    (for/fold ([e (wrap-evt always-evt (lambda (x) 0))]) ([i (in-range N)])
      (choice-evt (wrap-evt always-evt (lambda (x) i)) e)))))

;; ----------------------------------------
 ;; box-cas! tests

;; successful cas
(let ()
  (define b (box #f))
  (parameterize ([wrong-result-retries cas-retries])
    (test #true box-cas! b #f #true))
  (test #true unbox b))

;; unsuccessful cas
(let ()
  (define b (box #f))
  (test #f box-cas! b #true #f)
  (test #f unbox b))

;; cas using allocated data
(let ()
  (define b (box '()))
  (define x (cons 1 (unbox b)))
  (parameterize ([wrong-result-retries cas-retries])
    (test #true box-cas! b '() x))
  (test x unbox b)
  (parameterize ([wrong-result-retries cas-retries])
    (test #true box-cas! b x '()))
  (test '() unbox b)
  (test #f box-cas! b x '())
  (test '() unbox b))

;; optional number of retries
(test #t procedure-arity-includes? box-cas! 3 #t)
(test #t procedure-arity-includes? box-cas! 4 #t)
(test #f procedure-arity-includes? box-cas! 5)
(let ([b (box 0)])
  (for ([retries (in-list '(0 1 3 255))])
    (define old (unbox b))
    (define new (list retries))
    (test #f box-cas! b (list 'other) new retries)
    (test old unbox b)
    (parameterize ([wrong-result-retries cas-retries])
      (test #t box-cas! b old new retries))
    (test new unbox b))
  ;; as an immediate application with a literal and with a variable
  (set-box! b 0)
  (test #f 'literal (box-cas! b 1 2 0))
  (test #f 'literal (box-cas! b 1 2 255))
  (let loop () (unless (box-cas! b 0 1 0) (loop)))
  (test 1 unbox b)
  (let loop () (unless (box-cas! b 1 2 2) (loop)))
  (test 2 unbox b)
  (let ([n (string->number "4")])
    (test #f 'variable (box-cas! b 1 2 n))
    (let loop () (unless (box-cas! b 2 3 n) (loop))))
  (test 3 unbox b)
  (for ([bad (in-list '(-1 256 1.0 #f a +inf.0 1000000000000000000000))])
    (err/rt-test (box-cas! b 3 4 bad) exn:fail:contract? #rx"box-cas!.*byte[?]"))
  (err/rt-test (box-cas! b 3 4 256) exn:fail:contract? #rx"box-cas!.*byte[?]")
  (err/rt-test (box-cas! b 3 4 -1) exn:fail:contract? #rx"box-cas!.*byte[?]")
  (test 3 unbox b)
  (err/rt-test (box-cas! (box-immutable 1) 1 2 0))
  (err/rt-test (box-cas! 'not-a-box 1 2 'not-a-byte) exn:fail:contract? #rx"box[?]"))

(let ([g (lambda (x y) y)])
  (err/rt-test (box-cas! (impersonate-box (box 1) g g) 1 2))
  (err/rt-test (box-cas! (chaperone-box (box 1) g g) 1 2))
  (err/rt-test (box-cas! (box-immutable 1) 1 2)))

;; ----------------------------------------
;; vector-cas! tests

;; successful cas
(let ()
  (define v (vector #f #t))
  (parameterize ([wrong-result-retries cas-retries])
    (test #t vector-cas! v 0 #f #t))
  (test #t vector-ref v 0)
  (parameterize ([wrong-result-retries cas-retries])
    (test #t vector-cas! v 1 #t #f))
  (test #f vector-ref v 1))

;; unsuccessful cas
(let ()
  (define v (vector #f #t))
  (test #f vector-cas! v 0 #t #f)
  (test #f vector-ref v 0)
  (test #f vector-cas! v 1 #f #t)
  (test #t vector-ref v 1))

;; cas using allocated data
(let ()
  (define v (vector '()))
  (define x (cons 1 (vector-ref v 0)))
  (parameterize ([wrong-result-retries cas-retries])
    (test #t vector-cas! v 0 '() x))
  (test x vector-ref v 0)
  (parameterize ([wrong-result-retries cas-retries])
    (test #t vector-cas! v 0 x '()))
  (test '() vector-ref v 0)
  (test #f vector-cas! v 0 x '())
  (test '() vector-ref v 0))

;; optional number of retries
(test #t procedure-arity-includes? vector-cas! 4 #t)
(test #t procedure-arity-includes? vector-cas! 5 #t)
(test #f procedure-arity-includes? vector-cas! 6)
(let ([v (vector 0 0 0)])
  (for* ([retries (in-list '(0 1 3 255))]
         [i (in-range 3)])
    (define old (vector-ref v i))
    (define new (list retries i))
    (test #f vector-cas! v i (list 'other) new retries)
    (test old vector-ref v i)
    (parameterize ([wrong-result-retries cas-retries])
      (test #t vector-cas! v i old new retries))
    (test new vector-ref v i))
  (vector-set! v 1 0)
  (test #f 'literal (vector-cas! v 1 1 2 0))
  (let loop () (unless (vector-cas! v 1 0 1 0) (loop)))
  (let loop () (unless (vector-cas! v 1 1 2 7) (loop)))
  (let ([n (string->number "4")] [i (string->number "1")])
    (test #f 'variable (vector-cas! v i 1 2 n))
    (let loop () (unless (vector-cas! v i 2 3 n) (loop))))
  (test '((255 0) 3 (255 2)) vector->list v)
  (for ([bad (in-list '(-1 256 1.0 #f a +inf.0 1000000000000000000000))])
    (err/rt-test (vector-cas! v 1 3 4 bad) exn:fail:contract? #rx"vector-cas!.*byte[?]"))
  (err/rt-test (vector-cas! v 1 3 4 256) exn:fail:contract? #rx"vector-cas!.*byte[?]")
  (test 3 vector-ref v 1)
  (err/rt-test (vector-cas! v 3 0 1 0) exn:fail:contract? #rx"index")
  (err/rt-test (vector-cas! v 'x 0 1 0))
  (err/rt-test (vector-cas! (vector-immutable 1) 0 1 2 0)))

(let ([g (lambda (x y) y)])
  (err/rt-test (vector-cas! (impersonate-vector (vector 1) g g) 0 1 2))
  (err/rt-test (vector-cas! (chaperone-vector (vector 1) g g) 0 1 2))
  (err/rt-test (vector-cas! (vector-immutable 1) 0 1 2)))

;; ----------------------------------------

(err/rt-test (sync/enable-break #f (make-semaphore 1)))
(test #t semaphore? (sync/enable-break (make-semaphore 1)))
(test #t semaphore? (sync/timeout/enable-break #f (make-semaphore 1)))

;; ----------------------------------------

;; zero-argument case:
(test #f sync/timeout 0)
(test #f sync
      (handle-evt (system-idle-evt)
                  (lambda (_) #f))
      (thread (lambda () (sync))))

(let ([t (thread (lambda () (with-handlers ([exn:break? void]) (sync))))])
  (sync (system-idle-evt))
  (break-thread t)
  (test t sync t))

;; ----------------------------------------
;; result from a break during `sync`

(let ()
  (define (try wrap val)
    (for ([tsync (list sync sync/enable-break)])
      (define ch (make-channel))
      (define got #f)
      (define t (thread (lambda ()
                          (define nack #f)
                          (call-with-exception-handler
                           (lambda (exn)
                             (test #f sync/timeout 0 nack)
                             (if (exn:break? exn)
                                 ((exn:break-continuation exn))
                                 exn))
                           (lambda ()
                             (set! got (tsync (nack-guard-evt
                                               (lambda (n)
                                                 (set! nack n)
                                                 (wrap ch))))))))))
      (sync (system-idle-evt))
      (break-thread t)
      (sync (system-idle-evt))
      (channel-put ch val)
      (sync t)
      (test val values got)))

  (try values 'ok-channel)
  (try (lambda (c) (choice-evt c (alarm-evt (+ 10000 (current-inexact-monotonic-milliseconds)) #t)))
       'ok-channel+alarm))

;; ----------------------------------------
;; Extra check that a sync/enable-break either succeeds or breaks,
;; where we avoid explicit thread synchronization and spin to
;; try to get different schedules.
;; Based on an example from Bogdan.

(for ([i 50])
  (let ([succeeded? #f]
        [broke? #f])
    (define (spin-then thunk)
      (let loop ([n (random 1000000)])
        (cond
          [(zero? n) (thunk)]
          [else (loop (sub1 n))])))
    (struct p ()
      #:property prop:evt (unsafe-poller
                           (lambda (self wakeups)
                             ;; loop to try to be slow
                             (spin-then
                              (lambda ()
                                (set! succeeded? #t)
                                (values (list 'success) #f))))))
    (define ready-sema (make-semaphore))
    (define t (thread (lambda ()
                        (parameterize-break #f
                          (semaphore-post ready-sema)
                          (with-handlers ([exn:break? (lambda (exn)
                                                        (set! broke? #t))])
                            (sync/enable-break (p)))))))
    (semaphore-wait ready-sema)
    (spin-then (lambda () (break-thread t)))
    (sync t)
    (test #t 'xor-on-success-and-break (if succeeded? (not broke?) broke?))))

;; ----------------------------------------
;; Make sure that suspending a thread that's blocked on a
;; semaphore works right when the semaphore becomes available
;; before the thread is resumed

(let ()
  (define s (make-semaphore))
  (define v #f)
  (define t (thread
             (lambda ()
               (set! v (sync (wrap-evt s (lambda (v) 'ok)))))))
  (sync (system-idle-evt))
  (thread-suspend t)
  (sync (system-idle-evt))
  (semaphore-post s)
  (thread-resume t)
  (void (sync t))
  (test 'ok values v))

;; ----------------------------------------
;; Try to make a semaphore-post succeed at exactly
;; the same time that a `sync/timeout` times out

(for ([i 10])
  (define s (make-semaphore))
  (define t (thread
             (lambda ()
               (sleep (- 0.1 (* 0.001 (random))))
               (semaphore-post s))))
  (define r (sync/timeout 0.1 s))
  (unless r
    ;; This will get stuck if the success of time sync got lost
    (sync s))
  (thread-wait t))

;; ----------------------------------------
;; regression test to check that when a choice evt replaces a single
;; event, an already-chosen event (perhaps represented as an index) is
;; not misinterpreted later

(for ([i (in-range 10)])
  (define ch (make-channel))
  (define v
    (sync (guard-evt
           (lambda ()
             (thread (lambda () (channel-put ch 0)))
             (sync (system-idle-evt))
             (choice-evt
              (wrap-evt always-evt (lambda (v) 1))
              (wrap-evt always-evt (lambda (v) 2))
              (wrap-evt always-evt (lambda (v) 3)))))
          ch))
  (unless (memq v '(0 1 2 3))
    (error "bad sync result" v)))

;; ----------------------------------------

(test #t <= starting-monotonic-time (current-inexact-monotonic-milliseconds))

;; ----------------------------------------
;; regression test to check that a thread can be killed when it has been
;; woken by a `sync` timeout, but suspended before it could run again;
;; an internal error would exit the process

(test #t 'kill-suspended-after-timeout
      (for/and ([i (in-range 10)])
        (define t (thread (lambda () (sync/timeout 0.005 never-evt))))
        (sync (system-idle-evt))
        ;; Keep the scheduler from running until the timeout of `t` has
        ;; passed; when `busy` is swapped out, the scheduler wakes `t`, but
        ;; it runs the current thread before `t`
        (define busy (thread (lambda ()
                               (define end (+ (current-inexact-monotonic-milliseconds) 10))
                               (start-atomic)
                               (let loop ()
                                 (when (< (current-inexact-monotonic-milliseconds) end)
                                   (loop)))
                               (end-atomic))))
        (sleep)
        (thread-suspend t)
        (kill-thread t)
        (thread-wait busy)
        (thread-dead? t)))

;; ----------------------------------------
;; An empty `choice-evt` is like `never-evt`, also for a NACK

(for ([make (list (lambda () never-evt)
                  (lambda () (choice-evt))
                  (lambda () (choice-evt never-evt)))]
      [name '(never empty never-choice)])
  (define (check how act)
    (define nack #f)
    (define s (make-semaphore))
    (define t (thread (lambda ()
                        (sync (nack-guard-evt (lambda (n) (set! nack n) (make)))
                              s))))
    (sync (system-idle-evt))
    (act t s)
    (test 'nack (list 'nack-for-empty how name)
          (sync/timeout 5 (wrap-evt nack (lambda (v) 'nack)))))
  (check 'other-selected (lambda (t s) (semaphore-post s)))
  (check 'killed (lambda (t s) (kill-thread t))))

;; The result of a guard that doesn't return an event is the guard itself

(let ()
  (define (check make)
    (define e (make))
    (define (try-sync e)
      (with-handlers ([exn:fail? (lambda (x) 'error)])
        (sync e)))
    (test #t eq? e (try-sync e))
    (test #t eq? e (try-sync (choice-evt e never-evt)))
    (test (list e) try-sync (wrap-evt e list)))
  (check (lambda () (guard-evt (lambda () 5))))
  (check (lambda () (poll-guard-evt (lambda (poll?) 5))))
  (check (lambda () (nack-guard-evt (lambda (nack) 5)))))

;; The procedure of a chaperoned event is called no matter how the event
;; is constructed and where `sync` gets it

(let ()
  (define (check name evt expected)
    (define called 0)
    (define ch (chaperone-evt evt
                              (lambda (e)
                                (set! called (add1 called))
                                (values e values))))
    (define (check-one how e)
      (set! called 0)
      (test expected (list 'chaperone name how) (sync/timeout 5 e))
      (test #t (list 'chaperone-called name how) (positive? called)))
    (check-one 'direct ch)
    (check-one 'other (choice-evt ch (make-semaphore)))
    (check-one 'guard (guard-evt (lambda () ch)))
    (check-one 'poll-guard (poll-guard-evt (lambda (poll?) ch)))
    (check-one 'nack-guard (nack-guard-evt (lambda (nack) ch)))
    (check-one 'replace (replace-evt always-evt (lambda (v) ch))))
  (check 'always always-evt always-evt)
  (check 'wrap (wrap-evt always-evt (lambda (v) 'w)) 'w)
  (check 'choice (choice-evt never-evt (wrap-evt always-evt (lambda (v) 'c))) 'c)
  (check 'big-choice (choice-evt never-evt never-evt never-evt
                                 (wrap-evt always-evt (lambda (v) 'c)))
         'c)
  (check 'guard (guard-evt (lambda () (wrap-evt always-evt (lambda (v) 'g)))) 'g))

;; ----------------------------------------
;; `thread-receive-evt` while the same thread uses its mailbox in a guard

(let ()
  ;; Whether a case goes wrong can depend on the order in which `sync`
  ;; polls the events, so each case runs with several fixed seeds for
  ;; `current-evt-pseudo-random-generator` and stops at the first
  ;; unexpected result
  (define SEEDS 8)
  (define (seeded-thread seed body)
    (thread #:keep 'results
            (lambda ()
              (parameterize ([current-evt-pseudo-random-generator
                              (vector->pseudo-random-generator
                               (vector 1 2 3 4 5 (add1 seed)))])
                (body)))))
  (define (for-seeds expected run)
    (for/fold ([r expected]) ([seed (in-range SEEDS)]
                              #:break (not (equal? r expected)))
      (run seed)))
  ;; Runs `(body)` in a thread that is sent the `msgs`, one at a time
  (define (check expected msgs body)
    (test expected 'nested-receive
          (for-seeds
           expected
           (lambda (seed)
             (define t (seeded-thread seed body))
             (for ([m (in-list msgs)])
               (sync (system-idle-evt))
               (thread-send t m void))
             (define r (if (sync/timeout 0.2 t)
                           (thread-wait t)
                           'waiting))
             (kill-thread t)
             r))))
  (define (outer-sync . evts)
    (apply sync
           (wrap-evt (thread-receive-evt)
                     (lambda (e) (list 'outer (thread-try-receive))))
           evts))
  ;; the outer `sync` doesn't lose its wakeup
  (define (guard-with thunk)
    (guard-evt (lambda () (thunk) never-evt)))
  (check '(outer b) '(a b)
         (lambda () (outer-sync (guard-with thread-receive))))
  (check '(outer b) '(a b)
         (lambda ()
           (outer-sync (guard-with (lambda ()
                                     (sync (thread-receive-evt))
                                     (thread-receive))))))
  (check '(outer a) '(a)
         (lambda () (outer-sync (guard-with (lambda () (sync (thread-receive-evt)))))))
  (check '(outer a) '(a)
         (lambda () (outer-sync (guard-with (lambda () (sync/timeout 0.01 (thread-receive-evt)))))))
  (check '(outer a) '(a)
         (lambda ()
           (sync (replace-evt always-evt
                              (lambda (v)
                                (choice-evt
                                 (wrap-evt (thread-receive-evt)
                                           (lambda (e) (list 'outer (thread-try-receive))))
                                 (guard-with (lambda () (sync/timeout 0.01 (thread-receive-evt))))))))))
  ;; the message arrives after the nested `sync` is done
  (check '(outer a) '(a)
         (lambda ()
           (outer-sync (guard-with (lambda () (sync/timeout 0 (thread-receive-evt)))))))
  (check '(outer a) '(a)
         (lambda ()
           (define s (make-semaphore 1))
           (outer-sync (guard-with (lambda () (sync (thread-receive-evt) s))))))
  ;; a nested use in the same `sync` is abandoned before the message
  (for ([nested (list (lambda (e) (replace-evt e (lambda (v) never-evt)))
                      (lambda (e) (guard-with (lambda () (sync e)))))]
        [name '(replace guard)])
    (test '(outer a) (list 'nested-receive-abandoned name)
          (for-seeds
           '(outer a)
           (lambda (seed)
             (define s (make-semaphore))
             (define t (seeded-thread
                        seed
                        (lambda ()
                          (outer-sync (nested (choice-evt s (thread-receive-evt)))))))
             (sync (system-idle-evt))
             (semaphore-post s)
             (sync (system-idle-evt))
             (thread-send t 'a)
             (define r (if (sync/timeout 5 t)
                           (thread-wait t)
                           'no-wakeup))
             (kill-thread t)
             r))))
  ;; the outer `sync` isn't selected for a message that is gone
  (check 'waiting '(a)
         (lambda () (outer-sync (guard-with thread-receive))))
  (check 'waiting '(a)
         (lambda ()
           (outer-sync (guard-with (lambda ()
                                     (sync (thread-receive-evt))
                                     (thread-receive))))))
  ;; a message that is put back
  (check '(outer z) '()
         (lambda ()
           (outer-sync (guard-with (lambda () (thread-rewind-receive '(z)))))))
  ;; several events for the same mailbox
  (check '(1 a) '(a)
         (lambda ()
           (define (receive n) (wrap-evt (thread-receive-evt) (lambda (e) 1)))
           (list (sync (receive 1) (receive 2)) (thread-try-receive))))
  ;; an ignored break while waiting
  (let ()
    (define t (thread #:keep 'results
                      (lambda ()
                        (parameterize-break #f
                          (outer-sync (guard-with void))))))
    (sync (system-idle-evt))
    (break-thread t)
    (sync (system-idle-evt))
    (thread-send t 'a)
    (test t sync/timeout 5 t)
    (test '(outer a) thread-wait t)))

;; ----------------------------------------
;; Leaving `sync/enable-break` by an exception does not leave anything
;; behind in the thread

(let ()
  (define (check name go)
    (define grown
      (thread-wait
       (thread #:keep 'results
               (lambda ()
                 (define (mem)
                   (for ([i 3]) (collect-garbage))
                   (current-memory-use))
                 (define (run n)
                   (for ([i (in-range n)])
                     (with-handlers ([void void])
                       (go))))
                 (run 100)
                 (define before (mem))
                 (run 10000)
                 (- (mem) before)))))
    ;; the leak was more than 100 bytes for each round
    (test #t (list 'enable-break-memory name grown) (grown . < . 500000)))
  (define s (make-semaphore))
  (check 'break (lambda ()
                  (parameterize-break #f
                    (break-thread (current-thread))
                    (sync/enable-break s))))
  (check 'wrapper (lambda ()
                    (parameterize-break #f
                      (sync/enable-break (wrap-evt always-evt (lambda (v) (raise 'no))))))))

;; ----------------------------------------

(report-errs)
