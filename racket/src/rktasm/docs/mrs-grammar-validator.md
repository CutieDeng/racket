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
文本 --normalize--> GNU 文本 --match(候选编码的规则树)--> 绑定 --check--> 结果   (运行时)
```

- **compile-grammar**（纯）：只取 A64 可达的规则（2330 条）与 4642 个编码/别名：汇编符号、`encoded_in`、字段宽度、编码固定位（别名代入 condition 的固定字段）、助记符首字面量。
- **normalize**（纯）：源行换成 GNU 指令文本，只改操作数部分（`b.eq` 的 `b.` 不是虚拟寄存器）。去掉 `//`、`;` 注释与行首标号；虚拟寄存器 `x.name` 按名字给物理编号（同名同号，`x.`/`w.` 共用，避开本行出现的物理寄存器号，保持绑定操作数的相等关系）；`v0.s@1` → `v0.s[1]`；同义写法 `fp`/`lr` → `x29`/`x30`，条件 `hs`/`lo` → `cs`/`cc`（MRS 只列 CS/CC）。
- **match**（纯）：字符级回溯匹配。终结符用 MRS 给的正则（`SPACE` `\s+`、`COMMA` `\s*,\s*` …）。在此之上、clang 与 GNU as 都收的写法明列为扩展：整数可写十六进制与负号（是否合法由字段范围或运算翻转规则判定）；`:lo12:sym` 一类重定位；`<label>` 处的符号名与局部数字标号 `1f`/`1b`；文本末尾的 `SPACE`（MRS 在空的可选组前也写 SPACE，如 `'SHUH' SPACE {∅ | PH}`）。结果是全部成功匹配的绑定（display、规则、原文、选中的候选、数值）。
- **check**（纯）：语法管不到的取值。同一 display 出现几次须同一写法（绑定操作数）；排列/数值/"2" 后缀选项的候选位串（`bits.rkt`）与编码固定位相容、共用字段的互相一致；数值落在字段可变位里（`SInteger` 有符号），取值有变换的按 ARM ARM：立即数移位量、逻辑立即数、`b5:b40`、`a..h`（MOVI D 为字节掩码）、EXT 下标、fbits、ADD/SUB 立即数（负数与 imm12<<12）、MOVZ 的 hw、扩展量 0–4、32 位移位量、ADDG/SUBG、32 位位域 immr/imms、内存偏移按访问大小缩放（`memory-spec.rkt`，`#imm, MUL VL` 不缩放）、位域别名的移位量/lsb/width、MOV 立即数可编码性（`gpr-mov-imm?`/`sve-mov-imm?`）、SVE bic/eon/orn 取反后的位掩码；W/X 寄存器与元素大小/另一个 `<R>`/TBZ 位号/扩展方式；扩展寄存器形式省略扩展须有 SP 且为 X；内存寄存器偏移 Wm 配 UXTW/SXTW、Xm 配 LSL/SXTX 或不写、LSL 须写量；clang 不收的 MRS 写法（MOVI `lsl #0`、CAS/CASP `#0`）。
- **validate-line**（纯，入口）：文本 → 与旧实现同结构的 `validation-result`。

旧实现不删。`current-validator`（环境变量 `RKTASM_VALIDATOR`）：`'legacy`（旧）、`'mrs`（新，默认）、`'compare`（两者都跑，结果取新的；判定不一致、或只经旧实现收下时报告）。

没有编码在语法上匹配的行（MRS 之外的汇编器写法：`bic Xd, Xn, #imm`、`uxtb Xd, Wn`、SVE 字节 `[Xn, Xm, LSL #0]` 等，即 `custom-aliases.rktd` 与 `memory-spec.rkt` 里的扩展）用旧实现的判定。旧解析器解析不了、MRS 语法收的行，报错里注明「按 MRS 汇编语法合法；rktasm 的解析器尚不支持此写法」。

## 2. 分层

本模块按目标结构放：

| 层 | 文件 | 内容 |
|---|---|---|
| util | `grammar/util/compile.rkt` | JSON 树 → 语法数据 |
| util | `grammar/util/normalize.rkt` | rktasm 写法 → GNU 写法 |
| util | `grammar/util/match.rkt` | 规则树 × 文本 → 绑定 |
| util | `grammar/util/check.rkt` | 绑定 → 违反 |
| util | `grammar/util/print.rkt` | AST 指令 → 文本与各操作数区间 |
| util | `grammar/util/roles.rkt` | 编码 × 寄存器 display → 读写角色 |
| util | `grammar/util/use-def.rkt` | AST 指令 → 匹配的编码 → 各操作数角色 |
| component | `grammar/component/store.rkt` | 读 rktd、按助记符建索引、缓存 |
| component | `grammar/component/use-def.rkt` | 角色缓存（指令对象、文本两级） |
| driver | `driver/gen-assembly-grammar.rkt` | 读 JSON 与 sysreg 表、写 rktd |

util 不读写文件、无模块级可变状态；store 与角色缓存是有状态的部分。

