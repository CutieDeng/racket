# 评审 2 · 校验与 MRS 语法 (评审员回复整理; 证据在 scratchpad/review2/valid/)

25 条: 阻断 3、重要 8、次要 14。判据: llvm-mc 21.1.8 **-filetype=obj** (不生成目标码看不到 fixup 错误, V-6 因此漏), GNU as 2.42; HEAD 导出 valid/src, 基点 e3722c3669 导出 valid/base。
语料对拍: LLVM test/MC/AArch64 抽 43,062 行, 不一致 4,321 (2,119 clang 收 gas 拒多为 gas 缺特性; 729 新系统寄存器名已译结构式无害; ~380 两者都不认识的 MRS 新指令 V-11; 120 clang 拒 落在下列; 1,046 误拒多为 Armv8-R 寄存器、LLVM 专有别名、.req 行, 其余 V-10/V-20/V-23)。

## 阻断
- V-1 check.rkt:183-192; local-refs.rkt 只改写 .±N/标号±N/数字标号; 文档 :254 把整数 PC 偏移列为可收: `cbz x0, #8` 校验过且不改写, 插入溢出装载后跳错。skip-source 换 #8: bad=100/200 (.+8 版 0)。valid/pc/。
- V-2 check.rkt:109-158; reg-constraints.rkt:36-48: STXR/STXP 状态寄存器不得重叠的规则只查物理寄存器, 分配器输出 `stxr w3, x3, [x2]` / `stxr w0, x1, [x0]`; clang 拒 (unpredictable), gas 警告照汇编 (架构上不可预测)。valid/emit/stxr.*。
- V-3 check.rkt:523: LD64B/ST64B 的 Xt (偶数、≤x22、占 Xt..Xt+7) 对虚拟寄存器不生效: (a) 分配出 `ld64b x1` clang 拒 (已验证); (b) 虚拟 Xt 只按一个寄存器分配, `ld64b x0` 写掉活的 x1、x2 (输出+ARM ARM, 未运行; 与 use-def 交叉)。

## 重要
- V-4 frontend.rkt:204-216; validator.rkt:236: S-expr 输入 (.d, CLI 默认输入) 不走 MRS 校验: (fmov d0 0.1)、(ldp x0 x0 (x1))、(stxr w0 x0 (x1))、(ptrue p0.s 32) 全收, clang 全拒。C 组修复对此路径无效。
- V-5 names.rkt:39-65; 与文档 :209 "前端报错" 不符: <label> 位置上的寄存器名 (b1/B1) 不报错, `cbz x0, b1 … b1:` 输出 cbz x0, b1 而标号改名 Lf$b1 → 未定义符号; B1 时整块当不可达删掉。clang 拒; gas 收成外部符号重定位。
- V-6 check.rkt:286-303: got_lo12/gotpage_lo15/gottprel_lo12/tlsdesc_lo12 只能用于 8 字节访问 (X、D、PRFM), 表放到了所有宽度; W/S/LDRSW "not supported in LP64", B/H/Q "invalid fixup"。例 `ldr w0, [x1, :got_lo12:sym]` c 拒 g 收 rk 收, 52 行。根因 oracle2.sh 无 -filetype=obj, cache.tsv 记成 clang=ok; §14 828 行对拍同法。
- V-7 SVE 算术立即数 (ADD/SUB/SUBR/SQADD/UQADD/SQSUB/UQSUB *_z_zi_) 移位无规则: 误收 `add z0.b, z0.b, #1, lsl #8` 等 14 行; 误拒 `add z0.h, z0.h, #256`、`add z0.d, z0.d, #65280`、`uqsub z0.s, z0.s, #1024` 19 行。
- V-8 check.rkt:566-577 未覆盖 *_z_mz2_: SME2 两寄存器窄化移位合法 [1,16], rk 用 [0,15]; `sqrshr z0.h, {z0.s-z1.s}, #0` 误收、`#16` 误拒; 6 个助记符复现。
- V-9 check.rkt:548-561 SVE DUP/CPY/MOV 立即数三处各算: MOV 别名带移位按未移位值查。误收 `mov z0.s, #128, lsl #8`、`mov z0.d, #-129, lsl #8`、`mov z0.h, #256, lsl #8`; 误拒 `mov z0.h, p0/z, #-129, lsl #8`、`dup z0.h, #128, lsl #8`、`dup z0.h, #-33024`、`dup z0.s, #0xffffff80`。
- V-10 validator.rkt:255-259; normalize.rkt:93-99 只补 uxtb/uxth: no-syntax 改拒后回归 183 行: custom-aliases.rktd 头写明支持的 `bic x0, x1, #0xff`、`uxtw x0, w1` 被拒 (两者收、基点收); `fsub z0.d, p0/m, z0.d, #1`、`cmeq d20, d21, #0x0`、`dup z31.d, sp`、`rdvl xzr, #-1`、`whilelo {p14.h, p15.h}, xzr, xzr`。
- V-11 文档 :281 只列 5 项: "两者都不认识的 MRS 指令按 MRS 收" 实际 ~380 行 ~45 助记符 (bti r、addqp、luti6、setgop、ldapp、stcph、scvtflt、fcvtzsn、bfmmla z.h、sabal z、subp、prfm ir、dc gbva、texit、sqrshrn z.b {..h} …), CLI 原样输出, 两者都拒。评审员判不合理, 建议拒或输出 .inst。

