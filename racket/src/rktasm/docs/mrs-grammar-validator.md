# MRS 语法校验器

2026-11-03。来源（用户）：「可以尝试考虑方案 B；添加这个设计，不删原来的实现，重写替换相关逻辑」。

## 0. 问题

现有校验的数据流：

```
文本 --gnu-parser(手写)--> AST --classify(手写)--> 类型签名
MRS --syntax-variant(手写解释器)--> 模板串 --classify(手写)--> 类型签名 ; 约束(MRS 导出)
```

MRS 只在 AST 之后起作用。文本→AST 的解析器与模板→类型的类型表是手写的，决定了能看见的操作数形状。实测（2026-11-02，用 MRS 语法为 4642 个编码含别名各合成一条、选项取第一候选）：解析器拒 928（20.0%：SME ZA 371、GNU 元素下标 194、MOPS 写回 132、寄存器列表下标 100、`pn` 66 …），类型层拒 266（5.7%），通过 3376（72.7%）。

## 1. 设计

校验直接用 MRS 汇编语法匹配指令文本：

```
Instructions.json --compile-grammar--> assembly-grammar.rktd   (生成时)
GNU 源行 --normalize--> GNU 文本 --match(候选编码的规则树)--> 绑定 --check--> 结果   (运行时)
AST 指令 --print--> GNU 文本 --match--> …   (S 表达式输入; GNU 输入的组写法)
```

- **compile-grammar**（纯）：只取 A64 可达的规则（2330 条）与 4642 个编码/别名：汇编符号、`encoded_in`、字段宽度、编码固定位（别名代入 condition 的固定字段）、助记符首字面量。
- **normalize**（纯，`grammar/util/normalize.rkt`）：源行换成 GNU 指令文本，只改操作数部分（`b.eq` 的 `b.` 不是虚拟寄存器）。去掉 `//`、`;` 注释与行首标号；虚拟寄存器 `x.name` 按名字给物理编号（同名同号，`x.`/`w.` 共用；种类字母不分大小写，名字区分；避开本行出现的物理寄存器号，保持绑定操作数的相等关系），再整行转小写；`v0.s@1` → `v0.s[1]`；同义写法 `fp`/`lr` → `x29`/`x30`，条件 `hs`/`lo` → `cs`/`cc`（MRS 只列 CS/CC）；两个汇编器都收而 MRS 没有的写法改成 MRS 的写法（§12、§17）。校验按源行写法，因为验收口径是 clang 21 与 GNU as 2.42 都收才收，收不收取决于写法：`fmov s0, #0x70` clang 当 8 位编码收、GNU as 2.42 拒，AST 只存值，印出的文本区分不了（合并 v9.3-dev 时定，§47）。
- **print**（纯，`grammar/util/print.rkt`）：AST 指令印成 GNU 指令文本与各操作数区间，use-def（§6）与架构名（§8）用它。校验在两处用它：S 表达式输入（没有源行，§23）；GNU 输入的寄存器组写法 `zN*k.T`（normalize 不翻组写法，源行匹配不上时按印出的 `{z0.h-z1.h}` 再匹配一次；虚拟寄存器组由语义检查报不支持）。虚拟寄存器的代号：寄存器列表成员连号、组按大小对齐（§47）。
- **match**（纯）：字符级回溯匹配。终结符用 MRS 给的正则（`SPACE` `\s+`、`COMMA` `\s*,\s*` …）。在此之上、clang 与 GNU as 都收的写法明列为扩展：整数可写十六进制、二进制、0 开头八进制（`parser/util/integer-literal.rkt`）与负号（是否合法由字段范围或运算翻转规则判定）；实数可带负号；`:lo12:sym` 一类重定位；`<label>` 处的符号名与局部数字标号 `1f`/`1b`（可带 +/- 常数）；文本末尾的 `SPACE`（MRS 在空的可选组前也写 SPACE，如 `'SHUH' SPACE {∅ | PH}`）。结果是全部成功匹配的绑定（display、规则、原文、选中的候选、数值）。
- **check**（纯）：语法管不到的取值。同一 display 出现几次须同一写法（绑定操作数）；排列/数值/"2" 后缀选项的候选位串（`bits.rkt`）与编码固定位相容、共用字段的互相一致；数值落在字段可变位里（`SInteger` 有符号），取值有变换的按 ARM ARM：立即数移位量、逻辑立即数、`b5:b40`、`a..h`（MOVI D 为字节掩码）、EXT 下标、fbits、ADD/SUB 立即数（负数与 imm12<<12）、MOVZ 的 hw、扩展量 0–4、32 位移位量、ADDG/SUBG、32 位位域 immr/imms、内存偏移按访问大小缩放（`memory-spec.rkt`，`#imm, MUL VL` 不缩放）、位域别名的移位量/lsb/width、MOV 立即数可编码性（`gpr-mov-imm?`/`sve-mov-imm?`）、SVE bic/eon/orn 取反后的位掩码、8 位浮点立即数（§12）、元素下标与 MSR 立即数（§12）；W/X 寄存器与元素大小/另一个 `<R>`/TBZ 位号/扩展方式；扩展寄存器形式省略扩展须有 SP 且为 X；内存寄存器偏移 Wm 配 UXTW/SXTW、Xm 配 LSL/SXTX 或不写、LSL 须写量；clang 不收的 MRS 写法（MOVI `lsl #0`、CAS/CASP `#0`）；寄存器号与字段值不等的与序列（§7）。
- **validate-line**（纯，入口）：文本 → 与旧实现同结构的 `validation-result`。

旧实现不删。校验模式是 `syntax-validator` 的节配置 `mode`（`driver/wiring.rkt`：环境变量 `RKTASM_VALIDATOR`）：`'legacy`（旧）、`'mrs`（新，默认）、`'compare`（两者都跑，结果取新的；判定不一致、或只经旧实现收下时报告）。

没有编码在语法上匹配的行报错，不回退旧实现（评审 1 R1-3，§12；原先回退，`fcmp s0, #1.0`、`fcmeq v0.4s, v1.4s, #1`、`fadd z0.s, p0/m, z0.s, #2.0` 收下并输出，clang 拒）。两个汇编器都收的 MRS 之外的写法（`bic Xd, Xn, #imm`、`uxtb Xd, Wn`、`[Xn, Xm, LSL #0]` …，即 `custom-aliases.rktd` 第 1 类与 `memory-spec.rkt` 的扩展）由 normalize 改写成 MRS 的写法再匹配（§17）。旧解析器解析不了、MRS 语法收的行，报错里注明「按 MRS 汇编语法合法；rktasm 的解析器尚不支持此写法」。

## 2. 分层

本模块按目标结构放：

| 层 | 文件 | 内容 |
|---|---|---|
| util | `grammar/util/compile.rkt` | JSON 树 → 语法数据 |
| util | `grammar/util/normalize.rkt` | 源行 → 校验用文本（去标号与注释、虚拟寄存器编号、小写、扩展写法改成 MRS 的写法）；寄存器列表的两种写法 |
| util | `grammar/util/match.rkt` | 规则树 × 文本 → 绑定 |
| util | `grammar/util/check.rkt` | 绑定 → 违反 |
| util | `grammar/util/print.rkt` | AST 指令 → 文本与各操作数区间 |
| util | `grammar/util/roles.rkt` | 编码 × 寄存器 display → 读写角色 |
| util | `grammar/util/use-def.rkt` | AST 指令 → 匹配的编码 → 各操作数角色 |
| util | `grammar/util/names.rkt` | 裸标识符 → 标签或架构名（按匹配到的 display） |
| util | `grammar/util/effects.rkt` | 编码 → 访存、屏障、NZCV（按指令组与固定位） |
| util | `grammar/util/reg-relations.rkt` | 编码 → 同一条指令里须为不同寄存器的操作数（校验与分配器共用，§46） |
| util | `grammar/util/reference.rkt` | 接口 `grammar-reference`：两个参考汇编器都不认识的指令的判定与编码（§24） |
| component | `grammar/component/store.rkt` | 读 rktd、按助记符建索引、缓存 |
| component | `grammar/component/use-def.rkt` | 匹配结果的缓存（指令对象、文本两级）：角色与副作用 |
| component | `grammar/component/reference.rkt` | 判定表与编码布局的装载（节配置 `grammar-reference`） |
| driver | `driver/gen-assembly-grammar.rkt` | 读 JSON 与 sysreg 表、写 rktd |

util 不读写文件、无模块级可变状态；store 与角色缓存是有状态的部分。

## 3. 阶段

| 阶段 | 内容 |
|---|---|
| B1 | 校验：上述全部；frontend 把行文本交给校验（一行一条指令时；S 表达式输入与组写法按印出的文本，见 §1）。✓ 2026-11-03 |
| B2a | use-def：寄存器操作数的读写角色按匹配到的编码定（§6）。✓ 2026-11-03 |
| B2b | 解析器读得了 MRS 的全部写法，AST/emit/use-def/调度补对应形状（§8）。✓ 2026-11-04 |

## 4. 验证

- MRS 合成覆盖：每个编码的每个候选组合（上限内）合成一条，`'mrs` 须全部匹配；数值取非法值的须被拒。
- 已有全部对拍（逻辑立即数、位域、SVE、mov、移位、绑定、可选组、W/X、别名、SVE2、内存）：`'mrs` 与 clang∧gas 的分歧不多于 `'legacy`。
- `'compare` 跑 crypto/asm、example：两者判定一致或分歧逐条解释。
- 全套件。

## 4.1 B1 实测（2026-11-03）

- 合成覆盖：4642 个编码（含别名）各合成一条（第一候选），4642 条匹配到自己（`test/mrs-grammar-test.rkt`）；旧实现同一组合成通过 3376 条（解析器拒 928、类型层拒 266）。
- 对拍（clang∧gas）：W/X 4、可选组 1、别名 0、内存 0（直接调用；经 CLI 为 1，即解析器不支持的 `ld1 {v0.s}[1]`）、SVE2 4、SIMD/SVE 移位、MTE、绑定、逻辑立即数、位域、SVE 逻辑、mov 均 0；与旧实现相同的残差（adds/subs Wm, uxtx 按 ARM ARM 拒；sdot/udot SVE2p1/SVE2p3 特性）。
- `'compare` 跑 crypto/asm 与 example 共 60 个文件：判定不一致 0，只经旧实现收下 0。

## 5. 已知限制

- MRS 开源版无伪码与符号取值表：取值变换（缩放等）仍是按 ARM ARM 写的规则，集中在 check 与 `memory-spec.rkt`。
- 汇编器与 ARM ARM 的出入（clang∧gas 为验收标准）沿用已有例外表。
- B1 不改变能进入下游的指令集合：AST 仍由 gnu-parser 产生（B2b 补齐，§8）。
- 特性：MRS 收的编码多于 clang 21 与 gas 2.42 认识的（SVE2p3、LUTv3 等），校验不按目标特性筛；这些指令按 MRS 语法收下，汇编器不收（§7 表中的 43 行）。
- `<systemreg>`：Instructions.json 只列两个代表名（ACTLR_EL3、ACTLR_EL2）。生成时把这些选项的候选换成 `sysreg-table.rktd`（Registers.json 导出，1515 个具名寄存器，含展开的带下标族；§12）的全部名字；名字到编码仍由 `syntax/component/sysreg.rkt` 查。

## 6. B2a：按编码的读写角色

旧实现（`semantic/component/use-def.rkt`）按助记符查模式表（`use-def-patterns.rktd`，由 MRS 约束数据导出）、按操作数位置给角色；同一助记符的不同编码（AdvSIMD `BCAX Vd` 只写，SVE `BCAX Zdn` 读写）共用一个模式，累加类（`FMLA`、`SDOT`、`SHA256H` …）只记一个角色。

新实现：

```
ast-ins --print--> 文本 + 各操作数区间 --match/check--> 编码 + 绑定(带区间) --roles--> 各操作数角色
```

- **print**（纯）：与 normalize 对源行的结果同形（虚拟寄存器按名字编号、`[n]` 下标、`hs`/`lo` → `cs`/`cc`、`:lo12:`）。寄存器列表先按逗号写法，不匹配再按区间写法（SME2 多向量 `{z0.h-z1.h}`）。
- **roles**（纯）：寄存器 display 的字段名后缀（`encoded_in`）：`d` def；`n m a k g …` use；`dn da dm` def+use；`t` 读内存的 def、写内存的 use（固定位 `L`，否则按助记符），`CB*/TB*/BR` 的 use；`s` 为 CAS/CASP def+use、独占存储 def、MOPS CPY def+use、其余 use。MRS 开源版无伪码，下列按 ARM ARM 语义列表：累加/插入/保留（MLA、SDOT、FMLA、SSRA、SLI/SRI、BSL/BIT/BIF、TBX、SADALP、SHA*/SM3*/SM4E/AESE/AESD、INS、FMOV 到高半、MOVK、BFM 族）、写高半的 "2" 形式（XTN2、SHRN2、ADDHN2 …）、单结构加载、SVE/SME 合并谓词 `/M`（符号里写死的，或 `Pg/<ZM>` 选了 `M`：MOVPRFX、BRKA、BRKB，由 use-def 按匹配到的文本判定）、成对原子（SWPP、LDCLRP、LDSETP、RCW*P）、MOPS 的 Rd/Rn。
- **use-def**（纯）：取第一个通过 check 的匹配；绑定按区间落到 AST 操作数，同一操作数有读有写为 def+use；破坏性字段（`<Xdn>`/`<Wdn>` 两个视图、`<Zdn>` 两次）按字段算重复，后出现的为 use；`<Vt>`/`<Vt2>` 同在 Rt 但不是同一寄存器，按 display 算。
- **缓存**（组件）：流水线各趟对同一条指令反复取 use-def；bn_fips32.asm 15613 条指令印出的文本 273 种。两级缓存（`ast-ins` 弱表 eq?；文本与区间 equal?）后，该文件汇编 1.27 s（旧）/ 1.29 s（新），无缓存时 5.37 s。
- 内存操作数仍按寻址模式（前/后变址的基址 def+use）。没有编码匹配的指令用旧实现。

`current-use-def`（环境变量 `RKTASM_USEDEF`）：`'legacy`、`'mrs`（默认）、`'compare`（两者都算，取新的，不一致时报告）。

## 6.1 B2a 实测（2026-11-03）

- crypto/asm 与 example 共 32159 条指令：没有编码匹配 0；与旧实现角色不同 358 条，4 个助记符：BCAX 150、XAR 144、EOR3 60、AESMC 4，均为旧实现把 SVE 破坏性形式（`Zdn` 读写）的模式用到 AdvSIMD 形式（`Vd` 只写）；新实现为 def，按 ARM ARM 正确。
- 合成（每编码一条、旧解析器读得了的 3714 条）：角色相同 2664、不同 659（逐类核对，不同处新实现按 ARM ARM 正确：累加类旧记 def 或 use、原子与独占存储状态寄存器、SWP、PTRUE、SYSL …）、无匹配 391（322 为合成写法本身不合法：1 个寄存器的区间 `{z1.h-z1.h}` 314、数字标号写作 `1` 8；69 为合成文本取值不合法）。
- 默认切到 `'mrs` 后：crypto/asm 44/44（Apple、ELF）与 example 38/38 输出逐字节相同；regen.sh check 为既有的两处 DRIFT（keccak、p256）；全套件 748 测 1 错（既有 gnu-writer 语料）。

## 7. 寄存器号的变换与序列（2026-11-03 补）

MRS 开源版的规则没有 assemble/disassemble 表达式与操作数说明（2472 条规则全为 null），`encoded_in` 只给字段名，不给位片。寄存器号 = 字段值只对一部分成立；下列按 ARM ARM 写在 check，以 clang∧gas 扫描验证：

- **序列**：同名带序号、`encoded_in` 相同的几个 display 为一组（`<Zt1>`..`<Zt4>`、`<Vt>` `<Vt2>`、`<Vn>` `<Vn+1>`、`<Xs>` `<X(s+1)>`、`<Xt>` `<Xt+1>`、`<offs1>:<offs4>`）。个数 n 取最大序号；区间写法只出现首尾两个。设字段总宽 W、寄存器数 R（Z/V/X/W 32，P/PN 16）：
  - 一个字段、2^W ≥ R：v_k = (v_1 + k − 1) mod R（AdvSIMD/SVE 列表，`{v31.4s, v0.4s}`）
  - 一个字段、2^W < R（SME2 多向量）：v_1 − 基 为 n 的倍数且商在字段里，v_k = v_1 + k − 1；基为 16（MOP4 的 `<Zm1>`）或 0
  - 两个字段（1 位高位 T/D + 低 L 位，跨步）：v_1 mod 16 < 2^L，v_k = v_1 + (k−1)·2^L（`{z0.b, z8.b}`、`{z1.b, z5.b, z9.b, z13.b}`）
  - 通用寄存器对：v_1 为偶数，v_k = v_1 + k − 1
  - 数（ZA 偏移区间）：v_1 为 n 的倍数且 v_1/n 在字段里，v_k = v_1 + k − 1
