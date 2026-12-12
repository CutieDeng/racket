#lang racket/base

;; x86-64 instruction specification backed by the XED-derived table
;; (xed-x86.rktd in the data directory of the section config, default x86/data,
;; produced by xed-convert.rkt; loaded on first use, one per instance). Provides form lookup,
;; operand matching for Intel-syntax operand lists, and use/def extraction
;; (explicit operands, implicit operands, EFLAGS).
(require "../util/spec.rkt")
(require racket/list racket/string racket/match
         "../../system/util/config.rkt")
;; match-form, spec-forms: forwarders of the interface (x86/util/spec.rkt)
(provide make-x86-spec-implementation match-form spec-forms spec-category form-isa-set form-flags form-operands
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
  (define (spec-entry mnemonic)
    (define ic (cond [(assq mnemonic iclass-aliases) => cdr]
                     [else (string->symbol (string-upcase (symbol->string (canonical-mnemonic mnemonic))))]))
    (hash-ref (load-spec) ic #f))
  (define (spec-forms mnemonic)
    (define e (spec-entry mnemonic))
    (define own (if e (hash-ref e 'forms) '()))
    (define more
      (for*/list ([ic (cond [(assq mnemonic extra-iclasses) => cdr] [else '()])]
                  [x (in-value (hash-ref (load-spec) ic #f))] #:when x
                  [f (hash-ref x 'forms)])
        f))
    (define all (append own more))
    (append all (swapped-forms mnemonic all)))
  ;; XED category of the instruction class (BINARY, SSE, XSAVE, ...), #f for an unknown mnemonic
  (define (spec-category mnemonic)
    (define e (spec-entry mnemonic))
    (and e (hash-ref e 'category #f)))
  (define (match-form mnemonic u-ops)
    (define needs-mask? (ormap masked? u-ops))
    (define cands
      (for/list ([f (spec-forms mnemonic)]
                 #:when (let ([shapes (form-shapes f)])
                          (and (= (length shapes) (length u-ops))
                               (andmap operand-matches? shapes u-ops)
                               (or (not needs-mask?) (form-accepts-mask? f))
                               (or needs-mask? (not (form-requires-mask? f)))
                               (not (and (form-requires-mask? f)
                                         (for/or ([u u-ops]) (and (assq 'z (operand-decors u)) #t)))))))
        f))
    (and (pair? cands) (argmin (lambda (f) (form-rank f u-ops)) cands)))
  (x86-spec-impl match-form spec-forms spec-category))
