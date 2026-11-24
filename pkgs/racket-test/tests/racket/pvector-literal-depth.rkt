#lang racket/base
(require racket/pvector
         racket/system
         rackunit)

;; The `#:allow-forward-refs` form of a raw pvector literal parses
;; definitions on demand. A chain of references must not exhaust the C
;; stack (BC parsed it by unbounded C recursion and crashed), and the
;; bound must not reject valid literals.

;; ids 1 .. n-1 each refer to the next one; the chain ends in a Node/val
(define (chain-literal-text n)
  (define o (open-output-string))
  (write-string "#pvector(0 (#:allow-forward-refs (" o)
  (write-string "(0 (Single 1))" o)
  (for ([k (in-range 1 n)])
    (fprintf o " (~a (Node 4 ~a ~a))" k (add1 k) (add1 k)))
  (fprintf o " (~a (Node/val 2 a b))" n)
  (write-string ")))" o)
  (get-output-string o))

(module+ test
  ;; a long chain is an ordinary read error; run it in a subprocess so a
  ;; crash shows up as a failed check instead of ending this process
  (for ([n (in-list '(10 5000 20000 100000))])
    (define out (open-output-string))
    (define err (open-output-string))
    (define ok?
      (parameterize ([current-input-port (open-input-string (chain-literal-text n))]
                     [current-output-port out]
                     [current-error-port err])
        (system* (find-system-path 'exec-file)
                 "-l" "racket/base"
                 "-e" (format "~s"
                              '(display
                                (with-handlers ([exn:fail:read? (lambda (e) 'read-error)])
                                  (read)
                                  'no-error))))))
    (check-true ok? (format "chain of ~a: subprocess failed: ~a" n (get-output-string err)))
    (check-equal? (get-output-string out) "read-error" (format "chain of ~a" n)))

  ;; a valid literal of a large pvector, with its definitions in reverse
  ;; order so that resolving the root walks the longest chains
  (define pv (for/fold ([p (pvector 0 1 2)]) ([i (in-range 20)])
               (pvector-append p p)))
  (define d (pvector->literal-datum pv))
  (define forward (list (car d)
                        (list '#:allow-forward-refs (reverse (cadr d)))))
  (check-equal? (literal-datum->pvector forward) pv))
