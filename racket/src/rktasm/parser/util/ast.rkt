#lang racket

(provide
  ;; 源位置
  (struct-out srcloc)
  no-srcloc
  (struct-out frame-note)
  local-ref?
  make-local-ref
  local-ref-offset
  ast-reg-group-member

  ;; AST 类型
  (struct-out ast-reg)
  (struct-out ast-imm)
  (struct-out ast-label)
  (struct-out ast-pool)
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

  ;; 寄存器种类与寄存器堆的事实 (只在这里写)
  register-kind-file
  register-kind-bytes
  register-file-count
  register-file-kind
  register-file-prefix

  ;; 操作数里的寄存器
  operand-registers

  ;; rktasm 合成的名字 (__asmp_ 开头)
  synthetic-name?
  synthetic-prefix
  synthetic-name
  derived-reg-name
  derived-reg-name?

  ;; 立即数是浮点常数的助记符
  fp-constant-mnemonic?

  ;; 契约
  reg-kind/c
  register-kinds
  gpr-kind?
  shift-kind/c
  extend-kind/c
  cond-code/c
  index-mode/c
  pred-mode/c
  reloc-kind/c
  directive-kind/c

  ;; 重定位修饰
  gnu-relocation-kind
  elf-only-relocations
  gnu-relocation-prefix
  apple-relocation-suffix
  addend-suffix

  ;; GNU 写法 (gnu-parser.rkt 与 grammar/util/normalize.rkt 共用)
  condition-aliases
  gnu-branch-mnemonic
  sve-single-list-mnemonic?
  sysreg-aliases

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

;; 带帧注记的源位置 (srcloc 的子结构: 当源位置用的地方照常), 放在 sp、x29 这个寄存器操作数的
;; loc 字段里 (docs/frame-ir-design.md 4.3a)。anchor 与 depth:
;;   'sp 深度、'dyn 偏移、'fp 深度   栈帧分析加的 (pipeline/util/regalloc/frame-lift.rkt)
;;   'local 槽                      局部槽引用 local、local.名字 (4.7), 寄存器是 x29:
;;                                  解析时槽是名字 (符号; 匿名区为 #f), 排槽之后是槽在局部区里的
;;                                  字节偏移 (semantic/util/frame-locals.rkt), 栈帧分析之后是
;;                                  (偏移 . 帧指针在保存区底之下的字节数), 保存区大小确定之后
;;                                  换成普通的 x29 偏移 (pipeline/util/regalloc/frame-lower.rkt)
(struct frame-note srcloc (anchor depth) #:transparent)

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

;; 全部寄存器种类 (reg-kind/c 与 gpr-kind? 从这里取)
(define register-kinds '(x w z v p pn b h s d q))
(define reg-kind/c (apply or/c register-kinds))

;; 寄存器种类 -> 所属的寄存器堆: 'gpr (x w)、'fpr (v q d s h b z; z 的低 128 位即 v)、
;; 'predicate (p pn)。各处 (分配、调度、重写、保存、校验) 都从这里取; 种类之外的值报错
;; (评审 1 D 组: 原先十几处各写一份并以 else 兜底, pn 落进 GPR, .save pn8 生成 str x8)
;; 种类是否为通用寄存器 (register-kind-file 为 'gpr: x、w)。判 GPR 种类都用它 (评审 3 S-7(b):
;; 原先 (memq k '(x w)) 写在 8 处, semantic/util/managed-reg-kinds.rkt 另有一份)
(define (gpr-kind? k)
  (and (memq k register-kinds) (eq? (register-kind-file k) 'gpr)))

(define (register-kind-file kind)
  (case kind
    [(x w) 'gpr]
    [(v q d s h b z) 'fpr]
    [(p pn) 'predicate]
    [else (raise-argument-error 'register-kind-file "(or/c 'x 'w 'v 'q 'd 's 'h 'b 'z 'p 'pn)" kind)]))

;; 寄存器种类 -> 字节数; z、p、pn 随向量长度变, 返回 #f (评审 2 S-7: 原先调度、Mach-O 重定位、
;; 调试信息各写一份, 后者以 else 8 兜底)
(define (register-kind-bytes kind)
  (case kind
    [(b) 1]
    [(h) 2]
    [(w s) 4]
    [(x d) 8]
    [(q v) 16]
    [(z p pn) #f]
    [else (raise-argument-error 'register-kind-bytes "(or/c 'x 'w 'v 'q 'd 's 'h 'b 'z 'p 'pn)" kind)]))

;; 寄存器堆的寄存器个数: x0-x30 (31 是 sp/zr, 不算)、v0-v31、p0-p15 (原先分配、干涉、
;; 编号约束、ABI 各写一份)
(define (register-file-count file)
  (case file
    [(gpr) 31]
    [(fpr) 32]
    [(predicate) 16]
    [else (raise-argument-error 'register-file-count "(or/c 'gpr 'fpr 'predicate)" file)]))

;; 寄存器堆 -> 按整个寄存器引用它时用的种类 (x、v、p)
(define (register-file-kind file)
  (case file
    [(gpr) 'x]
    [(fpr) 'v]
    [(predicate) 'p]
    [else (raise-argument-error 'register-file-kind "(or/c 'gpr 'fpr 'predicate)" file)]))

;; 寄存器堆 -> 诊断里寄存器名的前缀 ("x" "v" "p")
(define (register-file-prefix file)
  (symbol->string (register-file-kind file)))
(define shift-kind/c (or/c 'lsl 'lsr 'asr 'ror 'msl))
(define extend-kind/c (or/c 'uxtb 'uxth 'uxtw 'uxtx 'sxtb 'sxth 'sxtw 'sxtx))
(define cond-code/c (or/c 'eq 'ne 'cs 'hs 'cc 'lo 'mi 'pl
                          'vs 'vc 'hi 'ls 'ge 'lt 'gt 'le 'al 'nv))
(define index-mode/c (or/c 'offset 'pre 'post))

;; GNU 写法里两个汇编器都收、编码相同的另一种写法 (评审 2 V-20; 2026-11-11 用 clang 21、GNU as
;; 2.42/2.47 实测), 解析器换成规范写法, 校验文本 (normalize.rkt) 同样换:
;;   SVE 的条件别名: 作操作数 (csel x0, x1, x2, none) 与 b./bc. 后缀 (b.none); 不写点的 bnone 两者都拒
(define condition-aliases
  '((none . eq) (any . ne) (nlast . cs) (last . cc) (first . mi) (nfrst . pl)
    (pmore . hi) (plast . ls) (tcont . ge) (tstop . lt)))

;;   条件分支不写点 (beq L): 换成 b.eq; bal、bnv GNU as 不收, 不换。b./bc. 后缀的 SVE 别名换成
;;   条件码。m 为小写助记符文本, 返回换过的文本
(define (gnu-branch-mnemonic m)
  (cond
    [(regexp-match #px"^b(eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)$" m)
     => (lambda (x) (string-append "b." (cadr x)))]
    [(regexp-match #px"^(b|bc)\\.([a-z]+)$" m)
     => (lambda (x)
          (define a (assq (string->symbol (caddr x)) condition-aliases))
          (if a (format "~a.~a" (cadr x) (cdr a)) m))]
    [else m]))

;;   系统寄存器的旧名 (MRS 只有新名): TRCEXTINSELR 即 TRCEXTINSELR0 (评审 2 V-23)
(define sysreg-aliases '((trcextinselr . trcextinselr0)))

;;   SVE 连续/聚合存取的单个 Z 寄存器不写花括号 (ld1b z0.b, p0/z, [x0]; MRS 只写 {<Zt>.B}): 写成
;;   一个寄存器的列表。只对这些助记符 (ld2d z0.d, ... 两者都拒); LD1Q/ST1Q 不写花括号 clang 21 拒
(define (sve-single-list-mnemonic? m)
  (and (regexp-match? #px"^(ld|st)(1|nt1|ff1|nf1)[a-z]*$" m)
       (not (member m '("ld1q" "st1q")))))
(define pred-mode/c (or/c #f 'm 'z))
;; 重定位种类: Mach-O 有对应写法的 4 种用 Apple 的名字; 只有 ELF 有的用 GNU 修饰名
;; (clang 21 与 GNU as 2.42 都收的, 评审 1 之后补; 各自可用的指令位置见
;; grammar/util/check.rkt relocation-positions)
(define elf-only-relocations
  '(pg_hi21_nc
    abs_g0 abs_g0_nc abs_g0_s abs_g1 abs_g1_nc abs_g1_s abs_g2 abs_g2_nc abs_g2_s abs_g3
    prel_g0 prel_g0_nc prel_g1 prel_g1_nc prel_g2 prel_g2_nc prel_g3
    tprel_g2 tprel_g1 tprel_g1_nc tprel_g0 tprel_g0_nc tprel_hi12 tprel_lo12 tprel_lo12_nc
    dtprel_g2 dtprel_g1 dtprel_g1_nc dtprel_g0 dtprel_g0_nc dtprel_hi12 dtprel_lo12 dtprel_lo12_nc
    gottprel gottprel_lo12 gottprel_g1 gottprel_g0_nc tlsdesc tlsdesc_lo12 gotpage_lo15))

(define reloc-kind/c
  (apply or/c #f 'PAGE 'PAGEOFF 'GOTPAGE 'GOTPAGEOFF elf-only-relocations))

;; GNU 修饰名 (:lo12: 里的 lo12, 不分大小写) -> 重定位种类; 不认识的 #f。
;; :lo12_nc:、:got_lo12_nc:、:page:、:gotpage:、:gotpageoff: 两个汇编器都不认识 (评审 2 V-14,
;; 原先当别名收下并改写成 :lo12: 一类)
(define (gnu-relocation-kind modifier)
  (define m (string->symbol (string-downcase modifier)))
  (case m
    [(pg_hi21) 'PAGE]
    [(lo12) 'PAGEOFF]
    [(got) 'GOTPAGE]
    [(got_lo12) 'GOTPAGEOFF]
    [else (and (memq m elf-only-relocations) m)]))

;; GNU 写法的前缀: :lo12:、:got: ...; PAGE 不写 (GNU as 由 ADRP 推出页重定位, LLVM 不收
;; ADRP 的 :pg_hi21:)。输出 (codegen/util/emit.rkt) 与 MRS 校验文本 (grammar/util/print.rkt)
;; 都从这里取
(define (gnu-relocation-prefix reloc)
  (case reloc
    [(#f PAGE) ""]
    [(PAGEOFF) ":lo12:"]
    [(GOTPAGE) ":got:"]
    [(GOTPAGEOFF) ":got_lo12:"]
    [else (if (memq reloc elf-only-relocations)
              (format ":~a:" reloc)
              (raise-argument-error 'gnu-relocation-prefix "reloc-kind/c" reloc))]))

;; Apple (Mach-O) 写法的后缀; 只有 ELF 有的重定位 #f
(define (apple-relocation-suffix reloc)
  (case reloc
    [(#f) ""]
    [(PAGE) "@PAGE"]
    [(PAGEOFF) "@PAGEOFF"]
    [(GOTPAGE) "@GOTPAGE"]
    [(GOTPAGEOFF) "@GOTPAGEOFF"]
    [else (and (memq reloc elf-only-relocations) #f)]))

;; 加数: +8、-8, 0 不写
;; 寄存器组里选一个 (S 表达式 z0*4@2: 组 z0-z3 的第 2 个, 即 z2): 物理寄存器换成那一个,
;; 去掉组宽与下标; 其余原样。输出 (codegen emit.rkt)、GNU 写出 (gnu-writer.rkt) 共用 (评审 2
;; F-21: 原先输出忽略下标写成 z0, 而校验 (grammar print.rkt) 按 z2 查)
(define (ast-reg-group-member r)
  (if (and (ast-reg-group-size r) (ast-reg-index r) (exact-integer? (ast-reg-id r)))
      (struct-copy ast-reg r [id (+ (ast-reg-id r) (ast-reg-index r))] [group-size #f] [index #f])
      r))

(define (addend-suffix n)
  (cond [(> n 0) (format "+~a" n)]
        [(< n 0) (format "-~a" (- n))]
        [else ""]))
(define directive-kind/c
  (or/c 'function 'end-function 'label 'section 'align 'global 'extern
        'ascii 'asciz 'byte 'byte2 'byte4 'byte8 'byte16 'byte32
        'save! 'load! 'weak-mov 'inline 'call 'context
        'frame 'alloca 'local))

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

;; 标签/符号 (可带 relocation 修饰符与加数)
;; reloc: reloc-kind/c
;;   Apple 语法: sym@PAGE / sym@PAGEOFF / sym@GOTPAGE / sym@GOTPAGEOFF
;;   GNU 语法:   :pg_hi21:sym / :lo12:sym / :got:sym / :got_lo12:sym, 以及只有 ELF 有的
;;               :abs_g0:sym、:tprel_lo12:sym ... (elf-only-relocations)
;; addend: 整数, sym+8 的 8 (由链接器加; 0 为没有)。指向本函数标号的 label+N 与 .+N
;;   在前端改写成合成标号 (parser/util/local-refs.rkt), 不带加数到后面
(struct ast-label (name reloc addend loc) #:transparent)

;; LDR 的字面量池写法 ldr x0, =<值> (评审 2 V-20): 汇编器把值放进字面量池。value: 精确整数,
;; 或 ast-label (符号、数字局部标号、. , 可带加数; 不带重定位修饰)。输出 =<值>; 标号照常改名、加
;; Apple 前缀 (grammar/util/literal-pool.rkt 为校验)
(struct ast-pool (value loc) #:transparent)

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
    [(ast-label _ _ _ loc) loc]
    [(ast-pool _ loc) loc]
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

;; 局部槽引用 (frame-note 'local): 寄存器是 x29
(define (local-ref? r)
  (and (ast-reg? r)
       (let ([l (ast-reg-loc r)]) (and (frame-note? l) (eq? (frame-note-anchor l) 'local)))))

;; slot: 名字 (符号) | #f (匿名区) | 偏移
(define (make-local-ref slot loc)
  (define l (if (srcloc? loc) loc no-srcloc))
  (ast-reg 'x 29 #f #f #f #f
           (frame-note (srcloc-source l) (srcloc-line l) (srcloc-column l) (srcloc-position l) (srcloc-span l)
                       'local slot)))

;; 排槽之后: 槽在局部区里的字节偏移。栈帧分析之后注记是 (偏移 . 帧指针在保存区底之下的字节数)
(define (local-ref-offset r)
  (define slot (frame-note-depth (ast-reg-loc r)))
  (if (pair? slot) (car slot) slot))

(define (local-ref->string r)
  (define slot (local-ref-offset r))
  (cond [(symbol? slot) (format "local.~a" slot)]
        [(not slot) "local"]
        [else (format "local+~a" slot)]))

(define (ast-reg->string r)
  (match-define (ast-reg kind id group-size index element pred-mode _) r)
  (define base
    (match id
      ['sp (if (eq? kind 'x) "sp" "wsp")]
      ['zr (if (eq? kind 'x) "xzr" "wzr")]
      [_ #:when (local-ref? r) (local-ref->string r)]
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
    [(ast-label name reloc addend _)
     (string-append (if reloc (format "~a@~a" name reloc) (format "~a" name))
                    (addend-suffix addend))]
    [(ast-name name _) (format "~a" name)]
    [(ast-pool v _) (format "=~a" (if (ast-label? v) (ast->string v) v))]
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
       [('align #f (list n _ ...)) (format "(: align ~a)" n)]
       [('global n _) (format "(: global ~a)" n)]
       [(_ n args)
        (if n
            (format "(: ~a ~a~a)" kind n
                    (if (null? args) "" (format " ~a" (string-join (map ~a args) " "))))
            (format "(: ~a~a)" kind
                    (if (null? args) "" (format " ~a" (string-join (map ~a args) " ")))))])]))

;; 操作数里出现的寄存器 (ast-reg): 本身、寄存器列表的成员、内存操作数的基址与变址、form
;; 里的寄存器 (form 里只有物理寄存器, 见 ast-form)。评审 2 S-7: 原先值宽、可伸缩溢出、物理
;; 寄存器收集、虚拟寄存器组检查各写一份, 后者不看 form
(define (operand-registers op)
  (cond
    [(ast-reg? op) (list op)]
    [(ast-reglist? op) (filter ast-reg? (ast-reglist-regs op))]
    [(ast-mem? op) (filter ast-reg? (list (ast-mem-base op) (ast-mem-offset op)))]
    [(ast-form? op) (filter ast-reg? (ast-form-pieces op))]
    [else '()]))

;; rktasm 合成的名字: __asmp_ 开头 (local-refs 的 __asmp_at<k>、__asmp_n<n>_<k> 标号, 内联的并行复制
;; 与字面量池占位等内部的名字)。用户不能写 (gnu-parser.rkt check-reserved-name), 写不回源码
;; (gnu-writer.rkt)。前缀只在这里写 (评审 3 S-7(d): 原先 "__asmp_" 字面量 6 处, 干涉另有正则)
(define synthetic-prefix "__asmp_")
(define (synthetic-name? x)
  (and (symbol? x) (string-prefix? (symbol->string x) synthetic-prefix)))
;; (synthetic-name "at~a" 3) -> '__asmp_at3
(define (synthetic-name fmt . args)
  (string->symbol (string-append synthetic-prefix (apply format fmt args))))

;; 分配器从用户的虚拟寄存器派生的副本: <名字>$<标记><序号> (virtual-saves 的 $sv、frame-split 的
;; $td/$fs、remat-split 的 $rs)。用户的名字不含 $。调试信息与分配映射不列它们 (评审 3 S-7(d):
;; 原先不算内部寄存器, -g 输出名为 x.t$sv 的 DWARF 变量)
(define (derived-reg-name base tag [n ""])
  (string->symbol (format "~a$~a~a" base tag n)))
(define (derived-reg-name? x)
  (and (symbol? x) (regexp-match? #px"[$](sv|td|fs|rs)[0-9]*$" (symbol->string x))))

;; 立即数是浮点常数 (MRS 的 Real) 的助记符: FMOV、FDUP、FCPY (2026-11-11 由 assembly-grammar
;; 求得, test/gnu-frontend-test.rkt 核对)。两个汇编器在这里按十进制读数 (#010 是 10.0), 不收
;; 0b 与常量表达式, GNU as 不收十六进制 (clang 把 #0x1 当 8 位编码读成 2.125)。整数立即数
;; 的 0 开头是八进制 (integer-literal.rkt), 这里不是 (评审 3 V-1、V-4)
(define (fp-constant-mnemonic? m)
  (and (memq m '(fmov fdup fcpy)) #t))
