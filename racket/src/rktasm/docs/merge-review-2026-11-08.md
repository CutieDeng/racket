# 合入 v9.3-dev 前的检视与测试（2026-11-08）

范围：`v9.3-dev..fix/rktasm-memory-order`，29 个提交（`fix/rktasm-logical-imm` 24 个 + 本分支 5 个），247 个文件。检视由 4 个只读 subagent 分领域做（校验器/语法、解析/use-def/调度、寄存器分配、三层架构/可配置性），每条发现都附复现；复现文件在会话 scratchpad `review-r1..r4/`。测试流程由主会话在 tmux `rktasm-memorder` 跑。

## 0. 结论

- **不能直接合入。** 合入范围内引入的问题 9 项（A 类，其中 4 项会静默生成错误代码或错误分配），按 design-structure.md 自身定义三层重构也未完成（A9）。
- v9.3-dev 已有、本次未引入的静默错误代码 11 项（B 类）。
- 简化、可配置性、删除重复与死代码 12 组（C 类），其中删除项需要确认。

## 1. 测试流程结果（已验证）

| 项 | 结果 |
|---|---|
| 全模块 `raco make`（223 个 .rkt） | 失败 0 |
| `raco test -j 8 test` | 2791 项，失败 2，均为建分支前已有（gnu-writer 的 x86 语料；`test/x86/alloc-tests.rkt` 缺未入库的 `xed-x86.rktd`） |
| 产物对 v9.3-dev，Apple 默认 flags（128 文件） | crypto 22/22 同；deflate 示例 18 个不同（`lib/deflate01/src` 是同样 18 个文件的副本，另计 18）。来源提交待定位（§2 A8） |
| 产物对 v9.3-dev，ELF（crypto 22） | 22/22 同 |
| 产物对 v9.3-dev，`--sched`（128） | 39 个不同：md5_blocks、11-hello、deflate 示例、avl-combined.d。来源待定位 |
| `RKTASM_VALIDATOR=compare`（128） | legacy 与 MRS 判定不一致 0；产物与默认相同 |
| crypto `regen.sh check` | rc 0；已知漂移 keccak、p256；sched-cost 快照不变 |
| crypto `regen.sh gate` | 11 个内核差分门禁全绿；keccak 性能 +2.0–3.1%（容差 2%）→ rc 1。本分支生成的 keccak 指令体与 v9.3-dev 生成的逐字节同（Apple、ELF 两种对比），v9.3-dev 上同一 gate 为 PASS-PERF：同一代码两次测量的差，按测量波动处理（推断，下一轮门禁重测） |
| 外部使用方（corotine-design 3 个、rkttls 1 个 .asm，对其固定的 rktasm） | 4/4 逐字节同，clang 0 错 |

## 2. A 类：合入范围引入，合入前必须修

