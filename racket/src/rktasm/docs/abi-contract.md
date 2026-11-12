# ABI 契约：调用改写、保存与透传

评审 2 第 2 步（R-3、R-4、R-7、R-14、R-20、U-4、U-8）。用户定：ABI 契约分 caller-saved、callee-saved、never-change 三类，never-change 是 callee-saved 的上位，用来做上下文寄存器透传；v8–v15 保几位由各 ABI 写明。

## 1. 契约类

每个 ABI、每个寄存器类（gpr / fpr / pred），每个寄存器属于且只属于一类：

| 契约类 | `config/abi.rktd` | 被调方执行期间 | 返回后 | 被调方读得到调用方的值 |
|---|---|---|---|---|
| caller-saved | `num-regs` 之内去掉下面两类 | 可写 | 未定义 | 否（参数寄存器除外） |
| callee-saved | `preserved` | 可写，返回前恢复 | 不变（`saved-width` 位之内） | 否 |
| never-change | `fixed` | 不写 | 不变（全宽） | 能：上下文透传 |

另有两个属性：

- `saved-width`：`preserved` 保住的位数，取 64、128 或 `vl`（整个 z），默认 64，`extends` 继承。aapcs64 的 fpr 写明 64：AAPCS64 只要求 d8–d15。只用于 FPR：GPR 只有 64 位；`preserved` 的谓词由被调方整存整取（`.save all` 存整个 p），调用方一侧也按整个保住算（评审 3 R-13：原先按宽度 `vl` 去查谓词的 saved-width（默认 64），被调方保住的 p4–p15 也当被改写，跨调用的谓词值一律溢出）。
- `banned`：只约束本函数自己的分配，不对调用方承诺。aapcs64 的 x16/x17（溢出临时，链接器中转代码也写）、x18（平台）在契约里按 caller-saved 算。

omul/omul2/osqr 的 x0（输出指针）、oadd/osubp/oun 的 x3–x7（前向取数）原先写在 `banned` 里表示"不碰"，现在改为 `fixed`。

`leaf` 的 x29 在 `preserved` 里（R-15：原先不在，按 caller-saved 分配，没有 `.save` 的叶函数直接改写调用方的帧指针）。x30 不在：叶函数不调用，`ret` 读 x30，活跃分析保住返回地址，调用方也不依赖调用之后的 x30。

## 2. 调用方一侧

- **被调方契约**（`pipeline/util/regalloc/call-clobbers.rkt` 的 `call-contracts`，驱动构造）：
  - 构建里的函数取它编译时用的 ABI，即声明的 `abi=`，没有就取默认 ABI；
  - `.asmp.extern name abi=` 声明的外部符号取声明的；
  - 其余（外部符号、`blr`/`br` 间接调用）取平台 AAPCS64。

  原先未声明的按调用方自己的 ABI 算（R-14），`.asmp.extern abi=` 也没有进改写集。
- **改写集**：`num-regs − preserved − fixed`。FPR 值宽于被调方 `saved-width` 时，`preserved` 也算被改写（R-3：q/z 值跨 AAPCS64 调用放在 v8–v15，C 被调方改写高 64 位）。值宽度按函数里出现过的视图求（`value-width.rkt`：b/h/s/d 记 64，v/q 记 128，z 记 `vl`）。
- **没有帧时的 FPR 溢出**：NEON 落脚只给 GPR，FPR 值只能溢出到按 x29 寻址的槽；没有帧时报"须先建立帧"（R-18：原先内部错误 `match*`）。
- **跨调用的值**：GPR、FPR、谓词三类都按被调方契约排除被改写的寄存器（R-4：FPR/谓词原先只用本函数的 callee-saved）。单个着色与组着色共用 `call-safe-colors`（R-2）。

## 3. 本函数一侧

