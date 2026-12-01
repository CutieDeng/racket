# x86-decoder.md — 由 Intel XED 数据文件驱动的 x86-64 解码器

2026-11-26。分支 `feat/rktasm-x86-decode`（基于 v9.3-dev a46239d38f）。

## 1. 结论与数字

| 项 | 结果 | 等级 |
|---|---|---|
| 与 llvm-objdump（LLVM 23.1.5）逐条比对：本机 114 个含 x86_64 切片的 Mach-O（`/bin`、`/sbin`、`/usr/lib/system`、`/usr/lib/dyld`）+ rktcrypto 24 个 x86 内核交叉汇编的 ELF | 1 742 788 条指令中 1 742 787 条长度与 Intel 文本逐字相同；剩 1 条是有意分歧（`lock mov`，§5 A1）。长度不一致 0、多形匹配 0 | 已验证 |
| 其中 SIMD 密集部分（24 个内核：SHA-NI、AES-NI/VAES、VPCLMULQDQ、AVX2、AVX-512F/BW/VL/IFMA、MULX/ADX） | 40 191 / 40 191 相同 | 已验证 |
| 随机编码对照 LLVM C 反汇编 API（`test/x86/decode-fuzz.rkt`，每种子 30 000 例） | 种子 5：双方都拒绝 20 622、一致 7 372、仅本解码器接受 308、仅 LLVM 接受 1 530、长度不同 18、文本不同 150；种子 6：20 557 / 7 403 / 287 / 1 584 / 17 / 152。双方都接受且长度相同者文本一致 98.0%。长度不同的全部属于 §5 A6、B4 两类；其余分歧归入 §5 各类 | 已验证（计数与分类）／推断（B 类归因） |
| 速度（Apple M 系列，Racket 9.3 CS） | 解码 + 文本约 48 000 条/s（1 706 664 条 35 s，含 llvm-objdump 解析）；装表 + 编译 0.13 s；生成表 0.6 s | 已验证 |
| 覆盖 | XED v2026.08.23 默认构建的全部数据文件：9 130 个指令块、10 994 个形式、264 个非终结符 | 已验证 |

限制：只实现 64 位模式；XOP（8F）与 3DNow!（0F 0F）的长度解码未移植，它们的形式被跳过；16/32 位模式的规则在表里但不用。

## 2. 数据来源

- Intel XED，`github.com/intelxed/xed` 标签 v2026.08.23（提交 0bcb6237345c5066726dcc08b3d87928df3b5b26，Apache-2.0）。不入库；`driver/x86-xed-decode-gen.rkt <xed-checkout>` 生成 `x86/data/xed-decode.rktd`（3.4 MB，`.gitignore` 已覆盖 `x86/data/*.rktd`），表里记录检出路径与提交。
- 读哪些文件按 XED 默认构建（`xed_mbuild.py`）：`datafiles/files.cfg`、`files-xregs.cfg`，`xed_mbuild.py` 里每个 `_add_normal_ext(env,'…')`，再加 `pysrc/xed_chips_to_layers.py` 的 `CHIPS_TO_LAYER` 里全部芯片的层（XED 默认全开）。两份清单都从检出里读，换新版 XED 不改生成器。得 116 个 cfg、37 个 dec-patterns 文件、126 个 dec-instructions 文件；spine 取优先级最高的 `avx512f/uisa-spine.txt`。
- 指令块的取舍照 XED `pysrc/generator.py` 的 `read_input` + `remove_overridden_versions`：同一指令组内 `UDELETE`/`DELETE` 删掉对应块（不论文件先后），同 ICLASS 只留最高 `VERSION`（例：`hswbmi/tzcnt-isa.xed.txt` 的 BSF VERSION 1 取代基表 BSF）。本版本删 9 块、被新版本取代 2 块。

## 3. 设计

三层（`docs/design-structure.md`）：

| 文件 | 层 | 内容 |
|---|---|---|
| `x86/util/xed-data.rkt` | util | XED 文本格式的解析：cfg、非终结符规则、指令块、宏（state）、字段、宽度、寄存器、操作码图 |
| `x86/util/decode.rkt` | util | 编译表、长度解码（ILD）、形式匹配、非终结符解释、操作数求值；接口 `x86-decode` 的声明 |
| `x86/util/disasm.rkt` | util | Intel 语法文本（LLVM 的写法，§4） |
| `x86/component/decode.rkt` | component | 首次使用时装表并编译，实现 `x86-decode` |
| `driver/x86-xed-decode-gen.rkt` | driver | XED 检出 → `xed-decode.rktd` |
| `driver/x86-disasm.rkt` | driver | 命令行反汇编（原始字节文件或 `--hex`） |
| `driver/wiring-x86.rkt` | driver | 装配：`x86-spec` 与 `x86-decode` |

解码一条指令，与 XED 的对应：