- **单个寄存器**：3 位字段的 PN 为 PN8–PN15；2 位的 `<Ws>` 与 PSEL、LDR/STR ZA 的 `<Wv>` 为 W12–W15，其余 `<Wv>` 为 W8–W11（MRS 用两个规则名 `Wv`/`Wv__2` 区分，但不带取值）；MOP4 的 3 位 `<Zn>`/`<Zm>` 为 Z0–Z14 / Z16–Z30 的偶数；`<Zk>`（K:Zk）为 Z20–Z23、Z28–Z31。
- **AdvSIMD 按元素**：`<index>` 的字段带 size/sz 或与 `<m>`/`<Vm>` 共用字段时，下标为 [0, 128/元素位数 − 1]，超出下标独占字段（H、L）的位从共用字段借（.H 借 M，FP8 .B 借 Rm<3>），寄存器少这几位（.H 时 V0–V15，FP8 时 V0–V7）。
- **LDR/STR ZA**：两处 `<offs>` 相同；省略内存偏移时为 0。
- **写法**：clang 与 GNU as 对连号列表两种写法都收，MRS 每个编码只列一种。校验时原文不通过则再试「区间全部展开为逗号」与「连号逗号全部写成区间」（normalize.rkt `register-list-respellings`）。

验证（扫描工具：按 MRS 语法为每个编码合成，寄存器取值由默认组合中 clang 收下的为基线，再每次变一个寄存器；clang 分块跑、崩溃的块逐行；gas 2.42 不认识的编码只按 clang 判）：

| 扫描 | 行数 | 不一致 |
|---|---|---|
| 基线（1907 个编码，1887 个有 clang 收下的基线） | 4741 | 43，全部为 clang 21 与 gas 2.42 都不认识的 SVE2p3/LUTv3 编码（sdot/udot `z.h`、sqrshrn 等 `.b←.h`、luti6、fcvtzsn、subp） |
| 变一个寄存器/偏移/写法 | 70379 | 0 |
| 按元素与寄存器对（asimdelem/asisdelem、CASP、MRRS/MSRR、TBL/TBX） | 8424 | 0 |

修前同一组扫描的典型错：`ld1b {z0.b-z1.b}, pn8/z, [x0]` 被拒（「PNg 的值 8 超出 [0, 7]」）、`fmla za.s[w8, 0, vgx2], …` 被拒、`{z16.h-z17.h}` 被拒、`{z1.h-z2.h}`/`{z0.h-z2.h}`/`ld1 {v0.4s, v2.4s}`/`tbl {v1, v3}`/`casp x1, x2, …`/`mul v0.8h, v1.8h, v16.h[0]` 被收。

clang 21 在 `luti4 {z0.b-z3.b}, zt0, {z1-z2}`（首寄存器为奇数）上崩溃（12 行），按拒处理。

## 8. B2b：解析器读全部写法（2026-11-04）

覆盖集：每个 MRS 编码合成一条（4642）加 §7 的基线（4741），clang 收下的 5990 条，再加 5 条 MOPS。改前 gnu-parser 读不了 1477 条；读得了的、Apple 输出里所有架构名带了符号前缀（`dsb _sy`、`dc _ivac`、`prfm _pldl1keep`，clang 拒 571 条）。

| 形状 | 做法 | AST |
|---|---|---|
| GNU 元素下标 `v2.s[1]`、`v1[1]`、`z1.q[1]` | 解析器 | `ast-reg` 的 index（同 rktasm 的 `@n`） |
| 列表下标 `{v0.s, v1.s}[1]` | 解析器；emit 写在列表后（原先写进列表里，两汇编器都拒） | `ast-reglist`，每个寄存器同 index |
| 浮点立即数 `#0.5` | 解析器（原先只收整值，`(integer? 1.0)` 为真） | `ast-imm` 实数 |
| 后变址寄存器偏移 `[x0], x2` | 解析器 | `ast-mem` post |
| 架构名（屏障、预取、SVE 模式、TLBI/DC/IC/AT、BTI、系统寄存器 …） | `grammar/util/names.rkt`：匹配到的编码在该位置是字面量或名字的 display 即为架构名；`<label>`（MRS 唯一取符号的 display）处仍为标号；寄存器 display（寄存器字段且写法带编号）处的标识符报校验错误；frontend 对每条指令做 | `ast-name`：原样输出，不加前缀，不参与标号改名 |
| 谓词计数器 `pn8/z`、`pn9.b` | 解析器，只收物理写法 | `ast-reg` kind `pn`，各寄存器类映射与 `p` 同类（pn8 即 p8） |
| ZA 瓦片/切片/数组向量、`{ zt0 }`、MOPS `x2!`、PSEL `p3.d[w12, 1]` | 解析器：带 `[ ] { } !` 而读不成已有结构的操作数 | `ast-form`：文本片段与物理寄存器交替，原样输出；寄存器进 use-def |

大小写（2026-11-08）：解析器对助记符、寄存器种类字母与编号（`X0`、`V1.4S`、`SP`、`PN8`）、谓词模式（`/Z`）、移位/扩展/条件码关键字不分大小写，读成小写；虚拟寄存器的种类字母同样不分（`X.a` 即 `x.a`），名字区分大小写（`x.Km` 与 `x.km` 是两个寄存器），标号与符号名区分大小写。原先大写的物理寄存器被读成标号，MRS 校验不分大小写收下，再被改成架构名，use-def 与寄存器分配看不见它（`mov x.a, #1; MOV X0, #5; add x.b, x.a, #1` 把 x.a 分到 x0）；现在寄存器位置上出现标识符即报错（`test/register-case-test.rkt`）。

`ast-form` 里的寄存器只能是物理寄存器：这些位置的寄存器类（W12–W15、W8–W11、PN8–PN15、对齐的多向量）寄存器分配不支持，虚拟寄存器报解析错误。

调度：`ZA-STATE` 伪寄存器——操作数提到 `za*`/`zt0`（`ast-name` 或 `ast-form`）的指令对它读且写（不分瓦片，保守）；`smstart`/`smstop` 为硬屏障。

验证（解析→emit→clang 汇编，与原文的编码逐字比较；GNU 与 Apple 两种输出）：读不了 1477 → 0；输出被 clang 拒 0（不计需 `+mte` 的手写 `setgm` 1 条）；编码不同 0（`movprfx` 行不比编码：clang 对其后一条的检查跨过分隔符）。

调度器的访存与标志表原是手写的、不全，见 §9。

## 9. 调度器的访存、屏障与 NZCV（2026-11-04）

原先按助记符的表（`pipeline/component/schedule.rkt`）：访存只列基本 ld/st（`ld1r`、SVE/SME 加载存储、原子、MOPS、`ldapr` … 不算访存，可被重排过存储）；`ccmp`/`ccmn` 只记读 NZCV（实际也写）；`fcmp`、`fccmp`、`fcsel`、SVE 比较/`while*`/`ptest` 未列；`dsb`/`dmb`/`isb`/`msr`/`mrs`/`svc`/提示不是屏障。只影响 `--sched`/`--sched-only` 调度的函数。

改为按匹配到的编码（`grammar/util/effects.rkt`，纯）：生成时记下每个编码在 A64 指令组树里的路径（`encoding-group`，如 `ldst/memop`、`sve/sve_memcld/sve_mem_cld_si`、`control/barriers`），规则按 ARM ARM（MRS 无伪码）：

| 类别 | 规则 |
|---|---|
| 访存 | `ldst/*`、`sve/sve_mem*`、`sme/mortlach_mem`、`sme/mortlach_multi_mem_*`；原子 `memop*`、`comswap*`、`rcw*` 与 MOPS 复制为读改写，MOPS 置值为存储；其余按助记符 `ld*` 加载、`st*`/`gcsst*` 存储、`prf*`/`rprfm` 无 |
| 屏障 | `control/*`（屏障、提示、PSTATE、系统指令、系统寄存器、异常、分支） |
| 写 NZCV | 基本数据处理与 SVE 谓词组里固定位 S=1；逻辑 opc=11；浮点比较；SVE 整数比较、CTERM、WHILE*、PNEXT、MATCH |
| 读 NZCV | 带进位加减、条件比较、条件选择（含 FCSEL、FCCMP）、RMIF、SETF、CTERM |

结果缓存在 `grammar/component/use-def.rkt`（与读写角色同一次匹配）。没有编码匹配的指令（汇编器扩展写法）仍用原表。纯函数判定（`.call` 能否跨访存重排）同用这一分类，系统指令也算不纯。

语料（crypto/asm 与 example，32159 条，全部有编码匹配）上与原表不同的：`ld1r` 209 条（原不算加载）、`svc` 2 条（原不是屏障）。

## 10. 评审 1 A 组：读写角色与隐式寄存器（2026-11-08）

评审报告 `reviews/rktasm-logimm-review-1.md` 的 6 组阻断项（默认路径生成错误代码）。

**读写角色（R2-1）**。roles.rkt 的表按 ARM ARM 补：读目的寄存器的 SABAL/UABAL(2)、SUQADD/USQADD、TBXQ、SVE2 "T" 窄化（ADDHNT、SHRNT、SQXTNT … 写奇数元素、保留偶数元素）、FCVTNT/FCVTXNT/BFCVTNT、EORBT/EORTB、S/U/F/BFCLAMP、PAC*/AUT*/XPACD/XPACI 的 Xd、LDG 的 Xt；部分写入的 BIC/ORR 向量立即数、LDAP1 单元素、PMOV 到向量；RCW CLR/SET 的 Rt 为旧值（def）；STLTXR、ST64BV/ST64BV0 的 Rs 为状态（def）；WFET/WFIT 的 Rd 只读；GCSPOPM/GCSSS2 的 Xt 按 LLVM 记为读写（LLVM 把 Rt 绑定为读）。顺带处理了评审的次要项 R2-9、R2-10、R2-12。

**内存操作数（R2-2）**。SVE gather/scatter 的向量基址 `[Zn.D, #imm]` 与向量变址 `[Xn, Zm.D, LSL #3]` 记为读。前/后变址只有基址读写，变址寄存器（`[Xn], Xm`）只读，另成一项。

**编码之外的寄存器**（`semantic/util/use-def.rkt` `implicit-operand-refs`，操作数位置记 `'implicit`）：

| 指令 | 读 | 写 |
|---|---|---|
| PACIASP/PACIBSP/AUTIASP/AUTIBSP、*SPPC(R) | x30、sp | x30 |
| PACIAZ/PACIBZ/AUTIAZ/AUTIBZ、XPACLRI | x30 | x30 |
| PACIA1716 … AUTIB1716（171615 另读 x15） | x16、x17 | x17 |
| CHKFEAT | x16 | x16 |
| BL、BLR、BLRAA/BLRAAZ/BLRAB/BLRABZ | — | x30 |
| RET（省略 Xn）、RETAA/RETAB/RETA*SPPC(R) | x30（RETA* 另读 sp） | — |
| ERETAA/ERETAB | sp | — |

LD64B/ST64B/ST64BV/ST64BV0 的 Xt 指 Xt..Xt+7，八个寄存器成组（`group?`）。Xt 须写物理寄存器：一个虚拟寄存器只代表一个，分配器报错（§20）。

**对照**。LLVM 21.1.8 的 tablegen 指令记录（outs/ins、tied 约束、隐式 Defs/Uses）作离线对照，只作验证、不入库：每编码合成一条（7833 条可比），LLVM 有而 rktasm 没有的读写从 109 个助记符降到 5 个，余下为 LLVM 的调用约定记账（BL/BLR 读 sp、ERETAA 读 LR，不是指令语义）；rktasm 多出的写 0，多出的读 1 类（FMOV 到高半读目的，按 ARM ARM 保留低半，正确）。

**寄存器分配跟进**：
- 活跃分析把 `save!`/`load!` 指示记为读/写所列寄存器（`all` 记 x29、x30，`collect-used-callee-saved` 总保存这两个）。否则 RET 隐式读的 x30 从函数入口一直活到 RET，保存与恢复之间 x30 不能分配。
- 函数没有 `save!` 时 x30 整个函数禁用，x30 的隐式读写不进活跃分析（不约束分配，只抬高图的度数，改变溢出选择）。
- 调用写 x30 已由 lr-clobber 按禁用颜色建模，干涉图不再连边。
- 调用的判定改用 `call-instruction?`（含 BLRAA 等）：原先只认 `bl`/`blr`，经 BLRAA 调用时跨调用存活的值不避开调用者保存寄存器，调度器把该函数当纯函数。
- 只保存 x19-x28 的 `save!` 下，原先 x30 可分给虚拟寄存器而不保存，RET 返回到被覆盖的地址；现在 RET 读 x30，x30 不分配。


## 10.1 大写寄存器（评审 1 R3-1，2026-11-08）

物理寄存器名不分大小写（GNU as 与 LLVM 都认 `X0`、`SP`、`V2.4S`、`P8/M`）；虚拟寄存器名仍区分。多字母的寄存器名混写（`Sp`、`Xzr`、`Za`）GNU as 拒，按验收规则拒（评审 2 V-24，§25）。`b B1` 这类以寄存器名作标号的写法 clang 拒、GNU as 收（当外部符号的重定位），按验收规则（两者都收）不支持：解析器把它读成寄存器，落在 `<label>` 上时由 names.rkt 的 `register-names-at-labels` 找出、前端报"标号位置上是寄存器名"（评审 2 V-5：原先不报，`cbz x0, b1` 原样输出而 `b1:` 改名成 `Lf$b1`，成了未定义符号；`B1` 时整块当不可达删掉）。反方向，names.rkt 不把落在寄存器 display 上的标号改成架构名，前端报"寄存器位置上是符号"。两类报错原先在 CLI 上只显示"未知错误"（驱动的格式化没有处理没有校验结果的前端报错），一并修正。


## 10.2 溢出重写（评审 1 R5-1/2/3，2026-11-08）

- R5-1：FPR 溢出的临时寄存器原取 v16-v23 中本指令没写出的，不看是否分给了别的虚拟寄存器。现在分配出现 FPR 溢出时，按一条指令同时用到的溢出 FPR 值的最多个数，从 v16-v31 中本函数没直接写出的取寄存器禁用、重新着色，重写只用这几个。
- R5-2：无帧时 GPR 溢出到 NEON 寄存器，落脚的 d 寄存器另外避开分给 FPR 虚拟寄存器的（替换后才出现）与 FPR 溢出临时寄存器。
- R5-3：重物化要求 def 是同一基本块里的一条链（恰好一条 MOVZ/MOVN 起头，其后只有 MOVK）。两条路径各自 MOVZ 时原先把两条连放，取到后一条的值。

**实测**。评审的复现：fpr40all/fpr40 bad 8000→0、ne_34_20 8000→0、remat26/30/40 1000→0；review-2/e2e 的 SABAL、gather、gath2、PACIA、SCLAMP、BIC 输出按读写正确。crypto/asm 44/44（Apple、ELF）、ASMP_SCHED=1 44/44、example 38/38 与改前逐字节相同；regen.sh check 为既有两处 DRIFT（keccak、p256）；全套件 747 测 1 错（既有 gnu-writer 语料把 x86 .asm 当 AArch64 解析）。新增 test/regalloc-roles-e2e-test.rkt、test/regalloc-spill-native-test.rkt，use-def-test、mrs-grammar-test 补例。

## 11. 评审 1 B 组：溢出重写、ABI 与寄存器编号约束（2026-11-08）

**溢出临时寄存器与帧**：
- R5-4：omul 一类 ABI 不禁用 x16/x17。分配出现 GPR 溢出且 x16/x17 可分配时，先禁用它们再着色；重写时临时寄存器还避开指令前后活着的物理寄存器（用户直接写的 x16/x17）。
- R5-5：手写序言（`stp x29, x30, [sp, #-16]!`）、没有 `.restore` 时，插入的 `sub sp` 在弹出帧记录（`ldp x29, x30, [sp], #n`）之前还回；找不到还回的位置时报错。
- R5-6：用户把 `[x29, #-k]` 当局部量时，溢出槽排在最深的 k 之下（这一段一并由插入的 `sub sp` 预留）。
- R5-9：FPR 溢出槽偏移超出 -256 时地址物化进空闲 GPR（没有就借一个，压栈包住）。
- R5-12：naked ABI 禁用 x18（Apple 平台保留）。
- R5-7：`is-sp-reg?` 只认 GPR（`add z31, z31, z6` 原先被当成写 sp）。
- 新发现：`.save all` 只保存本函数用到的被调者保存寄存器，调用声明了别的 ABI 的函数时（aapcs64 函数 bl 一个 omul 函数）不保存被调方可改的 x19/x20。现在按被调方声明的 ABI 把它不保存、本函数要保存的也算进 `all`。

