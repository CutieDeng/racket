# rktasm fix/rktasm-logical-imm 评审 1（2026-11-06）

范围：分支 fix/rktasm-logical-imm（工作树 /Users/cutiedeng/Y2026/M11/D02/racket-fix-rktasm-logimm），基点 c7629aed33 → e3722c3669，24 个提交。5 个 subagent 并行只读评审，各自用 clang 21 与 GNU as 2.42（docker oegcc12pr416）对拍、端到端汇编并链接运行；主会话对阻断项复核并对基点（c7629aed33）复跑以区分回归与既有。

## 0. 结论

| 级别 | 数量 | 其中本分支引入（回归） | 其中基点既有 |
|---|---|---|---|
| 阻断（默认路径生成错误代码） | 6 组 | 2（R3-1 大写寄存器、R2-1 中的 SABAL/UABAL 一类） | 4（R2-1 其余、R2-2、R5-1/2/3） |
| 重要 | 约 30 | 见各条 | 见各条 |
| 次要 | 约 20 | — | — |

合入前须修：全部阻断与重要项（用户规则「不能合入有缺陷或不完整的实现」）。既有缺陷里 R5（重写器）位于本分支改过的区域（多轮溢出、借寄存器），一并修。

主会话复核（已验证）：R3-1、R2-1（SABAL）、R2-2（gather 共用 z0）在当前树复现；基点上 R3-1 报错（不生成代码）、SABAL 正确、gather/PACIA/SCLAMP/BIC 同样错误、R5-1 fpr40all bad=8000、R5-3 remat30 bad=17000（当前 1000）。

## 1. 阻断（默认路径错误代码）

| 编号 | 位置 | 问题 | 复现 | 回归/既有 |
|---|---|---|---|---|
| R3-1 | grammar/util/names.rkt:43、print.rkt:119 | 大写寄存器 `X0`/`V2.4S`/`P8.b` 解析器不认、先读成标签，names.rkt 改成 ast-name → use-def/寄存器分配看不见 | `add x.t,x1,x2; mov X0,#7; add x0,x.t,#1` → x.t 分到 x0 被覆盖 | 回归（基点报错） |
| R2-1 | grammar/util/roles.rkt:41-62 | 读改写的目的寄存器判成只写：SABAL/UABAL(2)、SUQADD/USQADD、BIC/ORR 向量立即数、PAC*/AUT* Xd、XPACD/I、SVE2 *NT 窄化、EORBT/EORTB/TBXQ、S/U/F/BFCLAMP、FCVTNT/BFCVTNT/FCVTXNT、PMOV 到向量、LDAP1、LDG | `sabal v.acc…` 累加器被 `ld1 {v0.8b}` 覆盖 | SABAL 类回归（旧表对）；其余既有 |
| R2-2 | semantic/util/use-def.rkt:292-305 | SVE gather/scatter 的向量地址寄存器（`[x0, z1.d, lsl #3]`、`[z1.d, #8]`）不记 use | z.idx 与 z.t 共用 z0，gather 用错索引 | 既有 |
| R5-1 | pipeline/util/regalloc/rewriter.rkt:536-540、config/abi.rktd | FPR 溢出临时寄存器 v16–v23 不避开已分配给虚拟寄存器的 FPR | fpr40all：2000/2000 次结果错 | 既有 |
| R5-2 | rewriter.rkt:244-258, 385-398 | NEON 溢出策略（GPR 溢出到 d16–d25）不看替换后的 FPR 分配 | GPR 34 + FPR 20：FPR 结果错 | 既有 |
| R5-3 | rewriter.rkt:146-193 | 重物化按线性位置判定义，不看支配关系，两路定义被重放成一串 | sel=1 路径结果错 1000/2000 | 既有（基点更多：17000） |

## 2. 重要

### 2.1 生成错误代码（非默认配置或特定 ABI/写法）

