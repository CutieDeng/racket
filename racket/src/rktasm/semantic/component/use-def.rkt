#lang racket

;; ============================================================
;; semantic/component/use-def.rkt - 指令 Use/Def 语义分析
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

(require "../util/use-def.rkt")   ; 纯定义 (P2b)
(require "../../parser/util/ast.rkt"
         "../../grammar/util/use-def.rkt"
         racket/runtime-path)

;; 模块位置: semantic/use-def.rkt

(provide
  ;; 数据结构
  (struct-out use-def-result)
  (struct-out operand-ref)
  (struct-out reg-ref)

  ;; 主分析函数
  extract-use-def
  extract-use-def/legacy
  current-use-def
  current-use-def-disagreement
  branch-mnemonic?

  ;; 辅助查询
  use-def-flat-defs
  use-def-flat-uses
  use-def-has-memory?
  use-def-groups       ; 获取寄存器组

  ;; 格式化
  format-use-def

  ;; 数据库访问
  get-use-def-db)

;; ============================================================
;; Use/Def 模式数据库 (从 .rktd 文件加载)
;; ============================================================

(define-runtime-path patterns-path "../data/use-def-patterns.rktd")

;; 内存缓存
(define *use-def-db* (box #f))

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

;; 获取 use/def 数据库 (懒加载)
;; 格式: hash[mnemonic -> (list defs uses def+uses)]
(define (get-use-def-db)
  (unless (unbox *use-def-db*)
    (define h (make-hash))
    (for ([item (load-sexp-file patterns-path)])
      (match item
        [(list mnem defs uses def+uses)
         (hash-set! h mnem (list defs uses def+uses))]
        [_ (void)]))
    (set-box! *use-def-db* h))
  (unbox *use-def-db*))

;; 查询助记符的 use/def 模式
;; 返回: (list defs uses def+uses) 或 #f
(define (lookup-use-def-pattern mnem)
  (hash-ref (get-use-def-db) mnem #f))

(define current-use-def-disagreement
  (make-parameter
   (lambda (ins legacy mrs)
     (eprintf "use-def: ~a ~a: legacy=~a mrs=~a\n"
              (ast-ins-mnemonic ins) (ast-ins-operands ins)
              (map operand-ref-role (use-def-result-operands legacy))
              (map operand-ref-role (use-def-result-operands mrs))))))

;; 位置上的引用按角色来源 (current-use-def) 求出, 再补上编码之外的寄存器:
;; 寄存器组 (LD64B 等的 Xt..Xt+7) 与隐式寄存器 (LR、X16/X17 ...)
(define (extract-use-def ins)
  (complete-use-def ins (extract-use-def/explicit ins)))

(define (extract-use-def/explicit ins)
  (case (current-use-def)
    [(legacy) (extract-use-def/legacy ins)]
    [else
     (define mrs (extract-use-def/mrs ins))
     (cond
       [(not mrs) (extract-use-def/legacy ins)]
       [else
        (when (eq? (current-use-def) 'compare)
          (define legacy (extract-use-def/legacy ins))
          (unless (equal? (positional-roles ins legacy) (positional-roles ins mrs))
            ((current-use-def-disagreement) ins legacy mrs)))
        mrs])]))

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

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide semantic-use-def-implementation)
(define semantic-use-def-implementation
  (semantic-use-def-impl extract-use-def))