**可伸缩值的溢出（R5-8）**：z 原先按 128 位 q 存取（VL > 128 丢高位），谓词当 GPR 存取（`whilelo p16.s`、`str x16`，汇编器不收）。现在 z 与谓词进按 VL 计的溢出区（`pipeline/util/regalloc/sve-spill.rkt`）：定长溢出区之下 `addvl sp, sp, #-K`；z 槽 `[Xb, #-(j+1), mul vl]`，谓词槽以 PL 为单位排在 z 槽之下；谓词临时寄存器按需从 p7 往下禁用（控制谓词字段多为 3 位）。栈平衡检查另记 addvl 的 VL 个数。输出 clang 与 GNU as 都收；**本机无 SVE，运行时未验证**。

**虚拟寄存器的编号约束（R1-11）**：校验时虚拟寄存器按出现序取替代编号，字段比寄存器堆窄（MUL 按 .H 元素的 `<Vm>` 只有 V0-V15、SVE 按元素的 `<Zm>`）、成对（CASP `<Xs>, <X(s+1)>`）、对齐（SME2 多向量列表）对它们恒过，分配出的寄存器汇编器不收。
- `grammar/util/reg-constraints.rkt`（纯）：对字段窄于寄存器堆或有序列的编码，逐个试编号（其余虚拟寄存器放在不冲突处、列表连续），求出每个虚拟寄存器操作数可取的编号与须连续的组及首个编号；结果缓存在 `grammar/component/use-def.rkt`（接口新增 `register-constraints/cached`、`instruction-encoding/cached`）。
- 分配：编号限制化成与不可取物理寄存器的干涉；组带对齐。组着色改在物理编号上找连续与对齐（原先在颜色上找，x16-x18 禁用时颜色 15、16 是 x15、x19）；组的成员不参与合并（原先合并后的成员颜色别的结点看不到，CASP 的 x.a 与 x.c 分到同一寄存器）。
- 校验与匹配：替代编号从 0 起不成时，再试 4、8、16 起（与物理寄存器并用时从 0 数会错开对齐）。
- 重写后，有编号约束的指令再按 MRS 查一次，不合时报错（溢出临时寄存器 v16 起不满足 V0-V15 时）。
- 须为不同寄存器的两个操作数另给 `'distinct` 约束，见 §20。
- 同一个虚拟寄存器在几个寄存器列表里（`st1 {v.a, v.b}`、`st1 {v.b, v.c}`）时，按它在各列表里的位置把这些组并成一组（`{a, b, c}`）；同一位置落了两个不同的寄存器、或对齐要求在合并后的起点上合不起来时报错（`interference.rkt` 的 `merge-overlapping-groups`）。原先各成一组，后着色的覆盖先前的颜色，输出 `st1 { v3.16b, v5.16b }`（评审 2 R-17）。重写后的复查也覆盖含虚拟寄存器的寄存器列表（原先只查有编号约束的编码）。

**R3-2**：虚拟寄存器名只收字母、数字、下划线；原先 `x.n!` 读成名为 `n!` 的寄存器，写回记号丢失。

**实测**。评审 5 的程序（`scratchpad review-5/t`）：omul n=40 包装后 bad 33000→0；手写序言 m30man、FP 局部量 fpl30 由段错误到 bad=0；f60 由内部错误到 bad=0；naked n=40 不再用 x18。CASP 与 MUL .H 按元素用虚拟寄存器在压力下分配，运行结果与 C 一致。新增用例在 test/regalloc-spill-native-test.rkt（16 例）与 test/regalloc-roles-e2e-test.rkt（可伸缩溢出、`x.n!`）。

## 12. 评审 1 C 组：校验的误收与误拒（2026-11-08）

验收标准不变：clang 21（llvm-mc）与 GNU as 2.42 都收的行收，任一拒的行拒。

**no-syntax 一律拒**（R1-3、R3-3、R3-4、R1-10）：`'mrs` 模式下 MRS 语法匹配不上的行原先回退旧实现，旧实现误收浮点常数（`fmov d0, #0.1`）、`ptrue p0.s, #32`、`chkfeat x0`、`ld1 {w0}[1]` 等，且这些行里的架构名仍按标号处理（`prfb pldl1keep, …` 报未定义标号）。现在 `'mrs` 模式下报错；旧实现只在 `'compare` 模式对照。为此先补 MRS 写法与两个汇编器都收的拼写之间的差（`normalize.rkt`）：`#+4`、`#- 4`、`# -4`、`lsl#12`、`[ x1 ]`、`{ v0.16b }`、内存操作数的 `, lsl #0]`、AdvSIMD/标量 `fcm<cc> …, #0`（换成 `#0.0`；SVE 与 `fcmp` 不换，clang 拒）、PSEL 的 `pn8, pn9`（两个都写 pn 时换成 p；只写一个 GNU as 拒）、`uxtb x0, w1`（换成 w 目的，结果相同）。虚拟寄存器改在转小写之前编号：名字区分大小写（与解析器同），原先 `w.km` 与 `x.Km` 编成同一个号，新加的写回重叠检查因此误拒 `crypto/asm/cast5.asm`。SVE 的 `<pattern>`、`<prfop>` 数值写法补 `#`（`cntb x0, #31`，MRS 写成不带 `#` 的整数；`compile.rkt` 更正 7）。

**取值**（`check.rkt` 的 value-rule）：
- R1-1 多寄存器 `#imm, MUL VL`：值须为寄存器个数 n 的倍数，值/n 在字段内（`ld2d … #2, mul vl` 收、`#1` 拒）。
- R1-2 下标与 `<T>` 共用 imm5/imm4/tsz：上限按 `<T>` 或文本里的元素定（`dup v0.4s, v1.s[4]` 拒、`dup z0.b, z1.b[63]` 收）；EXT 的 .8B 0–7；SVE DUP（索引）64/字节−1；DUPQ 16/字节−1；PSEL 16/字节−1；FCMLA。
- 浮点常数（R1-3）：FMOV（标量、向量、SVE）立即数须能编码为 imm8；`compile.rkt` 把 FMOV 浮点写法的 `<imm>` 改指 `Real`。
- SVE DUP/CPY 立即数：评审 2 V-9 改为与 MOV 别名共用一条规则，见 §25。MOV（ORR 别名）须是位掩码立即数。
- 其他：`msr daifset/daifclr` 0–15、其余 PSTATE 字段 0–1；LD64B/ST64B* 的 `<Xt>` 为 ≤22 的偶数；MOVT ZT0 的 `<offs>` 0–56 步 8；SVE 计数 `mul #` 1–16（R3-5）；DSB nXS 的 `#imm` ∈ {16, 20, 24, 28}；PRFM（寄存器偏移）`#imm` 0–23；四寄存器窄化移位（SQRSHR 等 `_mz4_`）按源元素 1–32/1–64；整数写的 PC 偏移：分支与 LDR 字面量为 4 的倍数、ADRP 为 4096 的倍数。

**寄存器编号**（`check.rkt` 的 register-number-violations）：
- R1-6 `x31`/`w31` 不是寄存器名（LDFF1 `[Xn, Xm]` 的 `<Xm>` 两个汇编器都收，例外）。
- R1-9 写回寻址的基址也是传送寄存器、LDP 两个目的相同、STXR/STXP 状态寄存器与传送/基址重叠、MOPS 三个寄存器不两两不同：拒（按编码的 pair-rules 表，LDP/LDPSW/LDNP/STP 的规则不同，逐条对过 clang 与 GNU as）。
- R1-7 成对寄存器以 xzr 开头：只有 SYSP/TLBIP 收 `xzr, xzr`；CASP/MRRS/MSRR 的 `x30, xzr` 一类由 `compile.rkt` 生成带 XZR/WZR 候选的副本后按 31 号查。
- R1-8 ZERO 瓦片号按元素（.B 0、.H 0–1、.S 0–3、.D 0–7）；`.H` 补瓦片列表。
- IC/TLBI 的寄存器有无按操作名（`*all*` 不带）；TLBIP 必须带寄存器对；SYSP 的 Cn 为 C8/C9。
- MOPS 的寄存器（SET* 的值 `<Xs>` 除外）与成对原子（LDSETP、SWPP、RCW*P …）的寄存器不能是 xzr。

**重定位**（R1-5）：只在 `<label>`、ADD 立即数（`:lo12:`）、LDR/STR/PRFM 无符号偏移、MOVZ/MOVK/MOVN 处收；原先任何整数位置都收（`and x0, x1, #:lo12:s`）。

**寄存器列表区间**（R1-4）：`{a-b}` 两端须同种类、同元素后缀且 a ≠ b（`normalize.rkt` 与 `gnu-parser.rkt` 都查）。

**系统寄存器**（R1-13）：`gen-sysreg-table.rkt` 展开带下标的族（`pmevcntr<n>_el0`、`amevcntr0<m>_el0`、`brbinf<n>_el1` …），表由 676 个名字增到 1515 个（新增 839 个，原写 551，评审 2 S-10 指出；2026-11-11 用 llvm-mc 23.1.5 复测全部 1515 个：按名字收 1158 个，编码与表逐个相同、0 不一致，其余 357 个 LLVM 不认这个名字，按通用名 `s<op0>_<op1>_c<n>_c<m>_<op2>` 写时 1515 个都收）；另生成 `sysreg-access.rktd` 记读写方向。MRS 只收可读的、MSR 只收可写的、MRRS/MSRR 只收 128 位的；通用名 `s<op0>_<op1>_c<n>_c<m>_<op2>` 的前导零拒（clang 拒）。

**匹配与解析**：`match.rkt` 的可省空白在字母与字母数字之间不可省；`gnu-parser.rkt` 读 `#-0x10`、`#- 4`、`# -4`、`lsl#12`/`uxtw#2`、二段写法的 `mul`。

**实测**：
- 评审的合成探测（p0 879 行、q 5627 行起）：p0 879→2、q 5627→113，余下全是 GNU as 2.42 不认识的编码上的 `x31`（见下）。
- 评审手写批次 1180 行（clang∧gas 逐行判定）：C 组开始时不一致 164 行，现 58 行：GNU as 2.42 缺特性 36、解析器不收的表达式 10、两个汇编器都不认识的 MRS 指令 7、LD2Q–LD4Q 首寄存器 2、TME 2、`s1_` 通用名 1（均见下）。
- 补充批次 t1–t16 共 614 行：不一致 19 行，同属上述几类。
- `test/mrs-grammar-test.rkt` 新增「评审 1 C 组」用例（收 39、拒 37，每行按两个汇编器逐行判定过）。

**与 clang∧gas 的已知出入**（有意保留）：
- GNU as 2.42 不认识的编码（报 “selected processor does not support” 或未知助记符，或报与特性无关的操作数错误）按 ARM ARM 与 clang 判：FP8 `fdot`/`fmlalb`、SME2 `bfmla`/`fadd za.h`、`fmopa za.h`、`ld1q`/`st1q`、`luti` 跨步列表、`movaz`、`zero za.d[…]`、`extq`、`msr pm`、`spmevcntr<n>_el0`；这些编码上的 `x31` 拒（clang 收为 31 号，ARM ARM 无此名）。
- LD2Q–LD4Q/ST2Q–ST4Q：GNU as 2.42 要求首寄存器为 n 的倍数、不回绕；ARM ARM 与 clang 无此限制，按后者收。
- 两个汇编器都不认识的 MRS 指令（`gic`/`gsb`/`plbi`/`mlbi`、`sqshrun_z_mz2_`）按 MRS 收。
- TME 的 `tcancel`/`tstart` MRS 无编码（FEAT_TME 已从 ARM ARM 撤下），拒。
- `mrs x0, s1_0_c0_c0_0`、`mrs x0, s0_0_c0_c0_0`：op0=1、0 不在 MRS 编码里（o0 只给 2、3），两个汇编器按 SYSL 编码收；拒（评审 2 V-25 补 s0_）。
- 解析器不收的写法：符号加常数、`.` 表达式、带引号的名字、`:abs_g*:` 与 TLS 一类修饰——§14 已支持。

## 13. 评审 1 D 组：结构、单一来源与随之查出的缺陷（2026-11-08）

**结构**（`docs/design-structure.md` §5–§6 同步）：
- R4-1：6 个模块里只打印、跑不起来的 `module+ test` 去掉，所示内容改成 `test/branch-info-test.rkt`、`test/control-flow-test.rkt` 与 `test/use-def-test.rkt` 的断言；structure-test 禁止模块里有 test 子模块。
- R4-3：util 纯度按顶层形式读（值定义右侧在 lambda 体外的可变构造、不带端口写标准输出、`dynamic-require`），检查本身有用例；`x86/util/spec.rkt` 的寄存器表改为不可变。
- R4-2：x86 的接口由 `driver/wiring-x86.rkt` 装，x86-as 装载的 rktasm 模块 67→10、`--help` 0.09→0.05 s；系统寄存器表第一次查时才读。
- R4-4 路径字符串与生成头、R4-6 关键字转发改为与实现同签名、R4-7 拆分工具残留（require 在文件头注释之前、超长的转发与 impl 行）。R4-5（REFACTOR 提交夹带修复）是已提交的历史，未改写。

**单一来源**（评审时的问题：为什么多是特判——同一事实各处各算、分派以 else 兜底、扩展没有测试）：
- 寄存器种类 → 寄存器堆：`parser/util/ast.rkt` 的 `register-kind-file`，未知种类报错；原先约 15 处各写一份并以 else 兜底（pn 落进 GPR，即 R3-7 `.save pn8` 存 x8）。ast-reg → reg-id 的 4 份合为 `pipeline/util/regalloc/types.rkt` 的 `ast-reg->reg-id`。
- 调用会改写的寄存器：`pipeline/util/regalloc/call-clobbers.rkt`，被调方有声明 ABI 时为其不保存的全部（num-regs 去掉 preserved），否则按调用方约定。原先三处各算：干涉用 allocatable − preserved（漏了 aapcs64 禁止分配却照写的 x16/x17，omul 调用方把跨调用的值放进去，本机 1000/1000 错）；无帧的 NEON 溢出用被调方推断的 FPR 写集（推断在被调方分配之前，漏了它分到的 v16–v31，本机 100/100 错）；`.save all` 用 num-regs − preserved。两处错码在本分支之前即存在。

**随之查出并修的缺陷**：
- `extract-branch-target` 对非分支抛 contract violation（`return` 宏是 `(begin v)`，不返回）。
- 具名系统寄存器只在大写时翻成结构式（小写的 `mrs x0, spmevcntr0_el0` 原样输出，GNU as 2.42 拒）；翻译只用于寄存器形式，MSR 立即数形式的 PSTATE 字段不翻（原先大写 `msr PAN, #1` 输出 `S3_0_C4_C2_3, #1`，clang 拒）。
- `.save`/`.restore` 的 z 与谓词：只存它们时整个被丢掉；与 GPR/FPR 同存时 GPR 存进可伸缩区、与谓词槽重叠，恢复从定长区读；谓词槽以 VL 计而 `mul vl` 以 PL 计，落进 z 槽。现在可伸缩区在定长区之上，z 槽以 VL、谓词槽以 PL 排在 z 槽之后；中途的 save/restore 在有定长区时取不到可伸缩槽，报错。

**次要项**：R3-6（`pn.` 开头的标号与函数名被拒，B2b 的回归）；R3-8（寄存器区间里的虚拟寄存器、括号不配对各有明确报错，不再附 "按 MRS 语法合法"；没有编码匹配时列出该助记符按操作数种类最接近的几种写法，`grammar/util/syntax-text.rkt`）；R3-9（列表里的寄存器组写成区间；虚拟寄存器组在分配前拒绝，分配只给首个寄存器定号）；R3-10（gnu-writer 写下标）；R5-11（legacy 校验 `mov sp, #逻辑立即数` 按 ORR 查）。

