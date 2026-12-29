# 评审 3 · R 维度（寄存器分配 / 溢出 / ABI / 保存）

（子代理以文本返回，主持人照原样存档。）

对象：worktree `racket-fix-rktasm-logimm` HEAD 435bc0f5de，`racket/src/rktasm`。

**复现环境**
- 复现目录 `T = scratchpad/review3/regalloc/t/`，SVE 用例在 `scratchpad/review3/regalloc/sve/`。
- 汇编脚本：`../as.sh X.asm X.s`：HEAD，参数 `--gnu-input --apple --default-abi aapcs64 --abi-config ../abi.rktd`；`../aself.sh`：同上，GNU/ELF 输出。环境变量 `TREE=` 指定父提交或基点树。`p9991/` = 9991dd161b^，`base/` = 322f40aa8a，都是 git archive 导出后自己编译的。
- ABI 配置 `../abi.rktd` = 仓库 abi.rktd 加测试用 ABI：x16ok、wide128、keephi 与 test/regalloc-spill-native-test.rkt 相同；p16：x16/x17 preserved 且可分配；bp16：x16/x17 preserved 且 banned；svepcs 与 save-scalable-test 相同。
- 运行方式：本机（Apple M）`clang -O1 hX.c X.s [probe.s]`；ELF：docker `oegcc12pr416`，`gcc -no-pie -O1`；SVE：lan-150，`gcc -march=armv8.2-a+sve`，用 `setvl` 设 VL。
- `T/probe.s`：`probe(f, a0, a1, a2)` 先把 x19-x28、v8-v15 设成定值，再调用 f，返回被改寄存器的掩码（bit0-9 x19-x28；bit10-17 d8-d15；bit18-25 v8-v15 高 64 位；bit26 x29；bit27 sp）。

条数：阻断 6、重要 6、次要 4。

## 阻断

- **R-1** [阻断] [既有; ef4cc0d3f9 修 R-10 不全] frame-split.rkt:124-135, :150-159
  - 拆帧点（`.restore all`）之后的值活进别的块、而拆帧块尾部不引用它时：(1) "活出了基本块"的报错不触发（检查要求该值在拆帧块尾部被引用）；(2) 该值不进 no-spill 集（`teardown-tail-vregs` 只收拆帧块尾部的引用）。该值照常溢出，在后继块里按已换回调用方值的 x29 重新装载。
  - 证据：T/T5.asm，26 值压力，`.restore all; cbnz x.sel, Lalt; ret; Lalt: str x.keep, [x.o, ...]`。输出 `Lgf$Lalt: ldr x16, [x29, #-24]; ldr x17, [x29, #-32]; str x16, [x17, #208]`。HEAD exit 139；基点 bad=2000/54000。对照 T/T12.asm（同压力，使用在同一块里）bad=0/54000。已验证

- **R-2** [阻断] [既有] frame-split.rkt:48-58（`teardown-load?` 只认 `.restore` 指示）
  - 手写尾声 `ldp x29, x30, [sp], #16` 不算拆帧点。重写器只在弹出帧记录前还回溢出区（rewriter.rkt:654-662），值本身照常溢出，之后按调用方的 x29 装载。
  - 证据：T/T6.asm，手写序言 `stp x29, x30, [sp, #-16]!; mov x29, sp`，20 值，`ldp x29, x30, [sp], #16` 之后 `str x.keep, [x.o, #160]`。输出 `ldp x29, x30, [sp], #16; ldr x16, [x29, #-64]; ldr x17, [x29, #-72]; str x16, [x17, #160]`。HEAD exit 139；基点 bad=2000/42000。输入只得到通用的"直接写入 sp"警告。已验证

- **R-3** [阻断] [既有] rewriter.rkt:681-701（预留在 entry-frame-setup-index 之后，还回在结尾 load! 之前）；docs/abi-contract.md §7
  - 手写帧记录 `stp x29, x30, [sp, #-16]!; mov x29, sp` 之后再写 `.save all`：溢出区（`sub sp, sp, #32`）预留在保存区之上，结尾却在 `.restore all` 之前就 `add sp, sp, #32` 还回，`.restore all` 的 `[sp, #off]` 错位 32 字节，读回的 x19-x28 是溢出槽里的值。
  - 证据：T/T8b.asm，26 值。输出 `mov x29, sp; sub sp, sp, #32; stp x29, x30, [sp, #-96]! ...; add sp, sp, #32; ldp x27, x28, [sp, #80] ...`。probe 掩码 0x3ff（x19-x28 全改），200/200；基点相同。对照 T/T8c.asm（同形状、8 值、无溢出）bad=0。已验证