1. **长度解码**：XED 的 `src/dec/xed-ild.c` 是手写 C，照 64 位路径移植：遗留前缀（66/67/段/F0/F2/F3，REX 被后续前缀作废）、REX、REX2（D5）、VEX（C4/C5，pp 重编码 0 1 3 2）、EVEX（62，APX 布局：3 位 map、P0[3]=B4、NF/ND/SCC）、0F/0F38/0F3A、ModRM、SIB、ModRM 隐含的位移；EVEX 的 L'L=11 检查、z 配 k0 检查、VEX/EVEX 前的 66/F2/F3/REX 检查；APX 的 late_evex_scanner（内存形式 UBIT=1、REXX4=~U）。
2. **有无 ModRM**：XED 不在 C 里，而由生成器从模式推出（`pysrc/ild_modrm.py`）：模式含 `MODRM()` 或 `MOD[` 为有；只有 `MOD[..]` 而无 `MODRM()`/`VMODRM`/`MOD=3` 为“忽略 MOD”（MOV CR/DR：不读 SIB/位移）；遗留 map1 的 0xFF（UD0）按 `MODE_SHORT_UD0`。这里同样从模式推出。
3. **EOSZ/EASZ**：spine 的 `OSZ_NONTERM`/`ASZ_NONTERM`，模式里若有给 EOSZ/EASZ 赋值的非终结符（DF64、REFINING66、IMMUNE66 …）则用它（XED `ild_eosz.py`、`ild_easz.py` 的做法）。只取 EOSZ/EASZ 的值，其余动作在第 5 步随模式执行。
4. **选形式**：XED 把同一 (vexvalid, map, opcode) 下所有形式的约束合成散列表，生成时冲突即报错，所以形式两两不交。这里逐个试 (vexvalid, map, opcode) 的形式：先查全部约束（`F=v`、`F!=v`、宏展开、ModRM 字面位），再按序执行非终结符；字段属性 `DS`（解码器忽略，如 `SKIP_OSZ`）的约束跳过。不止一个形式通过时记入 `insn-ambiguous`，不静默取舍——全部比对中为 0。
5. **非终结符**：规则 `lhs | rhs` 照字面解释：`lhs` 的约束在进入时查，嵌套调用与捕获按序执行；`rhs` 赋值，`F=NT()` 取被调用者的 `OUTREG`，`error` 失败。立即数与非 ModRM 位移（`UIMM0[i/16]`、`UIMM0[ssss_uuuu]`、`DISP[d/32]`）记为宽度请求。
6. **读位移与立即数**：选定形式后按请求的宽度读（XED 在 ILD 里用由同一批非终结符生成的按操作码查找表，`ild_imm.py`、`ild_disp.py`）。
7. **收尾**：XED `xed_decode_finalize_operand_storage_fields` 的锁前缀检查（F0 而指令无 `LOCKED` 属性 → 拒绝）；寄存器查找无规则或得 `XED_REG_ERROR` → 拒绝（XED 的 `XED_ERROR_BAD_REGISTER`）。
8. **操作数**：`REGn=NT()` 经非终结符查寄存器；`MEM0/MEM1/AGEN` 取 `SEG/BASE/INDEX/SCALE/DISP`；EVEX 的 disp8 乘 N = NELEM × ELEMENT_SIZE / 8；宽度 `vv`（EVEX 可变）为 NELEM × ELEMENT_SIZE；保留 XED 的可见性（EXPL/IMPL/SUPP）与 `TXT=` 标注。

解码控制字段（XED 由芯片设置的 DI 字段，`set_chip_modes`）：XED 无芯片时全为 0；这里默认取当代 CPU：LZCNT、TZCNT、CET、PAUSE、WBNOINVD、CLDEMOTE、PREFETCHI、MOVRS、IBHF 为 1，MPXMODE 0，MODE_SHORT_UD0 0。可在节配置 `x86-decode-config` 的 `controls` 里换。

## 4. 文本（`x86/util/disasm.rkt`）

目标是与 llvm-objdump 的 Intel 语法逐字可比，规则都来自比对中出现过的差异：条件码 LLVM 拼法（JNBE→ja，CMPNBEXADD→cmpaxadd）；`_LOCK`/`REP_`/`_NEAR`/`_XMM` 等后缀；64 位立即数或 64 位绝对地址的 MOV 写 movabs；显示 EXPL 与 IMPL 寄存器，隐含立即数（`shr eax` 不写 1）与 x87 单操作数形式的隐含 ST0 不显示；立即数按编码宽度与操作宽度定有无符号；SIB 无索引而有比例或非必需时写 `riz`；前缀里的段写在内存操作数上；EVEX 的 `{kN}`、`{z}`、`{1toN}`、`{rn-sae}`；`vpcmp`/`cmpps` 谓词别名；字符串指令的隐含内存操作数；`{vex}`（AVX-VNNI、AVX-IFMA）与 `{nf}`（APX）伪前缀。文本只用于比对与阅读，解码结果本身是 `insn`/`opnd` 结构。

## 5. 与 LLVM 的分歧（随机编码对照）

分歧分两类：XED 与 LLVM 的取舍不同（这里保持 XED），以及推断为 LLVM 侧错误的。

