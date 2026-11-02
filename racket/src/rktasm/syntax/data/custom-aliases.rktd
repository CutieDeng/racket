;; ============================================================
;; custom-aliases.rktd - 自定义别名定义
;; ============================================================
;;
;; 用于定义 MRS 中不存在但汇编器常用的简写形式
;;
;; 格式: (mnemonic (class signature) target-mnemonic transform)
;;   - class: 操作数类别 (c2, c3, c4, ...)
;;   - signature: 操作数类型签名
;;   - target-mnemonic: 目标指令助记符
;;   - transform: 转换规则
;;
;; 转换规则元素:
;;   - 数字 N: 使用别名的第 N 个操作数 (从 0 开始)
;;   - (const X): 常量值 X
;;   - (zr N): N 位零寄存器 (32 或 64)
;;   - (bitnot N): 第 N 个立即数操作数按 int64 视图取反
;;   - (invert-cond N): 第 N 个条件码操作数取反
;;   - (xreg N): 第 N 个 W 寄存器操作数按 X 寄存器使用
;;   - (wreg N): 第 N 个 X 寄存器操作数按 W 寄存器使用
;; 整条转换写作 (bitfield) 表示位域别名, immr/imms 与范围检查由
;; syntax/bitfield-alias.rkt 计算; (movimm) 表示 mov 立即数, 可编码性由
;; syntax/mov-alias.rkt 判定
;;