- **R-4** [阻断] [既有] save-points.rkt:49-63
  - 结尾 load! 的判定是"每个出口块里最后一个 load!"；出口块里没有 load! 时只取全函数最后一个 load!。两条路径各自 `.restore all` 再汇到共享的 `ret` 块时，第一条路径的 `.restore all` 被当成中途恢复：不释放保存区、不还回溢出区，返回时 sp 少加 32；栈平衡检查没有警告。
  - 证据：T/T15.asm。第一条路径输出 `ldp x30, x19, [x29, #8]; ldr x29, [x29, #0]`，没有 sp 释放，然后落到 `ret`。HEAD exit 139；基点相同（基点按 `[sp, #8]` 存取）。已验证

- **R-5** [阻断] [既有] frame-pointer.rkt:31-33, :76-86, :100-107
  - "入口建帧"要求 `.save` 在入口块前 8 条、`mov x29, sp` 在前 16 条。`.save all` 之前有 8 条以上语句时判为未建帧；`fn-frame-pointer-reserved?` 只额外认 `.frame`，于是 x29 被分给虚拟寄存器，`.alloca` 尾声的 `mov sp, x29` 读到虚拟寄存器的值。
  - 证据：T/T18.asm，9 条 `add x.cN, x0, #N` 之后 `.save all; mov fp, sp; .alloca x9`。输出含 `ldp x29, x2, [x2, #144]`、`madd x3, x20, x19, x29`、`mov sp, x29`。HEAD exit 138；T/T18c.asm（7 条）bad=0/40000；基点上 T18 也是 exit 138。不带 `.alloca` 时 x29 由 `.save all` 存取，调用方不受影响，但帧链断。已验证

- **R-6** [阻断（ELF）] [既有; ef4cc0d3f9、b54d363dea 修得不全] abi-reads.rkt:57-60、liveness.rkt:62-68、memory-effects.rkt:68-74（contract-check 也不看尾调用，见 R-10）
  - "尾调用"只认无后缀的 `b`。`b.cond`/`cbz`/`cbnz`/`tbz`/`tbnz` 跳到另一个函数时不算尾调用：(a) 不读被调方的参数寄存器，已设好的参数被虚拟寄存器覆盖；(b) 写内存摘要不计条件尾调用，只经条件尾调用写内存的函数被记为 `'none`，重物化把装载挪到调用之后。
  - 证据 (a)：T/T7.asm，`add x1, x.a, #100; ... b.eq other`。输出 `add x1, x0, #100; mov x2, #7; mov x1, #9; ... b.eq other`。ELF 运行 `cf(5)=21`（应为 110），`cz(5)=5`（应为 110）。
  - 证据 (b)：T/T14.asm。`f: cbnz x1, w`，w 写 `[x0]`；`top` 里 `ldr x.v, [x.p]; bl f; bl f; str x.v, [x.o]`。输出把 `ldr x1, [x19]` 放到两次 `bl f` 之后，ELF 运行 `o=77`（应为 5）。
  - Mach-O 汇编器拒绝条件分支到外部符号，所以只影响 ELF；ELF 是默认输出语法。已验证

## 重要

- **R-7** [重要] [引入:9991dd161b] save-load.rkt:686 对 :775；docs/abi-contract.md §3
  - 同一事实两种算法：`.save all` 的收集（:686）按有效 ABI 的 `reg-callee-saved`（可分配 ∩ preserved）；显式列表检查（:775）按契约的 `preserved`。9991dd161b 把 wideargs 的 x19-x30 与 omul/osqr/oadd/osubp/oun/fieldadd/wideargs 的 v8-v15 改成"banned 且 preserved"：调用方从此把跨调用的值放进这些寄存器；被调方本身或手写指令改写它们时 `.save all` 不收 banned 的寄存器，因此不保存；显式列表却要求列出它们。
  - 证据：T/T2.asm：aapcs64 的 `top` 把 10 个值跨 `bl fw`；`fw`（abi=wideargs，`.save all`）调 omul 函数 `om`，om 合法改写 x19/x20。HEAD exit 139（x.p 在 x19 里被改）；9991dd161b^ bad=0/1000。T/T1.asm（probe）：`fw`（wideargs，调 naked 函数 h，h 改 x19/x20/v8）掩码 0x40403；`fo`（omul，`.save all` 加 `movi v8.16b`）掩码 0x40400；aapcs64 对照 `fa` 掩码 0。T/T1b.asm、T/T1c.asm：同样的函数改成显式 `.save fp, lr`，分别报"改写了 callee-saved 寄存器 ... x19, x20 ..."和"... v8"。已验证

