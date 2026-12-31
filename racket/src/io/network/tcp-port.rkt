#lang racket/base
(require "../common/check.rkt"
         "../common/class.rkt"
         "../host/rktio.rkt"
         "../port/port.rkt"
         "../port/close.rkt"
         "../port/input-port.rkt"
         "../port/output-port.rkt"
         "../port/lock.rkt"
         "../port/fd-port.rkt"
         "../port/file-stream.rkt"
         "../port/check.rkt"
         "error.rkt")

(provide open-input-output-tcp
         tcp-port?
         tcp-abandon-port
         tcp-port-skip-waiting-read!
         tcp-port-skips-waiting-read?)

(class tcp-input-port #:extends fd-input-port
  #:field
  [abandon? #f]
  #:override
  [on-close
   ;; with lock held, in rktio and rktio-sleep-relevant mode
   (lambda ()
     (unless abandon?
       (rktio_socket_shutdown rktio fd RKTIO_SHUTDOWN_READ)))]
  [raise-read-error
   (lambda (n)
     (raise-network-error #f n "error reading from stream port"))]
  #:property
  [prop:file-stream #f]
  [prop:fd-place-message-opener (lambda (fd name)
                                  (make-tcp-input-port fd name))])

;; with custodian lock
(define (make-tcp-input-port fd name
                             #:custodian [custodian (current-custodian)]
                             #:fd-refcount [fd-refcount (box 1)]
                             #:wait-mode [wait-mode 'read])
  (finish-fd-input-port
   (new tcp-input-port
        #:field
        [name name]
        [fd fd]
        [fd-refcount fd-refcount]
        [wait-mode wait-mode])
   #:custodian custodian))

(class tcp-output-port #:extends fd-output-port
  #:field
  [abandon? #f]
  #:override
  [on-close
   ;; with lock held, in rktio and rktio-sleep-relevant mode
   (lambda ()
     (unless abandon?
       (rktio_socket_shutdown rktio fd RKTIO_SHUTDOWN_WRITE)))]
  [raise-write-error
   (lambda (n)
     (raise-network-error #f n "error writing to stream port"))]
  [buffer-mode
   ;; with lock held and in atomic mode
   (case-lambda
     [() buffer-mode]
     [(mode)
      (set! buffer-mode mode)
      (rktioly
       (rktio_tcp_nodelay rktio fd (eq? mode 'block)))])]
  #:property
  [prop:file-stream #f]
  [prop:fd-place-message-opener (lambda (fd name)
                                  (make-tcp-output-port fd name))])

;; in uninterrupted mode or with custodian lock
(define (make-tcp-output-port fd name
                              #:custodian [custodian (current-custodian)]
                              #:fd-refcount [fd-refcount (box 1)])
  (finish-fd-output-port
   (new tcp-output-port
        #:field
        [name name]
        [fd fd]
        [fd-refcount fd-refcount]
        [buffer-mode 'block])
   #:custodian custodian
   #:plumber #f))

;; ----------------------------------------

;; in rktio mode or with custodian lock
;; When `close?` is #f, closing the ports doesn't close the fd, so the
;; fd's owner can close it while it's still registered with the OS;
;; don't keep it registered between waits in that case. Also, the OS's
;; report for a kept registration implies that a short read has taken all
;; input, but that's true only for TCP; a read from another kind of
;; socket can stop at the end of a message. So, use a true `tcp?` only
;; when `fd` is known to be a TCP socket
(define (open-input-output-tcp fd name
                               #:close? [close? #t]
                               #:tcp? [tcp? #t]
                               #:custodian [custodian (current-custodian)])
  (define refcount (box (if close? 2 3)))
  (values
   (make-tcp-input-port fd name
                        #:fd-refcount refcount
                        #:custodian custodian
                        #:wait-mode (if (and close? tcp?) 'read-kept 'read))
   (make-tcp-output-port fd name
                         #:fd-refcount refcount
                         #:custodian custodian)))

(define/who (tcp-port? p)
  (define cp (or (->core-input-port p #:default #f)
                 (->core-output-port p #:default #f)))
  (or (tcp-input-port? cp)
      (tcp-output-port? cp)))

;; The two halves of a TCP connection share one descriptor, and the skip
;; is the descriptor's, so either half sets it and either half reads it
;; back. What reads back is what was asked for: the skip itself happens
;; only where the OS reports input with an event queue and only for a
;; socket whose read registration is kept.
(define (->core-tcp-port who p)
  (define cp (or (->core-input-port p #:default #f)
                 (->core-output-port p #:default #f)))
  (unless (or (tcp-input-port? cp) (tcp-output-port? cp))
    (raise-argument-error who "tcp-port?" p))
  cp)

(define/who (tcp-port-skip-waiting-read! p on?)
  (define cp (->core-tcp-port who p))
  (with-lock cp
    (check-not-closed who cp)
    (rktioly
     (rktio_socket_set_read_skip rktio (fd-port-fd cp) (and on? #t))))
  (void))

(define/who (tcp-port-skips-waiting-read? p)
  (define cp (->core-tcp-port who p))
  (with-lock cp
    (check-not-closed who cp)
    (rktioly
     (rktio_socket_read_skip rktio (fd-port-fd cp)))))

(define/who (tcp-abandon-port p)
  (define cp (or (->core-input-port p #:default #f)
                 (->core-output-port p #:default #f)))
  (cond
    [(tcp-input-port? cp)
     (set-tcp-input-port-abandon?! cp #t)
     (close-port cp)]
    [(tcp-output-port? cp)
     (set-tcp-output-port-abandon?! cp #t)
     (close-port cp)]))
