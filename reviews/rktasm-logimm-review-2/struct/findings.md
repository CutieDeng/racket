# 评审 2 · 结构/测试/文档/提交 (评审员回复原文整理; SP = scratchpad/review2/struct/)

共 17 条: 阻断 2、重要 3、次要 12。

## 阻断
- S-1 rewriter.rkt:462-475 collect-used-neon-regs 用 (memq kind '(v q d s h b)) 自写种类表漏 z; 用于 fpr-spill-temp-pool(:536) 与无帧 GPR→NEON 落脚(:295)。复现 SP/head/.../test/zz-zphys.rkt: mov z16.d,#1 + 40 个 q 值, 输出 ldr q16 ×11 后 st1d {z16.d}; 物理 v16 时临时取 q18。zz-gneon.rkt: 物理 z16/z17 时落脚 d16–d26。fbec410b21 同 (既有)。已验证(输出层), 未运行。
- S-2 interference.rkt:700 只算 'gpr clobber; component/regalloc/allocator.rkt:314 非 gpr 退回调用方 callee-saved; abi.rktd:32 aapcs64 fpr preserved #xFF00 (整寄存器)。q 值跨外部调用放 v8/v9, 被调方合法清 v8.d[1]/v9.d[1] → 本机运行错 (SP/qcall/)。既有。已验证。

## 重要
- S-3 structure-test util 纯度检查: 29 个违规变体漏 28 (辅助函数返回 make-hash、for/vector、hash-copy、#:mutable 结构、mutable-set、宏展开 set!、set!-values、write-string、(apply printf)、module+ main 输出、sleep、monotonic 时钟、random-seed、log-message、delete-directory/files、system/exit-code、make-temporary-file、read-line、putenv、exit-handler、eval、经 lib/ 传递到 wiring)。SP/run-probes.sh、probe-results.txt。当前树无实例 (expand-scan)。已验证。
- S-4 register-class-matrix-test / 51328fb1de: clang 收 casp x4,x5,x4,x5 与 str q16,[x29,#-16]; fbec410b21 (z 按 q 溢出) 上 "SVE z" 用例照过; 去掉 clang 结果相同。提交说明夸大。已验证。
- S-5 本轮往组件里加了纯逻辑: semantic/component/use-def.rkt:114-140 complete-use-def/positional-roles (214a060c93)、syntax/component/validator.rkt:271 no-syntax-message、component/regalloc/allocator.rkt:272 group-member?、component/pipeline.rkt run-regalloc-pipeline +45 行重着色 (117→160 行)。推断 (P2b 规则)。

## 次要
- S-6 4 个测试 clang-accepts? 为 (or (not clang) …) 无 clang 静默通过。
- S-7 其他种类分派/else: syntax/util/validator.rkt:329-335 reg-kind->field-name [else "Rn"]; syntax/util/diagnose.rkt:275-281 同名不同映射; compute-spill-slots、debug-ref-byte-size [else 8]; 无机器检查强制 register-kind-file。
- S-8 R4-4 未完: driver 生成器 20 处字符串旧路径 (racket syntax/gen-cached.rkt…)、7 个数据文件头。893fbf9160 说明与实测不符。
- S-9 R4-7 未完: util 53 个单行转发 32 个 >100 列 (最长 154, validator.rkt:835); grammar/util/use-def.rkt:124-125 本轮新加 152 列; 34 个文件头旧路径 (SP/stale-headers.txt)。
- S-10 数字复现不出: 0d6024c763 "7 个修复前错 4 个" 实测 7/7; 5faa8002cf/§12 "新增 551 个 sysreg" 实测新增 839、删 0, Apple clang 认 455; design-structure §5.1 "77 个文件 require wiring" 实测 85。
- S-11 提交类型与内容: ac555a46b1 REFACTOR 改了 sysreg 报错文本; d2c38fe638 FEAT 夹带 adrp→@PAGE 修复; e8cacf1898 FIX 夹带 managed-reg-kinds 合并与删未用函数; 12e9163fab +1090 行约 10 项修复+2 子系统。格式全合规。
- S-12 sve-runtime-test 在 macOS 跳过记作通过; 内核一个 VL 都不接受时空过 (推断)。没有平台两类原生测试都跑。
- S-13 structure-test: with-output-to-string 里 display 误报; for 里 check-false 只报第一个违规。
- S-14 重复: absent 哨兵+转发 3 份; 测试里 clang-accepts?/assemble-gnu ≥5 份 (-march 不一致); 未用 provide abi-unpreserved、mnemonic-syntaxes。
- S-15 矩阵测试 SVE 用例与 regalloc-roles-e2e 同形状且判据更弱; sve-runtime-test 第三份。
- S-16 超长函数变长: rewrite-with-spill 171→236、rewrite-function 102→161、run-regalloc-pipeline 117→160、value-rule 104→160、register-number-violations 136。
- S-17 文档与 20+ 提交说明引用 reviews/rktasm-logimm-review-1.md, 它不在本仓库 (另一工作树, 未跟踪)。

## 已核对无问题
structure-test HEAD 12/12; 无 dynamic-require; 16 个接口参数都装; wiring 分离 (R4-2 x86-as 10 模块 0.05–0.06 s); R4-1、R4-6 完成; e9e15a01f4 只改格式; 回退修复后测试失败: 1b66b06037、949b9eab48、cb91419d0c、ceb10f42ba、a02213e893、93002a1ead、af47d17eb5、0d6024c763 (7/7)、bb9e19d06a (4/5、矩阵 1/3); 41 种 ELF 重定位、828、C 组用例 44 收/37 拒、symbol-expression 9 例可复现。
未做: 全套件、lan-150、GNU as 相关数字。
