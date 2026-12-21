#lang racket/base
;; Copies between two streams until both directions have ended.

(require "../../sock/util/interface.rkt")

(provide relay-streams
         relay-listener)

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

;; For each stream that the listener accepts, gets the other side with connect: ssh-stream -> ssh-stream, and
;; relays, in a thread of its own. Returns when the listener is closed; run it in a thread.
(define (relay-listener listener connect [log void] #:linger [linger 10])
  (let loop ()
    (define closed (ssh-listener-closed-evt listener))
    (define s (with-handlers ([exn:fail? values]) (sync (ssh-listener-accept-evt listener) (handle-evt closed (lambda (_) #f)))))
    (cond
      [(ssh-stream? s)
       (thread (lambda ()
                 (define other (with-handlers ([exn:fail? (lambda (e) (log (exn-message e)) #f)]) (connect s)))
                 (if other (relay-streams s other log #:linger linger) ((ssh-stream-abandon s)))))
       (loop)]
      ;; one connection is lost, or descriptors are short; the listener goes on
      [(and s (not (sync/timeout 0.1 closed))) (log (exn-message s)) (loop)])))
