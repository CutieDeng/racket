# x86-decoder.md — 由 Intel XED 数据文件驱动的 x86-64 解码器

2026-11-26。分支 `feat/rktasm-x86-decode`（基于 v9.3-dev a46239d38f）。

## 1. 结论与数字

| 项 | 结果 | 等级 |
|---|---|---|
| 与 llvm-objdump（LLVM 23.1.5）逐条比对：本机 114 个含 x86_64 切片的 Mach-O（`/bin`、`/sbin`、`/usr/lib/system`、`/usr/lib/dyld`）+ rktcrypto 24 个 x86 内核交叉汇编的 ELF | 1 742 788 条指令中 1 742 787 条长度与 Intel 文本逐字相同；剩 1 条是有意分歧（`lock mov`，§5 A1）。长度不一致 0、多形匹配 0。2026-12-07 修 §5 D 类后重跑：1 742 836 条中 1 742 835 条相同，剩同一条 `lock mov`（父提交同输入同为 1 742 835） | 已验证 |
| 其中 SIMD 密集部分（24 个内核：SHA-NI、AES-NI/VAES、VPCLMULQDQ、AVX2、AVX-512F/BW/VL/IFMA、MULX/ADX） | 40 191 / 40 191 相同 | 已验证 |
| 随机编码对照 LLVM C 反汇编 API（`test/x86/decode-fuzz.rkt`，每种子 30 000 例） | 2026-12-07 起比对不再删 LLVM 文本里的 rep/repne/addr32/lock/xacquire/xrelease 等前缀（此前的归一化把 LLVM 有、本解码器没有的前缀删掉，掩盖了 §5 D1–D7）；生成器的 VEX map 加入 5、7。种子 5：双方都拒绝 20 686、一致 7 339、仅本解码器接受 308、仅 LLVM 接受 1 509、长度不同 18、文本不同 140；种子 6：20 629 / 7 372 / 286 / 1 559 / 17 / 137。双方都接受且长度相同者文本一致 98.1%（父提交同一比对程序：文本不同 738 / 761，一致 92.1%）。长度不同的全部属于 §5 A6、B4；文本不同的按 §5 B1–B3、B5–B10、C2–C6、E1 归类，另有 2 例（E2、E3）未理解 | 已验证（计数与分类）／推断（B 类归因） |
| 速度（Apple M 系列，Racket 9.3 CS） | 解码 + 文本约 48 000 条/s（1 706 664 条 35 s，含 llvm-objdump 解析）；装表 + 编译 0.13 s；生成表 0.6 s | 已验证 |
| 覆盖 | XED v2026.08.23 默认构建的全部数据文件：9 130 个指令块、10 994 个形式、264 个非终结符 | 已验证 |

限制：只实现 64 位模式；XOP（8F）与 3DNow!（0F 0F）的长度解码未移植，它们的形式被跳过；16/32 位模式的规则在表里但不用。

## 2. 数据来源

- Intel XED，`github.com/intelxed/xed` 标签 v2026.08.23（提交 0bcb6237345c5066726dcc08b3d87928df3b5b26，Apache-2.0）。`driver/x86-xed-decode-gen.rkt <xed-checkout>` 生成 `x86/data/xed-decode.rktd`（3 560 865 字节），该表**入库**（2026-12-25 起；固定版本、datafiles 的 sha256、许可归属与入库理由见 `x86/data/README.md`，一条再生成命令是 `sh x86/data/prepare-xed.sh regen`）。表里记录 XED 的 VERSION 与提交，**不**记录检出路径（入库的文件里不能有本机路径）。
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
| `driver/wiring-x86.rkt` | driver | 装配：`x86-spec`、`x86-decode` 与 `x86-schedule` |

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

目标是与 llvm-objdump 的 Intel 语法逐字可比，规则都来自比对中出现过的差异（2026-12-07 补的见 §5 D 类）：条件码 LLVM 拼法（JNBE→ja，CMPNBEXADD→cmpaxadd）；`_LOCK`/`REP_`/`_NEAR`/`_XMM` 等后缀；64 位立即数或 64 位绝对地址的 MOV 写 movabs；显示 EXPL 与 IMPL 寄存器，隐含立即数（`shr eax` 不写 1）与 x87 单操作数形式的隐含 ST0 不显示；立即数按编码宽度与操作宽度定有无符号；SIB 无索引而有比例或非必需时写 `riz`；前缀里的段写在内存操作数上；EVEX 的 `{kN}`、`{z}`、`{1toN}`、`{rn-sae}`；`vpcmp`/`cmpps` 谓词别名；字符串指令的隐含内存操作数；`{vex}`（AVX-VNNI、AVX-IFMA）与 `{nf}`（APX）伪前缀。前缀按 LLVM `printInstFlags` 的顺序写在助记符前：`lock`、`rep`/`repne`（F3/F2 不属于 REP_ 字符串形式，且 LLVM 解码器没把前缀当强制前缀：0F 表操作码上 F2/F3 紧接 0F/66/REX/REX2 或 66 紧接 0F/REX 时不写；F3 加操作码字节 90 不写）、`xacquire`/`xrelease`（最后一个 F2/F3 紧接 F0、86、87、90–97，或 F3 紧接 88、89、C6、C7）、`addr32`（67 而没有操作数显示 32 位地址：带基址或索引的内存操作数、地址宽度寄存器操作数、字符串操作数、JECXZ、moffs 都算显示）。文本只用于比对与阅读，解码结果本身是 `insn`/`opnd` 结构。