| 编号 | 现象 | 解码器 | 依据 | 等级 |
|---|---|---|---|---|
| A1 | F0 加在不可加锁的指令上（`lock mov`、`lock clts`） | 拒绝 | XED finalize；CPU 产生 #UD | 已验证（XED 源码） |
| A2 | VEX/EVEX 前有 66/F2/F3/REX；REX2 之后又有遗留前缀 | 拒绝 | xed-ild.c `catch_invalid_rex_or_legacy_prefixes`、`rex2_scanner` | 已验证（XED 源码） |
| A3 | EVEX L'L=11 而非寄存器舍入形式；EVEX.z=1 配 k0 | 拒绝 | xed-ild.c `bad_ll_check`、`bad_z_aaa` | 已验证（XED 源码） |
| A4 | F2/F3/66 加在没有该前缀形式的指令上（MMX、SHA、VMX、MOVDIRI 等），LLVM 忽略前缀照常解码 | 拒绝 | XED 模式要求 `no_refining_prefix` | 已验证（XED 数据） |
| A5 | REX2 加在 APX 列为 #UD 的操作码上（Jcc rel32、IN/OUT、moffs、WRMSR、SYSEXIT …）；APX map 4 的 z=1 或 L'L≠0 | 拒绝 | XED 模式 `norex2_prefix`、`ZEROING=0`、`VL128` | 已验证（XED 数据）；与 APX 规范原文的逐条对照未做 |
| A6 | 64 位模式下 66 加在近程 Jcc/JMP 上 | rel32（66 被忽略） | XED 按 Intel；LLVM 解成 rel16（AMD 行为） | 已验证（两边行为）；厂商差异 |
| A7 | 0F 1E /r 等保留 NOP、0F 0D /2–7、D6（UDB）、D2 /6（SAL）、MOV CR/DR 的 MOD≠3 | 接受 | XED 数据；MOV CR/DR 的 MOD 位 CPU 忽略 | 已验证（XED 数据） |
| B1 | EVEX 向量寄存器 rm：P0[3]（APX B4）为 1 时 LLVM 把它当 rm 第 5 位（并出现 `k2`、`cs`、`K4_K5` 这类非向量寄存器名）；XED 用 EVEX.X，忽略 B4 | XED 的取法 | LLVM 输出的寄存器类错误 | 推断（缺 APX 规范条文核对） |
| B2 | REX2 的 R4/X4/B4 用在 XMM 上：LLVM 扩到 xmm16–31；XED 只扩通用寄存器 | XED 的取法 | 遗留 SSE 编码只有 16 个 XMM | 推断（缺规范条文） |
| B3 | REX2 前的 66/F3 作为强制前缀：LLVM 丢掉（`66 d5 … 74` 出 `pcmpeqb mm`，`pop rsi`）；XED 保留（`xmm`、`pop si`） | XED 的取法 | REX 的行为同此 | 推断 |
| B4 | REX2，SIB.base=101、mod=00、B4=1：XED 为无基址 + disp32，LLVM 为基址 r21/r29、无位移（长度差 4） | XED 的取法 | ModRM/SIB 表的“无基址”只看低 3 位 | 推断（缺规范条文） |
| C1 | LLVM 23 有而本 XED 版本没有的指令（`vbmac*16x16x16`） | 拒绝 | 表中无形式 | 已验证 |
| C2 | LAR/LSL 的寄存器源宽度、UD1 的 REX.W、VPERMIL2PS 的立即数低 4 位、F2 加在 OUTS 上 | 按 XED 数据 | 文本差异，长度相同 | 已验证（差异存在）；哪边对未知 |

## 6. 复现

```bash
cd racket/src/rktasm
racket driver/x86-xed-decode-gen.rkt <xed-v2026.08.23 检出>      # 生成 x86/data/xed-decode.rktd
racket test/x86/decode-tests.rkt                                 # 单元测试（无表时 SKIP）
racket test/x86/xed-data-tests.rkt                               # 解析器测试（不需 XED）
racket test/x86/decode-diff.rkt /bin/ls <更多 x86_64 二进制或 .o>  # 对照 llvm-objdump
racket test/x86/decode-fuzz.rkt --count 30000 --seed 1           # 对照 libLLVM（Homebrew llvm）
racket driver/x86-disasm.rkt --base 0x1000 --hex "48 01 d8 c3"
```

`decode-diff.rkt`、`decode-fuzz.rkt`、`llvm-disasm.rkt` 有空的 `test` 子模块，不进 `raco test`（它们要外部二进制与 libLLVM）。

## 7. 待决

- B1–B4 的归因需要对照 Intel APX 规范的条文；若规范与 XED 不同，应以规范为准修 XED 数据的解释或在这里加例外。
- 16/32 位模式：ILD 的模式相关分支（段前缀提示、VEX/EVEX 在非 64 位下的识别）未移植。
- XOP/3DNow! 的长度解码未移植。
- 性能：形式逐个尝试、状态为不可变散列；若用于大批量（游戏可执行文件的全量反汇编），可按 XED 的做法把约束预编译成按操作码的判定表。