**门禁**（D 组末，gate d1）：crypto/asm 44/44（Apple、ELF，开关 ASMP_SCHED 两种）与 example 38/38 与 B 组提交逐字节相同；`regen.sh check` 只有既有的 keccak/p256 漂移；全套件 784 个测试，1 个既有错误（gnu-writer 的 x86 语料）。

**测试**：`test/register-class-matrix-test.rkt` 让 GPR、SIMD/FP、SVE z、谓词各过一遍寄存器压力下的溢出、编号受约束的组（CASP、连续列表、MUL .H 的 Vm、SME2 对齐、WHILELO 一对）与 `.save/.restore`，以 clang 收下为判据；新增 `test/save-scalable-test.rkt`、`test/register-kind-test.rkt`，`test/regalloc-spill-native-test.rkt` 加 omul 跨调用 x16/x17 的本机对照与无帧 NEON 溢出跨调用的报错。

## 14. 符号表达式（2026-11-10）

§12 列为解析器边界的写法改为支持，用法见 `docs/gnu-frontend-syntax.md`「符号与 relocation」。按值是否依赖本函数的输出布局分两类：

- **不依赖**（由链接器解析）：外部与数据符号的加数（`ast-label` 新增 `addend` 字段）、带引号的名字、只有 ELF 有的 41 种重定位修饰（`parser/util/ast.rkt` 的 `elf-only-relocations`）。每种修饰可写的位置由 828 行对拍（46 种修饰 × 18 种指令位置，clang 21 ELF 与 GNU as 2.42）定成 `grammar/util/check.rkt` 的 `relocation-positions`；`:got_page_lo15:` 两者都不收，不收。带加数的各修饰在代表位置上两者都收。Apple 输出：只有 `@PAGE+N`、`@PAGEOFF+N` 与 `b/bl sym+N` 汇编得过（llvm-mc 实测），其余报错；ELF 才有的修饰报错。立即数位置的修饰后面跟移位时输出写 `#`（`#:tprel_hi12:tv, lsl #12`；不写 clang 拒）；MOVZ/MOVK/MOVN 的修饰再写 `lsl` 两者都拒，校验报错。
- **依赖**：`.±N`、本函数标号±N、数字局部标号 `1:`/`1f`/`1b`，在前端改写成合成标号（`parser/util/local-refs.rkt`），不做发射后的重定位解析，也不只报警告——两者都会生成错误代码。本机实测：40 个值同时存活、`cbz x0, .+8` 跳过的指令前插了溢出的重新装载；改写成标号的输出 0/200 错，同一输出把目标换回字节偏移 `.+8` 则 100/200 错。

顺带修的两处缺陷：
- C 组之后 Apple 写法的重定位输入（`sym@PAGEOFF`）被校验拒（MRS 匹配不上 `@`）；现在校验前改写成 GNU 写法。
- GNU 输入 `adrp x0, sym`（不写修饰）在 Apple 输出成 `adrp x0, _sym`，clang 拒（"ADR/ADRP relocations must be GOT relative"）；现在读成 `PAGE`，输出 `_sym@PAGE`。

**对拍**：1573 行合并批次不一致 73→64，解析器表达式的 9 行转为一致；余下的 `b .+8` 是单行测试里目标落在函数外（按设计报错，汇编器不看函数边界）。828 行修饰对拍不一致 1 行：`adrp x0, :pg_hi21:sym` clang 拒、GNU as 收，rktasm 收下并输出成 `adrp x0, sym`（两者都收）。测试 `test/symbol-expression-test.rkt`（9 例，含上述本机运行）。

## 15. SVE 运行时验证（lan-150，2026-11-10）

此前 z/谓词的溢出（§11 R5-8）与 `.save` 的可伸缩区（§13）只查了输出能否汇编（本机无 SVE）。在 lan-150（HiSilicon，实现者 0x48、part 0xd02；SVE，无 SVE2/SME；默认向量长度 256 位；gcc 12.3.1、GNU as 2.41）上运行，C 逐值对照，每例 200 组随机数据，用 `prctl(PR_SVE_SET_VL)` 在 128 与 256 位下各跑一遍：

| 生成器 | z 溢出（40 个 z 同时存活） | 谓词溢出（20 个谓词，Pg 限 p0–p7） | `.save x19, d10, z8, z9, p4, p5` + 溢出 |
|---|---|---|---|
| A 组提交（B 组修复前） | VL=128 0 错；VL=256 200/200 错（z 按 q 存取） | 生成失败（内部错误） | 段错误 |
| B 组提交 | 0 错 | 0 错 | 段错误（GPR 存进可伸缩区） |
| 当前 | 0 错 | 0 错 | 结果 0 错，6 个被保存寄存器 0 错 |

运行中查出并修了一处：用 `.frame` 建帧的函数不能溢出 z/谓词（溢出改写只认 `mov fp, sp`），见 `cb91419d0c`。

`test/sve-runtime-test.rkt` 把这三例做成测试：只在有 SVE 的 Linux/aarch64 上跑（其余平台跳过），在内核接受的每个向量长度下运行。在 lan-150 上用它自己的 Racket 9.3.5 编译本树并运行此测试：内核接受的向量长度为 128 与 256 位，两者全部 0 错。

## 16. 评审 2：重定位位置按目标文件重新对拍（2026-11-10）

评审 2 V-6：§12 与 §14 的对拍里 clang 用 `llvm-mc` 而没有 `-filetype=obj`，fixup 阶段的错误（"invalid fixup for 8-bit load/store"、"4 byte … relocation is not supported in LP64"）没出现，`:got_lo12:` 一类被当成各宽度都收。C 组缓存 2635 行用 `-filetype=obj` 重判，clang 判定变化 15 行，都是重定位行。

重新生成矩阵：48 种修饰 × 47 个位置的全组合（ADRP/ADR、ADD/ADDS/SUB、21 种 LDR/STR/PRFM 宽度、LDUR、MOVZ/MOVN/MOVK/MOV 各 32/64 位、7 种字面量、B/BL/CBZ），加 PC 相对位置（CBNZ、B.cond、TBZ/TBNZ、ADR）与修饰别名的补测，去重后 2304 行，clang（`-filetype=obj`）与 GNU as 2.42 判定存于 `test/fixtures/relocation-oracle-elf.tsv`。父提交上 rktasm 不一致 195 行：误收 GOT/TLS 的 lo12 用于非 8 字节访问（V-6）、`mov` 别名（V-13）、`:lo12_nc:` 一类两个汇编器都不认识的修饰（V-14）；误拒字面量的 W/S/D/Q/LDRSW/PRFM 与 CBZ/CBNZ/TBZ/TBNZ（V-22）。修后只剩有意的 `adrp x0, :pg_hi21:sym`（GNU as 收、clang 拒，输出不写修饰）。

Apple（评审 2 F-4、F-8）：只看 clang 汇编不够，链接时 ld 才拒。4 种 Mach-O 重定位 × 40 个位置与 7 种加数 × 6 个位置，clang 汇编后与定义符号的 C 目标文件链接，判定存于 `test/fixtures/relocation-oracle-apple.tsv`（182 行）。父提交上不一致 50 行：`@GOTPAGE` 写进字面量 LDR/CBZ/TBZ、`@GOTPAGEOFF` 用于非 `ldr Xt`、`@PAGEOFF` 用于 PRFM、负加数、≥2^23 的加数、LDR 的 `@PAGEOFF+N` 不是访问宽度的倍数。修后只剩有意拒的 `b`/`bl sym@PAGE` 一类 8 行。Apple 的检查仍在输出阶段（`codegen/util/emit.rkt` `apple-relocation-violation`），报错加了源码行号。

测试 `test/relocation-oracle-test.rkt` 读两份数据逐行比对，父提交上两项都失败。

## 17. 评审 2 V-10：no-syntax 改拒后的回归（2026-11-10）

C 组把"没有 MRS 写法"的行由回退旧实现改为拒（§12），原先能汇编、两个汇编器都收的 183 行被拒。根因与改法：

- **通用寄存器 31 号**（约 120 行：`rdvl xzr, #-1`、`decp xzr, p15.b`、`whilelo {p14.h, p15.h}, xzr, xzr`、`ld1b {z23.b, z31.b}, pn15/z, [sp, xzr]`）：MRS 的 `<Xd>`、`<Xm>`、`<Wdn>` 一类规则写成 `"X" 数`，只在部分编码另列 XZR 候选。`compile.rkt` 第 5 条改为对所有编码补 XZR/WZR 候选，`<Xn|SP>` 一类（31 号是 SP）、已列 XZR 的、字段不足 5 位的（SME 的 `<Wv>` 选择寄存器）不补。31 号另有含义的由数据排除：MRS 把 "Rm == 11111 是另一种编码" 写在指令 condition 里（`Rm != '11111'`，A64 126 处），编译时提取为编码的 `excluded`，`check.rkt` 第 11 条按寄存器号拒。另外三处原先只看数字、不认 xzr 的检查补上 31 号：LD64B 的 `<Xt>` 偶数且 ≤ x22、STXR/STXP 的状态寄存器与传送寄存器同为 ZR、同一字段的两个 display 须同号（`sqdecb xzr, w0`）。
- **只用于校验的写法改写**（`normalize.rkt`）：`#0x0` → `#0`（MRS 的 `#0`、`#0.0` 是字面量）；小数去掉尾随的 0（`#0.500000000000000` → `#0.5`）；扩展写明 `#0`（`uxtw #0]` → `uxtw]`）；SVE INCP/DECP 一类 Z 形式的谓词不写元素（`decp z31.d, p7`）补上；SVE 浮点立即数写成整数（`fsub …, #1`）补 `.0`；`dup/cpy/mov z0.d, sp` 写成 MRS 的 `<R><n|SP>` 拼法 `xsp`；`uxtw Xd, Wn` → `ubfm Xd, Xn, #0, #31`、`bic Rd, Rn, #imm` → `and Rd, Rn, #~imm`（`custom-aliases.rktd` 第 1 类，原先靠回退旧实现）。
- `ldr x24, #:got:sym`：重定位位置检查不认修饰前的 `#`。
- **保持拒**：`mrs/msr S0_…`、`S1_…`：op0 = 0、1 不在 MRS/MSR 编码里（o0 只给 2、3），clang 编成 0xd5202000 一类 SYS/SYSL 编码。

**对拍**：
- 183 行修好 181 行，余 2 行为上面保持拒的 `S0_`。
- 通用寄存器探测：LLVM MC 测试里两个汇编器都收、rktasm 也收的行，逐个通用寄存器操作数换成 xzr/wzr，按（编码, 操作数位置）去重，共 3736 行，覆盖 1934 个编码。clang（`-filetype=obj`）与 GNU as 判定后 rktasm 不一致 0 行。补 XZR 候选后中间一版误收 426 行，按上面的排除与检查降到 0。
- LLVM MC 语料 43,062 行：与评审时相比不一致 4321 → 4090 行，修好 231 行，新坏 0 行。
- 测试 `test/validation-oracle-test.rkt`，数据在 `test/fixtures/validation-oracle.tsv`，共 3950 行；父提交上 zr 不一致 167 行、v10 191 行。

**教训**：批量判定脚本把内部异常记作"拒"，`ld64b xzr` 在 `range-message` 里崩溃（取不到数），被当成拒收，与参考工具"恰好一致"。测试改用 `parse-string` 直接跑，崩溃会报错。

## 18. 评审 2：分配、前端的其余本分支项（2026-11-10）

- **R-6**：omul 一类 ABI 可分配 x16/x17。原先只有 GPR 溢出时才先禁用它们再着色，但 FPR/z/谓词溢出的越界槽地址与可伸缩区基址也物化在 x16，分到 x16 的值被覆盖（nv=50、ng=24 本机 1000/24000 错）。现在有任何溢出就禁用。
- **R-2**：组着色（CASP 的寄存器对、寄存器列表）不看跨调用，CASP 对跨 `bl` 落在被调方改写的 x6/x7（本机 1000/1000 错）。"跨调用值可用的颜色" 抽成一个函数（`call-safe-colors`），单个着色与组着色共用；FPR 列表跨调用落在 v8–v15 的保存宽度问题（R-3）随 ABI 三类契约一并处理。
- **V-1**：整数 PC 偏移改写成合成标号（`parser/util/local-refs.rkt`），`adrp` 的整数偏移报错。
- **V-12**：`#+4` → `#4` 只对整数（原先套到浮点，`fmov d0, #+1.0` clang 拒而 rktasm 收）。
- **F-1**：`parse-number-token` 只收精确整数。`string->number` 把 `2f+8` 读成单精度指数 2.0e8，`.quad 2f+8` 原先输出成 `.8byte 200000000.0`。浮点由 `parse-real-token` 读，它也收 `#.5`。
- **S-4**：`test/register-class-matrix-test.rkt` 加结构判据：溢出用该类自己的指令（z 用 `str z … MUL VL`），CASP 两对偶数起且不同号，列表连续，SME2 组对齐，`MUL .H` 的 Vm ≤ v15，WHILELO 一对连续。在 fbec410b21（z 按 q 溢出）上新判据报 "SVE z: 没有 z 溢出"；原判据只看 clang，照过。
- V-1 的代价（LLVM MC 语料复核）：此前收下的 9 行改为报错，都是整数 PC 偏移。其中 4 行目标落在单行测试函数之外（`b.lt #-4`）；5 行是 `adr` 的字节偏移不是 4 的倍数（`adr x0, 3`、`adr x9, #1048575`）：目标在一条指令中间，块重排后没有对应位置。

## 19. 评审 2：前端次要项（2026-11-10）

- **F-5**：`sym@page` 校验前改写成 `:pg_hi21:sym`（原先改成裸 `sym`，`ldr/adr/b` 带 `@PAGE` 校验通过而 ELF 输出丢了重定位），由位置表只许 ADRP；`@pageoff` 一类后缀不分大小写（clang 收小写）；数据里的重定位修饰（`.quad :lo12:sym`、`.quad sym@PAGE`）报错，两个汇编器都拒。
- **F-6**：ADRP 的 `.` 与数字标号同样记成页重定位（原先除外，Apple 输出缺 `@PAGE`，clang 拒）；匹配器的符号收 `1f`/`1b`（`:lo12:1f`、`1f + 4` 两者都收，原先误拒；标号正则原先把 `[0-9]+[fb]` 单列为第一个分支，只吃掉 `1f`）；`1F`/`1B` 报错（原先转小写收下，两者都拒）。
- **F-9**：`__asmp_` 开头的名字（定义与引用）留给合成标号，报错。原先用户同名标号与合成标号合并，分支目标静默改变。
- **F-10**：与寄存器同名的符号（`bl "x0"`）输出时加引号；带引号、含 `[ ] { } !` 的名字不再读成 `ast-form`。
- **F-13**：`sym@PAGE+bad` 报 "符号加数须为整数: +bad"（原先 "invalid symbol: x+bad"）；指令引用另一个函数里的数字标号报 "目标在另一个函数里"（原先 "未定义的标签 __asmp_n1_0"；评审 3 F-13：目标在所有函数之外时，即模块级数据段的 `1: .quad 42`，原先也报这一条，两个汇编器都收，现在照常引用，ELF 在 aarch64 Linux 上运行得 42）；顶层的 `1:` 不再当函数名（原先 "function '1' 名字非法"）。
- **F-15**：寄存器列表里元素后缀的大小写不一致（`{v0.S, V1.s}`）报错。clang 拒（"mismatched register size suffix"），GNU as 收。
- **输出补块**（修 F-6 时发现）：发射器只输出从入口沿控制流可达的块。标号被 `adrp/add :lo12:/adr/ldr` 字面量取地址、控制流却到不了的块被丢掉，引用它的指令指向不存在的标号（clang 报 "assembler local symbol not defined"）。现在入口遍历之后，按块号补出这些被引用的块。

## 20. 评审 2：须为不同寄存器的操作数（U-6/V-2、V-3，2026-11-10）

**缺陷**。§12 R1-9 的重合检查（写回基址与传送、LDP 两个目的、STXR/STXP 状态与传送/基址、MOPS 三个寄存器）只查写出的寄存器号；虚拟寄存器按出现序取替代编号，恒过。源只在本条指令里活着、目的之后不再用时，分配器把它们分到同一个寄存器：

| 源 | 父提交输出 | clang | GNU as |
|---|---|---|---|
| `stxr w.s, x.v, [x.p]`（x.v、x.p 之后不用） | `stxr w0, x0, [x1]` | 拒 | 收 |
| `stxp w.s, x.v, x.u, [x.p]` | `stxp w0, x0, x1, [x2]` | 拒 | 收 |
| `ldr x.a, [x.b], #8`（都不再用） | `ldr x1, [x1], #8` | 拒 | 收 |
| `ldp x.a, x.c, [x.b]` | `ldp x1, x1, [x1]` | 拒 | 收 |
| `ldp x.a, x.c, [x.b], #16` | `ldp x1, x1, [x1], #16` | 拒（基址） | 收 |
| `ld64b x.t, [x3]`，x.k 活在其后 | `ld64b x0, [x3]`，x.k 在 x1 被改写 | 收 | 收 |