| # | 问题 | 来源 | 后果 | 修法 |
|---|---|---|---|---|
| A1 | 大写寄存器（`X0`、`V1.4S`、`SP`）被解析器当标号，MRS 校验不分大小写收下，names.rkt 再转成名字 → use-def 与分配器看不见该寄存器 | 601ce1f00f、1184f809a6 | `mov x.a,#1; MOV X0,#5; add x.b,x.a,#1` → x.a 分到 x0 被覆盖（静默错误分配） | 解析器对寄存器种类/编号、关键字不分大小写（虚拟寄存器名保持）；寄存器 display 绑到标号时报错 |
| A2 | `.call` 作为 NZCV clobber 与后随的真正写标志者之间没有边；38be4177e1 把 hint/MRS/MSR/bc 变为屏障后，`.call; cmp; nop; b.eq` 被排成 `cmp; bl; nop; b.eq` | 38be4177e1（回退）；区段内同因（原有） | `b.eq` 读到被调函数的标志 | 记录上个真写者以来的 clobber，真写者到来时加 clobber→写者边，删掉 live-out 特判 |
| A3 | `sabal/uabal(2)` 的累加目的被记为只写；同类：pac*/aut*/xpac*、`ldg`、SVE2 `eorbt/eortb` 与窄化 top 形式；`st64bv*` 的 Rs 记为读、`ld64b/st64b` 的 Xt+1..7 未记 | 1a20f6caea（sabal 回退）；其余两种模式都错（原有） | 调度后原生运行结果错误（`sabal2.asm`、`xp8.asm`） | 补表；用 `RKTASM_USEDEF=compare` 对每个编码一行的语料清零 def+use→def 的分歧 |
| A4 | 分配器可在 LDXR..STXR 窗口内插入溢出访存与借寄存器的 push/pop | 本分支使 LL/SC 可编译（v9.3-dev 上不能编译） | ARM ARM B2.9.5 只在窗口内无显式访存时保证前进；可能活锁（未复现） | 窗口内虚拟寄存器溢出代价无穷，仍超 k 则报错；窗口内禁借；分配后检查窗口内无访存 |
| A5 | 回写重叠规则的编码名正则也命中 STGP（`stgp x0, x1, [x0, #16]!` 被拒，clang 收） | aae38e1b57 | 误拒 | 按 ARM ARM 条款列编码名（数据文件），不用正则 |
| A6 | 任何"无 MRS 语法匹配"的行都取 legacy 判定（文档说只用于 custom-aliases 与 memory-spec 扩展） | 601ce1f00f | `fcmp s0, #1.0` 等非法指令被收下并输出 | 只有命中所列扩展才取 legacy，其余报"无 MRS 编码匹配" |
| A7 | MRS 校验器的缺口：选项共用字段的数不查范围（`ins v0.d[2], x1`、`msr daifset, #16`）；浮点立即数不查（`fmov d0, #64` 收、`fmov s0, #0xff` 拒，`#0x70` 输出为 `#112`）；SVE 宽立即数（imm8+sh）无规则；虚拟寄存器的代号打断寄存器列表连号；`zN*k.T` 组写法未翻译；含 `$`/`-` 的虚拟名未改名；S 表达式输入不走 MRS | 601ce1f00f 起为默认路径 | 25 行 clang 拒而 rktasm 收（rc 0 并输出）；若干误拒 | 逐项补规则；虚拟名正则与解析器共用一处；S 表达式输入用 print.rkt 生成文本再校验 |
| A8 | 18 个 deflate 示例的默认产物、39 个 `--sched` 产物与 v9.3-dev 不同 | 逐提交扫描（已验证）：示例 013 的默认产物在 928478be31（寄存器形式移位只写 Rd，活跃区间变短）处改变；md5 `--sched` 在 dab305cc0f（movk 读目的寄存器）处改变，bf9b3918e0 起编译失败，7549c5c985（借寄存器）恢复并改变 | 都是有意的 use-def / 分配修正；deflate 原生测试与 md5 差分门禁全过 | 不需改代码；合入说明逐条列出；其余 `--sched` 差异（11-hello、avl-combined.d）随修复后的门禁再核 |
| A9 | `driver/as.rkt`（1526 行）承载整个编译管线（解析、CFG、IPA、调度选择、inline、ABI 推断、分配、emit、阶段控制、`assemble`），10 个测试与 research 把 driver 当库 require；阶段控制调 `(exit 1)` | 2257e6e0c1 只改了 require，P2b 标为 ✓ 但未做 | 违反 design-structure.md §0「谁都不许 require driver」与 P2b | 管线移入 `pipeline/`（纯阶段进 util，写文件的进 component），driver 只剩参数、命令行、错误打印；structure-test 加"driver 外不许 require driver/*" |

## 3. B 类：v9.3-dev 已有的静默错误代码（本次未引入）

| # | 问题 | 复现 |
|---|---|---|
| B1 | 别名判定不看访问宽度（`stp q0,q1,[x0]` 与 `ldr q2,[x0,#16]` 被换序）；`mul vl` 偏移当字节比较 | `q32.asm`、`vl.asm` 原生结果错 |
| B2 | load 只依赖最近一个可能别名的 store（"可能别名"不传递） | `nontrans.asm` 原生结果错 |
| B3 | `.call` 纯度不看 `.inline` 与尾跳转 | `purity.asm` |
| B4 | FFR 未建模（`rdffr` 越过 `setffr`/`ldff1b`） | `ffr.asm` |
| B5 | movprfx 与其后指令被拆开（clang 拒）；MOPS 三连可能被穿插（ARM ARM 条款未核） | `adj.asm` |
| B6 | 同地址的两个普通 load 互换（C/C++ relaxed atomic 依赖读-读一致性；libmpmc 相关） | `corr.asm` |
| B7 | FPR 溢出临时寄存器 v16–v23 是 ABI 允许分配的寄存器，覆盖活值 | `fpress.asm` 143/143 错 |
| B8 | GPR 溢出临时寄存器 x16/x17 硬编码；部分 ABI（omul 等）允许分配 x16/x17；用户在溢出点持有 x16 被静默覆盖 | `press_omul.asm`、`x16live.asm` |
| B9 | 无帧指针函数把 GPR 溢出到 v16+，同轮着色的 FPR 虚拟寄存器与同程序被调方会覆盖 | `neon.asm`、`crcf.asm` |
| B10 | 溢出区直接放在 FP 之下，覆盖用户的 FP 相对局部变量 | `fploc.asm` |
| B11 | CASP 寄存器对未建模（产出 `casp x5, x4, …`，clang 拒） | `casp.asm` |

