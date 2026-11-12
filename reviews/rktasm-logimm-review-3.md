# rktasm fix/rktasm-logical-imm 评审 3（2026-11-11）

范围：评审 2 之后的 62 个提交 `322f40aa8a..435bc0f5de`（worktree `/Users/cutiedeng/Y2026/M11/D02/racket-fix-rktasm-logimm`）。5 个评审员并行、只读，各管一个维度：校验与 MRS 语法（V）、寄存器分配/溢出/ABI/保存（R）、前端与输出（F）、读写角色/分支/调度（U）、结构/测试/文档/提交（S）。各维度原文：`rktasm-logimm-review-3/<维度>/findings.md`（valid、regalloc、front、roles、struct）；复现文件在会话 scratchpad 的 `review3/<维度>/` 下，不入库。

## 1. 结论与数字

- 原始 79 条（V 18、R 16、F 22、U 9、S 14），合并 3 对（R-6 = U-1 条件尾调用；R-8 = S-1 GPR 溢出临时寄存器不看契约；R-11 = F-5 CFI 不认 addvl）后 76 条。
- **阻断 13 条**（默认路径错误代码或合法程序不能用）。其中 **本轮提交引入 2 条**：F-1（`cbfb09353b` 常量表达式：`.quad tbl - 8 + 16` 输出 `tbl-24`）、V-1（`9e84c77323` 八进制：`fmov d0, #010` 输出 `#8`）；其余 11 条基点就有，评审 2 没报。
- **重要 19 条**、**次要 44 条**。本轮提交引入或修得不全的约 25 条（见 §2）。
- 评审 2 的修复：各维度抽查的 "父提交上失败"（S 15 个）、夹具数字（V 11 个标签、S 8 个提交）、运行实测（R 9 项、F 13 项、U 6 项）全部成立；62 个提交都过提交格式校验，无 Co-Authored-By。
- 性能（S-2）：汇编耗时比基点慢 12–28%（交错计时，A/A 0.98–1.01），输出逐字节相同；其中每次运行约 0.1 s 是 `3506f07942`（`.inst`）起每次都读入 592 KB 的 `encoding-layout.rktd`。`d61f8119ff` 与 `7ac621116e` 两个重构的耗时变化在噪声内。

## 2. 本轮提交引入或修得不全

