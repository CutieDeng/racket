#lang racket/base
;; Copies between two streams until both directions have ended.

(require ffi/unsafe/custodian
         "../../sock/util/interface.rkt")

(provide relay-streams
         relay-listener
         start-relay-listener)

;; returns when both sides are closed. The end of one direction is passed on as EOF; an error on either
;; side closes both. When one side is closed altogether, as an SSH channel can be, what came from it still goes to the
;; other, and then that is closed, too; it is given up when the other takes nothing for `linger` seconds.
;; log: string -> void
(define (relay-streams a b [log void] #:linger [linger 10])
  (define failed (make-semaphore 0))
  (define finished '())                 ; output ports closed here
  ;; moved: box, counts what was passed on
  (define (copy from to moved)
    (thread (lambda ()
              (with-handlers ([exn:fail? (lambda (e) (log (exn-message e)) (semaphore-post failed))])
                (define buf (make-bytes 65536))
                (let loop ()
                  (define n (read-bytes-avail! buf (ssh-stream-in from)))
                  (unless (eof-object? n)
                    ;; in parts, to see that a slow reader is still reading
                    (let write ([start 0])
                      (when (< start n)
                        (define k (write-bytes-avail buf (ssh-stream-out to) start n))
                        (set-box! moved (+ k (unbox moved)))
                        (write (+ start k))))
                    (loop)))
                (set! finished (cons (ssh-stream-out to) finished))
                (close-output-port (ssh-stream-out to))))))
  ;; ready when somebody else has closed the output of s
  (define (gone-evt s)
    (define gone (make-semaphore 0))
    (thread (lambda () (sync (port-closed-evt (ssh-stream-out s))) (unless (memq (ssh-stream-out s) finished) (semaphore-post gone))))
    (semaphore-peek-evt gone))
  (define cust (make-custodian))
  (define to-a (box 0)) (define to-b (box 0))
  (define ended? #f)
  (dynamic-wind
   void
   (lambda ()
     (define-values (a->b b->a a-gone b-gone) (parameterize ([current-custodian cust]) (values (copy a b to-b) (copy b a to-a) (gone-evt a) (gone-evt b))))
     (define error (semaphore-peek-evt failed))
     (define ((rest-of t moved) _)
       (let loop ([seen (unbox moved)])
         (cond [(sync/timeout linger t) #t]
               [(= seen (unbox moved)) (log (format "relay: the reader took nothing for ~a s; the rest is dropped" linger)) #f]
               [else (loop (unbox moved))])))
     ;; -> whether everything that came was passed on
     (define all?
       (sync (handle-evt error (lambda (_) #f))
             (handle-evt a-gone (rest-of a->b to-b)) (handle-evt b-gone (rest-of b->a to-a))
             (handle-evt a->b (lambda (_) (sync (handle-evt error (lambda (_) #f)) (handle-evt b->a (lambda (_) #t)) (handle-evt a-gone (lambda (_) #t)))))
             (handle-evt b->a (lambda (_) (sync (handle-evt error (lambda (_) #f)) (handle-evt a->b (lambda (_) #t)) (handle-evt b-gone (lambda (_) #t)))))))
     (set! ended? (and all? (not (sync/timeout 0 error)))))
   (lambda ()
     (custodian-shutdown-all cust)
     (for ([s (list a b)]) (with-handlers ([exn:fail? (lambda (e) (log (exn-message e)))]) ((if ended? (ssh-stream-close s) (ssh-stream-abandon s))))))))

;; For each stream that the listener accepts, gets the other side with connect: ssh-stream -> ssh-stream, and relays, in
;; the background -> an event that is ready when no more are accepted: once the listener is closed, or the current
;; custodian is shut down, which closes the listener, too.
;; places: semaphore with one post for each stream that may be relayed at once, which other listeners may share, or #f; a
;; stream without a place waits, and the listener accepts no more until it has one
;;
;; That custodian may be shut down at any time, while the places and the streams' channels belong to a connection that goes
;; on. So the threads that hold a stream or a place are outside of it: they accept, connect, and at the end, however it
;; comes, give up both sides and give back the place. Of the application they run only the listener's own event and close;
;; log, and the copying, run in threads of the custodian.
(define (start-relay-listener listener connect [log void] #:linger [linger 10] #:places [places #f])
  (define cust (current-custodian))
  (define closed (ssh-listener-closed-evt listener))
  (define shut (make-semaphore 0))      ; posted when the custodian is shut down
  (define stopped (choice-evt closed (semaphore-peek-evt shut)))
  (define stopped->false (wrap-evt stopped (lambda (_) #f)))
  (define (text e) (if (exn? e) (exn-message e) (format "raised ~e" e)))
  ;; runs proc in a thread that the custodian ends -> once that is over
  (define (inside proc)
    (with-handlers ([exn:fail? void]) (void (sync (parameterize ([current-custodian cust]) (thread proc))))))
  (define (serve s settled)
    (define place? (or (not places) (sync (wrap-evt places (lambda (_) #t)) stopped->false)))
    (semaphore-post settled)
    (define other
      (and place?
           (with-handlers ([(lambda (e) #t) (lambda (e) (inside (lambda () (log (text e)))) #f)])
             (parameterize ([current-custodian cust]) (connect s)))))
    (define done? #f)
    (when other (inside (lambda () (relay-streams s other log #:linger linger) (set! done? #t))))
    (unless done?
      (for ([x (list s other)] #:when x) (with-handlers ([exn:fail? void]) ((ssh-stream-abandon x)))))
    (when (and places place?) (semaphore-post places)))
  (define (accept)
    (define registration (register-custodian-shutdown shut semaphore-post cust))
    (unless registration (semaphore-post shut))
    (let loop ()
      ;; a stream, the text of an exception, or #f
      (define s (with-handlers ([(lambda (e) #t) text]) (parameterize ([current-custodian cust]) (sync (ssh-listener-accept-evt listener) stopped->false))))
      (cond
        [(ssh-stream? s)
         (define settled (make-semaphore 0))
         (thread (lambda () (serve s settled)))
         (semaphore-wait settled)
         (loop)]
        ;; one connection is lost, or descriptors are short; the listener goes on
        [(and s (not (sync/timeout 0.1 stopped))) (inside (lambda () (log s))) (loop)]))
    (unregister-custodian-shutdown shut registration)
    (unless (sync/timeout 0 closed) (with-handlers ([exn:fail? void]) ((ssh-listener-close listener)))))
  (parameterize ([current-custodian outside]) (thread accept)))
(define outside (make-custodian-at-root))

;; The same, but returns when no more are accepted; run it in a thread.
(define (relay-listener listener connect [log void] #:linger [linger 10] #:places [places #f])
  (void (sync (start-relay-listener listener connect log #:linger linger #:places places))))