**改法**。
- `grammar/util/reg-relations.rkt`（纯，新）：重合规则表（原 check.rkt 的 pair-rules 与各条件）收成 `distinct-register-pairs`：编码 × 绑定 → 须为不同寄存器的绑定对与消息。`check.rkt` 对写出的号报错，`reg-constraints.rkt` 对至少一个是虚拟寄存器的对给出 `(list 'distinct reg reg)`（内存操作数取基址），`interference.rkt` 连两者的干涉边（物理寄存器也成为图顶点，排除该颜色）。组件缓存的门槛由 `register-number-constrained?` 改为 `register-constrained?`（编号受限或有互异规则）。
- 同一条指令定义的寄存器两两干涉，之后不再用的也算（原先只与活出的连边）。LDP 前/后变址、LDNP、LDXP 的 Rt = Rt2 两个汇编器都收，校验不拒；但 ARM ARM 记为 CONSTRAINED UNPREDICTABLE（可取 UNDEFINED），分配器不生成。
- LD64B/ST64B/ST64BV/ST64BV0 的 Xt 是虚拟寄存器时报错（`collect-encoding-constraints`）。ST64BV/ST64BV0 的状态寄存器落在 Xt..Xt+7 里、LD64B 的基址落在其中两个汇编器都收，不加约束。

**验证**。`test/regalloc-roles-e2e-test.rkt` 的 6 例检查对应寄存器两两不同且 clang 收，另 1 例检查虚拟 Xt 报错；父提交上失败。校验侧 `mrs-grammar-test`、`validation-oracle-test`（3951 行）不变。

## 21. 评审 2：movprfx 与其后一条之间不插指令（U-7，2026-11-10）

**缺陷**。MOVPRFX 与其后的破坏性指令之间不能有别的指令（ARM ARM CONSTRAINED UNPREDICTABLE；clang 拒 "instruction is unpredictable when following a movprfx"）。调度已把两条都当屏障（评审 1 R2-7），但寄存器分配之后的两处插入不知道：
- 溢出重写（`rewriter.rkt`）逐条处理：后一条的源溢出时装载插在两条之间，movprfx 的目的溢出时存回插在两条之间。父提交上 40 个 z 值的链式加法有 21 处不相邻，链接失败。
- 重载拆分（`remat-split.rkt`）在使用点前插重载：movprfx 后的 `cpy z.t.d, p0/m, x.c` 读跨调用的 x.c 时，`ldr x9, [x19, #8]` 插在两条之间。

**改法**。
- `semantic/util/prefix.rkt`（纯，新）：`prefix-instruction?`，调度、溢出重写、重载拆分共用。
- 溢出重写把 movprfx 与下一条当一组：装载（含重物化配方）都在 movprfx 之前，存回都在后一条之后；临时寄存器一张表，movprfx 写、后一条读的目的经同一个临时寄存器传递，不装载；借用寄存器、压栈弹栈包住整组。FPR/谓词临时寄存器个数（`spill-temps-needed`）按整组算（原先按单条，整组要 3 个时报池子不够）。
- 重载拆分遇到 movprfx 先留着，下一条的重载插在它前面。

**验证**。`test/regalloc-roles-e2e-test.rkt`：32 个 z 值、`w_i = v_i + v_(i+1)` 全部活到最后（源与 movprfx 的目的都溢出），31 对全部相邻且 clang 收；重载拆分一例 movprfx 后紧跟 cpy。`test/sve-streaming-native-test.rkt` 在流模式（Apple M5，SVL 512）运行链式 40 值与 wide 32 值两例，0/1600 错；父提交上前者链接失败。

另：溢出区超过 31 个 VL 时预留写成 `addvl sp, sp, #-44`（立即数范围 [-32, 31]），见 §22。

## 22. addvl 的立即数范围（评审 2 之后发现，2026-11-10）

**缺陷**。可伸缩溢出区（§11 R5-8）与 `.save` 的可伸缩保存区都用一条 `addvl sp, sp, #∓K` 预留与还回 K 个 VL。`addvl` 的立即数范围是 [-32, 31]：
- 溢出 40 个 z 值时 K = 44，输出 `addvl sp, sp, #-44`，clang 与 GNU as 都拒；
- `.save` 30 个 z 与 16 个谓词时 K = 32，预留 `#-32` 可以，还回 `addvl sp, sp, #32` 被拒。

评审 2 没有列出；做 U-7 的测试（§21）时 40 个 z 值的用例暴露。

**改法**。`sve-spill.rkt` 的 `sve-adjust-instructions` 按 [-32, 31] 拆成几条（-44 → -32、-12；44 → 31、13），溢出区（rewriter.rkt）与保存区（save-load.rkt）共用。栈平衡检查按条累计 VL 数，不用改。

**验证**。`test/regalloc-roles-e2e-test.rkt`（40 个 z 值）、`test/save-scalable-test.rkt`（30 z + 16 p，`-32 31 1`）检查立即数都在范围内且 clang 收；`test/sve-streaming-native-test.rkt` 在流模式运行 44 个 VL 的溢出区，0/1600 错。父提交上三者都失败。

## 23. 评审 2：S 表达式输入按 MRS 校验（V-4、F-21，2026-11-11）

**缺陷**。S 表达式输入（`.d`，原先也是 CLI 的默认输入）没有源行文本，走旧校验器：`(fmov d0 0.1)`、`(ldp x0 x0 (x1))`、`(stxr w0 x0 (x1))`、`(ptrue p0.s 32)` 全收，两个汇编器都拒；C 组以来对 MRS 校验的修复对这条路径都不起作用。

**用户定 A**：S 表达式输入也纳入"clang ∧ GNU as 都收"的验收，走 MRS 校验。

**改法**。
- 前端（`parser/component/frontend.rkt`）对没有源行的指令用 `gnu-writer.rkt` 的 `ins->text` 写成 GNU 文本，再走与 GNU 输入相同的 `validate-instruction/text`；写不成文本时报错（不回退旧校验器）。
- 写出器补齐寄存器组与重定位：整组（`z0*4`）写成区间 `{ z0.b - z3.b }`，组里选一个（`z0*4@2`）写成那一个寄存器；`:lo12:sym` 一类重定位按 GNU 前缀写出（原先两者都报错）。
- F-21：`z0*4@2.D` 是组 z0–z3 的第 2 个；原先输出（`codegen/util/emit.rkt`）有组宽时忽略下标写成 `z0.D`，而校验（`grammar/util/print.rkt`）按 z2 查。组成员的换算收到 `parser/util/ast.rkt` 的 `ast-reg-group-member`，输出与写出器共用。
- CLI 与 `assemble` 的输入语法默认改为按扩展名（`'auto`）。

**验证**。`test/validation-oracle-test.rkt` 的 S 表达式用例（上面四条拒、六条合法写法收）、`test/emit-test.rkt` 的组成员输出、`test/gnu-writer-test.rkt` 的组与重定位渲染、`test/gnu-frontend-test.rkt` 的按扩展名选语法，父提交上都失败。改后全套件不变（S 表达式写的测试源都通过 MRS 校验）。

## 24. 评审 2：两个参考汇编器都不认识的指令写成 `.inst`（V-11，2026-11-11）

**缺陷**。§12 只列了 5 项"MRS 收、两个汇编器都不认识"的写法；实际 LLVM 语料里约 400 行、约 45 个助记符（luti6、plbi、addqp、fcvtzsn、setgop、bti r、prfm ir …）被收下并原样输出，clang 21 与 GNU as 2.42 都拒。

**用户定**：输出 `.inst`，可配置，默认 `.inst`；编码器由 MRS 驱动，按 llvm-mc `-show-encoding` 验证。验证工具链按用户定装了更新的版本：llvm 23.1.5（Homebrew，keg-only）与 GNU as 2.47（aarch64-elf-binutils），只用于离线对拍，不是构建依赖。

**判定**（`syntax/data/reference-unknown.rktd`，58 项）：参考汇编器仍是 clang 21 与 GNU as 2.42。对 LLVM 语料逐行（单行单进程，批量时 movprfx 会与下一行配对报错）跑 rktasm 校验、llvm-mc 21 与 23，按匹配到的编码汇总：编码里 clang 21 一条都不收的记 `all`（55 项）；老编码里只有新选项名的记选项名（`bti r`、`dc gbva/zgbva`、`prfm ir`）。MRS/MSR 的新系统寄存器名 rktasm 已写成结构式，不进表。

**编码**（`grammar/util/encode.rkt`）：布局取自 MRS 叶子编码的完整 32 位（`grammar/util/layout.rkt`，`driver/gen-encoding-layout.rkt` 生成 `syntax/data/generated/encoding-layout.rktd`）；字段取值一类一类给出：选项候选规则名里的位串（短于字段时填进 x 位）、元素序号伪位按元素大小（共用字段取最宽的）、寄存器号（PN 减 8 等）、连号序列只由第 1 个成员定（SME2 多向量、跨步列表）、移位量（右移 2·esize − 量、左移 esize + 量）、访存偏移按访问大小缩放（`access-scale`，与校验共用）、预取操作名、可选关键字 NB、省略的寄存器（31，RET 为 30）与访存偏移（0）、MOPS 的 sz（00）、SYS 别名的 Rt（31）。求不出的报错，不猜。

**输出**（`driver/as.rkt`）：代码生成之前，判定表里编码的助记符才去匹配（判定表与助记符集合第一次用时载入，不到 3 ms；布局表 4349 项、592 KB，到第一条候选指令才读，本机约 115 ms。评审 3 S-2：原先每次汇编都一起读，固定多 0.1 s；改后交错 5 轮，tiny 输入 0.830×、mont_mul_op16 0.904×、p256_hand 0.862×，A/A 0.994–1.017，输出逐字节相同）；命中的换成 `.inst 0x<指令字> // 原指令`。`--unknown-instructions inst|text|error`（默认 inst）。带标号的写不成 `.inst`（PC 相对），报错。输出阶段的报错原先没人看，现在报出且不写输出。

**对拍**（`test/encode-oracle-test.rkt`，`test/fixtures/encode-oracle.tsv` 450 行）：判定表编码在语料里的全部行，每行 clang 21 判定、llvm 23 编码、GNU as 2.47 判定（缺特性按收，同验收规则）、期望（inst 353 行逐位等于 llvm 23；text 92 行原样；reject 5 行校验拒）。另测驱动的替换、三种模式、带标号报错。端到端：输出交给 llvm-mc 21 汇编，与 llvm 23 汇编原文逐字节相同。

**对拍时发现并修的**：
- `bits.rkt` 的 `rule-name-bits` 把 MRS 的去重后缀 `__10` 当成位串（`Tb_B__10` 当 size=10）；校验因此选错过变体（`sqrshrn_z_mz2_` 而不是 `_b`）。
- 判定表编码上的误收（不先拒就会编成 `.inst`）：SETG*O 的寄存器互异与不能为 xzr（MOPS 判定补 `_memset_go`）；PLBI 同 TLBI（带 "all" 的不带 Xt，VMALLE1/ALLE1/ALLE2 的 IS/OS 变体可带，FEAT_TLBID）；GIC 都要带 Xt，CDEOI 两种写法各被一方拒、没有两者都收的写法；尺寸写死在编码里的窄化右移（只有 imm 字段）`#0` 不查范围；`autiasppc w0` 一类标号位置的寄存器名（V-5 补 *SPPC）；LD64B/ST64B 的 `[Xn, #0]`（GNU as 收、原样输出 clang 21 拒）。

**仍在第 3 步的**：语料里 llvm 23 与 GNU as 2.47 都拒、rktasm 收的另 30 行不在判定表编码里（SVE 算术立即数 `lsl #8`、MOV 立即数、CMPBR 立即数、`lsl` 不写量）。V-7/V-9、V-16（§25）之后剩 10 行：*SPPC 带标号 6 行（写不成 `.inst`，驱动报错），CMPBR 立即数 4 行（V-19，§27）。

## 25. 评审 2：校验第 3 步（V-7/V-9、V-16、V-24，2026-11-11）

**V-7/V-9 SVE 立即数**（`syntax/util/constraint.rkt` 的 `sve-dup-imm?`、`sve-arith-imm?`，`check.rkt` 各一条规则）。原先 DUP/CPY/MOV 的立即数三处各算：带移位时 DUP/CPY 只按字段原值查，MOV 别名不看移位；ADD/SUB/SUBR/SQADD/UQADD/SQSUB/UQSUB 的立即数只按字段 [0, 255] 查。按 clang 21 与 GNU as 2.42 实测改为：
- DUP/CPY（与 MOV 的 DUP/CPY 形式）：值 = v·2^移位，|值| < 2^esize，按 esize 位回绕成有符号后为 imm8 或 imm8<<8（有符号）；.B 不能带非零移位。`dup z0.h, #128, lsl #8`（−32768）收，`mov z0.s, #128, lsl #8` 拒，`dup z0.b, #-200`（即 56；clang 的报错写 [−128, 255]，实收 [−255, 255]）收，`dup z0.h, #-65536` 拒（GNU as 收、clang 拒）。不写移位的 MOV 另可为 DUPM 位掩码（`sve-mov-imm?`）。
- 加减：.B 不能带非零移位、值 [0, 255]；写了 `lsl #8` 时值 [0, 255]；不写移位或写 `lsl #0` 时 [0, 255]，或 256 的倍数且商在 [0, 255]（`add z0.h, z0.h, #256` 收，`add z0.b, z0.b, #1, lsl #8` 拒；`lsl #0` 的一句是评审 3 V-8 改的，见 §42）。

`test/fixtures/validation-oracle.tsv` 的 v7：助记符 × 元素 × 值 × 移位枚举 719 行，与参考一致；父提交上不一致 101 行（误收 31、误拒 70）。

**V-16**：ADD/SUB/CMP/CMN 扩展寄存器形式的 `lsl` 不写量（`add x0, sp, x2, lsl`、`add x0, x1, x2, lsl`）两者都拒（clang "expected #imm after shift specifier"）。移位寄存器形式要求 `#<amount>`，扩展寄存器形式的 `{#<amount>}` 可省，原先由后者收下。现在扩展方式 LSL 须写量；UXTX 一类不写量两者都收。v16 探测 37 行，父提交误收 8 行。

**V-24 名字大小写混写**（`grammar/util/name-case.rkt`，`syntax/component/validator.rkt` 调用）：GNU as 查下面几类名字时只认全小写或全大写，clang 不分大小写；按验收规则混写拒。逐类实测（GNU as 2.42；STSHH、SHUH 与 `prfm ir` 用 2.47）：
- 只认全小写或全大写：寄存器名 sp wsp xzr wzr fp lr ip0 ip1 za zt0 za0–za15（可带 h/v）pn0–pn15；条件（作操作数，csel/ccmp/cset …）；移位/扩展名与 `mul`；DMB/DSB/ISB 的屏障选项；PRFM/PRFUM 的预取操作；BTI 的 `jc`、PSB/TSB 的 `csync`、GCSB 的 `dsync`、STSHH 的 `keep`/`strm`、SHUH 的 `ph`。
- 不分大小写：系统寄存器、DC/IC/AT/TLBI 操作、MSR 的 PSTATE 字段、SVE 模式（`Vl64`、`Pow2`）、`mul vl` 的 `vl`（`mul Vl` 收、`Mul Vl` 拒）、vgx2/vgx4、`/Z` `/M`、SMSTART/SMSTOP 的 `sm`/`za`、SVE 预取操作（prfb）、RPRFM 操作、重定位名（`:Lo12:`）、元素后缀、助记符与 `b.Eq` 的条件后缀。

校验文本已转小写，按源行查：`:` `=` `@` `.` 之后、`@` `:` 之前、后跟 +/- 的词（重定位的符号、`=Sym`、`Sym@PAGE`、元素后缀、虚拟寄存器 `x.Name` 的名字、`Sym+8`）不查；最后一个操作数是标号（前端判定，MRS 的 `<label>` 只在最后）时不查最后一个操作数。v24 探测 135 行，父提交误收 50 行（评审 3 S-14 复跑；提交说明写 51，多算了下面这一行）；另有 `prfm Pldl1keep, Pldl1keep`（标号 Pldl1keep，不在 fixture 里）原先收、现在拒。

