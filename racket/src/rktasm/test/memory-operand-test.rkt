#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../syntax/util/memory-spec.rkt"
         "../syntax/util/memory-operand.rkt"
         "../syntax/component/validator.rkt")

;; ============================================================
;; 内存操作数: 缩放推导 (memory-spec.rkt)、按模板排列与写法核对
;; (memory-operand.rkt)、经 validator 的整条指令
;; ============================================================

(define (reg kind id [element #f]) (ast-reg kind id #f #f element #f no-srcloc))
(define (imm v) (ast-imm v no-srcloc))
(define (mem base [offset #f] #:mode [mode 'offset] #:shift [shift #f] #:extend [extend #f])
  (ast-mem base offset mode shift extend no-srcloc))
(define (lsl n) (ast-shift 'lsl n no-srcloc))
(define (ext k [n #f]) (ast-extend k n no-srcloc))
(define mul-vl (ast-shift '|mul vl| #f no-srcloc))
(define x1 (reg 'x 1))

;; LDR (64 位) 的无符号偏移与寄存器偏移写法表 (memory-spec.rkt 的输出形状)
(define ldr64 '((none) (imm 0 32760 8) (imm -256 255 1)))
(define regoff '((reg (("UXTW" w (0 3)) ("LSL" x (0 3)) ("SXTW" w (0 3)) ("SXTX" x (0 3))))
                 (reg (("UXTW" w (none)) ("SXTW" w (none)) ("SXTX" x (none))))
                 (reg (("" x (none)) ("LSL" x (0))))))

(define (make-ins mnem . operands) (ast-ins mnem #f operands no-srcloc))
(define (ok? ins) (validation-ok? (validate-instruction ins)))

(define memory-tests
  (test-suite
   "内存操作数"

   (test-suite
    "access-scale: ARM ARM 解码规则"
    (test-case "无符号偏移 imm12: 2^size, SIMD&FP Q 为 16"
      (check-equal? (access-scale 'ldr '("imm12") (hash "size" "11" "VR" "0" "opc" "01")) 8)
      (check-equal? (access-scale 'ldrb '("imm12") (hash "size" "00" "VR" "0" "opc" "01")) 1)
      (check-equal? (access-scale 'ldrsw '("imm12") (hash "size" "10" "VR" "0" "opc" "10")) 4)
      (check-equal? (access-scale 'ldr '("imm12") (hash "size" "00" "VR" "1" "opc" "11")) 16)
      (check-equal? (access-scale 'ldr '("imm12") (hash "size" "00" "VR" "1" "opc" "01")) 1))
    (test-case "成对 imm7: GPR 4/8 (LDPSW 4), SIMD&FP 4 << opc, LDTP Q 16"
      (check-equal? (access-scale 'ldp '("imm7") (hash "opc" "10" "VR" "0")) 8)
      (check-equal? (access-scale 'stp '("imm7") (hash "opc" "00" "VR" "0")) 4)
      (check-equal? (access-scale 'ldpsw '("imm7") (hash "opc" "01" "VR" "0")) 4)
      (check-equal? (access-scale 'ldp '("imm7") (hash "opc" "10" "VR" "1")) 16)
      (check-equal? (access-scale 'ldtp '("imm7") (hash "opc" "11" "VR" "1")) 16))
    (test-case "非缩放 imm9 为 1, 标签指令为 16, LDRAA 为 8, SVE 按元素"
      (check-equal? (access-scale 'ldur '("imm9") (hash)) 1)
      (check-equal? (access-scale 'stg '("imm9") (hash)) 16)
      (check-equal? (access-scale 'stgp '("simm7") (hash)) 16)
      (check-equal? (access-scale 'ldraa '("S" "imm9") (hash)) 8)
      (check-equal? (access-scale 'ld1d '("imm5") (hash)) 8)
      (check-equal? (access-scale 'prfw '("imm5") (hash)) 4)
      (check-equal? (access-scale 'ld1rqd '("imm4") (hash)) 16)
      (check-false (access-scale 'ldr '("imm12") (hash)))))

   (test-suite
    "template-operands: 前/后变址按模板拆开"
    (test-case "前变址 -> [base, #imm] 与 !"
      (match (template-operands (list (reg 'x 0) (mem x1 (imm 8) #:mode 'pre)))
        [(list _ (ast-mem _ (ast-imm 8 _) 'offset _ _ _) (ast-writeback _)) (void)]
        [other (fail (format "~s" other))]))
    (test-case "后变址 -> [base] 与 #imm"
      (match (template-operands (list (reg 'x 0) (mem x1 (imm 8) #:mode 'post)))
        [(list _ (ast-mem _ #f 'offset #f #f _) (ast-imm 8 _)) (void)]
        [other (fail (format "~s" other))]))
    (test-case "无变址不变"
      (define ops (list (reg 'x 0) (mem x1 (imm 8))))
      (check-equal? (template-operands ops) ops)))

   (test-suite
    "memory-violation: 写法表"
    (test-case "立即数偏移: 缩放范围或非缩放范围"
      (for ([v '(0 8 32760 4096 -256 255 3)])
        (check-false (memory-violation '(x) ldr64 (mem x1 (imm v))) (format "#~a" v)))
      (for ([v '(4095 32768 -257 16380)])
        (check-not-false (memory-violation '(x) ldr64 (mem x1 (imm v))) (format "#~a" v))))
    (test-case "重定位标号作偏移"
      (check-false (memory-violation '(x) ldr64 (mem x1 (ast-label 'sym 'PAGEOFF 0 no-srcloc)))))
    (test-case "基址: SP 可, XZR 与 W 不可"
      (check-false (memory-violation '(x) ldr64 (mem (reg 'x 'sp) (imm 8))))
      (check-not-false (memory-violation '(x) ldr64 (mem (reg 'x 'zr) (imm 8))))
      (check-not-false (memory-violation '(x) ldr64 (mem (reg 'w 1) (imm 8)))))
    (test-case "寄存器偏移: 宽度随扩展方式, 量为 0 或 log2(访问大小)"
      (for ([m (list (mem x1 (reg 'x 2))
                     (mem x1 (reg 'x 2) #:shift (lsl 3))
                     (mem x1 (reg 'x 2) #:shift (lsl 0))
                     (mem x1 (reg 'w 2) #:extend (ext 'uxtw))
                     (mem x1 (reg 'w 2) #:extend (ext 'sxtw 3))
                     (mem x1 (reg 'x 2) #:extend (ext 'sxtx)))])
        (check-false (memory-violation '(x) regoff m) (format "~s" m)))
      (for ([m (list (mem x1 (reg 'w 2))
                     (mem x1 (reg 'x 2) #:shift (lsl 2))
                     (mem x1 (reg 'x 2) #:shift (ast-shift 'lsl #f no-srcloc))
                     (mem x1 (reg 'w 2) #:shift (lsl 3))
                     (mem x1 (reg 'x 2) #:extend (ext 'uxtw))
                     (mem x1 (reg 'x 2) #:extend (ext 'uxtx))
                     (mem x1 (reg 'x 'sp)))])
        (check-not-false (memory-violation '(x) regoff m) (format "~s" m))))
    (test-case "SVE: #imm, MUL VL 与向量基址"
      (check-false (memory-violation '(x) '((none) (imm-vl -8 7)) (mem x1 (imm 7) #:shift mul-vl)))
      (check-not-false (memory-violation '(x) '((none) (imm-vl -8 7)) (mem x1 (imm 8) #:shift mul-vl)))
      (check-not-false (memory-violation '(x) '((none) (imm-vl -8 7)) (mem x1 (imm 1))))
      (check-false (memory-violation '(z "D") '((none) (imm 0 248 8)) (mem (reg 'z 1 'd) (imm 248))))
      (check-not-false (memory-violation '(z "D") '((none) (imm 0 248 8)) (mem (reg 'z 1 's) (imm 8)))))
    (test-case "#0 或无偏移"
      (check-false (memory-violation '(x) '((literal 0) (none)) (mem x1 (imm 0))))
      (check-not-false (memory-violation '(x) '((literal 0) (none)) (mem x1 (imm 8))))))

   (test-suite
    "validate-instruction"
    (test-case "收"
      (for ([ins (list (make-ins 'ldr (reg 'x 0) (mem x1 (imm 32760)))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (imm -8)))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (imm 8) #:mode 'pre))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (imm -256) #:mode 'post))
                       (make-ins 'ldp (reg 'x 0) (reg 'x 2) (mem x1 (imm -512) #:mode 'pre))
                       (make-ins 'ldp (reg 'q 0) (reg 'q 2) (mem x1 (imm 1008)))
                       (make-ins 'ldrb (reg 'w 0) (mem x1 (imm 4095)))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (reg 'w 2) #:extend (ext 'uxtw 3)))
                       (make-ins 'stg (reg 'x 0) (mem x1 (imm 4080)))
                       (make-ins 'ldaxr (reg 'x 0) (mem x1 (imm 0))))])
        (check-true (ok? ins) (format "~s" ins))))
    (test-case "拒"
      (for ([ins (list (make-ins 'ldr (reg 'x 0) (mem x1 (imm 4095)))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (imm 256) #:mode 'pre))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (imm 256) #:mode 'post))
                       (make-ins 'ldp (reg 'x 0) (reg 'x 2) (mem x1 (imm 4)))
                       (make-ins 'ldp (reg 'x 0) (reg 'x 2) (mem x1 (imm 512) #:mode 'post))
                       (make-ins 'ldr (reg 'h 0) (mem x1 (imm 4095)))
                       (make-ins 'ldrb (reg 'w 0) (mem x1 (imm 4096)))
                       (make-ins 'ldr (reg 'x 0) (mem x1 (reg 'w 2) #:shift (lsl 3)))
                       (make-ins 'stg (reg 'x 0) (mem x1 (imm 8)))
                       (make-ins 'ldaxr (reg 'x 0) (mem x1 (imm 8)))
                       (make-ins 'casp (reg 'x 0) (reg 'x 1) (reg 'x 2) (reg 'x 3) (mem (reg 'x 4) (imm 0))))])
        (check-false (ok? ins) (format "~s" ins)))))))

(module+ test
  (run-tests memory-tests))
