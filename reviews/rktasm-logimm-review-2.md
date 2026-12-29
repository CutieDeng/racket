# rktasm fix/rktasm-logical-imm 评审 2（2026-11-10）

范围：评审 1 之后的 26 个提交 `e3722c3669..322f40aa8a`（worktree `/Users/cutiedeng/Y2026/M11/D02/racket-fix-rktasm-logimm`）。5 个评审员并行、只读，各管一个维度：校验与 MRS 语法（V）、寄存器分配/溢出/ABI（R）、前端与重定位输出（F）、读写角色与调度（U）、结构/测试/文档/提交（S）。各维度原文：`rktasm-logimm-review-2/{valid,regalloc,front,roles,struct}/findings.md`（与本报告同目录）。复现文件（各维度目录下的 `t/`、`emit/` 等，共约 280MB，大部分是 rktasm 源码树的导出副本与 LLVM 表）在会话临时目录 scratchpad，未入库也不保留；findings.md 里的 `scratchpad/review2/...` 路径是评审时的记录。

## 1. 结论与数字

- 原始 100 条（V 25、R 20、F 21、U 17、S 17），去重后 92 条。
- **本分支提交引入或新打开的缺陷 17 条**（§2），其中阻断 6 条：`.frame` 回归（R-5）、重定位位置表方法错（V-6）、符号表达式改写不看段切换（F-2）、omul 下只有 FPR/z 溢出时 x16 被占（R-6）、CASP 组跨调用（R-2 的 CASP 部分）、整数 PC 偏移与 `.+N` 同类却不改写（V-1）。
- **基点 e3722c3669 就存在的缺陷 75 条**（§3），其中生成错误代码的约 30 条；影响面最大的是：返回/调用/系统调用/尾调用不读 ABI 寄存器（U-2/U-5）、`.restore all` 的活跃分析（U-3）、显式 `.save` 列表放开全部被调者保存寄存器（U-4）、`collect-used-neon-regs` 漏列表与 z（U-8）、FPR/谓词跨调用不看被调方 ABI 且把 v8–v15 当整寄存器保存（R-3/R-4）、重物化不查其间的 store 与调用（U-9）、函数内数据指示被丢（F-16/F-17）。
- 评审 1 的条目：C 组 82 行复测 0 不一致；R2-1…R2-12、R3-6/8/9/10、R4-1/2/6 确认已修；R2-3/R2-4/R2-5 未修全（U-15/U-13/U-12），R4-4/R4-7 未做完（S-8/S-9），R4-5 再次出现（S-11）。
- **主持人抽查**（当前 HEAD 复现）：U-2（`mov x0, x1` 后 `x.t` 分到 x0，返回值被覆盖）、R-5（`.frame` 函数 `ldp x30, x29, [x0]` 与 `str x16, [x29, #-16]` 并存）、V-6（`ldr w0, [x1, :got_lo12:sym]` 无 `-filetype=obj` 时 llvm-mc 收，加上报 "not supported in LP64"）、V-10（`bic x0, x1, #0xff`、`uxtw x0, w1` 被拒）——四条全部复现。

## 2. 本分支引入或新打开的缺陷

