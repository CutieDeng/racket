#lang racket/base
;; A program that uses only racket/base gets pvectors from `read`
;; (`#pvector` literals are accepted by default), so pvectors print in
;; the readable forms of racket/pvector also before that library is
;; loaded, on both VMs: `write` gives a literal that reads back, also
;; for the two-element bodies that need the escaped form, `display` and
;; `print` give a `pvector` expression.

(require racket/port
         compiler/find-exe)

(define program
  '(module base-print racket/base
     (define (show s)
       (define pv (read (open-input-string s)))
       (write (list (format "~s" pv)
                    (format "~a" pv)
                    (format "~v" pv)
                    (equal? pv (read (open-input-string (format "~s" pv)))))))
     (for ([s (in-list '("#pvector(1 2 (3))"
                         "#pvector()"
                         "#pvector((#f ((0 1))) #f)"
                         "#pvector((Empty ()) #f)"
                         "#pvector((x (#:allow-forward-refs ((0 1)))) #f)"
                         "#pvector(((1) #f) #f)"
                         "#pvector(#f x)"))])
       (show s)
       (newline))))

(define (run dir)
  (define file (build-path dir "base-print.rkt"))
  (call-with-output-file file #:exists 'truncate (lambda (o) (write program o)))
  (define-values (p out in err)
    (subprocess #f #f #f (find-exe) (path->string file)))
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
  (values (subprocess-status p)
          (for/list ([l (in-list (regexp-split #rx"\n" (unbox out-box)))]
                     #:unless (equal? l ""))
            (read (open-input-string l)))
          (unbox err-box)))

(module+ test
  (require racket/file rackunit)
  (define dir (make-temporary-directory "pvector-print-base-~a"))
  (define-values (status lines err) (run dir))
  (delete-directory/files dir)
  (check-equal? status 0 err)
  (check-equal? lines
                '(("#pvector(1 2 (3))" "(pvector 1 2 (3))" "(pvector 1 2 '(3))" #t)
                  ("#pvector()" "(pvector)" "(pvector)" #t)
                  ("#pvector((#f ((0 1))) #f)" "(pvector #f ((0 1)))" "(pvector #f '((0 1)))" #t)
                  ("#pvector((Empty ()) #f)" "(pvector Empty ())" "(pvector 'Empty '())" #t)
                  ("#pvector((x (#:allow-forward-refs ((0 1)))) #f)"
                   "(pvector x (#:allow-forward-refs ((0 1))))"
                   "(pvector 'x '(#:allow-forward-refs ((0 1))))"
                   #t)
                  ("#pvector(((1) #f) #f)" "(pvector (1) #f)" "(pvector '(1) #f)" #t)
                  ("#pvector(#f x)" "(pvector #f x)" "(pvector #f 'x)" #t))))
