# 评审 2 · 读写角色/调度 (评审员回复整理; T = scratchpad/review2/roles/t/, run.sh/runb.sh = HEAD/基点汇编并运行)

17 条: 阻断 9、重要 5、次要 3。U-1..U-6、U-8..U-11 基点同样错 (既有); U-7 基点同源报错不出代码; U-12/U-13/U-15 为 R2-5/R2-4/R2-3 未修全。

## 阻断 (默认路径错误代码或汇编器拒)
- U-1 roles.rkt:119 只查顶层字面量 "/M", 嵌套 <ZM> 里的 /M 识别不到: movprfx_z_p_z_、brka_p_p_p_、brkb_p_p_p_ 漏记目的的读 (LLVM 21 有 tied)。T/mprfx.asm (z.d 与 z.t 同分 z1) bad=15/16; T/brka.asm bad=56/64 (流模式实测)。86 条 /m 变体对照只这 3 个缺读。修复时离线对照每个选择只取第一候选 (/Z) 所以漏。既有。
- U-2 semantic/util/use-def.rkt:311-338; liveness.rkt:64-79: ret 不读返回寄存器、bl/blr 不读参数寄存器、svc 不读系统调用寄存器 → mov x0 之后定义的虚拟寄存器被分到 x0。retval r=105 (应 42); blarg r=110304 (应 10304, .asmp.extern abi=aapcs64 同错); svc r=9 (EBADF)。既有。
- U-3 liveness.rkt:74-77 'all 只记写 x29/x30, 被恢复的 x19-x28、d8-d15 不在活跃分析, ret 处不算活跃。across.asm 跨 .restore all 的值分到 x19 返回调用者 x19; tail6.asm .restore all 后用 x19/x25 测得 x19=16。模型由 214a060c93 引入, 之前同样错。(= regalloc R-10)
- U-4 interference.rkt:274-288 有 save! 就按完整 ABI 分配, 显式保存表不扩展。explicit.asm (同文档示例) 用 x19 但序言尾声无 x19, 调用者 x19=6。既有。(= R-8)
- U-5 同 U-2; interference.rkt:281-284: b/br 尾调用出口不读 x30。tail5_26.asm `add x30, x0, #26 … b _sink` rc=138。既有。
- U-6 interference.rkt:430-455 独占存储 Ws 的 earlyclobber 未建模: LL/SC 循环输出 `stxr w3, x3, [x0]`, clang 拒, gas 警告 unpredictable。写回加载两个 def 同死可能同号 (推断)。既有。(= valid V-2)
- U-7 rewriter.rkt:703-735 溢出重写在 movprfx 与其后指令之间插 `ldr z16, [x29, #-1, MUL VL]`。mpx.asm (36 个 z 活) clang 拒 (unpredictable when following a movprfx)。基点同源报错不出代码。
- U-8 rewriter.rkt:462-474 collect-used-neon-regs 只看顶层 ast-reg、种类写死, 不含列表与 z。fsp.asm ld1 {v16,v17} 之后 v16 当溢出临时 bad=1; fsp2 (ldr q16) ok。既有。(= S-1 = R-1)
- U-9 remat-split.rkt:16-19, 91-110 重物化只要求基址不被重定义, 不查其间 store 与调用。remat.asm r=99 (应 5)。既有。(= R-13)

## 重要 (仅 ASMP_SCHED=1)
- U-10 schedule.rkt:287-301 .call 的 NZCV clobber 无到后续写者的 WAW; barrier-reads-flags? 只看紧随的屏障。nzcv-call: adds 提到 bl _clob 之前, nosched 111 ok, sched 110。既有。
- U-11 schedule.rkt:206-225; component/schedule.rkt:97-102 .call 节点不写被调方破坏的寄存器。callclob: mov x3/x4 提到 bl _clob3 之前, 得 27 (应 1046)。既有。
- U-12 effects.rkt:85 RCW 写 NZCV 只按组 ldst/rcw* 判, RCWCLR/SET/SWP 及 S/P/AL 变体在 ldst/memop、ldst/memop_128 组, 漏。rcw.asm cset 排到 rcwclr 之前 (LLVM: Defs=[NZCV])。R2-5 未修全。
- U-13 schedule.rkt:75-78 获取/释放/独占按助记符正则, 漏 LDAP (pair)、LSUI (ldatxr/stltxr/ldtxr/sttxr/ldtadd*/casalt/swptal)、LSFE (ldfadd*/stfadd*)。acq2.asm ldr 提到 ldap/ldatxr 之前。R2-4 未修全。
- U-14 component/schedule.rkt:69-84 MOPS P/M/E 三段之间可插无关指令 (mops.asm: cpyfm; mul; cpyfe)。后果推断 (Linux MOPS 异常处理要求三条连续)。

## 次要
- U-15 schedule.rkt:117-153 访问宽度低估 STZ2G (32)、ST64B/LD64B/ST64BV (64)。sz.asm。R2-3 未修全。
- U-16 roles.rkt:97-98、effects.rkt:74-80 MOPS 正则不含 setgo*: `setgop [x1]!, x2!` 的 x2 记成只读、NZCV 未建模 (只影响调度)。
- U-17 types.rkt:163-164 sp/zr 都映射 31, writes-special-reg? 把 `adds xzr`、`ldadd x1, xzr` 当写 SP 屏障 (只影响调度质量)。

## 已核对无问题
R2-1/R2-9 与 LLVM 21 对照: 3483 条各编码一条可比, 缺读/缺写只 BL/BLR 的 SP、ERETAA 的 LR (设计不取); xzr/sp 换 GPR 1514 条同; /m 变体只 U-1 三个; rktasm 多出的写只 SYSL Xt (LLVM 记录如此)。虚拟寄存器在编号受限位置 25 种都匹配 MRS; custom-aliases 角色正确。调度 R2-2、R2-3 (stp q/列表区间)、R2-4 基础 ISA、R2-5 MOPS/FJCVTZS、R2-6 FFR、R2-7 movprfx、R2-8 .call ZA/FFR、R2-10/11/12 正确; 无 save! 时 x30 全函数禁用。测试 schedule-order-e2e 7/7、regalloc-roles-e2e、use-def 12/12。
