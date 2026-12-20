#lang racket/base
;; Counts of the results in an Autobahn index.json, then the cases that are not OK.
;;   racket summary.rkt index.json      exits 1 when a case is FAILED
(module test racket/base)

(module main racket/base
  (require json racket/list racket/string)
  (define index (call-with-input-file (vector-ref (current-command-line-arguments) 0) read-json))
  (define cases (for*/list ([(agent cs) (in-hash index)] [(id r) (in-hash cs)]) (cons (symbol->string id) r)))
  (define (case<? a b)
    (define (key s) (map string->number (string-split s ".")))
    (let loop ([x (key a)] [y (key b)])
      (cond [(null? x) (pair? y)] [(null? y) #f] [(< (car x) (car y)) #t] [(> (car x) (car y)) #f] [else (loop (cdr x) (cdr y))])))
  (define sorted (sort cases case<? #:key car))
  (define (count-by key)
    (for/fold ([h (hash)]) ([c sorted]) (hash-update h (hash-ref (cdr c) key) add1 0)))
  (printf "cases: ~a\nbehavior: ~s\nbehaviorClose: ~s\n" (length sorted) (count-by 'behavior) (count-by 'behaviorClose))
  (for ([c sorted]
        #:unless (and (equal? (hash-ref (cdr c) 'behavior) "OK") (equal? (hash-ref (cdr c) 'behaviorClose) "OK")))
    (printf "  ~a ~a ~a\n" (car c) (hash-ref (cdr c) 'behavior) (hash-ref (cdr c) 'behaviorClose)))
  (when (for/or ([c sorted]) (equal? (hash-ref (cdr c) 'behavior) "FAILED")) (exit 1)))
