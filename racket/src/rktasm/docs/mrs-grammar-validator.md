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
AST 指令 --print--> GNU 文本 --match(候选编码的规则树)--> 绑定 --check--> 结果   (运行时)
```

- **compile-grammar**（纯）：只取 A64 可达的规则（2330 条）与 4642 个编码/别名：汇编符号、`encoded_in`、字段宽度、编码固定位（别名代入 condition 的固定字段）、助记符首字面量。
- **print**（纯，`grammar/util/print.rkt`）：AST 指令印成 GNU 指令文本，校验、use-def（§6）与架构名（§8）共用这一个翻译。虚拟寄存器 `x.name` 按名字给物理编号（同名同号，`x.`/`w.` 共用，避开本指令出现的物理寄存器号，保持绑定操作数的相等关系）；`v0.s@1` → `v0.s[1]`；组写法 `z0*2.h` → `{z0.h-z1.h}`；`fp`/`lr` 由解析器读成 x29/x30；条件 `hs`/`lo` → `cs`/`cc`（MRS 只列 CS/CC）；重定位 `sym@PAGEOFF` → `:lo12:sym`。2026-11-08 前校验的是源行文本（`normalize.rkt` 另写一套改写，只在 GNU 输入一行一条指令时用）：组写法 `zN*k.T` 与名字含 `$`/`-` 的虚拟寄存器（解析器收）不改写，S 表达式输入没有源行，这些都只经旧实现（`add z1*2.h, z1*2.h, z4.h`、`ldr x.a$b, [x.a$b], #8`、`(stxr w1 x1 (x0))` 收下）。现在 `normalize.rkt` 的 `instruction-text`（源行 → 文本）也是解析后经 print 印出，只用于测试与解析器读不了的行（取去掉注释与标号的原文，报错时注明 MRS 是否收）。
- **match**（纯）：字符级回溯匹配。终结符用 MRS 给的正则（`SPACE` `\s+`、`COMMA` `\s*,\s*` …）。在此之上、clang 与 GNU as 都收的写法明列为扩展：整数可写十六进制与负号（是否合法由字段范围或运算翻转规则判定）；整数记号也收带小数点或指数的实数、`Real` 记号也收整数与十六进制（是否合法由 check 判定，只有浮点立即数收实数，§12）；`:lo12:sym` 一类重定位；`<label>` 处的符号名与局部数字标号 `1f`/`1b`；文本末尾的 `SPACE`（MRS 在空的可选组前也写 SPACE，如 `'SHUH' SPACE {∅ | PH}`）。结果是全部成功匹配的绑定（display、规则、原文、选中的候选、数值）。
- **check**（纯）：语法管不到的取值。同一 display 出现几次须同一写法（绑定操作数）；排列/数值/"2" 后缀选项的候选位串（`bits.rkt`）与编码固定位相容、共用字段的互相一致；数值落在字段可变位里（`SInteger` 有符号），取值有变换的按 ARM ARM：立即数移位量、逻辑立即数、`b5:b40`、`a..h`（MOVI D 为字节掩码）、EXT 下标、fbits、ADD/SUB 立即数（负数与 imm12<<12）、MOVZ 的 hw、扩展量 0–4、32 位移位量、ADDG/SUBG、32 位位域 immr/imms、内存偏移按访问大小缩放（`memory-spec.rkt`，`#imm, MUL VL` 不缩放）、位域别名的移位量/lsb/width、MOV 立即数可编码性（`gpr-mov-imm?`/`sve-mov-imm?`）、SVE bic/eon/orn 取反后的位掩码、8 位浮点立即数（§12）、元素下标与 MSR 立即数（§12）；W/X 寄存器与元素大小/另一个 `<R>`/TBZ 位号/扩展方式；扩展寄存器形式省略扩展须有 SP 且为 X；内存寄存器偏移 Wm 配 UXTW/SXTW、Xm 配 LSL/SXTX 或不写、LSL 须写量；clang 不收的 MRS 写法（MOVI `lsl #0`、CAS/CASP `#0`）；寄存器号与字段值不等的与序列（§7）。
- **validate-line**（纯，入口）：文本 → 与旧实现同结构的 `validation-result`。

