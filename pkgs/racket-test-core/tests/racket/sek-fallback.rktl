
(load-relative "loadtest.rktl")

(Section 'sek-fallback)

;; Runs the sek tests with the pure-Racket backend, in processes of their
;; own, on a VM that has a kernel backend. On other VMs, the files use the
;; pure-Racket backend already.

(require (only-in (submod racket/sek internals) sek-runtime-adapter-backend)
         compiler/find-exe
         racket/list)

(define fallback-timeout-seconds 600)

;; The current directory can be a different one when this file is loaded.
(define this-directory
  (or (current-load-relative-directory) (current-directory)))

(define (run-with-fallback file)
  (define env (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! env #"PLT_SEK_FALLBACK" #"1")
  (define-values (p out in err)
    (parameterize ([current-environment-variables env])
      (subprocess #f #f 'stdout (find-exe)
                  "-e" "(eval '(require (only-in (submod racket/sek internals) sek-runtime-adapter-backend)))"
                  "-e" "(eval '(printf \"backend: ~a\\n\" (sek-runtime-adapter-backend)))"
                  "-f" (path->string (build-path this-directory file)))))
  (close-output-port in)
  ;; The output is large, so only the start of each line and the last
  ;; lines are kept.
  (define backend? #f)
  (define passed? #f)
  (define unexpected? #f)
  (define tail '()) ; most recent line first
  (define (handle-line! line)
    (cond
      [(equal? line "backend: racket") (set! backend? #t)]
      [(regexp-match? #rx"^Passed all" line) (set! passed? #t)]
      [(regexp-match? #rx"BUT EXPECTED" line) (set! unexpected? #t)])
    (set! tail (cons line (if (< (length tail) 60) tail (take tail 40)))))
  (define reader
    (thread
     (lambda ()
       (define buffer (make-bytes 4096))
       (define o (open-output-bytes))
       (let loop ([room 200])
         (define n (read-bytes-avail! buffer out))
         (unless (eof-object? n)
           (loop
            (for/fold ([room room]) ([b (in-bytes buffer 0 n)])
              (cond
                [(eqv? b 10)
                 (handle-line! (bytes->string/utf-8 (get-output-bytes o) #\?))
                 (set! o (open-output-bytes))
                 200]
                [(zero? room) 0]
                [else (write-byte b o) (sub1 room)])))))
       (handle-line! (bytes->string/utf-8 (get-output-bytes o) #\?)))))
  (define done? (sync/timeout fallback-timeout-seconds p))
  (unless done? (subprocess-kill p #t))
  (thread-wait reader)
  (close-input-port out)
  (define ok?
    (and done?
         (eqv? 0 (subprocess-status p))
         backend?
         passed?
         (not unexpected?)))
  (unless ok?
    (printf "~a: ~a\n" file (if done? (subprocess-status p) 'timeout))
    (for ([line (in-list (reverse tail))])
      (printf "  ~a\n" line)))
  ok?)

(when (eq? (sek-runtime-adapter-backend) 'kernel)
  (define files '("sek.rktl" "sek-random.rktl"))
  (define results (make-hash))
  (for-each thread-wait
            (for/list ([file (in-list files)])
              (thread (lambda () (hash-set! results file (run-with-fallback file))))))
  (for ([file (in-list files)])
    (test #t hash-ref results file #f)))

(report-errs)