| 编号 | 严重度 | 位置 | 缺陷 | 证据 |
|---|---|---|---|---|
| R-5 | 阻断（回归，cb91419d0c） | interference.rkt:142-153 | 干涉图的建帧判定不认 `.frame`，x29 仍可分配；溢出槽按 x29 寻址 | E26/E30 exit 139，基点 0 错；lan-150 f1 SIGSEGV |
| V-6 | 阻断（方法错，d2c38fe638） | check.rkt:286-303 | `got_lo12`/`gotpage_lo15`/`gottprel_lo12`/`tlsdesc_lo12` 只能用于 8 字节访问，表里放到全部宽度；根因是对拍未加 `-filetype=obj`，fixup 阶段的错误没看到。828 行对拍与 C 组 `cache.tsv` 同法 | 52 行；`ldr w0, [x1, :got_lo12:sym]` |
| V-10 | 重要（回归，5faa8002cf） | validator.rkt:255-259 | no-syntax 改拒后 183 行原先能汇编的写法被拒：`bic x0, x1, #0xff`（custom-aliases 写明支持）、`uxtw x0, w1`、`fsub z0.d, p0/m, z0.d, #1`、`cmeq d20, d21, #0x0`、`dup z31.d, sp`、`rdvl xzr, #-1`、`whilelo {p14.h, p15.h}, xzr, xzr` | valid/misrej.base.txt |
| F-2 | 阻断（d2c38fe638） | local-refs.rkt:120-131、148/189 | 函数范围不看段切换：GNU 风格函数（没用 .size 收尾）中途切到 .rodata 定义 `tbl:`，`tbl+8` 被改写到代码上，表从输出消失 | 本机运行返回指令编码 0xd65f03c0…，clang 直接汇编同源返回 28 |
| F-3 | 重要（d2c38fe638） | local-refs.rkt:189 | `label+N` 不检查标号到首条指令之间的 .word/.p2align/.save/.inline/.call/.section；`.-N` 方向检查了 | front/t/t1* |
| F-4 | 重要（d2c38fe638） | emit.rkt:708-722 | Apple 负加数（`@PAGE-N`、`@PAGEOFF-N`、`b sym-N`）clang 汇编过、ld 全拒；≥2^23 clang 报 addend too big 无行号。文档的 "汇编得过" 只验证了汇编 | front/t/run1/ |
| V-1 | 阻断（与本分支设计同类） | check.rkt:183-192；local-refs.rkt | 整数 PC 偏移 `cbz x0, #8` 校验过且不改写，插入溢出装载后跳错 | `#8` 版 bad=100/200，`.+8` 版 0 |
| R-6 | 阻断（新路径） | rewriter.rkt:842-865、945-952；pipeline.rkt:216-220 | omul 一类 x16/x17 可分配的 ABI，只有 FPR/z 溢出时不禁用 x16/x17，越界槽地址与 SVE 基址物化进 x16，覆盖分到 x16 的值 | F.asm bad=1000/24000 |
| R-2（CASP） | 阻断（R1-11 打开的路径） | allocator.rkt:505-573 | 组着色不看跨调用；CASP 对跨 `bl` | C.asm fc 1000/1000（FPR 列表部分为既有） |
| F-1 | 阻断（既有缺陷，数字标号使其易触发） | gnu-parser.rkt:152 | `.quad 2f+8` 被 string->number 读成 2.0e8，输出 `.8byte 200000000.0`；llvm-mc 静默按 double 位模式汇编 | front/t/t38.asm |
| F-5…F-15 | 次要 | 前端/输出 | `sym@PAGE` 用在 ldr/adr/b 时校验通过、ELF 输出丢重定位；`adrp x0, .`/`1f` 不得 PAGE；Apple 移位前不写 `#`；Apple 预检只管加数（`@GOTPAGE` 进 LDR 字面量等）；合成名 `__asmp_at<k>` 未保留，与用户标号同名时目标静默改变；引号名边界（`bl "x0"`、含 `[]{}!`）；`bl math.add-1` 的 `-1` 读成加数；gnu-writer 不能往返 adrp/数字标号/`.`；报错显示合成名、`.word` 说成 `.byte4`、内部 `x` 前缀泄漏；Apple 输出阶段报错无行号；`ld2 {v0.S, V1.s}[1]` | front/findings.md |
| V-12、V-14 | 次要（5faa8002cf、ceb10f42ba） | normalize.rkt:82、59-74 | `#+` 改写套到浮点（`fmov d0, #+1.0` clang 拒）；`:lo12_nc:`/`:got_lo12_nc:` 两个汇编器都拒，rktasm 收并输出成 `:lo12:` | valid/findings.md |
| S-4 | 重要（51328fb1de） | register-class-matrix-test | 提交说 clang 拒各缺陷形状，但 clang 收 `casp x4,x5,x4,x5` 与 `str q16,[x29,#-16]`；z 按 q 溢出的旧提交上该测试照过，判据从未起作用 | struct/old-matrix.log |
| S-10、S-11、S-12、S-14、S-15、S-16 | 次要 | 测试/提交 | 提交说明数字复现不出（0d6024c763 "7 个修复前错 4 个" 实测 7/7；§12 "新增 551 个系统寄存器" 实测 839；"77 个文件" 实测 85）；提交类型夹带（ac555a46b1、d2c38fe638、e8cacf1898、12e9163fab 一次 +1090 行）；sve-runtime-test 在 macOS 跳过记作通过；测试辅助函数复制 ≥5 份；超长函数继续变长 | struct/findings.md |

## 3. 基点就存在的缺陷（按影响）

### 3.1 生成错误代码（默认路径，不需 ASMP_SCHED）