旧实现不删。`current-validator`（环境变量 `RKTASM_VALIDATOR`）：`'legacy`（旧）、`'mrs`（新，默认）、`'compare`（两者都跑，结果取新的；判定不一致、或只经旧实现收下时报告）。

没有编码在语法上匹配的指令，只有所列的汇编器扩展写法用旧实现的判定：`custom-aliases.rktd` 的键（助记符、操作数类别、签名：`bic Xd, Xn, #imm`、`uxtb Xd, Wn` 等）与 `memory-spec.rkt` 的扩展（MRS 只列 `[Xn, Xm]` 的偏移也收 `[Xn, Xm, LSL #0]`，SVE 字节访存一类）；其余报「没有 MRS 编码在语法上匹配这条指令」（`syntax/component/validator.rkt` `assembler-extension?`）。2026-11-08 前任何无语法匹配的指令都取旧实现的判定，`fcmp s0, #1.0`、`fcmeq v0.4s, v1.4s, #1`、`fadd z0.s, p0/m, z0.s, #2.0` 收下并输出（clang 拒）。clang 收而 MRS 没有、也不在所列扩展里的写法现在拒：`fcmeq v0.4s, v1.4s, #0`（MRS 只列 `#0.0`）、`ptrue p0.s, #31`、`sxtw x0, x1`、`ld1 {v0.16b}, [x0], xzr`（`fmov s0, #0.0`/`#0` 由 §12 的浮点立即数规则拒，clang 把它换成 `fmov s0, wzr`）。旧解析器解析不了、MRS 语法收的行，报错里注明「按 MRS 汇编语法合法；rktasm 的解析器尚不支持此写法」。

## 2. 分层

本模块按目标结构放：

| 层 | 文件 | 内容 |
|---|---|---|
| util | `grammar/util/compile.rkt` | JSON 树 → 语法数据 |
| util | `grammar/util/normalize.rkt` | 源行 → 文本（经解析器与 print）；寄存器列表的两种写法 |
| util | `grammar/util/match.rkt` | 规则树 × 文本 → 绑定 |
| util | `grammar/util/check.rkt` | 绑定 → 违反 |
| util | `grammar/util/print.rkt` | AST 指令 → 文本与各操作数区间 |
| util | `grammar/util/roles.rkt` | 编码 × 寄存器 display → 读写角色 |
| util | `grammar/util/use-def.rkt` | AST 指令 → 匹配的编码 → 各操作数角色 |
| util | `grammar/util/names.rkt` | 裸标识符 → 标签或架构名（按匹配到的 display） |
| util | `grammar/util/effects.rkt` | 编码 → 访存、屏障、NZCV（按指令组与固定位） |
| component | `grammar/component/store.rkt` | 读 rktd、按助记符建索引、缓存 |
| component | `grammar/component/use-def.rkt` | 匹配结果的缓存（指令对象、文本两级）：角色与副作用 |
| driver | `driver/gen-assembly-grammar.rkt` | 读 JSON 与 sysreg 表、写 rktd |

util 不读写文件、无模块级可变状态；store 与角色缓存是有状态的部分。

## 3. 阶段

| 阶段 | 内容 |
|---|---|
| B1 | 校验：上述全部；frontend 把行文本交给校验（一行一条指令时；2026-11-08 起改为每条指令印出的文本，见 §1 print）。✓ 2026-11-03 |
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
- `<systemreg>`：Instructions.json 只列两个代表名（ACTLR_EL3、ACTLR_EL2）。生成时把这些选项的候选换成 `sysreg-table.rktd`（Registers.json 导出，676 个具名寄存器）的全部名字；名字到编码仍由 `syntax/component/sysreg.rkt` 查。

## 6. B2a：按编码的读写角色

旧实现（`semantic/component/use-def.rkt`）按助记符查模式表（`use-def-patterns.rktd`，由 MRS 约束数据导出）、按操作数位置给角色；同一助记符的不同编码（AdvSIMD `BCAX Vd` 只写，SVE `BCAX Zdn` 读写）共用一个模式，累加类（`FMLA`、`SDOT`、`SHA256H` …）只记一个角色。

新实现：

```
ast-ins --print--> 文本 + 各操作数区间 --match/check--> 编码 + 绑定(带区间) --roles--> 各操作数角色
```

