#lang racket

(provide
  ;; 约束类型
  (struct-out reg-range)
  (struct-out imm-range)
  (struct-out imm-values)
  (struct-out bitmask-imm)
  (struct-out shift-imm)
  (struct-out tied-operands)
  (struct-out arrangement)
  (struct-out element-size)
  (struct-out pred-mode-constraint)

  ;; 约束验证
  validate-constraint
  check-reg-range
  check-imm-range
  check-imm-values
  check-bitmask-imm
  imm->int64
  logical-imm-bits
  logical-imm-encodable?
  gpr-mov-imm?
  sve-mov-imm?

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

;; 绑定操作数 (破坏性操作): groups 为 (字段名 位置 ...) 的列表, 同组位置 (1 起)
;; 编码在同一个寄存器字段, 必须写同一寄存器。不参与按值的约束检查
(struct tied-operands (groups) #:transparent)

;; 向量排列约束
;; arrangements: 允许的排列列表 (如 '(8B 16B 4H 8H 2S 4S 2D))
(struct arrangement (arrangements) #:transparent)

;; 元素大小约束
;; sizes: 允许的元素大小列表 (如 '(B H S D))
(struct element-size (sizes) #:transparent)

;; 谓词模式约束
;; modes: 允许的模式列表 (如 '(z m) 或 '(z))
(struct pred-mode-constraint (modes) #:transparent)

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
    [(arrangement arrs)
     (check-arrangement value arrs)]
    [(element-size sizes)
     (check-element-size value sizes)]
    [(pred-mode-constraint modes)
     (check-pred-mode value modes)]
    [_ #t]))  ; 未知约束类型，默认通过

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