- `fixed` 的寄存器不分配（`reg-allocatable` 排除）。手写指令写了它报错；调用的被调方契约没有把它也定为 `fixed` 也报错，因为只是 callee-saved 不够，被调方执行期间可以改，它再调用的函数读不到透传的值（`contract-check.rkt`）。
- **要保住哪些**：按函数声明的契约的 `preserved`，含 `banned` 的（`pipeline/util/regalloc/callee-saved.rkt`）。`banned` 只是本函数不分配，手写指令、被调方、溢出代码照样会写。`.save all` 收集、显式列表检查、活跃分析里 `.save/.restore all` 的读写都用这一个集合。原先三处三种算法（评审 3 R-7、R-16(a)）：`.save all` 按分配用的有效 ABI 的可分配 ∩ `preserved`，显式列表按契约的 `preserved`，活跃分析按契约的可分配 ∩ `preserved`。wideargs 的 x19–x30、omul 一类的 v8–v15 禁用且要保住：`.save all` 的函数调用 naked 被调方、或手写 `movi v8` 时不存，返回后调用方的值已变；显式列表却要求列出它们。
- `.save all` 收集本函数直接出现或分到的 callee-saved 寄存器，加上调用会改写的。直接出现的物理寄存器由 `physical-regs.rkt` 收集：进寄存器列表、内存操作数、form，认 z（R-7：`ld1 {v8.2d, v9.2d}`、`ldr z8` 写的 v8–v15 原先漏存）。被调方保存宽度比本函数窄时，按本函数的宽度算。FPR 按本函数契约的 `saved-width` 存：`vl`（保整个 z）的存 z（按 VL 的槽），其余存 q；谓词按契约的 `preserved` 收（AAPCS64 没有）。原先一律存 q、谓词只在 save-load 配置开了 SVE 时收（流水线不开），保整个 z 与 p4–p15 的契约下 `.save all` 存 q9、不存 p5（S-7）。
- **溢出代码写的寄存器**：GPR 溢出临时寄存器 x16/x17（也作越界槽与可伸缩区的地址寄存器）、FPR 与谓词临时寄存器、GPR 溢出的 NEON 落脚都在分配之后写入。有 `.save all` 时它存本函数写的契约寄存器，含溢出代码写的，所以临时寄存器与落脚可以取契约要保住的；没有 `.save all` 时不取（R-14：原先一律不取，keephi 一类保住 v16–v31 的契约下 `.save all` 加 FPR 溢出报没有临时寄存器）。x16/x17 是固定的：契约要保住它们、溢出代码写了、用户代码没写、`.save all` 与显式列表都不存时报错（R-8：原先溢出把 x16/x17 禁用并移出有效 ABI 的 `preserved`，`.save all` 不存，调用方的 x16/x17 被改）。
- **显式 `.save` 列表**：要覆盖本函数改写的 callee-saved 寄存器，否则报错（U-4，用户定）。这里的"改写"指指令定义（含 BL 隐式写的 x30）、调用改写的（与 `.save all` 同一个集合，FPR 按本函数契约的 `saved-width`：契约保 128 位、被调方只保 64 位时 v8–v15 也算，S-7）、`.frame` 写的 x29；只读的不算（透传的上下文寄存器）。三类都查（原先不查谓词）；契约保整个 z 时，列表里的 FPR 要写成 z 才算（v/q/d 只存 q）。原先有任意 `.save` 就按完整 ABI 分配，列表外的 x19、d8–d15 被改写而不保存。按函数声明的契约查，不按分配用的有效 ABI：有效 ABI 在 x29 作帧指针时把它禁用并移出 `preserved`，原先 `.save x19` + `.frame` 改写调用方的 x29 而不报（R-16）。函数自己压帧记录（`stp x29, x30, [sp, #-N]!`）时 x29、x30 由它保存与恢复，不算漏列（评审 3 R-15：原先要求把它们也列进 `.save`，列了就存两次）。

## 4. 单一来源

