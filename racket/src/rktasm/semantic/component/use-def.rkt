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

(define (positional-roles ins result)
  (define n (length (ast-ins-operands ins)))
  (for/list ([r (in-list (use-def-result-operands result))]
             #:when (and (exact-integer? (operand-ref-index r)) (< (operand-ref-index r) n)))
    (operand-ref-role r)))

(define (complete-use-def ins result)
  (match* (ins result)
    [((ast-ins mnem _ operands _) (use-def-result rmnem refs))
     (define tuple-pos (register-tuple-operand mnem))
     (define refs*
       (if tuple-pos
           (for/list ([r (in-list refs)])
             (match r
               [(operand-ref (== tuple-pos) role (list (reg-ref 'x (? exact-integer? id) pos)) _)
                (operand-ref tuple-pos role
                             (for/list ([k (in-range 8)]) (reg-ref 'x (+ id k) pos))
                             #t)]
               [_ r]))
           refs))
     (define implicit (implicit-operand-refs mnem operands))
     (if (and (eq? refs* refs) (null? implicit))
         result
         (use-def-result rmnem (append refs* implicit)))]
    [(_ _) result]))

;; 寄存器与寄存器列表操作数按编码的角色; 内存操作数按寻址模式 (前/后变址的基址
;; 读且写, 变址寄存器只读, 见 memory-operand-refs); 不含寄存器的操作数为 use
(define (extract-use-def/mrs ins)
  (match ins
    [(ast-ins mnem _ operands _)
     (define roles (instruction-roles/cached ins))
     (and roles
          (let loop ([ops operands] [roles roles] [i 0] [acc '()] [extra '()])
            (cond
              [(or (null? ops) (null? roles))
               (use-def-result mnem (append (reverse acc) extra))]
              [(ast-mem? (car ops))
               (define-values (ref more) (memory-operand-refs i (car ops)))
               (loop (cdr ops) (cdr roles) (add1 i) (cons ref acc) (append extra more))]
              [else
               (define op (car ops))
               (define r (or (car roles) 'use))
               (loop (cdr ops) (cdr roles) (add1 i)
                     (cons (make-operand-ref i r (extract-regs-from-operand op r) op) acc)
                     extra)])))]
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

;; ============================================================
;; 测试
;; ============================================================

(module+ test
  (require "../../parser/util/parser.rkt")

  ;; 显示数据库统计
  (displayln "=== Use/Def 数据库 ===")
  (define db (get-use-def-db))
  (printf "已加载 ~a 条助记符模式\n\n" (hash-count db))

  ;; 显示部分模式
  (displayln "示例模式:")
  (for ([mnem (in-list '(add sub ldr str ldp stp cmp mov))])
    (define pattern (hash-ref db mnem #f))
    (when pattern
      (match-define (list defs uses def+uses) pattern)
      (printf "  ~a: defs=~a uses=~a def+uses=~a\n"
              mnem defs uses def+uses)))
  (newline)

  (define (test-ins sexp)
    (define ins (parse-instruction sexp))
    (define result (extract-use-def ins))
    (displayln (format-use-def result))
    (newline))

  (displayln "=== ALU 指令 ===")
  (test-ins '(add x0 x1 x2))
  (test-ins '(sub w0 w1 w2))

  (displayln "=== 比较指令 ===")
  (test-ins '(cmp x0 x1))

  (displayln "=== Load 指令 ===")
  (test-ins '(ldr x0 (x1)))
  (test-ins '(ldr x0 (x1 x2)))
  (test-ins '(ldr x0 (x1 16 !)))  ; pre-index

  (displayln "=== Store 指令 ===")
  (test-ins '(str x0 (x1 16)))

  (displayln "=== Load Pair 指令 ===")
  (test-ins '(ldp x0 x1 (x2 16))))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide semantic-use-def-implementation)
(define semantic-use-def-implementation
  (semantic-use-def-impl extract-use-def))