| 编号 | 严重度 | 提交 | 缺陷 | 证据 |
|---|---|---|---|---|
| F-1 | 阻断 | cbfb09353b | 符号加数 `sym - a ± b` 按 `-(a ± b)` 算：`.quad tbl - 8 + 16` → `tbl-24`（应 +8），`.quad tbl - 4 - 4` → `tbl`；父提交拒 | front/t/add3.asm、lit/dat.asm |
| V-1 | 阻断 | 9e84c77323 | 浮点立即数里 0 开头的整数按八进制：`fmov d0, #010` → `#8`（两个汇编器都是 10.0）；本机运行 8 对 10 | valid/fpoct/ |
| R-7 | 重要 | 9991dd161b | banned 且 preserved 的寄存器（wideargs 的 x19-x30、omul 等的 v8-v15）：`.save all` 不存，显式列表要求列；调用方把跨调用值放进去后被改，exit 139，父提交 0/1000 | regalloc/t/T2.asm、T1*.asm |
| R-9 | 重要 | 7bfb0b0be0 | 中途 `.save/.restore` 按 `[x29, #off − f]` 存取不查立即数范围：`stp x2, x3, [x29, #1040]` 两个汇编器都拒 | regalloc/t/T11.asm |
| R-10 | 重要 | d499ee301d | fixed 寄存器的被调方检查不看尾调用：omul 函数 `b h`（h 写 x0）不报 | regalloc/t/T16*.asm |
| F-6 | 重要 | 1d13d27d51 | Apple 输出带 `.subsections_via_symbols`，字面量池常量归最后一个函数的 atom，`-dead_strip`/`-order_file` 下读错值 | front/t/pool1.asm |
| F-11 | 重要 | a09193fb6e | S 表达式 `(bl math.add-one)` 被拒（校验文本里名字没加引号），基点收 | front/sx/s2.d |
| V-3 | 重要 | cbfb09353b（空格）、2422c783c9 | 标号取 lsl/mul/uxtw 等名字且带加数（`b lsl + 4`、`b lsl +4`）读成带量移位，输出 `b LSL #4` 两者都拒 | valid/lab/ |
| V-4 | 重要 | 9e84c77323 等 | 整数换写不看浮点立即数位置：260 行探测误收 37 行；`fmov d0, #0x1` clang 读 2.125、rktasm 输出 1.0 | valid/p/p7* |
| V-5 | 重要 | a09193fb6e | S 表达式有理数 `3/2` 写成 `#3/2`，校验按整数除法通过，输出两者都拒 | valid/sx/ |
| R-8（= S-1） | 重要 | 72f2b47f7b 修得不全 | GPR 溢出临时寄存器 x16/x17 与借用候选写死，不看契约；契约保 x16/x17、无 `.save` 时 x16 被改（49 对 1234） | struct/x16/、regalloc/t/T3.asm |
| R-14 | 次要 | 72f2b47f7b | FPR 临时池在有 `.save all` 时也排除契约 preserved，keephi 下 `.save all` + FPR 溢出被拒 | regalloc/t/T19.asm |
| V-6、V-7、V-11、V-13、V-15、V-18 | 次要 | 1efa4f2783、cbfb09353b、ee1a2a015a、1de6a7b8ef、1d13d27d51 | 寄存器名当标号的拒收范围宽于 clang（ADR/ADRP、z/p 名两者都收）；`lsl #(6*2)` 等 clang 拒的写法收下；`[Xn, #0x0]` 换写成 `#0` 后收下；SYSP `c07` 误拒；`="quoted"`、负溢出字面量池误拒且报错写 "(clang 拒)"；zr 夹具注释定性错 | valid/ |
| F-13、F-19 | 次要 | 29bbe4bba3、a09193fb6e | 模块级数据段数字标号被函数引用误拒；`avl-combined.d` 现在被拒（说明称全部 S 表达式源通过） | front/t/num*、sx/ |
| S-2 | 次要（量级大） | 3506f07942 等 | 汇编慢 12–28%，固定 0.1 s 来自每次读 `encoding-layout.rktd` | struct/perf/ |
| S-3、S-4 | 次要 | eb84387e3a、e86beeec47 | 纯度分析漏报 8 类（闭包计数器、记忆化宏、经 let 返回的可变值、参数赋值、无端口 IO 等）、误报 2 类，组件检查把不纯闭包判为纯；种类 case 检查漏报键名不含 kind、只列 1 种、cond/memq、无 else 落空 | struct/probe/、stv/ |
| S-8、S-9、S-11、S-12、S-14 | 次要 | fe11f49601、9b907f9efd、d61f8119ff、e86beeec47/51326d54de、d86c4170b4 | sve-streaming-native 跳过即通过；"FPR 虚拟寄存器降成复制"只判 clang 收；"96 个纯定义"实为 90；REFACTOR 改了可见行为且无测试；v24 "51" 实测 50 | struct/ |

## 3. 基点就存在的缺陷

### 3.1 阻断（默认路径）