| 事实 | 原先 | 现在 |
|---|---|---|
| 调用改写的寄存器 | 干涉、NEON 落脚、`.save all` 三处公式不同 | `call-clobbers.rkt` |
| 函数里各调用改写的并 | `.save all`、显式列表检查（不带宽度）、NEON 落脚各写一遍循环 | `fn-call-clobbers`（S-7） |
| 按 ABI 声明的被调方改写集（ABI 推断） | 另算"去掉 banned 与 preserved"，banned 当成不写 | `abi-unpreserved`（S-7） |
| `extends` 的格约束（parent 的改写集 ⊆ child 的） | 按"可分配 − preserved"，banned 当不改写：child 只多禁用一个寄存器也报"缺失 scratch" | `abi.rkt` 的 `reg-unpreserved`，与 `abi-unpreserved` 同一个集合（评审 3 S-6） |
| 指令里的物理寄存器 | rewriter 的种类表只看顶层；save-load 不进列表 | `physical-regs.rkt` |
| 跨调用可用颜色 | 单个着色一份，组着色不看 | `call-safe-colors` |
| 建帧判定 | 干涉、重写、内联三份 | `semantic/util/frame-pointer.rkt`（评审 3 R-5：入口建帧原先要求 `.save` 在入口块前 8 条、`mov fp, sp` 在前 16 条，保留 x29 只另认 `.frame`；现在入口块里建帧点之前有保存即可，任何位置建帧都保留 x29） |
| 本函数要保住的寄存器、`.save` 列表 | `.save all`、显式列表、活跃分析三种算法；临时寄存器池另判 | `callee-saved.rkt`（评审 3 R-16(a)） |

## 5. 验证

本机运行（`test/regalloc-spill-native-test.rkt`），父提交上都失败：

- q 值与 q 列表跨 AAPCS64 调用（被调方只存取 d8–d15）：父提交 bad=2000。
- d 值跨 naked 被调方：父提交 bad=1000。
- fieldadd 调用方跨未声明的外部调用：父提交崩溃。
- `.save all` 存寄存器列表写的 v8/v9。

报错用例：omul 函数写 x0、调用 aapcs64 函数；显式 `.save` 列表覆盖不了分配结果；契约保 128 位（wide128）的函数显式列表不含 q8–q15 而调用 aapcs64 函数（父提交不报，S-7）。

评审 3 R-7/R-8/R-14，父提交上都失败：

- wideargs 函数 `.save all` 调 naked 被调方（改 x19、x20、v8），omul 函数 `.save all` 手写 `movi v8`：调用方的 x19、x20、d8 不变。
- p16（x16/x17 要保住且可分配）32 个值 `.save all`：调用方的 x16/x17 不变，结果与 C 参考一致。
- keephi 40 个 q 值 `.save all`：父提交报没有临时寄存器；现在结果一致，调用方的 d16–d31 不变。
- p16 手写序言、显式列表不含 x16/x17 时报"溢出代码用 x16, x17 作临时寄存器"；列表含它们时通过。

## 6. ABI 规定的隐式读写（U-2/U-3/U-5）

`pipeline/util/regalloc/abi-reads.rkt`，接在活跃分析的 `regalloc-stmt-use-def` 上：

| 指令 | 隐式读 | 隐式写 |
|---|---|---|
| `ret*` | 本函数的返回寄存器；本函数 `.save` 保存、`.restore` 恢复的 callee-saved | — |
| `bl` | 被调方的参数寄存器 | （改写集见第 2 节） |
| `blr*` | 平台参数寄存器与 x8（间接返回值地址） | 同上 |
| 尾调用：到别的函数或外部符号的跳转（`b`，以及条件的 `b.cond`、`bc.cond`、`cbz`/`cbnz`、`tbz`/`tbnz`、`CB<cc>`，取到时同样把控制交给被调方）、`br*` | 被调方（或平台）的参数寄存器、x30、恢复的 callee-saved | — |
| `svc` | x0–x8（Linux 号在 x8）、x16（Darwin 号在 x16） | x0、x1 |
| `smc`/`hvc` | x0–x17（SMCCC：v1.0 参数 x0–x7，v1.2 到 x17） | x0–x17（v1.0 返回后 x4–x17 不确定；评审 3 U-3：原先不读不写，设好的 x0/x1 被覆盖） |
| `.save all` / `.restore all` | 保存读、恢复写全部 callee-saved（原先只记 x29/x30） | |

尾调用的判定只有一处（`semantic/util/branch-info.rkt` 的 `tail-call-target`），隐式读、`.restore` 恢复的寄存器的读、写内存摘要（构建外的被调方按可写任意内存）、fixed 寄存器的被调方检查共用。评审 3 R-6/U-1、R-10：原先只认不带后缀的 `b`，条件尾调用不读参数寄存器（ELF 运行 `cf(5)=21`，应 110），fixed 检查不看尾调用。

