#lang racket/base
;; The in-tree `readline-lib` carries a local change (declared in its
;; "info.rkt"): `save-history` in `readline/pread` must not raise,
;; because it runs from the exit handler. With the preferences lock
;; file in place, it retries briefly, warns once on the error port,
;; leaves the preferences file and the lock file alone, and returns;
;; without the lock, it saves.
;;
;; The check runs in a subprocess with its own home directory. It is
;; skipped when `readline/pread` cannot be loaded (the package or the
;; native library is not there).

(require racket/file
         racket/port
         compiler/find-exe)

(define racket (find-exe))

(define probe
  '(begin
     (require racket/file)
     (define ns (module->namespace (begin (dynamic-require 'readline/pread #f) 'readline/pread)))
     (define save (eval 'save-history ns))
     (define pref (find-system-path 'pref-file))
     (save)
     (printf "saved=~a\n" (file-exists? pref))
     (define-values (base name dir?) (split-path pref))
     (define lock (make-lock-file-name base name))
     (close-output-port (open-output-file lock #:exists 'error))
     (define before (file->bytes pref))
     (save)
     (save)
     (printf "locked: lock-there=~a unchanged=~a leftovers=~a\n"
             (file-exists? lock)
             (equal? before (file->bytes pref))
             (for/list ([f (directory-list base)]
                        #:when (regexp-match? #rx"TMPPREF" (path->string f)))
               (path->string f)))
     (delete-file lock)
     (save)
     (printf "unlocked: lock-there=~a\n" (file-exists? lock))))

(define (test-all)
  (define loadable?
    (with-handlers ([exn:fail? (lambda (e) #f)])
      (collection-file-path "pread.rkt" "readline")
      #t))
  (cond
    [(not loadable?) (printf "readline-save-history: skipped, no readline collection\n")]
    [else
     (define home (make-temporary-directory "readline-home-~a"))
     (define-values (p out in err)
       (parameterize ([current-environment-variables
                       (environment-variables-copy (current-environment-variables))])
         (putenv "PLTUSERHOME" (path->string home))
         (subprocess #f #f #f racket "-l" "racket/base" "-e" (format "~s" probe))))
     (close-output-port in)
     (define out-box (box ""))
     (define err-box (box ""))
     (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                           (thread (lambda () (set-box! err-box (port->string err))))))
     (unless (sync/timeout 120 p) (subprocess-kill p #t))
     (sync p)
     (for-each thread-wait readers)
     (close-input-port out)
     (close-input-port err)
     (define status (subprocess-status p))
     (define o (unbox out-box))
     (define e (unbox err-box))
     (delete-directory/files home)
     (cond
       [(and (not (eqv? status 0))
             (regexp-match? #rx"ffi-lib|could not load foreign library" e))
        (printf "readline-save-history: skipped, native library not loadable\n")]
       [else
        (define warnings (length (regexp-match* #rx"readline: input history not saved" e)))
        (define ok?
          (and (eqv? status 0)
               (regexp-match? #rx"saved=#t" o)
               (regexp-match? #rx"locked: lock-there=#t unchanged=#t leftovers=\\(\\)" o)
               (regexp-match? #rx"unlocked: lock-there=#f" o)
               (= warnings 1)))
        (printf "save-history with a busy preferences lock: ~a\n" (if ok? "ok" "FAILED"))
        (unless ok?
          (error 'readline-save-history "status ~a, ~a warning(s)\nstdout: ~a\nstderr: ~a"
                 status warnings o e))])]))

(module+ main (test-all))
(module+ test (test-all))
