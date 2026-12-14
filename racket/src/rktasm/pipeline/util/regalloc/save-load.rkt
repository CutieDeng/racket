#lang racket

;; ============================================================
;; pipeline/util/regalloc/save-load.rkt - save!/load! 代码生成
;; ============================================================
;;
;; 设计原则:
;;
;; 1. 静态分配: 函数中所有需要保存的寄存器统一分配 stack slot
;;    slot-table: { reg-key → offset }
;;
;; 2. 独立展开: 每个 save!/load! 独立查表生成代码，无需配对
;;
;; 3. 栈管理:
;;    - 第一个 save! 负责分配栈空间 (sub sp)
;;    - 最后一个 load! 负责释放栈空间 (add sp 或 post-index)
;;
;; 4. 语法:
;;    (: save! reg1 reg2 ...)   - 保存指定寄存器
;;    (: load! reg1 reg2 ...)   - 恢复指定寄存器
;;    (: save! all)             - 保存所有使用的 callee-saved 寄存器
;;    (: load! all)             - 恢复所有使用的 callee-saved 寄存器

(require "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction?)
         "../../../parser/util/ast.rkt"
         "../../../parser/util/frontend.rkt"  ; for format-srcloc
         "types.rkt"
         "allocator.rkt"
         "abi.rkt"
         "abi-config.rkt"
         "abi-infer.rkt"
         (only-in "call-clobbers.rkt" fn-call-clobbers)
         "callee-saved.rkt"
         "physical-regs.rkt"
         "spill-config.rkt"
         (only-in "sve-spill.rkt" sve-adjust-instructions sp-adjust-instructions)
         "save-points.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt" fp-reg? frame-record-push?)
         racket/intbits
         racket/omap
         racket/pvector
         racket/intmap)

(provide
  ;; 数据结构
  (struct-out save-load-context)
  resolve-to-reg-keys   ; 测试用 (评审 3 S-12)

  ;; 分析
  analyze-save-load

  ;; 代码生成
  expand-save-load

  ;; 配置
  (struct-out save-load-config)
  default-save-load-config)

;; ============================================================
;; 配置
;; ============================================================

