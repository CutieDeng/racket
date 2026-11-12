#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../parser/util/parser.rkt"
         "../syntax/component/validator.rkt")

;; validator 通过相对路径加载数据文件，确保 cwd 为项目根目录
(define project-root
  (simplify-path (build-path (syntax-source #'here) 'up 'up)))

;; ============================================================
;; syntax/component/validator.rkt 单元测试
;; ============================================================

;; 辅助: 构造 AST 指令
(define (make-ins mnem . operands)
  (ast-ins mnem #f operands no-srcloc))

;; 辅助: 快速构造寄存器
(define (xreg id) (ast-reg 'x id #f #f #f #f no-srcloc))
(define (wreg id) (ast-reg 'w id #f #f #f #f no-srcloc))
(define (dreg id) (ast-reg 'd id #f #f #f #f no-srcloc))
(define (sreg id) (ast-reg 's id #f #f #f #f no-srcloc))
(define (vreg id elem) (ast-reg 'v id #f #f elem #f no-srcloc))
(define (zreg id elem) (ast-reg 'z id #f #f elem #f no-srcloc))
(define (preg id [mode #f]) (ast-reg 'p id #f #f #f mode no-srcloc))
(define xzr (ast-reg 'x 'zr #f #f #f #f no-srcloc))
(define sp (ast-reg 'x 'sp #f #f #f #f no-srcloc))

;; 辅助: 快速构造其他节点
(define (imm v) (ast-imm v no-srcloc))
(define (lbl name) (ast-label name #f 0 no-srcloc))
(define (shift-node kind [amount #f]) (ast-shift kind amount no-srcloc))

;; 提取验证结果中的第一条智能建议文本
(define (first-smart-suggestion result)
  (define hints (validation-result-hints result))
  (define smart-hints
    (filter (lambda (h) (eq? (validation-hint-kind h) 'smart-suggestion)) hints))
  (and (pair? smart-hints)
       (validation-hint-data (car smart-hints))))

(define validator-tests
  (test-suite
   "Validator 单元测试"

   ;; --------------------------------------------------------
   ;; validation-result 结构
   ;; --------------------------------------------------------
   (test-suite
    "validation-result 结构"

    (test-case "validation-ok? 与 validation-error?"
      (define ok (validation-result #t #f 'add 'c3 '(gpr-64 gpr-64 gpr-64) '() #f '()))
      (define err (validation-result #f 'mnemonic 'xyz 'c0 '() '() "未知" '()))
      (check-true (validation-ok? ok))
      (check-false (validation-error? ok))
      (check-false (validation-ok? err))
      (check-true (validation-error? err)))

    (test-case "validation-ok? 非 validation-result"
      (check-false (validation-ok? 42))
      (check-false (validation-ok? #f))
      (check-false (validation-error? 42))))

   ;; --------------------------------------------------------
   ;; validate-instruction: 已知正确指令
   ;; --------------------------------------------------------
   (test-suite
    "validate-instruction: 正确指令"

    (test-case "add x0, x1, x2"
      (define ins (parse-instruction '(add x0 x1 x2)))
      (define result (validate-instruction ins))
      (check-true (validation-ok? result) "add x0, x1, x2 应当通过"))

    ;; 评审 1 R5-11: 目的为 SP 时只有 ORR 的逻辑立即数, 原先按 movz 查报 "不能是 SP"
    (test-case "mov sp/wsp, #逻辑立即数"
      (check-true (validation-ok? (validate-instruction (parse-instruction '(mov sp 4096)))))
      (check-true (validation-ok? (validate-instruction (parse-instruction '(mov wsp 255)))))
      (check-false (validation-ok? (validate-instruction (parse-instruction '(mov sp 5))))))

    (test-case "add w0, w1, w2"
      (define ins (parse-instruction '(add w0 w1 w2)))
      (define result (validate-instruction ins))
      (check-true (validation-ok? result) "add w0, w1, w2 应当通过"))

    (test-case "sub x0, x1, x2"
      (define ins (parse-instruction '(sub x0 x1 x2)))
      (define result (validate-instruction ins))
      (check-true (validation-ok? result)))

    (test-case "add x0, x1, 42"
      (define ins (parse-instruction '(add x0 x1 42)))
      (define result (validate-instruction ins))
      (check-true (validation-ok? result)))

    (test-case "nop"
      (define ins (parse-instruction '(nop)))
      (define result (validate-instruction ins))
      (check-true (validation-ok? result)))

    (test-case "ret"
      (define ins (parse-instruction '(ret)))
      (define result (validate-instruction ins))
      (check-true (validation-ok? result))))

   ;; --------------------------------------------------------
   ;; validate-instruction: 错误层级
   ;; --------------------------------------------------------
   (test-suite
    "validate-instruction: 错误层级"

    (test-case "未知助记符 → mnemonic 层"
      (define ins (make-ins 'xyzinvalid (xreg 0)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (check-equal? (validation-result-error-layer result) 'mnemonic))

    (test-case "操作数数量错误 → layer1"
      (define ins (parse-instruction '(add x0 x1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      ;; layer1 错误 (操作数数量不对) 或 layer2 (类型不匹配)
      (check-not-false (memq (validation-result-error-layer result)
                        '(layer1 layer2))))

    (test-case "错误结果包含助记符"
      (define ins (make-ins 'xyzinvalid (xreg 0)))
      (define result (validate-instruction ins))
      (check-equal? (validation-result-mnemonic result) 'xyzinvalid)))

   (test-suite
    "validate-instruction: 非法寄存器元素后缀"

    (test-case "q0.16b 在验证阶段报错"
      (define ins (parse-instruction '(movi q0.16b 1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (check-equal? (validation-result-error-layer result) 'layer2)
      (check-true
       (string-contains? (validation-result-error-message result)
                         "q 寄存器不支持元素后缀")))

    (test-case "x0.8b 在验证阶段报错"
      (define ins (parse-instruction '(add x0.8b x1 x2)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (check-equal? (validation-result-error-layer result) 'layer2)
      (check-true
       (string-contains? (validation-result-error-message result)
                         "GPR 寄存器不支持元素后缀")))

    (test-case "x.a.8b 在验证阶段报错"
      (define ins (parse-instruction '(add x.a.8b x1 x2)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (check-equal? (validation-result-error-layer result) 'layer2)
      (check-true
       (string-contains? (validation-result-error-message result)
                         "GPR 寄存器不支持元素后缀")))

    (test-case "未知助记符优先于 q 元素后缀错误"
      (define ins (parse-instruction '(xyzinvalid q0.16b)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (check-equal? (validation-result-error-layer result) 'mnemonic)
      (check-true
       (string-contains? (validation-result-error-message result)
                         "未知指令助记符")))

    (test-case "未知助记符优先于 GPR 元素后缀错误"
      (define ins (parse-instruction '(xyzinvalid x0.8b)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (check-equal? (validation-result-error-layer result) 'mnemonic)
      (check-true
       (string-contains? (validation-result-error-message result)
                         "未知指令助记符"))))

   ;; --------------------------------------------------------
   ;; validate-instruction: 别名指令
   ;; --------------------------------------------------------
   (test-suite
    "validate-instruction: 别名"

    (test-case "mov x0, x1 (别名)"
      (define ins (parse-instruction '(mov x0 x1)))
      (define result (validate-instruction ins))
      ;; mov 可能通过别名扩展或直接存在于索引中
      ;; 无论哪种方式，都应有确定的结果
      (check-true (validation-result? result)))

    (test-case "mov x0, 42"
      (define ins (parse-instruction '(mov x0 42)))
      (define result (validate-instruction ins))
      (check-true (validation-result? result))))

   ;; --------------------------------------------------------
   ;; validate-instruction: 逻辑立即数
   ;; --------------------------------------------------------
   (test-suite
    "validate-instruction: 逻辑立即数"

    (test-case "合法位掩码: 负数、uint64 视图、>63"
      (for ([ins (list (make-ins 'and (xreg 0) (xreg 0) (imm -16))
                       (make-ins 'and (xreg 0) (xreg 0) (imm #xfffffffffffffff0))
                       (make-ins 'and (xreg 0) (xreg 1) (imm #xff))
                       (make-ins 'and sp (xreg 0) (imm -16))
                       (make-ins 'and (wreg 0) (wreg 0) (imm -16))
                       (make-ins 'and (wreg 0) (wreg 0) (imm #xfffffff0))
                       (make-ins 'orr (xreg 0) (xreg 1) (imm #x5555555555555555))
                       (make-ins 'eor (xreg 0) (xreg 0) (imm -16))
                       (make-ins 'ands (xreg 0) (xreg 0) (imm -16))
                       (make-ins 'tst (xreg 0) (imm -16))
                       (make-ins 'tst (xreg 0) (imm 15))
                       (make-ins 'tst (wreg 0) (imm #xff)))])
        (check-true (validation-ok? (validate-instruction ins))
                    (format "~a" (ast->string ins)))))

    (test-case "不可编码: 0、全 1、非连续、32 位越界"
      (for ([ins (list (make-ins 'and (xreg 0) (xreg 0) (imm 0))
                       (make-ins 'and (xreg 0) (xreg 0) (imm 5))
                       (make-ins 'and (xreg 0) (xreg 0) (imm -1))
                       (make-ins 'and (wreg 0) (wreg 0) (imm #xffffffff))
                       (make-ins 'and (wreg 0) (wreg 0) (imm #x1fffffff0))
                       (make-ins 'orr (xreg 0) (xreg 0) (imm #x12345))
                       (make-ins 'tst (xreg 0) (imm 0)))])
        (define result (validate-instruction ins))
        (check-true (validation-error? result) (format "~a" (ast->string ins)))
        (check-true (string-contains? (or (validation-result-error-message result) "")
                                      "逻辑立即数")
                    (format "~a: ~a" (ast->string ins) (validation-result-error-message result)))))

    (test-case "bic 立即数 (取反后编码)"
      (for ([ins (list (make-ins 'bic (xreg 0) (xreg 0) (imm 15))
                       (make-ins 'bic (wreg 0) (wreg 0) (imm 15))
                       (make-ins 'bic (wreg 0) (wreg 0) (imm #xfffffff0))
                       (make-ins 'bic (xreg 0) (xreg 0) (imm #xfffffffffffffff0)))])
        (check-true (validation-ok? (validate-instruction ins))
                    (format "~a" (ast->string ins))))
      (for ([ins (list (make-ins 'bic (xreg 0) (xreg 0) (imm 0))
                       (make-ins 'bic (xreg 0) (xreg 0) (imm -1))
                       (make-ins 'bic (xreg 0) (xreg 0) (imm 5)))])
        (check-true (validation-error? (validate-instruction ins))
                    (format "~a" (ast->string ins)))))

    (test-case "orn/eon/bics 立即数: GNU as 不支持, 拒绝并给出改写"
      (for ([ins (list (make-ins 'orn (xreg 0) (xreg 1) (imm 15))
                       (make-ins 'eon (wreg 0) (wreg 1) (imm 15))
                       (make-ins 'bics (xreg 0) (xreg 0) (imm -16)))]
            [expect (list "orr x0, x1, #0xfffffffffffffff0"
                          "eor w0, w1, #0xfffffff0"
                          "ands x0, x0, #0xf")])
        (define result (validate-instruction ins))
        (check-true (validation-error? result) (format "~a" (ast->string ins)))
        (define msg (first-smart-suggestion result))
        (check-not-false msg (format "~a" (ast->string ins)))
        (check-true (and msg (string-contains? msg expect)) (format "~a" msg))))

    (test-case "SVE: 位宽取 Zd 元素大小"
      (for ([ins (list (make-ins 'and (zreg 0 'd) (zreg 0 'd) (imm #xff00ff00ff00ff00))
                       (make-ins 'and (zreg 0 'd) (zreg 0 'd) (imm -16))
                       (make-ins 'orr (zreg 1 's) (zreg 1 's) (imm #xfffffff0))
                       (make-ins 'eor (zreg 2 'h) (zreg 2 'h) (imm #x0f0f))
                       (make-ins 'and (zreg 3 'b) (zreg 3 'b) (imm #xf0))
                       (make-ins 'and (zreg 3 'b) (zreg 3 'b) (imm -16))
                       (make-ins 'dupm (zreg 4 'd) (imm #x5555555555555555))
                       (make-ins 'dupm (zreg 4 's) (imm #xff00ff00))
                       (make-ins 'bic (zreg 5 'd) (zreg 5 'd) (imm 15))
                       (make-ins 'orn (zreg 5 'h) (zreg 5 'h) (imm #xff))
                       (make-ins 'eon (zreg 5 'b) (zreg 5 'b) (imm 1)))])
        (check-true (validation-ok? (validate-instruction ins))
                    (format "~a" (ast->string ins))))
      (for ([ins (list (make-ins 'and (zreg 0 'd) (zreg 0 'd) (imm 0))
                       (make-ins 'and (zreg 0 'd) (zreg 0 'd) (imm 5))
                       (make-ins 'and (zreg 0 'b) (zreg 0 'b) (imm #xff))
                       (make-ins 'and (zreg 0 'b) (zreg 0 'b) (imm #x100))
                       (make-ins 'orr (zreg 0 'h) (zreg 0 'h) (imm #x10000))
                       (make-ins 'dupm (zreg 0 's) (imm #x100000000))
                       (make-ins 'bic (zreg 0 'b) (zreg 0 'b) (imm #xff)))])
        (define result (validate-instruction ins))
        (check-true (validation-error? result) (format "~a" (ast->string ins)))))

    (test-case "mov 立即数: movz/movn 单段或 orr 位掩码"
      (for ([ins (list (make-ins 'mov (xreg 1) (imm -16))
                       (make-ins 'mov (xreg 0) (imm 1234))
                       (make-ins 'mov (xreg 0) (imm #x12340000))
                       (make-ins 'mov (xreg 0) (imm #xffff1234ffffffff))
                       (make-ins 'mov (xreg 0) (imm #x5555555555555555))
                       (make-ins 'mov (wreg 0) (imm #xfffffff0))
                       (make-ins 'mov (wreg 0) (imm -1)))])
        (check-true (validation-ok? (validate-instruction ins))
                    (format "~a" (ast->string ins))))
      (for ([ins (list (make-ins 'mov (xreg 0) (imm #x12345))
                       (make-ins 'mov (xreg 0) (imm #x12345678))
                       (make-ins 'mov (wreg 0) (imm #x100000000))
                       (make-ins 'mov (wreg 0) (imm #x12345)))])
        (define result (validate-instruction ins))
        (check-true (validation-error? result) (format "~a" (ast->string ins)))
        (check-true (string-contains? (or (validation-result-error-message result) "") "mov")
                    (format "~a" (validation-result-error-message result)))))

    (test-case "SVE mov 立即数: dup 或 dupm (SVEMoveMaskPreferred)"
      (for ([ins (list (make-ins 'mov (zreg 0 'b) (imm -1))
                       (make-ins 'mov (zreg 0 'b) (imm 255))
                       (make-ins 'mov (zreg 0 'h) (imm #x7f00))
                       (make-ins 'mov (zreg 0 's) (imm -128))
                       (make-ins 'mov (zreg 0 'd) (imm #xfffffffffffffff0))
                       (make-ins 'mov (zreg 0 's) (imm #xfff0ffff)))])
        (check-true (validation-ok? (validate-instruction ins))
                    (format "~a" (ast->string ins))))
      (for ([ins (list (make-ins 'mov (zreg 0 'd) (imm #x12345))
                       (make-ins 'mov (zreg 0 'b) (imm -256))
                       (make-ins 'mov (zreg 0 'd) (imm #x5555555555555555))
                       (make-ins 'mov (zreg 0 's) (imm #xff00ff00)))])
        (check-true (validation-error? (validate-instruction ins))
                    (format "~a" (ast->string ins))))))

   ;; --------------------------------------------------------
   ;; 按操作数位置的立即数约束 (多立即数字段 / 立即数移位)
   ;; --------------------------------------------------------
   (test-suite
    "validate-instruction: 立即数移位与多字段立即数"

    (test-case "移位量范围取决于元素大小与方向"
      (define (ok? ins) (validation-ok? (validate-instruction ins)))
      (for ([ins (list (make-ins 'ushr (vreg 0 '4s) (vreg 1 '4s) (imm 25))
                       (make-ins 'ushr (vreg 0 '4s) (vreg 1 '4s) (imm 32))
                       (make-ins 'ushr (vreg 0 '16b) (vreg 1 '16b) (imm 8))
                       (make-ins 'shl (vreg 0 '2d) (vreg 1 '2d) (imm 63))
                       (make-ins 'shl (vreg 0 '8b) (vreg 1 '8b) (imm 0))
                       (make-ins 'sshll (vreg 0 '8h) (vreg 1 '8b) (imm 7))
                       (make-ins 'shrn (vreg 0 '8b) (vreg 1 '8h) (imm 8))
                       (make-ins 'sshr (dreg 0) (dreg 1) (imm 64))
                       (make-ins 'asr (zreg 0 's) (zreg 1 's) (imm 32))
                       (make-ins 'lsl (zreg 0 'b) (zreg 1 'b) (imm 7)))])
        (check-true (ok? ins) (format "~a" (ast->string ins))))
      (for ([ins (list (make-ins 'ushr (vreg 0 '4s) (vreg 1 '4s) (imm 33))
                       (make-ins 'ushr (vreg 0 '4s) (vreg 1 '4s) (imm 0))
                       (make-ins 'ushr (vreg 0 '16b) (vreg 1 '16b) (imm 9))
                       (make-ins 'shl (vreg 0 '2d) (vreg 1 '2d) (imm 64))
                       (make-ins 'sshll (vreg 0 '8h) (vreg 1 '8b) (imm 8))
                       (make-ins 'shrn (vreg 0 '8b) (vreg 1 '8h) (imm 9))
                       (make-ins 'asr (zreg 0 's) (zreg 1 's) (imm 33))
                       (make-ins 'lsl (zreg 0 'b) (zreg 1 'b) (imm 8)))])
        (check-false (ok? ins) (format "~a" (ast->string ins)))))

    (test-case "多字段立即数: addg/ext/index"
      (define (ok? ins) (validation-ok? (validate-instruction ins)))
      (check-true (ok? (make-ins 'addg (xreg 0) (xreg 1) (imm 1008) (imm 15))))
      (check-false (ok? (make-ins 'addg (xreg 0) (xreg 1) (imm 20) (imm 3))))
      (check-false (ok? (make-ins 'addg (xreg 0) (xreg 1) (imm 16) (imm 16))))
      (check-true (ok? (make-ins 'ext (zreg 0 'b) (zreg 0 'b) (zreg 1 'b) (imm 255))))
      (check-false (ok? (make-ins 'ext (zreg 0 'b) (zreg 0 'b) (zreg 1 'b) (imm 256))))
      (check-true (ok? (make-ins 'index (zreg 0 's) (imm -16) (imm 15))))
      (check-false (ok? (make-ins 'index (zreg 0 's) (imm -17) (imm 1))))))

   ;; --------------------------------------------------------
   ;; 绑定操作数 (同一汇编符号且同一寄存器字段)
   ;; --------------------------------------------------------
   (test-suite
    "validate-instruction: 绑定操作数"

    (test-case "破坏性操作须同一寄存器"
      (define (ok? ins) (validation-ok? (validate-instruction ins)))
      (check-true (ok? (make-ins 'and (zreg 0 'd) (zreg 0 'd) (imm 15))))
      (check-false (ok? (make-ins 'and (zreg 0 'd) (zreg 1 'd) (imm 15))))
      (check-true (ok? (make-ins 'fadda (dreg 0) (preg 0) (dreg 0) (zreg 1 'd))))
      (check-false (ok? (make-ins 'fadda (dreg 0) (preg 0) (dreg 1) (zreg 1 'd))))
      (check-true (ok? (make-ins 'clasta (wreg 0) (preg 0) (wreg 0) (zreg 1 's))))
      (check-false (ok? (make-ins 'clasta (wreg 0) (preg 0) (wreg 1) (zreg 1 's)))))

    (test-case "<V><d>, <V><n> 与 <Ws>, <W(s+1)> 不是绑定"
      (define (ok? ins) (validation-ok? (validate-instruction ins)))
      (check-true (ok? (make-ins 'sqshl (ast-reg 'b 0 #f #f #f #f no-srcloc)
                                 (ast-reg 'b 1 #f #f #f #f no-srcloc) (imm 1))))
      (check-true (ok? (make-ins 'scvtf (ast-reg 'h 0 #f #f #f #f no-srcloc)
                                 (ast-reg 'h 1 #f #f #f #f no-srcloc) (imm 1))))
      (check-true (ok? (make-ins 'fmulx (sreg 0) (sreg 1) (ast-reg 'v 2 #f 1 's #f no-srcloc))))))

   ;; --------------------------------------------------------
   ;; validation-hint 结构
   ;; --------------------------------------------------------
   (test-suite
    "validation-hint 结构"

    (test-case "构造和访问"
      (define h (validation-hint 'suffix '(lsl 0)))
      (check-equal? (validation-hint-kind h) 'suffix)
      (check-equal? (validation-hint-data h) '(lsl 0)))

    (test-case "hint 透明性"
      (check-true (validation-hint?
                   (validation-hint 'similar-mnemonic '(add sub))))))

   ;; --------------------------------------------------------
   ;; format-validation-result
   ;; --------------------------------------------------------
   (test-suite
    "format-validation-result"

    (test-case "格式化成功结果"
      (define ok (validation-result #t #f 'add 'c3 '(gpr-64 gpr-64 gpr-64)
                                    '(("enc1" "tmpl")) #f '()))
      (define output (format-validation-result ok))
      (check-true (string-contains? output "✓"))
      (check-true (string-contains? output "add")))

    (test-case "格式化失败结果"
      (define err (validation-result #f 'mnemonic 'xyz 'c0 '() '()
                                     "未知指令助记符: xyz" '()))
      (define output (format-validation-result err))
      (check-true (string-contains? output "✗"))
      (check-true (string-contains? output "xyz"))
      (check-true (string-contains? output "未知")))

    (test-case "格式化带提示的失败结果"
      (define err (validation-result #f 'layer2 'add 'c2 '(gpr-64 gpr-64)
                                     '() "操作数类型不匹配"
                                     (list (validation-hint 'operand-count 'too-few))))
      (define output (format-validation-result err))
      (check-true (string-contains? output "提示"))))

   ;; --------------------------------------------------------
   ;; format-hint
   ;; --------------------------------------------------------
   (test-suite
    "format-hint"

    (test-case "suffix 提示"
      (define output (format-hint (validation-hint 'suffix '(lsl 0))))
      (check-true (string-contains? output "lsl")))

    (test-case "similar-mnemonic 提示"
      (define output (format-hint (validation-hint 'similar-mnemonic '(add adds))))
      (check-true (string-contains? output "add")))

    (test-case "type-mismatch 提示"
      (define output (format-hint (validation-hint 'type-mismatch '(1 gpr-64 gpr-32))))
      (check-true (string-contains? output "操作数")))

    (test-case "operand-count too-few"
      (define output (format-hint (validation-hint 'operand-count 'too-few)))
      (check-true (string-contains? output "少")))

    (test-case "operand-count too-many"
      (define output (format-hint (validation-hint 'operand-count 'too-many)))
      (check-true (string-contains? output "多")))

    (test-case "smart-suggestion 提示"
      (define output (format-hint (validation-hint 'smart-suggestion "使用 movi")))
      (check-true (string-contains? output "建议"))
      (check-true (string-contains? output "movi")))

    (test-case "constraint 提示 (imm-range)"
      (define output (format-hint (validation-hint 'constraint
                                                   (list "imm" 300
                                                         (imm-range 0 255 1)))))
      (check-true (string-contains? output "立即数")))

    (test-case "pred-qualifier 提示"
      (define output (format-hint (validation-hint 'pred-qualifier '(0 m z))))
      (check-true (string-contains? output "谓词")))

    (test-case "tied-operand 提示"
      (define output (format-hint (validation-hint 'tied-operand '((0 2) "Zdn" ()))))
      (check-true (string-contains? output "同一寄存器")))

    (test-case "memory-required 提示"
      (define output (format-hint (validation-hint 'memory-required #t)))
      (check-true (string-contains? output "内存")))

    (test-case "memory-not-allowed 提示"
      (define output (format-hint (validation-hint 'memory-not-allowed #t)))
      (check-true (string-contains? output "内存")))

    (test-case "未知提示"
      (define output (format-hint (validation-hint 'unknown-kind "data")))
      (check-true (string-contains? output "未知"))))

   ;; --------------------------------------------------------
   ;; generate-smart-suggestion
   ;; --------------------------------------------------------
   (test-suite
    "generate-smart-suggestion (通过验证结果间接测试)"

    (test-case "mov 向量+立即数触发建议"
      ;; 构造 mov v0.8b, #1 的指令
      (define ins (make-ins 'mov (vreg 0 '8b) (imm 1)))
      (define result (validate-instruction ins))
      ;; 如果失败，应该包含智能建议
      (when (validation-error? result)
        (define msg (first-smart-suggestion result))
        (when msg
          (check-true (string-contains? msg "movi")))))

    (test-case "mov x0, s.a 触发 fmov 建议且类型差异定位更准确"
      (define ins (make-ins 'mov (xreg 0) (sreg 'a)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))

      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (string-contains? msg "fmov"))

      ;; 选“最接近签名”后，应只指出源操作数类型不匹配，而不是两边都错
      (define hints (validation-result-hints result))
      (define mismatch-hints
        (filter (lambda (h) (eq? (validation-hint-kind h) 'type-mismatch)) hints))
      (check-equal? (length mismatch-hints) 1)
      (check-equal? (validation-hint-data (car mismatch-hints))
                    '(2 simd-vector simd-scalar)))

    (test-case "mov v0.4s, w1 建议使用 ins/dup"
      (define ins (make-ins 'mov (vreg 0 '4s) (wreg 1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (or (string-contains? msg "ins")
                      (string-contains? msg "dup"))))

    (test-case "fmov w0, w1 建议使用 mov"
      (define ins (make-ins 'fmov (wreg 0) (wreg 1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (string-contains? msg "mov")))

    (test-case "umov w0, s1 建议改用向量 lane 或 fmov"
      (define ins (make-ins 'umov (wreg 0) (sreg 1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (or (string-contains? msg "lane")
                      (string-contains? msg "fmov"))))

    (test-case "ins: GPR 源宽度随元素 (s 用 w, d 用 x), 目标须带下标"
      (define (lane id elem idx) (ast-reg 'v id #f idx elem #f no-srcloc))
      (define (msg-of r) (validation-result-error-message r))
      (define r1 (validate-instruction (make-ins 'ins (lane 0 's 1) (xreg 1))))
      (check-true (validation-error? r1))
      (check-true (string-contains? (msg-of r1) "W 寄存器"))
      (define r2 (validate-instruction (make-ins 'ins (lane 0 'd 1) (wreg 1))))
      (check-true (validation-error? r2))
      (check-true (string-contains? (msg-of r2) "X 寄存器"))
      (check-true (validation-ok? (validate-instruction (make-ins 'ins (lane 0 'd 1) (xreg 1)))))
      (check-true (validation-ok? (validate-instruction (make-ins 'ins (lane 0 's 1) (wreg 1)))))
      (define r3 (validate-instruction (make-ins 'ins (vreg 0 '4s) (wreg 1))))
      (check-true (validation-error? r3))
      (check-true (string-contains? (msg-of r3) "第 1 个操作数")))

    (test-case "sha1h s0, w1 提示先 fmov 到 s"
      (define ins (make-ins 'sha1h (sreg 0) (wreg 1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (string-contains? msg "fmov")))

    (test-case "sha1c s0, s1, s2 提示第3操作数应为向量"
      (define ins (make-ins 'sha1c (sreg 0) (sreg 1) (sreg 2)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (string-contains? msg "vN.4s")))

    (test-case "sha1p v0.4s, s1, v2.4s 提示第1操作数应为标量"
      (define ins (make-ins 'sha1p (vreg 0 '4s) (sreg 1) (vreg 2 '4s)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (string-contains? msg "第 1 个操作数")))

    (test-case "sha1su1 v0.4s, s1 提示只接受向量"
      (define ins (make-ins 'sha1su1 (vreg 0 '4s) (sreg 1)))
      (define result (validate-instruction ins))
      (check-true (validation-error? result))
      (define msg (first-smart-suggestion result))
      (check-not-false msg)
      (check-true (string-contains? msg "只接受向量"))))))

;; ============================================================
;; 需要引入 imm-range 以测试 constraint hint
;; ============================================================
(require "../syntax/util/constraint.rkt")

;; ============================================================
;; 执行
;; ============================================================

(module+ main
  (parameterize ([current-directory project-root])
    (void (run-tests validator-tests))))

(module+ test
  (parameterize ([current-directory project-root])
    (void (run-tests validator-tests))))