## 3. 阶段

| 阶段 | 内容 |
|---|---|
| B1 | 校验：上述全部；frontend 把行文本交给校验（一行一条指令时）。✓ 2026-11-03 |
| B2a | use-def：寄存器操作数的读写角色按匹配到的编码定（§6）。✓ 2026-11-03 |
| B2b | 下游：从绑定构造 AST（寄存器列表下标、`pn`、ZA 瓦片/切片、ZT0 的 AST 形状），use-def 与 emit 补对应形状 |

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
- B1 不改变能进入下游的指令集合：AST 仍由 gnu-parser 产生。
- `<systemreg>`：Instructions.json 只列两个代表名（ACTLR_EL3、ACTLR_EL2）。生成时把这些选项的候选换成 `sysreg-table.rktd`（Registers.json 导出，676 个具名寄存器）的全部名字；名字到编码仍由 `syntax/sysreg.rkt` 查。

## 6. B2a：按编码的读写角色

旧实现（`semantic/use-def.rkt`）按助记符查模式表（`use-def-patterns.rktd`，由 MRS 约束数据导出）、按操作数位置给角色；同一助记符的不同编码（AdvSIMD `BCAX Vd` 只写，SVE `BCAX Zdn` 读写）共用一个模式，累加类（`FMLA`、`SDOT`、`SHA256H` …）只记一个角色。

新实现：

```
ast-ins --print--> 文本 + 各操作数区间 --match/check--> 编码 + 绑定(带区间) --roles--> 各操作数角色
```

- **print**（纯）：与 normalize 对源行的结果同形（虚拟寄存器按名字编号、`[n]` 下标、`hs`/`lo` → `cs`/`cc`、`:lo12:`）。寄存器列表先按逗号写法，不匹配再按区间写法（SME2 多向量 `{z0.h-z1.h}`）。
- **roles**（纯）：寄存器 display 的字段名后缀（`encoded_in`）：`d` def；`n m a k g …` use；`dn da dm` def+use；`t` 读内存的 def、写内存的 use（固定位 `L`，否则按助记符），`CB*/TB*/BR` 的 use；`s` 为 CAS/CASP def+use、独占存储 def、MOPS CPY def+use、其余 use。MRS 开源版无伪码，下列按 ARM ARM 语义列表：累加/插入/保留（MLA、SDOT、FMLA、SSRA、SLI/SRI、BSL/BIT/BIF、TBX、SADALP、SHA*/SM3*/SM4E/AESE/AESD、INS、FMOV 到高半、MOVK、BFM 族）、写高半的 "2" 形式（XTN2、SHRN2、ADDHN2 …）、单结构加载、SVE/SME 合并谓词 `/M`、成对原子（SWPP、LDCLRP、LDSETP、RCW*P）、MOPS 的 Rd/Rn。
- **use-def**（纯）：取第一个通过 check 的匹配；绑定按区间落到 AST 操作数，同一操作数有读有写为 def+use；破坏性字段（`<Xdn>`/`<Wdn>` 两个视图、`<Zdn>` 两次）按字段算重复，后出现的为 use；`<Vt>`/`<Vt2>` 同在 Rt 但不是同一寄存器，按 display 算。
- **缓存**（组件）：流水线各趟对同一条指令反复取 use-def；bn_fips32.asm 15613 条指令印出的文本 273 种。两级缓存（`ast-ins` 弱表 eq?；文本与区间 equal?）后，该文件汇编 1.27 s（旧）/ 1.29 s（新），无缓存时 5.37 s。
- 内存操作数仍按寻址模式（前/后变址的基址 def+use）。没有编码匹配的指令用旧实现。

`current-use-def`（环境变量 `RKTASM_USEDEF`）：`'legacy`、`'mrs`（默认）、`'compare`（两者都算，取新的，不一致时报告）。

## 6.1 B2a 实测（2026-11-03）

- crypto/asm 与 example 共 32159 条指令：没有编码匹配 0；与旧实现角色不同 358 条，4 个助记符：BCAX 150、XAR 144、EOR3 60、AESMC 4，均为旧实现把 SVE 破坏性形式（`Zdn` 读写）的模式用到 AdvSIMD 形式（`Vd` 只写）；新实现为 def，按 ARM ARM 正确。
- 合成（每编码一条、旧解析器读得了的 3714 条）：角色相同 2664、不同 659（逐类核对，不同处新实现按 ARM ARM 正确：累加类旧记 def 或 use、原子与独占存储状态寄存器、SWP、PTRUE、SYSL …）、无匹配 391（322 为合成写法本身不合法：1 个寄存器的区间 `{z1.h-z1.h}` 314、数字标号写作 `1` 8；69 为合成文本取值不合法）。
- 默认切到 `'mrs` 后：crypto/asm 44/44（Apple、ELF）与 example 38/38 输出逐字节相同；regen.sh check 为既有的两处 DRIFT（keccak、p256）；全套件 748 测 1 错（既有 gnu-writer 语料）。