B7–B10 有共同根因：溢出轮保留全部着色，改写器把重装载放进固定临时寄存器而不查是否有值。标准做法（Chaitin–Briggs：溢出后丢弃着色、把被溢出者改写成短命虚拟寄存器、重新分配）可一并修，并使当前不可达的多轮记账代码（R3#7）要么真用上、要么删掉。

## 4. C 类：简化、可配置性、删除

| # | 内容 | 规模 |
|---|---|---|
| C1 | 重复生成器：`driver/` 下 gen-config/mrs-converter/gen-encoding-fields 三份相同；同一组 cached 数据三个生成器、use-def/branch/alias 各两个；`tool/` 是 syntax-variant 的旧副本。每种产物只留一个生成器，删 `driver/extract/`、`gen-variant-indexes`、`gen-config`、`mrs-converter`、`tool/` | 约 4.4k 行 |
| C2 | 死模块与无读者数据：`operand/`（0 引用）、`syntax/component/{class,lookup}.rkt`、`alias`（只有测试用）、`encode/`（只有测试用；x86 计划提到它）、无读者的 `syntax/data/*.rktd` 与 `encode/data/config/` | 约 544 KB 数据 + 模块 |
| C3 | 无引用的入口：`driver/parse.rkt`、`parse2.rkt`（只收 S 表达式）、`diagnose.rkt`、`diagnose-repl.rkt`、`tool-extract-syntax.rkt` | 约 1.2k 行 |
| C4 | research/example 与 `lib/deflate01` 重复（35/36 个 example 与 lib 源相同） | — |
| C5 | 6 个组件只因死代码、调试输出或计数器而在组件层（allocator、emit、types、parser、save-verify、schedule），连带 3 个接口；删死代码后下移 util、删接口 | — |
| C6 | 15 个环境变量在 util/组件内部读取（部分在热循环里逐对读）；只在驱动层读一次、转成参数或 pipeline-config 字段；调试开关删除；§0 改为只许驱动层读环境 | — |
| C7 | `config/abi.rktd` 相对 cwd 读，缺失时静默当空表（调用方都要先 cd）；改 runtime-path（移到 `pipeline/data/`），缺失即报错 | — |
| C8 | 默认值重复：内置调度模型是 `data/latency.rktd` 的副本且默认不读文件（`--sched-model apple-m` 反而报找不到）；`arm64-abi` 与 abi.rktd 的 aapcs64 重复；`assemble` 重述语法默认值 | — |
| C9 | 13 个从未被设置的参数改常量或删除 | — |
| C10 | 文档与过时路径：README（asmp、vendor/、不存在的 example 与 flag、旧目录树）、生成头里的旧命令路径、diagnose 帮助、x86/README、syntax/data/README、.gitmodules、operation-scheduler-spec.md §3.2 与代码不符 | — |
| C11 | 测试缺口：validator-test 只测 legacy；mrs-grammar-test 把无语法匹配当拒；check.rkt 多条规则删掉也不会有测试失败；memory-order-test 的"独立推导"复用实现的组正则；schedule-test 无 B1–B6；rewriter 测试用分配器不会产生的空着色；structure-test 漏查标准输出原语、参数里的可变表、对 driver 的 require | — |
| C13 | A9 重构时发现的原有缺陷（v9.3-dev 上同样）：`--no-spill` 报 spill-config 参数个数不符；`--dump interference` 打印几行后报内部错误 graph-vertex-count* | — |
| C12 | 其余次要：tied 比较按文本（`0x1` 与 `1`）、`x31` 被收、cnt `mul #imm`、`lo/hs/fp/lr` 改写波及标号、编码名不唯一、LDAPR 记为读改写、`[Xn], Xm` 把 Xm 记为写、v29–v31 写被当屏障、规则表在 check.rkt 与生成器重复、`gen-instruction-spec.rkt` 的纯逻辑应进 util、死代码若干 | — |

