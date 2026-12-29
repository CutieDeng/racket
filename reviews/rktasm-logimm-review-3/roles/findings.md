# 评审 3 · U 读写角色、分支与调度

（子代理以文本返回，主持人照原样存档。）

目录 `review3/roles/`（下称 R3U）。`t/` 放复现程序，`base/` 是基点 322f40aa8a 的副本，`head/` 是 HEAD 435bc0f5de 的副本，`patched/` 是 HEAD 加一处实验改动的副本（见 U-4）。凡写"基点同样"的都在 `base/` 上实测过。worktree 没有改动；评审员副本的编译产物由 Racket 写进了 `~/Library/Caches/Racket/compiled/private/tmp/...`，不在 scratch 目录下。

条数：9 条，阻断 3、重要 3、次要 3。

## 阻断（默认路径生成错误代码）

- **U-1 [阻断] [既有；ef4cc0d3f9 修 U-5 时漏了同类形状]** pipeline/util/regalloc/abi-reads.rkt:57、liveness.rkt:59-66、semantic/util/control-flow.rkt:921-930
  - 条件尾调用（`b.<cond>`、`bc.<cond>`、`cbz/cbnz`、`tbz/tbnz`、`CB<cc>` 跳到别的函数）不读被调方参数寄存器、x30 和 `.save` 保存的寄存器。abi-reads 只认无后缀的 `b`；CFG 对目标不在本函数的条件分支只连落空边。`b.al ext`/`b.nv ext` 也不算尾调用，而且没有后继（t/bal.asm 输出 `mov x0, #42; ldr x0, [x2]; …; b.al ext`）。
  - 证据：t/ctail2.asm 输出 `mov x0, #42; ldr x0, [x2]; cbz x1, _other`。ELF 在 docker 里链接运行（drun.sh t/ctail3.elf.s t/ctail_main.c）得 taken=1001，应为 43。t/ct_*.asm 五种条件形式都把 `ldr x.t` 分到 x0，对照无条件 `b ext` 分到 x8。基点输出相同。已验证

- **U-2 [阻断] [既有]** control-flow.rkt:912-919（无条件间接跳转无后继）、codegen/util/emit.rkt:1606-1618
  - 函数内跳转表（`adr x.t, Ltab; add x.t, x.t, x2, lsl #2; br x.t; Ltab: b Lc0; b Lc1; Lc0: …`）：`br` 没有后继，表和各分支块在 CFG 里不可达：只在分支块里用的 x.v 在 `br` 之前被当成死值，x.v 与 x.t 都分到 x9；输出时 `b Lc0`、`b Lc1` 两条表项被删掉，表的布局变了。abi-reads.rkt:14 的注释写了"或跳转表"，但实际只加了 ABI 读。
  - 证据：t/jt.asm，本机运行 t/jt.bin 得 r0=4329964833、r1=0，应为 1001、1002。基点同样把 x.v、x.t 分到同一寄存器，另外还报未定义标号。已验证

- **U-3 [阻断] [既有；评审 2 U-2 只修了 svc]** abi-reads.rkt:26-27、61-62
  - `smc`/`hvc` 不读 SMCCC 参数（x0–x7/x17），也不写结果寄存器。
  - 证据：t/sc_smc.asm、t/sc_hvc.asm 输出 `mov x0, #64; mov x1, #7; ldr x1, [x2]; ldr x0, [x3]; smc #0; add x0, x1, x0`。同一程序换成 `svc` 时分到 x10/x9，正确。基点相同。只出现在 EL1/EL2 代码里，用户态无法运行。已验证（按输出）

## 重要