(struct save-load-config
  (use-paired?        ; boolean - 使用 stp/ldp 配对指令
   stack-alignment)   ; integer - 栈对齐 (通常 16)
  #:transparent)

(define default-save-load-config
  (save-load-config
   #t    ; 使用 stp/ldp
   16))  ; 16 字节对齐

;; ============================================================
;; AST 构建辅助
;; ============================================================

;; SP 寄存器常量
(define sp-reg (ast-reg 'x 'sp #f #f #f #f no-srcloc))

;; FP (x29) 寄存器常量 —— .frame 建立的帧指针
(define fp-reg (ast-reg 'x 29 #f #f #f #f no-srcloc))

(define current-generated-loc (make-parameter no-srcloc))

;; 构建物理寄存器
(define (make-phys-reg kind num)
  (ast-reg kind num #f #f #f #f no-srcloc))

;; 构建立即数
(define (make-imm n)
  (ast-imm n no-srcloc))

;; 保存槽的寻址基址: (cons 基址寄存器 偏差), 槽 off 在 [基址, #off + 偏差]。首个 save! 与
;; 结尾 load! 处 sp 就是保存区底; 中途的 save!/load! 在建帧点之后按 x29 (评审 2 R-9:
;; 溢出区预留在建帧点之后, 原先按 [sp, #off] 存进了溢出区), 见 mid-slot-base
(define current-slot-base (make-parameter (cons sp-reg 0)))

;; 构建保存槽寻址 [基址, #offset]; 前/后变址 (分配、释放保存区) 总是 sp
(define (make-sp-mem offset [mode 'offset])
  (define base+bias (if (memq mode '(pre post)) (cons sp-reg 0) (current-slot-base)))
  (when (and (eq? mode 'sve-vl) (not (zero? (cdr base+bias))))
    (error 'save-load "中途的 .save/.restore 存取 z/谓词: 帧指针不在保存区底 (差 ~a 字节), 按 VL 的偏移表示不了"
           (- (cdr base+bias))))
  (ast-mem (car base+bias) (make-imm (+ offset (cdr base+bias))) mode #f #f no-srcloc))

;; 构建指令
(define (make-ins op operands)
  (ast-ins op #f operands (current-generated-loc)))

;; 按 class 过滤 reg-key 列表
(define (filter-by-class class keys)
  (filter (lambda (k) (eq? (reg-key-class k) class)) keys))

;; ============================================================
;; 数据结构
;; ============================================================

;; 寄存器键: (cons class reg-num)
;; class: 'gpr | 'fpr | 'sve-z | 'sve-p
(define (make-reg-key class reg-num)
  (cons class reg-num))

(define (reg-key-class key) (car key))
(define (reg-key-num key) (cdr key))

;; 报错用: z8、p9、x19、q8
(define (reg-key-name key)
  (format "~a~a" (case (reg-key-class key) [(gpr) "x"] [(fpr) "q"] [(sve-z) "z"] [(sve-p) "p"])
          (reg-key-num key)))

(define (reg-key-compare a b)
  (let ([sa (symbol->string (car a))] [sb (symbol->string (car b))])
    (cond
      [(string<? sa sb) '<]
      [(string<? sb sa) '>]
      [(< (cdr a) (cdr b)) '<]
      [(> (cdr a) (cdr b)) '>]
      [else '=])))

;; reg-key 严格小于谓词 — 与 reg-key-compare 的 '< 分支逐位一致
;; (class 按 symbol 名字符串序, 再槽号整数序)
(define (regkey<? a b)
  (let ([sa (symbol->string (car a))] [sb (symbol->string (car b))])
    (cond
      [(string<? sa sb) #t]
      [(string<? sb sa) #f]
      [else (< (cdr a) (cdr b))])))

;; reg-key 键宏单态化有序映射实例 (替代 vendor ordered-map)
(define-omap regkey-om #:key-compare reg-key-compare)

;; 槽信息
(struct slot-info
  (offset      ; integer - 相对于帧基址的偏移
   size        ; integer - 槽大小 (8/16/vl)
   class)      ; 'gpr | 'fpr | 'sve-z | 'sve-p
  #:transparent)

;; 分析上下文
(struct save-load-context
  (slot-table         ; regkey-om[reg-key → slot-info] - 全局槽分配
   total-stack-size   ; integer - 总栈空间 (不含 SVE)
   sve-stack-slots    ; integer - SVE 使用的 VL 单位数
   first-save-loc     ; (cons bb-id-val ins-idx) | #f - 第一个 save! 位置
   load-locs          ; hash[(cons bb-id-val ins-idx) → #t] - 需要释放栈的结尾 load! 位置
   all-expansion      ; hash[reg-key → #t] - 'all' 展开后的寄存器集合
   resolved-regs      ; hash[(cons bb-id-val ins-idx) → (listof reg-key)] - 已解析的寄存器
   alloca?            ; boolean - 函数是否用 .alloca 做变长栈分配
   frame-setup        ; frame-setup-info | #f - 建帧点 (save-points.rkt), 中途的 save!/load! 用
   errors)            ; (listof string)
  #:transparent)

;; ============================================================
;; 分析 save!/load!
;; ============================================================

;; 分析函数中的 save!/load! 指令，分配栈槽并收集元信息
;; fn            : asm-function
;; alloc-result  : alloc-result (含 assignment, coalesced)
;; config        : save-load-config
;; abi           : abi-config
;; → save-load-context
(define (analyze-save-load fn alloc-result [config default-save-load-config]
                            #:abi [abi arm64-abi]
                            #:contract-abi [contract-abi abi]
                            #:call-contracts [contracts #f])
  ;; assignment : reg-om[reg-id → color]
  (define assignment (alloc-result-assignment alloc-result))
  ;; coalesced : reg-om[reg-id → reg-id]
  (define coalesced (alloc-result-coalesced alloc-result))

  ;; 收集 'all' 模式需要的 callee-saved 寄存器
  ;; used-callee-saved-* : (listof integer) — 物理寄存器编号
  (define used-callee-saved-gpr
    (collect-used-callee-saved fn alloc-result abi 'gpr contracts #:contract-abi contract-abi))
  (define used-callee-saved-fpr
    (collect-used-callee-saved fn alloc-result abi 'fpr contracts #:contract-abi contract-abi))
  ;; 谓词按契约的 preserved 收 (AAPCS64 没有); 原先只在 save-load-config 开了 SVE 时收,
  ;; 流水线不开, 契约保 p4-p15 的函数 .save all 不存谓词 (评审 2 S-7)
  (define used-callee-saved-pred
    (collect-used-callee-saved fn alloc-result abi 'sve-p contracts #:contract-abi contract-abi))

  ;; 显式 .save 列表要覆盖本函数改写的 callee-saved 寄存器 (评审 2 U-4/R-8, 用户定 "覆盖
  ;; 不了分配结果就报错"; 原先有任意 save! 就按完整 ABI 分配, 列表外的 x19、d8-d15 被改写
  ;; 而不保存)
  ;; 按函数声明的契约 (contract-abi), 不按分配用的有效 ABI: 有效 ABI 禁用 x29 (帧指针)、
  ;; x30 时把它们移出了 preserved
  (let ([missing (explicit-save-missing fn contract-abi contracts)])
    (unless (null? missing)
      (error 'save-load "函数 ~a 改写了 callee-saved 寄存器 ~a, 显式 .save 列表没有包含 (写 .save all 或补上)"
             (asm-function-name fn) (string-join missing ", "))))

  ;; 'all' 展开后的寄存器集合
  ;; all-expansion : hash[reg-key → #t]
  ;; FPR 按契约的 saved-width 存: vl (保整个 z) 的存 z, 其余存 q (原先一律存 q, VL 大于
  ;; 128 时 z 的高位丢; 评审 2 S-7)
  (define all-expansion
    (for/hash ([pair (in-list
                      (append
                       (map (lambda (r) (cons 'gpr r)) used-callee-saved-gpr)
                       (map (lambda (r) (cons (fpr-save-class abi) r)) used-callee-saved-fpr)
                       (map (lambda (r) (cons 'sve-p r)) used-callee-saved-pred)))])
      (values (make-reg-key (car pair) (cdr pair)) #t)))

  ;; 1. 扫描函数收集 save!/load! 点及其寄存器 (纯函数式累积)
  ;; saves-rev    : (listof (list bb-val idx reg-keys)) — 逆序
  ;; loads-rev    : (listof (list bb-val idx reg-keys)) — 逆序
  ;; all-regs-map : regkey-om[reg-key → #t] — 所有需要栈槽的寄存器
  ;; resolved-map : hash[(cons bb-val idx) → (listof reg-key)] — 每个点的已解析寄存器
  (define-values (saves-rev loads-rev all-regs-map resolved-map)
    (for*/fold ([saves '()]
                [loads '()]
                [all-regs regkey-om-empty]
                [resolved (hash)])
               ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define bb-val (car kv))
      (define block (cdr kv))
      (for/fold ([saves saves]
                 [loads loads]
                 [all-regs all-regs]
                 [resolved resolved])
                ([ins (in-pvector (basic-block-instructions block))]
                 [i (in-naturals)])
        (if (not (ast-directive? ins))
            (values saves loads all-regs resolved)
            (match (ast-directive-kind ins)
              [(or 'save! 'load!)
               (define kind (ast-directive-kind ins))
               (define regs-raw (first (ast-directive-args ins)))
               ;; reg-keys : (listof reg-key) — 解析后的物理寄存器键
               (define reg-keys
                 (if (eq? regs-raw 'all)
                     (hash-keys all-expansion)
                     (resolve-to-reg-keys regs-raw assignment coalesced)))
               (define point-loc (cons bb-val i))
               (define new-resolved (hash-set resolved point-loc reg-keys))
               (match kind
                 ['save!
                  ;; 将 save! 中的寄存器加入全局槽分配集合
                  (define new-all-regs
                    (for/fold ([m all-regs])
                              ([key (in-list reg-keys)])
                      (regkey-om-set m key #t)))
                  (values (cons (list bb-val i reg-keys) saves)
                          loads new-all-regs new-resolved)]
                 ['load!
                  (values saves
                          (cons (list bb-val i reg-keys) loads)
                          all-regs new-resolved)])]
              [_ (values saves loads all-regs resolved)])))))

  (define save-points (reverse saves-rev))
  (define load-points (reverse loads-rev))

  ;; 提取需要槽分配的寄存器列表
  ;; all-reg-keys : (listof reg-key) — 按 reg-key-compare 排序
  (define all-reg-keys
    (for/list ([kv (in-regkey-om all-regs-map)])
      (car kv)))

  ;; 2. 分配 stack slots
  (define-values (slot-table cs-total-size sve-slots)
    (allocate-slots all-reg-keys config))

  ;; 2b. 扫描 .frame / .alloca 指令。
  ;;   .frame [N] : 建立帧指针; N 字节 FP-relative 本地槽保留在 callee-saved 区之上,
  ;;                故 total = cs-total + align16(N)。用户以 [x29, #cs-total + i] 寻址。
  ;;   .alloca    : 变长栈分配, epilogue 前须 `mov sp, x29` 复原。
  (define-values (frame-local-bytes alloca?)
    (for*/fold ([local 0] [al? #f])
               ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (ast-directive? ins))
      (case (ast-directive-kind ins)
        [(frame)
         (values (max local (let ([a (ast-directive-args ins)])
                              (if (pair? a) (first a) 0)))
                 al?)]
        [(alloca) (values local #t)]
        [else (values local al?)])))

  ;; 帧总大小 = callee-saved 区 + 对齐后的 FP-relative 本地保留区
  (define total-size
    (+ cs-total-size (align-up frame-local-bytes (save-load-config-stack-alignment config))))

  ;; 3. 确定第一个 save! 和需要释放栈的结尾 load!
  ;; 规则:
  ;; - 第一个 save! 负责分配栈
  ;; - 仅函数结尾路径上的 load! 负责释放栈
  ;; - 同一出口块存在多个 load! 时，仅最后一个负责释放
  (define first-save
    (and (pair? save-points)
         (let ([sp (car save-points)])
           (cons (first sp) (second sp)))))

  ;; 需要释放栈的 load! (每个出口块里最后一个; 与重写器还回溢出区共用, save-points.rkt)
  ;; dealloc-load-locs : hash[(cons bb-val idx) → #t]
  (define dealloc-load-locs (epilogue-load-locs fn))
  ;; dealloc-load-points : (listof (list bb idx reg-keys))
  (define dealloc-load-points
    (for/list ([lp (in-list load-points)]
               #:when (hash-ref dealloc-load-locs (cons (first lp) (second lp)) #f))
      lp))

  ;; 4. 栈平衡检查 (仅警告)
  (define balance-warnings
    (verify-stack-balance fn first-save dealloc-load-points))

  (save-load-context slot-table total-size sve-slots
                     first-save dealloc-load-locs
                     all-expansion
                     resolved-map
                     alloca?
                     (frame-setup fn)
                     balance-warnings))

;; 解析寄存器列表到 reg-key 列表
(define (resolve-to-reg-keys regs assignment coalesced)
  (for/list ([reg (in-list regs)])
    (define kind (ast-reg-kind reg))
    (define id (ast-reg-id reg))
    (define class (kind->class kind))

    ;; 列表里只有物理寄存器: 虚拟寄存器在分配之前已由 virtual-saves.rkt 降成复制 (评审 2
    ;; S-7: 原先这里另按 arm64-abi、宽度 64 把颜色换成寄存器号, 流水线走不到)
    (define phys-id
      (if (number? id)
          id
          (error 'resolve-to-reg-keys "~a 里的虚拟寄存器 ~a 应已降成复制 (virtual-saves.rkt)"
                 (ast->string reg) id)))

    (make-reg-key class phys-id)))

;; ============================================================
;; 栈平衡验证 (警告)
;; ============================================================
;;
;; 追踪 save! 到 load! 之间的 SP 变化:
;; - sub sp, sp, #N  → offset -= N
;; - add sp, sp, #N  → offset += N
;; - mov sp, fp      → sp-offset = fp-offset (if valid)
;; - mov fp, sp      → fp-offset = sp-offset
;; - 其他 FP 写入    → fp-offset = #f
;; - addvl sp, sp, #K → vl += K (按 VL 计, 单独记; 可伸缩溢出区, sve-spill.rkt)
;; - 其他 SP 修改    → sp-offset = 'unknown
;;
;; 栈状态:
;; sp-offset: integer | 'unknown
;; fp-offset: integer | #f

(define (verify-stack-balance fn first-save load-points)
  (match first-save
    [#f '()]
    [_
     (define first-save-bb (car first-save))
     (define first-save-idx (cdr first-save))

     ;; 构建 load! 位置集合
     (define load-locs
       (for/hash ([lp (in-list load-points)])
         (values (cons (first lp) (second lp)) #t)))

     ;; 只检查 save! 所在基本块内的栈平衡
     ;; 对于跨基本块的情况，不做分析（避免误报）
     (define result-warnings '())

     (fn-for-each-block fn
       (lambda (block)
         (define bb-val (bb-id-val (basic-block-id block)))

         ;; 只分析包含 save! 的基本块
         (when (= bb-val first-save-bb)
           (set! result-warnings
             (for/fold ([ws '()]
                        [sp 0]        ; 相对于 save! 后的 SP 偏移
                        [fp #f]       ; FP 保存的 SP 偏移值，#f 表示无效
                        [active? #f]  ; 是否在 save! 之后
                        [uc #f]       ; 导致 unknown 的原因
                        [vl 0]        ; addvl 累计的 VL 个数
                        #:result ws)
                       ([ins (in-pvector (basic-block-instructions block))]
                        [i (in-naturals)])
               (define now-active? (or active? (= i first-save-idx)))
               (if (not now-active?)
                   (values ws sp fp #f uc vl)
                   (let ()
                     ;; 分析指令对栈状态的影响
                     (define new-vl
                       (match (analyze-stack-effect ins)
                         [(list 'addvl-sp k) (+ vl k)]
                         [_ vl]))
                     (define-values (new-sp new-fp new-uc)
                       (match (analyze-stack-effect ins)
                         [(list 'addvl-sp _)
                          (values sp fp uc)]
                         [(list 'sub-sp n)
                          (values (if (number? sp) (- sp n) sp) fp uc)]
                         [(list 'add-sp n)
                          (values (if (number? sp) (+ sp n) sp) fp uc)]
                         ['(mov-sp-fp)
                          (if fp
                              (values fp fp uc)
                              (values 'unknown #f
                                      (format "~a: mov sp, fp 但 FP 已失效"
                                              (format-ins-loc ins))))]
                         ['(mov-fp-sp)
                          (values sp (and (number? sp) sp) uc)]
                         ['(write-fp)
                          (values sp #f uc)]
                         ['(write-sp)
                          (values 'unknown fp
                                  (format "~a: ~a"
                                          (format-ins-loc ins)
                                          (format-ins-brief ins)))]
                         ['(none)
                          (values sp fp uc)]))

                     ;; 检查是否是 load! 位置 (只在同一基本块内)
                     (define at-load? (hash-ref load-locs (cons bb-val i) #f))
                     (define new-ws
                       (if (not at-load?)
                           ws
                           (let ()
                             (define loc-str
                               (if (and (ast-directive? ins) (ast-directive-loc ins))
                                   (format-srcloc (ast-directive-loc ins))
                                   "unknown"))
                             (define fn-name (asm-function-name fn))
                             (match new-sp
                               ['unknown
                                (cons (format "警告 [~a] ~a: load! 处栈状态未知\n  原因: ~a"
                                              fn-name loc-str (or new-uc "未知"))
                                      ws)]
                               [(? (negate zero?))
                                (cons (format "警告 [~a] ~a: load! 处栈不平衡，SP 偏移 = ~a 字节"
                                              fn-name loc-str new-sp)
                                      ws)]
                               [_ (if (zero? new-vl)
                                      ws
                                      (cons (format "警告 [~a] ~a: load! 处栈不平衡，SP 偏移 = ~a 个 VL"
                                                    fn-name loc-str new-vl)
                                            ws))]))))

                     (values new-ws new-sp new-fp #t new-uc new-vl))))))))

     (reverse result-warnings)]))

;; 格式化指令的源位置
(define (format-ins-loc ins)
  (define loc
    (match ins
      [(? ast-ins?) (ast-ins-loc ins)]
      [(? ast-directive?) (ast-directive-loc ins)]
      [_ #f]))
  (if loc (format-srcloc loc) "unknown"))

;; 格式化指令的简短描述
(define (format-ins-brief ins)
  (match ins
    [(? ast-ins?)
     (define op-strs
       (for/list ([o (in-list (ast-ins-operands ins))])
         (format-operand-brief o)))
     (format "(~a ~a)" (ast-ins-mnemonic ins) (string-join op-strs " "))]
    [(? ast-directive?)
     (format "(: ~a ...)" (ast-directive-kind ins))]
    [_ "?"]))

;; 格式化操作数的简短描述
(define (format-operand-brief op)
  (match op
    [(? ast-reg?)
     (define kind (ast-reg-kind op))
     (match (ast-reg-id op)
       ['sp "sp"]
       ['fp "fp"]
       ['xzr "xzr"]
       ['wzr "wzr"]
       [(? symbol? id) (format "~a.~a" kind id)]
       [id (format "~a~a" kind id)])]
    [(? ast-imm?)
     (format "#~a" (ast-imm-value op))]
    [(? ast-mem?)
     (define base-str (format-operand-brief (ast-mem-base op)))
     (define offset (ast-mem-offset op))
     (define off-str (and offset (format-operand-brief offset)))
     (match (ast-mem-index-mode op)
       ['pre  (if off-str (format "(~a ~a !)" base-str off-str) (format "(~a !)" base-str))]
       ['post (if off-str (format "(~a) ~a" base-str off-str) (format "(~a)" base-str))]
       [_     (if off-str (format "(~a ~a)" base-str off-str) (format "(~a)" base-str))])]
    [_ "?"]))

;; 分析单条指令对栈状态的影响
;; 返回: '(effect-type . args)
;; effect-type: 'sub-sp | 'add-sp | 'mov-sp-fp | 'mov-fp-sp | 'write-fp | 'write-sp | 'none
(define (analyze-stack-effect ins)
  (match ins
    [(? ast-ins?)
     (define op (ast-ins-mnemonic ins))
     (define operands (ast-ins-operands ins))
     (match op
       ['addvl
        (match operands
          [(list (? is-sp-reg?) (? is-sp-reg?) (? ast-imm? imm)) (list 'addvl-sp (ast-imm-value imm))]
          [(list (? is-sp-reg?) _ ...) '(write-sp)]
          [_ '(none)])]
       ['sub
        (match operands
          [(list (? is-sp-reg?) (? is-sp-reg?) (? ast-imm? imm) _ ...)
           (list 'sub-sp (ast-imm-value imm))]
          [(list (? is-sp-reg?) _ ...) '(write-sp)]
          [_ '(none)])]

       ['add
        (match operands
          [(list (? is-sp-reg?) (? is-sp-reg?) (? ast-imm? imm) _ ...)
           (list 'add-sp (ast-imm-value imm))]
          [(list (? is-sp-reg?) _ ...) '(write-sp)]
          [_ '(none)])]

       ['mov
        (match operands
          [(list (? is-sp-reg?) (? fp-reg?) _ ...) '(mov-sp-fp)]
          [(list (? fp-reg?) (? is-sp-reg?) _ ...) '(mov-fp-sp)]
          [(list (? fp-reg?) _ ...) '(write-fp)]
          [(list (? is-sp-reg?) _ ...) '(write-sp)]
          [_ '(none)])]

       ;; str/stp with pre-index: (str reg (sp #N !)) → SP += N
       [(or 'str 'stp)
        (define mem (last operands))
        (match mem
          [(? ast-mem?)
           #:when (and (is-sp-reg? (ast-mem-base mem))
                       (eq? (ast-mem-index-mode mem) 'pre)
                       (ast-imm? (ast-mem-offset mem)))
           (define imm-value (ast-imm-value (ast-mem-offset mem)))
           (list 'add-sp imm-value)]
          [_ '(none)])]

       ;; ldr/ldp with post-index: (ldr reg (sp) #N) → SP += N
       [(or 'ldr 'ldp)
        (define mem (last operands))
        (match mem
          [(? ast-mem?)
           #:when (and (is-sp-reg? (ast-mem-base mem))
                       (eq? (ast-mem-index-mode mem) 'post)
                       (ast-imm? (ast-mem-offset mem)))
           (define imm-value (ast-imm-value (ast-mem-offset mem)))
           (list 'add-sp imm-value)]
          [_ '(none)])]

       [_
        (match operands
          [(list (? is-sp-reg?) _ ...) '(write-sp)]
          [(list (? fp-reg?) _ ...) '(write-fp)]
          [_ '(none)])])]
    [_ '(none)]))

;; 判断是否是 SP 寄存器
;; 只认 GPR: v31/z31 作目的不是写 sp (评审 1 R5-7)
(define (is-sp-reg? op)
  (and (ast-reg? op)
       (gpr-kind? (ast-reg-kind op))
       (match (ast-reg-id op)
         [(or 'sp 31) #t]
         [_ #f])))


;; 分配 stack slots
;; 返回: (values slot-table total-size sve-slots)
(define (allocate-slots reg-keys config)
  (define alignment (save-load-config-stack-alignment config))

  ;; 按类别分组
  (define gpr-regs (filter-by-class 'gpr reg-keys))
  (define fpr-regs (filter-by-class 'fpr reg-keys))
  (define sve-z-regs (filter-by-class 'sve-z reg-keys))
  (define sve-p-regs (filter-by-class 'sve-p reg-keys))

  ;; 排序: GPR 中 x29, x30 优先
  (define (gpr-sort-key k)
    (match (reg-key-num k)
      [29 0]
      [30 1]
      [n (+ 10 n)]))
  (define sorted-gpr (sort gpr-regs < #:key gpr-sort-key))
  (define sorted-fpr (sort fpr-regs < #:key reg-key-num))
  (define sorted-sve-z (sort sve-z-regs < #:key reg-key-num))
  (define sorted-sve-p (sort sve-p-regs < #:key reg-key-num))

  ;; 分配固定大小的槽 (GPR: 8, FPR: 16)
  ;; GPR slots
  (define-values (table-after-gpr offset-after-gpr)
    (for/fold ([tbl regkey-om-empty]
               [off 0])
              ([key (in-list sorted-gpr)])
      (values (regkey-om-set tbl key (slot-info off 8 'gpr))
              (+ off 8))))

  ;; 对齐到 16 字节 (为 FPR 准备)
  (define fpr-base-offset
    (if (and (pair? sorted-fpr) (not (= (modulo offset-after-gpr 16) 0)))
        (align-up offset-after-gpr 16)
        offset-after-gpr))

  ;; FPR slots
  (define-values (table-after-fpr offset-after-fpr)
    (for/fold ([tbl table-after-gpr]
               [off fpr-base-offset])
              ([key (in-list sorted-fpr)])
      (values (regkey-om-set tbl key (slot-info off 16 'fpr))
              (+ off 16))))

  ;; 对齐总大小
  (define total-size (align-up offset-after-fpr alignment))

  ;; SVE 槽 (定长区之上, 见 generate-save-code): z 槽 j 在 [base + j·VL]; 谓词的
  ;; `[sp, #k, mul vl]` 以 PL = VL/8 计, 谓词槽 k 排在 z 槽之后 (8·nz + k)。共
  ;; nz + ⌈np/8⌉ 个 VL (原先 z 与谓词共用一个以 VL 计的序号, 谓词槽落进 z 槽里)
  (define nz (length sorted-sve-z))
  (define table-after-sve-z
    (for/fold ([tbl table-after-fpr])
              ([key (in-list sorted-sve-z)] [j (in-naturals)])
      (regkey-om-set tbl key (slot-info j 'vl 'sve-z))))
  (define table-after-sve
    (for/fold ([tbl table-after-sve-z])
              ([key (in-list sorted-sve-p)] [k (in-naturals)])
      (regkey-om-set tbl key (slot-info (+ (* 8 nz) k) 'vl 'sve-p))))
  (define sve-slot-count (+ nz (quotient (+ (length sorted-sve-p) 7) 8)))
  (unless (<= (+ (* 8 nz) (length sorted-sve-p)) 256)
    (error 'save-load "可伸缩寄存器保存槽过多: ~a 个 z、~a 个谓词" nz (length sorted-sve-p)))

  (values table-after-sve total-size sve-slot-count))

;; 对齐
(define (align-up n alignment)
  (* (quotient (+ n (sub1 alignment)) alignment) alignment))

;; ============================================================
;; 收集使用的 callee-saved 寄存器
;; ============================================================

;; 收集函数中使用的 callee-saved 寄存器
;; fn           : asm-function
;; alloc-result : alloc-result (含 assignment reg-om)
;; abi          : abi-config — 分配用的有效 ABI (颜色换寄存器编号)
;; contract-abi : abi-config — 函数声明的契约: 收它 preserved 里本函数写的 (callee-saved.rkt)。
;;                原先按有效 ABI 的可分配 ∩ preserved 收, banned 且 preserved 的 (wideargs 的
;;                x19-x30) 被手写指令或调用改写时不存; 契约保 x16/x17 时溢出禁用它们并移出
;;                有效 ABI 的 preserved, 溢出代码写了也不存 (评审 3 R-7、R-8)
;; class        : 'gpr | 'fpr | 'sve-p (z 按 FPR 收: 写 z8 改写 v8, 存法见 fpr-save-class)
;; → (listof integer) — 升序排列的物理寄存器编号
;; contracts: 有时, 被调方按其契约不保住而本函数要保存的寄存器也算 (调用会改它们:
;; aapcs64 函数 bl 一个 omul 函数, x19/x20 由 omul 随意用; FPR 按本函数的保存宽度, 被调方
;; 保得更窄时高位也由本函数保存)
(define (collect-used-callee-saved fn alloc-result abi class [contracts #f]
                                   #:contract-abi [contract-abi abi])
  ;; assignment : reg-om[reg-id → color]
  (define assignment (alloc-result-assignment alloc-result))

  ;; abi-class : 'gpr | 'fpr | 'predicate
  (define abi-class
    (case class
      [(gpr fpr) class]
      [(sve-p) 'predicate]
      [else (raise-argument-error 'collect-used-callee-saved "(or/c 'gpr 'fpr 'sve-p)" class)]))

  (define (assignment-class-matches? rid)
    (eq? (reg-id-class rid) abi-class))

  (define cfg (abi-get-class-config contract-abi abi-class))
  ;; callee-saved : intbits | #f — 契约要保住的寄存器
  (define callee-saved (and cfg (contract-preserved contract-abi abi-class)))

  ;; 无 callee-saved 配置则返回空
  (if (not callee-saved)
      '()
      (let ()
        ;; 使用 intbits 收集已使用的 callee-saved 寄存器编号
        ;; 寄存器编号为小非负整数 (0-31)，适合 intbits 表示

        ;; 初始集合: GPR 始终包含 x29 (FP), x30 (LR)
        (define initial-regs
          (if (eq? class 'gpr)
              (intbits-set (intbits-set intbits-empty 29) 30)
              intbits-empty))

        ;; 从分配结果收集 callee-saved 寄存器
        (define regs-from-alloc
          (for/fold ([bs initial-regs])
                    ([kv (in-reg-om assignment)])
            (define rid (car kv))
            (define color (cdr kv))
            (define reg-num (abi-color->reg abi abi-class color))
            (if (and (assignment-class-matches? rid)
                     reg-num
                     (intbits-ref callee-saved reg-num))
                (intbits-set bs reg-num)
                bs)))

        ;; 扫描直接使用的物理寄存器
        ;; regs-final : intbits — 所有已使用的 callee-saved 寄存器编号
        ;; 直接出现的物理寄存器 (physical-regs.rkt: 进寄存器列表、认 z; 评审 2 R-7: 原先只看
        ;; 顶层与内存操作数, ld1 {v8.2d, v9.2d}、ldr z8 写的 v8-v15 漏存)
        (define regs-final
          (for*/fold ([bs regs-from-alloc])
                     ([kv (in-intmap-pairs (asm-function-blocks fn))]
                      [ins (in-pvector (basic-block-instructions (cdr kv)))]
                      [kn (in-list (instruction-physical-regs ins))])
            (define n (cdr kn))
            (if (and (eq? (kind->class* (car kn) class) class) (intbits-ref callee-saved n))
                (intbits-set bs n)
                bs)))

        (define regs-with-calls
          (intbits-union regs-final
                         (intbits-intersect callee-saved
                                            (fn-call-clobbers fn contracts abi-class
                                                              #:width (class-saved-width cfg abi-class)))))

        ;; intbits 自然有序，直接转为升序列表
        (for/list ([i (in-intbits regs-with-calls)])
          i))))

;; 本函数要保住的值宽: FPR 取契约的 saved-width (AAPCS64 64, 128 / vl 的契约更宽), 调用
;; 改写集按它算 (fn-call-clobbers); 其他类按整个寄存器 (#f)
(define (class-saved-width cfg abi-class)
  (and cfg (eq? abi-class 'fpr) (reg-class-config-saved-width cfg)))

;; .save all 存 FPR 的类: 契约保整个 z (saved-width vl) 时 'sve-z (按 VL 存 z), 否则 'fpr (存 q)
(define (fpr-save-class abi)
  (define cfg (abi-get-class-config abi 'fpr))
  (if (and cfg (eq? (reg-class-config-saved-width cfg) 'vl)) 'sve-z 'fpr))

;; 显式 .save 列表 (没有 .save all 时) 漏了的、本函数改写的 callee-saved 寄存器名 ("x19" "v8" ...)。
;; 改写 = fn-physical-writes (指令的定义、.frame 写的 x29) + 调用改写的; 只读不算 (透传的上下文
;; 寄存器)。fn 是分配之后的 (虚拟寄存器已换成物理, 含溢出代码)。
;; callee-saved 按函数声明的契约 (preserved) 算: 原先用分配的有效 ABI, 有 .frame 时它禁用
;; x29 并移出 preserved, .save x19 + .frame 改写了调用方的 x29 而不报 (评审 2 R-16)
(define (explicit-save-missing fn abi contracts)
  (define saves (fn-save-lists fn))
  (cond
    [(or (null? saves) (ormap (lambda (x) (eq? x 'all)) saves)) '()]
    [else
     ;; 契约保整个 z (saved-width vl) 时, 列表里的 FPR 要写 z 才存整个 z (v/q/d 存 q)
     (define z-save? (eq? (fpr-save-class abi) 'sve-z))
     ;; 手写帧记录 (stp x29, x30, [sp, #-N]! ... ldp x29, x30, [sp], #N): x29、x30 由它保存与恢复,
     ;; 之间的 mov x29, sp 与弹栈的写不算漏存 (评审 3 R-15: 原先要求把 x29、x30 也列进 .save, 列了
     ;; 就存两次)
     (define frame-record?
       (for*/or ([kv (in-intmap-pairs (asm-function-blocks fn))]
                 [ins (in-pvector (basic-block-instructions (cdr kv)))])
         (frame-record-push? ins)))
     (define listed
       (for*/fold ([h (if frame-record? (hash (cons 'gpr 29) #t (cons 'gpr 30) #t) (hash))])
                  ([regs (in-list saves)] [r (in-list regs)] #:when (ast-reg? r))
         (define id (ast-reg-id r))
         (define n (cond [(exact-integer? id) id] [(eq? id 'fp) 29] [(eq? id 'lr) 30] [else #f]))
         (define file (register-kind-file (ast-reg-kind r)))
         (if (and n (or (not (and z-save? (eq? file 'fpr))) (eq? (ast-reg-kind r) 'z)))
             (hash-set h (cons file n) #t)
             h)))
     (define written (fn-physical-writes fn))
     ;; 调用改写的: 与 .save all 同一个集合 (FPR 按本函数契约的 saved-width; 原先不带宽度)。
     ;; 三类都查 (原先不查谓词, 契约保 p4-p15 时写了 p5 也不报; 评审 2 S-7)
     (define written+calls
       (for*/fold ([h written])
                  ([c (in-list '(gpr fpr predicate))]
                   [n (in-intbits (fn-call-clobbers fn contracts c
                                                    #:width (class-saved-width (abi-get-class-config abi c) c)))])
         (hash-set h (cons c n) #t)))
     ;; import 了上下文的函数自己的字段寄存器不要求在列表里 (callee-saved.rkt fn-own-field-regs)
     (define family (fn-own-field-regs fn))
     (sort
      (for/list ([k (in-hash-keys written+calls)]
                 #:when (memq (car k) '(gpr fpr predicate))
                 #:when (intbits-ref (contract-preserved abi (car k)) (cdr k))
                 #:unless (and (eq? (car k) 'gpr) (memv (cdr k) family))
                 #:unless (hash-ref listed k #f))
        (if (and z-save? (eq? (car k) 'fpr))
            (format "z~a" (cdr k))
            (format-phys-reg (car k) (cdr k))))
      string<?)]))

;; 物理寄存器的种类在 collect-used-callee-saved 的 class 下归哪类: 'fpr 收集里 z 也算 (写 z8
;; 改写 v8); 'sve-z 只算 z
(define (kind->class* kind class)
  (define k (kind->class kind))
  (if (and (eq? class 'fpr) (eq? k 'sve-z)) 'fpr k))

;; ============================================================
;; 代码生成 - 展开 save!/load!
;; ============================================================

(define (expand-save-load fn context [config default-save-load-config])
  (define slot-table (save-load-context-slot-table context))
  (define total-size (save-load-context-total-stack-size context))
  (define sve-slots (save-load-context-sve-stack-slots context))
  (define first-save (save-load-context-first-save-loc context))
  (define load-locs (save-load-context-load-locs context))
  (define all-expansion (save-load-context-all-expansion context))
  (define resolved-regs (save-load-context-resolved-regs context))
  (define alloca? (save-load-context-alloca? context))

  ;; 重写每个基本块
  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define bb-val (car kv))
      (define block (cdr kv))
      (define new-block
        (expand-block block bb-val slot-table total-size sve-slots
                      first-save load-locs all-expansion resolved-regs
                      alloca? (save-load-context-frame-setup context) config))
      (intmap-set blocks bb-val new-block)))

  (struct-copy asm-function fn [blocks new-blocks]))

;; 中途 (非首个 save!、非结尾 load!) 位置 (bb-val, i) 的保存槽基址: 建帧点之后按 x29 (x29 =
;; 保存区底 + 建帧时 sp 的偏移 f, 槽在 [x29, #off - f]); 建帧点之前或没有建帧点时按 sp
;; 尾声从帧指针复原 sp 到保存区底: 建帧时 sp 在保存区底之下 -f 字节 (.save 与建帧点之间的
;; sub sp, 含帧记录之上的溢出区, spill-layout.rkt), 复原为 x29 + (-f); 不知道或为 0 时
;; mov sp, x29 (合并 v9.3-dev 时: 原先一律 mov sp, x29, .save 与 .frame 之间有 sub sp 时
;; 复原错位)
(define (sp-from-fp setup)
  (define f (and setup (frame-setup-info-sp-offset setup)))
  (define n (if f (- f) 0))
  (cond
    [(<= n 0) (list (make-ins 'mov (list sp-reg fp-reg)))]
    [(<= n 4095) (list (make-ins 'add (list sp-reg fp-reg (make-imm n))))]
    [else
     (define lo (bitwise-and n 4095))
     (append (list (make-ins 'add (list sp-reg fp-reg (make-imm (arithmetic-shift n -12))
                                        (ast-shift 'lsl #f no-srcloc) (make-imm 12))))
             (if (zero? lo) '() (list (make-ins 'add (list sp-reg sp-reg (make-imm lo))))))]))

(define (mid-slot-base setup bb-val i ins)
  (define loc (and setup (frame-setup-info-loc setup)))
  (cond
    [(and loc (or (not (equal? bb-val (car loc))) (> i (cdr loc))))
     (define f (frame-setup-info-sp-offset setup))
     (unless f
       (error 'save-load "~a: 中途的 .save/.restore 在建帧之后, 但建帧时 sp 相对保存区底的位置不确定 (首个 .save 与 mov fp, sp / .frame 之间改了 sp)"
              (format-srcloc (ast-srcloc ins))))
     (cons fp-reg (- f))]
    [else (cons sp-reg 0)]))

;; 寄存器种类 -> 保存的类: z 按 VL 存 (sve-z), 谓词 (p 与 pn) 按 PL 存 (sve-p), 其余同寄存器堆
;; (原先 pn 落 else 'gpr, .save pn8 生成 str x8; 评审 1 R3-7)
(define (kind->class kind)
  (define file (register-kind-file kind))
  (cond
    [(eq? kind 'z) 'sve-z]
    [(eq? file 'predicate) 'sve-p]
    [else file]))

;; 从物理寄存器列表构建 reg-key 列表
(define (regs->reg-keys regs)
  (for/list ([reg (in-list regs)])
    (define kind (ast-reg-kind reg))
    (define id (ast-reg-id reg))
    (define class (kind->class kind))
    (make-reg-key class id)))

;; 展开单个基本块
(define (expand-block block bb-val slot-table total-size sve-slots
                      first-save load-locs all-expansion resolved-regs
                      alloca? setup config)
  (define instructions (basic-block-instructions block))

  (define new-instructions
    (for/fold ([result (pvector-empty)])
              ([ins (in-pvector instructions)]
               [i (in-naturals)])
      (match ins
        ;; save! 指令
        [(? ast-directive?)
         #:when (eq? (ast-directive-kind ins) 'save!)
         (define point-loc (cons bb-val i))
         (define reg-keys (hash-ref resolved-regs point-loc '()))

         ;; 是否是第一个 save!
         (define is-first?
           (and first-save
                (= (car first-save) bb-val)
                (= (cdr first-save) i)))

         (parameterize ([current-generated-loc (ast-srcloc ins)]
                        [current-slot-base (if is-first? (cons sp-reg 0) (mid-slot-base setup bb-val i ins))])
           (generate-save-code result reg-keys slot-table
                               total-size sve-slots is-first? config))]

        ;; load! 指令
        [(? ast-directive?)
         #:when (eq? (ast-directive-kind ins) 'load!)
         (define point-loc (cons bb-val i))
         (define reg-keys (hash-ref resolved-regs point-loc '()))

         ;; 仅结尾 load! 负责释放栈空间
         (define should-dealloc?
           (hash-ref load-locs (cons bb-val i) #f))

         ;; 变长栈分配 (.alloca) 后 sp 是动态的; 在释放栈的 epilogue load! 前
         ;; 从帧指针复原 sp 到保存区底, 使后续 sp-relative 复原/后索引
         ;; 释放 (ldp x29,x30,[sp],#N) 恢复到进入时的 sp。
         (define result+
           (if (and should-dealloc? alloca?)
               (for/fold ([r result]) ([i (in-list (sp-from-fp setup))]) (pvector-cons-right r i))
               result))

         (parameterize ([current-generated-loc (ast-srcloc ins)]
                        [current-slot-base (if should-dealloc? (cons sp-reg 0) (mid-slot-base setup bb-val i ins))])
           (generate-load-code result+ reg-keys slot-table
                               total-size sve-slots should-dealloc? config))]

        ;; .frame: 在前导保存 x29/x30 之后建立帧指针 —— `add x29, sp, #0`。
        ;; 源码里放在 .save 之后, 故此刻 sp 已 = 帧基址。
        [(? ast-directive?)
         #:when (eq? (ast-directive-kind ins) 'frame)
         (parameterize ([current-generated-loc (ast-srcloc ins)])
           (pvector-cons-right result
             (make-ins 'add (list fp-reg sp-reg (make-imm 0)))))]

        ;; .alloca xN [, k]: 变长栈分配 —— `sub sp, sp, xN, lsl #k`。
        [(? ast-directive?)
         #:when (eq? (ast-directive-kind ins) 'alloca)
         (define args (ast-directive-args ins))
         (define areg (first args))
         (define shift (second args))
         (parameterize ([current-generated-loc (ast-srcloc ins)])
           (pvector-cons-right result
             (make-ins 'sub
               (list sp-reg sp-reg areg
                     (ast-shift 'lsl shift no-srcloc)))))]

        ;; 普通指令
        [_ (pvector-cons-right result ins)])))

  (struct-copy basic-block block [instructions new-instructions]))

;; ============================================================
;; 生成 save 代码
;; ============================================================

(define (generate-save-code result reg-keys slot-table total-size sve-slots is-first? config)
  (define use-paired? (save-load-config-use-paired? config))

  ;; 按类别分组
  (define gpr-keys (filter-by-class 'gpr reg-keys))
  (define fpr-keys (filter-by-class 'fpr reg-keys))
  (define sve-z-keys (filter-by-class 'sve-z reg-keys))
  (define sve-p-keys (filter-by-class 'sve-p reg-keys))

  ;; 1. 先构建固定大小寄存器 (GPR/FPR) 的保存指令
  ;;    这样可以在 is-first? 时把栈分配折叠到首条 store 的 pre-index 中
  (define fixed-save-ops
    (let ()
      (define ops-after-gpr
        (generate-store-pairs (pvector-empty) gpr-keys slot-table 'x use-paired?))
      (generate-store-pairs ops-after-gpr fpr-keys slot-table 'q use-paired?)))

  ;; 2. 尝试把 "sub sp, sp, #N" 折叠成首条 "stp/str ..., [sp, #-N]!"
  (define-values (folded-save-ops folded?)
    (if (and is-first? (> total-size 0))
        (fold-stack-allocation-into-first-store fixed-save-ops total-size)
        (values fixed-save-ops #f)))

  ;; 3. 布局: 可伸缩区 (K 个 VL) 在定长区 (total-size 字节) 之上。首个 save! 先
  ;;    addvl 预留可伸缩区并存 z/谓词 (此刻 sp 即可伸缩区底), 再分配定长区 (sub 或折叠
  ;;    进首条 stp 的前变址) 并存 GPR/FPR。之后 sp 是定长区底: GPR/FPR 槽 [sp, #off]、
  ;;    .frame 的 x29、按 x29 寻址的溢出槽都与没有可伸缩区时相同。
  ;;    (原先 sub 之后 addvl 再按 [sp, #off] 存 GPR/FPR, 落进可伸缩区, 与谓词槽重叠,
  ;;    恢复时又从定长区读)
  ;;    中途的 save! (非首个) 在 sp = 定长区底时取不到可伸缩槽 (要 sp + total-size +
  ;;    j·VL): 有定长区时报错。
  (when (and (not is-first?) (> total-size 0) (or (pair? sve-z-keys) (pair? sve-p-keys)))
    (error 'save-load "中途的 .save 不能保存 z/谓词寄存器 (函数还保存了 GPR/FPR, 可伸缩槽在定长区之上, 地址取不到): ~a"
           (map reg-key-name (append sve-z-keys sve-p-keys))))
  (define result-after-sve-alloc
    (if (and is-first? (> sve-slots 0))
        (for/fold ([r result]) ([i (in-list (sve-adjust-instructions (- sve-slots) (current-generated-loc)))])
          (pvector-cons-right r i))
        result))
  (define result-after-sve
    (generate-sve-stores (generate-sve-stores result-after-sve-alloc sve-z-keys slot-table 'z)
                         sve-p-keys slot-table 'p))

  ;; 4. 定长区: 若已折叠到 pre-index，不再单独生成 sub
  (define result-after-alloc
    (if (and is-first? (> total-size 0) (not folded?))
        (pvector-append-list result-after-sve (sp-adjust-instructions 'sub total-size (current-generated-loc)))
        result-after-sve))

  ;; 5. 追加 GPR/FPR 保存指令
  (for/fold ([res result-after-alloc])
            ([ins (in-pvector folded-save-ops)])
    (pvector-cons-right res ins)))

;; 判断内存操作数是否是 [sp, #0] (offset 模式)
(define (sp-zero-offset-mem? mem)
  (and (ast-mem? mem)
       (is-sp-reg? (ast-mem-base mem))
       (eq? (ast-mem-index-mode mem) 'offset)
       (ast-imm? (ast-mem-offset mem))
       (= (ast-imm-value (ast-mem-offset mem)) 0)))

;; stp/ldp 立即数可编码性检查 (前变址、后变址与带符号偏移同一范围)
;; x 寄存器对:  imm ∈ [-512, 504], 步长 8
;; q 寄存器对:  imm ∈ [-1024, 1008], 步长 16
(define (stp-pre-index-imm-encodable? reg-kind imm)
  (match reg-kind
    ['x (and (<= -512 imm 504) (= (modulo imm 8) 0))]
    ['q (and (<= -1024 imm 1008) (= (modulo imm 16) 0))]
    [_ #f]))

;; 尝试把首条 [sp, #0] 的 stp/str 改写成 pre-index 形式:
;;   stp x29, x30, [sp, #0]  ->  stp x29, x30, [sp, #-N]!
;; 返回: (values new-ops folded?)
(define (fold-stack-allocation-into-first-store save-ops total-size)
  (let loop ([i 0] [n (pvector-length save-ops)])
    (cond
      [(>= i n) (values save-ops #f)]
      [else
       (define ins (pvector-ref save-ops i))
       (match ins
         [(ast-ins 'stp #f (list r1 r2 mem) _)
          (define imm (- total-size))
          (if (and (sp-zero-offset-mem? mem)
                   (ast-reg? r1)
                   (stp-pre-index-imm-encodable? (ast-reg-kind r1) imm))
              (values
               (pvector-set save-ops i
                            (make-ins 'stp (list r1 r2 (make-sp-mem imm 'pre))))
               #t)
              (loop (add1 i) n))]
         [_ (loop (add1 i) n)])])))

;; 存取保存槽的指令 (op: 'str | 'ldr): 两个寄存器 (槽相邻, 低地址在前) 用 stp/ldp; 最终偏移
;; (槽偏移 + 基址偏差, make-sp-mem) 超出 stp/ldp 的范围时拆成两条 str/ldr。单条的偏移要在
;; str/ldr 的无符号偏移 (按槽宽对齐, 至多 4095 个槽宽) 或 stur/ldur 的 [-256, 255] 之内, 否则
;; 报错。中途的 .save/.restore 按 x29 寻址, 建帧前用户 sub sp 大时偏移大 (评审 3 R-9: 原先照写
;; stp x2, x3, [x29, #1040], 两个汇编器都拒)
(define (slot-access-instructions op kind regs off)
  (define size (if (eq? kind 'q) 16 8))
  (define (final-offset o) (ast-imm-value (ast-mem-offset (make-sp-mem o))))
  (define (single r o)
    (define imm (final-offset o))
    (unless (or (<= -256 imm 255)
                (and (<= 0 imm (* 4095 size)) (zero? (modulo imm size))))
      (error 'save-load "~a: .save/.restore 的槽在 [~a, #~a], 超出 ~a 的偏移范围"
             (format-srcloc (current-generated-loc))
             (if (is-sp-reg? (car (current-slot-base))) "sp" "x29") imm op))
    (make-ins op (list r (make-sp-mem o))))
  (match regs
    [(list r1 r2)
     (if (stp-pre-index-imm-encodable? kind (final-offset off))
         (list (make-ins (if (eq? op 'str) 'stp 'ldp) (list r1 r2 (make-sp-mem off))))
         (list (single r1 off) (single r2 (+ off size))))]
    [(list r) (list (single r off))]))

(define (pvector-append-list pv lst)
  (for/fold ([r pv]) ([i (in-list lst)]) (pvector-cons-right r i)))

;; 生成成对存储指令
(define (generate-store-pairs result keys slot-table kind use-paired?)
  ;; 按偏移排序
  (define sorted-keys
    (sort keys <
          #:key (lambda (k)
                  (slot-info-offset (regkey-om-ref slot-table k #f)))))

  (let loop ([ks sorted-keys] [res result])
    (match ks
      ['() res]
      [(list k1 k2 rest ...)
       #:when use-paired?
       (define slot1 (regkey-om-ref slot-table k1 #f))
       (define slot2 (regkey-om-ref slot-table k2 #f))
       (define off1 (slot-info-offset slot1))
       (define off2 (slot-info-offset slot2))
       (define slot-size (slot-info-size slot1))
       (define reg1 (make-phys-reg kind (reg-key-num k1)))
       (define reg2 (make-phys-reg kind (reg-key-num k2)))
       (if (= off2 (+ off1 slot-size))
           ;; 连续，可以用 stp
           (loop rest (pvector-append-list res (slot-access-instructions 'str kind (list reg1 reg2) off1)))
           ;; 不连续，单独存储 k1
           (loop (cons k2 rest) (pvector-append-list res (slot-access-instructions 'str kind (list reg1) off1))))]
      [(cons k rest)
       (define slot (regkey-om-ref slot-table k #f))
       (define off (slot-info-offset slot))
       (define reg (make-phys-reg kind (reg-key-num k)))
       (loop rest (pvector-append-list res (slot-access-instructions 'str kind (list reg) off)))])))

;; 生成 SVE 存储
(define (generate-sve-stores result keys slot-table kind)
  (for/fold ([res result])
            ([k (in-list keys)])
    (define slot (regkey-om-ref slot-table k #f))
    (define vl-offset (slot-info-offset slot))
    (define reg (make-phys-reg kind (reg-key-num k)))
    (define mem (make-sp-mem vl-offset 'sve-vl))
    (pvector-cons-right res (make-ins 'str (list reg mem)))))

;; ============================================================
;; 生成 load 代码
;; ============================================================

(define (generate-load-code result reg-keys slot-table total-size sve-slots is-last? config)
  (define use-paired? (save-load-config-use-paired? config))

  ;; 按类别分组
  (define gpr-keys (filter-by-class 'gpr reg-keys))
  (define fpr-keys (filter-by-class 'fpr reg-keys))
  (define sve-z-keys (filter-by-class 'sve-z reg-keys))
  (define sve-p-keys (filter-by-class 'sve-p reg-keys))

  ;; 布局见 generate-save-code: 先恢复 GPR/FPR 并释放定长区, 再恢复 z/谓词并释放
  ;; 可伸缩区。中途的 load! (不释放) 在有定长区时取不到可伸缩槽: 报错
  (when (and (not is-last?) (> total-size 0) (or (pair? sve-z-keys) (pair? sve-p-keys)))
    (error 'save-load "中途的 .restore 不能恢复 z/谓词寄存器 (函数还保存了 GPR/FPR, 可伸缩槽在定长区之上, 地址取不到): ~a"
           (map reg-key-name (append sve-z-keys sve-p-keys))))

  ;; 3. 生成 FPR 加载
  (define result-after-fpr
    (generate-load-pairs result fpr-keys slot-table 'q use-paired?
                         #f 0))  ; FPR 不使用 post-index

  ;; 4. 生成 GPR 加载
  ;; 检查是否可以使用 post-index：需要有偏移为 0 的 ldp
  ;; 后变址 ldp x29, x30, [sp], #total 只在 total ≤ 504 时可编码 (评审 3 F-7: 原先帧 512 字节时
  ;; 照写 [sp], #512, 两个汇编器都拒; 前变址的 [sp, #-512]! 可以)
  (define can-use-post-index?
    (and is-last?
         use-paired?
         (> total-size 0)
         (stp-pre-index-imm-encodable? 'x total-size)
         ;; 检查是否有连续的两个最低偏移寄存器
         (let ()
           (define sorted
             (sort gpr-keys <
                   #:key (lambda (k)
                           (slot-info-offset (regkey-om-ref slot-table k #f)))))
           (match sorted
             [(list k1 k2 _ ...)
              (define off1 (slot-info-offset (regkey-om-ref slot-table k1 #f)))
              (define off2 (slot-info-offset (regkey-om-ref slot-table k2 #f)))
              (and (= off1 0) (= off2 8))]
             [_ #f]))))  ; 连续且从 0 开始

  (define result-after-gpr
    (generate-load-pairs result-after-fpr gpr-keys slot-table 'x use-paired?
                         can-use-post-index? total-size))

  ;; 5. 如果需要释放但没用 post-index，手动释放
  (define result-after-fixed
    (if (and is-last? (> total-size 0) (not can-use-post-index?))
        (pvector-append-list result-after-gpr (sp-adjust-instructions 'add total-size (current-generated-loc)))
        result-after-gpr))

  ;; 6. z/谓词 (此刻 sp 是可伸缩区底), 最后一个 load! 释放可伸缩区
  (define result-after-sve
    (generate-sve-loads (generate-sve-loads result-after-fixed sve-p-keys slot-table 'p)
                        sve-z-keys slot-table 'z))
  (if (and is-last? (> sve-slots 0))
      (for/fold ([r result-after-sve]) ([i (in-list (sve-adjust-instructions sve-slots (current-generated-loc)))])
        (pvector-cons-right r i))
      result-after-sve))

;; 生成成对加载指令
;; 如果 use-post-index? 为 #t，最后一对使用 post-index (必须是偏移 0 的 ldp)
(define (generate-load-pairs result keys slot-table kind use-paired?
                              use-post-index? post-index-amount)
  ;; 按偏移升序排列
  (define sorted-keys
    (sort keys <
          #:key (lambda (k)
                  (slot-info-offset (regkey-om-ref slot-table k #f)))))

  ;; 如果要用 post-index，先把偏移 0 和 slot-size 的两个寄存器提取出来
  (define-values (post-index-pair other-keys)
    (if (not (and use-post-index? (>= (length sorted-keys) 2)))
        (values #f sorted-keys)
        (match sorted-keys
          [(list k1 k2 rest ...)
           (define off1 (slot-info-offset (regkey-om-ref slot-table k1 #f)))
           (define off2 (slot-info-offset (regkey-om-ref slot-table k2 #f)))
           (define slot-size (slot-info-size (regkey-om-ref slot-table k1 #f)))
           (if (and (= off1 0) (= off2 slot-size))
               (values (list k1 k2) rest)
               (values #f sorted-keys))]
          [_ (values #f sorted-keys)])))

  ;; 对其他寄存器按偏移降序排列（先加载高地址）
  (define remaining-sorted
    (sort other-keys >
          #:key (lambda (k)
                  (slot-info-offset (regkey-om-ref slot-table k #f)))))

  ;; 构建其他寄存器的操作列表
  (define other-ops
    (let loop ([ks remaining-sorted] [ops '()])
      (match ks
        ['() (reverse ops)]
        [(list k1 k2 rest ...)
         #:when use-paired?
         (define slot1 (regkey-om-ref slot-table k1 #f))
         (define slot2 (regkey-om-ref slot-table k2 #f))
         (define off1 (slot-info-offset slot1))
         (define off2 (slot-info-offset slot2))
         (define slot-size (slot-info-size slot1))
         (if (= off1 (+ off2 slot-size))
             (loop rest (cons (list 'ldp k2 k1 off2) ops))
             (loop (cons k2 rest) (cons (list 'ldr k1 off1) ops)))]
        [(cons k rest)
         (define slot (regkey-om-ref slot-table k #f))
         (define off (slot-info-offset slot))
         (loop rest (cons (list 'ldr k off) ops))])))

  ;; 生成其他寄存器的加载指令
  (define result-after-others
    (for/fold ([res result])
              ([op (in-list other-ops)])
      (match op
        [(list 'ldp k1 k2 off)
         (define reg1 (make-phys-reg kind (reg-key-num k1)))
         (define reg2 (make-phys-reg kind (reg-key-num k2)))
         (pvector-append-list res (slot-access-instructions 'ldr kind (list reg1 reg2) off))]
        [(list 'ldr k off)
         (define reg (make-phys-reg kind (reg-key-num k)))
         (pvector-append-list res (slot-access-instructions 'ldr kind (list reg) off))])))

  ;; 最后生成 post-index ldp（如果有）
  (match post-index-pair
    [(list k1 k2)
     (define reg1 (make-phys-reg kind (reg-key-num k1)))
     (define reg2 (make-phys-reg kind (reg-key-num k2)))
     (define mem (make-sp-mem post-index-amount 'post))
     (pvector-cons-right result-after-others
       (make-ins 'ldp (list reg1 reg2 mem)))]
    [_ result-after-others]))

;; 生成 SVE 加载
(define (generate-sve-loads result keys slot-table kind)
  ;; 按 VL 偏移降序
  (define sorted-keys
    (sort keys >
          #:key (lambda (k)
                  (slot-info-offset (regkey-om-ref slot-table k #f)))))

  (for/fold ([res result])
            ([k (in-list sorted-keys)])
    (define slot (regkey-om-ref slot-table k #f))
    (define vl-offset (slot-info-offset slot))
    (define reg (make-phys-reg kind (reg-key-num k)))
    (define mem (make-sp-mem vl-offset 'sve-vl))
    (pvector-cons-right res (make-ins 'ldr (list reg mem)))))
