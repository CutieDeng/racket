#lang racket/base
;; The compilation manager's load handler retries a load when the
;; compiled file it chose disappears before it is opened (a concurrent
;; build replaced it). Only that case may be retried: an error raised by
;; the loaded code itself, or a missing dependency, must surface after
;; the code ran once.

(require racket/file
         racket/port
         racket/string
         compiler/find-exe)

(define racket (find-exe))

;; -> (values status stdout stderr seconds)
(define (run dir . args)
  (define start (current-inexact-milliseconds))
  (define-values (p out in err)
    (parameterize ([current-directory dir])
      (apply subprocess #f #f #f racket args)))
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
  (values (subprocess-status p) (unbox out-box) (unbox err-box)
          (/ (- (current-inexact-milliseconds) start) 1000.0)))

(define (write-file! p s)
  (call-with-output-file p #:exists 'truncate (lambda (o) (write-string s o))))

(define failures 0)
(define (check name ok? fmt . args)
  (cond
    [ok? (printf "~a: ok\n" name)]
    [else
     (set! failures (add1 failures))
     (printf "~a: FAILED, ~a\n" name (apply format fmt args))]))

;; reports each retry of the manager's load handler on stdout
(define count-retries
  (format "~s" '(manager-trace-handler
                 (let ([orig (manager-trace-handler)])
                   (lambda (s)
                     (when (regexp-match? #rx"retrying" s) (display "RETRY\n"))
                     (orig s))))))

(define (test-all)
  ;; a non-module script whose own file operation fails runs once
  (let ()
    (define dir (make-temporary-directory "cm-retry-~a"))
    (write-file! (build-path dir "s.rktl")
                 (string-append "(display \"script body runs\\n\")\n"
                                (format "(open-input-file ~s)\n"
                                        (path->string (build-path dir "no-such-file")))))
    (define-values (status out err secs)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" (format "~s"
                        `(parameterize ([current-load/use-compiled
                                         (make-compilation-manager-load/use-compiled-handler)])
                           (with-handlers ([exn:fail:filesystem? (lambda (e) (display "raised\n"))])
                             (load/use-compiled ,(path->string (build-path dir "s.rktl"))))))))
    (define runs (length (regexp-match* #rx"script body runs" out)))
    (check "script with a failing file operation"
           (and (eqv? status 0) (= runs 1) (regexp-match? #rx"raised" out))
           "status ~a, body ran ~a times\n~a~a" status runs out err)
    (delete-directory/files dir))

  ;; a module whose dependency's dependency is gone fails promptly,
  ;; without retries at each level
  (let ()
    (define dir (make-temporary-directory "cm-retry-~a"))
    (define (mod name req)
      (write-file! (build-path dir (format "~a.rkt" name))
                   (format "~s\n" `(module ,name '#%kernel
                                     ,@(if req `((#%require ,(format "~a.rkt" req))) '())))))
    (mod 'a 'b)
    (mod 'b 'c)
    (mod 'c #f)
    (define-values (s1 o1 e1 t1)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" (format "(managed-compile-zo ~s)" (path->string (build-path dir "a.rkt")))))
    (unless (eqv? s1 0) (error 'cm-load-retry "setup compile failed\n~a~a" o1 e1))
    (delete-file (build-path dir "c.rkt"))
    (delete-file (build-path dir "compiled" "c_rkt.zo"))
    (delete-file (build-path dir "compiled" "c_rkt.dep"))
    ;; make a and b out of date, so that the manager reloads them
    (for ([f '("a.rkt" "b.rkt")])
      (file-or-directory-modify-seconds (build-path dir f) (+ (current-seconds) 5)))
    (define-values (status out err secs)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" count-retries
           "-e" (format "(managed-compile-zo ~s)" (path->string (build-path dir "a.rkt")))))
    (define retries (length (regexp-match* #rx"RETRY" out)))
    (check "missing transitive dependency"
           (and (not (eqv? status 0)) (= retries 0))
           "status ~a, ~a retries\n~a~a" status retries out err)
    (delete-directory/files dir))

;; the case the retry is for: the chosen compiled file is gone when
  ;; the load opens it; the manager rebuilds it and the module runs once
  (let ()
    (define dir (make-temporary-directory "cm-retry-~a"))
    (define a (build-path dir "a.rkt"))
    (write-file! a (format "~s\n" '(module a '#%kernel (display "a runs\n"))))
    (define-values (s1 o1 e1 t1)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" (format "(managed-compile-zo ~s)" (path->string a))))
    (unless (eqv? s1 0) (error 'cm-load-retry "setup compile failed\n~a~a" o1 e1))
    (define zo (build-path dir "compiled" "a_rkt.zo"))
    (define-values (status out err secs)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" count-retries
           "-e" (format "~s"
                        `(let ([orig (current-load)]
                               [first? #t])
                           ;; installed before the manager, so that the
                           ;; manager accepts it as the original handler
                           (current-load
                            (lambda (p n)
                              (when (and first?
                                         (let-values ([(b name d?) (split-path p)])
                                           (equal? name (string->path "a_rkt.zo"))))
                                (set! first? #f)
                                (delete-file p))
                              (orig p n)))
                           (parameterize ([current-load/use-compiled
                                           (make-compilation-manager-load/use-compiled-handler)])
                             (dynamic-require (string->path ,(path->string a)) #f))
                           (display (file-exists? (string->path ,(path->string zo))))))))
    (define runs (length (regexp-match* #rx"a runs" out)))
    (define retries (length (regexp-match* #rx"RETRY" out)))
    (check "compiled file gone at open"
           (and (eqv? status 0) (= runs 1) (= retries 1) (regexp-match? #rx"#t$" out))
           "status ~a, body ran ~a times, ~a retries\n~a~a" status runs retries out err)
    (delete-directory/files dir))

;; the same for a dependency, while the dependent is compiled: the
  ;; failed open is reported as a missing module during expansion
  (let ()
    (define dir (make-temporary-directory "cm-retry-~a"))
    (define a (build-path dir "a.rkt"))
    (define b (build-path dir "b.rkt"))
    (write-file! a (format "~s\n" '(module a '#%kernel (#%require "b.rkt"))))
    (write-file! b (format "~s\n" '(module b '#%kernel (display "b runs\n"))))
    (define-values (s1 o1 e1 t1)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" (format "(managed-compile-zo ~s)" (path->string b))))
    (unless (eqv? s1 0) (error 'cm-load-retry "setup compile failed\n~a~a" o1 e1))
    (define-values (status out err secs)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" count-retries
           "-e" (format "~s"
                        `(let ([orig (current-load)]
                               [first? #t])
                           (current-load
                            (lambda (p n)
                              (when (and first?
                                         (let-values ([(b name d?) (split-path p)])
                                           (equal? name (string->path "b_rkt.zo"))))
                                (set! first? #f)
                                (delete-file p))
                              (orig p n)))
                           (managed-compile-zo ,(path->string a))
                           (display (file-exists? (build-path ,(path->string dir) "compiled" "a_rkt.zo")))))))
    (define retries (length (regexp-match* #rx"RETRY" out)))
    (check "dependency's compiled file gone at open"
           (and (eqv? status 0) (= retries 1) (regexp-match? #rx"#t$" out))
           "status ~a, ~a retries\n~a~a" status retries out err)
    (delete-directory/files dir))

  ;; a compiled file that cannot be read (here: no permission) is not a
  ;; replaced one: the error surfaces, without retries and without
  ;; loading the source instead
  (let ()
    (define dir (make-temporary-directory "cm-retry-~a"))
    (define a (build-path dir "a.rkt"))
    (write-file! a (format "~s\n" '(module a '#%kernel (display "a runs\n"))))
    (define-values (s1 o1 e1 t1)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" (format "(managed-compile-zo ~s)" (path->string a))))
    (unless (eqv? s1 0) (error 'cm-load-retry "setup compile failed\n~a~a" o1 e1))
    (define zo (build-path dir "compiled" "a_rkt.zo"))
    (define-values (status out err secs)
      (run dir "-l" "racket/base" "-l" "compiler/cm"
           "-e" count-retries
           "-e" (format "~s"
                        `(let ([orig (current-load)]
                               [first? #t])
                           (current-load
                            (lambda (p n)
                              (when (and first?
                                         (let-values ([(b name d?) (split-path p)])
                                           (equal? name (string->path "a_rkt.zo"))))
                                (set! first? #f)
                                (file-or-directory-permissions p 0))
                              (orig p n)))
                           (parameterize ([current-load/use-compiled
                                           (make-compilation-manager-load/use-compiled-handler)])
                             (dynamic-require (string->path ,(path->string a)) #f))))))
    (when (file-exists? zo) (file-or-directory-permissions zo #o600))
    (define retries (length (regexp-match* #rx"RETRY" out)))
    (define runs (length (regexp-match* #rx"a runs" out)))
    (check "unreadable compiled file"
           (and (not (eqv? status 0)) (= retries 0) (= runs 0))
           "status ~a, ~a retries, body ran ~a times\n~a~a" status retries runs out err)
    (delete-directory/files dir))

  (unless (zero? failures)
    (error 'cm-load-retry "~a case(s) failed" failures)))

(module+ test
  (test-all))
