#lang racket/base

;; x86-64 instruction specification backed by the XED-derived table
;; (data/xed-x86.rktd, produced by xed-convert.rkt). Provides form lookup,
;; operand matching for Intel-syntax operand lists, and use/def extraction
;; (explicit operands, implicit operands, EFLAGS).

(require "../util/spec.rkt")   ; 纯定义 (P2b)
(require racket/list racket/string racket/runtime-path racket/match)
(provide load-spec spec-forms match-form form-isa-set form-flags form-operands
         (struct-out operand-shape) classify-lookup instr-use-def
         reg-name->class reg-name-info gpr64-names form-evex? operands-need-evex? canonical-mnemonic)

(define-runtime-path data-dir "../data")

;; ---------------------------------------------------------------- table
(define the-table #f)
(define (load-spec [path (build-path data-dir "xed-x86.rktd")])
  (unless the-table
    (define l (call-with-input-file path read))
    (define h (make-hasheq))
    (for ([e l]) (hash-set! h (car e) (cdr e)))
    (set! the-table h))
  the-table)
(define (spec-forms mnemonic)
  (define ic (cond [(assq mnemonic iclass-aliases) => cdr]
                   [else (string->symbol (string-upcase (symbol->string (canonical-mnemonic mnemonic))))]))
  (define e (hash-ref (load-spec) ic #f))
  (if e (hash-ref e 'forms) '()))
(define (match-form mnemonic u-ops)
  (define needs-mask? (ormap masked? u-ops))
  (define cands
    (for/list ([f (spec-forms mnemonic)]
               #:when (let ([shapes (form-shapes f)])
                        (and (= (length shapes) (length u-ops))
                             (andmap operand-matches? shapes u-ops)
                             (or (not needs-mask?) (form-accepts-mask? f)))))
      f))
  (and (pair? cands) (argmin (lambda (f) (form-rank f u-ops)) cands)))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring-x86.rkt 装上)
(provide x86-spec-implementation)
(define x86-spec-implementation
  (x86-spec-impl match-form))