| 编号（合并） | 位置 | 缺陷 | 证据 |
|---|---|---|---|
| U-2、U-5 | semantic/util/use-def.rkt:311-338；liveness.rkt:64-79；interference.rkt:281-284 | `ret` 不读返回寄存器，`bl/blr` 不读参数寄存器，`svc` 不读系统调用寄存器，尾调用 `b/br` 不读 x30 | retval r=105（应 42）；blarg 110304（应 10304）；svc EBADF；tail5_26 rc=138 |
| U-1 | roles.rkt:119 | 嵌套 `<ZM>` 里的 `/M` 识别不到：`movprfx Zd, Pg/M, Zn`、`brka/brkb Pd, Pg/M, Pn` 的目的漏记读 | 流模式实测 15/16、56/64 通道错 |
| U-3（= R-10） | liveness.rkt:64-80 | `load! all` 只记写 x29/x30；跨 `.restore all` 的值、恢复后使用 | across、tail6、Y 100/100、X 2000/2000 |
| U-4（= R-8） | interference.rkt:274-288 | 有任意 `save!` 就按完整 ABI 放开被调者保存寄存器，显式列表（`.save fp, lr`，文档示例写法）不扩展 | 调用者 x19–x28 被改（掩码 0x3ff）；现有测试 `fpr-source n=40 "fp, lr"` 改了 d8–d15 |
| U-8（= R-1 = S-1） | rewriter.rkt:462-476 | `collect-used-neon-regs` 只看顶层 ast-reg 且种类写死，不进寄存器列表、不认 z；物理 v16–v31 被选作 FPR 溢出临时/NEON 落脚 | A 4000/4000、H 8000/8000、lan-150 s1 200/200 |
| R-3（≈ S-2） | abi.rktd fpr preserved；allocator.rkt:596-601 | 跨调用的 q/z 值放进 v8–v15，AAPCS64 只保低 64 位 | B fq 1000/1000；lan-150 s3 200/200；qcall 本机 |
| R-4 | interference.rkt:684-711；allocator.rkt:314-322 | FPR/谓词跨调用不走 call-clobbers、不看被调方声明 ABI | C fd 1000/1000 |
| R-7 | save-load.rkt:780-795、191 | `.save all` 漏存只经列表或以 z 写出的 v8–v15 | G2；lan-150 s2 |
| U-9（= R-13） | remat-split.rkt:91-110 | 把装载拆到使用点重载，不查其间的 store 与调用 | L 1000/1000；remat r=99 |
| U-6（= V-2）、V-3 | interference.rkt:430-455；check.rkt:109-158、523 | STXR/STXP 状态寄存器与传送/基址同号；LD64B/ST64B 的 Xt 偶数且占 8 个——对虚拟寄存器都不生效 | `stxr w3, x3, [x0]` clang 拒、gas 警告；`ld64b x1` clang 拒；`ld64b x0` 写掉活的 x1/x2 |
| U-7 | rewriter.rkt:703-735 | 溢出重写在 movprfx 与其后指令之间插装载 | clang 拒（unpredictable after movprfx） |
| R-9 | save-load；rewriter.rkt:692-697 | 中途 `.save/.restore` 存进溢出区且 sp 多还一次 | I exit 138 |
| R-11 | rewriter.rkt:44-102、680-687 | `mov fp, sp` 之前的溢出代码用调用方的 x29 | W exit 139 |
| R-12 | rewriter.rkt:413-432 | 计算出的 fp 指针、`[x29, #-k, mul vl]` 不计入用户局部量深度（R5-6 修复不完整） | T exit 139；lan-150 f3 200/200 |
| R-14 | call-clobbers.rkt:41-48 | 未声明 ABI 的外部/间接调用按调用方 ABI 算；文档写按 AAPCS64 | Z exit 139 |
| F-16、F-17 | control-flow.rkt；component/gnu-parser.rkt:161-165 | 函数内 `.inst/.word/.quad/.byte` 被丢；`.zero/.space/.balign/.fill/.skip` 被忽略 | front/t/t2、t26 |
| F-19、F-20 | （未定位）；driver/as.rkt:564 | 只经 `adr` 到达的块被删留下未定义标号；只用于内联的 `.function` 被 adrp/adr/b 引用时被丢 | t36*、t42 |
| R-15、R-16、R-17 | abi.rktd:45-50；save-load.rkt:893-899；interference.rkt:529-556 | leaf ABI 既不禁也不存 x29；`.frame` 不查 x29 已保存；同一成员多个组、列表连续性不复查（`st1 { v1.16b, v3.16b }` clang 拒） | R、M、O |
| V-4 | frontend.rkt:204-216 | S 表达式输入（CLI 默认输入）不走 MRS 校验：`(fmov d0 0.1)`、`(ldp x0 x0 (x1))` 等全收 | valid/findings.md |
| V-5 | names.rkt:39-65 | `<label>` 位置上的寄存器名（`b1`）不报错，标号改名后引用未定义或整块被删 | valid/emit |
| V-11 | 文档 §12 只列 5 项 | 两个汇编器都不认识的 MRS 指令实际约 45 个助记符被收下并原样输出 | 语料 ~380 行 |

### 3.2 误收误拒（校验）