- **print**（纯）：§1，校验用的同一个翻译。寄存器列表先按逗号写法，不匹配再按区间写法（SME2 多向量 `{z0.h-z1.h}`）。
- **roles**（纯）：寄存器 display 的字段名后缀（`encoded_in`）：`d` def；`n m a k g …` use；`dn da dm` def+use；`t` 读内存的 def、写内存的 use（固定位 `L`，否则按助记符），`CB*/TB*/BR` 的 use；`s` 为 CAS/CASP def+use、独占存储 def、MOPS CPY def+use、其余 use。MRS 开源版无伪码，下列按 ARM ARM 语义列表：累加/插入/保留（MLA、SDOT、FMLA、SSRA、SLI/SRI、BSL/BIT/BIF、TBX、SADALP、SHA*/SM3*/SM4E/AESE/AESD、INS、FMOV 到高半、MOVK、BFM 族）、写高半的 "2" 形式（XTN2、SHRN2、ADDHN2 …）、单结构加载、SVE/SME 合并谓词 `/M`、成对原子（SWPP、LDCLRP、LDSETP、RCW*P）、MOPS 的 Rd/Rn。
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

## 10. 访存定序（2026-11-08）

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

## 11. 寄存器重叠（2026-11-08）

MRS 语法只定寄存器种类与写法，不管两个操作数是否同号；以下写法原先全部通过，而 ARM ARM 定为 CONSTRAINED UNPREDICTABLE。`grammar/util/check.rkt` §9 按编码字段（`Rs`/`Rt`/`Rt2`/`Rn`）比寄存器号；编码按指令组（`encoding-group`）与固定位选，条款取自各指令的解码伪码：

| 规则 | 编码 | clang 21 |
|---|---|---|
| 独占存储的状态寄存器 Ws 与 Rt/Rt2/Rn 同号 | `ldst/ldstexcl*` 且 L=0 | 拒 |
| 成对加载 Rt == Rt2（含 SIMD/FP） | `ldst/ldstpair_{off,pre,post}`、`ldst/ldstnapair_offs`、`ldst/ldstexclp` 且 L=1；LDIAPP（`ldst/ldiappstilp`，L=1，opc2=000x） | 多数拒；LDXP/LDAXP、LDNP、通用寄存器 LDP 前/后变址、LDPSW 前变址、LDIAPP 收 |
| 回写的 Rn 与通用寄存器 Rt/Rt2 同号（Rn 为 SP 不限） | `ldst/ldst_imm{pre,post}`、`ldst/ldstpair_{pre,post}`（STGP 除外）、`ldst/ldapstl_writeback`、`ldst/ldst_pac` 且 W=1；LDIAPP 后变址、STILP 前变址（`ldst/ldiappstilp`，opc2=0000） | 拒；LDPSW 后变址、LDIAPP、STILP 收 |

clang 收而 ARM ARM 同为不可预测的写法一并拒收（没有正当用途）。LDIAPP/STILP 的解码与 LDP/STP 相同（ARM ARM 注明「has the same CONSTRAINED UNPREDICTABLE behavior as LDP/STP」）。STGP（`ldstpair`，opc=01 VR=0 L=0）的解码没有回写重叠的条款（先读 Rt/Rt2 再写回 Rn），clang 也收，不拒；原先按编码名正则 `_ldstpair_pre$` 选编码，`stgp x0, x1, [x0, #16]!` 被误拒（2026-11-08 改为按组与固定位）。对拍（186 写法，含 SIMD 回写、SP 基址、无回写等不重叠对照）：clang 拒的 75 条 rktasm 全拒；rktasm 多拒 11 条，全是上表 clang 收的那几类。

## 12. 校验器缺口（2026-11-08，合入前检视 A7）

以下按检视记录（`docs/merge-review-2026-11-08.md` §2 A7）逐项修，验收以 clang（`-mcpu=apple-m4`；SVE/SME 用 `-march=armv9.2-a+sve2+sme2`）为准，ARM ARM 定为 CONSTRAINED UNPREDICTABLE 的写法 clang 收也拒。

