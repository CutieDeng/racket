#lang racket/base
;; A thread that waits in `sync` on a `replace-evt` and is interrupted
;; without leaving the `sync` -- a break while breaks are disabled, or
;; `thread-suspend` and `thread-resume` -- goes on waiting. The retry
;; that the scheduler runs for such a thread used to end the process
;; ("terminated in atomic mode"), so each case runs in a subprocess.
;; A bounded pipe's output end is such an event when the pipe is full.

(require racket/port
         compiler/find-exe)

;; Runs `forms` (a list of S-expressions) in a fresh Racket; returns
;; the exit status and what it printed
(define (run-forms forms)
  (define-values (p out in err)
    (subprocess #f #f #f (find-exe) "-l" "racket/base" "-e"
                (apply string-append (for/list ([f (in-list forms)]) (format "~s\n" f)))))
  (close-output-port in)
  (define out-box (box ""))
  (define err-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (set-box! err-box (port->string err))))))
  (unless (sync/timeout 120 p) (subprocess-kill p #t))
  (sync p)
  (for-each sync readers)
  (close-input-port out)
  (close-input-port err)
  (values (subprocess-status p) (unbox out-box) (unbox err-box)))

;; The child: a thread syncs on `evt-expr` (an expression over `sema`
;; and `ch`) with breaks disabled, is interrupted by `interrupt-forms`,
;; then the event is made ready; prints what the thread got.
(define (child evt-expr interrupt-forms ready-forms)
  `((define sema (make-semaphore 0))
    (define ch (make-channel))
    (define got (box 'nothing))
    (define th
      (thread (lambda ()
                (set-box! got (parameterize-break #f (sync ,evt-expr))))))
    (sync (system-idle-evt))
    ,@interrupt-forms
    (sync (system-idle-evt))
    (printf "waiting: ~s\n" (eq? (unbox got) 'nothing))
    ,@ready-forms
    (sync/timeout 10 th)
    (printf "got: ~s\n" (unbox got))))

(module+ test
  (require rackunit)

  (define (check-case what evt-expr interrupt-forms ready-forms expected-got)
    (define-values (status out err) (run-forms (child evt-expr interrupt-forms ready-forms)))
    (check-equal? status 0 (format "~a: ~a" what err))
    (check-regexp-match #rx"waiting: #t" out (format "~a: ~a" what out))
    (check-regexp-match (regexp (regexp-quote (format "got: ~s" expected-got))) out
                        (format "~a: ~a" what out)))

  (define replace-sema '(replace-evt sema (lambda (v) (wrap-evt always-evt (lambda (v) 'replaced)))))
  (define replace-ch '(replace-evt ch (lambda (v) (wrap-evt always-evt (lambda (_) (list 'replaced v))))))
  (define nested '(replace-evt (replace-evt sema (lambda (v) always-evt))
                               (lambda (v) (wrap-evt always-evt (lambda (v) 'nested)))))
  (define in-choice '(choice-evt (replace-evt sema (lambda (v) (wrap-evt always-evt (lambda (v) 'replaced))))
                                 never-evt))

  (define break '((break-thread th)))
  (define suspend-resume '((thread-suspend th) (sync (system-idle-evt)) (thread-resume th)))
  (define post '((semaphore-post sema)))

  (for ([evt (in-list (list replace-sema nested in-choice))]
        [got (in-list '(replaced nested replaced))]
        #:when #t
        [interrupt (in-list (list break suspend-resume))]
        [how (in-list '("ignored break" "suspend and resume"))])
    (check-case (format "~s, ~a" evt how) evt interrupt post got))

  ;; the event becomes ready while the thread is suspended: the retry
  ;; on resume finds it
  (check-case "ready while suspended"
              replace-sema
              '((thread-suspend th))
              '((semaphore-post sema) (sync (system-idle-evt)) (thread-resume th))
              'replaced)

  ;; a channel inside the `replace-evt`
  (check-case "channel, ignored break" replace-ch break '((channel-put ch 7)) '(replaced 7))
  (check-case "channel, suspend and resume" replace-ch suspend-resume '((channel-put ch 7)) '(replaced 7))

  ;; the output end of a full bounded pipe, with a writer that is
  ;; interrupted and then gets room
  (let-values ([(status out err)
                (run-forms
                 '((define-values (i o) (make-pipe 16))
                   (write-bytes (make-bytes 16 1) o)
                   (define done (box #f))
                   (define th (thread (lambda ()
                                        (parameterize-break #f (write-bytes #"more" o))
                                        (set-box! done #t))))
                   (sync (system-idle-evt))
                   (break-thread th)
                   (sync (system-idle-evt))
                   (thread-suspend th)
                   (thread-resume th)
                   (sync (system-idle-evt))
                   (printf "waiting: ~s\n" (not (unbox done)))
                   (read-bytes 16 i)
                   (sync/timeout 10 th)
                   (printf "done: ~s ~s\n" (unbox done) (read-bytes 4 i))))])
    (check-equal? status 0 err)
    (check-regexp-match #rx"waiting: #t" out)
    (check-regexp-match #rx"done: #t #\"more\"" out)))