V-7（SVE 算术立即数的移位无规则，误收 14、误拒 19）、V-8（SME2 两寄存器窄化移位差一）、V-9（DUP/CPY/MOV 立即数三处各算）、V-13、V-15…V-25（整数标号偏移按未缩放宽度查、`lsl` 不写量、SYSP Cm、CMPBR、常见写法误拒 `b.none`/`beq`/`ldr x0, =imm`/不写花括号的 SVE 单寄存器、ADDPT lsl #5–7、字面量重定位只认 64 位、写法细节、大小写混写、`s0_` 通用名）。语料对拍：LLVM `test/MC/AArch64` 43,062 行，不一致 4,321 行（分类见 valid/findings.md）。

### 3.3 调度（仅 ASMP_SCHED=1）

U-10（`.call` 的 NZCV clobber 无 WAW，实测 111→110）、U-11（`.call` 不写被调方破坏的寄存器，1046→27）、U-12（RCW* 写 NZCV 漏判）、U-13（LDAP/LSUI/LSFE 的获取释放漏判）、U-14（MOPS 三段间可插指令）、U-15（STZ2G/LD64B 访问宽度低估）、U-16、U-17。

### 3.4 结构与文档

S-3（util 纯度检查 29 个违规变体漏 28；当前树无实例）、S-5（组件里新加纯逻辑）、S-7/R-20（单一来源之外仍有 5 处各算：种类表、`extract-physical-callee-saved`、两份建帧判定、FPR 跨调用改写集、`load! all` 写集——是 R-1/4/5/7/10 的共同根因）、S-6、S-8、S-9、S-13、S-17（文档与提交说明引用的 review-1 报告不在本仓库）、F-21（S 表达式前端 `z0*4@2.D` 输出 z0）、F-18（`;` 当注释，GNU as 里是语句分隔，评审 1 记为范围外）。

## 4. 修复次序（提案）

1. **先修本分支引入的**：R-5（`.frame` 两处建帧判定合一）、V-6（用 `-filetype=obj` 重做重定位表对拍，并复跑 C 组按旧法定的表）、V-10（no-syntax 回归 183 行：补 MRS 别名/写法缺口）、F-2/F-3（local-refs 按段切换划函数范围、`label+N` 两向同查）、F-4（Apple 负加数改报错）、R-6、R-2、V-1（按待决 5）。
2. **生成错误代码的基点缺陷**，按根因合并处理：
   - 隐式读写与活跃：U-2/U-5（ret/bl/svc/尾调用的 ABI 寄存器）、U-3（`load! all`）、U-1（嵌套 /M）、U-6/V-3（earlyclobber、LD64B 组）、U-7（movprfx 相邻）。
   - 调用改写与保存的单一来源（R-20）：U-8、R-3/R-4、R-7、U-4（待决 1）、R-14（待决 2）。
   - 帧与溢出槽：R-9、R-11、R-12、R-15、R-16、R-17、R-18、R-19。
   - U-9 重物化（待决 4）、F-16/F-17/F-19/F-20、V-4、V-5、V-11。
3. 校验误收误拒（§3.2）、调度（§3.3）。
4. 结构与测试（§3.4、S-4、S-10/11/12/14/15/16）：测试判据要在修复前失败才算数（S-4 的教训）。

每组提交前沿用门禁：crypto/asm 44/44 ×（Apple、ELF）× 开关 ASMP_SCHED、example 38/38、regen.sh check、全套件、structure-test，外加本轮新增的 lan-150 SVE 运行测试；对拍一律 `-filetype=obj`。

## 5. 待决（需用户定）

1. **显式 `.save` 列表的语义**（U-4/R-8）：只放开列表里的寄存器（分配器不得用其他被调者保存寄存器），还是列表覆盖不了分配结果就报错？现有测试的 `.save fp, lr` 用例随之改。
2. **未声明 ABI 的被调方**（R-14）：按 AAPCS64 算改写集（文档现写法），还是按调用方约定（代码现行为）？
3. **v8–v15 只保低 64 位**（R-3）：是否按 AAPCS64 建模（q/z 值跨调用不得放 v8–v15，或调用方保存高半）？
4. **重物化**（U-9/R-13）：加访存与调用依赖检查，还是默认关闭？
5. **整数 PC 偏移**（V-1/V-15）：`cbz x0, #8` 改写成标号（同 `.+N`），还是一律拒？
6. **S 表达式输入**（V-4）：是否纳入 "clang ∧ gas" 验收？
7. **两个汇编器都不认识的 MRS 指令**（V-11）：改为拒，还是输出 `.inst`？
8. **`;`**（F-18）：按 GNU as 作语句分隔（改变现有注释语义），还是维持并在文档写明？