`br*` 在函数有取地址的代码标号时另有函数内的后继（跳转表，`docs/gnu-frontend-syntax.md` "跳转表与取地址的代码标号"，评审 3 U-2）；上表的隐式读照样记。

返回与参数寄存器：有签名的函数（`.function … (in: … out: …)`）按形参槽取，in 槽是参数，out 槽是返回，精确；签名取自内联展开之前。没有签名的（`.asmp.function`、普通 GNU 函数、外部符号）按契约 ABI 的 `args`/`return` 取，这是保守取法：不知道参数个数与返回值，就把这些寄存器当作在调用/返回处被读。代价是这些寄存器从最后一次写（或函数入口）到调用/返回之间不能分给虚拟寄存器。例如没有签名的 void 函数里 x0、v0/v1 整段被占；把参数原样透传给尾调用的函数，入口的复制不再能合并（example/046 多 7 条 `mov`）。crypto 内核都有签名，输出不变。

**拆帧**（`frame-split.rkt`）：恢复了 x29 的 `.restore`（`all` 或列表里有 x29）或手写尾声弹出帧记录（`ldp x29, x30, [sp], #N`；评审 3 R-2：原先只认 `.restore`，之后的值照常溢出、按调用方的 x29 装载）之后，按 x29 寻址的溢出槽已不在本函数的帧里，callee-saved 也已换回调用方的值。跨过拆帧点的虚拟寄存器在拆帧点前复制一份（`mov v', v`），之后改用 `v'`；拆帧点之后用到的值不能溢出，寄存器不够时报错；值从拆帧点所在的块活出去时报错（评审 3 R-1：原先只在拆帧块里拆帧点之后也引用了它时才报，只在后继块里用的值不报，照常溢出，在后继块里按调用方的 x29 装载，exit 139；现在不论在哪个块用都报）。原先跨 `.restore all` 的值或者分到 x19（返回调用方的 x19 被改），或者溢出（重新装载读的是调用方的帧）。

## 7. 溢出区与帧边界（R-9/R-11/R-12）

溢出槽按 x29 寻址，溢出区在建帧点（`mov fp, sp` 或 `.frame`）之后预留（`sub sp, sp, #S`，可伸缩部分 `addvl`）。首个 `.save` 在建帧点之前时（`.save all; mov fp, sp`）保存区在溢出区之上，在结尾 `.restore` 之前还回；建帧点在首个 `.save` 之前时（手写帧记录 `stp x29, x30, [sp, #-16]!; mov x29, sp` 之后 `.save`）溢出区在保存区之上，在结尾 `.restore` 之后还回（评审 3 R-3：原先一律在 `.restore` 之前还回，`.restore` 的 `[sp, #off]` 错位 32 字节，读回的 x19–x28 是溢出槽里的值，200/200 错）。

- **建帧点之前**（R-11，`frame-split.rkt`）：原先建帧点之前的值也可以溢出，溢出代码按调用方的 x29 寻址，写进调用方的帧（`.save all; mov x.p, x0; mov x.o, x1; mov fp, sp` 段错误）。现在与拆帧对称：跨过建帧点的值在建帧点之后复制一份，之后改用副本；建帧点之前出现的值不能溢出，寄存器不够时报错。入口块是跳转目标时不分割。
- **中途的 `.save`/`.restore`**（R-9，`save-points.rkt`）：结尾 `load!`（之后再到不了别的 `load!` 的；评审 3 R-4：原先取每个出口块里最后一个，两条路径各自 `.restore all` 再汇到共用的 `ret` 块时第一条路径的被当成中途恢复，返回时 sp 少加，exit 139）由一个函数判定，save-load 释放保存区、重写器还回溢出区共用。原先重写器在每个 `load!` 前都还回溢出区，中途的 `.restore` 也还，sp 多还一次；中途的保存按 `[sp, #off]` 存取，而 sp 已在溢出区之下，存进了溢出区。现在中途的 `.save`/`.restore` 在建帧点之后按 `[x29, #off − f]` 存取（f 为建帧时 sp 相对保存区底的偏移，首个 `.save` 与建帧点在同一块、其间只有立即数的 `sub/add sp` 时才知道，否则报错）；建帧点之前、没有建帧点时仍按 sp。建帧前用户 `sub sp` 大时 `off − f` 超出 stp/ldp 的范围（x 为 [−512, 504]），拆成两条 str/ldr（无符号偏移至多 4095 个槽宽，或 [−256, 255]）；单条也超出时报错（评审 3 R-9：原先照写 `stp x2, x3, [x29, #1040]`，两个汇编器都拒）。
- **用户在 x29 之下的局部量**（R-12）：溢出区的起点原先只看 `[x29, #-k]` 的最深处。用算出的指针（`sub x.b, x29, #32`）访问的局部量不计，与溢出槽重叠；`[x29, #-k, mul vl]` 按 k 字节算。现在定长深度取 `[x29, #-k]` 的最深处与用户自己 `sub sp, sp, #N` 的最大 N 中的大者；可伸缩深度 u 取 `[x29, #-k, mul vl]` 的最大 k 与用户 `addvl sp, sp, #-K` 的最大 K 中的大者，z/谓词槽排在这 u 个 VL 之下（`sve-spill.rkt` 的 `#:skip`）。只有 z/谓词溢出时定长区也盖住用户的定长局部量。u > 0 时与定长溢出槽（或用户的定长局部量）并存会重叠，按字节寻址的槽排不到 VL 区之下，报错。

