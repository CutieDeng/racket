#lang racket

(provide
  register-kind-field-name

  ;; 约束类型
  (struct-out reg-range)
  (struct-out imm-range)
  (struct-out imm-values)
  (struct-out bitmask-imm)
  (struct-out shift-imm)
  (struct-out tied-operands)
  (struct-out byte-mask-imm)
  (struct-out addsub-imm)
  (struct-out gpr-width-relation)
  (struct-out vector-index-relation)
  (struct-out choice-relation)
  (struct-out implied-extend-relation)
  (struct-out operand-forms-relation)
  (struct-out memory-relation)
  (struct-out arrangement)
  (struct-out element-size)
  (struct-out pred-mode-constraint)

  ;; 约束验证
  validate-constraint
  check-reg-range
  check-imm-range
  check-imm-values
  check-bitmask-imm
  check-byte-mask-imm
  check-addsub-imm
  imm->int64
  logical-imm-bits
  logical-imm-encodable?
  gpr-mov-imm?
  sve-mov-imm?
  sve-dup-imm?
  sve-arith-imm?

  ;; 约束提取
  width-to-reg-range
  extract-reg-constraint-from-width)

;; ============================================================
;; 约束定义 (Layer 3)
;; ============================================================
;;
;; 细粒度约束验证:
;;   reg-range      ; 寄存器编号范围 min-max
;;   imm-range      ; 立即数范围 min-max
;;   imm-values     ; 特定立即数值列表
;;   bitmask-imm    ; 逻辑 (位掩码) 立即数, 32/64 位
;;   shift-imm      ; 立即数移位量, 范围取决于元素大小 (validator 代入)
;;   arrangement    ; 向量排列 8B/16B/4H/...
;;   element-size   ; 元素大小 B/H/S/D
;;   pred-mode      ; 谓词模式 /Z /M