- **R-8** [重要] [既有; 72f2b47f7b 修得不全] rewriter.rkt:770、:850-877；interference.rkt:104-107 加 pipeline.rkt:136
  - GPR 溢出临时寄存器 x16/x17（rewriter.rkt:770）；越界槽地址和可伸缩区基址也物化在 x16（:850-877）。72f2b47f7b 让 FPR 临时、谓词临时、NEON 落脚都避开契约 preserved 的寄存器，GPR 临时 x16/x17 没有跟上。契约保 x16/x17 时：有溢出就禁用 x16/x17，`reg-class-ban-reg` 同时把它们移出 preserved；`.save all` 按有效 ABI 收集，于是不存 x16/x17；溢出代码照写 x16/x17。
  - 证据：T/T3.asm，p16 与 bp16 各 32 值 `.save all`，用 `call16` 检查 x16/x17：fp16 changed=1，fbp16 changed=1。已验证

- **R-9** [重要] [引入:7bfb0b0be0] save-load.rkt:843-855、:99-105
  - 中途的 `.save/.restore` 在建帧点之后按 `[x29, #off − f]` 存取，不查立即数范围。建帧前用户 `sub sp` 较大时，stp/ldp 偏移越出 [-512, 504]。
  - 证据：T/T11.asm，`.save all; sub sp, sp, #1024; mov fp, sp; ... .save x2, x3`。输出 `stp x2, x3, [x29, #1040]`、`ldp x2, x3, [x29, #1040]`。llvm-mc 21（`-filetype=obj`）报 "index must be a multiple of 8 in range [-512, 504]"。父提交按 `[sp, #off]` 存取：在范围内，但地址错（R-9 原缺陷）。已验证

- **R-10** [重要] [引入:d499ee301d] contract-check.rkt:58
  - fixed（never-change）寄存器的被调方检查只看 `call-instruction?`，不看尾调用 `b`。omul 函数（x0 fixed）里 `b h`（h 为 aapcs64，写 x0）能通过；`bl h` 则报错。
  - 证据：T/T16.asm 只报第 12 行 `om2` 的 `bl h`；T/T16b.asm（只含 `om: b h`）rc=0。已验证

- **R-11** [重要] [既有] emit.rkt:609-660
  - `--cfi` 不处理 `addvl sp`。首个 `.save` 带 z/谓词时先 `addvl sp, sp, #-K`，再 `stp x29, x30, [sp, #-16]!`；之后输出 `.cfi_def_cfa w29, 16`，实际 CFA = x29 + 16 + K·VL；尾声 `ldp x29, x30, [sp], #16` 之后写 `.cfi_def_cfa sp, 0`，此时 sp 仍差 K·VL。2ac901177d 让 svepcs 一类契约的 `.save all` 也存 z/p，问题扩到 `.save all`。
  - 证据：T/T9.asm（`.save x29, x30, z8`）`--cfi` 输出 T/T9.s；基点 T/T9b.s 相同。CFA 规则错是静态已验证；对回溯/异常展开的影响是推断（未在 lan-150 做展开实验）。

- **R-12** [重要] [既有] sve-spill.rkt:63-69
  - 可伸缩溢出区里谓词槽排在全部 z 槽之下，偏移以 PL（VL/8）计。溢出的 z 达到 32 个、同时有一个谓词溢出时，谓词偏移 −(8·32+1) = −257，越出 [−256, 255]，报"可伸缩溢出槽过多"。
  - 证据：T/S1b.asm（svepcs，32 个 z 加 ptrue 跨 `bl g`）报 "p 槽偏移 -257"；T/S1.asm（31 个 z）能通过，并在 lan-150 上运行正确。合法输入被拒，但报错明确、可改写绕开，按重要。已验证

## 次要

- **R-13** [次要] [既有] interference.rkt:709：调用方一侧的谓词值一律按宽度 `'vl` 去查被调方的 saved-width，而谓词 saved-width 默认 64。svepcs 一类契约（preserved p4-p15）的被调方保住的谓词，在调用方一侧总被当成改写；被调方一侧 `.save all` 却整存谓词。只让分配偏保守，不产生错误代码。docs/abi-contract.md §1 没写谓词 saved-width 的含义。代码阅读，推断