## 5. 与 LLVM 的分歧（随机编码对照）

A：XED 与 LLVM 的取舍不同（这里保持 XED）；B：推断为 LLVM 侧错误或 LLVM 特有的取法；C：按 XED 数据或尚未改的文本差异；D：已改成与 LLVM 一致的（下面第二张表）；E：本解码器的缺陷或成因未理解的。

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
| B5 | 66 不紧贴 0F（中间有段前缀等，`66 36 48 0f 64`）：LLVM 不当强制前缀，解成无前缀形式（MMX `pcmpgtb mm0`、`xorps`）；XED 只看 66 是否存在（`pcmpgtb xmm0`、`xorpd`） | XED 的取法 | XED 不看前缀位置 | 推断（缺 SDM 条文核对） |
| B6 | F2/F3 紧贴 0F 而 66 在别处：LLVM 寄存器按 16 位、内存按 32 位（`cmovge bp, dword ptr`、`xadd dword ptr [rax], ax`、`nop dword ptr` 对 `66 f3 0f 1f`）；本解码器两者都是 16 位 | XED 的取法 | 同一操作数大小下 LLVM 输出自相矛盾 | 推断（LLVM 侧错误） |
| B7 | HLE 拆分与重复前缀：LLVM 把 HLE 提示字节（§4）及其之前的前缀字节解成一条独立的“指令”，后面的字节另解一条（`test/x86/llvm-disasm.rkt` 再拼接）。后果：(1) 之前另有 F2/F3 时多写 `rep`/`repne`（`f3 3e f3 94` → `rep xrelease xchg`）；(2) HLE 来自非最后一个 F2/F3 时 LLVM 写 `xacquire`，本解码器只按最后一个 F2/F3 判（`f2 f0 f2 08 00`：LLVM `xacquire lock repne or`，本 `lock repne or`；`f3 f0 f2 0f bb 00` 同类）；(3) HLE 字节之前的段/66/67 前缀在 LLVM 的第二条里丢失（`36 f2 f0 11 00` LLVM 无 `ss:`，`66 f2 f0 41 0f c1 5f cd` LLVM 32 位，`67 f2 f0 19 21` LLVM 64 位地址）；(4) 重复的 F0 写两次 `lock`（`f0 f0 0f b3 …`、`f0 2e f0 45 01 01`） | 每种前缀写一次，操作数按全部前缀 | 前缀属于同一条指令，CPU 按全部前缀执行；本解码器为准 | 已验证（差异存在）；拆分成因推断（与 LLVM readPrefixes 的提前结束吻合） |
| B8 | F2 的 URDMSR 寄存器形式（`f2 0f 38 f8 c1`，紧贴与不紧贴 0F 都如此）：LLVM `urdmsr rax, rcx`，本解码器 `urdmsr rcx, rax` | 按 XED 数据 | 操作数顺序差异，哪边对未核对 | 已验证（差异存在）；未知（哪边对） |
| B9 | F3 加带 REX.B 的 90（`f3 41 90`、`67 67 f3 4b 90`）：XED PAUSE，LLVM `xchg eax, r8d` / `xchg rax, r8`；REX2.B4 的 90（`d5 10 90`）：XED `xchg eax, r16d`，LLVM `nop` | XED 的取法 | XED 数据 | 已验证（差异存在）；哪边符合 CPU 未核对 |
| B10 | 67 加 REX.W 的地址宽度寄存器：`67 4a e3 ee`、`66 67 e3 98` LLVM `addr32 jrcxz`，本解码器 `jecxz`；`67 f3 48 0f ae f0` LLVM `addr32 umonitor rax`，本解码器 `umonitor eax` | XED 的取法（67 下地址寄存器为 ecx/eax） | 67 使地址宽度为 32 位，REX.W 不改地址宽度 | 推断（LLVM 侧错误） |
| C1 | LLVM 23 有而本 XED 版本没有的指令（`vbmac*16x16x16`） | 拒绝 | 表中无形式 | 已验证 |
| C2 | LAR/LSL 的寄存器源宽度、UD1 的 REX.W、VPERMIL2PS 的立即数低 4 位 | 按 XED 数据 | 文本差异，长度相同 | 已验证（差异存在）；哪边对未知 |
| C3 | MOV 段寄存器的寄存器源：XED 16 位（`mov fs, r10w`、`mov ds, ax`），LLVM 32/64 位（`r10`、`eax`） | 按 XED 数据 | 文本差异 | 已验证（差异存在）；未修 |
| C4 | APX CCMP/CTEST 的 `{dfv=…}` 不写；AESENC256KL 等句柄操作数写 `zmmword ptr`（LLVM 不写宽度）；PEXTRB 字节内存操作数后的 imm8 写成有符号（LLVM 无符号）；`skinit` 显示隐含的 `eax`（LLVM 不写）；`rep rstorssp` 内存宽度（LLVM dword，本 qword） | 待改 | 文本差异 | 已验证（差异存在）；未修 |
| C5 | `0f 1c /0` 内存形式：本解码器部分编码出 NOP（`41 0f 1c 82 …`、`26 0f 1c 83 …`），LLVM cldemote | 按 XED 数据与解码控制 | 文本差异 | 已验证（差异存在）；原因未查 |
| C6 | VEX map 7 的 RDMSR/WRMSRNS imm32 带 VEX.W=1（`c4 e7 fb f6 c0 …`）：本解码器接受，LLVM 拒绝 | 接受（与 XED 一致） | XED 数据不约束 W | 已验证（差异存在）；规范要求未核对 |
| E1 | JMPABS（`d5 00 a1 imm64`）：本解码器不显示目标地址（ABSBR 操作数未求值） | — | 本解码器缺陷 | 已验证；未修 |
| E2 | `2e f0 f2 4a 0f c0 …`：LLVM 不写 `lock`；`f0 f2 48 0f c1 00` 写 | 写 `lock` | — | 未知（LLVM 的判据未理解） |
| E3 | 67 加 moffs，再带 66 或 REX（`67 66 a0 …`、`36 36 67 4c a0 …`、`3e 67 4e a2 …`）：LLVM `addr32 movabs`；不带 66/REX 的 `67 a1`、`67 2e a1` LLVM 不写 addr32、写 `mov` | `mov`，不写 addr32 | — | 未知（推断 LLVM 选了别的地址宽度的 moffs 形式，未核对） |