;; 寄存器编号范围约束
;; min: 最小寄存器编号
;; max: 最大寄存器编号
(struct reg-range (min max) #:transparent)

;; 立即数范围约束
;; min: 最小值 (包含)
;; max: 最大值 (包含)
;; step: 步长 (默认 1)
(struct imm-range (min max step) #:transparent)

;; 特定立即数值约束
;; values: 允许的值列表
(struct imm-values (values) #:transparent)

;; 逻辑立即数约束 (AND/ORR/EOR/ANDS 的 N:immr:imms, SVE 的 imm13)
;; width: 32 或 64; 'elem 表示取 Z 寄存器的元素大小 (8/16/32/64),
;;        由 validator 按操作数代入
;; 值是整个位掩码, 不是 immr/imms 字段本身
(struct bitmask-imm (width) #:transparent)

;; 立即数移位量 (SIMD immh:immb, SVE tsz:imm3 等): dir 为 'left ([0, esize-1])
;; 或 'right ([1, esize]); esize 由 validator 取操作数中最小的元素大小后改写为
;; imm-range, 未改写 (元素大小未知) 时不通过
(struct shift-imm (dir) #:transparent)

;; 64 位字节掩码立即数 (MOVI Dd / Vd.2D, #imm): 每个字节 0x00 或 0xff
(struct byte-mask-imm () #:transparent)

;; ADD/SUB (立即数) 的 imm12: 汇编器对负数改用相反的运算, 所以按绝对值判断。
;; shifted? 为 #f (没写 LSL) 时 imm12<<12 也可 (汇编器改写为 LSL #12)
(struct addsub-imm (shifted?) #:transparent)

;; ------------------------------------------------------------
;; 操作数间关系 (spec 条目操作数表的 relations; 位置 1 起)
;; ------------------------------------------------------------

;; 绑定操作数 (破坏性操作): groups 为 (字段名 位置 ...) 的列表, 同组位置
;; 是同一汇编符号且编码在同一个寄存器字段, 必须写同一寄存器
(struct tied-operands (groups) #:transparent)

;; W/X 二选一的通用寄存器 (位置 r-pos) 与另一操作数共用编码字段:
;;   'element  X 当且仅当 other-pos 的元素为 64 位 (SVE size, AdvSIMD imm5)
;;   'same     与 other-pos 的通用寄存器同宽 (while*/cterm 的 sf/sz)
;;   'bit      W 时 other-pos 的位号须 < 32 (TBZ/TBNZ 的 b5)
;;   'extend   X 当且仅当 other-pos 的扩展为 uxtx/sxtx/lsl (option)
(struct gpr-width-relation (kind r-pos other-pos) #:transparent)

;; 下标 (imm-pos) 须小于向量 (vec-pos) 的字节数 (EXT Vd.8B/16B 的 Q:imm4)
(struct vector-index-relation (imm-pos vec-pos) #:transparent)

;; 选项操作数: entries 为 (位置 来源 ((字面量 (字段 . 位串) ...) ...)) 的列表。
;; 类型层不区分选项规则的各候选 (排列 8B/16B、移位 LSL/ROR、数值 #8/#16 同类型),
;; 这里检查位置上的写法是候选之一; 候选带编码字段位串时, 各操作数在共用字段上
;; 的位串须一致 (位串中 x 为任意)。来源:
;;   element  寄存器的排列/元素后缀 (V/Z/P, 寄存器列表取第一个)
;;   keyword  移位/扩展关键字, 或标识符 (SY, PLDL1KEEP, C)
;;   number   立即数, 或移位/扩展的量
;; 变体本身固定的位串 (助记符后缀 "2" 的 Q) 在生成时已用来筛掉候选。
(struct choice-relation (entries) #:transparent)

;; 操作数的写法, 类型层不区分的部分: entries 为 (位置 . 写法) 的列表
;;   sp     寄存器 31 是 SP: 不能写 XZR/WZR (<Xd|SP>)
;;   zr     寄存器 31 是 ZR: 不能写 SP/WSP
;;   imm    立即数: 不能是不带重定位的符号 (标号只出现在 <label> 处)
;;   lane   带元素下标的向量寄存器 (Vn.S[1], rktasm 写作 v1.s@1)
;;   whole  不带元素下标的向量寄存器
;;   b h s d q  SIMD&FP 标量寄存器的宽度
;;   (reglist n)  寄存器列表有 n 个寄存器
(struct operand-forms-relation (entries) #:transparent)

;; 位置 pos 的内存操作数: base 与 forms 见 memory-spec.rkt (基址种类与偏移写法表)
(struct memory-relation (pos base forms) #:transparent)

;; 扩展寄存器形式省略 {, <extend> {#<amount>}}: ARM ARM 只在 Rd/Rn 为 SP (WSP)
;; 时允许 (取 LSL, 即 UXTX/UXTW); sp-positions 至少一个是 SP, r-pos (64 位形式
;; 的 <R>) 须为 X。MRS 的 extend_default 不带这个条件
(struct implied-extend-relation (sp-positions r-pos) #:transparent)

;; 向量排列约束
;; arrangements: 允许的排列列表 (如 '(8B 16B 4H 8H 2S 4S 2D))
(struct arrangement (arrangements) #:transparent)

;; 元素大小约束
;; sizes: 允许的元素大小列表 (如 '(B H S D))
(struct element-size (sizes) #:transparent)

;; 谓词模式约束
;; modes: 允许的模式列表 (如 '(z m) 或 '(z))
(struct pred-mode-constraint (modes) #:transparent)

;; 寄存器操作数在约束表里查的字段名, 按种类粗分: GPR "Rn"、定长 FPR "Vn"、z "Zn"、p "Pn";
;; pn 不查 (#f)。校验 (validator.rkt) 与诊断 (diagnose.rkt) 共用; 原先各写一份, 校验的以
;; else "Rn" 兜底, 把 b/h/s/d/q 与 pn 按 GPR 查 (评审 2 S-7)。约束表里的 Rn、Vn 都是 0-31,
;; 改用这一份不改校验结果
(define (register-kind-field-name kind)
  (case kind
    [(x w) "Rn"]
    [(b h s d q v) "Vn"]
    [(z) "Zn"]
    [(p) "Pn"]
    [(pn) #f]
    [else (raise-argument-error 'register-kind-field-name "(or/c 'x 'w 'v 'q 'd 's 'h 'b 'z 'p 'pn)" kind)]))

;; ============================================================
;; 约束验证
;; ============================================================

;; 通用约束验证
(define (validate-constraint constraint value)
  (match constraint
    [(reg-range min max)
     (check-reg-range value min max)]
    [(imm-range min max step)
     (check-imm-range value min max step)]
    [(imm-values vals)
     (check-imm-values value vals)]
    [(bitmask-imm width)
     (and (exact-integer? width) (check-bitmask-imm value width))]
    [(shift-imm _) #f]
    [(byte-mask-imm) (check-byte-mask-imm value)]
    [(addsub-imm shifted?) (check-addsub-imm value shifted?)]
    [(arrangement arrs)
     (check-arrangement value arrs)]
    [(element-size sizes)
     (check-element-size value sizes)]
    [(pred-mode-constraint modes)
     (check-pred-mode value modes)]
    [_ #t]))  ; 未知约束类型，默认通过

;; ADD/SUB 立即数 (文字取 int64 视图: cmp w0, #0xffffffffffffffff 即 #-1, 两个汇编器都收;
;; 评审 3 V-9)
(define (check-addsub-imm value shifted?)
  (define s (imm->int64 value))
  (and s
       (let ([v (abs s)])
         (or (<= v 4095)
             (and (not shifted?)
                  (zero? (bitwise-and v 4095))
                  (<= (arithmetic-shift v -12) 4095))))))

;; 检查寄存器编号范围
(define (check-reg-range reg-id min-id max-id)
  (and (number? reg-id)
       (>= reg-id min-id)
       (<= reg-id max-id)))

;; 检查立即数范围
(define (check-imm-range value min-val max-val [step 1])
  (and (number? value)
       (>= value min-val)
       (<= value max-val)
       (or (= step 1)
           (zero? (remainder (- value min-val) step)))))

;; 检查特定立即数值
(define (check-imm-values value allowed-values)
  (member value allowed-values))

;; 检查逻辑立即数
(define (check-bitmask-imm value width)
  (define bits (logical-imm-bits value width))
  (and bits (logical-imm-encodable? bits width)))

;; 检查 64 位字节掩码: 文字取 int64 视图后每个字节为 0x00 或 0xff
(define (check-byte-mask-imm value)
  (define s (imm->int64 value))
  (and s
       (let ([u (modulo s (expt 2 64))])
         (for/and ([i (in-range 8)])
           (memv (bitwise-and (arithmetic-shift u (* -8 i)) #xff) '(0 255))))
       #t))

;; 立即数文字的 int64 视图, 同 clang: 绝对值须 < 2^64, 按模 2^64 取值
;; (#-16 与 #0xfffffffffffffff0 同值); 超出返回 #f
(define (imm->int64 value)
  (and (exact-integer? value)
       (< (abs value) (expt 2 64))
       (let ([u (modulo value (expt 2 64))])
         (if (>= u (expt 2 63)) (- u (expt 2 64)) u))))

;; 立即数文字 -> width 位位模式, 规则同 LLVM AArch64AsmParser isLogicalImm:
;; 文字先取 int64 视图; 不足 64 位时高位须全 0 或全 1 (允许 #-16 这类写法)
(define (logical-imm-bits value width)
  (define s (imm->int64 value))
  (and s
       (or (= width 64)
           (memv (arithmetic-shift s (- width)) '(0 -1)))
       (bitwise-and s (sub1 (arithmetic-shift 1 width)))))

;; bits 能否编码为 width 位逻辑立即数 (DecodeBitMasks 的逆):
;; 不能全 0 或全 1; 按最小重复周期 e (2/4/.../width) 取元素,
;; 元素须是 e 位环上的一段连续 1 (环上恰有 2 个 0/1 跳变)
(define (logical-imm-encodable? bits width)
  (define all-ones (sub1 (arithmetic-shift 1 width)))
  (and (exact-integer? bits)
       (< 0 bits all-ones)
       (let* ([e (let loop ([e 2])
                   (if (or (= e width) (periodic? bits e width))
                       e
                       (loop (* e 2))))]
              [elem (bitwise-and bits (sub1 (arithmetic-shift 1 e)))]
              [rotated (bitwise-ior (arithmetic-shift elem -1)
                                    (arithmetic-shift (bitwise-and elem 1) (sub1 e)))]
              [changes (bitwise-xor elem rotated)])
         (= 2 (for/sum ([i (in-range e)])
                (if (bitwise-bit-set? changes i) 1 0))))))

;; mov Xd/Wd, #imm: MOVZ/MOVN (只有一个非零 16 位段, 或取反后如此) 或 ORR 位掩码。
;; 文字规则同逻辑立即数 (int64 视图; 32 位时高 32 位全 0 或全 1), 即 clang 与
;; GNU as 都接受的集合 (clang 对 W 形式还接受高位任意的文字, GNU as 拒绝)
(define (gpr-mov-imm? value width)
  (define u (logical-imm-bits value width))
  (and u
       (let ([mask (sub1 (arithmetic-shift 1 width))])
         (or (single-halfword? u width)
             (single-halfword? (bitwise-xor u mask) width)
             (logical-imm-encodable? u width)))))

(define (single-halfword? u width)
  (<= (for/sum ([i (in-range (quotient width 16))])
        (if (zero? (bitwise-and (arithmetic-shift u (* -16 i)) #xffff)) 0 1))
      1))

;; mov Zd.T, #imm (esize 8/16/32/64): DUP (8 位有符号数, .h/.s/.d 可左移 8) 或
;; DUPM 位掩码。DUPM 只在 ARM ARM SVEMoveMaskPreferred 为真时收 (否则应写成
;; 更小元素的 DUP, GNU as 拒绝, clang 接受)。文字须 |v| < 2^esize (64 位按 int64
;; 视图); 这是 clang 与 GNU as 都接受的集合
(define (sve-mov-imm? value esize)
  (define s (imm->int64 value))
  (and s
       (or (= esize 64) (< (abs s) (arithmetic-shift 1 esize)))
       (let* ([u (bitwise-and s (sub1 (arithmetic-shift 1 esize)))]
              [sv (if (>= u (arithmetic-shift 1 (sub1 esize))) (- u (arithmetic-shift 1 esize)) u)])
         (or (<= -128 sv 127)
             (and (> esize 8) (zero? (modulo sv 256)) (<= -128 (quotient sv 256) 127))
             (and (logical-imm-encodable? u esize)
                  (sve-move-mask-preferred? (replicate-to-64 u esize)))))))

;; SVE DUP/CPY (与 MOV 的 DUP 形式) 的立即数: v 为写出的值, shift 为写出的 LSL 量 (#f 为没写),
;; 按 GNU as 与 clang 21 实测 (评审 2 V-9: 原先三处各算, 带移位时 DUP/CPY 只按字段原值查、MOV
;; 不看移位):
;;   值 = v·2^shift, |值| < 2^esize, 按 esize 位回绕成有符号后为 imm8 或 imm8<<8 (有符号);
;;   .B 不能带非零移位 (imm8<<8 回绕后为 0)
;;   —— dup z0.h, #128, lsl #8 即 -32768 收; mov z0.s, #128, lsl #8 拒; dup z0.b, #-200 收 (即 56,
;;   clang 的报错写 [-128, 255], 实收 [-255, 255]); dup z0.h, #-65536 clang 拒 (GNU as 收)
;; 文字取 int64 视图 (dup z0.b, #0xffffffffffffffff 即 #-1; 评审 3 V-9)
(define (sve-dup-imm? v0 shift esize)
  (define v (imm->int64 v0))
  (cond
    [(not v) #f]
    [(and (= esize 8) shift (not (zero? shift))) #f]
    [else
     (define value (* v (arithmetic-shift 1 (or shift 0))))
     (define m (arithmetic-shift 1 esize))
     (and (< (- m) value m)
          (let* ([u (bitwise-and value (sub1 m))]
                 [sv (if (>= u (quotient m 2)) (- u m) u)])
            (or (<= -128 sv 127)
                (and (> esize 8) (zero? (modulo sv 256)) (<= -128 (quotient sv 256) 127)))))]))

;; SVE 整数加减立即数 (ADD/SUB/SUBR/SQADD/UQADD/SQSUB/UQSUB): 无符号 imm8, 可带 LSL #8 (.B 不行);
;; 不写移位或写 LSL #0 时 256 的倍数也收 (sh = 1) (评审 2 V-7: 原先只按字段 [0, 255] 查, add z0.h,
;; z0.h, #256 误拒, add z0.b, z0.b, #1, lsl #8 误收; 评审 3 V-8: 写了 LSL #0 时原先按 [0, 255] 查,
;; uqadd z31.d, z31.d, #65280, lsl #0 误拒, 两个汇编器都收)
(define (sve-arith-imm? v shift esize)
  (cond
    [(not (exact-integer? v)) #f]
    [(= esize 8) (and (or (not shift) (zero? shift)) (<= 0 v 255))]
    [(and shift (not (zero? shift))) (<= 0 v 255)]
    [else (or (<= 0 v 255) (and (zero? (modulo v 256)) (<= 0 (quotient v 256) 255)))]))

(define (replicate-to-64 u esize)
  (for/fold ([acc 0]) ([_ (in-range (quotient 64 esize))])
    (bitwise-ior (arithmetic-shift acc esize) u)))

;; ARM ARM SVEMoveMaskPreferred (imm 为复制到 64 位的值)
(define (sve-move-mask-preferred? imm)
  (define (field hi lo) (bitwise-and (arithmetic-shift imm (- lo)) (sub1 (arithmetic-shift 1 (add1 (- hi lo))))))
  (define (zero-or-ones? hi lo)
    (define f (field hi lo))
    (or (zero? f) (= f (sub1 (arithmetic-shift 1 (add1 (- hi lo)))))))
  (define rep32 (= (field 63 32) (field 31 0)))
  (define rep16 (and rep32 (= (field 31 16) (field 15 0))))
  (if (not (zero? (field 7 0)))
      (not (or (zero-or-ones? 63 7)
               (and rep32 (zero-or-ones? 31 7))
               (and rep16 (zero-or-ones? 15 7))
               (and rep16 (= (field 15 8) (field 7 0)))))
      (not (or (zero-or-ones? 63 15)
               (and rep32 (zero-or-ones? 31 15))
               rep16))))

;; bits 是否以 e 位为周期重复
(define (periodic? bits e width)
  (define elem (bitwise-and bits (sub1 (arithmetic-shift 1 e))))
  (= bits
     (for/fold ([acc 0]) ([_ (in-range (quotient width e))])
       (bitwise-ior (arithmetic-shift acc e) elem))))

;; 检查向量排列
(define (check-arrangement arr allowed-arrangements)
  (member arr allowed-arrangements))

;; 检查元素大小
(define (check-element-size size allowed-sizes)
  (member size allowed-sizes))

;; 检查谓词模式
(define (check-pred-mode mode allowed-modes)
  (member mode allowed-modes))

;; ============================================================
;; 约束提取
;; ============================================================

;; 从位宽计算寄存器范围
;; 这是从 MRS 编码字段提取约束的主要方式
(define (width-to-reg-range width)
  (define max-val (sub1 (expt 2 width)))
  (reg-range 0 max-val))

;; 常见的寄存器约束
;; 3 bit width -> 0-7 (低位寄存器，用于某些指令)
;; 4 bit width -> 0-15
;; 5 bit width -> 0-31 (完整 GPR/SIMD 范围)
(define (extract-reg-constraint-from-width width)
  (match width
    [3 (reg-range 0 7)]
    [4 (reg-range 0 15)]
    [5 (reg-range 0 31)]
    [_ (width-to-reg-range width)]))

;; ============================================================
;; 常用约束实例
;; ============================================================

;; GPR 完整范围 (0-31)
(define gpr-full-range (reg-range 0 31))

;; 低位 GPR (0-7)
(define gpr-low-range (reg-range 0 7))

;; 低位 GPR (0-15)
(define gpr-mid-range (reg-range 0 15))

;; SIMD/FP 完整范围 (0-31)
(define simd-full-range (reg-range 0 31))

;; SVE Z 寄存器范围 (0-31)
(define sve-z-full-range (reg-range 0 31))

;; SVE P 寄存器范围 (0-15 或 0-7)
(define sve-p-full-range (reg-range 0 15))
(define sve-p-low-range (reg-range 0 7))

;; 常见向量排列
(define simd-8b-16b (arrangement '(8B 16B)))
(define simd-4h-8h (arrangement '(4H 8H)))
(define simd-2s-4s (arrangement '(2S 4S)))
(define simd-2d (arrangement '(2D)))

;; SVE 元素大小
(define sve-bhsd (element-size '(B H S D)))
(define sve-hsd (element-size '(H S D)))
(define sve-sd (element-size '(S D)))

;; 谓词模式
(define pred-zeroing (pred-mode-constraint '(z)))
(define pred-merging (pred-mode-constraint '(m)))
(define pred-either (pred-mode-constraint '(z m)))