- R5-4 rewriter.rkt:539：不 ban x16/x17 的 ABI（omul/omul2/osqr/oadd/osubp/oun）下 GPR 临时寄存器不排除已分配的 → `ldp x17, x16, [x16, #240]`。既有。
- R5-5 rewriter.rkt:477-487、45-71：手写序言（无 `mov sp, fp`）时插入的 `sub sp` 没有对应 `add` → SIGSEGV。
- R5-6 rewriter.rkt:751-759：溢出槽 `[x29,#-8]` 与用户 FP 相对局部变量重叠 → SIGSEGV。
- R5-8 rewriter.rkt:761-766：SVE z 按 128 位溢出（VL>128 丢高位；运行时后果推断）。
- R3-2 parser/util/parser.rkt:334：虚拟寄存器名可含 `!`，`x.n!` 绕过 ast-form 物理寄存器检查，输出 `cpyfp …, x2`（丢 `!`），clang 拒。回归。
- R1-11 normalize.rkt:79-90：虚拟寄存器按出现序给替代编号，成对/对齐约束对虚拟寄存器恒过；`casp x.a,x.b,x.c,x.d,[x.p]` 分配后 `casp x4,x3,…` clang 拒（推断：Vm≤v15、Zk 等位置同类）。
- 调度（仅 `--sched`/`--sched-only`）：R2-3 同基址消歧假定宽度 ≤16 字节且不认 `mul vl`（`stp q0,q1` 后 `ldr [x0,#16]` 被提前）；R2-4 获取语义加载（LDAR/LDAXR/LDAPUR…）可与其后加载换序；R2-5 MOPS CPY*P/SET*P 写 NZCV、*M/*E 读 NZCV，FJCVTZS 写 NZCV，RCW* 写 NZCV（推断）未建模；R2-6 FFR 未建模；R2-7 movprfx 与目标指令可被拆开；R2-8 `.call` 无 ZA-STATE 依赖。全部已端到端复现。

### 2.2 校验误收/误拒（与 clang∧gas 不一致；误收的推到汇编器报错）

- R1-1 check.rkt:295：多寄存器 `#imm, MUL VL` 未乘寄存器个数（`ld2d … #1, mul vl` 误收、`#14` 误拒）。新旧实现同错。
- R1-2 check.rkt:432/437/442：下标字段与 `<T>` 共用 imm5/tsz 时不查（`dup v0.4s, v1.s[4]`、`ins v0.s[4], w0` 误收；`dup z0.b, z1.b[63]` 误拒）；同因 `msr daifset, #16` 误收。
- R1-3 / R3-3 / R3-4 validator.rkt:240-261：MRS no-syntax 回退旧实现的误收（浮点常数 `fmov d0,#0.1`、`ptrue p0.s,#32`、`cntb x0,#32`、`chkfeat x0`、`ld1 {w0}[1]`、`ptrue pn8` 等）；MRS 路径浮点立即数不查可编码性（`fmov z0.s,#0.1` 误收）。
- R1-4 normalize.rkt:109-120：区间展开不核对末端种类/元素后缀（`{v0.4s-v1.2d}`、`{v0.4s-z1.4s}` 误收）。
- R1-5 match.rkt:119/133：任何整数位置都收重定位、不认修饰符名（`and x0,x1,#:lo12:s` 误收）。
- R1-6：`x31`/`w31` 被当寄存器名（约 120 个编码）。
- R1-7 check.rkt:372：序列首寄存器为 xzr 时整组不查（`mrrs xzr,x5,…` 误收）。
- R1-8：ZERO 瓦片掩码不查（`zero {za5.s}` 误收、`zero {za0.h,za1.h}` 误拒）。
- R1-9：写回/寄存器重叠约束缺（`ldr x0,[x0,#8]!`、`ldp x0,x0,[x1]`、`stxr w0,x0,[x1]`、`cpyp [x0]!,[x0]!,x2!`）。
- R1-10 names.rkt:33：no-syntax 但旧实现收的行，架构名仍是标签（`prfb pldl1keep,…` 报未定义标签；Apple 输出加前缀）。
- R1-13 compile.rkt:64-70 / gen-sysreg-table：88 个带 `<n>`/`<m>` 的索引系统寄存器族缺（`mrs x0, pmevcntr0_el0` 误拒）；MRRS/MSRR 收非 128 位寄存器（`mrrs x0,x1,midr_el1`）。
- R5-10 memory-operand.rkt:94-97、gen-instruction-spec.rkt:585-588：回退路径内存扫描 231 例误收（`[x0, xzr]`、`ld1d {z0.s}` 元素不符、gather 元素不符）。既有（c7dbb3672a 同样 238 例）。
- R3-5（覆盖缺口，既有）：SVE 计数类 `, MUL #imm` 可选部分读不了（`cntd x0, all, mul #4`），62 个编码。

### 2.3 结构（重构）

- R4-1：`semantic/util/control-flow.rkt`、`semantic/component/use-def.rkt` 的 `module+ test` 不能跑（no implementation installed；模块不许 require wiring）→ 测试须移到 test/。
- R4-2：driver/wiring.rkt 让所有入口装全部组件；x86-as 依赖 AArch64 的 sysreg 表（sysreg.rkt 装载时读文件），模块数 7→66、启动 0.08→0.13–0.17 s。
- R4-3：structure-test 检查有漏洞（模块体 displayln、let 包的 make-hash、make-parameter 初值可变、vector、define-values+box、dynamic-require 组件均能通过；树里已有 `x86/util/spec.rkt:55` 的 `reg-table`）。

## 3. 次要

- R1-12：fcmla 下标、sqrshr 移位量取最小元素、movt zt0 下标、`dup z0.b,#255` 误拒/`#1,lsl #8` 误收、`mov wsp,#5`、sqdecp Xdn/Wdn 号不同、ld64b 奇数 Xt、tlbi/ic/tlbip 有无寄存器不查、系统寄存器读写方向不查、`dsb #16`、`psel pn8,…`、`mrrs x30,xzr` 误拒。
- R2-9：RCW(S)CLR/SET Rt、STLTXR Ws、ST64BV Xs 角色错；WFET/WFIT Xt 判 def；CHKFEAT 缺 x16 def；LD64B/ST64B 只记一个寄存器。R2-10 后变址寄存器偏移记 def+use（偏保守）。R2-11 `barrier-reads-flags?` 只认 b.cond。R2-12 paciasp 等隐式 LR 未建模（屏障掩盖）。
- R3-6：`pn.` 开头的标签/函数名被拒（回归）。R3-7 save-load kind->class 无 'pn（`.save pn8` 生成 x8）。R3-8 报错可读性。R3-9 `{z0*2.d}` 组宽丢失（既有，pn 后可达）。R3-10 gnu-writer 写不回下标（既有）。
- R4-4：用户可见字符串仍写旧路径（sysreg 报错、用法说明、生成器写进数据头）。R4-5：REFACTOR 提交夹带修复（tool-extract-syntax、{..}@n、no-syntax+form）。R4-6：关键字转发函数 arity 变任意、+4%。R4-7：拆分工具留下的文件头/重复 require/超长行。
- R5-7：`is-sp-reg?` 不分种类，v31/z31 作目的被当 SP → 有效代码被拒。R5-9：FPR 溢出槽超出 fp-256 报内部错误。R5-11：legacy 模式 `mov sp,#imm` 误拒。R5-12：naked ABI 分配 x18（Apple 保留）。
- 范围外：GNU 输入把 `;` 当注释，同行第二条指令被静默丢弃（R5 观察）；新的无特性门控偏差（FDOT/FMMLA FP16FP32、GIC、GSB、PLBI、MLBI）。

## 4. 修复次序（提案）

1. A 组（阻断）：R3-1（解析器认大写寄存器 + names.rkt 不把寄存器 display 位置改成名字）、R2-1（角色表补全并以 LLVM tablegen 的 tied/隐式约束做离线对照，只作验证不入库）、R2-2、R5-1/2/3。验证：评审者的端到端程序（review-2/e2e、review-5/t）全部 bad=0，加入 test/。
2. B 组（生成错误代码的重要项）：R5-4/5/6/8、R3-2、R1-11、R2-3…8（调度）。
3. C 组（校验误收误拒）：R1-1…13、R3-3/4/5、R5-10。验证：review-1 的 377,737 行合成探测与手写批次复跑。
4. D 组（结构）：R4-1/2/3，次要项。

每组提交前：crypto 44/44、examples 38/38、regen check、全套件、structure-test、评审用例集复跑。

## 5. 证据位置

下列路径是评审时的记录。scratchpad 是会话临时目录，这些探测文件未入库也不保留。

- review-1（MRS 校验）：scratchpad/review-1/t/（手写 a1–a9.s、r1/m1/m2/s1.s，合成探测 p0.cls.txt、q.cls.txt，run.sh）
- review-2（use-def/调度）：scratchpad/review-2/e2e/*.asm、probe/（rk2.rkt、dag.rkt、cmp.py、all.tsv；LLVM 21 tablegen 对照）
- review-3（解析/输出）：scratchpad/review-3/（probe.rkt、wrt.rkt、match.rkt，cli/，pre-b2b/）
- review-4（重构）：scratchpad/review-4/{old,new}
- review-5（早期轮次）：scratchpad/review-5/t/（h_*.c 运行时对照、gen_*.rkt、run_*.sh）
- scratchpad = /private/tmp/claude-501/-Users-cutiedeng-Y2026-M04-D03-racket-git/66edd45f-820e-45ff-ae6d-eba8c644e0c8/scratchpad