**V-24 时发现**：标号取条件、移位、扩展名时的错误代码，见 §26。

## 26. 标号取条件、移位、扩展名（评审 2 V-24 时发现，2026-11-11）

**缺陷**（错误代码）。GNU 解析器把与条件码、移位、扩展同名的词一律读成 ast-cond / ast-shift / ast-extend。标号取这类名字时（`b lsl`、`b.eq ne`、`cbz x0, eq`、`adr x0, uxtw`），校验按 MRS 的 `<label>` 通过，输出写成 `b LSL`、`b.eq NE`（关键字的打印写法，未定义符号），定义处 `lsl:` 的块没有引用、当不可达删掉。两个汇编器都把这些名字当标号（下条例外；31 个关键字 × 标号位置 × 大小写，595 个程序实测）。

**修**（`grammar/util/names.rkt` 的 `keyword-labels`，前端调用）：最后一个操作数是不带量的条件/移位/扩展、助记符可取标号、MRS 匹配里它落在 `<label>` 上时，改回 ast-label。名字取源行里这个操作数的原文（标号区分大小写，解析器的关键字已转小写）；S 表达式输入取关键字本身（S 表达式只把全小写的条件码读成 ast-cond，移位、扩展名裸写本来就是标号）。

**clang 的例外**（`keyword-names-at-labels`，前端报错）：标号不是第一个操作数时，clang 21 把移位、扩展名（不分大小写，可带加数）读成移位/扩展：CBZ/CBNZ/TBZ/TBNZ、LDR/LDRSW 字面量（含 S/D/Q 目的）、CMPBR 报 "expected #imm after shift specifier" 或 "expected label or encodable integer pc offset"。ADR/ADRP/PRFM 与第一个操作数（`b lsl`、`b.eq uxtw`）当标号；条件名处处当标号；GNU as 2.42 全当标号。按验收规则拒。

`last-operand-start`（源行最后一个操作数的起点）移到 `normalize.rkt`，`name-case.rkt` 与前端共用。

测试：`validation-oracle.tsv` 的 n1（567 行）与参考一致；`gnu-frontend-test.rkt` 汇编一个以 eq/lsl/Uxtw/NE/LSL 作标号的函数，每个标号有定义且有指令引用，clang 拒的 5 种写法报错、另 6 种收。父提交（V-24 之后）上 n1 不一致 172 行（误收 122；误拒 50，读成关键字的混写标号被 V-24 当混写拒），端到端用例汇编失败（`Uxtw` 被当作混写的扩展名拒）；V-24 之前全小写/全大写的输出未定义符号。端到端另验：输出交 clang 21 与 GNU as 2.42 都能汇编。

## 27. 评审 2：CMPBR 立即数（V-19，2026-11-11）

CMPBR 的别名 CBGE/CBHS 编成 CBGT/CBHI `#<imm>-1`（MRS 的 `<immp1>`），CBLE/CBLS 编成 CBLT/CBLO `#<imm>+1`（`<imms1>`）。原先按字段查：`<immp1>` 为 [0, 63]、`<imms1>` 为有符号 [−32, 31]，`cbge x0, #0, L`、`cble x0, #-2, L` 误收，`cbge x0, #64, L`、`cble x0, #62, L` 误拒。现在 `check.rkt` 的取值规则按 [1, 64] 与 [−1, 62]（`cbls x0, #-1, L` 两者都收，即 `cblo x0, #0`）。

测试：`validation-oracle.tsv` 的 v19，十个条件 × W/X × 值 {−2, −1, 0, 1, 2, 62, 63, 64, 65} 共 180 行。GNU as 2.42 没有 CMPBR（按收），判定即 clang 21；GNU as 2.47 与 clang 21 逐行一致。父提交上不一致 16 行（误收 8、误拒 8）。

## 28. 评审 2：ADDPT/SUBPT 的移位量（V-21，2026-11-11）

`check.rkt` 把所有 `imm3` 字段的 `<amount>` 按扩展寄存器形式的扩展量 0–4 查；ADDPT/SUBPT（`addsub_pt`）的 imm3 是 LSL 0–7，`addpt x0, x1, x2, lsl #7` 误拒。现在 0–4 只用于 `addsub_ext` 的 12 个编码（ADD/ADDS/SUB/SUBS 与 CMN/CMP 别名），ADDPT/SUBPT 按字段 0–7。v21 枚举 57 行（含 SP、XZR，量 0–8）：clang 21 与 GNU as 2.47 逐行一致（GNU as 2.42 没有 CPA，按收）；父提交误拒 19 行。

## 29. 评审 2：两个汇编器都收的另一种写法（V-20，2026-11-11）

下面几种写法 clang 21 与 GNU as（2.42、2.47）都收、编码与规范写法相同，原先校验拒。解析器读进来换成规范写法（后面的 MRS 匹配、use-def、输出按它），校验文本（`normalize.rkt`）同样换；两边共用 `parser/util/ast.rkt` 的表：
- SVE 的条件别名 none/any/nlast/last/first/nfrst/pmore/plast/tcont/tstop（`condition-aliases`，即 eq/ne/cs/cc/mi/pl/hi/ls/ge/lt）：作操作数（`csel x0, x1, x2, none`、`cset x0, first`、`ccmp … last`、`fcsel`、`cinc`）与 `b.`/`bc.` 后缀（`b.none`）。`ul` clang 拒、`bnone` 一类不写点的两者都拒，不收。标号取这些名字（`b first`）仍是标号，名字照原文（§26 的 `keyword-labels` 改为取源行原文）。
- 条件分支不写点（`beq`、`bhs` … `ble`，`gnu-branch-mnemonic`）：换成 `b.eq`。`bal`、`bnv` clang 收，GNU as 2.42 与 2.47 都不认识（不是缺特性），不收。
- SVE 连续/聚合存取的单个 Z 寄存器不写花括号（`ld1b z0.b, p0/z, [x0]`，`sve-single-list-mnemonic?`）：写成一个寄存器的列表。LD1Q/ST1Q 不写花括号 clang 21 拒，除外；多寄存器（`ld2d z0.d, …`）两者都拒。
- SVE `fmov z0.s, #0`、`fmov z0.h, p0/m, #0`：DUP/CPY 的 `#0.0` 别名，换成 `#0.0`（AdvSIMD 与标量的 `fmov v0.4s, #0`、`fmov d0, #0` GNU as 拒，不换）。

v20：探测 140 行与 LLVM 语料里带花括号的单寄存器存取行去掉花括号 282 行（每个助记符至多 6 行）等，共 407 行，与参考一致；`gnu-frontend-test.rkt` 汇编一个用这些写法的函数，查输出的规范写法，输出交 clang 21 与 GNU as 2.47 都能汇编。父提交上 v20 误拒 356 行。

`ldr x0, =imm` 字面量池见 §32。

## 30. 整数字面量的八进制与二进制（评审 2 V-23 时发现，2026-11-11）

**缺陷**（错误代码）。clang 21 与 GNU as 2.42 读整数字面量：`0x` 开头十六进制、`0b` 开头二进制、其余以 0 开头的为八进制（`#010` 即 8，`#08`、`#019` 两者都拒）、其余十进制。rktasm 原先一律按十进制读，并按读出的值输出：`mov x0, #010` 输出 `mov x0, #10`，`ldr x0, [x1, #010]` 输出 `[x1, #10]`，`mov v0.b[010], w0` 输出 `[10]`，`.quad 010` 输出 `.8byte 10`，`.word 010`、`.byte 010` 同（两个汇编器都是 8）；校验按十进制查，`and x0, x1, #0377`、`lsl x0, x1, #077` 误拒，`#08` 误收；`0b101` 不收。

**修**：`parser/util/integer-literal.rkt` 的 `parse-gnu-integer` 按上面的规则读，GNU 解析器的 `parse-number-token`（指令与数据伪指令共用）、元素下标与寄存器列表的公共下标都用它；校验文本由 `normalize.rkt` 的 `rewrite-integers` 把八进制、二进制、十六进制写法换成十进制，`match.rkt` 的整数记号用同一个函数取值（`08` 一类不算整数，匹配不上）。S 表达式输入仍按 Racket 的读法（十进制），输出都是十进制。

测试：`validation-oracle.tsv` 的 n2（35 行）与参考一致，父提交上不一致 18 行（误收 3、误拒 15）；`gnu-frontend-test.rkt` 汇编一个用八进制、二进制写立即数、下标与数据的函数，查输出的值，`#08`、`#019`、`.quad 09` 报错。端到端另验：输出交 llvm-mc 21 汇编，与源文件直接交 llvm-mc 21 汇编的 .text、.data 逐字节相同。

## 31. 评审 2：常量表达式与写法细节（V-23、V-25，2026-11-11）

下面几类 clang 21 与 GNU as 2.42 都收，原先校验或解析拒：

**常量表达式**（`parser/util/const-expr.rkt`）：`#~2`、`#(31-2)`、`#(1<<4)`、`#-+4`、`#0x10 + 2`、`#'a'`、`lsl #(63 - 5)`、`[x1, #(2*8)]`、`.quad 1+2<<3`。两者都按 GNU 的优先级求值（2026-11-11 实测 30 个表达式结果相同）：一元 `+ - ~`；二元 `* / % << >>` 高于 `| & ^` 高于 `+ -`，同级左结合（`1+2<<3` 为 17、`8|6&3` 为 2、`3 | 4 + 1` 为 8）；64 位回绕，`/`、`%` 向零截断，`>>` 为逻辑右移。GNU 解析器的 `parse-number-token` 在不是字面量时按它求值，校验文本由 `normalize.rkt` 的 `rewrite-expressions` 把 `#` 后到逗号、`]`、`}` 为止的表达式换成十进制；输出写十进制。不收：移位量不在 [0, 63]（`1<<64` GNU as 得 0 并警告、clang 得 1）、除数为 0、比较与逻辑运算（`==`、`&&`、`!` 一类；两者对 `&&` 与 `||` 的优先级不同）、符号与符号的运算（`ext - other`、`ext*2`，两者都拒）。符号加常量表达式是重定位的加数，见 §35。

**写法**：`lsl# 12` 与 `lsl #(31 - 2)`（解析器的 `modifier-pieces` 原先按空白切成三段；现在为关键字与其余两段，关键字后须有空白或 `#`，`lsl12` 仍不收）；`[x1, #8] !` 与 `v0.s [1]`（解析器本来收，校验文本补上 `]!`、`s[1]`）；`mrs x0, trcextinselr`（TRCEXTINSELR0 的旧名，`ast.rkt` 的 `sysreg-aliases`，解析器与校验换成新名，输出为结构式 `S2_1_C0_C8_4`）。

**V-25**：§12 补 `s0_`（与 `s1_` 同因拒）。

测试：`validation-oracle.tsv` 的 v23 共 50 行与参考一致，父提交上误拒 33 行；`gnu-frontend-test.rkt` 汇编一个用这些写法的函数，查输出的值，`#(1<<64)`、`#1/0` 报错。端到端另验：输出交 llvm-mc 21 汇编，与源文件直接交 llvm-mc 21 汇编的 .text、.data 逐字节相同；GNU as 2.42 收输出。

## 32. 评审 2：LDR 的字面量池 `ldr x0, =<值>`（V-20，2026-11-11）

clang 21 与 GNU as 2.42 都收 `ldr Xt|Wt, =<值>`：汇编器把值放进字面量池（段末），写成 PC 相对的 LDR 字面量。原先 rktasm 拒。实测（Mach-O 同 ELF）：值为整数字面量或常量表达式时，Wt 为 [−2^31, 2^32−1]、Xt 为 [−2^63, 2^64−1]（超出 clang 拒 "Immediate too large for register"，GNU as 截断并警告）；符号、数字局部标号、`.`，可带 ± 常数；带重定位修饰的（`=:lo12:sym`、`=sym@PAGE`）两者都拒；`ldrsw`、`ldr s0/q0` 一类 clang 拒。

**表示**：`parser/util/ast.rkt` 新结构 `ast-pool`，值为整数或 `ast-label`。GNU 解析器读 `=<值>`（整数、常量表达式，否则按符号）。输出原样写 `=<值>`，由下游汇编器放字面量池。标号与别的标号引用一样处理：局部标号改名（`local-refs.rkt`；`=1f` 与 `adr …, 1f` 改成同一个名字）、内联改名（`inline.rkt`）、符号引用（`symbol-refs.rkt`）、未定义标号检查（`control-flow.rkt`）、被引用块照常输出（`emit.rkt` 的 `instruction-label-operands`）。MRS 匹配按 LDR 字面量的 `<label>`（`print.rkt` 打印占位标号），use-def 因此为 Rt 定义；访存效应按 LDR 字面量（读）。

**校验**（`grammar/util/literal-pool.rkt`）：`normalize.rkt` 把合法的 `=<值>` 换成占位标号；不合法的由 `validator.rkt` 报具体原因（不是 LDR Xt/Wt、带重定位修饰、超出寄存器宽度、不是整数/表达式/符号）。

**Mach-O**：字面量池里的符号是代码段里的绝对地址，ld 拒（"Found illegal text-relocations"，本机实测）；Apple 输出时 `=<符号>` 报错，提示改用 adrp + add（`emit.rkt` 的 `apple-relocation-violation`），常量不受影响。ELF 的非 PIC 链接收（PIE 下由链接器决定）。

测试：`validation-oracle.tsv` 的 pool（64 行：语料里的 46 行与探测）与参考一致，父提交上误拒 52 行；`gnu-frontend-test.rkt` 汇编一个用常量、表达式、`=tbl+8`、`=1f` 的函数，查输出与 `=1f`/`adr 1f` 同名，Apple 输出 `=tbl+8` 报错，越界与 `ldrsw`/`ldr s0`/重定位修饰报错。端到端另验：Apple 输出（常量，虚拟寄存器）在本机链接运行结果正确；ELF 输出（常量、`=tbl`、`=tbl+8`、`=1f`）在 aarch64 Linux（docker）上 `gcc -no-pie` 链接运行结果正确。

**评审 3 V-15**：上面的 Xt 范围不对：clang 21 收 [−(2^64−1), 2^64−1]（小于 −2^63 的按 64 位回绕，±2^64 起报 "literal value out of range for directive"），GNU as 2.42 都收（截断并警告）；Wt 的 [−2^31, 2^32−1] 与 clang 一致。带引号的符号（`="a-b"`、`="quoted sym" - 8`）两者都收，原先拒。现在 Xt 下限取 −(2^64−1)，符号可带引号（输出照样带引号）。`validation-oracle.tsv` 的 pl3（18 行，三方实测）与参考一致，父提交上误拒 7 行；`gnu-frontend-test.rkt` 的字面量池用例加 `.extern "a-b"` 与 `ldr x6, ="a-b" + 4`、`ldr x7, =-0x8000000000000001`，查输出 `="a-b"+4` 与 `=-9223372036854775809`（两个汇编器都收）。带引号的标号定义（`"a-b":`）GNU 解析器仍不收（F-17）。


## 33. 分支表缺 BC.cond、CB<cc>、PAuth_LR 返回与 ERET（评审 2 S-7 时发现，2026-11-11）

**缺陷**（错误代码）。CFG、活跃分析与终止判定按分支表（`semantic/data/branch-patterns.rktd`，`driver/gen-branch-patterns.rkt` 生成）认分支。表里原先只有 B/BL/BR/BLR/RET、带指针认证的 BRA*/BLRA*/RETAA/RETAB、B.cond、CBZ/CBNZ、TBZ/TBNZ，`get-branch-info` 也只为 `b` 合成 `b.<cond>`。下面这些两个汇编器都收，判成非分支：

- `bc.<cond>`（FEAT_HBC）：`bc.eq L` 当普通指令，块不在这里结束，没有连到 L 的边；L 处用的值在分支之前被当成死的。本机实测：`ldr x.a, [x1]`、`ldr x.c, [x2]`、`cmp`、`bc.eq Lt`、`Lt: add x0, x.a, #7`，两次 ldr 都写 x0，Lt 处读到 x.c；`b.eq` 时 x.a 在 x1。
- `cb<cc>`、`cbb<cc>`、`cbh<cc>`（FEAT_CMPBR，cc 为 eq ne gt ge hi hs lt le lo ls，30 个）：同上，`cbeq x.c, #0, Lt` 实测同样两次 ldr 都写 x0。
- `retaasppc`、`retabsppc`、`retaasppcr`、`retabsppcr`（FEAT_PAuth_LR）与 `eret`、`eretaa`、`eretab`：不算返回，不结束块（出口块、返回时的隐式读按 `ret` 一类判）。单出口函数的 `.restore all` 由"认不出出口时取最后一个 load!"兜住，未构造出错误输出。