- **U-4 [重要] [既有]** pipeline/util/schedule.rkt:336-345
  - 装载连到最近一个可能别名的存储就停。别名不传递：S0=[x0,#0] 与 S1=[x0,#16] 之间没有边，未知地址的装载 L=[x1] 只依赖 S1，可以排到 S0 之前。
  - 证据：t/memtr.asm（x1==x0）在 ASMP_SCHED=1 下得 r=1，应为 625；不调度时 625。基点同样得 1。docs/operation-scheduler-spec.md:264、288 把"load 依赖最近 store"写成了设计。
  - 实验：`patched/` 里改成"连全部可能别名的存储"后 memtr 正确。dynamic-huffman-reference-test 在 ASMP_SCHED=1 下 HEAD 与 patched 都是 31/31，这个测试看不出差别。已验证

- **U-5 [重要] [既有]** schedule.rkt:109-114、427-434（`ins-memory-class` 无编码时按助记符表判）、525-545（`compute-pure-callees`）
  - SVE/SME 字节访存写明 `lsl #0`/`uxtw #0`/`sxtw #0` 时匹配不到 MRS 编码，访存类别落成 `'none`，调度器可以任意换序。涉及 `st1b`/`ld1sb`/`ldff1b`/`ldnt1b`/`st2b`，以及 `ld1b`/`st1b {za0h.b[w12,0]}`。llvm-mc 21、GNU as 2.42、rktasm 都接受这种写法（t/ext0.s、t/ext0.out.s）。对照：重物化（memory-effects.rkt:41-42）在无编码时按"会写"保守处理。
  - 证据：t/lsl0.asm 在流模式下运行，ASMP_SCHED=1 把 `ldrb` 排到 `st1b … lsl #0` 之前，得 r=16，应为 194481；基点同样。已验证。纯函数判定那部分是推断。

- **U-6 [重要] [既有]** grammar/util/roles.rkt:84-88、132-138
  - `movt <Xt>, zt0[<offs>]` 的 Xt 是写，却被记成读。LLVM 21 的 MOVT_XTI 把它记为 outs `$Rt`（extra3.llvm.tsv）。后果：虚拟寄存器写法 `movt x.t, zt0[0]` 被报"使用却无定义"而拒收（t/movt2.asm）；ASMP_SCHED=1 下 `add x4, x3, #1` 被排到 `movt x3, zt0[0]` 之前（t/movt4.sched.s）。
  - 本机 M5 不实现 MOVT（SIGILL），按输出和 LLVM 记录判定。评审 2 漏掉它，是因为样本行用的偏移不是 8 的倍数，LLVM 报错后被跳过。基点同样。已验证（按输出）

## 次要

- **U-7 [次要] [既有]** docs/operation-scheduler-spec.md §10（:259-310）仍写"md5 200000/200000 失配"、"deflate 5/31 失配，根因待查"、"默认关闭"，与 HEAD 实测不符：md5_blocks.asm 在 ASMP_SCHED=1 下（与不调度相比 1276 行差异）对拍 0/200000，MD5("abc") PASS（md5/run.sh）；dynamic-huffman 在 ASMP_SCHED=1 下 31/31（dh-sched-head.log）。已验证
- **U-8 [次要] [既有]** semantic/util/use-def.rkt:218-236 的后备判定：无编码匹配的 `ld1b {za0h.b[w12, 0]}, p0/z, [x0, x1, lsl #0]` 把切片下标 w12 记成写；不写 `lsl #0` 时是读。未观察到错误输出（t/za12.asm 运行正确，虚拟寄存器不能写在下标位置）。是 U-5 同一根因在角色上的表现。推断
- **U-9 [次要] [既有]** `drps` 不在分支表里（LLVM 记为 isReturn/isBarrier）；`udf`（reserved/perm_undef 组）不是调度屏障（LLVM 记为 hasSideEffects）。证据：cmpeff.out。推断

## 已核实成立的修复（抽查）

- fe11f49601：MRS 里用 ZM 规则的编码只有 movprfx_z_p_z_、brka_p_p_p_、brkb_p_p_p_ 三个；产出 "M" 的规则只有 ZM_M；写死 "/M" 的编码 279 个（zm.rkt、zm2.rkt）。sve-streaming-native-test：HEAD 1/1；拷到基点副本运行，movprfx 用例失败。
- 117425c757：本机 ASMP_SCHED=1 运行：HEAD 上 U-10 探针 111、U-11 探针 1046；基点上 110、7。提交说明里"父提交得 27"在基点上得 7（基点不是父提交，不算矛盾）。
- 931cbf1344：64 个 RCW 编码全部写 NZCV；ldst/memcms|memset 组 132 个助记符全部被认作 MOPS（cnt.rkt）。
- 5eb03939e3：在 1650 个助记符上新正则匹配 286 个，覆盖旧正则的全部 220 个。
- 3a88cb78f3：新增 55 条，CB<cc> 的十个条件与 clang 21 接受的集合相同。SVE 条件别名（b.none/any/…）、大写写法 B.EQ/BC.EQ/CBEQ/CBHEQ/TBZ/CBNZ，目标处的值都不被覆盖（t/cc_*、t/uc_*）。`label+addend` 形式的分支改写成合成标号，分配一致（t/addend.asm）。
- 效应与角色对照 LLVM 21：效应对照 3873 行，非屏障指令的 NZCV/FFR/ZA/访存没有缺漏（cmpeff.out）。角色在 HEAD 重跑 3474 行，只剩评审 2 已说明的 BLR* 的 SP、ERETAA/ERETAB 的 LR。补测 100 行，新增差异只有 U-6。PAuth_LR 的 11 条隐式读写与 LLVM 逐条相同。
- 测试：HEAD 副本上 branch-info 5/5、use-def 12/12、regalloc-roles-e2e 9/9、schedule-review2 10/10、schedule-order-e2e 7/7。
