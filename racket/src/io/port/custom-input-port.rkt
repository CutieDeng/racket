#lang racket/base
(require "../common/check.rkt"
         "../common/class.rkt"
         "../host/thread.rkt"
         "port.rkt"
         "input-port.rkt"
         "custom-port.rkt"
         "lock.rkt"
         "pipe.rkt"
         "peek-via-read-port.rkt"
         "progress-evt.rkt"
         "count.rkt")

(provide make-input-port)

(define/who (make-input-port name
                             user-read-in
                             user-peek-in
                             user-close
                             [user-get-progress-evt #f]
                             [user-commit #f]
                             [user-get-location #f]
                             [user-count-lines! void]
                             [user-init-position 1]
                             [user-buffer-mode #f])
  (check who
         (lambda (p) (or (input-port? p) (and (procedure? p) (procedure-arity-includes? p 1))))
         #:contract "(or/c (procedure-arity-includes/c 1) input-port?)"
         user-read-in)
  (check who
         (lambda (p) (or (not p) (input-port? p) (and (procedure? p) (procedure-arity-includes? p 3))))
         #:contract "(or/c (procedure-arity-includes/c 3) input-port? #f)"
         user-peek-in)
  (check who (procedure-arity-includes/c 0) user-close)
  (check who (procedure-arity-includes/c 0) #:or-false user-get-progress-evt)
  (check who (procedure-arity-includes/c 3) #:or-false user-commit)
  (check who (procedure-arity-includes/c 0) #:or-false user-get-location)
  (check who (procedure-arity-includes/c 0) #:or-false user-count-lines!)
  (check-init-position who user-init-position)
  (check-buffer-mode who user-buffer-mode)

  (when (not (eqv? (input-port? user-read-in) (input-port? user-peek-in)))
    (raise-arguments-error who (if (input-port? user-read-in)
                                   "read argument is an input port, but peek argument is not a port"
                                   "read argument is not an input port, but peek argument is a port")
                          "read argument" user-read-in
                          "peek argument" user-peek-in))

  (when (and (not user-peek-in) user-get-progress-evt)
    (raise-arguments-error who "peek argument is #f, but progress-evt argument is not"
                           "progress-evt argument" user-get-progress-evt))

  (when (and (not user-get-progress-evt) user-commit)
    (raise-arguments-error who "progress-evt argument is #f, but commit argument is not"
                           "commit argument" user-commit))
  (when (and (not user-commit) user-get-progress-evt)
    (raise-arguments-error who "commit argument is #f, but progress-evt argument is not"
                           "progress-evt argument" user-get-progress-evt))
  
  (define input-pipe #f) ; `user-read-in` can redirect input

  ;; Set only if `user-commit` is #f: a call of `user-read-in` produced
  ;; an EOF after an overlapping call installed `input-pipe`, so the EOF
  ;; comes after the pipe's content. If the port has a commit procedure,
  ;; then that procedure must agree with the port's EOFs, and it doesn't
  ;; know about one that is held back here.
  (define eof-after-pipe? #f)
  
  (define (protect-in who dest-bstr dest-start dest-end copy? user-read-in)
    ;; We don't trust `user-read-in` to refrain from modifying its
    ;; byte-string argument after it returns, and the `user-read-in`
    ;; interface doesn't deal with start and end positions, so copy
    ;; `dest-bstr` if needed. But because we have to make this copy,
    ;; we may limit how much we ask for.
    (define len (- dest-end dest-start))
    (define user-bstr
      (if (or copy?
              (not (zero? dest-start))
              (not (= len (bytes-length dest-bstr))))
          (make-bytes (min len 8192))
          dest-bstr))
    (define n (->pipe-input-port (user-read-in user-bstr)))
    (define (copy-result n)
      (cond
        [(pipe-input-port? n) n]
        [(evt? n)
         ;; the event's value can be another event
         (define (copy-evt-result n) (copy-result (->pipe-input-port n)))
         (wrap-evt n copy-evt-result)]
        [else
         (when (exact-positive-integer? n)
           ;; `user-bstr` can be shorter than the destination range, so
           ;; the check in `check-read-result` is not enough
           (unless (n . <= . (bytes-length user-bstr))
             (raise-result-too-large who n (bytes-length user-bstr)))
           (bytes-copy! dest-bstr dest-start user-bstr 0 n))
         n]))
    (if (eq? user-bstr dest-bstr)
        n
        (copy-result n)))

  ;; lock *not* held
  (define (raise-result-too-large who r len)
    (raise-arguments-error who "result integer is larger than the supplied byte string"
                           "result" r
                           "byte-string length" len))

  ;; with lock held, but may release and reacquire the lock if `r` is a pipe
  (define (check-read-result who r self dest-start dest-end #:peek? [peek? #f] #:ok-false? [ok-false? #f])
    (cond
      [(exact-nonnegative-integer? r)
       (unless (r . <= . (- dest-end dest-start))
         (port-unlock self)
         (raise-result-too-large who r (- dest-end dest-start)))]
      [(eof-object? r) (void)]
      [(and (procedure? r) (procedure-arity-includes? r 4))
       (unless user-peek-in
         (port-unlock self)
         (raise-arguments-error who
                                (string-append "the port has no specific peek procedure, so"
                                               " a special read result is not allowed")
                                "special result" r))]
      [(pipe-input-port? r)
       (port-lock-require-atomic! self #t)
       (set! input-pipe r)
       (when (port-lock-just-became-atomic? self)
         (port-unlock self)
         (port-lock self))]
      [(evt? r) r]
      [(and peek? (not r))
       (unless ok-false?
         (port-unlock self)
         (raise-arguments-error who "returned #f when no progress evt was supplied"))]
      [else
       (port-unlock self)
       (raise-result-error who
                           (string-append
                            "(or/c exact-nonnegative-integer? eof-object? evt? pipe-input-port?"
                            (if (and peek? ok-false?)
                                " #f"
                                "")
                            (if user-peek-in
                                " (procedure-arity-includes/c 4)"
                                "")
                            ")")
                           r)]))

  ;; possibly with lock held
  ;; For a peek, `peek-skip-k` is the number of bytes to skip; it's #f for a read
  (define (wrap-check-read-evt-result who evt self dest-start dest-end peek-skip-k ok-false?)
    (wrap-evt evt (lambda (orig-r)
                    ;; not in atomic mode
                    (define r (->pipe-input-port orig-r))
                    (port-lock self)
                    (check-read-result who r self dest-start dest-end #:peek? (and peek-skip-k #t) #:ok-false? ok-false?)
                    (define try-again? (or (pipe-input-port? r)
                                           (and (eof-object? r)
                                                (if peek-skip-k
                                                    (pipe-content-after? peek-skip-k)
                                                    (delay-eof?)))))
                    (port-unlock self)
                    (cond
                      [try-again? 0]
                      [(evt? r)
                       (wrap-check-read-evt-result who r self dest-start dest-end peek-skip-k ok-false?)]
                      [else r]))))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  ;; If `user-peek-in` has produced an EOF and the result is true, then an
  ;; overlapping call installed `input-pipe`, and the peek must be tried
  ;; again. The EOF is not held back, because a peek doesn't consume it.
  (define (pipe-content-after? skip-k)
    (and input-pipe
         ((pipe-content-length input-pipe) . > . skip-k)))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  ;; Called when `user-read-in` has produced an EOF; if the result is
  ;; true, then the read must be tried again
  (define (delay-eof?)
    (and (not user-commit)
         (pipe-content-after? 0)
         (begin
           (set! eof-after-pipe? #t)
           #t)))

  ;; possibly with lock held
  (define (wrap-procedure-result r)
    (define called? #f)
    (define (called!)
      (when called?
        (raise-arguments-error 'read-special "cannot be called a second time"))
      (set! called? #t))
    (define (four-args a b c d)
      (called!)
      (check 'read-special exact-positive-integer? #:or-false b)
      (check 'read-special exact-nonnegative-integer? #:or-false c)
      (check 'read-special exact-positive-integer? #:or-false d)
      (r a b c d))
    (cond
      [(procedure-arity-includes? r 0)
       (case-lambda
         [() (called!) (r)]
         [(a b c d) (four-args a b c d)])]
      [else
       four-args]))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  (define (read-in self dest-bstr dest-start dest-end copy? will-wait?)
    (cond
      [input-pipe
       (cond
         [(zero? (pipe-content-length input-pipe))
          (set! input-pipe #f)
          (cond
            [eof-after-pipe?
             (set! eof-after-pipe? #f)
             eof]
            [else
             (read-in self dest-bstr dest-start dest-end copy? will-wait?)])]
         [else
          (send core-input-port input-pipe read-in dest-bstr dest-start dest-end copy? will-wait?)])]
      [else
       (define r
         (parameterize-break #f
           (with-no-lock self
             (protect-in '|user port read| dest-bstr dest-start dest-end copy? user-read-in))))
       (check-read-result '|user port read| r self dest-start dest-end)
       (cond
         [(or (pipe-input-port? r)
              (and (eof-object? r)
                   (delay-eof?)))
          (read-in self dest-bstr dest-start dest-end copy? will-wait?)]
         [(evt? r)
          (wrap-check-read-evt-result '|user port read| r self dest-start dest-end #f #f)]
         [(procedure? r)
          (wrap-procedure-result r)]
         [else r])]))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  (define (read-in/inner self dest-bstr dest-start dest-end copy? to-buffer? will-wait?)
    (define r (read-in self dest-bstr dest-start dest-end copy? will-wait?))
    (if (and to-buffer? (evt? r))
        (buffer-evt-result self r dest-bstr dest-start)
        r))

  ;; possibly with lock held
  ;; Bytes or an EOF from an event go to the port's buffer, and then the
  ;; read or peek that waited for the event has to try again
  (define (buffer-evt-result self evt dest-bstr dest-start)
    (wrap-evt evt (lambda (r)
                    (cond
                      [(evt? r) (buffer-evt-result self r dest-bstr dest-start)]
                      [else
                       (define v (with-lock self
                                   (send peek-via-read-input-port self finish-pull r dest-bstr dest-start)))
                       (if (eqv? v 0) 0 'retry)]))))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  ;; Used only if `user-peek-in` is a function:
  (define (peek-in self dest-bstr dest-start dest-end skip-k progress-evt copy? will-wait?)
    (cond
      [input-pipe
       (cond
         [(and eof-after-pipe?
               ((pipe-content-length input-pipe) . <= . skip-k))
          eof]
         [((pipe-content-length input-pipe) . <= . skip-k)
          (set! input-pipe #f)
          (peek-in self dest-bstr dest-start dest-end skip-k progress-evt copy? will-wait?)]
         [else
          ;; `progress-evt` is not an event from `input-pipe`, so check it here.
          ;; The check releases the lock, so use the pipe first; if there's no
          ;; progress afterward, then there was none when the pipe was used.
          (define v (send core-input-port input-pipe peek-in dest-bstr dest-start dest-end skip-k #f copy? will-wait?))
          (if (and progress-evt
                   (with-no-lock self
                     (user-progress-evt-ready? progress-evt)))
              #f
              v)])]
      [else
       (define r
         (parameterize-break #f
           (with-no-lock self
             (protect-in '|user port peek| dest-bstr dest-start dest-end copy?
                         (lambda (user-bstr) (user-peek-in user-bstr skip-k progress-evt))))))
       (check-read-result '|user port peek| r self dest-start dest-end #:peek? #t #:ok-false? progress-evt)
       (cond
         [(or (pipe-input-port? r)
              (and (eof-object? r)
                   (pipe-content-after? skip-k)))
          (peek-in self dest-bstr dest-start dest-end skip-k progress-evt copy? will-wait?)]
         [(evt? r)
          (wrap-check-read-evt-result '|user port peek| r self dest-start dest-end skip-k progress-evt)]
         [(procedure? r)
          (wrap-procedure-result r)]
         [else r])]))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  ;; Used only if `user-peek-in` is a function:
  (define (byte-ready self work-done!)
    (cond
      [(and input-pipe
            (positive? (pipe-content-length input-pipe)))
       #t]
      [else
       (define bstr (make-bytes 1))
       (define v (peek-in self bstr 0 1 0 #f #f #f))
       (work-done!)
       (cond
         [(evt? v) v]
         [else (not (eqv? v 0))])]))

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  (define (close self)
    (port-unlock self)
    (user-close)
    (port-lock self))

  ;; lock *not* held
  (define (get-progress-evt self)
    (define r (user-get-progress-evt))
    (unless (evt? r)
      (raise-result-error '|user port progress-evt| "evt?" r))
    r)

  ;; with lock held, which implies in atomic mode if `input-pipe` is a pipe
  (define (commit self amt evt ext-evt finish)
    (define r
      (parameterize-break #f
        (with-no-lock self
          (user-commit amt evt ext-evt))))
    (cond
      [(not r) #f]
      [(bytes? r) (finish r) #t]
      [else
       ;; `amt` can be larger than any amount that was peeked, so it's
       ;; not a suitable byte-string size
       (finish amt)
       #t]))

  ;; with lock held
  ;; Used only if `user-peek-in` is #f:
  (define (no-more-atomic-for-progress self)
    ;; an `input-pipe` is used without taking its lock, and that
    ;; requires atomic mode
    (unless (or input-pipe (core-port-closed-sema self))
      (port-lock-require-atomic! self #f)))

  ;; with lock held
  (define get-location
    (and user-get-location
         (make-get-location user-get-location)))

  ;; with lock held
  (define count-lines!
    (and user-count-lines!
         (lambda (self) (port-unlock self) (user-count-lines!) (port-lock self))))

  (define-values (init-offset file-position)
    (make-init-offset+file-position user-init-position))

  ;; with lock held
  (define buffer-mode
    (and user-buffer-mode
         (make-buffer-mode user-buffer-mode)))

  (finish-port/count
   (cond
     [user-peek-in
      (new core-input-port
           #:field
           [name name]
           [offset init-offset]
           #:override
           [read-in (if (input-port? user-read-in)
                        user-read-in
                        read-in)]
           [peek-in (if (input-port? user-peek-in)
                        user-peek-in
                        peek-in)]
           [byte-ready (if (input-port? user-peek-in)
                           user-peek-in
                           byte-ready)]
           [byte-ready-calls-user? #t]
           [close close]
           [get-progress-evt (and user-get-progress-evt get-progress-evt)]
           [commit (and user-commit commit)]
           [get-location get-location]
           [count-lines! count-lines!]
           [file-position file-position]
           [buffer-mode buffer-mode])]
     [else
      (new peek-via-read-input-port
           #:field
           [name name]
           [offset init-offset]
           #:override
           [read-in/inner read-in/inner]
           [byte-ready-calls-user? #t]
           [no-more-atomic-for-progress no-more-atomic-for-progress]
           [close (values
                   (lambda (self)
                     (close self)
                     (send peek-via-read-input-port self close-peek-buffer)))]
           [get-location  get-location]
           [count-lines! count-lines!]
           [file-position file-position]
           [buffer-mode (or buffer-mode
                            (case-lambda
                              [(self) (send peek-via-read-input-port self default-buffer-mode)]
                              [(self mode) (send peek-via-read-input-port self default-buffer-mode mode)]))])])))