**可伸缩溢出区的谓词槽**（评审 3 R-12，`sve-spill.rkt`）：谓词槽（以 PL = VL/8 计）排在用户的可伸缩局部量之下、z 槽之上，偏移 −(8u + k + 1)；z 槽排在谓词区（⌈np/8⌉ 个 VL）之下，偏移 −(u + ⌈np/8⌉ + j + 1)。原先谓词排在全部 z 槽之下，偏移 −(8(u + nz) + k + 1)，32 个 z 溢出再加 1 个谓词时 −257，越出 [−256, 255]，合法输入被拒。`sve-streaming-native-test.rkt` 的 72 个 z 值加 18 个谓词（44 个 z 槽、15 个谓词槽）在流模式下运行正确，父提交上报"可伸缩溢出槽过多"。

**保存区与溢出区的大小**（评审 3 F-7）：结尾的 `ldp x29, x30, [sp], #N` 只在 N ≤ 504 时折叠（后变址的范围；前变址 `[sp, #-512]!` 可以），否则 `ldp` 之后单独 `add sp`；`sub/add sp, sp, #N` 在 N > 4095 时拆成 `#hi, lsl #12` 与 `#lo`（N < 2^24，更大报错）。原先 `.frame 480` 的尾声写 `[sp], #512`、`.frame 8208` 写 `sub sp, sp, #8240`，两个汇编器都拒。

**限制**：用户把同一个局部量既按 x29 又按 sp 寻址时，两者在插入溢出区之后指向不同的内存（溢出区插在建帧点与用户的 `sub sp` 之间）。

## 8. 调用的内存效果与重物化（U-9/R-13）

重物化（`remat-split.rkt`）把"从不变地址装载、跨调用活着"的值拆成在各使用点重载。原先不查装载与使用之间的写：装载之后 `str` 改了同一地址、或被调方改了它，重载读到新值（父提交 1000/1000 错）。

用户定：做依赖检查，调用的内存效果走 IPA 摘要接口；IPA 提供之前按"可写任意内存"。

- **语句会不会写内存**（`semantic/util/memory-effects.rkt`，保守）：编码的访存类别是 store/both；`svc`/`hvc`/`smc`、`dc`/`sys`/`sysp`；没有编码匹配的；`.save`；调用按被调方摘要。
- **被调方摘要**（同一模块的 `memory-write-summaries`，驱动对构建里的函数求最小不动点，放进 `call-contracts` 的 `memory-writes`）：函数里没有写内存的语句、调用与尾调用的函数也都不写时为 `'none`，否则 `'any`；外部符号、间接调用一律 `'any`。这只是最粗的一层（不区分写到哪里），以后的 IPA 在同一接口上细化。
- **依赖检查**：前向数据流，状态为"还没经过装载 / 装载之后没写过 / 写过"，循环里重新经过装载回到"没写过"；任一使用点之前可能写过，该值不拆。
