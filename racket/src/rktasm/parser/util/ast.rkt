#lang racket

(provide
  ;; 源位置
  (struct-out srcloc)
  no-srcloc

  ;; AST 类型
  (struct-out ast-reg)
  (struct-out ast-imm)
  (struct-out ast-label)
  (struct-out ast-name)
  (struct-out ast-form)
  (struct-out ast-shift)
  (struct-out ast-extend)
  (struct-out ast-mem)
  (struct-out ast-writeback)
  (struct-out ast-reglist)
  (struct-out ast-cond)
  (struct-out ast-ins)
  (struct-out ast-directive)

  ;; 寄存器种类所属的寄存器堆
  register-kind-file

  ;; 契约
  reg-kind/c
  shift-kind/c
  extend-kind/c
  cond-code/c
  index-mode/c
  pred-mode/c
  reloc-kind/c
  directive-kind/c

  ;; 工具函数
  ast->string
  ast-srcloc)

;; ============================================================
;; 源位置信息
;; ============================================================

;; 源位置: 文件名、行号、列号、位置、长度
(struct srcloc (source line column position span) #:transparent)

;; 空位置 (用于测试或无位置信息时)
(define no-srcloc (srcloc #f #f #f #f #f))

;; ============================================================
;; AST 定义 - Lisp 风格汇编语法
;; ============================================================
;;
;; 设计原则:
;; - 纯语法解析，不关心语义约束
;; - shift/extend 的 kind 和 amount 分离为独立节点
;; - 寄存器支持组大小 (*n) 和索引 (@n)
;; - 所有节点携带源位置信息
;;
;; 寄存器语法: <kind><id>[*<count>][@<index>][.<element>][/<pred-mode>]
;;   物理: x0, z31.B, p7/m, z0*4@2.D
;;   虚拟: x.name, z.vec*4@2.D, p.mask/z

;; ============================================================
;; 契约定义
;; ============================================================

(define reg-kind/c (or/c 'x 'w 'z 'v 'p 'pn 'b 'h 's 'd 'q))

;; 寄存器种类 -> 所属的寄存器堆: 'gpr (x w)、'fpr (v q d s h b z; z 的低 128 位即 v)、
;; 'predicate (p pn)。各处 (分配、调度、重写、保存、校验) 都从这里取; 种类之外的值报错
;; (评审 1 D 组: 原先十几处各写一份并以 else 兜底, pn 落进 GPR, .save pn8 生成 str x8)
(define (register-kind-file kind)
  (case kind
    [(x w) 'gpr]
    [(v q d s h b z) 'fpr]
    [(p pn) 'predicate]
    [else (raise-argument-error 'register-kind-file "(or/c 'x 'w 'v 'q 'd 's 'h 'b 'z 'p 'pn)" kind)]))
(define shift-kind/c (or/c 'lsl 'lsr 'asr 'ror 'msl))
(define extend-kind/c (or/c 'uxtb 'uxth 'uxtw 'uxtx 'sxtb 'sxth 'sxtw 'sxtx))
(define cond-code/c (or/c 'eq 'ne 'cs 'hs 'cc 'lo 'mi 'pl
                          'vs 'vc 'hi 'ls 'ge 'lt 'gt 'le 'al 'nv))
(define index-mode/c (or/c 'offset 'pre 'post))
(define pred-mode/c (or/c #f 'm 'z))
(define reloc-kind/c (or/c #f 'PAGE 'PAGEOFF 'GOTPAGE 'GOTPAGEOFF))
(define directive-kind/c
  (or/c 'function 'end-function 'label 'section 'align 'global 'extern
        'ascii 'asciz 'byte 'byte2 'byte4 'byte8 'byte16 'byte32
        'save! 'load! 'weak-mov 'inline 'call 'context
        'frame 'alloca))

;; ============================================================
;; AST 结构 (所有节点携带 srcloc)
;; ============================================================

;; 寄存器
;; kind: 'x 'w 'z 'v 'p 'pn 'b 'h 's 'd 'q ('pn 为 P 的谓词计数器视图, 同属谓词类)
;; id: number (物理) | symbol (虚拟) | 'sp | 'zr
;; group-size: number | #f (连续寄存器组大小, *n)
;; index: number | #f (组内索引, @n)
;; element: symbol | #f (元素大小: 'B 'H 'S 'D 'Q 或排列 '4s '2d 等)
;; pred-mode: 'm | 'z | #f (谓词模式)
;; loc: srcloc
(struct ast-reg (kind id group-size index element pred-mode loc) #:transparent)

;; 立即数
(struct ast-imm (value loc) #:transparent)

;; 标签/符号 (可带 relocation 修饰符)
;; reloc: #f | 'PAGE | 'PAGEOFF | 'GOTPAGE | 'GOTPAGEOFF
;;   Apple 语法: sym@PAGE / sym@PAGEOFF / sym@GOTPAGE / sym@GOTPAGEOFF
;;   GNU 语法:   :pg_hi21:sym / :lo12:sym / :got:sym / :got_lo12:sym
(struct ast-label (name reloc loc) #:transparent)

;; 架构名: 屏障选项、预取操作、SVE 模式、TLBI/DC/IC/AT 操作、BTI 目标、系统寄存器 ...
;; (解析器先读成 ast-label, frontend 按 MRS 匹配改写, 见 grammar/util/names.rkt)。
;; 输出原样, 不是符号: 不加 Apple 前缀、不参与标号改名
(struct ast-name (name loc) #:transparent)

;; MRS 写法里解析器没有专门结构的操作数 (SME ZA 瓦片/切片/数组向量 za0h.s[w12, 0]、
;; za.d[w8, 0, vgx2]、{ za0h.q[w12, 0] }, ZT0 { zt0 }, MOPS 的写回寄存器 x2!, PSEL 的
;; p1.d[w12, 1]): 文本片段 (string) 与寄存器 (ast-reg) 交替, 原样输出。寄存器只能是
;; 物理寄存器 (这些位置的寄存器类 W12-W15、W8-W11 等寄存器分配不支持)
(struct ast-form (pieces loc) #:transparent)

;; 移位 (kind + 可选的 amount)
;; 普通指令中 amount 作为独立 ast-imm 跟随
;; 内存寻址中 amount 存在此字段
(struct ast-shift (kind amount loc) #:transparent)

;; 扩展 (kind + 可选的 amount)
;; 普通指令中 amount 作为独立 ast-imm 跟随
;; 内存寻址中 amount 存在此字段
(struct ast-extend (kind amount loc) #:transparent)

;; 条件码
(struct ast-cond (code loc) #:transparent)

;; 内存寻址
;; base: ast-reg
;; offset: ast-reg | ast-imm | #f
;; index-mode: 'offset | 'pre | 'post
;; shift: ast-shift | #f
;; extend: ast-extend | #f
;; loc: srcloc
(struct ast-mem (base offset index-mode shift extend loc) #:transparent)

;; 前变址的 "!": 解析器不产生, 只出现在校验时按模板排列的操作数里
;; ([Xn, #imm]! 在模板里是 "[...]" 与 "!" 两部分, 见 syntax/memory-operand.rkt)
(struct ast-writeback (loc) #:transparent)

;; 寄存器列表 (显式 { reg ... })
(struct ast-reglist (regs loc) #:transparent)

;; 指令
;; mnemonic: symbol
;; suffix: symbol | #f (条件后缀，如 b.eq 中的 'eq)
;; operands: list
;; loc: srcloc
(struct ast-ins (mnemonic suffix operands loc) #:transparent)

;; 元语法指令 (directives)
;; kind: 'function | 'end-function | 'label | 'section | 'align | 'global
;; name: symbol | #f
;; args: (listof any) - 额外参数
;; loc: srcloc
(struct ast-directive (kind name args loc) #:transparent)

;; ============================================================
;; 获取 AST 节点的 srcloc
;; ============================================================

(define (ast-srcloc node)
  (match node
    [(ast-reg _ _ _ _ _ _ loc) loc]
    [(ast-imm _ loc) loc]
    [(ast-label _ _ loc) loc]
    [(ast-name _ loc) loc]
    [(ast-form _ loc) loc]
    [(ast-shift _ _ loc) loc]
    [(ast-extend _ _ loc) loc]
    [(ast-cond _ loc) loc]
    [(ast-mem _ _ _ _ _ loc) loc]
    [(ast-writeback loc) loc]
    [(ast-reglist _ loc) loc]
    [(ast-ins _ _ _ loc) loc]
    [(ast-directive _ _ _ loc) loc]
    [_ no-srcloc]))

;; ============================================================
;; 字符串转换 (用于调试输出)
;; ============================================================

(define (reg-kind->prefix kind)
  (match kind
    ['x "x"] ['w "w"] ['z "z"] ['v "v"] ['p "p"] ['pn "pn"]
    ['b "b"] ['h "h"] ['s "s"] ['d "d"] ['q "q"]))

(define (ast-reg->string r)
  (match-define (ast-reg kind id group-size index element pred-mode _) r)
  (define base
    (match id
      ['sp (if (eq? kind 'x) "sp" "wsp")]
      ['zr (if (eq? kind 'x) "xzr" "wzr")]
      [(? symbol? name) (format "~a.~a" (reg-kind->prefix kind) name)]
      [(? number? n) (format "~a~a" (reg-kind->prefix kind) n)]))
  (define with-group
    (match group-size
      [#f base]
      [n (format "~a*~a" base n)]))
  (define with-index
    (match index
      [#f with-group]
      [n (format "~a@~a" with-group n)]))
  (define with-elem
    (match element
      [#f with-index]
      [e (format "~a.~a" with-index e)]))
  (match pred-mode
    [#f with-elem]
    [m (format "~a/~a" with-elem m)]))

(define (ast->string node)
  (match node
    [(ast-reg _ _ _ _ _ _ _) (ast-reg->string node)]
    [(ast-imm v _) (format "#~a" v)]
    [(ast-label name reloc _)
     (if reloc
         (format "~a@~a" name reloc)
         (symbol->string name))]
    [(ast-name name _) (format "~a" name)]
    [(ast-form pieces _)
     (apply string-append (for/list ([x (in-list pieces)]) (if (string? x) x (ast-reg->string x))))]
    [(ast-shift kind amount _)
     (if amount
         (format "~a #~a" (symbol->string kind) amount)
         (symbol->string kind))]
    [(ast-extend kind amount _)
     (if amount
         (format "~a #~a" (symbol->string kind) amount)
         (symbol->string kind))]
    [(ast-cond code _) (symbol->string code)]
    [(ast-mem base offset index-mode shift extend _)
     (define inner-parts
       (filter values
               (list (ast->string base)
                     (and offset (ast->string offset))
                     (and shift (ast->string shift))
                     (and extend (ast->string extend)))))
     (define inner (string-join inner-parts " "))
     (match index-mode
       ['offset (format "(~a)" inner)]
       ['pre (format "(~a !)" inner)]
       ['post (format "(~a) post" inner)])]
    [(ast-reglist regs _)
     (format "{ ~a }" (string-join (map ast->string regs) " "))]
    [(ast-ins mnem suffix operands _)
     (define mnem-str
       (match suffix
         [#f (symbol->string mnem)]
         [s (format "~a.~a" mnem s)]))
     (match operands
       ['() (format "(~a)" mnem-str)]
       [ops (format "(~a ~a)" mnem-str (string-join (map ast->string ops) " "))])]
    [(ast-directive kind name args _)
     (match* (kind name args)
       [('function n attrs)
        (define attr-str
          (if (and (hash? attrs) (> (hash-count attrs) 0))
              (string-join
               (for/list ([(k v) (in-hash attrs)])
                 (if (eq? v #t)
                     (format "(~a)" k)
                     (format "(~a ~a)" k v)))
               " ")
              ""))
        (if (string=? attr-str "")
            (format "(: function ~a)" n)
            (format "(: function ~a ~a)" n attr-str))]
       [('end-function #f _) "(: end-function)"]
       [('label n _) (format "(: label ~a)" n)]
       [('section n _) (format "(: section ~a)" n)]
       [('align #f (list n)) (format "(: align ~a)" n)]
       [('global n _) (format "(: global ~a)" n)]
       [(_ n args)
        (if n
            (format "(: ~a ~a~a)" kind n
                    (if (null? args) "" (format " ~a" (string-join (map ~a args) " "))))
            (format "(: ~a~a)" kind
                    (if (null? args) "" (format " ~a" (string-join (map ~a args) " ")))))])]))