| 编号 | 位置 | 缺陷 | 证据 |
|---|---|---|---|
| R-6 = U-1 | abi-reads.rkt:57、liveness.rkt:59-68、memory-effects.rkt:68-74、control-flow.rkt:921-930 | 条件尾调用（`b.cond`/`bc.cond`/`cbz`/`cbnz`/`tbz`/`tbnz`/`CB<cc>`、`b.al`/`b.nv` 到别的函数）不读参数寄存器与 x30，写内存摘要不计；`b.al ext` 没有后继。评审 2 U-5 只修了无后缀 `b` | ELF 运行 `cf(5)=21`（应 110）、taken=1001（应 43）；重物化 `o=77`（应 5） |
| U-2 | control-flow.rkt:912-919、emit.rkt:1606-1618 | 函数内 `br` 跳转表：`br` 无后继，表与分支块不可达，只在分支块里用的值与跳转地址同寄存器；表项 `b Lc0` 被删 | 本机 r0=4329964833、r1=0（应 1001、1002） |
| U-3 | abi-reads.rkt:26-27、61-62 | `smc`/`hvc` 不读 SMCCC 参数、不写结果（评审 2 U-2 只修了 svc） | 输出把参数寄存器分给别的值（EL1/EL2 代码，按输出判） |
| R-1 | frame-split.rkt:124-159 | `.restore all` 之后活进别的块的值既不报错也不禁溢出，后继块按调用方 x29 装载（ef4cc0d3f9 修 R-10 不全） | exit 139；基点 bad=2000/54000 |
| R-2 | frame-split.rkt:48-58 | 手写尾声 `ldp x29, x30, [sp], #16` 不算拆帧点，之后的值按调用方 x29 装载 | exit 139 |
| R-3 | rewriter.rkt:681-701 | 手写帧记录之后再 `.save all`：溢出区预留在保存区之上、还回在 `.restore all` 之前，恢复错位 32 字节 | x19-x28 全改 200/200 |
| R-4 | save-points.rkt:49-63 | 两条路径各自 `.restore all` 再汇到共享 `ret`：第一条被当成中途恢复，不释放保存区 | exit 139 |
| R-5 | frame-pointer.rkt:31-107 | 入口建帧要求 `.save` 在前 8 条、`mov x29, sp` 在前 16 条；更晚时 x29 分给虚拟寄存器，`.alloca` 尾声 `mov sp, x29` 读错 | exit 138 |
| F-2 | component/gnu-parser.rkt:29-30、util/gnu-parser.rkt:1291-1294 | 函数外 `.text` 不产生段项，其后的代码/`.inst` 留在前一个数据段 | ELF SIGILL rc=132 |
| F-3 | util/gnu-parser.rkt:623-635、emit.rkt:796-801 | 字符串字面量经 Racket `read`/`write`：`"\001"` 输出 `"\u0001"`（GNU as 写成字节 "u0001"），`"caf\303\251"` 5 字节变 7 字节 | lit/s*.asm |
| V-2 | emit.rkt:1200-1214 | 普通标号定义的函数（`g:`）体内引用自身名字被改成 `Lg$g` 且不输出：递归 `bl fact` Apple 汇编失败、ELF 链接失败 | valid/pool/self4.asm |

### 3.2 重要

| 编号 | 缺陷 |
|---|---|
| R-11 = F-5 | `--cfi` 不处理 `addvl sp`：带 z/谓词保存时 CFA 少 K·VL；lan-150 上异常穿过 f SIGSEGV |
| R-12 | 可伸缩溢出区谓词槽排在 32 个 z 槽之下时偏移 −257 越界，合法程序被拒 |
| F-4 | `--cfi` 线性跟踪、无 remember/restore_state：结尾序列之后仍在帧内的块拿到收帧后的 CFA；C++ 异常穿过时 ELF 挂住、Apple SIGSEGV |
| F-7 | 帧总大小 ≥512 时仍折成 `ldp x29, x30, [sp], #total`、`.frame 8208` 出 `sub sp, sp, #8240`，两者都拒 |
| F-8 | `.balign`/`.p2align` 的填充值与最大跳过量被丢 |
| F-9 | 数字标号按文件改名，两个输入文件的数据段各有 `1:` 时重名 |
| F-10 | 只被数据引用的代码块（跳转表 `.quad L1, L2`）被删，链接 undefined（评审 2 F-19 修得不全；与 U-2 同源：可达性只看指令里的标号） |
| U-4 | 调度：装载只依赖最近一个可能别名的存储，别名不传递，装载被提到更早的同址存储之前（ASMP_SCHED） |
| U-5 | 调度：SVE/SME 字节访存写 `lsl #0` 时匹配不到编码，访存类别落成 none（ASMP_SCHED，运行 16 对 194481） |
| U-6 | `movt Xt, zt0[offs]` 的 Xt 是写却记成读：虚拟寄存器写法被拒，ASMP_SCHED 下错排 |

### 3.3 次要

