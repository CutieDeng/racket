#lang racket/base
(require racket/fixnum
         "../common/class.rkt"
         "../host/thread.rkt"
         "port.rkt"
         "input-port.rkt"
         "output-port.rkt"
         "lock.rkt"
         "commit-port.rkt")

(provide peek-via-read-input-port)

(class peek-via-read-input-port #:extends commit-input-port
  #:field
  [bstr (make-bytes 4096)]
  [pull-bstr #f] ; #f or a `bstr` value that a user procedure or event may still write to
  [pos 0]
  [end-pos 0]
  [peeked-eof? #f]
  [buffer-mode 'block]

  #:public
  ;; with lock held; must override
  ;; A port with a true `byte-ready-calls-user?` may release and
  ;; reacquire the lock. When `to-buffer?` is true, an event result must
  ;; not produce a byte count or EOF; use `finish-pull` for those.
  [read-in/inner
   (lambda (dest-bstr start end copy? to-buffer? will-wait?)
     0)]

  ;; with lock held
  ;; called when no peeked bytes are available;
  ;; return 'not-ready as #f, while #f means implement by peeking,
  ;; and other possibilities are #t or evt 
  [byte-ready/inner
   (lambda (work-done!) #f)]

  #:static
  ;; with lock held
  [purge-buffer
   (lambda ()
     (slow-mode!)
     (set! pos 0)
     (set! end-pos 0)
     (set! peeked-eof? #f))]

  ;; with lock held
  [close-peek-buffer
   (lambda ()
     (purge-buffer)
     (set! bstr #"")
     (progress!))]

  ;; with lock held
  [buffer-adjust-pos
   (lambda (i is-converted) ; is-converted reports on CRLF conversions in the buffer
     (define b buffer)
     (define start-pos (if (direct-bstr b) (direct-pos b) pos))
     (define r (- i (fx- end-pos start-pos)))
     (cond
       [is-converted (let loop ([pos start-pos] [r r])
                       (if (fx= pos end-pos)
                           r
                           (loop (fx+ pos 1)
                                 (if (eqv? 0 (bytes-ref is-converted pos))
                                     r
                                     (- r 1)))))]
       [else r]))]

  ;; with lock held
  [default-buffer-mode
    (case-lambda
      [() buffer-mode]
      [(mode) (set! buffer-mode mode)])]

  ;; with lock held; `bstr` is about to be changed or passed to
  ;; `read-in/inner`, so leave the current byte string to a call or an
  ;; event that may still write to it
  [unshare-buffer!
   (lambda ()
     (when (eq? bstr pull-bstr)
       (cond
         [(fx= pos end-pos)
          (set! bstr (make-bytes 4096))
          (set! pos 0)
          (set! end-pos 0)]
         [else
          (set! bstr (bytes-copy bstr))])
       (set! pull-bstr #f)))]

  ;; with lock held
  ;; Handles the result `v` of a `read-in/inner` call for the buffer that
  ;; was given `to-bstr` and `offset`, or a result of the event that the
  ;; call produced. If the port calls user procedures, other threads may
  ;; have used, refilled, or closed the port meanwhile, so `v` new bytes
  ;; go after the ones that are in the buffer now. The result is `v`,
  ;; but 0 if the port is closed; a result that is not 0 or an event
  ;; leaves the port in slow mode.
  [finish-pull
   (lambda (v to-bstr offset)
     (when (and (eq? to-bstr pull-bstr) (not (evt? v)))
       (set! pull-bstr #f))
     (cond
       [(evt? v) v]
       [(eqv? v 0) 0]
       [closed? 0]
       [(eof-object? v)
        (slow-mode!)
        (set! peeked-eof? #t)
        eof]
       [else
        (slow-mode!)
        (cond
          [(eq? bstr to-bstr)
           ;; no one else has added bytes, which would replace `bstr`
           (set! end-pos (fx+ offset v))]
          [else
           (unshare-buffer!)
           (define used (fx- end-pos pos))
           (when ((fx+ end-pos v) . fx> . (bytes-length bstr))
             (define new-bstr (if ((fx+ used v) . fx> . (bytes-length bstr))
                                  (make-bytes (fxmax (fx+ used v) (fx* 2 (bytes-length bstr))))
                                  bstr))
             (bytes-copy! new-bstr 0 bstr pos end-pos)
             (set! bstr new-bstr)
             (set! pos 0)
             (set! end-pos used))
           (bytes-copy! bstr end-pos to-bstr offset (fx+ offset v))
           (set! end-pos (fx+ end-pos v))])
        v]))]

  #:private
  ;; with lock held and in slow mode
  [reset-if-empty!
   (lambda ()
     (when (fx= pos end-pos)
       (set! pos 0)
       (set! end-pos 0)))]

  ;; with lock held and in slow mode, but may release and reacquire the
  ;; lock if the port calls user procedures; adds to the end of the buffer
  [pull-some-bytes
   (lambda (will-wait? [amt (if (eq? 'block buffer-mode) (bytes-length bstr) 1)])
     (reset-if-empty!)
     (when (method peek-via-read-input-port this byte-ready-calls-user?)
       (unshare-buffer!)
       (set! pull-bstr bstr))
     (define to-bstr bstr)
     (define offset end-pos)
     (define get-end (min (+ amt offset) (bytes-length to-bstr)))
     (define v (send peek-via-read-input-port this read-in/inner to-bstr offset get-end #f #t will-wait?))
     (finish-pull v to-bstr offset))]

  ;; with lock held and in slow mode, like `pull-some-bytes`
  [pull-more-bytes
   (lambda (will-wait? amt)
     (reset-if-empty!)
     (cond
       [(end-pos . fx< . (bytes-length bstr))
        ;; add to end of buffer
        (define pull-amt (if (eq? 'block buffer-mode)
                             (fx- (bytes-length bstr) end-pos)
                             amt))
        (pull-some-bytes will-wait? pull-amt)]
       [(fx= pos 0)
        ;; extend buffer
        (define new-bstr (make-bytes (fx* 2 (bytes-length bstr))))
        (bytes-copy! new-bstr 0 bstr 0 end-pos)
        (set! bstr new-bstr)
        (pull-some-bytes will-wait? amt)]
       [else
        ;; shift to start of buffer and retry
        (unshare-buffer!)
        (bytes-copy! bstr 0 bstr pos end-pos)
        (set! end-pos (fx- end-pos pos))
        (set! pos 0)
        (pull-more-bytes will-wait? amt)]))]

  ;; with lock held
  [retry-pull?
   (lambda (v)
     (and (integer? v) (not (eqv? v 0))))]

  ;; with lock held
  [fast-mode!
   (lambda (amt) ; amt = not yet added to `offset`
     (define b buffer)
     (set-direct-bstr! b bstr)
     (define s pos)
     (set-direct-pos! b s)
     (set-direct-end! b end-pos)
     (define o offset)
     (when o
       (set! offset (- (+ o amt) s))))]

  ;; with lock held
  [slow-mode!
   (lambda ()
     (define b buffer)
     (when (direct-bstr b)
       (define s (direct-pos b))
       (define o offset)
       (when o
         (set! offset (+ o s)))
       (set! pos s)
       (set-direct-bstr! b #f)
       (set-direct-pos! b (direct-end b))))]

  #:override
  ;; in atomic mode
  [prepare-change
   (lambda ()
     (pause-waiting-commit))]
  
  ;; with lock held
  [read-in
   (lambda (dest-bstr start end copy? will-wait?)
     (slow-mode!)
     (let try-again ()
       (cond
         [(pos . fx< . end-pos)
          (define amt (min (fx- end-pos pos) (fx- end start)))
          (bytes-copy! dest-bstr start bstr pos (fx+ pos amt))
          (set! pos (fx+ pos amt))
          (progress!)
          (fast-mode! amt)
          amt]
         [peeked-eof?
          (set! peeked-eof? #f)
          ;; an EOF doesn't count as progress
          eof]
         [else
          (cond
            [(and (eq? 'block buffer-mode)
                  (fx< (fx- end start) (fxrshift (bytes-length bstr) 1)))
             (define v (pull-some-bytes will-wait?))
             (cond
               [(or (eqv? v 0) (evt? v)) v]
               [else (try-again)])]
            [else
             (define v (send peek-via-read-input-port this read-in/inner dest-bstr start end copy? #f will-wait?))
             ;; another thread may have switched to fast mode meanwhile,
             ;; but the caller has yet to count the bytes of `v`
             (slow-mode!)
             (unless (eqv? v 0)
               (progress!))
             v])])))]

  ;; with lock held, and in atomic mode if `progress-evt`
  [peek-in
   (lambda (dest-bstr start end skip progress-evt copy? will-wait?)
     (let try-again ()
       (cond
         [(and progress-evt
               (sync/timeout 0 progress-evt))
          #f]
         [else
          (define b buffer)
          (define s (if (direct-bstr b) (direct-pos b) pos))
          (define peeked-amt (fx- end-pos s))
          (cond
            [(peeked-amt . > . skip)
             (define amt (min (fx- peeked-amt skip) (fx- end start)))
             (define s-pos (fx+ s skip))
             (bytes-copy! dest-bstr start bstr s-pos (fx+ s-pos amt))
             (unless progress-sema
               (fast-mode! 0))
             amt]
            [peeked-eof?
             eof]
            [else
             (slow-mode!)
             (define v (pull-more-bytes will-wait? (+ (- skip peeked-amt) (fx- end start))))
             (if (or (retry-pull? v)
                     ;; another thread may have added bytes before the EOF
                     (eof-object? v))
                 (try-again)
                 v)])])))]

  ;; with lock held
  [byte-ready
   (lambda (work-done!)
     (let loop ()
       (define b buffer)
       (define peeked-amt (fx- end-pos (if (direct-bstr b) (direct-pos b) pos)))
       (cond
         [(peeked-amt . fx> . 0) #t]
         [peeked-eof? #t]
         ;; possibly closed while a user procedure was called
         [closed? #t]
         [(send peek-via-read-input-port this byte-ready/inner work-done!)
          => (lambda (status) (and (not (eq? status 'not-ready))
                                   status))]
         [else
          (slow-mode!)
          (define v (pull-some-bytes #f))
          (work-done!)
          (cond
            [(or closed? (retry-pull? v))
             (loop)]
            [(evt? v) v]
            [else
             (not (eqv? v 0))])])))]

  [get-progress-evt
   (lambda ()
     (with-lock this
       (slow-mode!)
       (make-progress-evt)))]

  ;; with lock held, which will imply atomic mode (due to progress-evt)
  [commit
   (lambda (amt progress-evt ext-evt finish)
     (slow-mode!)
     (cond
       [(commit-to-closed? amt) #f]
       [else
        (wait-commit
         progress-evt ext-evt
         ;; in atomic mode, maybe in a different thread;
         ;; since we have progress-evt, then the lock must
         ;; requrire atomic mode
         (lambda ()
           (with-lock this
             (let ([amt (fxmin amt (fx- end-pos pos))])
               (cond
                 [(fx= 0 amt)
                  (finish #"")]
                 [else
                  (define dest-bstr (make-bytes amt))
                  (bytes-copy! dest-bstr 0 bstr pos (fx+ pos amt))
                  (set! pos (fx+ pos amt))
                  (progress!)
                  (finish dest-bstr)])))))]))]

  ;; with lock held
  [buffer-mode
   (case-lambda
     [() (default-buffer-mode)]
     [(mode) (default-buffer-mode mode)])]

  ;; with lock held
  [close
   (lambda ()
     (close-peek-buffer))])
