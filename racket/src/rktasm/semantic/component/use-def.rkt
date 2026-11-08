#lang racket

(require "../util/use-def.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; semantic/use-def.rkt - 指令 Use/Def 语义分析
;; ============================================================
;;
;; 分析指令的寄存器使用模式：
;;   - def: 指令定义（写入）的寄存器
;;   - use: 指令使用（读取）的寄存器
;;
;; 输出为 Tree 结构，保留操作数层级关系
;;
;; 数据来源: semantic/data/use-def-patterns.rktd
;; 通过 tool/extract/use-def-extractor.rkt 从 MRS 约束数据生成

(require "../../parser/util/ast.rkt"
         "../../grammar/util/use-def.rkt"
         "../../system/util/config.rkt")

;; 模块位置: semantic/use-def.rkt

(provide
  ;; 数据结构
  (struct-out use-def-result)
  (struct-out operand-ref)
  (struct-out reg-ref)

  ;; 主分析函数 (extract-use-def 是接口的转发函数)
  extract-use-def
  make-semantic-use-def-implementation
  current-use-def-disagreement
  branch-mnemonic?

  ;; 辅助查询
  use-def-flat-defs
  use-def-flat-uses
  use-def-has-memory?
  use-def-groups       ; 获取寄存器组

  ;; 格式化
  format-use-def)

;; ============================================================
;; Use/Def 模式数据库 (从 .rktd 文件加载)
;; ============================================================

;; 加载 S-表达式文件
(define (load-sexp-file path)
  (if (file-exists? path)
      (with-input-from-file path
        (lambda ()
          (let loop ([items '()])
            (define datum (read))
            (if (eof-object? datum)
                (reverse items)
                (loop (cons datum items))))))
      '()))

(define current-use-def-disagreement
  (make-parameter
   (lambda (ins legacy mrs)
     (eprintf "use-def: ~a ~a: legacy=~a mrs=~a\n"
              (ast-ins-mnemonic ins) (ast-ins-operands ins)
              (map operand-ref-role (use-def-result-operands legacy))
              (map operand-ref-role (use-def-result-operands mrs))))))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): 角色来源 (mode) 与模式表
;; 文件来自节配置, 模式表懒加载, 每个实例一份
(define (make-semantic-use-def-implementation cfg)
  (define mode (semantic-use-def-config-mode cfg))
  (define patterns-path (semantic-use-def-config-patterns-file cfg))
  (define use-def-db #f)

  ;; 获取 use/def 数据库 (懒加载)
  ;; 格式: hash[mnemonic -> (list defs uses def+uses)]
  (define (get-use-def-db)
    (unless use-def-db
      (define h (make-hash))
      (for ([item (load-sexp-file patterns-path)])
        (match item
          [(list mnem defs uses def+uses)
           (hash-set! h mnem (list defs uses def+uses))]
          [_ (void)]))
      (set! use-def-db h))
    use-def-db)

  ;; 查询助记符的 use/def 模式
  ;; 返回: (list defs uses def+uses) 或 #f
  (define (lookup-use-def-pattern mnem)
    (hash-ref (get-use-def-db) mnem #f))

  (define (extract-use-def ins)
    (add-64-byte-transfer-registers
     (case mode
       [(legacy) (extract-use-def/legacy ins)]
       [else
        (define mrs (extract-use-def/mrs ins))
        (cond
          [(not mrs) (extract-use-def/legacy ins)]
          [else
           (when (eq? mode 'compare)
             (define legacy (extract-use-def/legacy ins))
             (unless (equal? (map operand-ref-role (use-def-result-operands legacy))
                             (map operand-ref-role (use-def-result-operands mrs)))
               ((current-use-def-disagreement) ins legacy mrs)))
           mrs])])))

  ;; 寄存器与寄存器列表操作数按编码的角色; 内存操作数按寻址模式 (前/后变址的基址
  ;; 读且写); 不含寄存器的操作数为 use
  (define (extract-use-def/mrs ins)
    (match ins
      [(ast-ins mnem _ operands _)
       (define roles (instruction-roles/cached ins))
       (and roles
            (use-def-result
             mnem
             (for/list ([op (in-list operands)] [i (in-naturals)] [role (in-list roles)])
               (cond
                 [(ast-mem? op)
                  (define mode (ast-mem-index-mode op))
                  (define base-role (if (memq mode '(pre post)) 'def+use 'use))
                  (operand-ref i base-role (extract-regs-from-memory op base-role) #f)]
                 [else
                  (define r (or role 'use))
                  (make-operand-ref i r (extract-regs-from-operand op r) op)]))))]
      [_ #f]))

  (define (extract-use-def/legacy ins)
    (match ins
      [(ast-ins mnem suffix operands _)
       (define db-pattern (lookup-use-def-pattern mnem))
       (define bitfield-role (gpr-bitfield-dest-role mnem operands))
       (define op-refs
         (cond
           [bitfield-role
            (for/list ([op (in-list operands)]
                       [i (in-naturals)])
              (define role (if (= i 0) bitfield-role 'use))
              (make-operand-ref i role (extract-regs-from-operand op role) op))]
           [db-pattern
            (analyze-operands-from-db mnem db-pattern operands)]
           [else
            (analyze-operands-fallback mnem operands)]))
       (use-def-result mnem op-refs)]
      [_ (use-def-result 'unknown '())]))

  (semantic-use-def-impl extract-use-def))