| 项 | 原先 | 现在 |
|---|---|---|
| 虚拟寄存器的代号与寄存器列表 | 代号按出现顺序取同类第一个空号：`tbl v.d.16b, {v.a.16b, v.b.16b}, v2.16b` 印成 `{v1.16b, v3.16b}`（v2 被占）而被拒、use-def 退回旧表；组 `z.a*2` 在 z0 被占时印成 `{z1.h-z2.h}`（未对齐） | `print.rkt` 先给寄存器列表编号：成员连号，由已知号的成员推出，否则取按列表长度（2 的幂）对齐的空号；组写法的起始号按组大小对齐（分配器同样给连号、对齐的寄存器）。组写法 `zN*k.T`、名字含 `$`/`-` 的虚拟寄存器与 S 表达式输入原先不经 MRS 校验，见 §1 print |
| 字段与选项共用的数 | 数的字段全与选项绑定共用（INS/UMOV/SMOV/DUP 元素的 imm5 与 `<Ts>`，MSR 立即数的 CRm 与 `<pstatefield>`）时可变位数算作 0，不查：`ins v0.d[2], x1`、`umov w0, v1.s[4]`、`msr daifset, #16` 收；INS（元素）的 `<index2>`（imm4）按 4 位查；SVE DUP（indexed）的 imm2:tsz 套了移位量规则（`dup z0.s, z1.s[16]` 收、`dup z0.b, z1.b[63]` 拒） | MRS 的选项候选只部分带位串（`<pstatefield>`、SVE `<T>` 不带；MOV 到通用寄存器的别名不固定 imm5），按 ARM ARM 写范围：AdvSIMD 复制组（`simd_dp/asimdins`、`simd_dp/asisdone`）的下标 [0, 128/元素位数 − 1]；SVE DUP（indexed）[0, 512/元素位数 − 1]；MSR（immediate）ALLINT、PM、SVCRSM/SVCRZA/SVCRSMZA 为 [0, 1]（CRm<3:1> 是字段编码），其余 [0, 15]。没有规则而字段全共用时，以字段全部可变位为上限 |
| 8 位浮点立即数 | MRS 把 FMOV（标量、向量）的 `<imm>` 写成 SInteger，按 8 位有符号整数查：`fmov d0, #64` 收、`fmov s0, #0xff` 拒、`fmov d0, #1.0` 无语法匹配；SVE FDUP/FCPY/FMOV 的 `<const>`（Real）不查（`fmov z0.s, #0.1` 收）；AST 只存值，`fmov s0, #0x70` 输出为 `#112`（clang 读作 112.0，不能编码） | 编码组 `simd_dp/floatimm`、`simd_dp/asimdimm` 且 cmode=1111、`sve_int_dup_fpimm(_pred)` 的立即数按 ARM ARM VFPExpandImm 查：实数与十进制整数是数值，须为 ±n/16·2^r（n 为 16–31，r 为 −3..4；0 不能表示）；十六进制是 imm8 原始编码，须在 [0x0, 0xff]（clang 的写法）。解析器把十六进制写的立即数记为 `ast-imm/hex`（值不变），print 照写十六进制；`names.rkt` 在浮点立即数位置把它换成所表示的实数（`#0x70` → 1.0），输出 `fmov s0, #1.0`，clang 汇编出同一编码；其余位置的十六进制照旧是整数。其他位置的实数报「须为整数」。S 表达式输入没有十六进制写法（读入即为整数，按数值） |
| SVE 宽立即数（imm8 + sh） | 只按 imm8 的 8 位查：`add z0.s, z0.s, #256`、`dup z0.s, #-32768` 拒（clang 取 sh=1 收），`add z0.b, z0.b, #255, lsl #8`、`dup z0.b, #1, lsl #8` 收（ARM ARM：size:sh = 001 未定义） | `check.rkt` §10，编码组 `sve_int_arith_imm0`（ADD/SUB/SUBR/SQADD/SQSUB/UQADD/UQSUB，无符号）、`sve_int_dup_imm(_pred)`（DUP/CPY 与 MOV 别名，有符号）：写 `lsl #8` 时 imm 为 8 位数；省略（或写 `lsl #0`）时值为 8 位数或其 256 倍（8 位元素只能是前者）；DUP/CPY 的值先按元素位宽回绕（`dup z0.b, #255` 即 −1，`dup z0.h, #255, lsl #8` 即 −1 << 8）；8 位元素写 `lsl #8` 报错。MOV（DUP 别名）不写移位时仍按 DUP/DUPM 可编码性判定 |