## 5. 决定与计划（用户 2026-11-08）

1. 合入门槛：A + B 全部修完再合入 v9.3-dev。C 另开分支。
2. C1–C4 不删除，只标注（在 C 分支的 README / 各模块 README 中标出重复、废弃与仅测试使用）。
3. 实施：A1/A5–A7（校验器）、A2/A3/B1–B6（use-def 与调度器）、A4/B7–B11（寄存器分配）三组互不重叠，各在独立 worktree 上做，逐项一提交；A9（管线移出 driver）在三组合并后做，要求产物逐字节不变。每组合并后过 §1 全部门禁。

## 6. 修复状态（2026-11-08 晚）

A、B 各项都在 `fix/rktasm-memory-order` 上，一项一提交，每个新测试做过负控制（去掉修复后失败）：

| 项 | 提交 |
|---|---|
| A1 大写寄存器 | 27cafd6798 |
| A2 NZCV 与 `.call` | fa5e79e38d |
| A3 use-def 角色 | d82dc432bb |
| A4 LL/SC 窗口 | 39ef196204 |
| A5 回写重叠选编码 | ca61e0bc94 |
| A6 legacy 回落 | eda30fed87 |
| A7 校验器缺口 | 1f3be59c6a（从打印文本校验：组写法、`$`/`-` 名字、S 表达式输入）、dd62c25efe、d4ef9b7d3e、6dd0150ae3、5b8c736f30；a00c5f2bc6 修正了 AVL 源里被新校验拒收的 `.D` 操作数 |
| A8 产物差异 | 已定位，无需改代码（§2） |
| A9 管线移出 driver | 320f125c65、c0c40d7b16、28df3f49e5、e257e3f257、250cd4f86f、1716c5694e（产物、退出码、70 条 CLI 调用的输出逐字节不变） |
| B1 访问宽度 | 9d9c86de05 |
| B2 load 依赖全部可能别名的 store | f603177eb3 |
| B3 `.call` 纯度 | 5bf70abc06 |
| B4 FFR | d7e46b7571 |
| B5 movprfx / MOPS 相邻 | a9af243bd6；另 5e7bb4072e 补 MOPS 的 NZCV 读写（新发现） |
| B6 同地址 load | 9864a71642（可能同址的 load 保持源序，含不同基址：保守，调度空间变小） |
| B7–B10 溢出 | 38bbe3f562（溢出临时寄存器由分配器分配，不再固定 x16/x17、v16–v23）、a036014f59（溢出区放在 save! 帧顶） |
| B11 CASP 寄存器对 | 178a270edd |

留给 C 分支（不阻塞合入）：`.call` 不算 FFR/ZA 的 clobber；区段末尾的 movprfx；分组节点按整数端口计；C13。

## 7. 合入前最终门禁（f67f74c582，机器空闲时）

| 项 | 结果 |
|---|---|
| 全模块 `raco make` | 失败 0 |
| `raco test -j 8 test` | 2967 项，失败 2，均为已知（gnu-writer x86 语料；x86 alloc-tests 缺 xed-x86.rktd） |
| 产物对 b40f30c464 | Apple 21、ELF 2：分配器（38bbe3f562、a036014f59）与 AVL 源修正（a00c5f2bc6）；`--sched` 48：B1/B2/B3/B6 加分配器 |
| `RKTASM_VALIDATOR=compare` | 不一致 0 |
| `regen.sh check` | rc 0；漂移只剩登记的 keccak、p256；sched-cost 快照不变 |
| `regen.sh gate` | 11 个内核差分全绿。keccak 4 次运行均有个别尺寸 +2.0–2.5%：基准是已提交的 .S，当前生成体与之差 142 行（登记的"性能性漂移，不可重提交"），且本分支与 v9.3-dev 生成体逐字节同，不是本分支引入。p256 3 次：2 次 PASS，1 次 5 项中 2 项 +2.0/+2.4%；p256 的 .S 未重生成，发布的库不受影响 |
| `ASMP_SCHED=1 regen.sh gate` | 10/11 个内核的指令体被调度改变，11 个差分门禁全绿 |
| 外部使用方（corotine-design 3、rkttls 1） | 4/4 逐字节同，clang 0 错 |
