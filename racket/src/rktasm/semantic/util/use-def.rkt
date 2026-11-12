#lang racket

;; 由 semantic/component/use-def.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../parser/util/ast.rkt")

(provide (struct-out reg-ref)
         (struct-out operand-ref)
         make-operand-ref
         (struct-out use-def-result)
         current-use-def
         gpr-bitfield-dest-role
         analyze-operands-from-db
         analyze-operands-fallback
         branch-mnemonic?
         extract-regs-from-operand
         extract-regs-from-memory
         memory-operand-refs
         implicit-operand-refs
         register-tuple-operand
         use-def-flat-defs
         use-def-flat-uses
         use-def-has-memory?
         use-def-groups
         format-use-def)


;; ============================================================
;; 数据结构
;; ============================================================

;; 寄存器引用
(struct reg-ref
  (kind       ; 'x | 'w | 'sp | 'zr - 寄存器类型
   id         ; number | symbol - 编号或虚拟名
   position)  ; 'direct | 'base | 'index | 'offset - 在操作数中的位置
  #:transparent)

;; 操作数引用 (Tree 节点)
(struct operand-ref
  (index      ; number - 操作数位置 (从 0 开始)
   role       ; 'def | 'use | 'def+use
   regs       ; (listof reg-ref) - 该操作数涉及的寄存器
   group?)    ; boolean - 这些寄存器是否形成一个组（必须连续分配）
  #:transparent)

;; 辅助构造：根据操作数类型自动设置 group?
(define (make-operand-ref index role regs op)
  (operand-ref index role regs (ast-reglist? op)))

;; Use/Def 分析结果
(struct use-def-result
  (mnemonic   ; symbol - 助记符
   operands)  ; (listof operand-ref) - 按操作数组织的引用
  #:transparent)

;; ============================================================
;; 主分析函数
;; ============================================================

;; ============================================================
;; 角色来源的选择 (docs/mrs-grammar-validator.md B2)
;; ============================================================
;;   'legacy   按助记符的模式表 (use-def-patterns.rktd) 与操作数位置
;;   'mrs      按 MRS 语法匹配到的编码定寄存器操作数的角色 (grammar/util/use-def.rkt,
;;             缓存在 grammar/component/use-def.rkt); 内存操作数仍按寻址模式; 没有
;;             编码匹配时用 'legacy
;;   'compare  两者都算, 结果取 'mrs, 不一致时调 current-use-def-disagreement
;; 默认取环境变量 RKTASM_USEDEF, 未设为 'mrs
(define current-use-def
  (make-parameter (match (getenv "RKTASM_USEDEF")
                    ["legacy" 'legacy]
                    ["compare" 'compare]
                    [_ 'mrs])))

;; GPR 移位/位域指令及其别名、movk 的目标操作数角色 (操作数只含 GPR、立即数、
;; 移位关键字时适用)。数据库按助记符索引: lsl/lsr/asr 取到的是 SVE 谓词形式
;; (Zdn 读改写), 立即数与寄存器移位 (lsl Xd, Xn, #sh / Xm) 的 Rd 因此多了一次
;; 读; bfi/bfxil/bfc 没有条目, bfm 与 movk 的 Rd 被记成只写。BFM 族只替换 Rd
;; 的部分位, movk 只替换一个 16 位段, Rd 都是读改写。
(define gpr-bitfield-roles
  (hash 'lsl 'def 'lsr 'def 'asr 'def
        'ubfm 'def 'sbfm 'def
        'ubfx 'def 'sbfx 'def 'ubfiz 'def 'sbfiz 'def
        'bfm 'def+use 'bfxil 'def+use 'bfi 'def+use 'bfc 'def+use
        'movk 'def+use))

(define (gpr-bitfield-dest-role mnem operands)
  (define role (hash-ref gpr-bitfield-roles mnem #f))
  (and role
       (pair? operands)
       (andmap (lambda (op) (or (gpr-operand? op) (ast-imm? op) (ast-shift? op))) operands)
       (gpr-operand? (car operands))
       role))

(define (gpr-operand? op)
  (and (ast-reg? op)
       (gpr-kind? (ast-reg-kind op))
       (not (ast-reg-element op))
       (not (ast-reg-index op))
       (not (ast-reg-group-size op))))

;; 基于数据库模式分析操作数
;; db-pattern: (list defs uses def+uses) 其中每个是字段名列表
(define (analyze-operands-from-db mnem db-pattern operands)
  (match-define (list def-fields use-fields def+use-fields) db-pattern)

  ;; 计算每种角色的数量
  (define n-defs (length def-fields))
  (define n-uses (length use-fields))
  (define n-def+uses (length def+use-fields))

  ;; 判断是否为 load/store 类指令 (有内存操作数)
  (define has-memory?
    (for/or ([op (in-list operands)])
      (ast-mem? op)))

  ;; 根据数据库模式推断操作数角色
  ;; 策略：
  ;;   - 如果有 def 字段，前 n-defs 个非内存操作数是 def
  ;;   - 如果有 def+use 字段，对应位置是 def+use
  ;;   - 其余是 use
  ;;   - 内存操作数需要特殊处理 (检查 pre/post-index)

  (for/list ([op (in-list operands)]
             [i (in-naturals)])
    (cond
      ;; 内存操作数
      [(ast-mem? op)
       (define mode (ast-mem-index-mode op))
       (define base-role (if (memq mode '(pre post)) 'def+use 'use))
       (operand-ref i (if (memq mode '(pre post)) 'def+use 'use)
                    (extract-regs-from-memory op base-role) #f)]

      ;; 根据数据库模式判断
      [else
       (define role (infer-operand-role i n-defs n-uses n-def+uses has-memory?))
       (make-operand-ref i role (extract-regs-from-operand op role) op)])))

;; 根据位置和模式推断操作数角色
(define (infer-operand-role index n-defs n-uses n-def+uses has-memory?)
  (cond
    ;; 有 def+use (如累加器指令)
    [(> n-def+uses 0)
     (cond
       [(< index n-defs) 'def]
       [(< index (+ n-defs n-def+uses)) 'def+use]
       [else 'use])]

    ;; 没有 def (比较指令等)
    [(= n-defs 0) 'use]

    ;; 有 def，第一个（或前几个）是 def
    [(< index n-defs) 'def]

    ;; 其余是 use
    [else 'use]))

;; 后备分析 (当数据库中没有该助记符时)
(define (analyze-operands-fallback mnem operands)
  ;; 默认：第一个是 def，其余是 use
  ;; 但需要处理特殊情况
  (define mnem-str (symbol->string mnem))

  (cond
    ;; 比较指令：全是 use
    [(regexp-match? #rx"^(cmp|cmn|tst|ccmp|ccmn|fcmp)" mnem-str)
     (for/list ([op (in-list operands)]
                [i (in-naturals)])
       (make-operand-ref i 'use (extract-regs-from-operand op 'use) op))]

    ;; 分支指令：全是 use
    [(branch-mnemonic? mnem)
     (for/list ([op (in-list operands)]
                [i (in-naturals)])
       (make-operand-ref i 'use (extract-regs-from-operand op 'use) op))]

    ;; Store 指令：全是 use
    [(regexp-match? #rx"^(st|stur)" mnem-str)
     (for/list ([op (in-list operands)]
                [i (in-naturals)])
       (cond
         [(ast-mem? op)
          (define mode (ast-mem-index-mode op))
          (operand-ref i (if (memq mode '(pre post)) 'def+use 'use)
                       (extract-regs-from-memory op 'use) #f)]
         [else
          (make-operand-ref i 'use (extract-regs-from-operand op 'use) op)]))]

    ;; Load 指令：第一个是 def
    [(regexp-match? #rx"^(ld|ldr|lda|ldur)" mnem-str)
     (analyze-load-operands operands)]

    ;; SHA1 加密指令：sha1c/sha1p/sha1m/sha1su0/sha1su1 第一个操作数是 def+use
    ;; 这些指令读取并更新目标寄存器
    [(regexp-match? #rx"^sha1(c|p|m|su0|su1)$" mnem-str)
     (for/list ([op (in-list operands)]
                [i (in-naturals)])
       (make-operand-ref i (if (= i 0) 'def+use 'use)
                    (extract-regs-from-operand op (if (= i 0) 'def+use 'use)) op))]

    ;; 默认：第一个是 def，其余是 use
    [else
     (for/list ([op (in-list operands)]
                [i (in-naturals)])
       (make-operand-ref i (if (= i 0) 'def 'use)
                    (extract-regs-from-operand op (if (= i 0) 'def 'use)) op))]))

;; 分支助记符 (fallback 用)。须整词匹配: 前缀 b/cb/tb 会把 bfi/bfxil/bfc、
;; tbx 等当成分支, 目标寄存器的写就丢了
;; 与 semantic/data/branch-patterns.rktd 的助记符 (去掉 .cond) 一致, test/use-def-test.rkt 逐项核对
;; (评审 3 S-7(e): 原先多出 brb, BRB IALL/INJ 是分支记录缓冲的维护指令, 不是分支; drps 随 U-9 加入)
(define (branch-mnemonic? mnem)
  (regexp-match?
   #rx"^(b|bl|br|blr|bc|ret|reta[ab]|reta[ab]sppcr?|eret(a[ab])?|drps|bra[ab]z?|blra[ab]z?|cbn?z|tbn?z|cb[bh]?(eq|ne|gt|ge|hi|hs|lt|le|lo|ls))$"
   (symbol->string mnem)))

;; 分析 Load 指令操作数 (处理 pre/post-index)
(define (analyze-load-operands operands)
  (for/list ([op (in-list operands)]
             [i (in-naturals)])
    (cond
      ;; 第一个操作数是目标寄存器 (def)
      [(= i 0)
       (make-operand-ref i 'def (extract-regs-from-operand op 'def) op)]
      ;; 第二个位置如果也是寄存器 (ldp)，也是 def
      [(and (= i 1) (ast-reg? op))
       (make-operand-ref i 'def (extract-regs-from-operand op 'def) op)]
      ;; 内存操作数
      [(ast-mem? op)
       (define mode (ast-mem-index-mode op))
       (define base-role (if (memq mode '(pre post)) 'def+use 'use))
       (operand-ref i (if (memq mode '(pre post)) 'def+use 'use)
                    (extract-regs-from-memory op base-role) #f)]
      ;; 其他操作数是 use
      [else
       (make-operand-ref i 'use (extract-regs-from-operand op 'use) op)])))

;; ============================================================
;; 寄存器提取
;; ============================================================

;; 从操作数提取寄存器引用
(define (extract-regs-from-operand op role)
  (match op
    ;; 寄存器 (GPR、FPR/SIMD/SVE、谓词; 种类之外由 register-kind-file 报错)
    [(ast-reg kind id _ _ _ _ _)
     (register-kind-file kind)
     (list (reg-ref kind id 'direct))]

    ;; 内存操作数
    [(? ast-mem?)
     (extract-regs-from-memory op 'use)]

    ;; 寄存器列表
    [(ast-reglist regs _)
     (append-map (λ (r) (extract-regs-from-operand r role)) regs)]

    ;; 没有专门结构的操作数 (ZA 切片的 Wv、x2! ...): 其中的寄存器
    [(ast-form pieces _)
     (append-map (λ (r) (extract-regs-from-operand r role)) (filter ast-reg? pieces))]

    ;; 其他 (立即数、标签等) - 无寄存器
    [_ '()]))

;; 从内存操作数提取寄存器
(define (extract-regs-from-memory mem base-role)
  (match mem
    [(ast-mem base offset index-mode shift extend _)
     (define result '())

     ;; 基址寄存器 (SVE gather/scatter 的向量基址 [Zn.D, #imm] 也是)
     (when (ast-reg? base)
       (match base
         [(ast-reg kind id _ _ _ _ _)
          #:when (memq kind '(x w z))
          (set! result (cons (reg-ref kind id 'base) result))]
         [_ (void)]))

     ;; 偏移量 (如果是寄存器; SVE 向量变址 [Xn, Zm.D] 也是)
     (when (ast-reg? offset)
       (match offset
         [(ast-reg kind id _ _ _ _ _)
          #:when (memq kind '(x w z))
          (set! result (cons (reg-ref kind id 'index) result))]
         [_ (void)]))

     (reverse result)]
    [_ '()]))

;; 内存操作数 (第 i 个操作数) 的引用: 前/后变址时基址读且写, 变址寄存器 (后变址的
;; 寄存器步长 [Xn], Xm 等) 只读, 另成一项放在 extra; 其余情况整个操作数只读。
;; 返回 (values 位置上的引用 extra 引用表)
(define (memory-operand-refs i mem)
  (define regs (extract-regs-from-memory mem 'use))
  (cond
    [(memq (ast-mem-index-mode mem) '(pre post))
     (define base (filter (λ (r) (eq? (reg-ref-position r) 'base)) regs))
     (define index (filter (λ (r) (not (eq? (reg-ref-position r) 'base))) regs))
     (values (operand-ref i 'def+use base #f)
             (if (null? index) '() (list (operand-ref i 'use index #f))))]
    [else (values (operand-ref i 'use regs #f) '())]))

;; ============================================================
;; 编码之外读写的寄存器
;; ============================================================
;; 依据 ARM ARM 各指令的说明; 与 LLVM 21 AArch64InstrInfo.td 的 Defs/Uses 对照过。
;; LLVM 给 BL/BLR* 记的 SP 读、给 ERETAA/ERETAB 记的 LR 读不是指令语义 (ERETAA 认证
;; 的是 ELR_ELx), 不取。返回的引用的 index 为 'implicit。

;; 助记符 -> (listof (list 种类 编号 角色))
(define implicit-register-table
  (let ([lr+sp '((x 30 def+use) (x sp use))]   ; 以 SP 为修饰值签名/认证 LR
        [lr '((x 30 def+use))]                 ; 以 0 为修饰值签名/认证 LR, XPACLRI
        [x17 '((x 17 def+use) (x 16 use))]     ; *1716: X17 指针, X16 修饰值
        [x17/15 '((x 17 def+use) (x 16 use) (x 15 use))]
        [call '((x 30 def))]                   ; 返回地址写入 LR
        [ret/sp '((x 30 use) (x sp use))])     ; 认证 LR 后返回
    (hash 'paciasp lr+sp 'pacibsp lr+sp 'autiasp lr+sp 'autibsp lr+sp
          'paciasppc lr+sp 'pacibsppc lr+sp 'pacnbiasppc lr+sp 'pacnbibsppc lr+sp
          'autiasppc lr+sp 'autibsppc lr+sp 'autiasppcr lr+sp 'autibsppcr lr+sp
          'paciaz lr 'pacibz lr 'autiaz lr 'autibz lr 'xpaclri lr
          'pacia1716 x17 'pacib1716 x17 'autia1716 x17 'autib1716 x17
          'pacia171615 x17/15 'pacib171615 x17/15 'autia171615 x17/15 'autib171615 x17/15
          'chkfeat '((x 16 def+use))
          'bl call 'blr call 'blraa call 'blraaz call 'blrab call 'blrabz call
          'retaa ret/sp 'retab ret/sp 'retaasppc ret/sp 'retabsppc ret/sp
          'retaasppcr ret/sp 'retabsppcr ret/sp
          'eretaa '((x sp use)) 'eretab '((x sp use)))))

(define (implicit-operand-refs mnem operands)
  (define entries
    (cond
      [(hash-ref implicit-register-table mnem #f)]
      ;; RET 省略 Xn 时为 X30
      [(and (eq? mnem 'ret) (null? operands)) '((x 30 use))]
      [else '()]))
  (for/list ([e (in-list entries)])
    (operand-ref 'implicit (caddr e) (list (reg-ref (car e) (cadr e) 'direct)) #f)))

;; LD64B/ST64B/ST64BV/ST64BV0 的 Xt 指 Xt..Xt+7 八个连续寄存器 (Xt 须为偶数且
;; <= 22, 编码只记 Xt)。返回 Xt 所在的操作数位置, 不是这类指令时返回 #f
(define (register-tuple-operand mnem)
  (case mnem
    [(ld64b st64b) 0]
    [(st64bv st64bv0) 1]
    [else #f]))

;; ============================================================
;; 辅助查询函数
;; ============================================================

;; 获取扁平化的 def 列表
(define (use-def-flat-defs result)
  (append-map
   (λ (op-ref)
     (if (memq (operand-ref-role op-ref) '(def def+use))
         (operand-ref-regs op-ref)
         '()))
   (use-def-result-operands result)))

;; 获取扁平化的 use 列表
(define (use-def-flat-uses result)
  (append-map
   (λ (op-ref)
     (if (memq (operand-ref-role op-ref) '(use def+use))
         (operand-ref-regs op-ref)
         '()))
   (use-def-result-operands result)))

;; 检查是否有内存操作数
(define (use-def-has-memory? result)
  (for/or ([op-ref (in-list (use-def-result-operands result))])
    (for/or ([reg (in-list (operand-ref-regs op-ref))])
      (memq (reg-ref-position reg) '(base index)))))

;; 获取寄存器组信息
;; 返回 (listof (list role (listof reg-ref)))
;; 其中 role 是 'def | 'use | 'def+use
(define (use-def-groups result)
  (filter-map
   (λ (op-ref)
     (and (operand-ref-group? op-ref)
          (> (length (operand-ref-regs op-ref)) 1)
          (list (operand-ref-role op-ref)
                (operand-ref-regs op-ref))))
   (use-def-result-operands result)))

;; ============================================================
;; 格式化输出
;; ============================================================

(define (format-use-def result)
  (match result
    [(use-def-result mnem operands)
     (define lines
       (list (format "指令: ~a" mnem)
             (format "操作数:")
             (string-join
              (for/list ([op (in-list operands)])
                (format "  [~a] ~a: ~a"
                        (operand-ref-index op)
                        (operand-ref-role op)
                        (format-reg-list (operand-ref-regs op))))
              "\n")
             ""
             (format "Defs: ~a" (format-reg-list (use-def-flat-defs result)))
             (format "Uses: ~a" (format-reg-list (use-def-flat-uses result)))))
     (string-join lines "\n")]))

(define (format-reg-list regs)
  (if (null? regs)
      "(none)"
      (string-join
       (for/list ([r (in-list regs)])
         (format "~a~a~a"
                 (reg-ref-kind r)
                 (reg-ref-id r)
                 (case (reg-ref-position r)
                   [(base) "/base"]
                   [(index) "/idx"]
                   [(offset) "/off"]
                   [else ""])))
       ", ")))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): semantic/component/use-def.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out semantic-use-def-impl)
         current-semantic-use-def-impl
         extract-use-def)
(struct semantic-use-def-impl (extract-use-def))
(define current-semantic-use-def-impl (make-parameter #f))
(define (semantic-use-def-impl-of who)
  (or (current-semantic-use-def-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "semantic/component/use-def.rkt")))
(define (extract-use-def a0)
  ((semantic-use-def-impl-extract-use-def
    (semantic-use-def-impl-of 'extract-use-def))
   a0))

;; ------------------------------------------------------------
;; 以下由 semantic/component/use-def.rkt 移来的纯定义 (评审 2 S-5)
(require "../../grammar/util/use-def.rkt")
(provide positional-roles
         complete-use-def
         extract-use-def/mrs)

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
