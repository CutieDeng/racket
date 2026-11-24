#lang racket/base
(require racket/file
         racket/port
         racket/system
         rackunit)

;; On macOS, rktio loads CoreFoundation on the first locale-sensitive
;; call. Several places can make that call at the same time; the
;; loading must happen exactly once and be complete before any of them
;; uses it. A process that has already made a locale call has the
;; library loaded, so each round runs in a fresh subprocess.

(define worker-module
  '(module worker racket/base
     (require racket/place)
     (provide main worker)
     (define (worker ch)
       (place-channel-get ch) ; barrier: start the first calls together
       (place-channel-put ch (list (string-locale-upcase "straße")
                                   (string-locale-ci=? "a" "A")
                                   (string-locale<? "a" "B"))))
     (define (main n)
       (define ps (for/list ([i n])
                    (dynamic-place (quote-module-path-file) 'worker)))
       (sleep 0.5)
       (for ([p ps]) (place-channel-put p 'go))
       (write (for/list ([p ps]) (place-channel-get p))))
     (define-syntax-rule (quote-module-path-file)
       (variable-reference->module-source (#%variable-reference)))))

(define (run-round dir n)
  (define file (build-path dir "worker.rkt"))
  (define out (open-output-string))
  (define err (open-output-string))
  (define ok?
    (parameterize ([current-output-port out]
                   [current-error-port err])
      (system* (find-system-path 'exec-file)
               "-l" "racket/base"
               "-e" (format "((dynamic-require (string->path ~s) 'main) ~a)"
                            (path->string file) n))))
  (values ok? (get-output-string out) (get-output-string err)))

(module+ test
  (when (eq? (system-type 'os) 'macosx)
    (define dir (make-temporary-directory))
    (dynamic-wind
     void
     (lambda ()
       (with-output-to-file (build-path dir "worker.rkt")
         (lambda () (write worker-module)))
       (for ([round (in-range 5)])
         (define-values (ok? out err) (run-round dir 8))
         (check-true ok? (format "round ~a exited abnormally: ~a" round err))
         (when ok?
           (define results (with-input-from-string out read))
           (check-equal? (length results) 8)
           (for ([r (in-list results)])
             (check-equal? r '("STRASSE" #t #t))))))
     (lambda ()
       (delete-directory/files dir)))))