**修**：生成器补这 55 个模式（CB<cc> 的标签是第三个操作数，条件来源记 `compare`），`get-branch-info` 为 `b` 与 `bc` 合成后缀；`extract-branch-target` 对返回取 x30，只有 `ret Xn` 取 Xn（`retaasppc L`、`retaasppcr Xm` 的操作数是修饰用的标签或寄存器）。原先各写一份助记符的地方改用分支表：活跃分析与 ABI 隐式读（返回、`indirect-jump?`、间接调用），重写器的借用判定、调度的访存纯度判定（`branch-instruction?`），线性落空警告的终止判定（分支表里不是调用的：原先 `blr` 算终止、`retaa`/`cbz`/`tbz` 不算）。use-def 的后备判定 `branch-mnemonic?`（没有 MRS 数据时用）补 PAuth_LR 返回与 eret。

测试（父提交上都失败）：`branch-info-test.rkt` 查这些形式的分类与目标；`regalloc-roles-e2e-test.rkt` 汇编上面的函数，`bc.eq`、`cbeq`、`b.eq` 三种写法下 x.a 与 x.c 不在同一寄存器、Lt 读 x.a 的寄存器；`pedantic-test.rkt` 查 `retaa`、`cbz` 结尾不警告、`blr` 结尾警告；`use-def-test.rkt` 的后备判定。

## 34. SYSP 的 `<Cm>`（评审 2 V-18，2026-11-11）

SYSP 的 `<Cm>` 是 4 位 CRm 字段。clang 21 与 GNU as 2.47 收 c0–c15，GNU as 2.42 只收 c0–c7（"C0 - C7 expected"）；验收按 clang 21 与 GNU as 2.42，rktasm 原先收 c8–c15。`check.rkt` 在已有的 `<Cn>` 规则（c8、c9）旁加 `<Cm>` 规则，报 "SYSP 的 <Cm> 须为 c0 到 c7 (GNU as 2.42)"。

测试：`validation-oracle.tsv` 的 v18（6 行，三方实测）与参考一致，父提交上误收 3 行。

**评审 3 V-13**：上面的规则按字符串比，`sysp #0, c8, c07, #0, x0, x1` 被拒；两者都收前导零（`c07`、`c007` 都是 7；GNU as 按 C 的进制读，`c08` 报 "comma expected"）。现在 `<Cm>` 按 `c0*[0-7]`（不分大小写）；`<Cn>` 的 c8、c9 与两者一致（`c08` GNU as 拒）。`validation-oracle.tsv` 的 cm0（12 行，三方实测）与参考一致，父提交上误拒 2 行。

## 35. 符号加常量表达式（评审 3 F-1，2026-11-11）

**缺陷**（错误代码，cbfb09353b 引入）。符号之后的加数原先这样读：第一个 `+`/`-` 当符号，其后整段当操作数求值。`.quad tbl - 8 + 16` 得 `tbl-24`（应 `tbl+8`），`.quad tbl - 4 - 4` 得 `tbl`（应 `tbl-8`）；两个汇编器都收输出，数据静默错。指令位置（`adrp x0, ext - 8 + 16`、`:lo12:ext - 8 + 16`、`ldr x0, =ext - 8 + 16`、`movz x2, #:abs_g0:ext + 16 - 8`、`b ext - 8 + 16`）的 AST 同样错，但校验文本匹配不上而被拒；`ldr x0, =ext+-4` 误拒。

**修**：`parser/util/const-expr.rkt` 的 `parse-symbol-addend`：符号之后的文本为空时加数 0，以 `+`/`-` 开头时整段接在 `0` 后面按常量表达式求值（GNU 的优先级与左结合）。解析器的 `parse-symbol-expression`、字面量池的符号判定（`literal-pool.rkt`）与校验文本的 `rewrite-symbol-addends`（`normalize.rkt`，把 `sym - 8 + 16` 换成 `sym+8`）共用它。符号与符号的运算仍拒（两者都拒）。

测试：`validation-oracle.tsv` 的 f1（20 行，三方实测，父提交上误拒 10 行）；`gnu-frontend-test.rkt` 汇编数据与指令两种位置的写法，查输出的加数；端到端另验：输出交 llvm-mc 21 汇编，与源文件直接交 llvm-mc 21 汇编的 .text/.rodata 与全部重定位（类型、加数）逐项相同。

## 36. 浮点常数位置的数（评审 3 V-1、V-4，2026-11-11）

**缺陷**。§30 把 0 开头的整数改按八进制读（9e84c77323），连浮点常数位置也这样读。两个汇编器在浮点常数位置按十进制读：`fmov d0, #010` 是 10.0。rktasm 输出 `fmov d0, #8`（8.0），`fmov v0.4s, #020` 输出 `#16`；本机运行 8 与 16，源文件直接交 clang 得 10 与 20（V-1，错误代码）。另外整数换写（十六进制、二进制、表达式、`#+N`、`#-0`）不看位置，校验收下两个汇编器都拒、或只有 clang 收而值不同的写法：`fmov d0, #0x1` clang 按 8 位编码读成 2.125、GNU as 拒，rktasm 输出 `#1`（V-4）。

**规则**（clang 21 与 GNU as 2.42 逐类实测 180 行，另 45 行零与符号的写法）：FMOV/FDUP/FCPY 的 `#<imm>`（MRS 的 Real）、SVE FADD/FSUB/FSUBR/FMUL/FMAX/FMIN/FMAXNM/FMINNM 的 `#<const>`、FCM<cc>/FCMP/FCMPE 与 0 比较的 `#0` 都按十进制读，0 开头的去掉前导 0；`0b` 与常量表达式都不收；`0x` 只有值为 0 时 FMOV 与 FCM 收（SVE `<const>` clang 拒）；写了 `+` 的只有 FCM 收；`-0` 都不收。

**修**：`parser/util/ast.rkt` 的 `fp-constant-mnemonic?`（FMOV、FDUP、FCPY，即 MRS 里操作数含 Real 的助记符，`gnu-frontend-test.rkt` 与 assembly-grammar 核对）；解析器读这三个助记符的操作数时（`fp-constant-immediates?` 参数）整数按十进制读，`0x`（除 0）、`0b`、表达式报错；校验文本由 `normalize.rkt` 的 `rewrite-fp-immediates` 在整数换写之前按上面的规则处理三类位置，不收的写法换成匹配不上的 `#?`。

测试：`validation-oracle.tsv` 的 fp（208 行，三方实测，父提交上误收 30 行）；`gnu-frontend-test.rkt` 汇编 `fmov d0, #010` 一类查输出 `#10`（父提交 `#8`）、`#0x1`/`#(1)`/`#0b1` 报错，并核对 `fp-constant-mnemonic?` 与 MRS。端到端：评审员的复现程序在本机运行 `f()=10 g()[0]=20`，与 clang 直接汇编源相同。

## 37. 标号取移位、扩展、MUL 名再带加数（评审 3 V-3，2026-11-12）

**缺陷**（误收，输出两者都拒）。词与 `±` 加数之间有空白时（`b lsl + 4`、`b.eq lsl - 4`、`adr x0, mul + 4`、`cbz x0, mul + 4`、`prfm pldl1keep, sxtx + 4`），解析器的 `modifier-pieces` 把这一个源操作数切成"关键字 + 量"，读成移位/扩展/MUL 与立即数两个操作数；§26 的 `keyword-labels` 只改回不带量的关键字，输出写成 `b LSL #4`（两个汇编器都拒）；`prfm` 报"未定义的标签 'pldl1keep'"。不带空白的 `lsl+4` 不切，一直正确。

**修**（`keyword-labels`）：助记符可取标号、最后两个操作数是移位/扩展/MUL 与立即数、源行最后一个操作数的原文是"词 空白 ±…"时，改成标号（名字取原文的词）加这个立即数；改后 MRS 匹配里它落在 `<label>` 上才用。`b lsl, 4` 是两个源操作数（最后一个的原文是 `4`），`b lsl #4` 原文不是 `±`，都不改，仍报错。

测试：`gnu-frontend-test.rkt` 汇编 `b.eq lsl + 4`、`adr x0, uxtw - 4`、`cbz x0, mul + 4`、`prfm pldl1keep, sxtx + 4`、`b LSL - 8`，输出不含关键字加 `#`、clang 收；`b lsl, 4` 与 `b lsl #4` 报错。父提交上测试失败。端到端：评审员的 lab2（143 个程序）与 lab3（19 个）交 clang 21 与 GNU as 2.42 判定输入与输出，原先不一致 6 与 11，现在 0 与 1（剩下的 `cntb x0, all, mul 4` 是 V-7：clang 拒、GNU as 收）。

## 38. 评审 3：S 表达式校验文本的数与名字（V-5、V-17、F-11、F-19，2026-11-12）

§23 起 S 表达式输入写成 GNU 文本（`gnu-writer.rkt` 的 `ins->text`）后按 MRS 校验。这段文本有三处写法与 GNU 的读法不一致。

**V-5**（误收，输出两者都拒）：Racket 的有理数原样写成 `#3/2`，校验的整数换写按整数除法得 1 而通过；`(ldr x0 (x1 17/2))` 输出 `[x1, #17/2]`，汇编器得 8。**修**（`parser/util/parser.rkt`）：S 表达式的立即数只收精确整数与有限的浮点数（FMOV 一类的浮点立即数），偏移与移位/扩展量只收精确整数，其余（有理数、复数、`+inf.0`）读入时报错，带源位置。

**V-17(a)**：浮点数写在整数位置（`(mov x0 1e3)`）时，报错文本的十六进制显示（`syntax/util/validator.rkt` 的 `format-imm-hex`、`mov-alias.rkt` 的 `hex`）对浮点数用 `~x`，报出 `format` 的内部异常。**修**：不是整数的原样显示；这类行现在报"没有 MRS 编码在语法上匹配"，与 GNU 输入相同。

**F-11**（误拒，a09193fb6e 引入）：标号名 `math.add-one` 写进文本不加引号，GNU 解析器读成表达式 `math.add - one`，`(bl math.add-one)` 被拒（基点收，输出 `bl "math.add-one"`，两个汇编器都收）。**修**（`gnu-writer.rkt` 的 `label-name->text`）：GNU 符号字符（`[A-Za-z0-9_.$]`，不以数字开头）之外的名字加引号；含引号、反斜杠或换行的报错；名字里带重定位前缀的（S 表达式的 `:lo12:sym`），前缀原样，只看后面的符号。

**F-19**：§23 的"S 表达式写的测试源都通过 MRS 校验"只对 `raco test` 里的源成立。`lib/avl-forest/avl-forest-sve.d` 写 `(dup z1.D w.key)`、`(lastb w0 p2 z0.D)`：`.D` 元素的 DUP、LASTB 只收 X（GNU as 2.42 报 operand mismatch，clang 同样拒），§23 之后被拒，`test/avl-native/run-test.sh` 第一步失败（它原先靠 sed 把输出里的 w 换成 x）。**修**：源改写成 `x.key`、`x0`，编码不变（GNU as 汇编 `dup z1.d, x9` 为 `05e03921`、`lastb x0, p2, z0.d` 为 `05e1a800`，与原先 sed 之后相同）；两个 `.d` 合起来交 rktasm 通过，输出 clang 21 与 GNU as 2.42 都收。

测试：`gnu-frontend-test.rkt` 的 "S-expression numbers"（三种不是整数或有限小数的立即数、三种不是整数的偏移与移位量报错，`(mov x0 1e3)` 报没有编码匹配且不含 `format`，三条合法写法通过）与 "S-expression labels outside GNU symbol characters"（`(bl math.add-one)` 通过）。父提交上都失败。

## 39. 内存操作数里 0 的其他写法（评审 3 V-11，2026-11-12）

**缺陷**（误收）。MRS 的 `[<Xn|SP>{,#0}]`（LDXR、LDAR、STLR、LDAPR、LDAPRH、LDAXP、STLXRH 一类）里 `#0` 是字面量。整数换写（`rewrite-integers`、`rewrite-expressions`、§31 的 `#0x0 → #0`）把 `#0x0`、`#00`、`#0b0`、`#(0)`、`#+0`、`#-0`、`#(1-1)` 都写成 `#0` 而匹配上。实测（15 个助记符 × 11 种写法，165 行）：这个位置 GNU as 2.42 只收 `#0` 与 `0`；clang 21 另收 `#0x0`、`#00`、`#0b0`，带符号与表达式两者都拒；普通偏移（LDR、LDP、PRFM 的 `#<imm>`）各种写法两者都收。rktasm 误收 56 行。

**修**（`grammar/util/normalize.rkt`）：换写之前记下形如 `[Xn, #z]`、z 不是 `#0`/`0` 而值为 0 的操作数（`memory-zero-operands`），换写之后把它们的 `#0` 写回 `#0x0`（`restore-memory-zeros`）：整数位置仍按 0 匹配，字面量 `#0` 匹配不上。

测试：`validation-oracle.tsv` 的 mz0（165 行，三方实测）与参考一致，父提交上误收 56 行。

## 40. 标号位置上的寄存器名（评审 3 V-6，2026-11-12）

评审 2 V-5（1efa4f2783）对落在 `<label>` 上的寄存器名一律报"标号不能取寄存器名; clang 拒"。实测（clang 21 与 GNU as 2.42；评审员 819 个程序，另补 25 个名字 × 9 种标号位置 225 个，名字都有定义）：

| 名字 | ADR/ADRP | 其余标号位置（B、B.cond、CBZ、TBZ、CB<cc>、LDR/PRFM 字面量） |
|---|---|---|
| GPR/FPR 名（x0、sp、wsp、xzr、v0.4s、d2 …） | 两者都收 | clang 拒 |
| SVE z/p/pn（z1、p0.d、PN8、z0.B …） | 两者都收 | 两者都收 |
| zt0、nzcv、vgx2、vgx4、vg（不分大小写） | 两者都收 | clang 拒 |
| zt1、za0h | 两者都收 | 两者都收 |

原先前两行的"两者都收"都被拒（98 个程序），第三行的 clang 拒被收（30 个程序，改名后输出能汇编）；报错把 sp 写成 "xsp"。

**修**（`grammar/util/names.rkt`，前端调用）：`register-labels` 把落在 `<label>` 上、两者都当标号的寄存器（ADR/ADRP 的任何寄存器，其余位置的 z/p/pn）改成 ast-label，名字取源行的写法（输出时 `.` 照常换成 `_`，定义与引用一致）；`register-names-at-labels` 只剩 ADR/ADRP 之外的 GPR/FPR 名，报错写 sp、wsp、xzr；`reserved-names-at-labels` 对 ADR/ADRP 之外的 zt0、nzcv、vgx2、vgx4、vg 报错。

测试：`gnu-frontend-test.rkt` 的 "register names at label positions"（11 种拒、10 种收；`adr x0, x1`、`cbz x0, p0.d`、`b z1` 汇编后引用与定义同名，clang 收）。端到端：评审员的 lab1（819 个程序）与补测 225 个交两个汇编器判定输入与输出，不一致 0（原先 128 与 154）。

## 41. 评审 3：读写角色的两处遗漏（U-6、U-8，2026-11-12）

**U-6**：`MOVT <Xt>, ZT0[<offs>]`（`movt_r_zt_`）的 Xt 是写（把 ZT0 的 64 位搬进 Xt；LLVM 21 的 MOVT_XTI 记 outs Rt）。字段后缀 t 按"传输"判，这条不是装载、没有 L 位，原先记成读：虚拟寄存器写法 `movt x.t, zt0[0]` 报"使用却无定义"，调度把读 x3 的 `add` 排到 `movt x3, zt0[0]` 之前。`roles.rkt` 对这个编码把 Xt 记成写；反方向 `MOVT ZT0[<offs>], <Xt>` 读 Xt。评审 2 漏掉它，是因为对照样本的偏移不是 8 的倍数，LLVM 报错后被跳过。

**U-8**（与调度的 U-5 同根）：内存操作数写明量为 0 的移位/扩展（`[x0, x1, lsl #0]`、`[x0, z1.d, uxtw #0]`）时，按 AST 打印的匹配文本照写，SVE/SME 字节访存的 MRS 写法没有 lsl，匹配不到编码，角色落到后备：`ld1b {za0h.b[w12, 0]}, p0/z, [x0, x1, lsl #0]` 的切片下标 w12 记成写（不写 `lsl #0` 时是读）。校验按省略的写法匹配（§31），角色与访存效应原先不这样。`grammar/util/use-def.rkt` 的 `instruction-match` 第一次匹配不到时去掉这些再试；MRS 写明了 `lsl #0` 的编码（LDRB 寄存器偏移的 S=1）第一次就匹配上，不受影响。

