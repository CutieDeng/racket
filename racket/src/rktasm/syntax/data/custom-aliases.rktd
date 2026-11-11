;; ============================================================
;; custom-aliases.rktd - 自定义别名定义
;; ============================================================
;;
;; MRS 的别名 (cmp/tst/mov 寄存器/cset/ror 立即数/sxtb ...) 由
;; gen-instruction-spec.rkt 直接生成为条目 (编码名 "<父编码>=<别名>"), 不在此列。
;; 这里只有两类:
;;   1. MRS 之外、clang 与 GNU as 都接受的写法 (bic 立即数, uxtb/uxth/uxtw Xd, Wn)
;;   2. 操作数到编码字段的取值有变换、MRS encoded_in 不记变换的别名
;;      (位域别名、mov 立即数、SVE bic/orn/eon 立即数)
;;
;; 格式: (mnemonic (class signature) target-mnemonic transform)
;;   - class: 操作数类别 (c2, c3, c4, ...)
;;   - signature: 操作数类型签名
;;   - target-mnemonic: 目标指令助记符
;;   - transform: 转换规则
;;
;; 转换规则元素:
;;   - 数字 N: 使用别名的第 N 个操作数 (从 0 开始)
;;   - (const X): 立即数常量 X
;;   - (bitnot N): 第 N 个立即数操作数按 int64 视图取反
;;   - (wreg N): 第 N 个 X 寄存器操作数按 W 寄存器使用
;; 整条转换写作 (bitfield) 表示位域别名, immr/imms 与范围检查由
;; syntax/util/bitfield-alias.rkt 计算; (movimm) 表示 mov 立即数, 可编码性由
;; syntax/util/mov-alias.rkt 判定
;;

;; ------------------------------------------------------------
;; BIC 立即数: (bic Xd Xn #imm) -> (and Xd Xn #~imm)
;; ------------------------------------------------------------
;; 汇编器伪指令, MRS 中只有寄存器形式。clang 与 GNU as 都接受 bic;
;; orn/eon/bics 立即数只有 clang 接受, 不收 (validator 给出改写建议)
(bic (c3 (gpr-64 gpr-64 immediate)) and (0 1 (bitnot 2)))
(bic (c3 (gpr-32 gpr-32 immediate)) and (0 1 (bitnot 2)))

;; SVE: (bic Zdn.T Zdn.T #imm) -> (and Zdn.T Zdn.T #~imm), orn→orr, eon→eor
;; (MRS 别名, encoded_in 不记按位取反)
(bic (c3 (sve-z sve-z immediate)) and (0 1 (bitnot 2)))
(orn (c3 (sve-z sve-z immediate)) orr (0 1 (bitnot 2)))
(eon (c3 (sve-z sve-z immediate)) eor (0 1 (bitnot 2)))

;; ------------------------------------------------------------
;; MOV 立即数: (mov Xd #imm) / (mov Zd.T #imm)
;; ------------------------------------------------------------
;; 汇编器在 MOVZ/MOVN/ORR (SVE: DUP/DUPM) 间选编码; mov-alias.rkt 按 clang 与
;; GNU as 都接受的集合判定, 通过后以 (movz Xd #0) / (dup Zd #0) 做寄存器检查
(mov (c2 (gpr-64 immediate)) movz (movimm))
(mov (c2 (gpr-32 immediate)) movz (movimm))
(mov (c2 (sve-z immediate)) dup (movimm))

;; ------------------------------------------------------------
;; 位域别名: lsl/lsr/asr #sh, ubfx/sbfx/bfxil, ubfiz/sbfiz/bfi, bfc
;; ------------------------------------------------------------
;; UBFM/SBFM/BFM 的别名, immr/imms 由 bitfield-alias.rkt 从移位量/lsb/width 算出
(lsl (c3 (gpr-64 gpr-64 immediate)) ubfm (bitfield))
(lsl (c3 (gpr-32 gpr-32 immediate)) ubfm (bitfield))
(lsr (c3 (gpr-64 gpr-64 immediate)) ubfm (bitfield))
(lsr (c3 (gpr-32 gpr-32 immediate)) ubfm (bitfield))
(asr (c3 (gpr-64 gpr-64 immediate)) sbfm (bitfield))
(asr (c3 (gpr-32 gpr-32 immediate)) sbfm (bitfield))
(ubfx (c4 (gpr-64 gpr-64 immediate immediate)) ubfm (bitfield))
(ubfx (c4 (gpr-32 gpr-32 immediate immediate)) ubfm (bitfield))
(sbfx (c4 (gpr-64 gpr-64 immediate immediate)) sbfm (bitfield))
(sbfx (c4 (gpr-32 gpr-32 immediate immediate)) sbfm (bitfield))
(bfxil (c4 (gpr-64 gpr-64 immediate immediate)) bfm (bitfield))
(bfxil (c4 (gpr-32 gpr-32 immediate immediate)) bfm (bitfield))
(ubfiz (c4 (gpr-64 gpr-64 immediate immediate)) ubfm (bitfield))
(ubfiz (c4 (gpr-32 gpr-32 immediate immediate)) ubfm (bitfield))
(sbfiz (c4 (gpr-64 gpr-64 immediate immediate)) sbfm (bitfield))
(sbfiz (c4 (gpr-32 gpr-32 immediate immediate)) sbfm (bitfield))
(bfi (c4 (gpr-64 gpr-64 immediate immediate)) bfm (bitfield))
(bfi (c4 (gpr-32 gpr-32 immediate immediate)) bfm (bitfield))
(bfc (c3 (gpr-64 immediate immediate)) bfm (bitfield))
(bfc (c3 (gpr-32 immediate immediate)) bfm (bitfield))

;; ------------------------------------------------------------
;; 零扩展到 X: (uxtb Xd Wn) -> (ubfm Wd Wn #0 #7)
;; ------------------------------------------------------------
;; MRS 只有 W 形式; clang 与 GNU as 都接受 X 目标并编码为 W 形式
(uxtb (c2 (gpr-64 gpr-32)) ubfm ((wreg 0) 1 (const 0) (const 7)))
(uxth (c2 (gpr-64 gpr-32)) ubfm ((wreg 0) 1 (const 0) (const 15)))
(uxtw (c2 (gpr-64 gpr-32)) ubfm ((wreg 0) 1 (const 0) (const 31)))
