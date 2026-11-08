#lang racket/base

(require "../util/spec.rkt")   ; 纯定义 (P2b)
;; x86-64 instruction specification backed by the XED-derived table
;; (xed-x86.rktd in the data directory of the section config, default x86/data,
;; produced by xed-convert.rkt; loaded on first use, one per instance). Provides form lookup,
;; operand matching for Intel-syntax operand lists, and use/def extraction
;; (explicit operands, implicit operands, EFLAGS).
(require racket/list racket/string racket/match
         "../../system/util/config.rkt")
;; match-form, spec-forms: forwarders of the interface (x86/util/spec.rkt)
(provide make-x86-spec-implementation match-form spec-forms form-isa-set form-flags form-operands
         (struct-out operand-shape) classify-lookup instr-use-def
         reg-name->class reg-name-info gpr64-names form-evex? operands-need-evex? canonical-mnemonic)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-x86-spec-implementation cfg)
  ;; ---------------------------------------------------------------- table
  (define the-table #f)
  (define (load-spec [path (build-path (x86-spec-config-data-dir cfg) "xed-x86.rktd")])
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
  (x86-spec-impl match-form spec-forms))