测试：`use-def-test.rkt`（`movt x3, zt0[0]` 写 x3、`movt zt0[8], x3` 读 x3；三种写明量为 0 的写法与省略同角色）；端到端：`movt x.t, zt0[0]` 的程序汇编通过，`ASMP_SCHED=1` 下 `add x4, x3, #1` 留在 `movt` 之后。

## 42. 评审 3：立即数的写法（V-7、V-8、V-9、V-14、V-16，2026-11-12）

验收仍是"clang 21 与 GNU as 2.42 都收"。逐类对拍（llvm-mc 21 `-filetype=obj`、GNU as 2.42）后按下面的规则改；收下的行另把 rktasm 的输出交 llvm-mc 21 编码，与输入行直接编码比较（1100 余行，0 处不同）；评审员的 LLVM 语料 43062 行判定与父提交逐行相同。

**V-7 clang 拒、GNU as 收的写法**（`normalize.rkt` 的 `clang-rejected-immediate-spelling`，校验报明确的错；规则对照 LLVM AArch64AsmParser）：
- 带可选移位的立即数（ADD/SUB/ADDS/SUBS/CMP/CMN 的 `#imm`、SVE 加减与 DUP/CPY/MOV 的 `#imm`）：`lsl` 之后只收一个整数（`lsl #12`、`lsl 12`、`lsl #0xc`），`lsl #(12)`、`lsl #6*2`、`lsl #+12` 拒（"only 'lsl #+N' valid after immediate"）；不写 `#` 的立即数须以数字开头（`-2, lsl #12` 拒，`0-2, lsl 12` 收）。§31 的 "`lsl #(63 - 5)` 两者都收" 只对移位寄存器形式成立；MOVZ/MOVK/MOVN、MOVI 的移位另读，收表达式。
- DSB 的值大于 15（nXS 形式）时只收一个整数：`dsb #(0x10)` 拒，`dsb #0x10` 收（值大于 15 时 LLVM 只退回一个记号给 nXS 形式重读）。
- SVE 计数的 `mul` 要写 `#`：`cntb x0, all, mul 4` 拒。
- 写法变异另查出两者都收、原先拒的：字节访存与扩展的 0 量不写 `#`（`ldrb w0, [x1, x2, lsl 0]`、`[x1, w2, sxtw 0]`）、BIC 立即数不写 `#`（`bic w0, w1, 2`）。

**V-8**：SVE 加减立即数写 `lsl #0` 时与不写同规则（256 的倍数收），见 §25。

**V-9 64 位补码写的负数**（`check.rkt` 的 `signed-view`、`constraint.rkt`）：有符号的范围（下界 < 0）、SVE DUP/CPY、ADD/SUB 立即数按字面量的 int64 视图查：`dup z0.b, #0xffffffffffffffff`、`mul z0.h, z0.h, #0xffffffffffffffff`、`ldur x0, [x1, #0xfffffffffffffff8]`、`cmp w0, #0xffffffffffffffff` 两者都收（即 −1、−8）。≥ 2^64 的仍拒。

**V-14 浮点立即数**（`parser/util/real-literal.rkt`，解析器与校验共用）：clang 按 LLVM AsmLexer 读，以 0 开头且其后不是 `.` 的走八进制整数，所以收 `#1e1`、`#1.`、`#.5e1`、`#1.e+1`，拒 `#00.5`、`#01e1`、`#0e0`（原先收 `#00.5`，拒前几种）。校验文本把浮点常数位置（最后一个操作数，带不带 `#`）的数写成 `#<十进制>`：无 `#` 与尾随 0（`fmax z0.h, p0/m, z0.h, 0.000`、`fcmeq v0.4s, v1.4s, 0`、`fmov z0.s, 0`）两者都收；FCM 收 `+0.0`。舍入：clang 向零取 double（FMOV 再查能否编码，SVE `<const>` 要求精确），GNU as 就近取；就近取的值比原值大的（`#0.4999999999999999999999999`，原先也收）与 SVE `<const>` 不精确的（`#0.5000000000000000000000001`）拒；负零都拒。

**V-16 常量表达式的位置**（`normalize.rkt` 的 `rewrite-expressions`、`const-expr.rkt`、解析器的下标）：不写 `#` 的操作数与内存偏移（`add x0, x1, 2*4`、`[x1, (8)]`）、下标（`v0.s[1+1]`、`{v0.s}[1+1]`）、`#[1+2]`（`[ ]` 与 `( )` 同为括号）、字符转义（`#'\n'` 一类按 C，其余 `'\c'` 取 c：`'\0'` 为 48，两者相同）两者都收、原先拒。屏障与预取的第一个操作数不写 `#` 时 clang 只收整数开头的（`dsb (3)`、`prfm ~(-4), [x0]` 拒，`dsb 1+2` 收），不换写。

测试：`validation-oracle.tsv` 的 sh3、i64、fp2、ex3（共 1061 行）；`symbol-expression-test.rkt` 查新收写法的输出值。

## 43. 评审 3：SVE TBL 单表、PN 写作 P、退役的系统寄存器名、报错文本（V-10、V-12、V-17，2026-11-12）

**V-10**（`normalize.rkt` 的 `rewrite-assembler-aliases`）：两个汇编器都收、MRS 没有的写法换成同义的 MRS 写法：SVE `tbl z0.b, z1.b, z2.b`（单表不写花括号，.b/.h/.s/.d）；谓词计数寄存器写在谓词的位置——`ldr/str pn8, [x0{, #k, mul vl}]`、`mov pn8.b, pn9.b`（两个都是 pn）、`pfalse pn15.b`。只混用一个的（`mov p0.b, pn1.b`、`and p0.b, p0/z, pn1.b, p2.b`）GNU as 拒，不换。

**V-12**：MRS 的 Registers.json 列着、LLVM 标为退役的 19 个名字（`mpamvidcr_el2`、`mpamvidsr_el2/el3`、`tpmin0/1_el0/1/12/2`、`tpmax0/1_el0/1/12/2`）clang 21/23 与 GNU as 2.42/2.47 都拒，原先查表翻成结构式收下。生成数据（sysreg-table、sysreg-access、assembly-grammar）仍含它们，消费端排除：`syntax/util/sysreg.rkt` 的 `retired-sysreg-name?`，sysreg 组件载表时跳过，校验对 MRS/MSR/MRRS/MSRR 报错。

**V-17**：(a) 见 §38；(b) 整数 PC 偏移的区间里有报错的行（函数代码里的 `.inst`）时原先报"区间里有 ?"，现在写"一行报错的内容"；(c)–(f) 随 V-3、V-6、V-15 已改（`b lsl+(2*2)` 报未定义的标签 lsl，不再出现合成名；寄存器名写 sp、wsp；`ldr x0, =2^64` clang 拒、GNU as 截断并警告，报错写的 "clang 拒" 属实）。

测试：`validation-oracle.tsv` 的 tb3、rs3（56 行）；`symbol-expression-test.rkt` 查 (b) 的报错。

## 44. 评审 3：gnu-writer 构造器回读失败时的报错（F-18，2026-11-12）

`parser/util/gnu-writer.rkt` 原先遇到写出读不回的构造只在回读比对时报笼统的 "reparse mismatch"、"reparse item count mismatch" 或 "bad memory offset"。现在能写的写对：adrp 的裸标号回读比对时按页重定位看（与 gnu-parser 的规则相同）；`mem` 收标号偏移（`[x0, :lo12:tbl]`）；名字读回会成别的东西的加引号——寄存器名形状（`x0`、`b1`、`z3.d`）、条件、移位与扩展关键字（`bl "x0"`）；`.function`/`.asmp.function` 写出 `abi=`、`profile=`。写不回的在写之前报明确的错：本函数标号带加数（`b L1+4`，前端改写成合成标号）、`.` 与数字标号形状的名字（带引号也分不开，F-17）、mrs/msr 的标号操作数（系统寄存器名要用 `ast-name`）。测试：`test/gnu-writer-test.rkt`。

## 45. 访存定序（v9.3-dev 线，2026-11-08；合并时并入，见 docs/operation-scheduler-spec.md）

§9 只给出访存类别，调度器的内存边只按单线程别名建：加载只依赖可能别名的存储。于是带定序的访存被当作普通访存——实测 `--sched` 把 `ldr x10, [x1]` 提到 `ldar x9, [x0]` 之前（acquire 失效），把 `stlur x1, [x0, #8]` 提到 `str x3, [x0, #64]` 之前（release 失效；`stlr [x0]` 没有偏移，被当未知偏移保守别名，碰巧没出错）。

`effects` 加两项，按编码组与固定位（ARM ARM B2.3）：

| 组 | 定序 |
|---|---|
| `ldst/ldstord`（LDAR/STLR、LDLAR/STLLR） | L=1 acquire，L=0 release |
| `ldst/ldstexcl*`（LDXR/STXR 一族） | `exclusive?`；o0=1 时 L=1 acquire、L=0 release |
| `ldst/comswap*`（CAS*） | L=1 acquire，o0=1 release，两者都有为 acq-rel |
| `ldst/memop*`、`ldst/rcw*`（LSE 原子、LSE128、LSUI、RCW） | A=1 acquire，R=1 release；o3=1 opc=100 A=1 R=0（LDAPR/LDAPRB/LDAPRH）为 acquire-pc |
| `ldst/ldapstl_*`、`ldst/ldiappstilp`、LDAP1/STL1 | 写为 release；读为 acquire-pc（LDAPR、LDAPUR*、LDIAPP、LDAP1），LDAP/LDAPP 未确证是 RCpc，按 RCsc 保守 |

全部 4642 个编码：acquire 101、acquire-pc 25、release 174、acq-rel 91、独占 32（其中 acquire 8、release 8）。`test/memory-order-test.rkt` 用助记符后缀独立推一遍逐条比对，并检查判定所用的固定位（L、o0、A、R）在每个编码里都已固定。

调度器据此加定序边（`pipeline/util/schedule.rkt` 的 `build-region-dag`，规则见 operation-scheduler-spec.md §3.2「访存定序」）；`sched-node` 加 `order` 字段，独占访存记为 `exclusive`。

合并时（2026-11-13）定序取本节的做法；`effects` 没有编码匹配（汇编器扩展写法）时按本分支的助记符表兜底（`schedule.rkt` 的 `ordered-memory-mnemonic?`）。

## 46. 寄存器重叠（v9.3-dev 线，2026-11-08；合并时并入 reg-relations.rkt，2026-11-13）

MRS 语法只定寄存器种类与写法，不管两个操作数是否同号。ARM ARM 定为 CONSTRAINED UNPREDICTABLE 的重合两条线各自查过：本分支在 `grammar/util/reg-relations.rkt` 按编码 id 列规则（评审 1 R1-9、评审 2 U-6/V-2，§20），只拒 clang 21 拒的；v9.3-dev 线在 `check.rkt` §9 按指令组与固定位选编码，clang 收的也拒。合并时取后者的范围、前者的位置（校验与分配器同一来源）：

| 规则 | 编码（`reg-relations.rkt`） | clang 21 | GNU as 2.42 |
|---|---|---|---|
| 独占存储的状态寄存器 Ws 与 Rt/Rt2/Rn 同号 | `*_ldstexcl[rp]` 带 `<Ws>` | 拒 | 收 |
| 成对加载 Rt == Rt2（含 SIMD/FP） | LDP/LDTP/LDPSW（无回写、前/后变址）、LDNP/LDTNP、LDXP/LDAXP、LDIAPP | LDP/LDPSW 无回写与 SIMD/FP 拒；LDXP/LDAXP、LDNP、通用寄存器 LDP 前/后变址、LDPSW 前/后变址、LDIAPP 收 | 收；LDXP/LDAXP/LDNP/LDP/LDPSW 警告 unpredictable |
| 回写的 Rn 与通用寄存器 Rt/Rt2 同号（Rn 为 SP 不算） | `*_ldst_imm{pre,post}`、`LDRA[AB]_64W`、`*_ldapstl_writeback`（LDAPR 后变址、STLR 前变址）、LDP/STP/LDTP/STTP/LDPSW 前/后变址、LDIAPP 后变址与 STILP 前变址（`ldiappstilp` 里 opc2 = 0000 的 4 个编码） | 拒；LDPSW 后变址、LDAPR/STLR 回写、LDIAPP、STILP 收 | 收；LDPSW 后变址警告 |
| MOPS 的三个寄存器两两不同 | `*_mem{cms,set}`、`*_memset_go` | 拒 | 未测 |

STGP 的解码没有回写重叠的条款（先读 Rt/Rt2 再写回 Rn），clang 也收，不在表里（v9.3-dev 线原按编码名 `_ldstpair_pre$` 选编码时误拒 `stgp x0, x1, [x0, #16]!`）。LDIAPP/STILP 的解码与 LDP/STP 相同（ARM ARM 注明「has the same CONSTRAINED UNPREDICTABLE behavior as LDP/STP」）。LDTP/LDTNP/STTP 是 GNU as 2.42 不认识的助记符，按 ARM ARM 列入。

分配器：这些规则对虚拟寄存器给出 `'distinct` 约束（`grammar/util/reg-constraints.rkt` → `pipeline/util/regalloc/interference.rkt` 的 `collect-encoding-constraints`）；另外同一条指令的两个写两两连干涉边（v9.3-dev 线的 `add-same-instruction-edges`）。后者原先还给独占存储的状态寄存器与本指令的读连边，与 `'distinct` 重复，合并时删去。

实测（合并树）：`test/overlap-test.rkt` 53 条（v9.3-dev 线 46 条，加 LDPSW 后变址、LDAPR/STLR 回写 7 条）全过，其中 15 条在合并前的规则上失败；上表新增各写法逐条用 clang 21（llvm-mc）与 GNU as 2.42 对拍。v9.3-dev 线的 186 写法对拍数据不在仓库里，合并后未重跑。

## 47. 校验器缺口（v9.3-dev 线，2026-11-08，合入前检视 A7；合并后的落点，2026-11-13）

v9.3-dev 线按检视记录（`docs/merge-review-2026-11-08.md` §2 A7）修了四项，验收以 clang 为准。合并时验收口径取本分支（clang 21 与 GNU as 2.42 都收才收，按源行写法；§1），各项落点：

| 项 | v9.3-dev 线的修法 | 合并后 |
|---|---|---|
| 虚拟寄存器的代号与寄存器列表 | `print.rkt` 先给寄存器列表编号：成员连号，取按列表长度对齐的空号；组写法起始号按组大小对齐（`tbl v.d.16b, {v.a.16b, v.b.16b}, v2.16b` 原先印成 `{v1.16b, v3.16b}`） | 移植进本分支的 `print.rkt`。GNU 输入的组写法 `zN*k.T` 源行匹配不上时按印出的文本再匹配（§1）；名字含 `$`、`-` 的虚拟寄存器解析器不收（报 invalid register / invalid symbol；虚拟寄存器名只取字母、数字与 `_`） |
| 字段与选项共用的数 | AdvSIMD 复制组下标 [0, 128/元素位数 − 1]；SVE DUP（indexed）[0, 512/元素位数 − 1]；MSR（immediate）ALLINT、PM、SVCR* 为 [0, 1]，其余 [0, 15] | 两条下标规则照取。MSR 取本分支的规则（§12）：DAIFSet/DAIFClr [0, 15]，其余 [0, 1]。`msr spsel, #15`、`msr pan, #15` clang 21 收、GNU as 2.42 拒（immediate value out of range 0 to 1，实测） |
| 8 位浮点立即数 | 十六进制是 imm8 原始编码（clang 的写法），解析器记为 `ast-imm/hex`，`names.rkt` 换成所表示的实数输出 | 取本分支（§12、§36）：十六进制写法由解析器报错。GNU as 2.42 对 8 条十六进制写法（FMOV 标量/向量、SVE FMOV/FDUP/FCPY）全报 invalid floating-point constant（实测）。`ast-imm/hex` 删去。实数与十进制整数按 ±n/16·2^r 查 |
| SVE 宽立即数（imm8 + sh） | `check.rkt` §10 按编码组查 | 取本分支的 `sve-arith-imm?`/`sve-dup-imm?`（评审 2 V-7/V-9，§25；单一来源 `syntax/util/constraint.rkt`）。v9.3-dev 线 `test/mrs-grammar-test.rkt`「SVE 宽立即数」的 33 条在合并树上全过 |