## 次要
- V-12 normalize.rkt:82 `#+` 改写套到浮点: `fmov d0, #+1.0` 等 clang 拒 gas 收 rk 收。
- V-13 check.rkt:200-207 MOV 别名继承 MOVZ 的重定位位置: `mov x0, :abs_g0:sym` clang 收 gas 拒 (bad expression) rk 收, 29 行。
- V-14 normalize.rkt:59-74 未登记修饰别名: `:lo12_nc:`、`:got_lo12_nc:` 两者都拒, rk 收并改写成 :lo12:/:got_lo12:, 42 行。
- V-15 <label> 整数偏移按未缩放字段宽度查 (窄 4 倍): 误拒 `b #134217724`、`cbz x0, #1048572`、`tbz x0, #1, #8192`; 误收 `adrp x0, #4096` (gas 拒); `adrp x0, 4096` 两者语义不同 (clang PC 相对+1 页, GNU R_AARCH64_ADR_PREL_PG_HI21 *ABS*+0x1000)。
- V-16 扩展寄存器形式 `lsl` 不写量误收: `add x0, x1, x2, lsl` 两者拒 rk 收。
- V-17 check.rkt:257-276 `[Xn, #0]` 只对 CAS/CASP 拒: `ld64b x0, [x1, #0]` clang 拒 gas 收 rk 收。
- V-18 check.rkt:213-216 SYSP <Cm> 收 c8–c15: gas "C0 - C7 expected"。
- V-19 CMPBR 立即数别名范围差一 (gas 不认识, 按 clang): `cbge/cbhs w5, #0` 误收; `cbge #64`、`cble #62` 误拒。
- V-20 常见写法误拒 (基点同): SVE 条件别名 b.none/any/first/last、csel …, none、cset x0, first; beq/bne/bhs/blo; SVE 单寄存器不写花括号 `ld1b z0.b, p0/z, [x0]`; `ldr x0, =imm`; `fmov z0.s, #0`; `whilelo pn8.s, xzr, x1, vlx2`。
- V-21 check.rkt:604 ADDPT/SUBPT 的 lsl #5–7 误拒 (`addpt x0, x1, x2, lsl #7`)。
- V-22 check.rkt:321 字面量重定位只认 64 位 LDR: 误拒 `ldr w0/d0/q0, :got:sym`、`ldrsw x0, :got:sym`、`cbz x0, :got:sym`、`ldr x24, #:got:sym`, 25 行。
- V-23 写法细节误拒: `#.5`、`#~2`、`lsl #(31-2)`、`lsl# 12`、`#-+4`、`p0 / z`、`[x1, #8] !`、`mov v0.s [1], w0`、`lsl #0x0]`、`fcmgt …, #0x0`、`#0.500000000000000`、`mrs x0, trcextinselr`。
- V-24 大小写混写误收: `add x0, x1, x2, Lsl #3` gas 拒 rk 收。
- V-25 `mrs x0, s0_0_c0_c0_0` 被拒, 同 §12 s1_ 之因, 文档补 s0_。

## 已核对无问题
评审 1 C 组 82 行 0 不一致 (唯一差异 LD3Q gas 缺陷, 已记出入); 物理寄存器写回/重叠 pair-rules 109 行 0 不一致; 下标 76 行; 移位立即数 73 行 (除 V-8); MOV/逻辑/ADD 立即数、位域别名、TBZ 位号; 系统寄存器读写方向/带下标族/前导零/MRRS 128 位/结构式; ZERO、TLBI/IC、TLBIP、MOVT ZT0、DSB nXS、PRFM 0–23、PSTATE; 大写写法; 列表区间与回绕、MOVI、MOVZ 重定位+lsl、符号加数; normalize 各项改写。

## 待决 (评审员提出)
1. V-1/V-15 整数 PC 偏移改写成标号还是一律拒。
2. V-2/V-3 "必须不同"与"偶数且占 8 个"进寄存器分配; 分配后对所有含虚拟寄存器的指令按 MRS 再查一次。
3. V-4 S-expr 输入是否纳入验收标准。
4. V-6 §14 重定位表用 -filetype=obj 重新对拍, 同法定的其他表一并复跑。
5. V-11 拒或输出 .inst。
