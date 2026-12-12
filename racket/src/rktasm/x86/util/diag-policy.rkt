#lang racket/base
;; What is done with the suspicious records of the x86-64 register allocator (x86/util/diag.rkt):
;; 'ignore, 'report (print, carry on) or 'error, per category. The defaults are data
;; (config/x86-diagnostics.rktd, read by x86/component/diag.rkt); the driver builds a policy
;; from them and its command line. The allocator does not require this module.
(require racket/list racket/string "diag.rkt")
(provide datum->diagnostic-table diagnostic-actions make-diagnostic-policy diagnostic-action
         diagnostic->string diagnostic-note-line (struct-out diagnostic) (struct-out exn:fail:x86-alloc))

(define diagnostic-actions '(ignore report error))

;; the entries of the data file, ((CATEGORY ACTION "description") ...), -> the same list, checked:
;; exactly the categories the allocator can note, each once, each with a known action
(define (datum->diagnostic-table entries)
  (define (bad fmt . args) (error 'x86-diagnostics "defaults: ~a" (apply format fmt args)))
  (for ([e entries])
    (unless (and (list? e) (= 3 (length e)) (symbol? (car e)) (symbol? (cadr e)) (string? (caddr e)))
      (bad "expected (CATEGORY ACTION \"description\"), got ~s" e))
    (unless (memq (car e) suspicious-category-ids) (bad "unknown category ~a" (car e)))
    (unless (memq (cadr e) diagnostic-actions) (bad "unknown action ~a for ~a" (cadr e) (car e))))
  (let ([dup (check-duplicates (map car entries))]) (when dup (bad "category ~a listed twice" dup)))
  (for ([c suspicious-category-ids] #:unless (assq c entries)) (bad "category ~a is missing" c))
  entries)

;; table: a checked table; default: an action for every category, or #f to keep the table's;
;; overrides: (listof (cons category action)), the last one for a category wins
;; -> policy, or raises exn:fail with every problem of the arguments in one message
(define (make-diagnostic-policy table default overrides)
  (define problems
    (append
     (if (or (not default) (memq default diagnostic-actions)) '() (list (format "unknown action ~a" default)))
     (for/list ([o overrides] #:unless (assq (car o) table))
       (format "unknown suspicious category ~a" (car o)))
     (for/list ([o overrides] #:unless (memq (cdr o) diagnostic-actions))
       (format "unknown action ~a for ~a" (cdr o) (car o)))))
  (unless (null? problems)
    (error 'x86-diagnostics "~a (categories: ~a; actions: ~a)" (string-join problems "; ")
           (string-join (map (lambda (c) (symbol->string (car c))) table) " ")
           (string-join (map symbol->string diagnostic-actions) " ")))
  (for/hasheq ([c table])
    (values (car c) (cond [(assq (car c) (reverse overrides)) => cdr] [else (or default (cadr c))]))))

;; what the policy says for a suspicious record
(define (diagnostic-action policy d)
  (hash-ref policy (diagnostic-category d)
            (lambda () (error 'x86-diagnostics "category ~a is not in the category table" (diagnostic-category d)))))

(define (diagnostic->string d)
  (format "~a~a[~a] ~a~a"
          (if (diagnostic-line d) (format "line ~a: " (diagnostic-line d)) "")
          (if (diagnostic-fn d) (format "~a: " (diagnostic-fn d)) "")
          (diagnostic-category d)
          (if (diagnostic-text d) (format "~a: " (diagnostic-text d)) "")
          (diagnostic-message d)))
;; the remark that goes with a record, as a line of its own; "" when there is none
(define (diagnostic-note-line d)
  (if (diagnostic-note d) (format "  note: ~a\n" (diagnostic-note d)) ""))
