#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../syntax/component/validator.rkt"
         "../syntax/util/bitfield-alias.rkt"
         "../semantic/component/use-def.rkt")

;; validator 通过相对路径加载数据文件，确保 cwd 为项目根目录
(define project-root
  (simplify-path (build-path (syntax-source #'here) 'up 'up)))

;; ============================================================
;; UBFM/SBFM/BFM 位域别名 单元测试
;; ============================================================

(define (xreg id) (ast-reg 'x id #f #f #f #f no-srcloc))
(define (wreg id) (ast-reg 'w id #f #f #f #f no-srcloc))
(define (vxreg name) (ast-reg 'x name #f #f #f #f no-srcloc))
(define (imm v) (ast-imm v no-srcloc))
(define (make-ins mnem . operands)
  (ast-ins mnem #f operands no-srcloc))

;; 改写结果: (target immr imms)
(define (rewrite-fields mnem . operands)
  (match (bitfield-alias-rewrite mnem operands)
    [(list 'ok target ops)
     (list target (ast-imm-value (third ops)) (ast-imm-value (fourth ops)))]
    [other other]))

(define (ok? ins) (validation-ok? (validate-instruction ins)))

(define (role-of ins idx)
  (operand-ref-role (list-ref (use-def-result-operands (extract-use-def ins)) idx)))

(define bitfield-alias-tests
  (test-suite
   "位域别名"

   (test-suite
    "immr/imms 计算 (ARM ARM 别名定义)"

    (test-case "移位"
      (check-equal? (rewrite-fields 'lsl (xreg 0) (xreg 1) (imm 4)) '(ubfm 60 59))
      (check-equal? (rewrite-fields 'lsl (wreg 0) (wreg 1) (imm 4)) '(ubfm 28 27))
      (check-equal? (rewrite-fields 'lsl (xreg 0) (xreg 1) (imm 0)) '(ubfm 0 63))
      (check-equal? (rewrite-fields 'lsr (xreg 0) (xreg 1) (imm 4)) '(ubfm 4 63))
      (check-equal? (rewrite-fields 'asr (wreg 0) (wreg 1) (imm 31)) '(sbfm 31 31)))

    (test-case "提取与插入"
      (check-equal? (rewrite-fields 'ubfx (xreg 0) (xreg 1) (imm 4) (imm 8)) '(ubfm 4 11))
      (check-equal? (rewrite-fields 'sbfx (wreg 0) (wreg 1) (imm 4) (imm 8)) '(sbfm 4 11))
      (check-equal? (rewrite-fields 'bfxil (xreg 0) (xreg 1) (imm 0) (imm 64)) '(bfm 0 63))
      (check-equal? (rewrite-fields 'ubfiz (xreg 0) (xreg 1) (imm 4) (imm 8)) '(ubfm 60 7))
      (check-equal? (rewrite-fields 'sbfiz (wreg 0) (wreg 1) (imm 0) (imm 8)) '(sbfm 0 7))
      (check-equal? (rewrite-fields 'bfi (xreg 0) (xreg 1) (imm 4) (imm 8)) '(bfm 60 7)))

    (test-case "bfc: Rn 为零寄存器"
      (match (bitfield-alias-rewrite 'bfc (list (xreg 0) (imm 4) (imm 8)))
        [(list 'ok target ops)
         (check-equal? target 'bfm)
         (check-equal? (ast-reg-id (second ops)) 'zr)
         (check-equal? (ast-reg-kind (second ops)) 'x)
         (check-equal? (map ast-imm-value (cddr ops)) '(60 7))]))

    (test-case "越界给出具体消息"
      (for ([args (list (list 'lsl (xreg 0) (xreg 1) (imm 64))
                        (list 'lsl (wreg 0) (wreg 1) (imm 32))
                        (list 'lsr (xreg 0) (xreg 1) (imm -1))
                        (list 'ubfx (xreg 0) (xreg 1) (imm 60) (imm 8))
                        (list 'ubfx (xreg 0) (xreg 1) (imm 4) (imm 0))
                        (list 'bfi (wreg 0) (wreg 1) (imm 32) (imm 1))
                        (list 'bfc (xreg 0) (imm 0) (imm 65)))])
        (match (bitfield-alias-rewrite (car args) (cdr args))
          [(list 'error msg)
           (check-true (string-contains? msg (symbol->string (car args))) msg)]
          [other (fail (format "~a: ~a" args other))])))

    (test-case "非 GPR 位域形状不处理"
      (check-false (bitfield-alias-rewrite 'lsl (list (xreg 0) (xreg 1) (xreg 2))))
      (check-false (bitfield-alias-rewrite 'add (list (xreg 0) (xreg 1) (imm 2))))))

   (test-suite
    "validate-instruction"

    (test-case "合法别名"
      (for ([ins (list (make-ins 'lsl (xreg 0) (xreg 1) (imm 4))
                       (make-ins 'lsl (wreg 0) (wreg 1) (imm 31))
                       (make-ins 'lsr (xreg 0) (xreg 1) (imm 63))
                       (make-ins 'asr (wreg 0) (wreg 1) (imm 4))
                       (make-ins 'ubfx (xreg 0) (xreg 1) (imm 4) (imm 8))
                       (make-ins 'sbfx (wreg 0) (wreg 1) (imm 0) (imm 32))
                       (make-ins 'bfxil (xreg 0) (xreg 1) (imm 4) (imm 8))
                       (make-ins 'ubfiz (xreg 0) (xreg 1) (imm 4) (imm 8))
                       (make-ins 'sbfiz (xreg 0) (xreg 1) (imm 63) (imm 1))
                       (make-ins 'bfi (xreg 0) (xreg 1) (imm 4) (imm 8))
                       (make-ins 'bfc (xreg 0) (imm 4) (imm 8))
                       (make-ins 'bfc (wreg 0) (imm 0) (imm 32))
                       (make-ins 'sxtb (xreg 0) (wreg 1))
                       (make-ins 'sxth (xreg 0) (wreg 1))
                       (make-ins 'sxtw (xreg 0) (wreg 1)))])
        (check-true (ok? ins) (ast->string ins))))

    (test-case "越界拒绝"
      (for ([ins (list (make-ins 'lsl (xreg 0) (xreg 1) (imm 64))
                       (make-ins 'lsl (wreg 0) (wreg 1) (imm 32))
                       (make-ins 'asr (xreg 0) (xreg 1) (imm -1))
                       (make-ins 'ubfx (xreg 0) (xreg 1) (imm 60) (imm 8))
                       (make-ins 'ubfx (wreg 0) (wreg 1) (imm 4) (imm 0))
                       (make-ins 'bfi (wreg 0) (wreg 1) (imm 32) (imm 1))
                       (make-ins 'bfc (xreg 0) (imm 0) (imm 65)))])
        (define result (validate-instruction ins))
        (check-true (validation-error? result) (ast->string ins))
        (check-true (string-contains? (or (validation-result-error-message result) "")
                                      (symbol->string (ast-ins-mnemonic ins)))
                    (format "~a" (validation-result-error-message result)))))

    (test-case "寄存器宽度不一致拒绝"
      (check-false (ok? (make-ins 'lsl (xreg 0) (wreg 1) (imm 4))))
      (check-false (ok? (make-ins 'ubfx (wreg 0) (xreg 1) (imm 4) (imm 8)))))

    (test-case "寄存器移位形式不受影响"
      (check-true (ok? (make-ins 'lsl (xreg 0) (xreg 1) (xreg 2))))
      (check-true (ok? (make-ins 'lsr (wreg 0) (wreg 1) (wreg 2))))))

   (test-suite
    "use-def 角色"

    (test-case "移位/提取: Rd 只写"
      (for ([ins (list (make-ins 'lsl (vxreg 'd) (vxreg 's) (imm 4))
                       (make-ins 'asr (vxreg 'd) (vxreg 's) (imm 4))
                       (make-ins 'ubfx (vxreg 'd) (vxreg 's) (imm 4) (imm 8))
                       (make-ins 'sbfiz (vxreg 'd) (vxreg 's) (imm 4) (imm 8)))])
        (check-equal? (role-of ins 0) 'def (ast->string ins))
        (check-equal? (role-of ins 1) 'use (ast->string ins))))

    (test-case "插入/清除: Rd 读改写"
      (for ([ins (list (make-ins 'bfi (vxreg 'd) (vxreg 's) (imm 4) (imm 8))
                       (make-ins 'bfxil (vxreg 'd) (vxreg 's) (imm 4) (imm 8))
                       (make-ins 'bfm (vxreg 'd) (vxreg 's) (imm 4) (imm 8))
                       (make-ins 'bfc (vxreg 'd) (imm 4) (imm 8)))])
        (check-equal? (role-of ins 0) 'def+use (ast->string ins))))

    (test-case "bfi/bfxil 源操作数为 use"
      (check-equal? (role-of (make-ins 'bfi (vxreg 'd) (vxreg 's) (imm 4) (imm 8)) 1) 'use)))))

;; ============================================================
;; 执行
;; ============================================================

(module+ main
  (parameterize ([current-directory project-root])
    (void (run-tests bitfield-alias-tests))))

(module+ test
  (parameterize ([current-directory project-root])
    (void (run-tests bitfield-alias-tests))))