;; ------------------------------------------------------------
;; ROR 立即数: (ror Wd Wn #imm) -> (extr Wd Wn Wn #imm)
;; ------------------------------------------------------------
;; ROR 立即数形式是 EXTR 的别名，Rm = Rn
(ror (c3 (gpr-32 gpr-32 immediate)) extr (0 1 1 2))
(ror (c3 (gpr-64 gpr-64 immediate)) extr (0 1 1 2))

;; ------------------------------------------------------------
;; ADD 简写: (add Xd Xn Xm) -> (add Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
;; ARM64 的 ADD 指令寄存器形式需要移位操作数，但汇编器通常
;; 允许省略，默认为 LSL #0
(add (c3 (gpr-64 gpr-64 gpr-64)) add (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; SUB 简写: (sub Xd Xn Xm) -> (sub Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(sub (c3 (gpr-64 gpr-64 gpr-64)) sub (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; ADDS 简写: (adds Xd Xn Xm) -> (adds Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(adds (c3 (gpr-64 gpr-64 gpr-64)) adds (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; SUBS 简写: (subs Xd Xn Xm) -> (subs Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(subs (c3 (gpr-64 gpr-64 gpr-64)) subs (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; AND 简写: (and Xd Xn Xm) -> (and Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(and (c3 (gpr-64 gpr-64 gpr-64)) and (0 1 2 (const lsl) (const 0)))
(and (c3 (gpr-32 gpr-32 gpr-32)) and (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; ORR 简写: (orr Xd Xn Xm) -> (orr Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(orr (c3 (gpr-64 gpr-64 gpr-64)) orr (0 1 2 (const lsl) (const 0)))
(orr (c3 (gpr-32 gpr-32 gpr-32)) orr (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; EOR 简写: (eor Xd Xn Xm) -> (eor Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(eor (c3 (gpr-64 gpr-64 gpr-64)) eor (0 1 2 (const lsl) (const 0)))
(eor (c3 (gpr-32 gpr-32 gpr-32)) eor (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; BIC 简写: (bic Xd Xn Xm) -> (bic Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(bic (c3 (gpr-64 gpr-64 gpr-64)) bic (0 1 2 (const lsl) (const 0)))
(bic (c3 (gpr-32 gpr-32 gpr-32)) bic (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; ORN 简写: (orn Xd Xn Xm) -> (orn Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(orn (c3 (gpr-64 gpr-64 gpr-64)) orn (0 1 2 (const lsl) (const 0)))
(orn (c3 (gpr-32 gpr-32 gpr-32)) orn (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; EON 简写: (eon Xd Xn Xm) -> (eon Xd Xn Xm lsl 0)
;; ------------------------------------------------------------
(eon (c3 (gpr-64 gpr-64 gpr-64)) eon (0 1 2 (const lsl) (const 0)))
(eon (c3 (gpr-32 gpr-32 gpr-32)) eon (0 1 2 (const lsl) (const 0)))

;; ------------------------------------------------------------
;; BIC 立即数: (bic Xd Xn #imm) -> (and Xd Xn #~imm)
;; ------------------------------------------------------------
;; 汇编器伪指令, MRS 中只有寄存器形式。clang 与 GNU as 都接受 bic;
;; orn/eon/bics 立即数只有 clang 接受, 不收 (validator 给出改写建议)
(bic (c3 (gpr-64 gpr-64 immediate)) and (0 1 (bitnot 2)))
(bic (c3 (gpr-32 gpr-32 immediate)) and (0 1 (bitnot 2)))

;; SVE: (bic Zdn.T Zdn.T #imm) -> (and Zdn.T Zdn.T #~imm), orn→orr, eon→eor;
;; 生成表把立即数放到了目标位置 (2 1 (const 0))
(bic (c3 (sve-z sve-z immediate)) and (0 1 (bitnot 2)))
(orn (c3 (sve-z sve-z immediate)) orr (0 1 (bitnot 2)))
(eon (c3 (sve-z sve-z immediate)) eor (0 1 (bitnot 2)))

;; ------------------------------------------------------------
;; TST 立即数: (tst Xn #imm) -> (ands XZR Xn #imm)
;; ------------------------------------------------------------
;; 生成表以 (const 0) 代替立即数, 位掩码约束会看不到实际值
(tst (c2 (gpr-64 immediate)) ands ((zr 64) 0 1))
(tst (c2 (gpr-32 immediate)) ands ((zr 32) 0 1))

;; ------------------------------------------------------------
;; MOV 立即数: (mov Xd #imm) / (mov Zd.T #imm)
;; ------------------------------------------------------------
;; 汇编器在 MOVZ/MOVN/ORR (SVE: DUP/DUPM) 间选编码; mov-alias.rkt 按 clang 与
;; GNU as 都接受的集合判定, 通过后以 (movz Xd #0) / (dup Zd #0) 做寄存器检查。
;; 生成表的 (orr Xd XZR #0) 丢了立即数
(mov (c2 (gpr-64 immediate)) movz (movimm))
(mov (c2 (gpr-32 immediate)) movz (movimm))
(mov (c2 (sve-z immediate)) dup (movimm))

;; ------------------------------------------------------------
;; 位域别名: lsl/lsr/asr #sh, ubfx/sbfx/bfxil, ubfiz/sbfiz/bfi, bfc
;; ------------------------------------------------------------
;; UBFM/SBFM/BFM 的别名, MRS 生成表的转换丢了立即数 (以 (const 0) 代替)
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
;; 符号扩展到 X: (sxtb Xd Wn) -> (sbfm Xd Xn #0 #7)
;; ------------------------------------------------------------
(sxtb (c2 (gpr-64 gpr-32)) sbfm (0 (xreg 1) (const 0) (const 7)))
(sxth (c2 (gpr-64 gpr-32)) sbfm (0 (xreg 1) (const 0) (const 15)))
(sxtw (c2 (gpr-64 gpr-32)) sbfm (0 (xreg 1) (const 0) (const 31)))

;; 零扩展到 X: (uxtb Xd Wn) -> (ubfm Wd Wn #0 #7); clang 与 GNU as 都编码为 W 形式
(uxtb (c2 (gpr-64 gpr-32)) ubfm ((wreg 0) 1 (const 0) (const 7)))
(uxth (c2 (gpr-64 gpr-32)) ubfm ((wreg 0) 1 (const 0) (const 15)))

;; ------------------------------------------------------------
;; CSET: (cset Wd cond) -> (csinc Wd WZR WZR invert(cond))
;; ------------------------------------------------------------
;; CSET 设置寄存器为 1 如果条件成立，否则为 0
;; 实现为 CSINC 的别名，条件码需要翻转
(cset (c2 (gpr-32 cond-code)) csinc (0 (zr 32) (zr 32) (invert-cond 1)))
(cset (c2 (gpr-64 cond-code)) csinc (0 (zr 64) (zr 64) (invert-cond 1)))

;; ------------------------------------------------------------
;; CSETM: (csetm Wd cond) -> (csinv Wd WZR WZR invert(cond))
;; ------------------------------------------------------------
;; CSETM 设置寄存器为 -1 (全 1) 如果条件成立，否则为 0
(csetm (c2 (gpr-32 cond-code)) csinv (0 (zr 32) (zr 32) (invert-cond 1)))
(csetm (c2 (gpr-64 cond-code)) csinv (0 (zr 64) (zr 64) (invert-cond 1)))
