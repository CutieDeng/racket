#lang racket/base
(require racket/fixnum
         "../common/class.rkt"
         "../common/check.rkt"
         "../host/rktio.rkt"
         "../host/error.rkt"
         "../host/thread.rkt"
         "../host/pthread.rkt"
         "../sandman/main.rkt"
         "../sandman/ltps.rkt"
         "../file/error.rkt"
         "port.rkt"
         "input-port.rkt"
         "output-port.rkt"
         "lock.rkt"
         "peek-via-read-port.rkt"
         "file-stream.rkt"
         "file-truncate.rkt"
         "buffer-mode.rkt"
         "close.rkt"
         "count.rkt"
         "check.rkt"
         "../error/message.rkt"
         "../error/value-string.rkt")

(provide (struct-out fd-input-port)
         open-input-fd
         finish-fd-input-port
         (struct-out fd-output-port)
         open-output-fd
         finish-fd-output-port
         fd-output-port-write-bytes-list!
         terminal-port?
         port-waiting-peer?
         fd-port-fd
         prop:fd-place-message-opener)

;; in rktio and rktio-sleep-relevant mode; returns an rktio error if
;; closing the fd failed, #f otherwise
(define (fd-close fd fd-refcount)
  (set-box! fd-refcount (sub1 (unbox fd-refcount)))
  (cond
    [(zero? (unbox fd-refcount))
     (fd-semaphore-update!* fd 'remove)
     (define v (rktio_close rktio fd))
     (and (rktio-error? v) v)]
    [else #f]))

;; lock on `p` held, not in rktio mode; `close` has finished
;; everything else, so the port is closed even though closing its fd
;; failed: the close is not retried, an output port has dropped its
;; buffer, and the fd number may already belong to another open
(define (raise-close-error p v)
  (set-closed-state! p)
  (port-unlock p)
  (raise-rktio-error #f v "error closing stream port"))

;; ----------------------------------------

(class fd-input-port #:extends peek-via-read-input-port
  #:field
  [fd #f]
  [fd-refcount (box 1)] ; rktio-sleep-relevant mode serves as a lock for a refcount
  [custodian-reference #f]
  [is-converted #f]
  [wait-mode 'read] ; 'read or 'read-kept, see `fd-semaphore-update!`
  [waiter #f] ; #f or an `fd-waiter`, see `fd-input-wait-evt`
  [polled-box #f] ; #f or a box shared with `fd-evt`s, see `fd-input-wait-evt`
  
  #:public
  [on-close (lambda () (void))] ; lock held, in rktio and rktio-sleep-relevant mode
  [raise-read-error (lambda (n)
                      (raise-filesystem-error #f n "error reading from stream port"))]

  #:override
  [read-in/inner
   (lambda (dest-bstr start end copy? to-buffer? will-wait?)
     ;; avoiding rktio mode here, so use only atomic operations
     (define n
       (cond
         [(and to-buffer?
               (rktio_fd_is_text_converted rktio fd))
          ;; need to keep track of whether any bytes in the buffer were converted
          (when (or (not is-converted)
                    ((bytes-length is-converted) . < . end))
            (define new-is-converted (make-bytes end))
            (when is-converted
              (bytes-copy! new-is-converted 0 is-converted))
            (set! is-converted new-is-converted))
          (rktio_read_converted_in_r rktio fd dest-bstr start end is-converted start)]
         [will-wait?
          ;; may return 0 without looking when only an event that ends
          ;; the wait below can tell that there's more input
          (rktio_read_in_or_wait_r rktio fd dest-bstr start end)]
         [else
          (rktio_read_in_r rktio fd dest-bstr start end)]))
     (cond
       [(rktio-error? n)
        (port-unlock this)
        (send fd-input-port this raise-read-error n)]
       [(eqv? n 0) (fd-input-wait-evt this)]
       [else
        (when to-buffer?
          ;; other threads can no longer see this input through `fd`;
          ;; usually, only a signaled waiter is left from the wait for
          ;; this input
          (cond
            [(or polled-box
                 (and waiter (not (fd-waiter-signaled? waiter))))
             (start-rktio-sleep-relevant)
             (wake-fd-input-waiters! this)
             (end-rktio-sleep-relevant)]
            [waiter (set! waiter #f)]))
        (if (eqv? n RKTIO_READ_EOF) eof n)]))]

  [byte-ready/inner
   (lambda (work-done!)
     (cond
       [(poll-ready? (rktio_poll_read_ready_r rktio fd))
        #t]
       [else (fd-input-wait-evt this)]))]

  [close
   (lambda ()
     (start-rktio)
     (start-rktio-sleep-relevant)
     (unsafe-uninterruptible-custodian-lock-acquire)
     ;; ---
     (send fd-input-port this on-close)
     (wake-fd-input-waiters! this)
     (define err (fd-close fd fd-refcount))
     (unsafe-custodian-unregister this custodian-reference)
     ;; ---
     (unsafe-uninterruptible-custodian-lock-release)
     (end-rktio-sleep-relevant)
     (close-peek-buffer)
     (end-rktio)
     (when err (raise-close-error this err)))]

  [file-position
   (case-lambda
     [()
      (define pos (get-file-position fd))
      (and pos (buffer-adjust-pos pos is-converted))]
     [(pos)
      (purge-buffer)
      (set-file-position fd pos this)])]

  #:property
  [prop:file-stream (lambda (p) (fd-input-port-fd p))]
  [prop:place-message (lambda (port)
                        (lambda ()
                          (fd-port->place-message port)))])

;; ----------------------------------------

;; with lock held
;; Returns an event or semaphore to wait until `p` may have input. The OS
;; reports only input that is still in the fd, so it doesn't end the wait
;; when another thread has moved the input from the fd to the port's
;; buffer, and it may not end the wait when another thread has closed the
;; port (when the fd stays open for an output port). Those actions use
;; `wake-fd-input-waiters!`, which needs to know what threads wait for:
;;  * `waiter` is for the OS-level table behind `fd-semaphore-update!`;
;;    if it's not signaled, then threads may be waiting for its semaphore
;;  * `polled-box` is for threads that poll the fd, because that table is
;;    not available for it (always the case on Windows); setting the
;;    content of the box ends their wait
(define (fd-input-wait-evt p)
  (define fd (fd-input-port-fd p))
  (define w (fd-waiter-update! fd (fd-input-port-wait-mode p)))
  (cond
    [w
     (set-fd-input-port-waiter! p w)
     (fd-waiter-sema w)]
    [else
     (fd-evt fd RKTIO_POLL_READ (fd-input-port-fd-refcount p)
             (or (fd-input-port-polled-box p)
                 (let ([b (box #f)])
                   (set-fd-input-port-polled-box! p b)
                   b)))]))

;; with lock held and in rktio-sleep-relevant mode, where the latter
;; wakes up the scheduler if it's sleeping while a parallel thread is here
(define (wake-fd-input-waiters! p)
  (define w (fd-input-port-waiter p))
  (when w
    ;; the check is reliable here, because a waiter is signaled in
    ;; rktio-sleep-relevant mode; a 'remove signals the waiter, and the
    ;; next wait registers the fd again
    (unless (fd-waiter-signaled? w)
      (fd-semaphore-update!* (fd-input-port-fd p) 'remove))
    (set-fd-input-port-waiter! p #f))
  (define b (fd-input-port-polled-box p))
  (when b
    (set-box! b #t)
    (set-fd-input-port-polled-box! p #f)))

;; ----------------------------------------

;; in uninterrupted mode or with custodian lock
;; current custodian must not be shut down
(define (open-input-fd fd name
                       #:fd-refcount [fd-refcount (box 1)]
                       #:custodian [cust (current-custodian)])
  (finish-fd-input-port
   (new fd-input-port
        #:field
        [name name]
        [fd fd]
        [fd-refcount fd-refcount])
   #:custodian cust))

;; in uninterrupted mode or with custodian lock
;; current custodian must not be shut down
(define (finish-fd-input-port p
                              #:custodian [cust (current-custodian)])
  (define fd (fd-input-port-fd p))
  (define fd-refcount (fd-input-port-fd-refcount p))
  (set-fd-input-port-custodian-reference! p (register-fd-close cust fd fd-refcount #f p))
  (finish-port/count p))

;; ----------------------------------------

(class fd-output-port #:extends core-output-port
  #:field
  [fd fd]
  [fd-refcount (box 1)] ; rktio mode serves as a lock for a refcount
  [bstr (make-bytes 4096)]
  [start-pos 0]
  [end-pos 0]
  [flush-handle #f]
  [buffer-mode 'block]
  [custodian-reference #f]
  [closed-box (box #f)] ; shared with the port's `fd-evt`; set to #t when the port is closed

  #:static
  [fast-mode!
   (lambda (amt) ; amt = not yet added to `offset`
     ;; `bstr` is #f if the port was closed while a line-mode write
     ;; waited in `flush-buffer-fully-if-newline`
     (when (and bstr (eq? buffer-mode 'block))
       (define b buffer)
       (define e end-pos)
       (set-direct-bstr! b bstr)
       (set-direct-pos! b e)
       (set-direct-end! b (bytes-length bstr))
       (define o offset)
       (when o
         (set! offset (- (+ o amt) e)))))]

  [slow-mode!
   (lambda ()
     (define b buffer)
     (when (direct-bstr b)
       (set-direct-bstr! b #f)
       (define pos (direct-pos b))
       (set! end-pos pos)
       (define o offset)
       (when o
         (set! offset (+ o pos)))
       (set-direct-pos! b (direct-end b))))]

  #:public
  [on-close (lambda () (void))]
  [raise-write-error
   (lambda (n)
     (raise-filesystem-error #f n "error writing to stream port"))]

  ;; Blocking scatter/gather write of a list of byte strings. Called with
  ;; the port lock held (via `with-lock`); flushes the pending buffer first
  ;; to preserve order, then writes all slices with a single `rktio_writev`
  ;; per attempt (zero-copy: slices are pinned, not concatenated), resuming
  ;; byte-granularly across partial writes and waiting on the write-ready
  ;; event when it would block. Mirrors `flush-buffer-fully`'s lock discipline:
  ;; may temporarily release the lock, and unlocks itself before escaping on
  ;; error (since `with-lock` uses `begin0`, not `dynamic-wind`). The port
  ;; can be closed before the call or while the lock is released; both
  ;; raise the same error as other writes, and bytes written so far are
  ;; counted as each `rktio_writev` returns.
  [write-bytes-list-fully
   (lambda (who bstrs)
     ;; lock held; a port without a buffer is closed (`close` marks
     ;; the port closed also when closing its fd fails), but its fd
     ;; must not be used either way, so check both
     (define (check-open)
       (check-not-closed who this)
       (unless bstr
         (port-unlock this)
         (raise (exn:fail
                 (error-message->string
                  who
                  (string-append "output port is closed\n"
                                 "  output port: " (error-value->string this)))
                 (current-continuation-marks)))))
     (slow-mode!)
     (check-open)
     (flush-buffer-fully #f)
     (check-open)
     (let loop ([rem (for/list ([b (in-list bstrs)]
                                #:unless (fx= 0 (bytes-length b)))
                       (vector b 0 (bytes-length b)))])
       (unless (null? rem)
         (define n (rktio_writev_pinned
                    rktio fd
                    (list->vector (map (lambda (t) (vector-ref t 0)) rem))
                    (list->vector (map (lambda (t) (vector-ref t 1)) rem))
                    (list->vector (map (lambda (t) (vector-ref t 2)) rem))))
         (cond
           [(rktio-error? n)
            (port-unlock this)
            (send fd-output-port this raise-write-error n)]
           [(eqv? n 0)
            ;; would block: release lock, wait for write-ready, retry
            (port-unlock this)
            (sync evt)
            (port-lock this)
            (check-open)
            ;; another thread may have switched to fast mode meanwhile
            (slow-mode!)
            (loop rem)]
           [else
            ;; account for the written bytes: advance the port's offset
            ;; and, if line counting is on, update line/column
            (count-slices! this rem n)
            (loop (advance-slices rem n))]))))]

  #:private
  ;; lock held
  ;; Returns `#t` if the buffer is already or successfully flushed
  [flush-buffer
   (lambda (no-escape?)
     ;; avoiding rktio mode here, so use only atomic rktio operations
     (slow-mode!)
     (cond
       [(not (fx= start-pos end-pos))
        (define n (rktio_write_in_r rktio fd bstr start-pos end-pos))
        (cond
          [(rktio-error? n)
           ;; Discard buffer content before reporting the error. This
           ;; isn't the obviously right choice, but otherwise a future
           ;; flush attempt (including one triggered by trying to
           ;; close the port or one triggered by a plumber) will
           ;; likely just fail again, which is probably worse than
           ;; dropping bytes.
           (set! start-pos 0)
           (set! end-pos 0)
           (cond
             [no-escape?
              (lambda () (send fd-output-port this raise-write-error n))]
             [else
              (port-unlock this)
              (send fd-output-port this raise-write-error n)])]
          [(fx= n 0)
           #f]
          [else
           (define new-start-pos (fx+ start-pos n))
           (cond
             [(fx= new-start-pos end-pos)
              (set! start-pos 0)
              (set! end-pos 0)
              #t]
             [else
              (set! start-pos new-start-pos)
              #f])])]
       [else #t]))]

  ;; lock held, but may leave it temporarily
  [flush-buffer-fully
   (lambda (enable-break?)
     (let loop ()
       (unless (flush-buffer #f)
         (port-unlock this)
         (if enable-break?
             (sync/enable-break evt)
             (sync evt))
         (port-lock this)
         (when bstr ; in case it was closed
           (loop)))))]

  ;; lock held, but may leave it temporarily
  [flush-buffer-fully-if-newline
   (lambda (src-bstr src-start src-end enable-break?)
     (for ([b (in-bytes src-bstr src-start src-end)])
       (define newline? (or (eqv? b (char->integer #\newline))
                            (eqv? b (char->integer #\return))))
       (when newline? (flush-buffer-fully enable-break?))
       #:break newline?
       (void)))]

  ;; lock held, but may leave it temporarily
  [flush-rktio-buffer-fully
   (lambda ()
     (unless (rktio-flushed?)
       (port-unlock this)
       (sync (rktio-fd-flushed-evt this))
       (port-lock this)
       (flush-rktio-buffer-fully)))]

  #:static
  [flush-buffer/external
   (lambda ()
     (flush-buffer-fully #f))]

  ;; lock held, in rktio and rktio-sleep-relevant mode; called when a
  ;; custodian closes the port. Dropping the buffer is how the methods
  ;; that can leave the lock (`flush-buffer-fully`, `close`, ...) see
  ;; the close when they get the lock back; otherwise they would write
  ;; the buffer through, and later close, an fd that is already freed
  ;; and whose number may belong to an unrelated open by then
  [drop-buffer!
   (lambda ()
     (slow-mode!)
     (set! bstr #f)
     (set! start-pos 0)
     (set! end-pos 0))]

  ;; with port lock held, not necessarily in rktio
  [rktio-flushed?
   (lambda ()
     (or (not bstr)
         (rktio_poll_write_flushed_r rktio fd)))]

  #:override
  ;; lock held
  [write-out
   (lambda (src-bstr src-start src-end nonbuffer/nonblock? enable-break? copy? no-escape?)
     (slow-mode!)
     (cond
       [(not bstr)
        ;; closed after the caller's closed check: a write evt made
        ;; before the port was closed and synced after; `fd` is closed
        ;; and its number may belong to another open by now
        (define (raise-closed)
          (raise (exn:fail
                  (error-message->string
                   #f
                   (string-append "output port is closed\n"
                                  "  output port: " (error-value->string this)))
                  (current-continuation-marks))))
        (cond
          [no-escape? raise-closed]
          [else
           (port-unlock this)
           (raise-closed)])]
       [(fx= src-start src-end)
        ;; Flush request
        (or (let ([r (flush-buffer no-escape?)])
              (and r
                   (if (procedure? r)
                       r ; possible result in `no-escape?` mode
                       0)))
            (wrap-evt evt (lambda (v) #f)))]
       [(and (not (eq? buffer-mode 'none))
             (not nonbuffer/nonblock?)
             (fx< end-pos (bytes-length bstr)))
        (define amt (fxmin (fx- src-end src-start) (fx- (bytes-length bstr) end-pos)))
        (bytes-copy! bstr end-pos src-bstr src-start (fx+ src-start amt))
        (set! end-pos (fx+ end-pos amt))
        (when (eq? buffer-mode 'line)
          ;; can temporarily leave port lock:
          (flush-buffer-fully-if-newline src-bstr src-start src-end enable-break?))
        (fast-mode! amt)
        amt]
       [(let ([r (flush-buffer no-escape?)])
          (cond
            [(procedure? r) r] ; possible result in `no-escape?` mode
            [r #f]
            [else (wrap-evt evt (lambda (v) #f))]))
        => values]
       [else
        (define n (rktio_write_in_r rktio fd src-bstr src-start src-end))
        (cond
          [(rktio-error? n)
           (cond
             [no-escape?
              (lambda () (send fd-output-port this raise-write-error n))]
             [else
              (port-unlock this)
              (send fd-output-port this raise-write-error n)])]
          [(fx= n 0) (wrap-evt evt (lambda (v) #f))]
          [else n])]))]

  [get-write-evt
   (get-write-evt-via-write-out (lambda (out v bstr start)
                                  (port-count! out v bstr start)))]

  ;; lock held
  [close
   (lambda ()
     (flush-buffer-fully #f) ; can temporarily leave lock
     (flush-rktio-buffer-fully) ; can temporarily leave lock
     (when bstr ; <- in case a concurrent close succeeded
       (start-rktio)
       (start-rktio-sleep-relevant)
       (unsafe-uninterruptible-custodian-lock-acquire)
       ;; --
       (send fd-output-port this on-close)
       (when flush-handle
         (plumber-flush-handle-remove! flush-handle))
       (set! bstr #f)
       (wake-fd-output-waiters! this)
       (define err (fd-close fd fd-refcount))
       (unsafe-custodian-unregister this custodian-reference)
       ;; --
       (unsafe-uninterruptible-custodian-lock-release)
       (end-rktio-sleep-relevant)
       (end-rktio)
       (when err (raise-close-error this err))))]

  ;; lock held
  [file-position
   (case-lambda
     [()
      (define pos (get-file-position fd))
      (define b buffer)
      (and pos (+ pos (fx- (if (direct-bstr b) (direct-pos b) end-pos) start-pos)))]
     [(pos)
      (flush-buffer-fully #f)
      ;; flushing can leave port lock, so make sure the
      ;; port is still open before continuing
      (unless bstr
        (check-not-closed 'file-position this))
      (set-file-position fd pos this)])]

  ;; lock held
  [buffer-mode
   (case-lambda
     [() buffer-mode]
     [(mode) (set! buffer-mode mode)])]

  #:property
  [prop:file-stream (lambda (p) (fd-output-port-fd p))]
  [prop:file-truncate (lambda (p pos)
                        ;; lock held and *not* in rktio mode
                        (send fd-output-port p flush-buffer/external)
                        ;; flushing can leave the port lock, and a custodian
                        ;; may have closed the port and its fd meanwhile
                        (check-not-closed 'file-truncate p)
                        (define result
                          (rktioly
                           (rktio_set_file_size rktio
                                                (fd-output-port-fd p)
                                                pos)))
                        (when (rktio-error? result)
                          (port-unlock p)
                          (raise-rktio-error 'file-truncate result  "error setting file size")))]
  [prop:place-message (lambda (port)
                        (lambda ()
                          (fd-port->place-message port)))])

;; ----------------------------------------

;; with lock held and in rktio-sleep-relevant mode
;; Ends every wait for `p` to accept output. That's needed when the fd
;; stays open for an input port, since the OS then has nothing to report.
;; A 'remove also signals threads that wait for input from the same fd,
;; but they check again whether there is input
(define (wake-fd-output-waiters! p)
  (set-box! (fd-output-port-closed-box p) #t)
  (define fd (fd-output-port-fd p))
  (when (fd-semaphore-update!* fd 'check-write)
    (fd-semaphore-update!* fd 'remove)))

;; ----------------------------------------

;; in atomic mode or with custodian lock
;; current custodian must not be shut down
(define (open-output-fd fd name
                        #:is-terminal? is-terminal?
                        #:buffer-mode [buffer-mode 'infer]
                        #:fd-refcount [fd-refcount (box 1)]
                        #:plumber [plumber (current-plumber)]
                        #:custodian [cust (current-custodian)])
  (finish-fd-output-port
   (new fd-output-port
        #:field
        [name name]
        [fd fd]
        [fd-refcount fd-refcount]
        [buffer-mode
         (if (eq? buffer-mode 'infer)
             (if is-terminal?
                 'line
                 'block)
             buffer-mode)])
   #:plumber plumber
   #:custodian cust))

;; Count `n` written bytes from the start of a remaining-slices list for
;; the port's position and line counting. Each slice is a
;; (vector bstr start end).
(define (count-slices! p rem n)
  (unless (or (eqv? n 0) (null? rem))
    (define t (car rem))
    (define start (vector-ref t 1))
    (define amt (fxmin n (fx- (vector-ref t 2) start)))
    (port-count! p amt (vector-ref t 0) start)
    (count-slices! p (cdr rem) (fx- n amt))))

;; Advance a remaining-slices list past `n` written bytes (byte-granular):
;; drop whole slices whose length is <= remaining, and advance the start of
;; the slice that straddles the boundary.
(define (advance-slices rem n)
  (cond
    [(eqv? n 0) rem]
    [(null? rem) '()]
    [else
     (define t (car rem))
     (define len (fx- (vector-ref t 2) (vector-ref t 1)))
     (if (fx>= n len)
         (advance-slices (cdr rem) (fx- n len))
         (cons (vector (vector-ref t 0) (fx+ (vector-ref t 1) n) (vector-ref t 2))
               (cdr rem)))]))

;; Public entry: scatter/gather write `bstrs` (a list of byte strings) to an
;; fd-output-port, taking the port lock for the duration.
(define (fd-output-port-write-bytes-list! who out bstrs)
  (with-lock out
    (send fd-output-port out write-bytes-list-fully who bstrs)))

;; in atomic mode or with custodian lock
;; current custodian must not be shut down
(define (finish-fd-output-port p
                               #:plumber [plumber (current-plumber)]
                               #:custodian [cust (current-custodian)])
  (define fd (fd-output-port-fd p))
  (define fd-refcount (fd-output-port-fd-refcount p))
  (define evt (fd-evt fd RKTIO_POLL_WRITE fd-refcount (fd-output-port-closed-box p)))
  (define flush-handle (and plumber
                            (plumber-add-flush! plumber
                                                (lambda (h)
                                                  (with-lock p
                                                   (send fd-output-port p flush-buffer/external))))))
  (define custodian-reference (register-fd-close cust fd fd-refcount flush-handle p))
  (set-core-output-port-evt! p evt)
  (set-fd-output-port-flush-handle! p flush-handle)
  (set-fd-output-port-custodian-reference! p custodian-reference)
  (finish-port/count p))

;; ----------------------------------------

(define (terminal-port? p)
  (define cp (or (->core-input-port p #:default #f)
                 (->core-output-port p #:default #f)))
  (cond
    [(not cp) #f]
    [else
     (with-lock cp
       (define fd (fd-port-fd cp))
       ;; a closed port's fd is freed, and its number may be reused
       (and fd
            (not (core-port-closed? cp))
            (rktio_fd_is_terminal rktio fd)))]))

;; with lock held or in atomic mode, the latter when the port's lock has been forced to be atomic
(define (fd-port-fd cp)
  (cond
    [(fd-input-port? cp)
     (fd-input-port-fd cp)]
    [(fd-output-port? cp)
     (fd-output-port-fd cp)]
    [else #f]))

(define/who (port-waiting-peer? p)
  (define cp (->core-output-port p #:default #f))
  (cond
    [cp
     (cond
       [(fd-output-port? cp)
        (with-lock cp
          (cond
            [(core-port-closed? cp) #f]
            [else
             (define fd (fd-port-fd cp))
             (rktioly (rktio_fd_is_pending_open rktio fd))]))]
       [else #f])]
    [(input-port? p) #f]
    [else
     (raise-argument-error who "port?" p)]))

;; ----------------------------------------

;; lock held and *not* in rktio mode
(define (get-file-position fd)
  (rktioly
   (define ppos (rktio_get_file_position rktio fd))
   (cond
     [(rktio-error? ppos)
      ;; #f => not supported, so use port's own counter, instead
      #f]
     [else
      (define pos (rktio_filesize_ref ppos))
      (rktio_free ppos)
      pos])))

;; lock held for p and *not* in rktio mode
(define (set-file-position fd pos p)
  (define r
    (rktioly
     (rktio_set_file_position rktio
                              fd
                              (if (eof-object? pos)
                                  0
                                  pos)
                              (if (eof-object? pos)
                                  RKTIO_POSITION_FROM_END
                                  RKTIO_POSITION_FROM_START))))
  (when (rktio-error? r)
    (port-unlock p)
    (raise-rktio-error 'file-position r "error setting stream position")))

;; ----------------------------------------

;; The ready value for an `fd-evt` is 0, so it can be used directly
;; for an input port. The event is also ready when `done-box` contains
;; #t; see `fd-input-wait-evt` and `wake-fd-output-waiters!`

(struct fd-evt (fd mode fd-refcount done-box)
  #:property
  prop:evt
  (poller
   ;; This function is called by the scheduler for `sync` to check
   ;; whether the file descriptor has data available:
   (lambda (fde ctx)
     (start-rktio) ; so the port can't close concurrently
     (cond
       [(fd-evt-done? fde)
        (end-rktio)
        (values '(0) #f)]
       [else
        (define mode (fd-evt-mode fde))
        (define ready?
          (or
           (and (eqv? RKTIO_POLL_READ (bitwise-and mode RKTIO_POLL_READ))
                (poll-ready? (rktio_poll_read_ready_r rktio (fd-evt-fd fde))))
           (and (eqv? RKTIO_POLL_WRITE (bitwise-and mode RKTIO_POLL_WRITE))
                (poll-ready? (rktio_poll_write_ready_r rktio (fd-evt-fd fde))))))
        (cond
          [ready?
           (end-rktio)
           (values '(0) #f)]
          ;; If the called is going to block (i.e., not just polling), then
          ;; try to get a semaphore to represent the file descriptor, because
          ;; that can be more scalable (especially for lots of TCP sockets)
          [(and (not (sandman-poll-ctx-poll? ctx))
                (fd-semaphore-update! (fd-evt-fd fde)
                                      (if (eqv? RKTIO_POLL_READ (bitwise-and mode RKTIO_POLL_READ))
                                          'read
                                          'write)))
           => (lambda (s) ; got a semaphore
                (end-rktio)
                ;; The semaphore is also posted when waits for the other
                ;; direction of a socket have to end, so check again
                (values #f (replace-evt s (lambda (s) fde))))]
          [else
           (end-rktio)
           ;; If `sched-info` in `poll-ctx` is not #f, then we can register this file
           ;; descriptor so that if no thread is able to make progress,
           ;; the Racket process will sleep, but it will wake up when
           ;; input is available. The implementation of external events
           ;; is from the current sandman, which will in turn be the
           ;; one (or build on the one) in "../sandman".
           (sandman-poll-ctx-add-poll-set-adder!
            ctx
            ;; Cooperate with the sandman by registering
            ;; a function that takes a poll set and
            ;; adds to it:
            ;; in atomic and in rktio-sleep-relevant (not rktio), must not start nested rktio
            (lambda (ps)
              (if (fd-evt-done? fde)
                  (rktio_poll_set_add_nosleep rktio ps)
                  (rktio_poll_add rktio (fd-evt-fd fde) ps mode))))
           (values #f fde)])]))))

;; no need to consult the fd, or it must not be used anymore
(define (fd-evt-done? fde)
  (or (zero? (unbox (fd-evt-fd-refcount fde)))
      (unbox (fd-evt-done-box fde))))

;; an error counts as ready, since a read or write will report it
(define (poll-ready? r)
  (or (eqv? r RKTIO_POLL_READY)
      (rktio-error? r)))

;; ----------------------------------------
;; Wait on rktio-level flushing. At the time of writing, this is
;; needed only for Windows so old that Racket CS doesn't run on it,
;; but here just in case rktio or something else changes.

(struct rktio-fd-flushed-evt (p)
  #:property
  prop:evt
  (poller
   (lambda (ffe ctx)
     (define p (rktio-fd-flushed-evt-p ffe))
     (cond
       [(with-lock p
          (send fd-output-port p rktio-flushed?))
        (values '(#t) #f)]
       [else
        (sandman-poll-ctx-add-poll-set-adder!
         ctx
         ;; in atomic and in rktio, must not start nested rktio
         (lambda (ps)
           (with-lock p
             (if (send fd-output-port p rktio-flushed?)
                 (rktio_poll_set_add_nosleep rktio ps)
                 (rktio_poll_add rktio (fd-output-port-fd p) ps RKTIO_POLL_FLUSH)))))
        (values #f (list ffe))]))))

;; ----------------------------------------

(define (register-fd-close custodian fd fd-refcount flush-handle port)
  (unsafe-custodian-register custodian
                             port
                             ;; in atomic mode
                             (lambda (port)
                               (when flush-handle
                                 (plumber-flush-handle-remove! flush-handle))
                               (with-lock port
                                 ;; a parallel thread may have closed the port
                                 ;; after the shutdown started
                                 (unless (core-port-closed? port)
                                   (rktioly
                                    (start-rktio-sleep-relevant)
                                    (cond
                                      [(input-port? port)
                                       (send fd-input-port port on-close)
                                       (wake-fd-input-waiters! port)]
                                      [else
                                       (send fd-output-port port on-close)
                                       (send fd-output-port port drop-buffer!)
                                       (wake-fd-output-waiters! port)])
                                    (void (fd-close fd fd-refcount)) ; errors discarded
                                    (set-closed-state! port)
                                    (end-rktio-sleep-relevant)
                                    ;; also makes progress evts ready
                                    (when (input-port? port)
                                      (send fd-input-port port close-peek-buffer))))))
                             #f
                             #f))

;; ----------------------------------------

(define-values (prop:fd-place-message-opener fd-place-message-opener? fd-place-message-opener-ref)
  (make-struct-type-property 'fd-place-message-opener))

(define (fd-port->place-message port)
  (port-lock port)
  (cond
    [(core-port-closed? port)
     (port-unlock port)
     #f]
    [else
     (define input? (input-port? port))
     (define fd-dup (dup-port-fd port))
     (define name (core-port-name port))
     (define wait-mode (and input? (fd-input-port-wait-mode port)))
     (define is-terminal? (and (not input?)
                               (rktio_fd_is_terminal rktio (unbox fd-dup))))
     (define opener (or (fd-place-message-opener-ref port #f)
                        (if input?
                            (lambda (fd name) (open-input-fd fd name))
                            (lambda (fd name) (open-output-fd fd name #:is-terminal? is-terminal?)))))
     (port-unlock port)
     (lambda ()
       (atomically
        (define fd (claim-dup fd-dup))
        (define new-port (opener fd name))
        (when wait-mode
          (set-fd-input-port-wait-mode! new-port wait-mode))
        new-port))]))

;; with lock held and *not* in rktio mode
(define (dup-port-fd port)
  (define fd (fd-port-fd port))
  (start-rktio)
  (define new-fd (rktio_dup rktio fd))
  (when (rktio-error? new-fd)
    (end-rktio)
    (port-unlock port)
    (raise-rktio-error 'place-channel-put new-fd "error during dup of file descriptor"))
  (define fd-dup (box (rktio_fd_detach rktio new-fd)))
  (end-rktio)
  (unsafe-add-global-finalizer fd-dup (lambda ()
                                        (define fd (unbox fd-dup))
                                        (when fd
                                          ;; no rktio argument, so no start-rktio, which
                                          ;; is important for something like the argument
                                          ;; to `unsafe-add-global-finalizer` that can run
                                          ;; as part of the garbage-collection callbacks
                                          (rktio_fd_close_transfer fd))))
  fd-dup)

;; in atomic mode
(define (claim-dup fd-dup)
  (define fd (unbox fd-dup))
  (set-box! fd-dup #f)
  (rktioly (rktio_fd_attach rktio fd)))
