# 评审 2 · 分配/溢出/ABI (评审员回复整理; T = scratchpad/review2/regalloc/t/, SVE 用例 T/sve/)

20 条: 阻断 14、重要 4、次要 2。阻断项都有实测 (本机 Apple M 或 lan-150 SVE 运行错或崩)。
复现: T/as.sh X.asm X.s (HEAD 导出 regalloc/src/, --apple --default-abi aapcs64); 基点 T/as-base.sh (e3722c3669); clang -O1 hX.c X.s; SVE 在 lan-150 /tmp/review2-regalloc/sve/ gcc -march=armv8.2-a+sve, VL 128/256。

## 阻断
- R-1 rewriter.rkt:462-476 collect-used-neon-regs 只看 ast-reg 且种类限 v q d s h b, 不进 ast-reglist、不认 z → 物理 v16-v31 被选作 FPR 溢出临时/NEON 落脚。A.asm (ld1 {v16.4s} 活着) 4000/4000; H.asm (无帧) 8000/8000; lan-150 s1 (ldr z16) 200/200。对照 A2 普通 ldr q16 0 错。既有。
- R-2 allocator.rkt:505-573 assign-group-colors 不看 live-across-call/clobber 并集。B.asm fgroup (ld1 {v0,v1}; bl g; st1) 1000/1000; C.asm fc (casp x6,x7…; bl g2) 1000/1000。FPR 列表既有; CASP 为 R1-11 打开的新路径。
- R-3 abi.rktd fpr preserved #xFF00; allocator.rkt:596-601: 跨调用 q/z 值放 v8-v15, AAPCS64 只保低 64 位。B.asm fq 1000/1000; lan-150 s3 (z 放 z8) 200/200。既有。
- R-4 interference.rkt:684-711 (:703 只 GPR); allocator.rkt:314-322: FPR/谓词跨调用不走 call-clobbers, 不看被调方声明 ABI。C.asm fd (aapcs64 调 naked h 写 v8, 值放 d8) 1000/1000; 同函数 .save all 却按 naked 存了 q8-q15。既有。
- R-5 **回归** interference.rkt:142-153 fn-establishes-frame-pointer? 不认 .frame (rewriter.rkt:44 认, cb91419d0c): .frame 函数 x29 可分配而溢出槽按 x29 寻址。E26/E30 exit 139, 对照 mov fp,sp 0 错, 基点 0 错; lan-150 f1 SIGSEGV。AL.asm (.frame+.alloca 无溢出) exit 138 基点同 (既有部分)。
- R-6 rewriter.rkt:842-865 with-load-addr-gpr、:945-952 free-addr; pipeline.rkt:216-220: omul 一类 x16/x17 可分配时, 只有 FPR/z 溢出不禁 x16/x17, 越界槽地址/SVE 基址物化进 x16 覆盖分到 x16 的值。F.asm (genF.rkt 50 24) gpr bad=1000/24000。新路径 (基点内部错误)。
- R-7 save-load.rkt:780-795 extract-physical-callee-saved; :191 sve-z 收集只在 sve 配置下: .save all 漏存只经列表或以 z 写出的 v8-v15。G2.asm (ld1 {v8.2d,v9.2d}) 调用后 d8=0x1、d9=0x3; lan-150 s2 (ldr z8) d8 被改。既有。
- R-8 interference.rkt:274-275 有任意 save! 就放开全部 callee-saved。J.asm (.save fp, lr, 26 值) csave.s 测 x19-x28 全改 (掩码 0x3ff); 对照 .save all 0。K.asm = 现有测试 fpr-source n=40 "fp, lr": d8-d15 全改 (0x3fc00)。既有。
- R-9 save-load 非首个 save!/load! 按 [sp,#off] 存取; rewriter.rkt:692-697 每个 load! 前都插 add sp,#S: 中途 .save/.restore 存进溢出区且 sp 多还一次。I.asm exit 138 (基点 139)。既有。
- R-10 liveness.rkt:64-80 (load! all 只记写 x29/x30): .restore all 之后读值。Y.asm 100/100; X.asm (ldp x29,x30 后 ldr x16,[x29,#-8]) 2000/2000。既有。
- R-11 rewriter.rkt:44-102 (mov fp,sp 只要在前 10 条)、:680-687: mov fp,sp 之前的溢出代码用调用方 x29。W.asm exit 139 (基点 139)。既有。
- R-12 rewriter.rkt:413-432 user-fp-local-depth: 计算出的 fp 指针、[x29,#-1,mul vl] 不计入用户局部量。T.asm exit 139; lan-150 f3 用户 z 局部量与 z 槽 0 同址 200/200。既有 (R5-6 修复不完整)。
- R-13 remat-split.rkt:91-110 (pipeline.rkt:150 默认): 把 ldr 拆到使用点重载, 不查中间 store 与被调方写。L.asm 1000/1000。既有。
- R-14 call-clobbers.rkt:41-48 未声明 ABI 的外部/间接调用按调用方 ABI 算; docs/gnu-frontend-syntax.md:134 写按 AAPCS64。Z.asm (abi=fieldadd 指针放 x4 跨 bl clob 写 x0-x15) exit 139 (基点同)。既有, e257f8b182 写成了统一规则。

## 重要
- R-15 abi.rktd:45-50 leaf ABI 既不禁也不存 x29。R.asm (17 值) ldr x29,[x0,#8], x29 被改。既有。
- R-16 save-load.rkt:893-899 .frame 不查 x29 是否已保存。M.asm (.save x19 + .frame) x29 被改。既有。
- R-17 interference.rkt:529-556 同一成员建多个组, 后着色覆盖先前颜色; rewriter.rkt:740 复查只看 register-constraints/cached, 列表连续性不在其中 (st1 {v.b, v.c} 返回 ())。O.asm 输出 st1 { v1.16b, v3.16b } clang 拒。既有。
- R-20 单一来源还有 5 处各算 (R-1/4/5/7/10 共同根因): collect-used-neon-regs 自带种类表不进列表 vs physical-reg-numbers 进列表; extract-physical-callee-saved 不进列表; 帧判定两份 (窗口 8/16 vs 5/10, .frame 只在 rewriter); 跨调用改写集 GPR 走 call-clobbers 而 FPR/谓词走调用方 callee-saved; load! all 写集活跃分析 {x29,x30} vs 展开 all-expansion。推断。

## 次要
- R-18 rewriter.rkt:325-345 'neon-regs 策略只数 GPR 溢出, FPR 溢出在 :891 查 neon-spill-map 得 #f → U.asm 内部错误 match*: no matching clause for '(d #f)。既有。应改为 "须建立帧"。
- R-19 .save/.restore 写虚拟寄存器: (a) 溢出轮不替换指示里的虚拟寄存器 (rewriter.rkt:698-700), AB24/AA34 报 "溢出迭代次数超过限制 (10)"; (b) save-load.rkt:369 用 arm64-abi 把颜色转寄存器号而分配用有效 ABI (推断)。

## 已核对无问题
现有 regalloc-spill-native/save-scalable/matrix 测试 10 个全过; A2 物理 q16 普通操作数被避开; MX 两出口+blr+30 值 0/60000 掩码 0; MS mov sp,fp 拆帧 0 错; N .restore all; b g 尾调用 0/100; E30m mov fp,sp 0 错; S 用户局部量 fp-4096 不重叠; lan-150 f2 手写序言+z 溢出 VL128/256 0 错; z 溢出本身 0 错; V MUL .H Vm 34 路压力分到 v14。
代码阅读: 可伸缩溢出区与 save 可伸缩区布局一致; 谓词临时池正确; 调用判定共用 call-instruction?; abi-infer 不参与分配。

## 待决 (评审员提出)
1. R-8 显式 .save 列表 = 只放开列表里的寄存器, 还是列表覆盖不了分配结果就报错? 现有测试 ".save fp, lr" 用例要跟着改。
2. R-14 改成 AAPCS64 改写集, 还是改文档?
3. R-3 v8-v15 是否按只保低 64 位建模?
4. R-13 split-remat-loads 加访存依赖检查, 还是默认关闭?