- **R-14** [次要] [引入:72f2b47f7b] rewriter.rkt:536-540：`fpr-spill-temp-pool` 一律排除契约 preserved 的 v16-v31，函数有 `.save all`（会存这些临时寄存器）时也排除。keephi（v8-v31 preserved）下 `.save all` 加 FPR 溢出被拒。证据：T/T19.asm（keephi，`.save all; mov fp, sp`，40 个 q 值）报"v16-v31 里 ... 契约不要求保住的只有 0 个"。只影响保住全部 v16-v31 的自定义 ABI。已验证

- **R-15** [次要] [既有] save-load.rkt:753-807：显式列表检查把手写帧记录（`stp x29, x30, [sp, #-16]!; mov x29, sp` 与 `ldp x29, x30, [sp], #16`）当作改写 x29/x30。`stp x29, x30` 之后的 `.save x19, ..., x28` 被拒并要求把 x29、x30 加进列表；加进去就会存两次。证据：T/T8.asm 报"改写了 callee-saved 寄存器 x29, x30"。已验证

- **R-16** [次要] [S-7 未完成] 同一事实仍有多处各算，R-1 至 R-7、R-10 都出在这些分叉上：
  - (a) callee-saved 集合三种算法（R-7、R-8）：`.save all` 收集（有效 ABI 的可分配 ∩ preserved，save-load.rkt:686）；显式列表检查（契约 preserved，:775）；`.save/.restore all` 的活跃读写与 ret 读（契约的可分配 ∩ preserved，liveness.rkt:75-83）。
  - (b) 尾调用四处判定，规则各不相同，都不认条件分支（R-6、R-10）：abi-reads.rkt:57（无后缀 b、单操作数、零偏移、非本函数标号）；liveness.rkt:62-68（无后缀 b、非本函数标号）；memory-effects.rkt:68-74（无后缀 b、构建里的函数）；contract-check 不看。
  - (c) 建帧点四处判定（R-3、R-5）：fn-entry-frame-pointer?（8/16 窗口，不查先后）；entry-frame-setup-index（入口块内，无窗口）；save-points 的 frame-setup（首个 save! 之后的同一块）；verify-stack-balance 自己跟踪。
  - (d) 拆帧点（R-2）：frame-split 只认 `.restore` 指示；重写器还回溢出区时另认 `ldp x29, x30, [sp], #n` 和 `mov sp, fp`。
  - 代码阅读，推断

## 已核实成立的修复（抽查）

- R-5（df7368bc01）：T/V3.asm（`.save all; .frame`，30 值）基点 exit 139，HEAD bad=0/62000；`ASMP_SCHED=1` 下也是 bad=0/62000。
- R-7（9991dd161b）：T/V1.asm（`.save all` 加 `ld1 {v8.2d, v9.2d}`）在 9991dd161b^ 上 `d8=0x1 d9=0x3`，HEAD 上 `d8=0x1234 d9=0x5678`。
- U-2（ef4cc0d3f9）：T/V2.asm（ret 读 x0）基点 `r=105`，HEAD `r=42`。
- U-3/R-10 同块情形（ef4cc0d3f9）：T/T12.asm（26 值，`.restore all` 之后在同一块里使用）bad=0/54000，`ASMP_SCHED=1` 下相同。
- S-7 按契约整存 z/谓词（2ac901177d）：sve/S1.s。svepcs 契约，`.save all; mov fp, sp`，31 个 z 值和一个谓词跨 AAPCS64 调用 g；g 改写全部 z 的高位与 p0-p15。lan-150：VL=128 值 bad=0/400，VL=256 值 bad=0/800；z8-z23 全宽与 p4-p15 的保存检查两种 VL 下都是 0/200。
- U-6/V-2（c3493b06e5）：T/T13.asm 六种重叠形状（写回基址与传输寄存器经 mov 成为合并候选、ldp 写回、stxr 状态、ldp 后变址），分配结果寄存器各不相同，llvm-mc 21（`-filetype=obj`）全部接受。
- 调度：T/T17.asm 在 `ASMP_SCHED=1` 下 bl 前的参数设置没有被移到 bl 之后；T/T18c.asm 在 `ASMP_SCHED=1` 下 bad=0/40000。
- 测试套件：HEAD 拷贝树上 regalloc-spill-native、save-scalable、regalloc-roles-e2e、abi-infer、save-verify 五个文件 59 个测试全过。
