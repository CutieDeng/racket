#lang racket/base
(require racket/port
         racket/system
         rackunit)

;; Printing with the VM's built-in pvector printer, which is in use only
;; until `racket/pvector` is instantiated in a place. A raco test host
;; instantiates it, so the printing happens in a subprocess that loads
;; only `racket/base`.

(define (run-script script)
  (define out (open-output-string))
  (define err (open-output-string))
  (define ok?
    (parameterize ([current-output-port out]
                   [current-error-port err])
      (system* (find-system-path 'exec-file)
               "-l" "racket/base"
               "-e" (format "~s" script))))
  (values ok? (get-output-string out) (get-output-string err)))

(module+ test
  ;; BC without places: the fast cycle check in print.c ran with the
  ;; enclosing containers' type tags negated and allocated when it met a
  ;; pvector, so a collection during that allocation corrupted the heap
  ;; (exit by SIGSEGV)
  (define-values (ok? out err)
    (run-script
     '(let ()
        (define n 300000)
        (define src (let ([o (open-output-string)])
                      (write-string "#pvector(" o)
                      (for ([i n]) (write i o) (write-string " " o))
                      (write-string ")" o)
                      (get-output-string o)))
        (define pv (read (open-input-string src)))
        (when (module-declared? 'racket/pvector #f)
          (error 'test "racket/pvector should not be loaded"))
        (for ([round 200])
          (define junk (for/list ([i (random 5000)]) (make-vector 3 i)))
          (define v (vector (vector (box round) pv) (make-vector 4 round)))
          (write v (open-output-bytes))
          (unless (equal? (vector-ref (vector-ref v 0) 0) (box round))
            (error 'corrupt "round ~a" round)))
        (display "survived"))))
  (check-true ok? (format "subprocess failed: ~a" err))
  (check-equal? out "survived"))
