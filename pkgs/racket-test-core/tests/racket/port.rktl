
(load-relative "loadtest.rktl")
(require compiler/find-exe
         racket/port
         racket/place
         (only-in ffi/unsafe/atomic in-atomic-mode?)
         ffi/unsafe/custodian)

(Section 'port)

(define (call-in-temporary-directory thunk)
  (define dir (make-temporary-file "tmp~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (parameterize ([current-directory dir])
       (thunk)))
   (lambda () (delete-directory dir))))

(define thread-procs (list thread
                           (lambda (thunk) (thread #:pool 'own thunk))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Tests for progress events and commits

(define (test-hello-port p commit-eof?)
  (let ([progress-evt1 (port-progress-evt p)])
    (test #t evt? progress-evt1)
    (test #t progress-evt? progress-evt1)
    (test #t progress-evt? progress-evt1 p)
    (test #f progress-evt? progress-evt1 (open-input-string ""))
    (test #f sync/timeout 0 progress-evt1)
    (test #f sync/timeout 0 progress-evt1)
    (test #\h read-char p)
    (test progress-evt1 sync/timeout 0 progress-evt1)
    (let ([progress-evt2 (port-progress-evt p)])
      (test #f sync/timeout 0 progress-evt2)
      (test #\e peek-char p)
      (test #f sync/timeout 0 progress-evt2)
      (test #f port-commit-peeked 1 progress-evt1 always-evt p)
      (test #t port-commit-peeked 1 progress-evt2 always-evt p)
      (test progress-evt1 sync/timeout 0 progress-evt1)
      (test progress-evt2 sync/timeout 0 progress-evt2)
      (let ([progress-evt3 (port-progress-evt p)])
	(test #\l peek-char p)
	(test #\l peek-char p 1)
	(test #\o peek-char p 2)
	(test eof peek-char p 3)
	(test eof peek-char p 4)
	(test #t port-commit-peeked 2 progress-evt3 always-evt p)
	(test #\o peek-char p)
	(test eof peek-char p 1)
	(let ([progress-evt4 (port-progress-evt p)])
	  (test #f sync/timeout 0 progress-evt4)
	  (test #t port-commit-peeked (if commit-eof? 2 1) progress-evt4 always-evt p)
	  (test progress-evt4 sync/timeout 0 progress-evt4)
	  (let ([progress-evt5 (port-progress-evt p)])
	    (test #f sync/timeout 0 progress-evt5)
	    (test eof peek-char p)
	    (test eof read-char p)
	    (test #f sync/timeout 0 progress-evt5)
            ;; it happens that a commit of EOF succeeds for tested ports:
	    (test #t port-commit-peeked 1 progress-evt5 always-evt p)))))))

(test-hello-port (open-input-string "hello") #f)
(test-hello-port (open-input-string "hello") #t)
(let ([test-pipe
       (lambda (commit-eof?)
	 (let-values ([(r w) (make-pipe)])
	   (write-string "hello" w)
	   (close-output-port w)
	   (test-hello-port r commit-eof?)))])
  (test-pipe #f)
  (test-pipe #t))
(let ([test-file
       (lambda (commit-eof?)
         (call-in-temporary-directory
          (lambda ()
            (with-output-to-file "tmp8"
              #:exists 'truncate/replace
              (lambda () (write-string "hello")))
            (define p (open-input-file "tmp8"))
            (test-hello-port p commit-eof?)
            (close-input-port p)
            (delete-file "tmp8"))))])
  (test-file #f)
  (test-file #t))

(let-values ([(r w) (make-pipe)])
  (test #t pipe-port? r)
  (test #t pipe-port? w)
  (write-byte 200 w)
  (test #t byte-ready? r)
  (test #f char-ready? r))

;; Reading a byte that was peeked before is progress, no matter whether
;; the port keeps one peeked byte or more, and how the byte is read:
(call-in-temporary-directory
 (lambda ()
   (with-output-to-file "tmp8"
     (lambda () (write-string "hello")))
   (for* ([peek-n (in-list '(1 3))]
          [read-one (in-list (list read-byte
                                   read-char
                                   (lambda (p) (read-bytes 1 p))
                                   (lambda (p) (read-bytes-avail!* (make-bytes 1) p))))])
     (define p (open-input-file "tmp8"))
     (peek-bytes peek-n 0 p)
     (define e (port-progress-evt p))
     (test #f sync/timeout 0 e)
     (read-one p)
     (test e sync/timeout 0 e)
     (test #f port-commit-peeked 1 e always-evt p)
     (test #"ello" read-bytes 10 p)
     (close-input-port p))
   (delete-file "tmp8")))

;; Threads that peek and read the same port: each byte is delivered once,
;; even if a thread is swapped out while it gets bytes that were peeked
;; before. The thread switches are not under the control of the test, so
;; it repeats for a while.
(call-in-temporary-directory
 (lambda ()
   (define len 24)
   (define total (* len 100000))
   (with-output-to-file "tmp8"
     (lambda () (write-bytes (make-bytes total 97))))
   (define end (+ (current-inexact-milliseconds) 3000))
   (define (try)
     (define p (open-input-file "tmp8"))
     (define counts (make-vector 4 0))
     (define ts
       (for/list ([i (in-range 4)])
         (thread
          (lambda ()
            (define peeked (make-bytes len))
            (let loop ()
              (define bstr (make-bytes len 0))
              (peek-bytes-avail! peeked 0 #f p)
              (define n (read-bytes-avail! bstr p))
              (unless (eof-object? n)
                ;; bytes that are not from the port are not counted
                (define got (if (and (= n len) (eqv? 97 (bytes-ref bstr (sub1 n))))
                                n
                                (for/sum ([b (in-bytes bstr)]) (if (eqv? b 97) 1 0))))
                (vector-set! counts i (+ got (vector-ref counts i)))
                (loop)))))))
     (define done? (for/and ([t (in-list ts)]) (and (sync/timeout 20 t) #t)))
     (for-each kill-thread ts)
     (close-input-port p)
     (list done? (for/sum ([c (in-vector counts)]) c)))
   (define result
     (let loop ()
       (define r (try))
       (if (and (equal? r (list #t total))
                (< (current-inexact-milliseconds) end))
           (loop)
           r)))
   (test (list #t total) values result)
   (delete-file "tmp8")))

;; Threads that peek a special from the same port, where other threads
;; run while the port's progress evt or location is checked
(let ()
  (define (special src line col pos) 'special)
  (define (make-in read-in peek-in get-location)
    (define in
      (make-input-port 'special read-in peek-in void
                       (lambda () (guard-evt (lambda () (sleep 0) never-evt)))
                       (lambda (n evt target) #f)
                       get-location))
    (when get-location (port-count-lines! in))
    in)
  (define direct (list (lambda (bstr) special)
                       (lambda (bstr skip evt) special)))
  (define other (apply make-input-port 'other (append direct (list void))))
  (define (peek-one in evt) (peek-byte-or-special in 0 evt))
  (define (peek-avail in evt)
    (define v (peek-bytes-avail! (make-bytes 4) 0 evt in))
    (if (procedure? v) (v #f #f #f #f) v))
  (for* ([procs (in-list (list (list other other) direct))]
         [get-location (in-list (list #f (lambda () (sleep 0) (values 1 0 1))))]
         [peeks (in-list (list (list peek-one peek-one)
                               (list peek-avail peek-avail)
                               (list peek-one peek-avail)))])
    (define in (make-in (car procs) (cadr procs) get-location))
    (define results (make-vector (length peeks) #f))
    (define ts
      (for/list ([peek (in-list peeks)]
                 [i (in-naturals)])
        (thread (lambda ()
                  (define evt (port-progress-evt in))
                  (vector-set! results i
                               (for/and ([j (in-range 20)])
                                 (eq? 'special (peek in evt))))))))
    (for ([t (in-list ts)]) (sync t))
    (test '#(#t #t) values results)))

;; Progress evts for a closed port should start out ready:
(let ()
  (define-values (i o) (make-pipe))
  (close-input-port i)
  (test #t evt? (sync/timeout 0 (port-progress-evt i)))
  (test 0 peek-bytes-avail! (make-bytes 10) 0 (port-progress-evt i) i))

(test #f pipe-port? (open-input-string ""))
(test #f pipe-port? (open-output-string))

(test #t string-port? (open-input-string ""))
(test #t string-port? (open-input-bytes #""))
(test #t string-port? (open-output-bytes))
(test #t string-port? (open-output-string))

;; concurrent close on input fails
(for ([thread (in-list thread-procs)])
  (define-values (i o) (make-pipe))
  (thread (lambda ()
            (sync (system-idle-evt))
            (close-input-port i)))
  (err/rt-test
   (peek-bytes-avail! (make-bytes 10) 0 #f i)
   exn:fail?))

;; concurrent close on input triggers progress
(for ([thread (in-list thread-procs)])
  (define-values (i o) (make-pipe))
  (thread (lambda ()
            (sync (system-idle-evt))
            (close-input-port i)))
  (test 0 peek-bytes-avail! (make-bytes 10) 0 (port-progress-evt i) i))

;; concurrent close on output fails
(for ([thread (in-list thread-procs)])
  (define-values (i o) (make-pipe 4096))
  (thread (lambda ()
            (sync (system-idle-evt))
            (close-output-port o)))
  (err/rt-test
   (let loop ()
     (write-bytes #"hello" o)
     (loop))
   exn:fail?))

;; concurrent close of input unblocks limited output
(for ([thread (in-list thread-procs)])
  (define-values (i o) (make-pipe 4096))
  (define done? #f)
  (thread (lambda ()
            (sync (system-idle-evt))
            (set! done? #t)
            (close-input-port i)))

  ;; Shouldn't get stuck:
  (let loop ()
    (write-bytes #"hello" o)
    (unless done?
      (loop))))

(test '(#t #t #t #t #t #t #t #t #t #t)
      'concurrent-read
      (let ()
        (define-values (i o) (make-pipe 4096))
        (map
         thread-wait
         (for/list ([k (in-range 10)])
           (thread #:pool 'own
                   #:keep 'results
                   (lambda ()
                     (for/and ([j (in-range 1000)])
                       (write-bytes #"a" o)
                       (equal? #"a" (read-bytes 1 i)))))))))

(test 6000
      'concurrent-write
      (let ()
        (define o (open-output-bytes))
        (for-each
         thread-wait
         (for/list ([k (in-range 6)])
           (thread #:pool 'own
                   (lambda ()
                     (for ([j (in-range 1000)])
                       (write-bytes #"a" o))))))
        (bytes-length (get-output-bytes o))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Based on the Racket manual...

;; A port with no input...
;; Easy: \scheme{(open-input-bytes #"")}
;; Hard:
(define /dev/null-in 
  (make-input-port 'null
		   (lambda (s) eof)
		   (lambda (skip s progress-evt) eof)
		   void
		   (lambda () never-evt)
		   (lambda (k progress-evt done-evt)
		     (error "no successful peeks!"))))
(test eof read-char /dev/null-in)
(test eof peek-char /dev/null-in)
(test eof read-byte-or-special /dev/null-in)
(test eof peek-byte-or-special /dev/null-in 100)
(test #t evt? (port-progress-evt /dev/null-in))
(test #f sync/timeout 0 (port-progress-evt /dev/null-in))
(err/rt-test (port-commit-peeked 100 (port-progress-evt /dev/null-in) always-evt /dev/null-in)
	     exn:fail?)
(err/rt-test (port-commit-peeked 100 never-evt always-evt /dev/null-in))

;; A port that produces a stream of 1s, but always
;; though an evt:
(let ()
  (define stubborn-infinite-ones
    (make-input-port
     'ones
     (lambda (s)
       (wrap-evt always-evt
                 (lambda (ae)
                   (bytes-set! s 0 (char->integer #\1))
                   1)))
     (lambda (s skip-n progress-evt)
       (wrap-evt always-evt
                 (lambda (ae)
                   (bytes-set! s 0 (char->integer #\1))
                   1)))
     void))
  (test "11111" read-string 5 stubborn-infinite-ones)
  (test "11111" peek-string 5 0 stubborn-infinite-ones)
  (test #t byte-ready? stubborn-infinite-ones)
  (test #t char-ready? stubborn-infinite-ones)
  (test "11111" read-string 5 stubborn-infinite-ones)
  (test stubborn-infinite-ones sync/timeout 0 stubborn-infinite-ones))

;; A port that produces a stream of 1s:
(define infinite-ones 
  (make-input-port
   'ones
   (lambda (s) 
     (bytes-set! s 0 (char->integer #\1)) 1)
   #f
   void))
(test "11111" read-string 5 infinite-ones)

;; An infinite stream of 1s with a specific peek procedure:
(define infinite-ones 
  (let ([one! (lambda (s) 
	        (bytes-set! s 0 (char->integer #\1)) 1)])
    (make-input-port
     'ones
     one!
     (lambda (s skip progress-evt) (one! s))
     void)))
(test "11111" read-string 5 infinite-ones)

;; Now we can peek ahead arbitrarily far:
(test "11111" peek-string 5 (expt 2 5000) infinite-ones)

;; The port doesn't supply procedures to implement progress events:
(test #f port-provides-progress-evts? infinite-ones)
(err/rt-test (port-progress-evt infinite-ones) exn:application:mismatch?)

;; This port produces 0, 1, 2, 0, 1, 2, etc,
;;  but it is not thread-safe, because multiple
;;  threads might read and change n
(define mod3-peeked? #f)
(define mod3-cycle/one-thread
  (let* ([n 2]
	 [mod! (lambda (s delta)
		 (bytes-set! s 0 (+ 48 (modulo (+ n delta) 3)))
                 1)])
    (make-input-port
     'mod3-cycle/not-thread-safe
     (lambda (s)
       (set! n (modulo (add1 n) 3))
       (mod! s 0))
     (lambda (s skip progress-evt)
       (set! mod3-peeked? #t)
       (mod! s (add1 skip)))
     void)))
(test "01201" read-string 5 mod3-cycle/one-thread)
(test #f values mod3-peeked?)
(test "20120" peek-string 5 (sub1 (expt 2 5000)) mod3-cycle/one-thread)

;; Same thing, but thread-safe and kill-safe, and with progress
;; events. Only the server thread touches the stateful part
;; directly. (See the output port examples for a simpler thread-safe
;; example, but this one is more general.)
(define (make-mod3-cycle)
  (define read-req-ch (make-channel))
  (define peek-req-ch (make-channel))
  (define progress-req-ch (make-channel))
  (define commit-req-ch (make-channel))
  (define close-req-ch (make-channel))
  (define closed? #f)
  (define n 0)
  (define progress-sema #f)
  (define (mod! s delta)
    (bytes-set! s 0 (+ 48 (modulo (+ n delta) 3)))
    1)
  (define (remq v l)
    (if (eq? (car l) v)
	(cdr l)
	(cons (car l) (remq v (cdr l)))))
  ;; ----------------------------------------
  ;; The server has a list of outstanding commit requests,
  ;;  and it also must service each port operation (read, 
  ;;  progress-evt, etc.)
  (define (serve commit-reqs response-evts)
    (apply
     sync
     (handle-evt read-req-ch (handle-read commit-reqs response-evts))
     (handle-evt progress-req-ch (handle-progress commit-reqs response-evts))
     (handle-evt commit-req-ch (add-commit commit-reqs response-evts))
     (handle-evt close-req-ch (handle-close commit-reqs response-evts))
     (append
      (map (make-handle-response commit-reqs response-evts) response-evts)
      (map (make-handle-commit commit-reqs response-evts) commit-reqs))))
  ;; Read/peek request: fill in the string and commit
  (define ((handle-read commit-reqs response-evts) r)
    (let ([s (car r)]
	  [skip (cadr r)]
	  [ch (caddr r)]
	  [nack (cadddr r)]
	  [peek? (car (cddddr r))]
	  [progress-evt (cdr (cddddr r))])
      (let ([nothing? (or closed?
			  (and progress-evt
			       (sync/timeout 0 progress-evt)))])
	(unless nothing?
	  (mod! s skip)
	  (unless peek?
	    (commit! 1)))
	;; Add an event to respond:
	(serve commit-reqs
	       (cons (choice-evt nack
				 (channel-put-evt ch (if nothing? 
							 #f
							 (if closed? 0 1))))
		     response-evts)))))
  ;; Progress request: send a peek evt for the current 
  ;;  progress-sema
  (define ((handle-progress commit-reqs response-evts) r)
    (let ([ch (car r)]
	  [nack (cdr r)])
      (unless progress-sema
	(set! progress-sema (make-semaphore (if closed? 1 0))))
      ;; Add an event to respond:
      (serve commit-reqs
	     (cons (choice-evt nack
			       (channel-put-evt
				ch
				(semaphore-peek-evt progress-sema)))
		   response-evts))))
  ;; Commit request: add the request to the list
  (define ((add-commit commit-reqs response-evts) r)
    (serve (cons r commit-reqs) response-evts))
  ;; Commit handling: watch out for progress, in which case
  ;;  the response is a commit failure; otherwise, try
  ;;  to sync for a commit. In either event, remove the
  ;;  request from the list
  (define ((make-handle-commit commit-reqs response-evts) r)
    (let ([k (car r)]
	  [progress-evt (cadr r)]
	  [done-evt (caddr r)]
	  [ch (cadddr r)]
	  [nack (cddddr r)])
      ;; Note: we don't check that k is $\leq$ the sum of
      ;;  previous peeks, because the entire stream is actually
      ;;  known, but we could send an exception in that case.
      (choice-evt
       (handle-evt progress-evt
		   (lambda (x) 
		     (sync nack (channel-put-evt ch #f))
		     (serve (remq r commit-reqs) response-evts)))
       ;; Only create an event to satisfy done-evt if progress-evt
       ;;  isn't already ready.
       ;; Afterward, if progress-evt becomes ready, then this
       ;;  event-making function will be called again.) We know this
       ;;  only because the server control all posts to progress-evt.
       (if (sync/timeout 0 progress-evt)
	   never-evt
	   (handle-evt done-evt
		       (lambda (v)
			 (commit! k)
			 (sync nack (channel-put-evt ch #t))
			 (serve (remq r commit-reqs) response-evts)))))))
  ;; Response handling: as soon as the respondee listerns,
  ;;  remove the response
  (define ((make-handle-response commit-reqs response-evts) evt)
    (handle-evt evt
		(lambda (x)
		  (serve commit-reqs
			 (remq evt response-evts)))))
  ;; Close handling: post the progress sema, if any, and set
  ;;   the \scheme{closed?} flag
  (define ((handle-close commit-reqs response-evts) r)
    (let ([ch (car r)]
	  [nack (cdr r)])
      (set! closed? #t)
      (when progress-sema
	(semaphore-post progress-sema))
      (serve commit-reqs
	     (cons (choice-evt nack
			       (channel-put-evt ch (void)))
		   response-evts))))
  ;; Helper for reads and post-peek commits:
  (define (commit! k)
    (when progress-sema
      (semaphore-post progress-sema)
      (set! progress-sema #f))
    (set! n (+ n k)))
  ;; Start the server thread:
  (define server-thread (thread (lambda () (serve null null))))
  ;; ----------------------------------------
  ;; Client-side helpers:
  (define (req-evt f)
    (nack-guard-evt
     (lambda (nack)
       ;; Be sure that the server thread is running:
       (thread-resume server-thread (current-thread))
       ;; Create a channel to hold the reply:
       (let ([ch (make-channel)])
	 (f ch nack)
	 ch))))
  (define (read-or-peek-evt s skip peek? progress-evt)
    (req-evt (lambda (ch nack)
	       (channel-put read-req-ch (list* s skip ch nack peek? progress-evt)))))
  ;; Make the port:
  (make-input-port 'mod3-cycle
		   ;; Each handler for the port just sends
		   ;;  a request to the server
		   (lambda (s) (read-or-peek-evt s 0 #f #f))
		   (lambda (s skip progress-evt) (read-or-peek-evt s skip #t progress-evt))
		   (lambda () ; close
		     (sync (req-evt
			    (lambda (ch nack)
			      (channel-put progress-req-ch (list* ch nack))))))
		   (lambda () ; progress-evt
		     (sync (req-evt
			    (lambda (ch nack)
			      (channel-put progress-req-ch (list* ch nack))))))
		   (lambda (k progress-evt done-evt)  ; commit
		     (sync (req-evt
			    (lambda (ch nack)
			      (channel-put commit-req-ch
					   (list* k progress-evt done-evt ch nack))))))))

(for ([thread (in-list thread-procs)])
  (let ([mod3-cycle (make-mod3-cycle)])
    (port-progress-evt mod3-cycle)
    (let ([result1 #f]
          [result2 #f])
      (let ([t1 (thread (lambda ()
                          (set! result1 (read-string 5 mod3-cycle))))]
            [t2 (thread (lambda ()
                          (set! result2 (read-string 5 mod3-cycle))))])
        (thread-wait t1)
        (thread-wait t2)
        (test 11 string-length (string-append result1 "," result2))))
    (let ([s (make-bytes 1)]
          [progress-evt (port-progress-evt mod3-cycle)])
      (test 1 peek-bytes-avail! s 0 progress-evt mod3-cycle)
      (test #"1" values s)
      (test #t 
            port-commit-peeked 1 progress-evt (make-semaphore 1)
            mod3-cycle)
      (test #t evt? (sync/timeout 0 progress-evt))
      (test 0 peek-bytes-avail! s 0 progress-evt mod3-cycle)
      (test #f 
            port-commit-peeked 1 progress-evt (make-semaphore 1) 
            mod3-cycle))
    (close-input-port mod3-cycle)))

;; Non-byte port results:
(define infinite-voids
  (make-input-port
   'voids
   (lambda (s) (lambda args 'void))
   (lambda (skip s progress-evt) (lambda args 'void))
   void))
(err/rt-test (read-char infinite-voids) exn:application:mismatch?)
(test 'void read-byte-or-special infinite-voids)
(test 'void read-char-or-special infinite-voids)
(test 'void peek-char-or-special infinite-voids 0)
(test 'special peek-char-or-special infinite-voids 0 'special)
(let ([p (make-input-port
          'voids
          (lambda (s) (lambda args 'void))
          (lambda (skip s progress-evt) (lambda args (error "oops")))
          void)])
  (test 'special peek-char-or-special infinite-voids 0 'special)
  (test 'void read-char-or-special infinite-voids))
(let ([go
       (lambda (get-avail!)
	 (define (get)
	   (if (procedure-arity-includes? get-avail! 1)
	       (get-avail! (make-bytes 10) infinite-voids)
	       (get-avail! (make-bytes 10) 0 #f infinite-voids)))
	 (let ([p (get)])
	   (test #t procedure? p)
	   (test 4 procedure-arity p)
	   (test 'void p 'apple 1 0 1)
	   (err/rt-test (p 'apple 1 0 1) exn:fail:contract?))
	 (let ([p (get)])
	   (err/rt-test (p 'apple 0 0 1))
	   (err/rt-test (p 'apple 1 0 0))
	   (err/rt-test (p 'apple 1 -1 1))))])
  (go read-bytes-avail!)
  (go read-bytes-avail!*)
  (go read-bytes-avail!/enable-break)
  (go peek-bytes-avail!)
  (go peek-bytes-avail!*)
  (go peek-bytes-avail!/enable-break))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Also based on the Racket manual...

(define should-be-breakable? #t)

(define /dev/null-out
  (make-output-port 
   'null
   always-evt
   (lambda (s start end non-block? breakable?)
     (test should-be-breakable? 'breakable breakable?)
     (- end start))
   void
   (lambda (special non-block? breakable?) 
     (test should-be-breakable? 'spec-breakable breakable?)
     #t)
   (lambda (s start end) (wrap-evt
			  always-evt
			  (lambda (x)
			    (- end start))))
   (lambda (special) always-evt)))
(test (void) display "hello" /dev/null-out)
(set! should-be-breakable? #f)
(test 5 write-bytes-avail #"hello" /dev/null-out)
(set! should-be-breakable? #t)
(test #t write-special 'hello /dev/null-out)
(test 5 sync (write-bytes-avail-evt #"hello" /dev/null-out))
(set! should-be-breakable? #f)
(test 5 write-bytes-avail/enable-break #"hello" /dev/null-out)
(test #t write-special-avail* 'hello /dev/null-out)
(parameterize-break #f
  (set! should-be-breakable? #f)
  (test 5 write-bytes-avail/enable-break #"hello" /dev/null-out)
  (test #t write-special-avail* 'hello /dev/null-out)
  (test 5 write-bytes-avail #"hello" /dev/null-out))

(for ([pre? (in-list '(#f #t))])
  (let ()
    (define exe (find-exe))
    (define-values (sp stdout-in stdin-out stderr-in)
      (subprocess #f #f #f exe "-q" "-n"))
    (subprocess-wait sp)
    (when pre?
      ;; write some buffered bytes
      (write-bytes #"ok" stdin-out))
    ;; make sure `write-bytes-avail-evt` doesn't try to buffer
    (err/rt-test/once (sync (write-bytes-avail-evt #"hello" stdin-out))
                      exn:fail:filesystem?)))

;; `write-bytes-avail-evt` on a core pipe or fd port that cannot accept
;; bytes yet: not ready while full, then writes once room appears
(let-values ([(i o) (make-pipe 1)])
  (write-byte 65 o)
  (test #f sync/timeout 0.1 (write-bytes-avail-evt #"x" o))
  (thread (lambda () (sleep 0.1) (read-byte i)))
  (test 1 sync (write-bytes-avail-evt #"xy" o))
  (test #"x" read-bytes 1 i))
(let ()
  (define-values (sp stdout-in stdin-out stderr-in)
    (subprocess #f #f #f (find-exe) "-e" "(sync never-evt)"))
  (file-stream-buffer-mode stdin-out 'none)
  (define chunk (make-bytes 4096 65))
  (let loop ([zeros 0])
    (define n (or (write-bytes-avail* chunk stdin-out) 0))
    (cond
      [(positive? n) (loop 0)]
      [(< zeros 3) (sleep 0.05) (loop (add1 zeros))]))
  (test #f sync/timeout 0.1 (write-bytes-avail-evt #"x" stdin-out))
  (subprocess-kill sp #t)
  (close-output-port stdin-out)
  (close-input-port stdout-in)
  (close-input-port stderr-in))

;; A part that accumulates bytes as characters in a list,
;;  but not in a thread-safe way:
(define accum-list null)
(define accumulator/not-thread-safe
  (make-output-port 
   'accum/not-thread-safe
   always-evt
   (lambda (s start end non-block? breakable?)
     (set! accum-list
           (append accum-list
                   (map integer->char
                        (bytes->list (subbytes s start end)))))
     (- end start))
   void))
(display "hello" accumulator/not-thread-safe)
(test '(#\h #\e #\l #\l #\o) values accum-list)

;; Same as before, but with simple thread-safety:
(define accum-list null)
(define accumulator 
  (let* ([lock (make-semaphore 1)]
	 [lock-peek-evt (semaphore-peek-evt lock)])
    (make-output-port
     'accum
     lock-peek-evt
     (lambda (s start end non-block? breakable?)
       (let loop ()
	 (if (semaphore-try-wait? lock)
	     (begin
	       (set! accum-list
		     (append accum-list
			     (map integer->char
				  (bytes->list (subbytes s start end)))))
	       (semaphore-post lock)
	       (- end start))
	     ;; Cheap strategy: block until the list is unlocked,
	     ;;   then try again
	     (wrap-evt
	      lock-peek
	      (lambda (x) (loop))))))
     void)))
(display "hello" accumulator)
(test '(#\h #\e #\l #\l #\o) values accum-list)

;; A port that transforms data before sending it on
;;  to another port. Atomic writes exploit the
;;  underlying port's ability for atomic writes.
(define (make-latin-1-capitalize port)
  (define (byte-upcase s start end)
    (list->bytes
     (map (lambda (b) (char->integer
		       (char-upcase
			(integer->char b))))
	  (bytes->list (subbytes s start end)))))
  (make-output-port
   'byte-upcase
   ;; This port is ready when the original is ready:
   port
   ;; Writing procedure:
   (lambda (s start end non-block? breakable?)
     (let ([s (byte-upcase s start end)])
       (if non-block?
           (write-bytes-avail* s port)
           (begin
             (display s port)
             (bytes-length s)))))
   ;; Close procedure --- close original port:
   (lambda () (close-output-port port))
   #f
   ;; Write event:
   (and (port-writes-atomic? port)
	(lambda (s start end)
	  (write-bytes-avail-evt (byte-upcase s start end) port)))))
(define orig-port (open-output-string))
(define cap-port (make-latin-1-capitalize orig-port))
(display "Hello" cap-port)
(test "HELLO" get-output-string orig-port)
(test 3 sync (write-bytes-avail-evt #"Bye" cap-port))
(test "HELLOBYE" get-output-string orig-port)

;; Make sure output ports get immutable byte strings
(let ()
  (define i? #f)
  (define p (make-output-port
             'test
             always-evt
             (lambda (bstr start end buffer? enable-break?)
               (set! i? (immutable? bstr))
               (- end start))
             void
             (lambda (v buffer? enable-break?)
               1)
             (lambda (bstr start end)
               (set! i? (immutable? bstr))
               (wrap-evt always-evt (lambda (v) (- end start))))
             (lambda (v)
               (wrap-evt always-evt (lambda (v) 1)))))
  (test 5 write-bytes (bytes-copy #"hello") p)
  (test #t values i?)
  (set! i? #f)
  (test 5 write-bytes #"hello" p)
  (test #t values i?)
  (set! i? #f)
  (test #t evt? (write-bytes-avail-evt #"hello" p))
  (test #t values i?)
  (set! i? #f)
  (test #t evt? (write-bytes-avail-evt (bytes-copy #"hello") p))
  (test #t values i?))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Peeking in a limited pipe extends the limit:

(let-values ([(in out) (make-pipe 3)])
  (test 3 write-bytes-avail #"12345" out)
  (test #f sync/timeout 0 out)
  (test #\1 peek-char in)
  (test out sync/timeout 0 out)
  (test 1 write-bytes-avail #"12345" out)
  (test #f sync/timeout 0 out)
  (test #\1 peek-char in)
  (test 0 write-bytes-avail* #"12345" out)
  (test #\2 peek-char in 1)
  (test 1 write-bytes-avail* #"12345" out)
  (let ([s (make-bytes 6 (char->integer #\-))])
    (test 5 read-bytes-avail! s in)
    (test #"12311-" values s))
  (test 3 values
        (let loop ([n 0])
          (define v (write-bytes-avail* #"1234" out))
          (if (zero? v)
              n
              (loop (+ n v))))))

;; Further test of peeking in a limited pipe (shouldn't get stuck):
(for ([thread (in-list thread-procs)])
  (let-values ([(i o) (make-pipe 50)]
               [(s) (make-semaphore)])
    (define t
      (thread (lambda ()
                (peek-bytes 100 0 i)
                (semaphore-wait s)
                (peek-bytes 200 0 i))))
    (display (make-bytes 100 65) o)
    (sync (system-idle-evt))
    (semaphore-post s)
    (display (make-bytes 100 66) o)
    (sync t)
    (test 'not-stuck values 'not-stuck)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Provide a location proc:

(let ([mk
       (lambda (adjust-locs)
	 (let ([p (open-input-string "Hello\n\n world")])
	   (test #f port-counts-lines? p)
	   (port-count-lines! p)
	   (test #t port-counts-lines? p)
	   (let ([p2 (make-input-port 'with-loc
				      (lambda (s) (read-bytes-avail! s p))
				      (lambda (s skip progress-evt)
					(peek-bytes-avail! s skip progress-evt p))
				      void
				      (lambda () (prot-progress-evt p))
				      (lambda (k progress-evt done-evt)
					(port-commit-peeked k progress-evt done-evt p))
				      (lambda ()
					(let-values ([(line col pos) (port-next-location p)])
					  (adjust-locs line col pos))))])
	     (port-count-lines! p2)
	     p2)))])
  (let ([plain (let ([p (open-input-string "Hello\n\n world 1\n2")])
		 (port-count-lines! p)
		 p)]
	[double (mk (lambda (l c p)
		      (values (* 2 l) (* 2 c) (* 2 p))))]
	[none (mk (lambda (l c p) (values #f #f #f)))]
	[bad (mk (lambda (l c p) #f))])
    (test-values '(1 0 1) (lambda () (port-next-location plain)))
    (test-values '(2 0 2) (lambda () (port-next-location double)))
    (test-values '(#f #f #f) (lambda () (port-next-location none)))
    (err/rt-test (port-next-location bad) exn:fail:contract:arity?)
    
    (test 'Hello read plain)
    (test 'Hello read double)
    (test 'Hello read none)
    (err/rt-test (read bad) exn:fail:contract:arity?)

    (test-values '(1 5 6) (lambda () (port-next-location plain)))
    (test-values '(2 10 12) (lambda () (port-next-location double)))
    (test-values '(#f #f #f) (lambda () (port-next-location none)))
    (err/rt-test (port-next-location bad))

    ;; `set-port-next-location!' should have no effect on custom ports:
    (set-port-next-location! double 1 1 1)
    (test-values '(2 10 12) (lambda () (port-next-location double)))
    (set-port-next-location! none 1 1 1)
    (test-values '(#f #f #f) (lambda () (port-next-location none)))
    (set-port-next-location! bad 1 1 1)
    (err/rt-test (port-next-location bad))

    (let ([stx (read-syntax #f plain)])
      (test 3 syntax-line stx)
      (test 1 syntax-column stx)
      (test 9 syntax-position stx))
    (let ([stx (read-syntax #f double)])
      (test 6 syntax-line stx)
      ;; The next two should be 2 and 18, but the reader
      ;;  actually reads the character first, the subtracts
      ;;  1 from the column and position.
      (test 3 syntax-column stx)
      (test 19 syntax-position stx))
    (let ([stx (read-syntax #f none)])
      (test #f syntax-line stx)
      (test #f syntax-column stx)
      (test #f syntax-position stx))
    (err/rt-test (read-syntax #f bad) exn:fail:contract:arity?)
    
    (test-values '(3 6 14) (lambda () (port-next-location plain)))
    (test-values '(6 12 28) (lambda () (port-next-location double)))
    (test-values '(#f #f #f) (lambda () (port-next-location none)))

    ;; Check `set-port-next-location!':
    (set-port-next-location! plain 100 13 1023)
    (test-values '(100 13 1023) (lambda () (port-next-location plain)))
    (let ([stx (read-syntax #f plain)])
      (test 100 syntax-line stx)
      (test 14 syntax-column stx)
      (test 1024 syntax-position stx))
    (let ([stx (read-syntax #f plain)])
      (test 101 syntax-line stx)
      (test 0 syntax-column stx)
      (test 1026 syntax-position stx))))

;; Test provided by @wcs4217
(let ([p (open-input-bytes #"\rx\ny")])
  (port-count-lines! p)
  (test-values '(1 0 1) (lambda () (port-next-location p)))
  (test #\return read-char p)
  (test-values '(2 0 2) (lambda () (port-next-location p)))
  (test #\x read-char p)
  (test-values '(2 1 3) (lambda () (port-next-location p)))
  (test #\newline read-char p)
  (test-values '(3 0 4) (lambda () (port-next-location p)))
  (test #\y read-char p)
  (test-values '(3 1 5) (lambda () (port-next-location p)))
  (test eof read-char p)
  (test-values '(3 1 5) (lambda () (port-next-location p))))

(let ([p (open-input-bytes #"\rx\ny")])
  (port-count-lines! p)
  (test-values '(1 0 1) (lambda () (port-next-location p)))
  (test #"\rx" read-bytes 2 p)
  (test-values '(2 1 3) (lambda () (port-next-location p)))
  (test #\newline read-char p)
  (test-values '(3 0 4) (lambda () (port-next-location p)))
  (test #\y read-char p)
  (test-values '(3 1 5) (lambda () (port-next-location p)))
  (test eof read-char p)
  (test-values '(3 1 5) (lambda () (port-next-location p))))

;; more port location tessting
(let ()
  (define-values (i o) (make-pipe))
  (port-count-lines! i)
  (port-count-lines! o)
  (define (next-location p)
    (define-values (line col pos) (port-next-location p))
    (list line col pos))
  (test '(1 0 1) next-location i)
  (test '(1 0 1) next-location o)

  (write-bytes #"a" o)
  (test '(1 1 2) next-location o)
  (write-bytes #"\n b" o)
  (test '(2 2 5) next-location o)

  (test #"a" read-bytes 1 i)
  (test '(1 1 2) next-location i)
  (test #"\n" read-bytes 1 i)
  (test '(2 0 3) next-location i)
  (test #" b" read-bytes 2 i)
  (test '(2 2 5) next-location i)

  (write-bytes #"x\r" o)
  (test '(3 0 7) next-location o)
  (write-bytes #"\n" o)
  (test '(3 0 7) next-location o)
  (write-bytes #"!" o)
  (test '(3 1 8) next-location o)

  (test #"x\r" read-bytes 2 i)
  (test '(3 0 7) next-location i)
  (test #"\n!" read-bytes 2 i)
  (test '(3 1 8) next-location i)

  (write-string "e\u300" o)
  (test '(3 3 10) next-location o)
  (test #"e" read-bytes 1 i)
  (test '(3 2 9) next-location i)
  (test #"\314" read-bytes 1 i)
  (test '(3 3 10) next-location i) ; tentatively incremented mid-UTF-8
  (test #"\200" read-bytes 1 i)
  (test '(3 3 10) next-location i)  ; UTF-8 concluded

  (write-string "!" o)
  (test '(3 4 11) next-location o)
  (test #"!" read-bytes 1 i)
  (test '(3 4 11) next-location i)

  (write-string "\r" o)
  (test '(4 0 12) next-location o)
  (test #"\r" read-bytes 1 i)
  (test '(4 0 12) next-location i)

  (write-string "\n" o)
  (test '(4 0 12) next-location o)
  (test #"\n" read-bytes 1 i)
  (test '(4 0 12) next-location i)

  (write-string "." o)
  (test '(4 1 13) next-location o)
  (test #"." read-bytes 1 i)
  (test '(4 1 13) next-location i)

  (write-string "app\u03BBe" o)
  (test '(4 6 18) next-location o)
  (test "app\u03BBe" read-string 5 i)
  (test '(4 6 18) next-location i)

  (void))

(let ()
  (define i (open-input-string "\u0019\u0000\u000E"))
  (port-count-lines! i)
  (define (next-location p)
    (define-values (line col pos) (port-next-location p))
    (list line col pos))

  (test '(1 0 1) next-location i)
  (test "\u0019\u0000\u000E" read-string 3 i)
  (test '(1 3 4) next-location i))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;  Check that if the initial commit thread is killed, then
;;  another commit thread is broken, that the second doesn't
;;  assume that the initial commit thread is still there:

(for ([thread (in-list thread-procs)])
  (define-values (r w) (make-pipe))
  (define ch (make-channel))
  (display "hi" w)
  (peek-byte r)
  (let ([t (thread (lambda ()
		     (port-commit-peeked 1 (port-progress-evt r) ch r)))])
    (sync (system-idle-evt))
    (let ([t2
	   (thread (lambda ()
		     (port-commit-peeked 1 (port-progress-evt r) ch r)))])
      (sync (system-idle-evt))
      (test #t thread-running? t)
      (test #t thread-running? t2)
      (thread-suspend t2)
      (break-thread t2)
      (kill-thread t)
      (thread-resume t2)
      (sleep)))
  (test (char->integer #\h) peek-byte r))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Make sure that a thread blocked in a commit can give up a port
;; so that another thread can make progress

(for ([thread (in-list thread-procs)])
  (define-values (in out) (make-pipe))
  (write-bytes #"abc" out)
  (define a (thread (lambda ()
                      (peek-byte in)
                      (port-commit-peeked 1 (port-progress-evt in) (make-semaphore) in))))
  (sync (system-idle-evt))
  (define ch (make-channel))
  (thread (lambda () (channel-put ch (peek-byte in))))
  (test (char->integer #\a) sync ch)
  (test (char->integer #\a) read-byte in)
  (thread-wait a))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;;  Check that breaks are enabled properly:

(let ([try
       (lambda (read-char)
	 (let ([p (make-input-port
		   'test
		   (lambda (bstr) never-evt)
		   (lambda (bstr skip-count progress-evt) never-evt)
		   void)])
	   (let ([t (thread (lambda () (with-handlers ([exn:break? void])
					 (read-char p))))])
	     (sync (system-idle-evt))
	     (break-thread t)
	     (sync (system-idle-evt))
	     (test #f thread-running? t))))])
  (try sync)
  (try sync/enable-break)
  (parameterize-break #f (try sync/enable-break))
  (try read-char)
  (try peek-char)
  (try (lambda (x) (read-bytes-avail! (make-bytes 10) x)))
  (try (lambda (x) (read-bytes-avail!/enable-break (make-bytes 10) x)))
  (parameterize-break 
   #f 
   (try (lambda (x) (read-bytes-avail!/enable-break (make-bytes 10) x)))))

;; Check nonblock? and break? interaction (again):
(let ()
  (define status '())
  (define p (make-output-port
             'p
             always-evt
             (lambda (bstr start end nonblock? break?)
               (set! status (list nonblock? break? (break-enabled)))
               (- end start))
             void
             (lambda (v nonblock? break?)
               (set! status (list 'special nonblock? break? (break-enabled)))
               #t)))
  (write-bytes #"hi" p)
  (test '(#f #t #f) values status)
  (parameterize-break
   #f
   (write-bytes #"hi" p))
  (test '(#f #f #f) values status)
  (write-bytes-avail #"hi" p)
  (test '(#t #f #f) values status)
  (write-bytes-avail* #"hi" p)
  (test '(#t #f #f) values status)
  (write-special 'any p)
  (test '(special #f #t #f) values status)
  (write-special-avail* 'any p)
  (test '(special #t #f #f) values status))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check port shortcuts for `make-input-port' and `make-output-port'

(for ([thread (in-list thread-procs)])
  (let-values ([(i o) (make-pipe 5)])
    (define i2 (make-input-port
                (object-name i)
                i
                i
                void))
    (define o2 (make-output-port
                (object-name o)
                o
                o
                void))
    (test #f sync/timeout 0 i2)
    (test o2 sync/timeout 0 o2)
    (write-bytes #"01234" o2)
    (test #f sync/timeout 0 o2)
    (test i2 sync/timeout 0 i2)
    (test #"01234" read-bytes 5 i2)
    (test 0 read-bytes-avail!* (make-bytes 3) i2)
    (thread (lambda () 
              (sync (system-idle-evt))
              (write-bytes #"5" o2)))
    (test #\5 read-char i2)
    (let ([s (make-bytes 6)])
      (thread (lambda () 
                (sync (system-idle-evt))
                (test 5 write-bytes-avail #"6789ab" o2)))
      (test 5 read-bytes-avail! s i2)
      (test #"6789a\0" values s))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check that an uncooperative output port doesn't keep breaks
;; disabled too long:

(for ([thread (in-list thread-procs)])
  (test 'ok
        'stuck-port
        (let ([p (make-output-port 'stumper
                                   always-evt
                                   (lambda args
                                     never-evt)
                                   void)]
              [t (current-thread)])
          (thread (lambda () 
                    (sync (system-idle-evt))
                    (break-thread t)))
          (with-handlers ([exn:break? (lambda (exn) 'ok)])
            (write-byte 0 p)))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Test port-commit-peeked and position counting

(let ([check
       (lambda (in [d 0] [first-three-bytes #"123"] [char-len 3])
         (test d file-position in)
         (test d file-position* in)
         (let-values ([(l c p) (port-next-location in)])
           (test p add1 d)
           (test first-three-bytes peek-bytes 3 0 in)
           (test d file-position in)
           (let-values ([(l2 c2 p2) (port-next-location in)])
             (test (list l c p) list l2 c2 p2))
           (port-commit-peeked 3 (port-progress-evt in) always-evt in)
           (test (+ d 3) file-position in)
           (let-values ([(l2 c2 p2) (port-next-location in)])
             (test (list l (and c (+ c char-len)) (+ p (if c char-len 3))) 
                   list l2 c2 p2))
           (test #\4 read-char in)))])
  (define (check-all count-lines!)
    (let ()
      (define s (open-input-string "12345"))
      (count-lines! s)
      (check s))
    (let ()
      (define s (open-input-string "012345"))
      (count-lines! s)
      (read-byte s)
      (check s 1))
    (let ()
      (define s (open-input-string "1\u03BB45"))
      (count-lines! s)
      (check s 0 (string->bytes/utf-8 "1\u3BB") 2))
    (let ()
      (define-values (in out) (make-pipe))
      (display "12345" out)
      (count-lines! in)
      (check in))
    (let ()
      (call-in-temporary-directory
       (lambda ()
         (with-output-to-file "tmp8" 
           #:exists 'truncate/replace
           (lambda () (display "12345")))
         (define in (open-input-file "tmp8"))
         (count-lines! in)
         (check in)
         (close-input-port in)
         (delete-file "tmp8")))))
  (check-all void)
  (check-all port-count-lines!))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; attempting to read from or write to a closed byte-string port

(let ()
  (define (check proc)
    (define p (open-input-bytes #"x"))
    (close-input-port p)
    (err/rt-test (proc p) exn:fail? #rx"closed")
    (err/rt-test (proc p)  (lambda (e) (not (exn:fail:contract? e)))))
  (check read-byte)
  (check peek-byte)
  (check (lambda (p) (peek-byte p 10)))
  (check (lambda (p) (read-bytes 10 p)))
  (check read-char)
  (check read-char-or-special)
  (check peek-char)
  (check (lambda (p) (read-string 10 p)))
  (check read)
  (check (lambda (p) (read-syntax (object-name p) p))))

(let ()
  (define (check proc)
    (define p (open-output-bytes))
    (close-output-port p)
    (err/rt-test (proc p) exn:fail? #rx"closed")
    (err/rt-test (proc p) (lambda (e) (not (exn:fail:contract? e)))))
  (check (lambda (p) (write-byte 10 p)))
  (check (lambda (p) (write-bytes #"hello" p)))
  (check (lambda (p) (write-char #\x p)))
  (check (lambda (p) (write-string "hello" p)))
  (check flush-output))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; port-closed events

(for ([thread (in-list thread-procs)])
  (define-values (i o) (make-pipe))
  (define ic (port-closed-evt i))
  (define oc (port-closed-evt o))
  (test #f sync/timeout 0 ic oc)
  (define t (thread (lambda () (sync ic))))
  (sync (system-idle-evt))
  (test #f sync/timeout 0 ic oc t)
  (close-input-port i)
  (test t sync t)
  (test ic sync/timeout 0 ic oc)
  (test #f sync/timeout 0 oc)
  (define t2 (thread (lambda () (sync oc))))
  (sync (system-idle-evt))
  (test #f sync/timeout 0 oc t2)
  (close-output-port o)
  (test t2 sync t2)
  (test oc sync/timeout 0 oc))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; eof should not advance port position

(let ()
  (define (check read-byte)
    (define-values (i o) (make-pipe))
    (test 0 file-position i)
    (write-byte 10 o)
    (close-output-port o)
    (test 0 file-position i)
    (test 10 read-byte i)
    (test 1 file-position i)
    (test eof read-byte i)
    (test 1 file-position i))
  (check read-byte)
  (check (lambda (i) 
           (define c (read-char i))
           (if (char? c)
               (char->integer c)
               c))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let* ([p (open-input-bytes #"123")]
       [p2 (make-input-port
            (object-name p)
            p
            p
            void
            #f #f #f void
            #f)])
  (test #f file-position* p2)
  (test #\1 read-char p2)
  (test #f file-position* p2)
  (err/rt-test (file-position p2) exn:fail:filesystem?))

(let ([i (open-input-bytes #"")])
  (test i sync/timeout 0 i)
  (test i sync/timeout #f i)
  (test #t byte-ready? i)
  (test #t char-ready? i))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Text mode, file positions, and buffers

(let ()
  (define path (make-temporary-file "test~a.txt"))

  (define ofile (open-output-file path #:mode 'text #:exists 'replace))
  (fprintf ofile "abc\ndef\nghi\n")
  (test 'block file-stream-buffer-mode ofile)
  (test (void) file-stream-buffer-mode ofile 'line)
  (test 'line file-stream-buffer-mode ofile)
  (close-output-port ofile)

  (test (if (eq? 'windows (system-type))
            #"abc\r\ndef\r\nghi\r\n"
            #"abc\ndef\nghi\n")
        call-with-input-file path (lambda (i) (read-bytes 100 i)))

  (for ([i '(none block)])
    (define ifile (open-input-file path #:mode 'text))
    (file-stream-buffer-mode ifile)
    (test "abc" read-line ifile)
    (define pos (file-position ifile))
    (test "def" read-line ifile)
    (file-position ifile pos)
    (test "def" read-line ifile)
    (close-input-port ifile))

  (let* ([bs (call-with-input-file path
	       #:mode 'text 
	       (lambda (p) (read-bytes (file-size path) p)))])
    ;; Check text-mode conversion at every boundary:
    (for ([i (in-range (add1 (bytes-length bs)))])
	 (define p (open-input-file path #:mode 'text))
	 (file-stream-buffer-mode p 'none)
	 (define a (read-bytes i p))
	 (define b (read-bytes (- (bytes-length bs) i) p))
	 (test #t eof-object? (read-byte p))
	 (close-input-port p)
	 (test bs bytes-append a b)))

  (delete-file path))

;; Check `file-position`, OS-level pipes, and peek
(when (and (memq (system-type) '(unix macosx))
           (file-exists? "/bin/cat"))
  (define-values (sp stdout-in stdin-out stderr-in) (subprocess #f #f #f "/bin/cat"))
  (write-bytes #"abcd\n" stdin-out)
  (close-output-port stdin-out)
  (test 0 file-position stdout-in)
  (test #"abc" peek-bytes 3 0 stdout-in)
  (test 0 file-position stdout-in)
  (test #\a read-char stdout-in)
  (test 1 file-position stdout-in)
  (close-input-port stdout-in)
  (close-input-port stderr-in)
  (subprocess-wait sp))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; `write-bytes*` (CS only): a few large slices to a file-stream port
;; take the vectored path

(let ([write-bytes* (namespace-variable-value 'write-bytes* #t (lambda () #f))])
  (when write-bytes*
    (define path (make-temporary-file "wbstar~a"))
    (define (file-bytes) (call-with-input-file path (lambda (i) (read-bytes (* 4 1024 1024) i))))
    ;; contents, position, and line counting
    (let ([segs (list (make-bytes 65536 49) (make-bytes 65536 50) #"x\ny")])
      (call-with-output-file path #:exists 'truncate
        (lambda (o)
          (port-count-lines! o)
          (test 131075 write-bytes* segs o)
          (test 131075 file-position o)
          (test '(2 1 131076) call-with-values (lambda () (port-next-location o)) list)))
      (test (apply bytes-append segs) file-bytes))
    ;; already closed: same error as other writes, nothing written
    (let ([o (open-output-file path #:exists 'truncate)])
      (close-output-port o)
      (err/rt-test (write-bytes* (list (make-bytes 65536 65) (make-bytes 65536 66)) o)
                   exn:fail?
                   #rx"output port is closed")
      (test 0 file-size path))
    ;; closed while the writer waits for the pipe to drain
    (when (and (memq (system-type) '(unix macosx))
               (file-exists? "/bin/sleep"))
      (define-values (sp stdout-in stdin-out stderr-in) (subprocess #f #f #f "/bin/sleep" "10"))
      ;; more than a pipe can hold; the capacity depends on the page size
      (define chunk (make-bytes (* 4 1024 1024) 0))
      (define result 'none)
      (define t (thread (lambda ()
                          (set! result
                                (with-handlers ([exn:fail? exn-message])
                                  (write-bytes* (list chunk chunk chunk chunk) stdin-out))))))
      (sleep 0.3)
      (close-output-port stdin-out)
      (test t sync/timeout 10 t)
      (test #t (lambda (r) (and (string? r) (regexp-match? #rx"output port is closed" r))) result)
      (subprocess-kill sp #t)
      (subprocess-wait sp)
      (close-input-port stdout-in)
      (close-input-port stderr-in))
    ;; an error is reported with its own errno while a parallel thread
    ;; gets other rktio errors (the vectored write does not run in
    ;; rktio mode)
    (when (and (memq (system-type) '(unix macosx))
               (file-exists? "/usr/bin/true")
               ((processor-count) . > . 1))
      (define-values (sp stdout-in stdin-out stderr-in) (subprocess #f #f #f "/usr/bin/true"))
      (sync sp)
      (define segs (list (make-bytes 65536 1) (make-bytes 65536 2)))
      (define other '())
      (define t1 (thread #:pool 'own
                         (lambda ()
                           (for ([k (in-range 5000)])
                             (with-handlers ([exn:fail?
                                              (lambda (x)
                                                (unless (regexp-match? #rx"errno=32" (exn-message x))
                                                  (set! other (cons (exn-message x) other))))])
                               (write-bytes* segs stdin-out))))))
      (define t2 (thread #:pool 'own
                         (lambda ()
                           (for ([k (in-range 20000)])
                             (with-handlers ([exn:fail? void])
                               (open-input-file "/nonexistent/write-bytes-star"))))))
      (thread-wait t1)
      (thread-wait t2)
      (test '() 'write-bytes*-errno other)
      (with-handlers ([exn:fail? void]) (close-output-port stdin-out))
      (close-input-port stdout-in)
      (close-input-port stderr-in))
    ;; parallel writers to one port: the bytes written add up to the
    ;; bytes requested, for the vectored path and the plain one, while
    ;; waiting writers poll the fd from other OS threads
    (when (and (memq (system-type) '(unix macosx))
               (file-exists? "/bin/cat")
               ((processor-count) . > . 1))
      (define (try write!)
        (define-values (sp stdout-in stdin-out stderr-in) (subprocess #f #f #f "/bin/cat"))
        (define n 1000)
        (define per (+ 65536 65536 1000))
        (define got 0)
        (define reader (thread #:pool 'own
                               (lambda ()
                                 (define buf (make-bytes 65536))
                                 (let loop ()
                                   (define r (read-bytes-avail! buf stdout-in))
                                   (unless (eof-object? r)
                                     (set! got (+ got r))
                                     (loop))))))
        (define writers (for/list ([w (in-range 3)])
                          (thread #:pool 'own
                                  (lambda ()
                                    (for ([k (in-range n)])
                                      (write! stdin-out))))))
        (for-each thread-wait writers)
        (close-output-port stdin-out)
        (thread-wait reader)
        (subprocess-wait sp)
        (close-input-port stdout-in)
        (close-input-port stderr-in)
        (- got (* 3 n per)))
      (define segs (list (make-bytes 65536 1) (make-bytes 65536 2) (make-bytes 1000 3)))
      (test 0 'write-bytes*-total (try (lambda (o) (write-bytes* segs o))))
      (define one (apply bytes-append segs))
      (test 0 'write-bytes-total (try (lambda (o) (write-bytes one o)))))
    (delete-file path)))


;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check reader error-message formatting for a struct port

(let ()
  (define-struct wrapper (other port)
    #:property prop:input-port 1)
  (err/rt-test
   (read (wrapper #f
                  (make-input-port "wrapped"
                                   (lambda (bstr)
                                     (bytes-set! bstr 0 (char->integer #\)))
                                     1)
                                   (lambda (bstr d evt)
                                     (bytes-set! bstr 0 (char->integer #\)))
                                     1)
                                   void)))
   exn:fail:read?))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check whether `read` counts correctly
;; (because `read` may cheat internally with a private "unget")

(let ()
  (define p 
    (let ([in (open-input-string "(…)abcdef")])
      (make-input-port
       "unicode"
       (lambda (s)
         (read-bytes-avail!* s in))
       (lambda (s skip default)
         (peek-bytes-avail!* s skip #f in))
       void
       #f
       #f
       #f
       void
       1)))

  (test 0 file-position p)
  (void (read p))
  (test 5 file-position p)
  (test  "abcde" read-string 5 p))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Check that lines, columns, and positions stay at #f when set to #f

(let ()
  (define (check-srcloc line col pos)
    (define stx-port (open-input-string "A\n B"))
    (port-count-lines! stx-port)
    (set-port-next-location! stx-port line col pos)
    (define a (read-syntax #f stx-port))
    (define b (read-syntax #f stx-port))
    (test line syntax-line a)
    (test col syntax-column a)
    (test pos syntax-position a)
    (test (and line (add1 line)) syntax-line b)
    (test (and col 1) syntax-column b)
    (test (and pos (+ 3 pos)) syntax-position b))
  (check-srcloc #f #f #f)
  (check-srcloc #f #f 29)
  (check-srcloc 1 #f 29)
  (check-srcloc #f 3 29)
  (check-srcloc #f 3 #f)
  (check-srcloc 1 3 29))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Regression test for interaction of `read-line`, "\r\n", and
;; input buffering

(let ()
  (define f1 (make-temporary-file "line-feed1~a.txt"))
  (define f2 (make-temporary-file "line-feed2~a.txt"))

  (define p1 (open-output-file f1 #:exists 'truncate))
  (define p2 (open-output-file f2 #:exists 'truncate))

  (define (write-prefix p)
    (for ([i 1364])
      (write-bytes #"x\r\n" p)))

  (write-prefix p1)
  (write-prefix p2)
  (write-bytes #"\r\ny\r\ny\r\n" p1)
  (write-bytes #"y\r\ny\r\ny\r\n" p2)

  (close-output-port p1)
  (close-output-port p2)

  (define (count f)
    (call-with-input-file f
                          (lambda (in)
                            (let loop ()
                              (define v (read-line in 'any))
                              (if (eof-object? v)
                                  0
                                  (add1 (loop)))))))

  (test 1367 count f1)
  (test 1367 count f2)

  (delete-file f1)
  (delete-file f2))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Regression test for peek-string! issue #4156.

(let ()
  (define in (open-input-string "hello"))
  (define str (make-string 10))
  (test 5 peek-string! str 0 in)
  (test "hello" substring str 0 5))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(parameterize ([current-input-port (open-input-nowhere)])
  (test eof read)
  (test eof read-char)
  (test eof read-byte)
  (test eof read-line)
  (test eof read-char-or-special))

(test 'nowhere object-name (open-input-nowhere))
(test 'apple   object-name (open-input-nowhere 'apple))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(for ([poll-proc (in-list (list
                           (lambda (i)
                             (byte-ready? i))
                           (lambda (i)
                             (peek-bytes-avail!* (make-bytes 1) 0 #f i))))])
  (define peeked? #f)
  (define polled? #f)
  (define i
    (make-input-port
     'test
     (lambda (bstr)
       never-evt)
     (lambda (bstr skip evt)
       (set! peeked? #t)
       (poll-guard-evt
        (lambda (poll?)
          (when poll?
            (set! polled? #t))
          (wrap-evt always-evt (lambda (v) 0)))))
     void))
  ;; should trigger a poll on an evt:
  (poll-proc i)
  (test #t values peeked?)
  (test #t values polled?))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Concurrent peeks and progress evts on a TCP port, where
;; (in BC) a peek is implemented by reading and saving bytes

(require "net-available.rkt")
(when (tcp-localhost-available?)
  (define (call-with-tcp-input proc)
    (define l (tcp-listen 0 5 #t))
    (define-values (la lp pa pp) (tcp-addresses l #t))
    (define-values (ci co) (tcp-connect "localhost" lp))
    (define-values (i o) (tcp-accept l))
    (proc i co)
    (close-input-port ci)
    (close-output-port co)
    (close-input-port i)
    (close-output-port o)
    (tcp-close l))

  ;; send, and then give the bytes time to arrive and be noticed
  (define (send bstr co)
    (write-bytes bstr co)
    (flush-output co)
    (sleep 0.05)
    (sync (system-idle-evt)))

  ;; two threads peek the same bytes while they arrive in pieces
  (call-with-tcp-input
   (lambda (i co)
     (define (peeker)
       (define buf (make-bytes 2))
       (define t (thread
                  (lambda ()
                    (let loop ([pos 0])
                      (when (< pos 2)
                        (loop (+ pos (peek-bytes-avail! buf pos #f i pos))))))))
       (lambda () (and (sync t) buf)))
     (define a (peeker))
     (define b (peeker))
     (sync (system-idle-evt))
     (send #"a" co)
     (send #"XY" co)
     (test #"aX" a)
     (test #"aX" b)
     (test #"aXY" read-bytes 3 i)))

  ;; same, but each thread's peek spans multiple arrivals
  (call-with-tcp-input
   (lambda (i co)
     (define (peeker)
       (define got #f)
       (define t (thread (lambda () (set! got (peek-bytes 3 0 i)))))
       (lambda () (and (sync t) got)))
     (define a (peeker))
     (define b (peeker))
     (sync (system-idle-evt))
     (for ([c (in-bytes #"abcde")])
       (send (bytes c) co))
     (test #"abc" a)
     (test #"abc" b)
     (test #"abcde" read-bytes 5 i)))

  ;; a peek with a progress evt must not deliver bytes that follow
  ;; the progress; thread `T` peeks with a progress evt, `V` peeks
  ;; without one, and `C` consumes bytes, and the order of thread
  ;; creation can affect which one sees newly arrived bytes first
  (for ([order (in-list '((T V C) (T C V) (V T C) (V C T) (C T V) (C V T)))])
    (call-with-tcp-input
     (lambda (i co)
       (define progress-evt (port-progress-evt i))
       (define buf (make-bytes 4))
       (define n #f)
       (define ts
         (for/list ([who (in-list order)])
           (thread
            (case who
              [(T) (lambda ()
                     (set! n (peek-bytes-avail! buf 0 progress-evt i)))]
              [(V) (lambda ()
                     (peek-bytes-avail! (make-bytes 6) 0 #f i))]
              [(C) (lambda ()
                     (peek-bytes-avail! (make-bytes 1) 0 #f i)
                     (read-bytes 2 i))]))))
       (sync (system-idle-evt))
       (send #"abcdef" co)
       (for ([t (in-list ts)])
         (test t sync t))
       (test progress-evt sync/timeout 0 progress-evt)
       ;; either progress came first, or the peek got bytes from the start
       (test #t `(peek-vs-progress ,order ,n ,buf)
             (and n (equal? (subbytes buf 0 n) (subbytes #"abcd" 0 n)))))))

  ;; reading previously peeked bytes is progress
  (call-with-tcp-input
   (lambda (i co)
     (send #"abcdef" co)
     (for ([n (in-list '(1 2))])
       (test n bytes-length (peek-bytes n 0 i))
       (let ([progress-evt (port-progress-evt i)])
         (test #f sync/timeout 0 progress-evt)
         (test 1 bytes-length (read-bytes 1 i))
         (test progress-evt sync/timeout 0 progress-evt))
       (let ([progress-evt (port-progress-evt i)])
         (test #f sync/timeout 0 progress-evt)
         (test #t byte? (read-byte i))
         (test progress-evt sync/timeout 0 progress-evt)))))

  ;; a thread that is blocked on a read or peek must notice when a
  ;; non-blocking peek in another thread gets newly arrived bytes
  ;; first, since the socket itself has nothing more to deliver
  (for ([get (in-list (list (lambda (i) (peek-bytes 1 0 i))
                            (lambda (i) (read-bytes 1 i))
                            (lambda (i) (bytes (read-byte i)))
                            (lambda (i) (bytes (peek-byte i)))
                            (lambda (i) (string->bytes/utf-8 (string (read-char i))))))])
    (call-with-tcp-input
     (lambda (i co)
       (define got #f)
       (define t (thread (lambda () (set! got (get i)))))
       (sync (system-idle-evt))
       (write-bytes #"x" co)
       (flush-output co)
       ;; try to get the byte here before `t` is woken up
       (let loop ()
         (unless (or (thread-dead? t)
                     (eqv? 1 (peek-bytes-avail!* (make-bytes 1) 0 #f i)))
           (loop)))
       (test t sync t)
       (test #"x" values got))))

  ;; a peek that is blocked with a progress evt must notice progress
  ;; that is made by reading previously peeked bytes
  (call-with-tcp-input
   (lambda (i co)
     (send #"ab" co)
     (test #"ab" peek-bytes 2 0 i)
     (define progress-evt (port-progress-evt i))
     (define n #f)
     (define t (thread (lambda ()
                         (set! n (peek-bytes-avail! (make-bytes 1) 2 progress-evt i)))))
     (sync (system-idle-evt))
     (test 97 read-byte i)
     (test t sync t)
     (test 0 values n)
     (test progress-evt sync/timeout 0 progress-evt)))

  ;; when multiple threads try to commit, one thread (in BC) can be
  ;; responsible for completing a commit for another thread, and
  ;; breaking or killing the former must not lose the latter's commit
  ;; after its evt is selected; thread `A` is stuck trying to commit
  ;; when thread `C` starts its commit
  (for* ([stop-thread (in-list (list void break-thread kill-thread))]
         [mode (in-list '(channel semaphore))])
    (call-with-tcp-input
     (lambda (i co)
       (send #"0123456789" co)
       (test #"01234567" peek-bytes 8 0 i)
       (define a
         (thread (lambda ()
                   (with-handlers ([exn:break? void])
                     (port-commit-peeked 4 (port-progress-evt i) (make-semaphore) i)))))
       (sync (system-idle-evt))
       (define ch (make-channel))
       (define sema (make-semaphore))
       (define committed? #f)
       (define c
         (thread (lambda ()
                   (set! committed?
                         (port-commit-peeked 4 (port-progress-evt i)
                                             (case mode
                                               [(channel) (channel-put-evt ch 'c)]
                                               [(semaphore) sema])
                                             i)))))
       (sync (system-idle-evt))
       ;; select `C`'s evt, and then stop `A` before it can run again
       (define got
         (case mode
           [(channel) (sync ch)]
           [(semaphore) (semaphore-post sema) 'c]))
       (stop-thread a)
       (test 'c values got)
       (test c sync c)
       (test #t values committed?)
       (test a sync a)
       (test #"4567" peek-bytes 4 0 i)))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Concurrent reads and peeks on an OS-level pipe, where threads
;; may have to wait in a different way than for a TCP port

(when (and (memq (system-type) '(unix macosx))
           (file-exists? "/bin/cat"))
  (define-values (sp stdout-in stdin-out stderr-in) (subprocess #f #f #f "/bin/cat"))
  (define i stdout-in)

  ;; multiple threads blocked on a peek of the same byte
  (let ()
    (define (peeker get)
      (define got #f)
      (define t (thread (lambda () (set! got (get)))))
      (lambda () (and (sync t) got)))
    (define a (peeker (lambda () (peek-bytes 1 0 i))))
    (define b (peeker (lambda () (peek-bytes 1 0 i))))
    (define c (peeker (lambda () (bytes (peek-byte i)))))
    (sync (system-idle-evt))
    (write-bytes #"x" stdin-out)
    (flush-output stdin-out)
    (test #"x" a)
    (test #"x" b)
    (test #"x" c)
    (test #"x" read-bytes 1 i))

  ;; a blocked thread versus a non-blocking peek in another thread
  (for ([get (in-list (list (lambda () (peek-bytes 1 0 i))
                            (lambda () (read-bytes 1 i))
                            (lambda () (bytes (read-byte i)))))])
    (define got #f)
    (define t (thread (lambda () (set! got (get)))))
    (sync (system-idle-evt))
    (write-bytes #"y" stdin-out)
    (flush-output stdin-out)
    (let loop ()
      (unless (or (thread-dead? t)
                  (eqv? 1 (peek-bytes-avail!* (make-bytes 1) 0 #f i)))
        (loop)))
    (test t sync t)
    (test #"y" values got)
    ;; consume the byte if it was only peeked
    (when (eqv? 1 (peek-bytes-avail!* (make-bytes 1) 0 #f i))
      (test #"y" read-bytes 1 i)))

  ;; progress via previously peeked bytes
  (let ()
    (write-bytes #"ab" stdin-out)
    (flush-output stdin-out)
    (test #"ab" peek-bytes 2 0 i)
    (define progress-evt (port-progress-evt i))
    (define n #f)
    (define t (thread (lambda ()
                        (set! n (peek-bytes-avail! (make-bytes 1) 2 progress-evt i)))))
    (sync (system-idle-evt))
    (test 97 read-byte i)
    (test t sync t)
    (test 0 values n))

  (close-output-port stdin-out)
  (test #"b" read-bytes 1 i)
  (test eof read-bytes 1 i)
  (close-input-port stdout-in)
  (close-input-port stderr-in)
  (subprocess-wait sp))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Regression check for commit peeked in a parallel thread
;; in a simple case that takes a shortcut

(for ([thread (in-list thread-procs)])
  (let ([done? #f])
    (define (work)
      (define-values (r w) (make-pipe))
      (write-bytes #"hello" w)
      (peek-bytes 5 0 r)
      (port-commit-peeked 5 (port-progress-evt r) always-evt r)
      (set! done? #t))
    (thread-wait (thread work))
    (test #t values done?)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A stream port whose `close` fails (here because its fd was closed
;; underneath it) is still closed afterward, as after a successful
;; close: later operations report a closed port, buffered input is
;; dropped, and the port's progress evt is ready

(when (and (memq (system-type) '(unix macosx))
           (file-exists? "/bin/cat"))
  (define unsafe-port->file-descriptor
    (dynamic-require 'ffi/unsafe/port 'unsafe-port->file-descriptor))
  (define unsafe-file-descriptor->port
    (dynamic-require 'ffi/unsafe/port 'unsafe-file-descriptor->port))
  ;; Run each check in a thread with a timeout and catch everything,
  ;; so that a broken port reports a wrong result instead of blocking
  ;; this thread
  (define (bounded thunk)
    (define result 'timeout)
    (define t (thread (lambda ()
                        (set! result
                              (with-handlers ([(lambda (e) #t)
                                               (lambda (e) (list 'exn (if (exn? e) (exn-message e) e)))])
                                (call-with-values thunk list))))))
    (sync/timeout 5 t)
    result)
  (define (raised? rx) (lambda (r) (and (pair? r) (eq? 'exn (car r)) (regexp-match? rx (cadr r)))))
  ;; CS reports the failed close; BC closes without an error
  (define failed-close?
    (if (eq? 'chez-scheme (system-type 'vm))
        (raised? #rx"error closing")
        (lambda (r) (equal? r (list (void))))))
  (define-values (sp stdout-in stdin-out stderr-in) (subprocess #f #f #f "/bin/cat"))
  (define (close-underneath p mode)
    (define fd (unsafe-port->file-descriptor p))
    (define other (unsafe-file-descriptor->port fd 'other (list mode)))
    (if (eq? mode 'read)
        (close-input-port other)
        (close-output-port other)))
  ;; leave input in `stdout-in`'s buffer
  (write-bytes #"hello world\n" stdin-out)
  (flush-output stdin-out)
  (test #"h" peek-bytes 1 0 stdout-in)
  ;; output port
  (close-underneath stdin-out 'write)
  (test #t failed-close? (bounded (lambda () (close-output-port stdin-out))))
  (test '(#t) bounded (lambda () (port-closed? stdin-out)))
  (test #t (raised? #rx"output port is closed") (bounded (lambda () (write-bytes #"abc" stdin-out))))
  (test #t (raised? #rx"output port is closed") (bounded (lambda () (flush-output stdin-out))))
  (test (list (void)) bounded (lambda () (close-output-port stdin-out)))
  ;; input port
  (define progress (port-progress-evt stdout-in))
  (close-underneath stdout-in 'read)
  (test #t failed-close? (bounded (lambda () (close-input-port stdout-in))))
  (test '(#t) bounded (lambda () (port-closed? stdout-in)))
  (test #t (raised? #rx"input port is closed") (bounded (lambda () (read-byte stdout-in))))
  (test #t (raised? #rx"input port is closed") (bounded (lambda () (peek-byte stdout-in))))
  (test #t (raised? #rx"input port is closed") (bounded (lambda () (read-bytes 3 stdout-in))))
  (test (list progress) bounded (lambda () (sync/timeout 1 progress)))
  (test (list (void)) bounded (lambda () (close-input-port stdout-in)))
  (subprocess-kill sp #t)
  (subprocess-wait sp)
  (close-input-port stderr-in))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; `sync` on a custom input port calls the port's reading or peeking
;; procedure, which can raise, escape or block: it must not run in the
;; atomic mode that `sync` uses for polling

(let ()
  (local-require (only-in ffi/unsafe/atomic in-atomic-mode? end-atomic))
  ;; the result or exception message of `thunk`, and how many levels of
  ;; atomic mode it left behind
  (define (outcome thunk)
    (define r (with-handlers ([exn:fail? exn-message]) (thunk)))
    (let loop ([levels 0])
      (cond
        [(in-atomic-mode?) (end-atomic) (loop (add1 levels))]
        [else (list r levels)])))
  (define (make-ports proc) ; without and with a peeking procedure
    (list (make-input-port 'read-only (lambda (bstr) (proc bstr)) #f void)
          (make-input-port 'peek (lambda (bstr) (proc bstr)) (lambda (bstr skip evt) (proc bstr)) void)))
  (define (one! bstr) (bytes-set! bstr 0 65) 1)
  (define (syncs p)
    (list (lambda () (sync p))
          (lambda () (sync/timeout 0 p))
          (lambda () (sync/timeout 10 p))
          (lambda () (sync/timeout (lambda () 'no) p))
          (lambda () (sync/enable-break p))
          (lambda () (sync p (make-semaphore)))
          (lambda () (sync (replace-evt always-evt (lambda (v) p))))))

  ;; an exception or escape
  (for* ([p (in-list (make-ports (lambda (bstr) (error "oops"))))]
         [go (in-list (syncs p))])
    (test '("oops" 0) outcome go))
  (for ([i 2])
    (define k #f)
    (define p (list-ref (make-ports (lambda (bstr) (k 'escaped))) i))
    (test '(escaped 0) outcome (lambda () (let/ec esc (set! k esc) (sync p)))))
  ;; a thread that ends after the exception; leftover atomic mode exits Racket
  (for ([p (in-list (make-ports (lambda (bstr) (error "oops"))))])
    (define t (thread (lambda () (with-handlers ([exn:fail? void]) (sync p)))))
    (test t sync t))
  ;; an exception from the check of the procedure's result
  (for* ([p (in-list (make-ports (lambda (bstr) 'bad)))]
         [go (in-list (syncs p))])
    (test 0 cadr (outcome go)))

  ;; not in atomic mode, and allowed to block
  (define atomic? #f)
  (for* ([p (in-list (make-ports (lambda (bstr)
                                   (when (in-atomic-mode?) (set! atomic? #t))
                                   (sleep)
                                   (define s (make-semaphore))
                                   (thread (lambda () (semaphore-post s)))
                                   (semaphore-wait s)
                                   (one! bstr))))]
         [go (in-list (syncs p))])
    (test (list p 0) outcome go))
  (test #f values atomic?)

  ;; not ready
  (for ([p (in-list (make-ports (lambda (bstr) 0)))])
    (test '(#f 0) outcome (lambda () (sync/timeout 0 p)))
    (test '(#f 0) outcome (lambda () (sync/timeout 0.01 p)))
    (test '(no 0) outcome (lambda () (sync/timeout (lambda () 'no) p))))
  (for ([p (in-list (make-ports (lambda (bstr) never-evt)))])
    (test '(#f 0) outcome (lambda () (sync/timeout 0 p)))
    (test '(#f 0) outcome (lambda () (sync/timeout 0.01 p))))
  ;; ready later, by polling again or through an event
  (for ([i 2])
    (define n 0)
    (define p (list-ref (make-ports (lambda (bstr)
                                      (set! n (add1 n))
                                      (if (n . < . 30) 0 (one! bstr))))
                        i))
    (test (list p 0) outcome (lambda () (sync p)))
    (test 30 values n))
  (for ([i 2])
    (define s (make-semaphore))
    (define p (list-ref (make-ports (lambda (bstr)
                                      (if (sync/timeout 0 s)
                                          (one! bstr)
                                          (wrap-evt (semaphore-peek-evt s) (lambda (v) 0)))))
                        i))
    (thread (lambda () (sync (system-idle-evt)) (semaphore-post s)))
    (test (list p 0) outcome (lambda () (sync p)))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When a custom output port's procedure returns a bad result, the
;; port must still be usable after the exception, both in the same
;; thread and in others. If the port's lock is not released, then the
;; next use of the port blocks the whole process.

(let ()
  (local-require (only-in ffi/unsafe/atomic in-atomic-mode?))
  (define (evt-of r) (wrap-evt always-evt (lambda (v) r)))
  ;; `write-result` and `evt-result` get the byte count and whether the
  ;; write is non-blocking; they produce a bad result while `bad?`
  (define (check-usable-after what rx write-result evt-result go)
    (for ([in-thread (list (lambda (thunk) (thunk))
                           (lambda (thunk) (sync (thread thunk))))])
      (define bad? #t)
      (define total 0)
      (define (ok n) (set! total (+ total n)) n)
      (define p (make-output-port what
                                  always-evt
                                  (lambda (bstr s e non-block? breakable?)
                                    (or (and bad? (write-result (- e s) non-block?))
                                        (ok (- e s))))
                                  void
                                  #f
                                  (lambda (bstr s e)
                                    (evt-of (or (and bad? (evt-result (- e s)))
                                                (- e s))))
                                  #f))
      (err/rt-test (go p) (lambda (exn)
                            (and (exn:fail:contract? exn)
                                 (regexp-match? rx (exn-message exn)))))
      (test #f in-atomic-mode?)
      (set! bad? #f)
      (set! total 0)
      (define result #f)
      (in-thread (lambda ()
                   (define n (write-bytes #"again" p))
                   (flush-output p)
                   (close-output-port p)
                   (set! result n)))
      (test 5 values result)
      (test 5 values total)
      (test #t port-closed? p)))
  (define (hello p) (write-bytes #"hello" p))
  (define (hello/avail p) (write-bytes-avail* #"hello" p))
  (define (hello/evt p) (sync (write-bytes-avail-evt #"hello" p)))
  (define (never . args) #f)
  (define-values (pipe-in pipe-out) (make-pipe))

  (define too-large #rx"result integer is larger than the supplied byte string")
  (define not-result #rx"exact-nonnegative-integer[?]")
  ;; returned by the writing procedure
  (check-usable-after 'zero #rx"bad result for non-flush write" (lambda (n nb?) 0) never hello)
  (check-usable-after 'large too-large (lambda (n nb?) (add1 n)) never hello)
  (check-usable-after 'symbol not-result (lambda (n nb?) 'bad) never hello)
  (check-usable-after 'symbol-avail not-result (lambda (n nb?) 'bad) never hello/avail)
  (check-usable-after 'pipe-flush #rx"bad result for a flushing write"
                      (lambda (n nb?) (and (zero? n) pipe-out)) never flush-output)
  (check-usable-after 'pipe-avail #rx"bad result for a non-blocking write"
                      (lambda (n nb?) (and nb? pipe-out)) never hello/avail)
  ;; result of an event that is returned by the writing procedure
  (check-usable-after 'evt-large too-large (lambda (n nb?) (evt-of (add1 n))) never hello)
  (check-usable-after 'evt-symbol not-result (lambda (n nb?) (evt-of 'bad)) never hello)
  ;; result of an event from the procedure that makes write events
  (check-usable-after 'write-evt-large too-large never add1 hello/evt)
  (check-usable-after 'write-evt-symbol not-result never (lambda (n) 'bad) hello/evt)
  (check-usable-after 'write-evt-pipe #rx"^user port write-evt: " ; message differs in BC
                      never (lambda (n) pipe-out) hello/evt))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When threads share a custom input port that has no peeking procedure,
;; the reading procedure can be called while another call is in progress
;; or while an event from an earlier call is not ready. The bytes of
;; every call must be delivered exactly once. (BC loses bytes when two
;; `sync`s overlap, and it does not buffer the bytes of an event.)

(when (eq? 'chez-scheme (system-type 'vm))
  (define (wait what evt) (or (sync/timeout 10 evt) (error 'shared-port "stuck: ~a" what)))
  ;; Each operation returns the list of bytes that it consumed
  (define ops
    (list (cons 'read-byte (lambda (p) (define v (read-byte p)) (if (eof-object? v) null (list v))))
          (cons 'read-bytes (lambda (p) (define v (read-bytes 3 p)) (if (eof-object? v) null (bytes->list v))))
          (cons 'read-direct (lambda (p)
                               (define b (make-bytes 5000))
                               (define v (read-bytes-avail! b p))
                               (if (eof-object? v) null (bytes->list (subbytes b 0 v)))))
          (cons 'peek-byte (lambda (p) (peek-byte p) null))
          (cons 'peek-skip (lambda (p) (peek-bytes 2 3 p) null))
          (cons 'sync (lambda (p) (sync p) null))))

  ;; Starts `op1` and `op2` so that both are waiting for a call of the
  ;; reading procedure, and then lets the calls complete in the given order.
  ;; Returns the bytes that were delivered and the final position.
  (define (overlap op1 op2 amt event? eof-call second-first? buffered)
    (define produced 0)
    (define calls 0)
    (define gates null)
    (define entered (make-semaphore))
    (define open? #f)
    (define done? #f)
    (define (read-in bstr)
      (cond
        [done? eof]
        [else
         (define call calls)
         (define eof? (eqv? call eof-call))
         (define n (if eof? 0 (min amt (bytes-length bstr))))
         (define base produced)
         (define (finish)
           (for ([i (in-range n)]) (bytes-set! bstr i (+ base i)))
           (if eof? eof n))
         (define gate (make-semaphore))
         (set! calls (add1 calls))
         (set! produced (+ produced n))
         (cond
           [open? (finish)]
           [else
            (set! gates (append gates (list gate)))
            (semaphore-post entered)
            (cond
              [event? (wrap-evt (semaphore-peek-evt gate) (lambda (v) (finish)))]
              [else (semaphore-wait gate) (finish)])])]))
    (define p (make-input-port 'shared read-in #f void))
    ;; leave some bytes in the buffer, for operations that need more
    (define consumed
      (cond
        [buffered
         (set! open? #t)
         (define b (read-byte p))
         (set! open? #f)
         (list b)]
        [else null]))
    (define failed #f)
    (define (start op)
      (define t (thread (lambda ()
                          (with-handlers ([exn:fail? (lambda (x) (set! failed (exn-message x)))])
                            (define got (op p))
                            (set! consumed (append got consumed))))))
      (wait 'enter entered)
      t)
    (define t1 (start op1))
    (define t2 (start op2))
    (set! open? #t)
    (for ([i (if second-first? '(1 0) '(0 1))])
      (semaphore-post (list-ref gates i))
      (wait 'operation (list-ref (list t1 t2) i)))
    (set! done? #t)
    (define rest
      (let loop ([eofs 0])
        (define v (read-byte p))
        (cond
          [(byte? v) (cons v (loop 0))]
          [(= eofs 3) null]
          [else (loop (add1 eofs))])))
    (define-values (line col pos) (port-next-location p))
    (list failed (sort (append rest consumed) <) (sub1 pos) produced))

  (for* ([op1 (in-list ops)]
         [op2 (in-list ops)]
         [amt '(1 4)]
         [event? '(#f #t)]
         [eof-call '(#f 0 1)]
         [second-first? '(#f #t)])
    (define r (overlap (cdr op1) (cdr op2) amt event? eof-call second-first? #f))
    (define produced (cadddr r))
    (test (list #f (for/list ([i produced]) i) produced produced)
          `(shared ,(car op1) ,(car op2) ,amt ,event? ,eof-call ,second-first?)
          r))
  ;; with 3 bytes in the buffer, `peek-skip` calls the reading procedure
  (for* ([event? '(#f #t)]
         [second-first? '(#f #t)])
    (define skip (cdr (assq 'peek-skip ops)))
    (define r (overlap skip skip 4 event? #f second-first? #t))
    (define produced (cadddr r))
    (test (list #f (for/list ([i produced]) i) produced produced)
          `(shared buffered ,event? ,second-first?)
          r))

  ;; bytes in the buffer are read while a peek is in the reading procedure
  (let ()
    (define calls 0)
    (define entered (make-semaphore))
    (define go (make-semaphore))
    (define p (make-input-port 'shared
                               (lambda (bstr)
                                 (set! calls (add1 calls))
                                 (case calls
                                   [(1) (bytes-copy! bstr 0 #"ab") 2]
                                   [(2) (semaphore-post entered) (semaphore-wait go)
                                        (bytes-copy! bstr 0 #"cd") 2]
                                   [else eof]))
                               #f
                               void))
    (test (char->integer #\a) peek-byte p)
    (define peeked #f)
    (define t (thread (lambda () (set! peeked (peek-bytes 2 2 p)))))
    (wait 'enter entered)
    (test #"ab" read-bytes 2 p)
    (semaphore-post go)
    (wait 'peek t)
    ;; the peek skips the 2 bytes that are now first
    (test eof values peeked)
    (test #"cd" read-bytes 2 p)
    (test eof read-byte p))

  ;; the reading procedure gets a byte string of the size that it can fill,
  ;; also when the buffer has been emptied and in unbuffered mode
  (for* ([mode '(block none)]
         [event? '(#f #t)]
         [peek (list peek-byte
                     (lambda (p) (sync p) (peek-byte p))
                     (lambda (p) (bytes-ref (peek-bytes 2 0 p) 0))
                     (lambda (p) (bytes-ref (peek-bytes 5000 0 p) 0)))])
    (define produced 0)
    (define first? #t)
    (define p (make-input-port 'fill
                               (lambda (bstr)
                                 (define n (if first? (min 10 (bytes-length bstr)) (bytes-length bstr)))
                                 (set! first? #f)
                                 (define (finish)
                                   (for ([i (in-range n)])
                                     (bytes-set! bstr i (modulo (+ produced i) 251)))
                                   (set! produced (+ produced n))
                                   n)
                                 (if event?
                                     (wrap-evt always-evt (lambda (v) (finish)))
                                     (finish)))
                               #f
                               void))
    (file-stream-buffer-mode p mode)
    (define (check-read n)
      (define-values (line col pos) (port-next-location p))
      (define start (sub1 pos))
      (test (modulo start 251) peek p)
      (test (for/list ([i n]) (modulo (+ start i) 251)) bytes->list (read-bytes n p)))
    (for ([n '(10 1 4096 3 5000 9000 2)])
      (check-read n)))

  ;; progress while a peek with a progress event is in the reading procedure
  (for ([result (list #"cd" eof)])
    (define calls 0)
    (define entered (make-semaphore))
    (define go (make-semaphore))
    (define p (make-input-port 'progress
                               (lambda (bstr)
                                 (set! calls (add1 calls))
                                 (case calls
                                   [(1) (bytes-copy! bstr 0 #"ab") 2]
                                   [(2) (semaphore-post entered) (semaphore-wait go)
                                        (cond
                                          [(bytes? result) (bytes-copy! bstr 0 result) 2]
                                          [else result])]
                                   [else eof]))
                               #f
                               void))
    (test (char->integer #\a) peek-byte p)
    (define progress (port-progress-evt p))
    (define r #f)
    (define t (thread (lambda ()
                        (set! r (with-handlers ([exn:fail? exn-message])
                                  (peek-bytes-avail! (make-bytes 2) 2 progress p))))))
    (wait 'enter entered)
    (test #"ab" read-bytes 2 p)
    (semaphore-post go)
    (wait 'peek t)
    (test 0 values r)
    (test result read-bytes 2 p))

  ;; an event that supplies bytes, more than the operation asked for
  (define (event-port strs [make-ready (lambda (v) always-evt)])
    (make-input-port 'events
                     (lambda (bstr)
                       (cond
                         [(null? strs) eof]
                         [else
                          (define str (car strs))
                          (set! strs (cdr strs))
                          (wrap-evt (make-ready str)
                                    (lambda (v)
                                      (cond
                                        [(bytes? str)
                                         (bytes-copy! bstr 0 str)
                                         (bytes-length str)]
                                        [else str])))]))
                     #f
                     void))
  (test #"ABCDE" read-bytes 6 (event-port '(#"ABC" #"DE")))
  (test "ABCDE" read-string 6 (event-port '(#"ABC" 0 #"DE")))
  (test "ABCDE" read-line (event-port '(#"ABC" #"DE\n")))
  (for ([first (list peek-byte
                     (lambda (p) (sync p) (peek-byte p))
                     (lambda (p) (sync/timeout 0 p) (peek-byte p))
                     (lambda (p) (peek-bytes-avail!* (make-bytes 1) 0 #f p) (peek-byte p)))])
    (define p (event-port '(#"ABC" #"DE")))
    (test 65 first p)
    (test 65 read-byte p)
    (test #"BCDE" peek-bytes 4 0 p)
    (test #"BCDE" read-bytes 10 p)
    (test eof read-byte p))
  ;; an event whose value is an event
  (for ([size '(3 5000)])
    (define p (make-input-port 'nested
                               (lambda (bstr)
                                 (wrap-evt always-evt
                                           (lambda (v)
                                             (wrap-evt always-evt
                                                       (lambda (v) (bytes-copy! bstr 0 #"ABC") 3)))))
                               #f
                               void))
    (define b (make-bytes size))
    (test 3 read-bytes-avail! b p)
    (test #"ABC" subbytes b 0 3))
  (let ([p (event-port (list #"A" eof #"B"))])
    (test 65 read-byte p)
    (test eof peek-byte p)
    (test eof read-byte p)
    (test 66 read-byte p)
    (test eof read-byte p))
  ;; an event that becomes ready only after later calls have supplied bytes
  (let ()
    (define s (make-semaphore))
    (define p (event-port '(#"ABC" #"DE" #"FG")
                          (lambda (str) (if (equal? str #"ABC") (semaphore-peek-evt s) always-evt))))
    (define r #f)
    (define t (thread (lambda () (set! r (read-byte p)))))
    (sync (system-idle-evt))
    (test (char->integer #\D) read-byte p)
    (semaphore-post s)
    (wait 'read t)
    (test (char->integer #\E) values r)
    (test #"ABCFG" read-bytes 10 p))

  ;; closed while the reading procedure is called
  (for ([op (list read-byte peek-byte (lambda (p) (read-bytes 5000 p)))]
        [direct? '(#f #f #t)])
    (define entered (make-semaphore))
    (define go (make-semaphore))
    (define p (make-input-port 'closed
                               (lambda (bstr)
                                 (semaphore-post entered)
                                 (semaphore-wait go)
                                 (bytes-set! bstr 0 65)
                                 1)
                               #f
                               void))
    (define r #f)
    (define t (thread (lambda () (set! r (with-handlers ([exn:fail? (lambda (x) 'closed)]) (op p))))))
    (wait 'enter entered)
    (close-input-port p)
    (semaphore-post go)
    (wait 'close t)
    (test 'closed values r))
  (let ()
    (define entered (make-semaphore))
    (define go (make-semaphore))
    (define p (make-input-port 'closed
                               (lambda (bstr) (semaphore-post entered) (semaphore-wait go) 1)
                               #f
                               void))
    (define r #f)
    (define t (thread (lambda () (set! r (sync/timeout 10 p)))))
    (wait 'enter entered)
    (close-input-port p)
    (semaphore-post go)
    (wait 'close t)
    (test p values r))

  ;; preemptive switches
  (for ([use (list read-byte
                   (lambda (p) (sync p) (read-byte p))
                   (lambda (p) (peek-byte p) (read-byte p)))])
    (define total 20000)
    (define left (box total))
    (define (take!)
      (let loop ()
        (define v (unbox left))
        (cond
          [(zero? v) #f]
          [(box-cas! left v (sub1 v)) #t]
          [else (loop)])))
    (define p (make-input-port 'shared
                               (lambda (bstr) (cond [(take!) (bytes-set! bstr 0 7) 1] [else eof]))
                               #f
                               void))
    (define counts (for/list ([i 4]) (box 0)))
    (for-each sync
              (for/list ([c (in-list counts)])
                (thread (lambda ()
                          (let loop ()
                            (when (byte? (use p))
                              (set-box! c (add1 (unbox c)))
                              (loop)))))))
    (test total apply + (map unbox counts))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When the initial position of a custom port is a procedure, it is
;; called without holding the port's lock: it can raise an exception,
;; escape, block, or use the port. If the lock is held, then the
;; process blocks or exits instead of reporting a failure.

(let ()
  (local-require (only-in ffi/unsafe/atomic in-atomic-mode?))
  (define (make-in init) (make-input-port 'in (lambda (bstr) (bytes-set! bstr 0 65) 1) #f void
                                          #f #f #f void init))
  (define (make-out init) (make-output-port 'out always-evt (lambda (bstr s e nb? eb?) (- e s)) void
                                            #f #f #f #f void init))
  (define (use p) (if (input-port? p) (read-byte p) (write-bytes #"A" p)))
  (define (close p) (if (input-port? p) (close-input-port p) (close-output-port p)))
  (define (next-position p)
    (define-values (line col pos) (port-next-location p))
    (and pos (sub1 pos)))
  ;; the port must be usable by this thread and by others
  (define (check-usable p)
    (define expected (if (input-port? p) 65 1))
    (test #f in-atomic-mode?)
    (test expected use p)
    (define result #f)
    (sync (thread (lambda () (set! result (use p)))))
    (test expected values result))

  (for* ([make (list make-in make-out)]
         [position (list file-position file-position* next-position)]
         ;; the procedure is called directly, or through another port
         ;; that uses the first port as its position
         [wrap (list values make-in make-out)])
    (define (check-result expected proc)
      (define p (make (lambda () (proc p))))
      (test expected position (wrap p))
      (check-usable p))
    (define (check-exn proc pred)
      (define p (make (lambda () (proc p))))
      (err/rt-test (position (wrap p)) pred)
      (check-usable p))

    (check-result 6 (lambda (p) 7))
    (check-result 6 (lambda (p) (sleep) 7))
    (check-result 6 (lambda (p) (sync (system-idle-evt)) 7))
    ;; uses the port, in the same thread or in another one
    (check-result 6 (lambda (p) (use p) (file-stream-buffer-mode p) 7))
    (check-result 6 (lambda (p) (sync (thread (lambda () (use p)))) 7))

    (check-exn (lambda (p) (raise 'oops)) (lambda (v) (eq? v 'oops)))
    (for ([bad (list 'bad 0 -1 1.0)])
      (check-exn (lambda (p) bad) exn:fail:contract?))
    (check-exn (lambda (p) (values 1 2)) exn:fail:contract:arity?)
    (check-exn (lambda (p) (break-thread (current-thread)) (sleep) 7) exn:break?)

    ;; no position
    (let ([p (make (lambda () #f))])
      (if (eq? position file-position)
          (err/rt-test (position (wrap p)) exn:fail:filesystem?)
          (test #f position (wrap p)))
      (check-usable p))

    ;; escape
    (let* ([k #f]
           [p (make (lambda () (k 'escaped)))])
      (test 'escaped values (let/ec esc
                              (set! k esc)
                              (position (wrap p))))
      (check-usable p))

    ;; a thread is killed while it runs the procedure
    (let* ([started (make-semaphore)]
           [p (make (lambda () (semaphore-post started) (sync never-evt)))]
           [t (thread (lambda () (position (wrap p))))])
      (sync started)
      (check-usable p)
      (kill-thread t)
      (check-usable p))

    ;; the procedure closes the port
    (let ()
      (define p (make (lambda () (close p) 7)))
      (test 6 position (wrap p))
      (test #t port-closed? p)
      (err/rt-test (file-position p) exn:fail?))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When a procedure of a custom port returns the wrong number of
;; values, the exception must be raised without holding the port's
;; lock, so that the port can still be used. If the lock is held, then
;; the process blocks or exits instead of reporting a failure.

(let ()
  (local-require (only-in ffi/unsafe/atomic in-atomic-mode?))
  ;; `bad` is the name of the procedure that returns `count` values
  (define (check-result-count bad count expected make op)
    (for* ([in-thread (list (lambda (thunk) (thunk))
                            (lambda (thunk) (sync (thread thunk))))]
           ;; a progress or closed event can make the lock require atomic mode
           [closed-evt? '(#f #t)])
      (define bad? #t)
      (define (result who v)
        (if (and bad? (eq? who bad))
            (apply values (for/list ([i count]) v))
            v))
      (define p (make result))
      (when closed-evt? (sync/timeout 0 (port-closed-evt p)))
      (define raised #f)
      (in-thread (lambda ()
                   (with-handlers ([void (lambda (exn) (set! raised exn))])
                     (op p))))
      (test #t `(,bad ,count arity-exn?)
            (exn:fail:contract:arity? raised))
      (test #f in-atomic-mode?)
      (set! bad? #f)
      ;; same thread, then another one
      (test expected op p)
      (define again #f)
      (sync (thread (lambda () (set! again (op p)))))
      (test expected values again)))

  (define (make-out result)
    (make-output-port 'out always-evt
                      (lambda (bstr s e nb? eb?) (result 'write (- e s)))
                      void
                      (lambda (v nb? eb?) (result 'special #t))
                      (lambda (bstr s e) (result 'write-evt (wrap-evt always-evt (lambda (v) (- e s)))))
                      (lambda (v) (result 'special-evt (wrap-evt always-evt (lambda (v) #t))))))
  (define (make-in result)
    (make-input-port 'in
                     (lambda (bstr) (bytes-set! bstr 0 65) (result 'read 1))
                     (lambda (bstr skip evt) (bytes-set! bstr 0 65) (result 'peek 1))
                     void
                     (lambda () (result 'progress never-evt))
                     (lambda (amt progress-evt evt) (result 'commit #t))))
  (define (make-in/no-peek result)
    (make-input-port 'in
                     (lambda (bstr) (bytes-set! bstr 0 65) (result 'read 1))
                     #f
                     void))

  (for ([count '(0 2 3)])
    (define (check bad expected make op) (check-result-count bad count expected make op))
    (check 'write 3 make-out (lambda (p) (write-bytes #"abc" p)))
    (check 'write 3 make-out (lambda (p) (write-bytes-avail* #"abc" p)))
    (check 'write (void) make-out (lambda (p) (flush-output p)))
    (check 'write-evt 3 make-out (lambda (p) (sync (write-bytes-avail-evt #"abc" p))))
    (check 'special #t make-out (lambda (p) (write-special 'x p)))
    (check 'special #t make-out (lambda (p) (write-special-avail* 'x p)))
    (check 'special-evt #t make-out (lambda (p) (sync (write-special-evt 'x p))))
    (check 'read 65 make-in read-byte)
    (check 'peek 65 make-in peek-byte)
    (check 'peek #t make-in byte-ready?)
    (check 'progress #t make-in (lambda (p) (evt? (port-progress-evt p))))
    (check 'commit #t make-in (lambda (p)
                                (port-commit-peeked 1 (port-progress-evt p) always-evt p)))
    (check 'read 65 make-in/no-peek read-byte)
    (check 'read 65 make-in/no-peek peek-byte)
    (check 'read #t make-in/no-peek byte-ready?)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Parallel threads and operations that need a port's lock to be held
;; in atomic mode: committing peeked bytes, and using a pipe that a
;; custom port's procedure returned. If atomic mode is not entered
;; correctly, then the process stops with an internal error.

(when (eq? 'chez-scheme (system-type 'vm))
  (define (in-parallel thunk)
    (define result #f)
    (define t (thread #:pool 'own (lambda ()
                                    (set! result (with-handlers ([void values]) (thunk))))))
    (if (sync/timeout 10 t) result 'timeout))

  (define tmp (make-temporary-file))
  (call-with-output-file tmp #:exists 'truncate (lambda (o) (write-bytes #"hello" o)))
  (define (make-custom)
    (define in (open-input-bytes #"hello"))
    (make-input-port 'custom (lambda (bstr) (read-bytes-avail!* bstr in)) #f void))

  (for ([make (list (lambda () (open-input-file tmp))
                    (lambda () (open-input-bytes #"hello"))
                    (lambda ()
                      (define-values (i o) (make-pipe))
                      (write-bytes #"hello" o)
                      (close-output-port o)
                      i)
                    make-custom)]
        [kind '(file bytes pipe custom)]
        #:when #t ; nest the remaining clauses
        [counting? '(#f #t)]
        [closed-evt? '(#f #t)])
    (define (check expected proc)
      (define p (make))
      (when counting? (port-count-lines! p))
      (when closed-evt? (port-closed-evt p))
      (test expected `(,kind ,counting? ,closed-evt?) (in-parallel (lambda () (proc p))))
      (close-input-port p))
    ;; the event is ready
    (check '(#t #"llo")
           (lambda (p)
             (peek-bytes 2 0 p)
             (list (port-commit-peeked 2 (port-progress-evt p) always-evt p)
                   (read-bytes 10 p))))
    ;; the port made progress already
    (check '(#f #"ello")
           (lambda (p)
             (define progress (port-progress-evt p))
             (read-byte p)
             (list (port-commit-peeked 1 progress always-evt p)
                   (read-bytes 10 p))))
    ;; commit again, after the previous commit
    (check '(#t #t #f #"llo")
           (lambda (p)
             (define (commit progress) (port-commit-peeked 1 progress always-evt p))
             (peek-bytes 2 0 p)
             (define progress (port-progress-evt p))
             (define first (commit progress))
             (define second (commit (port-progress-evt p)))
             (list first second (commit progress) (read-bytes 10 p))))
    ;; the event becomes ready while the commit waits
    (check '(#t #"llo")
           (lambda (p)
             (peek-bytes 2 0 p)
             (define s (make-semaphore))
             (thread (lambda () (sync (system-idle-evt)) (semaphore-post s)))
             (list (port-commit-peeked 2 (port-progress-evt p) s p)
                   (read-bytes 10 p))))
    ;; another thread reads while the commit waits
    (check '(#f 104 #"ello")
           (lambda (p)
             (peek-bytes 2 0 p)
             (define progress (port-progress-evt p))
             (define b #f)
             (define t (thread (lambda () (sync (system-idle-evt)) (set! b (read-byte p)))))
             (define committed? (port-commit-peeked 2 progress never-evt p))
             (sync t)
             (list committed? b (read-bytes 10 p))))
    ;; the port is closed already
    (check #f
           (lambda (p)
             (peek-bytes 2 0 p)
             (define progress (port-progress-evt p))
             (close-input-port p)
             (port-commit-peeked 2 progress never-evt p))))
  (delete-file tmp)

  ;; the port still uses a pipe when a progress event is no longer needed,
  ;; so get an event only once
  (for ([mode '(none block)])
    (define-values (pipe-in pipe-out) (make-pipe))
    (define p (make-input-port 'redirect
                               (lambda (bstr) (write-bytes #"abcd" pipe-out) pipe-in)
                               #f
                               void))
    (file-stream-buffer-mode p mode)
    (test '(97 98 99 100 97)
          mode
          (in-parallel (lambda ()
                         (for/list ([i 5])
                           (when (eqv? i 1) (port-progress-evt p))
                           (read-byte p))))))

  ;; a port is closed while a parallel thread uses it, where the port has
  ;; a commit manager from an earlier commit that had to wait
  (for ([make (list (lambda () (open-input-bytes (make-bytes 100000 65)))
                    (lambda ()
                      (make-input-port 'custom (lambda (bstr) (bytes-set! bstr 0 65) 1) #f void)))]
        [kind '(bytes custom)])
    (define messages
      (for/fold ([messages '()]) ([i 200])
        (define p (make))
        (define progress (port-progress-evt p))
        (read-byte p)
        (port-commit-peeked 1 progress never-evt p)
        (define exn #f)
        (define t (thread #:pool 'own
                          (lambda ()
                            (with-handlers ([exn:fail? (lambda (x) (set! exn x))])
                              (let loop ()
                                (port-progress-evt p)
                                (unless (eof-object? (read-byte p))
                                  (loop)))))))
        ;; vary the time of the close
        (sync/timeout (* 0.0002 (modulo i 8)) t)
        (close-input-port p)
        (sync t)
        (if (or (not exn) (regexp-match? #rx"input port is closed" (exn-message exn)))
            messages
            (cons (exn-message exn) messages))))
    (test '() kind messages))

  ;; Threads share a port while its procedure sometimes returns a pipe
  (define THREADS 4)
  (define (run-shared work)
    (define ts (for/list ([i THREADS]) (thread #:pool 'own work)))
    (and (sync/timeout 60 (thread (lambda () (for-each sync ts)))) #t))
  (define (make-counter n)
    (define b (box n))
    ;; returns #f when `n` calls have been made
    (lambda ()
      (let loop ()
        (define v (unbox b))
        (cond
          [(eqv? v 0) #f]
          [(box-cas! b v (sub1 v)) v]
          [else (loop)]))))
  (define (add! b n)
    (let loop ()
      (define v (unbox b))
      (unless (box-cas! b v (+ v n)) (loop))))

  (for* ([progress? '(#f #t)]
         [mode '(block none)]
         [i 4])
    (define N 10000)
    (define next (make-counter N))
    (define-values (pipe-in pipe-out) (make-pipe))
    (define supplied (box 0))
    (define consumed (box 0))
    (define p (make-input-port 'shared-in
                               (lambda (bstr)
                                 (define v (next))
                                 (cond
                                   [(not v) eof]
                                   [(eqv? 0 (modulo v 4))
                                    (add! supplied 3)
                                    (write-bytes #"abc" pipe-out)
                                    pipe-in]
                                   [else
                                    (add! supplied 1)
                                    (bytes-set! bstr 0 65)
                                    1]))
                               #f
                               void))
    (file-stream-buffer-mode p mode)
    (test #t run-shared (lambda ()
                          (let loop ([n 0])
                            (when (and progress? (eqv? 0 (modulo n 100)))
                              (port-progress-evt p))
                            (unless (eof-object? (read-byte p))
                              (add! consumed 1)
                              (loop (add1 n))))))
    (test (unbox supplied) unbox consumed))

  (for ([i 8])
    (define N 5000)
    (define-values (pipe-in pipe-out) (make-pipe))
    (define direct (box 0))
    (define count (box 0))
    (define p (make-output-port 'shared-out
                                always-evt
                                (lambda (bstr s e non-block? breakable?)
                                  (add! count 1)
                                  (cond
                                    [(and (not non-block?)
                                          (< s e)
                                          (eqv? 0 (modulo (unbox count) 4)))
                                     pipe-out]
                                    [else
                                     (add! direct (- e s))
                                     (- e s)]))
                                void))
    (test #t run-shared (lambda () (for ([i N]) (write-bytes #"abc" p))))
    (test (* 3 N THREADS) + (unbox direct) (pipe-content-length pipe-in))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A commit fails after a port is closed, whether the progress event
;; was created before or after the port was closed

(let ()
  (define file (make-temporary-file "closed~a.txt"))
  (call-with-output-file file #:exists 'truncate (lambda (o) (write-bytes #"hello" o)))
  (define makes
    (list (cons 'bytes (lambda () (open-input-bytes #"hello")))
          (cons 'file (lambda () (open-input-file file)))
          (cons 'pipe (lambda ()
                        (define-values (i o) (make-pipe))
                        (write-bytes #"hello" o)
                        i))
          (cons 'custom (lambda ()
                          (make-input-port 'custom
                                           (lambda (bstr) (bytes-set! bstr 0 65) 1)
                                           #f
                                           void)))))
  (for* ([name+make (in-list makes)]
         [before? '(#f #t)]
         [count? '(#f #t)]
         [shutdown? '(#f #t)]
         [in-thread (in-list thread-procs)])
    (define kind (car name+make))
    (define c (make-custodian))
    (define p (parameterize ([current-custodian c]) ((cdr name+make))))
    (when count? (port-count-lines! p))
    (when (port-provides-progress-evts? p)
      (peek-byte p)
      (define before (and before? (port-progress-evt p)))
      (if shutdown?
          (custodian-shutdown-all c)
          (close-input-port p))
      ;; a shutdown closes only a file port
      (when (port-closed? p)
        (define after (port-progress-evt p))
        (define (commit evt ext-evt)
          (define result #f)
          (define t (in-thread
                     (lambda ()
                       (set! result (with-handlers ([void values])
                                      (port-commit-peeked 1 evt ext-evt p))))))
          (if (sync/timeout 10 t) result 'timeout))
        (when before
          (unless shutdown?
            (test before `(,kind ready) (sync/timeout 0 before)))
          (test #f `(,kind commit before) (commit before always-evt)))
        (test #f `(,kind commit after) (commit after always-evt))
        (define s (make-semaphore 1))
        (test #f `(,kind commit after) (commit after s))
        (test #t `(,kind semaphore) (semaphore-try-wait? s))
        (test #f `(,kind commit never) (commit after never-evt))
        (err/rt-test (read-byte p) exn:fail? #rx"input port is closed")))
    (close-input-port p))
  (delete-file file)

  ;; an exhausted limited port is at its end, even if the port that it
  ;; limits is closed
  (when (eq? 'chez-scheme (system-type 'vm))
    (for ([evt-proc (list (lambda (p) (read-bytes-evt 5 p)) read-line-evt eof-evt)]
          #:when #t
          [sync-evt (list (lambda (evt) (sync/timeout 0 evt))
                          (lambda (evt) (sync/timeout 10 evt)))])
      (define p (open-input-bytes #"hello"))
      (define limited (make-limited-input-port p 4 #f))
      (test #"hell" read-bytes 4 limited)
      (close-input-port p)
      (test eof sync-evt (evt-proc limited))))

  ;; close a port while other threads commit
  (when (eq? 'chez-scheme (system-type 'vm))
    (for ([kind '(bytes custom)]
          [make (list (lambda () (open-input-bytes (make-bytes 100000 65)))
                      (lambda ()
                        (make-input-port 'custom (lambda (bstr) (bytes-set! bstr 0 65) 1) #f void)))])
      (define results
        (for/fold ([results '()]) ([i 100])
          (define p (make))
          (define ts
            (for/list ([j 4])
              (thread #:pool 'own
                      #:keep 'results
                      (lambda ()
                        (with-handlers ([exn:fail? exn-message])
                          (let loop ()
                            (define progress (port-progress-evt p))
                            (define closed? (port-closed? p))
                            ;; fill the buffer of a custom port
                            (unless closed?
                              (with-handlers ([(lambda (x)
                                                 (and (exn:fail? x)
                                                      (regexp-match? #rx"input port is closed"
                                                                     (exn-message x))))
                                               void])
                                (peek-byte p)))
                            (define committed? (port-commit-peeked 1 progress always-evt p))
                            (cond
                              [(not closed?) (loop)]
                              [committed? 'committed-after-close]
                              [else 'ok])))))))
          (sync/timeout (* 0.0003 (modulo i 5)) never-evt)
          (close-input-port p)
          (for/fold ([results results]) ([t (in-list ts)])
            (define r (if (sync/timeout 10 t) (thread-wait t) 'timeout))
            (if (or (eq? r 'ok) (member r results))
                results
                (cons r results)))))
      (test '() kind results))))

;; ----------------------------------------
;; Shut down a custodian while parallel threads close or open its
;; ports; a deadlock here blocks the whole process, so a failure
;; can show up as a test that never finishes

(when (eq? 'chez-scheme (system-type 'vm))
  (define file (make-temporary-file))
  (define out-file (make-temporary-file))
  (define content (make-bytes 9000 66))
  (call-with-output-file file #:exists 'truncate (lambda (o) (write-bytes content o)))
  (define l (tcp-listen 0 100 #t "127.0.0.1"))
  (define-values (l-host l-port r-host r-port) (tcp-addresses l #t))

  (define (closed-exn? x)
    (and (exn:fail? x)
         (regexp-match? #rx"listener is closed" (exn-message x))))

  (define (go kind make-closers)
    (define done? #f)
    (define problems '())
    (define (problem! v) (set! problems (cons v problems)))
    ;; if a file descriptor is closed twice, then this thread may find that its
    ;; own file was closed
    (define reader
      (thread #:pool 'own
              (lambda ()
                (let loop ()
                  (with-handlers ([exn:fail? (lambda (x) (problem! (exn-message x)))])
                    (define p (open-input-file file))
                    (unless (equal? content (read-bytes 9000 p))
                      (problem! 'content))
                    (close-input-port p))
                  (unless done? (loop))))))
    (for ([i 300])
      (define c (make-custodian))
      (define closers (parameterize ([current-custodian c]) (make-closers)))
      (define ts
        (for/list ([closers (list closers (reverse closers))])
          (thread #:pool 'own
                  (lambda ()
                    (for ([close (in-list closers)])
                      (with-handlers ([exn:fail? (lambda (x) (problem! (exn-message x)))])
                        (close)))))))
      (sync/timeout (* 0.00005 (modulo i 7)) never-evt)
      (custodian-shutdown-all c)
      (unless (null? (custodian-managed-list c (current-custodian)))
        (problem! 'managed))
      (for ([t (in-list ts)])
        (unless (sync/timeout 10 t) (problem! 'timeout))))
    (set! done? #t)
    (unless (sync/timeout 10 reader) (problem! 'reader-timeout))
    (test '() kind problems))

  (go 'close-input
      (lambda ()
        (for/list ([i 5])
          (define p (open-input-file file))
          (read-byte p)
          (lambda () (close-input-port p)))))
  (go 'close-output
      (lambda ()
        (for/list ([i 5])
          (define p (open-output-file out-file #:exists 'truncate))
          (write-byte 65 p)
          (lambda () (close-output-port p)))))
  (go 'close-tcp
      (lambda ()
        (define-values (i o) (tcp-connect "127.0.0.1" l-port))
        (define-values (i2 o2) (tcp-accept l))
        (list (lambda () (close-input-port i))
              (lambda () (close-output-port o))
              (lambda () (close-input-port i2))
              (lambda () (close-output-port o2)))))
  (go 'close-listener
      (lambda ()
        (for/list ([i 5])
          (define l (tcp-listen 0 5 #t "127.0.0.1"))
          (lambda ()
            (with-handlers ([closed-exn? void])
              (tcp-close l))))))
  (go 'use-listener
      (lambda ()
        (for/list ([i 5])
          (define l (tcp-listen 0 5 #t "127.0.0.1"))
          (lambda ()
            (with-handlers ([closed-exn? void])
              (let loop ()
                (tcp-addresses l #t)
                (tcp-accept-ready? l)
                (loop)))))))

  ;; the parallel threads are managed by the custodian that is shut down
  (for ([i 100])
    (define c (make-custodian))
    (define ts
      (parameterize ([current-custodian c])
        (for/list ([open (list (lambda () (close-input-port (open-input-file file)))
                               (lambda () (tcp-close (tcp-listen 0 5 #t "127.0.0.1"))))])
          (thread #:pool 'own
                  (lambda ()
                    (with-handlers ([closed-exn? void])
                      (let loop () (open) (loop))))))))
    (sync/timeout (* 0.0003 (modulo i 5)) never-evt)
    (custodian-shutdown-all c)
    (for ([t (in-list ts)])
      (test t sync/timeout 10 t)))

  ;; same, but for a place that exits
  (when (place-enabled?)
    (define mod-file (make-temporary-file "tmp~a.rkt"))
    (call-with-output-file mod-file
      #:exists 'truncate
      (lambda (o)
        (write `(module ,(string->symbol
                          (path->string
                           (path-replace-extension (file-name-from-path mod-file) #"")))
                  racket/base
                  (require racket/place)
                  (provide go)
                  (define (go ch)
                    (define file (place-channel-get ch))
                    (for ([i 3])
                      (thread #:pool 'own
                              (lambda ()
                                (let loop ()
                                  (close-input-port (open-input-file file))
                                  (loop)))))
                    (place-channel-put ch 'ready)
                    (sync never-evt)))
               o)))
    (for ([i 20])
      (define pl (dynamic-place mod-file 'go))
      (place-channel-put pl file)
      (test 'ready sync/timeout 30 pl)
      (sync/timeout (* 0.001 (modulo i 5)) never-evt)
      (place-kill pl))
    (delete-file mod-file))

  (tcp-close l)
  (delete-file out-file)
  (delete-file file))

;; a shutdown that is triggered by a memory limit
;; calls callbacks in atomic mode
(when (custodian-memory-accounting-available?)
  (define c (make-custodian))
  (define v (box #f))
  (define done (make-semaphore))
  (register-custodian-shutdown v
                               (lambda (v)
                                 (set-box! v (in-atomic-mode?))
                                 (semaphore-post done))
                               c)
  (custodian-limit-memory c (* 20 1024 1024))
  (define t
    (parameterize ([current-custodian c])
      (thread (lambda ()
                (let loop ([l null])
                  (sleep)
                  (loop (cons (make-bytes 100000 1) l)))))))
  (test done sync/timeout 60 done)
  (test #t unbox v)
  (custodian-shutdown-all c))

;; a failure due to a custodian that is shut down does not
;; keep other threads from using ports
(let ([c (make-custodian)])
  (custodian-shutdown-all c)
  (err/rt-test (parameterize ([current-custodian c]) (tcp-listen 0 5 #t "127.0.0.1"))
               exn:fail? #rx"custodian has been shut down")
  (when (eq? 'chez-scheme (system-type 'vm))
    (define t (thread #:pool 'own (lambda () (tcp-close (tcp-listen 0 5 #t "127.0.0.1")))))
    (test t sync/timeout 10 t)))

;; ----------------------------------------
;; A progress event from a user's procedure is polled without holding
;; the port's lock, so the event can raise an exception, escape, wait,
;; and use the port

;; BC leaves such an event to the port's peek procedure
(when (eq? 'chez-scheme (system-type 'vm))
  (define (poll-with which p-box)
    (case which
      [(raise-wrap) (wrap-evt always-evt (lambda (v) (error "oops from event")))]
      [(raise-guard) (guard-evt (lambda () (error "oops from event")))]
      [(use-wrap) (wrap-evt always-evt (lambda (v) (port-closed? (unbox p-box))))]
      [(use-guard) (guard-evt (lambda ()
                                (port-closed? (unbox p-box))
                                (file-position (unbox p-box))
                                never-evt))]
      [(sleep-wrap) (wrap-evt always-evt (lambda (v) (sleep 0.001) v))]
      [(sleep-guard) (guard-evt (lambda () (sleep 0.001) never-evt))]
      [(multiple) (wrap-evt always-evt (lambda (v) (values 1 2)))]
      [(false) (wrap-evt always-evt (lambda (v) #f))]
      [(always) always-evt]
      [(semaphore) (make-semaphore)]
      [(channel) (make-channel)]
      [(never) never-evt]))
  ;; each result is a port that starts with an "h" and uses `get-evt`,
  ;; where `get-evt` is used after the first peek
  (define (make-custom mode get-evt)
    (define (custom rd pk)
      (make-input-port 'custom rd pk void get-evt (lambda (amt progress-evt evt) #t)))
    (define (make-hello-pipe)
      (define-values (i o) (make-pipe))
      (write-bytes #"hello" o)
      i)
    (case mode
      [(procedures) (custom (lambda (bstr) (bytes-set! bstr 0 (char->integer #\h)) 1)
                            (lambda (bstr skip progress-evt)
                              (bytes-set! bstr 0 (char->integer #\h))
                              1))]
      [(returns-pipe) (let ([i (make-hello-pipe)])
                        (custom (lambda (bstr) i)
                                (lambda (bstr skip progress-evt) i)))]
      [(bytes-port) (let ([i (open-input-bytes #"hello")])
                      (custom i i))]
      [(pipe-port) (let ([i (make-hello-pipe)])
                     (custom i i))]
      [(no-peek-port) (let* ([i (open-input-bytes #"hello")]
                             [i (make-input-port 'no-peek (lambda (bstr) (read-bytes-avail! bstr i)) #f void)])
                        (custom i i))]))

  (define (check-progress-evt parallel? mode which)
    (define p-box (box #f))
    (define p (make-custom mode (lambda () (poll-with which p-box))))
    (set-box! p-box p)
    (define (try thunk)
      (with-handlers ([exn:fail? (lambda (exn)
                                   (and (regexp-match? #rx"oops from event" (exn-message exn))
                                        'raised))])
        (thunk)))
    (define (go)
      (define bstr (make-bytes 1))
      (define first-byte (peek-byte p))
      (define pe (port-progress-evt p))
      (list first-byte
            (try (lambda () (peek-bytes-avail! bstr 0 pe p)))
            (try (lambda () (peek-bytes-avail!* bstr 0 pe p)))
            (try (lambda () (peek-byte-or-special p 0 pe)))
            ;; the port must still work
            (peek-byte p)
            (read-byte p)
            (port-closed? p)))
    (define result #f)
    (define t (if parallel?
                  (thread #:pool 'own (lambda () (set! result (go))))
                  (thread (lambda () (set! result (go))))))
    (test t (list 'check-progress-evt mode which parallel?) (sync/timeout 10 t))
    (define peek-results
      (case which
        [(raise-wrap raise-guard) '(raised raised raised)]
        [(use-guard sleep-guard never semaphore channel) '(1 1 104)]
        [else '(0 0 0)]))
    (test (append '(104) peek-results '(104 104 #f))
          (list 'progress-evt mode which parallel?)
          result))

  (for* ([parallel? '(#f #t)]
         [mode '(procedures returns-pipe bytes-port pipe-port no-peek-port)]
         [which '(raise-wrap raise-guard use-wrap use-guard sleep-wrap sleep-guard
                             multiple false always semaphore channel never)])
    (check-progress-evt parallel? mode which)))

;; A progress event that has become ready is checked correctly, even
;; though the port's lock may no longer need atomic mode
(let ()
  (define (check make-port parallel?)
    (define p (make-port))
    (define pe (port-progress-evt p))
    (define result #f)
    (define (go)
      (define bstr (make-bytes 1))
      (define before (peek-bytes-avail! bstr 0 pe p))
      (define before-special (peek-byte-or-special p 0 pe))
      (define ready-before? (and (sync/timeout 0 pe) #t))
      (read-byte p)
      (define after (peek-bytes-avail! bstr 0 pe p))
      (define after-special (peek-byte-or-special p 0 pe))
      (define ready-after? (and (sync/timeout 0 pe) #t))
      (define pe2 (port-progress-evt p))
      (define again (peek-bytes-avail! bstr 0 pe2 p))
      (define stale-commit (port-commit-peeked 1 pe always-evt p))
      (define commit (port-commit-peeked 1 pe2 always-evt p))
      (define after-commit (peek-bytes-avail! bstr 0 pe2 p))
      (define next (read-byte p))
      (close-input-port p)
      (set! result (list before before-special ready-before?
                         after after-special ready-after?
                         again stale-commit commit after-commit next
                         (peek-bytes-avail! bstr 0 pe2 p))))
    (define t (if parallel? (thread #:pool 'own go) (thread go)))
    (test t (list 'stale-progress-evt make-port parallel?) (sync/timeout 10 t))
    (test (list 1 104 #f 0 0 #t 1 #f #t 0 108 0)
          (list 'stale-progress-evt make-port parallel?)
          result))
  (define file (make-temporary-file))
  (call-with-output-file file #:exists 'truncate (lambda (o) (write-bytes #"hello" o)))
  (define (make-bytes-port) (open-input-bytes #"hello"))
  (define (make-file-port) (open-input-file file))
  (define (make-pipe-port)
    (define-values (i o) (make-pipe))
    (write-bytes #"hello" o)
    i)
  (define (make-no-peek-port)
    (define i (make-bytes-port))
    (make-input-port 'no-peek (lambda (bstr) (read-bytes-avail! bstr i)) #f void))
  (define (make-limited-port)
    (make-limited-input-port (make-bytes-port) 100))
  (case (system-type 'vm)
    [(chez-scheme)
     (for* ([parallel? '(#f #t)]
            [make-port (list make-bytes-port make-file-port make-pipe-port
                             make-no-peek-port make-limited-port)])
       (check make-port parallel?))]
    [else
     (check make-bytes-port #f)
     (check make-pipe-port #f)])
  (delete-file file))

;; Parallel threads that peek and commit through a custom port
;; get every byte once
(when (eq? 'chez-scheme (system-type 'vm))
  (define len 5000)
  (define data (apply bytes (for/list ([i (in-range len)]) (modulo i 251))))
  (define (check make-custom)
    (define p (make-custom (open-input-bytes data)))
    (define pieces (make-vector 3 #f))
    (define ts
      (for/list ([i (in-range 3)])
        (thread #:pool 'own
                (lambda ()
                  (define bstr (make-bytes 50))
                  (vector-set!
                   pieces i
                   (let loop ([accum null])
                     (define pe (port-progress-evt p))
                     (define n (peek-bytes-avail! bstr 0 pe p))
                     (cond
                       [(eof-object? n) accum]
                       [(and (not (eqv? n 0))
                             (port-commit-peeked n pe always-evt p))
                        (loop (cons (subbytes bstr 0 n) accum))]
                       [else (loop accum)])))))))
    (for ([t (in-list ts)])
      (test t (list 'parallel-commit make-custom) (sync/timeout 60 t)))
    (define all (apply append (map (lambda (v) (or v null)) (vector->list pieces))))
    (test len (list 'parallel-commit make-custom) (apply + (map bytes-length all)))
    (test (sort (bytes->list data) <) sort (bytes->list (apply bytes-append all)) <)
    (test #t andmap
          (lambda (piece)
            (for/and ([a (in-bytes piece)] [b (in-bytes piece 1)])
              (= b (modulo (add1 a) 251))))
          all))
  (check (lambda (i) (make-limited-input-port i (* 2 len))))
  (check (lambda (i)
           (make-input-port 'redirect i i void
                            (lambda () (port-progress-evt i))
                            (lambda (amt pe evt) (port-commit-peeked amt pe evt i))))))

;; ----------------------------------------
;; The amount in a commit can be larger than any byte string

(let ()
  (define (check amt count?)
    (define p (make-input-port 'big
                               (lambda (bstr) (bytes-set! bstr 0 65) 1)
                               (lambda (bstr skip progress-evt) (bytes-set! bstr 0 65) 1)
                               void
                               (lambda () never-evt)
                               (lambda (amt progress-evt evt) #t)))
    (when count? (port-count-lines! p))
    (test 65 peek-byte p)
    (test #t port-commit-peeked amt (port-progress-evt p) always-evt p)
    (test amt file-position p)
    (test-values (if count?
                     (list 1 amt (add1 amt))
                     (list #f #f (add1 amt)))
                 (lambda () (port-next-location p)))
    (test 65 read-byte p)
    (test (add1 amt) file-position p))
  (for* ([amt (if (eq? 'chez-scheme (system-type 'vm))
                  (list 1 2 1000 (expt 2 40) (expt 2 59) (expt 2 70) (expt 10 100))
                  (list 1 2 1000))]
         [count? '(#f #t)])
    (check amt count?)))

;; committed bytes that have no content are counted like non-newline characters,
;; including when they follow a return or complete a pending UTF-8 decoding
(let ()
  ;; commits the elements of `commits`, where each is a byte string or a number
  ;; of bytes, and returns the file position and location after each commit
  (define (commit-all commits as-bytes? init-position)
    (define content #f)
    (define p (make-input-port 'pending
                               (lambda (bstr) 0)
                               (lambda (bstr skip progress-evt) 0)
                               void
                               (lambda () never-evt)
                               (lambda (amt progress-evt evt) content)
                               #f
                               void
                               init-position))
    (port-count-lines! p)
    (for/list ([c (in-list commits)])
      (define amt (if (bytes? c) (bytes-length c) c))
      (set! content (cond
                      [(bytes? c) c]
                      [as-bytes? (make-bytes amt (char->integer #\x))]
                      [else #t]))
      ;; BC doesn't allow a commit of 0 bytes
      (unless (or (and (eqv? amt 0) (not (eq? 'chez-scheme (system-type 'vm))))
                  (port-commit-peeked amt (port-progress-evt p) always-evt p))
        (error "commit failed"))
      (define-values (line col pos) (port-next-location p))
      (list (file-position p) line col pos)))
  (test '((1 1 1 2) (4 1 4 5)) commit-all '(#"\316" 3) #f 1)
  (test '((2 2 0 3) (5 2 3 6) (6 2 4 7)) commit-all '(#"a\r" 3 1) #f 1)
  (for* ([before '(#"" #"a" #"\r" #"\n" #"\t" #"a\r" #"\316" #"\360\237" #"\360\237\230" #"\377" #"\r\316")]
         [amt '(0 1 2 5)]
         [after '(#"\n" #"\273" #"\r" 1)]
         [init-position '(1 11)])
    (define commits (list before amt after amt))
    (test (commit-all commits #t init-position) commit-all commits #f init-position)))

(let ()
  (define file (make-temporary-file))
  (call-with-output-file file #:exists 'truncate (lambda (o) (write-bytes #"hello" o)))
  (define f (open-input-file file))
  (for ([p (list (open-input-bytes #"hello")
                 f
                 (let-values ([(i o) (make-pipe)])
                   (write-bytes #"hello" o)
                   (close-output-port o)
                   i))])
    (test #"hello" peek-bytes 5 0 p)
    (test #t port-commit-peeked (expt 10 100) (port-progress-evt p) always-evt p)
    (test 5 file-position p)
    (test eof read-byte p))
  (close-input-port f)
  (delete-file file))

;; ----------------------------------------
;; Operations on closed ports and on structures that act as ports

(let ()
  (struct in (port a b) #:property prop:input-port 0)
  (struct out (port a b) #:property prop:output-port 0)
  (struct in+out (i o a) #:property prop:input-port 0 #:property prop:output-port 1)
  (define file (make-temporary-file))
  (call-with-output-file file #:exists 'truncate (lambda (o) (write-bytes #"hello" o)))

  ;; the values of the other fields don't matter
  (for ([v (list #f #t 0 'atomic)])
    (define-values (i o) (make-pipe))
    (write-bytes #"abc" o)
    (test 3 pipe-content-length (in i v v))
    (test 3 pipe-content-length (out o v v))
    (test #"abc" read-bytes 3 i)
    (test 0 pipe-content-length (in i v v))
    (err/rt-test (pipe-content-length (in (open-input-bytes #"") v v)) exn:fail:contract?)

    (define fo (open-output-file file #:exists 'truncate))
    (define w (out fo v v))
    (write-bytes #"0123456789" w)
    (test (void) file-truncate w 5)
    (test 5 file-size file)
    (close-output-port w)
    (err/rt-test (file-truncate w 1) exn:fail? #rx"closed|error|failed")
    (test 5 file-size file))

  ;; only the input side is a file stream
  (let ([i (open-input-file file)]
        [o (open-output-bytes)])
    (define io (in+out i o #f))
    (with-handlers ([exn:fail:contract? void])
      (file-truncate io 0))
    (test 5 file-size file)
    (test 1 write-bytes #"x" o)
    (test #"x" get-output-bytes o)
    (test (char->integer #\0) read-byte i)
    (close-input-port i))
  (err/rt-test (file-truncate (open-output-bytes) 0) exn:fail:contract?)

  (define (check-usable who)
    (define p (open-input-file file))
    (test (char->integer #\0) who (read-byte p))
    (close-input-port p))
  (let ([i (open-input-file file)]
        [o (open-output-file file #:exists 'append)])
    (define (lock/unlock i o)
      (case (system-type)
        [(windows) (void)]
        [else
         (test #t port-try-file-lock? i 'shared)
         (test (void) port-file-unlock i)
         (test #t port-try-file-lock? o 'exclusive)
         (test (void) port-file-unlock o)]))
    (lock/unlock i o)
    (when (eq? 'chez-scheme (system-type 'vm))
      (lock/unlock (in i #f #f) (out o #f #f)))
    (close-input-port i)
    (close-output-port o)
    (define closed-rx (if (eq? 'chez-scheme (system-type 'vm))
                          #rx"port is closed"
                          #rx"expected: file-stream-port[?]"))
    (for ([i (list i (in i #f #f))]
          [o (list o (out o #f #f))])
      (err/rt-test (port-try-file-lock? i 'shared) exn:fail? closed-rx)
      (err/rt-test (port-file-unlock i) exn:fail? closed-rx)
      (err/rt-test (port-try-file-lock? o 'exclusive) exn:fail? closed-rx)
      (err/rt-test (port-file-unlock o) exn:fail? closed-rx)
      (check-usable 'after-closed-lock)))

  (let ()
    (define l (tcp-listen 0 5 #t "127.0.0.1"))
    (define-values (h port h2 p2) (tcp-addresses l #t))
    (define-values (i o) (tcp-connect "127.0.0.1" port))
    (define-values (i2 o2) (tcp-accept l))
    (test (void) tcp-abandon-port (out o #f #f))
    (test #t port-closed? o)
    (test (void) tcp-abandon-port (in i #f #f))
    (test #t port-closed? i)
    (close-input-port i2)
    (close-output-port o2)
    (tcp-close l))

  ;; a chaperone's procedure is not called with the port's lock held
  (when (eq? 'chez-scheme (system-type 'vm))
    (for ([act (list (lambda (p) (error "oops from accessor"))
                     (lambda (p) (port-closed? p))
                     (lambda (p) (sleep 0.001)))])
      (define-values (pi po) (make-pipe))
      (write-bytes #"hello" po)
      (define calls 0)
      (define ip
        (make-input-port 'i
                         (lambda (bstr) 0)
                         (lambda (bstr skip progress-evt)
                           (set! calls (add1 calls))
                           (cond
                             [(= calls 1)
                              (chaperone-struct (in pi #f #f) in-port
                                                (lambda (s v) (act ip) v))]
                             [else
                              (bytes-set! bstr 0 65)
                              1]))
                         void))
      (define op
        (make-output-port 'o
                          always-evt
                          (lambda (bstr start end non-block? breakable?)
                            (set! calls (add1 calls))
                            (if (= calls 1)
                                (chaperone-struct (out po #f #f) out-port
                                                  (lambda (s v) (act op) v))
                                (- end start)))
                          void))
      (define (check-returns thunk p)
        (define t (thread (lambda ()
                            (with-handlers ([exn:fail? void])
                              (thunk)))))
        ;; some of the calls wait for the port that the structure contains
        (sync/timeout 0.1 t)
        (kill-thread t)
        (test #f port-closed? p))
      (check-returns (lambda () (peek-byte ip)) ip)
      (set! calls 0)
      (check-returns (lambda () (write-bytes-avail #"x" op)) op)))

  (delete-file file))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When a `write-special` procedure returns an event, the port isn't
;; locked while the event is synchronized, and it must be locked again
;; to handle the event's result

(let ()
  (define (ready v) (wrap-evt always-evt (lambda (_) v)))
  (define (make get-result)
    (define calls 0)
    (make-output-port 'o
                      always-evt
                      (lambda (bstr start end non-block? breakable?) (- end start))
                      void
                      (lambda (v non-block? breakable?)
                        (set! calls (add1 calls))
                        (get-result calls))))
  (define (redirect o)
    (make-output-port 'r always-evt o void o))
  ;; the port must be usable by other threads after `write-special`
  (define (check-usable p pos)
    (define done (thread (lambda () (write-bytes #"abc" p))))
    (test #t `(usable ,pos) (and (sync/timeout 10 done) #t))
    (test (+ pos 3) file-position p))

  (for* ([wrap (list values redirect)]
         [prepare (list void
                        ;; makes the lock require atomic mode
                        (lambda (p) (sync/timeout 0 (port-closed-evt p)))
                        ;; makes the lock contended
                        (lambda (p)
                          (for-each sync
                                    (for/list ([i 3])
                                      (thread #:pool 'own
                                              (lambda ()
                                                (for ([j 300]) (port-closed? p))))))))]
         [start (list thread
                      (lambda (thunk) (thread #:pool 'own thunk)))]
         [get-result (list (lambda (calls) (ready #t))
                           (lambda (calls) (ready 0))
                           (lambda (calls) (ready (ready (ready 'done))))
                           (lambda (calls)
                             (wrap-evt (alarm-evt (+ 5 (current-inexact-milliseconds)))
                                       (lambda (_) #t))))])
    (define p (wrap (make get-result)))
    (port-count-lines! p)
    (prepare p)
    (define result #f)
    (define t (start (lambda ()
                       (set! result
                             (with-handlers ([void values])
                               (list (write-special 'x p) (write-special 'y p)))))))
    (test #t `(write-special finishes) (and (sync/timeout 10 t) #t))
    (test '(#t #t) `(write-special event) result)
    (test-values '(1 2 3) (lambda () (port-next-location p)))
    (test #f write-special-avail* 'z p)
    (check-usable p 2))

  ;; a #f result means that the special wasn't written; BC doesn't try again
  (let ([p (make (lambda (calls) (if (calls . < . 3) (ready #f) #t)))])
    (define written? (eq? 'chez-scheme (system-type 'vm)))
    (test written? write-special 'x p)
    (check-usable p (if written? 1 0)))

  ;; an exception, break, or kill while waiting for the event
  (let ([p (make (lambda (calls) (wrap-evt always-evt (lambda (_) (raise 'oops)))))])
    (test 'oops 'write-special-exn (with-handlers ([symbol? values]) (write-special 'x p)))
    (check-usable p 0))
  (for ([stop (list break-thread kill-thread)])
    (define waiting (make-semaphore))
    (define p (make (lambda (calls)
                      (guard-evt (lambda () (semaphore-post waiting) never-evt)))))
    (define t (thread (lambda ()
                        (with-handlers ([exn:break? void])
                          (write-special 'x p)))))
    (sync waiting)
    (check-usable p 0)
    (stop t)
    (test #t `(stopped) (and (sync/timeout 10 t) #t))
    (test 3 file-position p))

  ;; the port is closed while waiting for the event
  (let ()
    (define waiting (make-semaphore))
    (define continue (make-semaphore))
    (define p (make (lambda (calls)
                      (guard-evt (lambda ()
                                   (semaphore-post waiting)
                                   (wrap-evt continue (lambda (_) #t)))))))
    (define result #f)
    (define t (thread (lambda () (set! result (write-special 'x p)))))
    (sync waiting)
    (close-output-port p)
    (semaphore-post continue)
    (test #t `(write-special finishes) (and (sync/timeout 10 t) #t))
    (test #t `(write-special closed) result)
    (test #t port-closed? p)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A custom port's procedure can get a byte string that is shorter than
;; the one supplied to the read or peek, and a result count that is too
;; large for the procedure's byte string is an error

(for* ([evt? '(#f #t)]
       [start '(0 1)])
  (define (too-many bstr)
    (define n (add1 (bytes-length bstr)))
    (if evt? (wrap-evt always-evt (lambda (_) n)) n))
  (define p (make-input-port 'too-many
                             too-many
                             (lambda (bstr skip progress-evt) (too-many bstr))
                             void))
  (define bstr (make-bytes 10000 7))
  (err/rt-test (read-bytes-avail! bstr p start) exn:fail:contract? #rx"larger than the supplied")
  (err/rt-test (peek-bytes-avail! bstr 0 #f p start) exn:fail:contract? #rx"larger than the supplied")
  (test 7 bytes-ref bstr 9999))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Helpers for waits that must end: `(waiting thunk)` runs `thunk` in a
;; thread, and calling the result waits for the thread's result

(define port-test-cs? (eq? 'chez-scheme (system-type 'vm)))

(define (waiting thunk #:start [start thread])
  (define result 'stuck)
  (define t (start (lambda ()
                     (set! result (with-handlers ([(lambda (x) (not (exn:break? x))) values])
                                    (thunk))))))
  (sync/timeout 0.05 t)
  (lambda ()
    (define r (if (sync/timeout 20 t) result 'stuck))
    (kill-thread t)
    r))

(define (closed-exn? v)
  (and (exn:fail? v)
       (regexp-match? #rx"port is closed" (exn-message v))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A port's commits can still be served after the custodian of a thread
;; that committed is shut down, and when the current custodian is shut
;; down

(for ([make (list (lambda () (open-input-bytes #"abcdef"))
                  (lambda ()
                    (define-values (i o) (make-pipe))
                    (write-bytes #"abcdef" o)
                    i))])
  (define p (make))
  (define c (make-custodian))
  (define dead (make-custodian))
  (custodian-shutdown-all dead)
  (parameterize ([current-custodian c])
    (waiting (lambda ()
               (port-commit-peeked 1 (port-progress-evt p) (make-semaphore) p))))
  (custodian-shutdown-all c)
  (for ([cust (list (current-custodian) dead)])
    (define s (make-semaphore))
    (define get (waiting (lambda ()
                           (define evt (port-progress-evt p))
                           (parameterize ([current-custodian cust])
                             (port-commit-peeked 1 evt s p)))))
    (semaphore-post s)
    (test #t get))
  (test #"cdef" peek-bytes 4 0 p)
  ;; progress was made already
  (define evt (port-progress-evt p))
  (test (char->integer #\c) read-byte p)
  (test #f (lambda ()
             (parameterize ([current-custodian dead])
               (port-commit-peeked 1 evt always-evt p))))
  (test #"def" read-bytes 3 p))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When the thread of a waiting commit ends or escapes, the commit's
;; event must not retain the port

(when port-test-cs?
  (define s (make-semaphore))
  (for* ([make (list (lambda () (open-input-bytes #"abcdef"))
                     (lambda ()
                       (define-values (i o) (make-pipe))
                       (write-bytes #"abcdef" o)
                       i))]
         [end (list (lambda (c t) (custodian-shutdown-all c))
                    (lambda (c t) (kill-thread t))
                    (lambda (c t) (break-thread t))
                    (lambda (c t) (thread-suspend t) (custodian-shutdown-all c)))])
    (define N 20)
    (define ports
      (for/list ([k N])
        (define c (make-custodian))
        (define p (make))
        (define t (parameterize ([current-custodian c])
                    (thread (lambda ()
                              (with-handlers ([exn:break? void])
                                (port-commit-peeked 1 (port-progress-evt p) s p))))))
        (sync (system-idle-evt))
        (test #t thread-running? t)
        (end c t)
        (thread-wait t)
        (make-weak-box p)))
    (sync (system-idle-evt))
    (for ([k 3]) (collect-garbage))
    (define alive (for/sum ([p (in-list ports)]) (if (weak-box-value p) 1 0)))
    (test #t < alive (quotient N 4)))
  ;; none of the commits completes later
  (semaphore-post s)
  (sync (system-idle-evt))
  (test #t semaphore-try-wait? s))

;; A thread made with `thread/suspend-to-kill` is only suspended when its
;; custodian is shut down; without a custodian it can be collected, and its
;; waiting commit must not retain it or the port. Resumed with a
;; benefactor, it can still complete the commit.
(when port-test-cs?
  (define s (make-semaphore))
  (define (make-port pipe?)
    (cond
      [pipe?
       (define-values (i o) (make-pipe))
       (write-bytes #"abcdef" o)
       i]
      [else (open-input-bytes #"abcdef")]))
  (define (start-commit p)
    (define c (make-custodian))
    (define result (box 'none))
    (define t (parameterize ([current-custodian c])
                (thread/suspend-to-kill
                 (lambda ()
                   (set-box! result (port-commit-peeked 1 (port-progress-evt p) s p))))))
    (sync (system-idle-evt))
    (custodian-shutdown-all c)
    (sync (system-idle-evt))
    (test #f thread-running? t)
    (values t result))
  (for ([pipe? '(#f #t)])
    (define N 20)
    (define ports
      (for/list ([k N])
        (define p (make-port pipe?))
        (start-commit p)
        (make-weak-box p)))
    (sync (system-idle-evt))
    (for ([k 3]) (collect-garbage))
    (define alive (for/sum ([p (in-list ports)]) (if (weak-box-value p) 1 0)))
    (test #t < alive (quotient N 4))
    (define p (make-port pipe?))
    (define-values (t result) (start-commit p))
    (thread-resume t (current-thread))
    (semaphore-post s)
    (test t sync/timeout 10 t)
    (test #t unbox result)
    (test (char->integer #\b) read-byte p)))

;; The same when the port stays reachable and its commits are also
;; served for a thread that keeps running: the suspended threads can
;; still be collected
(when port-test-cs?
  (for ([pipe? '(#f #t)])
    (define s (make-semaphore))
    (define p (if pipe?
                  (let-values ([(i o) (make-pipe)]) (write-bytes #"abcdef" o) i)
                  (open-input-bytes #"abcdef")))
    (define live-s (make-semaphore))
    (define live (waiting (lambda () (port-commit-peeked 1 (port-progress-evt p) live-s p))))
    (define N 20)
    (define threads
      (for/list ([k N])
        (define c (make-custodian))
        (define t (parameterize ([current-custodian c])
                    (thread/suspend-to-kill
                     (lambda () (port-commit-peeked 1 (port-progress-evt p) s p)))))
        (sync (system-idle-evt))
        (custodian-shutdown-all c)
        (make-weak-box t)))
    (sync (system-idle-evt))
    (for ([k 3]) (collect-garbage))
    (define alive (for/sum ([t (in-list threads)]) (if (weak-box-value t) 1 0)))
    (test #t < alive (quotient N 4))
    (semaphore-post live-s)
    (test #t live)
    (test (char->integer #\b) read-byte p)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; The value of a channel that is the event for a commit doesn't matter

(let ()
  (define p (open-input-bytes #"abcdef"))
  (define ch (make-channel))
  (define put (waiting (lambda () (channel-put ch #f) 'put)))
  (test #t port-commit-peeked 1 (port-progress-evt p) ch p)
  (test 'put put)
  (define get (waiting (lambda () (channel-get ch))))
  (test #t port-commit-peeked 1 (port-progress-evt p) (channel-put-evt ch #f) p)
  (test #f get)
  (test #"cdef" read-bytes 10 p))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; The other side of a channel can arrive while a commit waits, and a
;; plain `channel-get` or `channel-put` must wake the commit

(for ([make-evt (list values (lambda (ch) (channel-put-evt ch 'v)))]
      [others (list (list (lambda (ch) (channel-put ch 'v) 'done)
                          (lambda (ch) (sync (channel-put-evt ch 'v) (make-semaphore)) 'done))
                    (list (lambda (ch) (channel-get ch) 'done)
                          (lambda (ch) (sync ch (make-semaphore)) 'done)))])
  (for ([other (in-list others)])
    (define p (open-input-bytes #"abcdef"))
    (define ch (make-channel))
    (define commit (waiting (lambda ()
                              (port-commit-peeked 1 (port-progress-evt p) (make-evt ch) p))))
    (define peer (waiting (lambda () (other ch))))
    (test #t commit)
    (test 'done peer)
    (test (char->integer #\b) read-byte p)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; An impersonator's procedures for a commit's event are called without
;; the port lock and not in atomic mode; BC doesn't allow impersonators

(when port-test-cs?
  (define (use-port p)
    (test 0 file-position p)
    (sync/timeout 0.01 never-evt))
  (for ([wait? '(#f #t)])
    (define p (open-input-bytes #"abcdef"))
    (define ch (make-channel))
    (define calls 0)
    (define (peer)
      (waiting (lambda () (channel-put ch 'v) 'done)))
    (define (wrap ch get)
      (chaperone-channel ch
                         (lambda (ch) (set! calls (add1 calls)) (get) (values ch values))
                         (lambda (ch v) v)))
    ;; nested impersonators
    (define evt (wrap (wrap ch (lambda () (use-port p))) (lambda () (use-port p))))
    (define peer1 (and (not wait?) (peer)))
    (define commit (waiting (lambda ()
                              (port-commit-peeked 1 (port-progress-evt p) evt p))))
    (define peer2 (and wait? (peer)))
    (test #t commit)
    (test 'done (or peer1 peer2))
    (test 2 values calls)
    ;; an exception goes to the committing thread
    (define r
      (with-handlers ([symbol? values])
        (port-commit-peeked 1 (port-progress-evt p) (wrap ch (lambda () (raise 'oops))) p)))
    (test 'oops values r)
    (sleep)
    (test #"bcdef" read-bytes 10 p)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A waiting commit ends without a commit when the port is closed, and
;; then its event isn't chosen. In BC, the commit waits for its event.

(when port-test-cs?
  (define path (make-temporary-file "commitclose~a"))
  (call-with-output-file path #:exists 'truncate (lambda (o) (write-bytes #"abcdef" o)))
  (for* ([make (list (lambda () (open-input-bytes #"abcdef"))
                     (lambda ()
                       (define-values (i o) (make-pipe))
                       (write-bytes #"abcdef" o)
                       i)
                     (lambda () (make-limited-input-port (open-input-bytes #"abcdef") 5))
                     (lambda () (open-input-file path)))]
         [how '(close shutdown)]
         [start (list thread (lambda (thunk) (thread #:pool 'own thunk)))])
    (define c (make-custodian))
    (define p (parameterize ([current-custodian c]) (make)))
    (test (char->integer #\a) peek-byte p)
    (define evt (port-progress-evt p))
    (define s (make-semaphore))
    (define commit (waiting #:start start (lambda () (port-commit-peeked 1 evt s p))))
    (define progress (waiting #:start start (lambda () (sync evt) 'progress)))
    (cond
      [(eq? how 'close) (close-input-port p)]
      [else (custodian-shutdown-all c)])
    (cond
      [(port-closed? p)
       (test #f commit)
       (test 'progress progress)
       (semaphore-post s)
       (test #t semaphore-try-wait? s)]
      [else
       ;; the port isn't managed by a custodian
       (test 'shutdown values how)
       (semaphore-post s)
       (test #t commit)
       (test 'progress progress)]))
  (delete-file path))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A commit makes room in a pipe in the same way as a read

(let ()
  (define-values (i o) (make-pipe 4))
  (write-bytes #"abcd" o)
  (define write (waiting (lambda () (write-bytes #"efgh" o))))
  (test #"abcd" peek-bytes 4 0 i)
  (test #t port-commit-peeked 4 (port-progress-evt i) always-evt i)
  (test 4 write)
  (test #"efgh" read-bytes 4 i))

;; a peeked byte allows one more, but only until it's consumed
(for ([consume (list (lambda (n i) (read-bytes n i))
                     (lambda (n i) (port-commit-peeked n (port-progress-evt i) always-evt i)))])
  (define-values (i o) (make-pipe 4))
  (write-bytes #"abcd" o)
  (test #"abcd" peek-bytes 4 0 i)
  (consume 4 i)
  ;; a single write can take less than there is room for
  (test 4 (lambda ()
            (let loop ([n 0])
              (define k (write-bytes-avail* #"efghijkl" o))
              (if (zero? k) n (loop (+ n k))))))
  (test 4 pipe-content-length i))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When a read produces an EOF while another read makes the port use a
;; pipe, the EOF comes after the pipe's content

(for* ([evt? '(#f #t)]
       [peek? '(#f #t)])
  (define-values (i o) (make-pipe))
  (define calls 0)
  (define gos (list (make-semaphore) (make-semaphore)))
  (define (result v) (if evt? (wrap-evt always-evt (lambda (_) v)) v))
  (define p (make-input-port 'eof-after-pipe
                             (lambda (bstr)
                               (define n calls)
                               (set! calls (add1 calls))
                               (when (n . < . 2)
                                 (semaphore-wait (list-ref gos n)))
                               (case n
                                 [(0) (write-bytes #"abcd" o) (result i)]
                                 [else (result eof)]))
                             (and peek?
                                  (lambda (bstr skip progress-evt) (result eof)))
                             void))
  (when (and port-test-cs? (not peek?))
    (file-stream-buffer-mode p 'none))
  (define r1 (waiting (lambda () (read-byte p))))
  (define r2 (waiting (lambda () (read-byte p))))
  (semaphore-post (car gos))
  (define b1 (r1))
  (semaphore-post (cadr gos))
  (define b2 (r2))
  (when port-test-cs?
    (test 100 peek-byte p 1)
    (test eof peek-byte p 2))
  (define rest (for/list ([k 4]) (read-byte p)))
  (when port-test-cs?
    (test (list 97 98 99 100 eof eof) values (list* b1 b2 rest))))

;; an EOF for a peek is dropped if a read makes the port use a pipe
;; that has content at the peek's position
(when port-test-cs?
  (for* ([evt? '(#f #t)]
         [commit? '(#f #t)]
         [skip '(0 2 3)])
    (define-values (i o) (make-pipe))
    (write-bytes #"abcd" o)
    (define peeking (make-semaphore))
    (define go (make-semaphore))
    (define got-pipe? #f)
    (define (result v) (if evt? (wrap-evt always-evt (lambda (_) v)) v))
    (define p (make-input-port 'peek-eof-after-pipe
                               (lambda (bstr)
                                 (cond
                                   [got-pipe? eof]
                                   [else (set! got-pipe? #t) i]))
                               (lambda (bstr skip progress-evt)
                                 (cond
                                   [(semaphore-try-wait? peeking)
                                    (semaphore-wait go)
                                    (result eof)]
                                   [else eof]))
                               void
                               (and commit? (lambda () (port-progress-evt i)))
                               (and commit? (lambda (amt progress evt)
                                              (port-commit-peeked amt progress evt i)))))
    (semaphore-post peeking)
    (define peek (waiting (lambda () (peek-byte p skip))))
    (test (char->integer #\a) read-byte p)
    (semaphore-post go)
    (test (if (= skip 3) eof (+ (char->integer #\b) skip)) peek)
    ;; the EOF was not held back
    (when (skip . < . 3)
      (test #"bcd" peek-bytes 3 0 p)
      (test #"bcd" read-bytes 4 p))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A structure that is a pipe through a port property works as a pipe
;; result for a custom port

(let ()
  (struct in (p) #:property prop:input-port 0)
  (struct out (p) #:property prop:output-port 0)
  (define (ready v) (wrap-evt always-evt (lambda (_) v)))
  (for ([result (list values ready)])
    (let ()
      (define-values (i o) (make-pipe))
      (write-bytes #"abc" o)
      (define p (make-input-port 'in (lambda (bstr) (result (in i))) #f void))
      (test #"abc" (waiting (lambda () (read-bytes 3 p)))))
    (let ()
      (define-values (i o) (make-pipe))
      (write-bytes #"abc" o)
      (define p (make-input-port 'in
                                 (lambda (bstr) (result (in i)))
                                 (lambda (bstr skip evt) (result (in i)))
                                 void))
      (test #"bc" (waiting (lambda () (peek-bytes 2 1 p))))
      (test #"abc" (waiting (lambda () (read-bytes 3 p)))))
    (let ()
      (define-values (i o) (make-pipe))
      (define p (make-output-port 'out always-evt
                                  (lambda (bstr start end non-block? breakable?) (result (out o)))
                                  void))
      (test 3 (waiting (lambda () (write-bytes #"abc" p))))
      (test 2 (waiting (lambda () (write-bytes #"de" p))))
      (test #"abcde" read-bytes 5 i)))
  ;; the event of a write procedure can produce a pipe
  (let ()
    (define-values (i o) (make-pipe))
    (define p (make-output-port 'out always-evt
                                (lambda (bstr start end non-block? breakable?) (ready o))
                                void))
    (test 3 (waiting (lambda () (write-bytes #"abc" p))))
    (test #"abc" read-bytes 3 i)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Each result of a `get-location` procedure can be #f by itself

(for ([loc '((1 #f #f) (1 0 #f) (#f #f 5) (#f 3 #f) (#f #f #f) (4 5 6))])
  (define p (make-input-port 'loc (lambda (bstr) eof) #f void #f #f
                             (lambda () (apply values loc))))
  (port-count-lines! p)
  (test loc call-with-values (lambda () (port-next-location p)) list))
(when port-test-cs?
  (for ([loc '((#f bad 1) (#f 0 bad) (bad 0 1) (#f -1 1) (#f 0 0))])
    (define p (make-input-port 'loc (lambda (bstr) eof) #f void #f #f
                               (lambda () (apply values loc))))
    (port-count-lines! p)
    (err/rt-test (port-next-location p) exn:fail:contract?)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Counting for a special value after a pending carriage return or an
;; incomplete UTF-8 sequence

(for ([pre (list #"a\r" #"a\316" #"a\347\225" #"a")]
      [loc (list '(2 1 4) '(1 3 4) '(1 4 5) '(1 2 3))])
  (define count 0)
  (define p (make-input-port 'special
                             (lambda (bstr)
                               (define n count)
                               (set! count (add1 count))
                               (cond
                                 [(n . < . (bytes-length pre)) (bytes-set! bstr 0 (bytes-ref pre n)) 1]
                                 [(= n (bytes-length pre)) (lambda (src line col pos) 'special)]
                                 [else eof]))
                             (lambda (bstr skip evt) 0)
                             void))
  (port-count-lines! p)
  (test pre read-bytes (bytes-length pre) p)
  (test 'special read-byte-or-special p)
  (define done (waiting (lambda () (call-with-values (lambda () (port-next-location p)) list))))
  (test loc done))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Moving the position of a byte-string port past the end fills with 0
;; and keeps the content that was after the old position

(for ([size '(16 40 100 256 4096 100000)])
  (define o (open-output-bytes))
  (write-bytes #"0123456789abcdef" o)
  (file-position o 2)
  (file-position o size)
  (test size file-position o)
  (define content (bytes-append #"0123456789abcdef" (make-bytes (- size 16))))
  (test content get-output-bytes o)
  (write-bytes #"xyz" o)
  (test (bytes-append content #"xyz") get-output-bytes o)
  (file-position o 1)
  (write-bytes #"!" o)
  (test (bytes-append #"0!23456789abcdef" (make-bytes (- size 16)) #"xyz") get-output-bytes o))
(for ([i 200])
  (define o (open-output-bytes))
  (file-position o 300)
  (unless (equal? (make-bytes 300) (get-output-bytes o))
    (test 'zeros values 'other)))
;; an allocation that a custodian's limit rejects leaves the port usable
(when (and port-test-cs?
           (custodian-memory-accounting-available?))
  (define c (make-custodian))
  (custodian-limit-memory c (* 256 1024 1024))
  (define o (open-output-bytes))
  (write-bytes #"abc" o)
  (test #t exn:fail:out-of-memory?
        ((parameterize ([current-custodian c])
           (waiting (lambda () (file-position o (expt 2 40)))))))
  (test 1 (waiting (lambda () (write-bytes #"d" o))))
  (test #"abcd" get-output-bytes o))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; An event for writing is ready with an error after the port is closed

(for ([make (list (lambda ()
                    (define-values (i o) (make-pipe 4))
                    (values o (lambda () (test eof read-bytes 1 i))))
                  (lambda ()
                    (define-values (i o) (make-pipe 4))
                    (write-bytes #"abcd" o)
                    (values o (lambda () (test #"abcd" read-bytes 10 i))))
                  (lambda ()
                    (define o (open-output-bytes))
                    (values o (lambda () (test #"" get-output-bytes o)))))])
  (define-values (o check) (make))
  (define evt (write-bytes-avail-evt #"xy" o))
  (close-output-port o)
  (test #t closed-exn? ((waiting (lambda () (sync evt)))))
  (check))
(let ()
  (define-values (i o) (make-pipe 4))
  (write-bytes #"abcd" o)
  (define write (waiting (lambda () (sync (write-bytes-avail-evt #"xy" o)))))
  (close-output-port o)
  (test #t closed-exn? (write)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; When a `write-bytes*` waits, writes by other threads and the vectored
;; write must agree on the port's position

(let ([write-bytes* (namespace-variable-value 'write-bytes* #t (lambda () #f))])
  (when (and write-bytes*
             (memq (system-type) '(unix macosx))
             (file-exists? "/bin/cat"))
    (define-values (sp i o e) (subprocess #f #f #f "/bin/cat"))
    (define size (* 4 1024 1024))
    (define write (waiting (lambda ()
                             (write-bytes* (for/list ([k 4]) (make-bytes size 65)) o))))
    (test 10 write-bytes #"0123456789" o)
    (define received (waiting (lambda ()
                                (define buf (make-bytes 65536))
                                (let loop ([n 0])
                                  (define k (read-bytes-avail! buf i))
                                  (if (eof-object? k) n (loop (+ n k)))))))
    (test (* 4 size) write)
    (test (+ 10 (* 4 size)) file-position o)
    (close-output-port o)
    (test (+ 10 (* 4 size)) received)
    (subprocess-wait sp)
    (close-input-port i)
    (close-input-port e)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; The file descriptor of a closed port is not available

(let ([unsafe-port->file-descriptor
       (dynamic-require 'ffi/unsafe/port 'unsafe-port->file-descriptor)])
  (define path (make-temporary-file "fdclosed~a"))
  (struct in (p) #:property prop:input-port 0)
  (define i (open-input-file path))
  (define o (open-output-file path #:exists 'truncate))
  (when port-test-cs?
    (test (unsafe-port->file-descriptor i) unsafe-port->file-descriptor (in i)))
  (test #f not (unsafe-port->file-descriptor i))
  (test #f not (unsafe-port->file-descriptor o))
  (close-input-port i)
  (close-output-port o)
  (test #f unsafe-port->file-descriptor i)
  (test #f unsafe-port->file-descriptor o)
  (test #f unsafe-port->file-descriptor (open-input-bytes #""))
  (delete-file path))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A progress event ends a peek that waits for more input, even when no
;; input arrives; BC's peeks don't check the event while they wait

(when port-test-cs?
  (define (pipe-in)
    (define-values (i o) (make-pipe))
    (values i i o))
  (define (forward-to make)
    (lambda ()
      (define-values (i o) (make-pipe))
      (values (make i) i o)))
  (define (commit-to in)
    (lambda (n pe target) (port-commit-peeked n (port-progress-evt in) target in)))
  (define (redirect in)
    (make-input-port 'redirect in in void
                     (lambda () (port-progress-evt in))
                     (commit-to in)))
  ;; the other port doesn't know this event
  (define (redirect/own-evt in)
    (make-input-port 'redirect in in void
                     (lambda () (wrap-evt (port-progress-evt in) void))
                     (commit-to in)))
  ;; checks that the event that it gets is its own
  (define (call in)
    (make-input-port 'call
                     (lambda (bstr) (read-bytes-avail!* bstr in))
                     (lambda (bstr skip pe)
                       (define n (peek-bytes-avail!* bstr skip pe in))
                       (cond
                         [(not (eqv? n 0)) n]
                         [(and pe (sync/timeout 0 pe)) #f]
                         [else (wrap-evt (peek-bytes-evt 1 skip #f in) (lambda (v) 0))]))
                     void
                     (lambda () (port-progress-evt in))
                     (commit-to in)))
  (for* ([make (in-list (list pipe-in
                              (forward-to redirect)
                              (forward-to redirect/own-evt)
                              (forward-to call)
                              (forward-to (lambda (in) (redirect (call in))))
                              (forward-to (lambda (in) (redirect/own-evt (call in))))
                              (forward-to (lambda (in) (redirect (redirect (call in)))))))]
         [peek (in-list (list (lambda (skip pe in)
                                (peek-bytes-avail! (make-bytes 4) skip pe in))
                              (lambda (skip pe in)
                                (peek-bytes-avail!/enable-break (make-bytes 4) skip pe in))
                              (lambda (skip pe in)
                                (peek-byte-or-special in skip pe))))]
         [progress (in-list (list (lambda (in inner) (read-byte in))
                                  (lambda (in inner) (read-byte inner))
                                  (lambda (in inner)
                                    (port-commit-peeked 1 (port-progress-evt inner) always-evt inner))
                                  (lambda (in inner) (close-input-port inner))))])
    (define-values (in inner out) (make))
    (write-bytes #"ab" out)
    (define pe (port-progress-evt in))
    (test #t exact-positive-integer? (peek 1 pe in))
    (define get (waiting (lambda () (peek 2 pe in))))
    (progress in inner)
    (test 0 get)
    (test 0 peek 0 pe in)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(report-errs)