R-13（谓词跨调用按 'vl 查 saved-width，偏保守）、R-15（显式列表把手写帧记录当改写 x29/x30）、R-16（单一来源残留：callee-saved 三种算法、尾调用四处判定、建帧点四处、拆帧点两处——R-1 至 R-10 的共同根因）；F-12（Apple 预检不查局部标号目标、ELF 段规格进 Apple 输出）、F-14（`.section .text.*` 当数据段）、F-15（函数外 `.save` 等静默丢）、F-16（CFI 不记 d8–d15）、F-17（`bl "."` 静默调自己）、F-18（gnu-writer 构造器回读失败报错笼统）、F-20（ELF 无 `.type`/`.size`）、F-21（`:lo12: ext`、`tbl+-4` 误拒）、F-22（`--debug-reg-map` 视图名）；V-8（SVE 立即数写明 `lsl #0` 时 256 倍数误拒）、V-9（64 位补码写的负数误拒）、V-10（SVE 单表 TBL 不写花括号、pn 别名误拒）、V-12（四个汇编器都拒的 19 个退役系统寄存器名收下）、V-14（浮点指数写法误拒）、V-16（下标/偏移里的表达式误拒）、V-17（报错文本）；U-7（调度文档 §10 过时）、U-8（无编码时 ZA 切片下标角色）、U-9（`drps`、`udf`）；S-5（接口检查只认一行写法、绝对路径 require 使检查报 ERROR）、S-6（extends 格约束仍用旧改写集）、S-7（单一来源残留：调试名/字节数两张表、`'(x w)` 8 处、`__asmp_` 字面量 6 处且 `$sv` 等不算合成名、`branch-mnemonic?` 与分支表两份、写死的 v16-v31）、S-10（测试辅助函数重复）、S-13（文档引用不存在的示例）。

## 4. 修复次序（提案）

1. **本轮提交引入的**（§2）：F-1、V-1 先修；然后 R-7、R-9、R-10、F-6、F-11、V-3、V-4、V-5、R-8/S-1、R-14 与其余次要项。
2. **基点的阻断**，按根因合并：
   - 控制流与隐式读写：R-6/U-1（条件尾调用，与 R-10、memory-effects、contract-check 一并用一个尾调用判定）、U-2 + F-10（间接跳转的后继与被引用块的可达性：取地址的块都算）、U-3（smc/hvc）。
   - 帧：R-1、R-2、R-3、R-4、R-5、R-15（拆帧点、建帧点、结尾 load! 判定各合成一处，R-16 的 (c)(d)）。
   - 前端/输出：F-2（段切换）、F-3（字符串转义按 GNU 读写）、V-2（自引用）。
3. 重要：R-11/F-5 与 F-4（CFI：addvl、remember/restore_state）、R-12、F-7、F-8、F-9、U-4、U-5、U-6。
4. 次要与结构：S-3/S-4/S-5 检查本身、S-2 性能（只在遇到未知指令时才读布局表）、单一来源残留（R-16、S-7）、测试（S-8、S-9、S-10）、文档（U-7、S-13、数字）。

每组提交前沿用门禁：crypto/asm 44/44 ×（Apple、ELF）× 开关 ASMP_SCHED、example 38/38、全套件（现为 873/0/0）、structure-test；对拍一律 `-filetype=obj`；测试须在父提交上失败。

## 5. 待决（需用户定）

1. **F-20 ELF 输出补 `.type f, %function` 与 `.size`**：改变全部 ELF 输出（crypto 22 个文件的 ELF A/B 都会变），换来 objdump/perf/调试器正确的函数边界。建议做。（已做，见 §7）
2. 其余按验收规则与已定事项可以直接修，不需决定。

## 6. 工具备注

- `scratchpad/v6/oracle3.sh` 在 docker 容器里用固定的 `/tmp/o3.*` 文件名，评审员并行时可能互相覆盖；V 维度改用带 PID 的 `oracle3u.sh`。修复时每条按单独运行重新实测。
- 子代理不能写报告文件，各维度 findings.md 由主持人照返回文本存档。
- S 维度评审员误写了 `/tmp/claude-moved.txt`，未删。

## 7. 处置（2026-11-12，至 F-14/F-20 的提交）

76 条全部处置。F-20 与 F-14 的余下部分按 §5 的建议做（用户对"做/不做"回复 "cont"）。每个修复提交的说明写了父提交上失败的测试；涉及分配、CFI、SVE 的另在 lan-150（SVE，VL 128/256）跑了 `test/sve-runtime-test.rkt`。

| 编号 | 提交 | 说明 |
|---|---|---|
| F-1 | 994c4a32f1 | |
| V-1、V-4 | e569e230b2 | |
| R-6 = U-1、R-10 | 987edc8759 | 尾调用判定合成 `branch-info.rkt` 的 `tail-call-target`（R-16(b)） |
| R-7、R-8 = S-1、R-14、R-16(a) | bf180c07b9 | `pipeline/util/regalloc/callee-saved.rkt` |
| R-9 | 9564d6d026 | |
| F-6 | 8f4f6b4a58 | |
| V-3 | e29072b8ec | |
| V-5、V-17(a)、F-11、F-19 | 72106574d9 | |
| S-2 | 03ae8180da | |
| V-11、V-13、V-15、V-18、S-14 | f7220ce2f9 | |
| S-11 | 79952c272d | |
| F-13 | 1ea0d69f79 | |
| V-6 | 21c4e6c5a7 | |
| U-3 | db24142fb0 | |
| U-2、F-10、V-2 | 1dcf086f6f | |
| F-3 | 635722f1bc | |
| R-3、R-5、R-15 | d2d7debcb3 | 建帧点合成 `frame-pointer.rkt`（R-16(c)） |
| R-1、R-2、R-4 | e518dbb613 | 拆帧点合成（R-16(d)）；R-1 改为报错（拆帧之后活出基本块的值），不支持 |
| F-2 | cb6f7d9fa0 | |
| U-4、U-5、U-6、U-8 | 114e3977c9 | U-4 改变 `ASMP_SCHED=1` 下 bn_sqr 6 行（合法重排） |
| F-7 | d54f727f21 | |
| F-8、F-9 | 1be31f9611 | |
| R-12 | 55a23eebb3 | |
| F-4 | 0f5f6bc363 | |
| （新发现） | af370f095a | `sve-runtime-test` 的 sv 源漏列 d11–d15，9991dd161b 起在 SVE 机器上报错；门禁在 macOS 上跳过这个测试，评审 2、3 期间都没跑 |
| F-5 = R-11 | b0af4cbf1e | `.cfi_escape` 的 DWARF 表达式（VG） |
| F-16 | 1d499ee49f | |
| V-7、V-8、V-9、V-14、V-16 | 621897bc4b | 另查出 `fmov d0, #0.4999999999999999999999999`（clang 拒）原先收 |
| V-10、V-12、V-17(b)–(f) | 1e2e1cd6f0 | (c)–(f) 随 V-3、V-6、V-15 已改 |
| F-12、F-14（部分）、F-15、F-17、F-21、F-22 | a1d0536fab | 另查出 `.byte sym`（两者都拒）原先收 |
| U-9、R-13、S-6、U-7 | d211f2504d | |
| S-7、S-13 | 14e300f641 | |
| S-8、S-9、S-10、S-12 | e48c5ca02c | |
| S-3、S-4、S-5 | e4c7754bbf | |
| F-18 | 24afd1a675 | |
| F-14（余下）、F-20 | c3b952b28e | 函数在开始时所在的代码段输出（ELF 前后换段，Apple 不变）；标号开始的函数换代码段时结束；函数代码跨两个代码段报错；`-g` 时 CU 用 `DW_AT_ranges`。ELF 输出 `.type`/`.size`，本函数标号写成 `.Lf$x`。另查出 gnu-frontend-test、inline-test 各一处反向断言在新输出下恒真，已改 |
| （随 F-20） | 24a1b87959 | crypto 11 个双分支 `.S` 的 ELF 体再生（`regen.sh check` 只比 Apple 体，查不出 ELF 体失同步）；Apple 体逐字节不变，gate-elf 16/16 0 mismatch |

**未完**：无。