D 类是 2026-12-07 之前打印器与 LLVM 不同、已改成与 LLVM 一致的（`test/x86/decode-tests.rkt` 有逐项用例，文本取自 llvm-mc）：

| 编号 | 现象 | 改法 |
|---|---|---|
| D1 | 67 前缀下 SIB 无索引写 `riz` | 写 `eiz` |
| D2 | `{1toN}` 用 VL / 元素宽算 N（`vcvtph2pd zmm` 写成 `{1to32}`） | N 取 BCAST 字段对应的 `EMX_BROADCAST_1TO<N>_*` 宏（表里的宏定义），`{1to8}` |
| D3 | EVEX 内存操作数丢 `N*riz`；SIB 基址低 3 位为 100 时一律当 rsp/r12，r20/r28（REX2.B4）丢 `riz` | 与 VEX/遗留相同规则；rsp/r12 的例外只在 B4=0 时成立 |
| D4 | `xchg r8d, eax`（90 带 REX.B/REX2.B） | 累加器在前，同 91–97 |
| D5 | 66 或 REX.W 的远程间接 call/jmp 写 `call`/`jmp` | `lcall`/`ljmp`（LLVM FARCALL16m/64m）；无 66 无 REX.W 仍 `call`/`jmp` |
| D6 | F2 加 MOVS/STOS/LODS/INS/OUTS 写 `rep` | 按前缀字节写 `repne` |
| D7 | 66 下 `push imm16`、`ret imm16` 有符号；67 下 moffs 地址有符号 | 无符号（LLVM PUSH16i/RET16/LRET16 的 u16imm；moffs 是立即数）；不带 66 的 `ret imm16`、`enter` 仍有符号 |
| D8 | 不写 LLVM 显示的被忽略前缀：`rep ret`、`addr32 nop`、`lock xchg`、`xacquire`/`xrelease` | 规则见 §4；67 在 HLE 字节之前时 `addr32` 写在 `xacquire`/`xrelease` 前（`67 f2 96` → `addr32 xacquire xchg`）；地址宽度寄存器操作数（XED `A_GPR_B`，`umonitor eax`）算作显示了 32 位地址，不写 addr32 |
| D9 | VEX map 写死 1/2/3，map 5、7 的指令（URDMSR、UWRMSR、RDMSR/WRMSRNS imm、AMX-FP8 TDP*）全部 `bad-map` | 合法 map 取表中 map 描述（XED 由同一文件生成 `xed_ild_map_valid_vex/_evex`）：VEX 1 2 3 5 7，EVEX 1–7 |

## 6. 复现

```bash
cd racket/src/rktasm
sh x86/data/prepare-xed.sh regen                                 # 取固定版本的 XED 并重写两张表
sh x86/data/prepare-xed.sh check                                 # 要求与已入库的两张表逐字节相同
racket driver/x86-xed-decode-gen.rkt <xed-v2026.08.23 检出>      # 只生成 x86/data/xed-decode.rktd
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
